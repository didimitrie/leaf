// What an agent drives the WebKit browser with: a Unix socket the pane
// listens on, and `leaf browser snapshot | click | drag | key | eval |
// console | screenshot …` sending one JSON request to it at a time.
//
// Clicks, drags, wheels and keys are AppKit events sent to the web view, as
// the terminal surface sends the person's own: the page sees trusted pointer
// and key events, with pointer capture, buttons and modifiers, so a 3D
// viewer orbits under an agent's drag as it does under a hand. Coordinates
// are CSS pixels from the top left of the viewport, as the page reports
// them in `getBoundingClientRect`.

import AppKit
import WebKit

// MARK: - Control socket

/// A Unix socket that takes one JSON line per connection and answers with
/// one. Only this user can connect (the socket is mode 0600). Requests are
/// served one at a time, off the main thread; each handler hops to the main
/// thread and this thread waits for its answer.
final class BrowserSocket {
    let path: String
    let handle: ([String: Any], @escaping ([String: Any]) -> Void) -> Void
    private var listener: Int32 = -1
    private var inode: ino_t?

    init(path: String, handle: @escaping ([String: Any], @escaping ([String: Any]) -> Void) -> Void) {
        self.path = path
        self.handle = handle
    }

    /// Where this pane listens: `LEAF_BROWSER_SOCKET`, else one file per
    /// Rex block (or per process outside Rex) in leaf's cache.
    static func defaultPath() -> String {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["LEAF_BROWSER_SOCKET"], !path.isEmpty { return path }
        let home = environment["HOME"] ?? NSHomeDirectory()
        let block = environment["REX_BLOCK"] ?? ""
        let key: String
        if block.isEmpty {
            key = "pid\(getpid())"
        } else {
            key = String(block.filter { $0.isLetter || $0.isNumber }.suffix(12))
        }
        return home + "/Library/Caches/leaf/browser/" + key + ".sock"
    }

    func start() -> String? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return "the socket path \(path) is longer than macOS allows"
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A pane reopened in the same block takes the path over; a live one
        // elsewhere can't have it, since the key is the block.
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return "no socket (\(String(cString: strerror(errno))))" }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let why = String(cString: strerror(errno))
            close(fd)
            return "\(path) couldn't be opened (\(why))"
        }
        listener = fd
        var info = stat()
        if stat(path, &info) == 0 { inode = info.st_ino }
        let thread = Thread { [weak self] in self?.serve(fd) }
        thread.name = "leaf.browser.control"
        thread.start()
        return nil
    }

    func stop() {
        if listener >= 0 { close(listener) }
        var info = stat()
        if let inode, stat(path, &info) == 0, info.st_ino == inode { unlink(path) }
    }

    private func serve(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var limit = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var reply: [String: Any] = ["failed": ["message": "leaf's browser pane got a request it couldn't read."]]
            if let line = BrowserSocket.readLine(client),
               let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                // A drag or a wait says how long it may take; nothing waits longer than 2 minutes.
                let seconds = min(120, max(10, (request["timeout_ms"] as? Double ?? 0) / 1000 + 10))
                let answer = Answer()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    self.handle(request) { result in
                        if answer.set(result) { done.signal() }
                    }
                }
                if done.wait(timeout: .now() + seconds) == .timedOut {
                    _ = answer.set(["failed": ["message": "The browser didn't finish within \(Int(seconds)) seconds. The action may or may not have happened; run `leaf browser screenshot` to check."]])
                }
                reply = answer.value
            }
            if var data = try? JSONSerialization.data(withJSONObject: reply) {
                data.append(UInt8(ascii: "\n"))
                data.withUnsafeBytes { raw in
                    var sent = 0
                    while sent < raw.count {
                        let wrote = write(client, raw.baseAddress?.advanced(by: sent), raw.count - sent)
                        if wrote <= 0 { break }
                        sent += wrote
                    }
                }
            }
            close(client)
        }
    }

    /// The first answer a request gets; later ones (after a timeout) are dropped.
    private final class Answer {
        private let lock = NSLock()
        private var stored: [String: Any]?
        var value: [String: Any] { lock.lock(); defer { lock.unlock() }; return stored ?? [:] }
        func set(_ value: [String: Any]) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard stored == nil else { return false }
            stored = value
            return true
        }
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 1 << 20 {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            if let end = buffer[0..<count].firstIndex(of: UInt8(ascii: "\n")) {
                data.append(contentsOf: buffer[0..<end])
                return data
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return data.isEmpty ? nil : data
    }
}

// MARK: - Held buttons

/// WebKit fills a pointer event's `buttons` from `NSEvent.pressedMouseButtons`,
/// the hardware's state, not from the event. While the agent holds a
/// button, that getter answers with the agent's buttons instead, so a page
/// sees `buttons == 1` through a drag, as orbit controls expect.
extension NSEvent {
    static var agentButtons: Int?

    @objc class var leafPressedMouseButtons: Int {
        if let held = NSEvent.agentButtons { return held }
        // Swapped with the original at install, so this calls AppKit's.
        return leafPressedMouseButtons
    }

    static let installAgentButtons: Void = {
        guard let original = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)),
              let replacement = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.leafPressedMouseButtons))
        else { return }
        method_exchangeImplementations(original, replacement)
    }()
}

// MARK: - The agent's side of the browser

/// One line of the page's console, as `PageScripts.console` posted it.
struct ConsoleLine {
    let seq: Int
    let time: Date
    let level: String
    let text: String
}

final class BrowserAgent {
    weak var browser: Browser?
    var socket: BrowserSocket?
    var console: [ConsoleLine] = []
    var consoleSeq = 0
    static let consoleKeep = 2000
    /// Buttons an agent pressed with `mouse down` and hasn't released.
    var held: Set<String> = []
    var heldMods: NSEvent.ModifierFlags = []
    /// Where the agent's pointer is, in CSS pixels.
    var pointer = CGPoint(x: 0, y: 0)
    var lastPress: (point: NSPoint, time: TimeInterval, count: Int)?
    /// The window is up off screen for the agent while its pane isn't shown.
    var onBackstage = false
    var backstageTimer: Timer?

    init(browser: Browser) {
        self.browser = browser
        _ = NSEvent.installAgentButtons
    }

    static func mask(_ button: String) -> Int {
        switch button {
        case "right": return 2
        case "middle": return 4
        default: return 1
        }
    }

    /// What `NSEvent.pressedMouseButtons` says while the agent holds `held`.
    func syncButtons() {
        NSEvent.agentButtons = held.isEmpty ? nil : held.reduce(0) { $0 | BrowserAgent.mask($1) }
    }

    func start() {
        let socket = BrowserSocket(path: BrowserSocket.defaultPath()) { [weak self] request, reply in
            guard let self else {
                reply(["failed": ["message": "The browser pane is closing."]])
                return
            }
            self.handle(request, reply: reply)
        }
        if let problem = socket.start() {
            HelperLog.line("agent control unavailable: \(problem)")
            return
        }
        self.socket = socket
        atexit_b { socket.stop() }
    }

    // MARK: Console

    func record(level: String, text: String) {
        consoleSeq += 1
        console.append(ConsoleLine(seq: consoleSeq, time: Date(), level: level, text: text))
        if console.count > BrowserAgent.consoleKeep { console.removeFirst(console.count - BrowserAgent.consoleKeep) }
    }

    // MARK: Requests

    static func fail(_ message: String) -> [String: Any] { ["failed": ["message": message]] }
    static func ok(_ value: [String: Any] = [:]) -> [String: Any] { ["ok": value] }

    func handle(_ request: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        guard browser != nil else { reply(BrowserAgent.fail("The browser pane is closing.")); return }
        let op = request["op"] as? String ?? ""
        // Reading the console or the address needs no drawing.
        if ["info", "console"].contains(op) || !backstage() {
            perform(op, request, reply: reply)
        } else {
            // A window just brought up draws its first frame before input lands.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.perform(op, request, reply: reply) }
        }
    }

    /// Keeps the window up while the agent works. A pane Rex isn't showing
    /// has its window ordered out, and WebKit neither draws nor takes input
    /// for it, so the window comes up off screen, as the terminal-drawn
    /// browser's does, until 5 seconds after the agent's last request. Rex
    /// showing the pane meanwhile places it as usual. True when it just came up.
    @discardableResult
    func backstage() -> Bool {
        guard let browser else { return false }
        acting()
        backstageTimer?.invalidate()
        backstageTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.leaveBackstage() }
        if browser.window.isVisible || onBackstage { return false }
        onBackstage = true
        setOcclusionDetection(false)
        let size = browser.lastFrame.width > 200 ? browser.lastFrame.size : NSSize(width: 1280, height: 800)
        browser.window.setFrame(NSRect(x: -30000, y: -30000, width: size.width, height: size.height), display: true)
        browser.window.orderFrontRegardless()
        return true
    }

    func leaveBackstage() {
        guard onBackstage, let browser else { return }
        onBackstage = false
        setOcclusionDetection(true)
        if !browser.shown { browser.window.orderOut(nil) }
    }

    /// An off-screen window counts as hidden, and WebKit stops drawing it.
    /// The switch is private API, looked up by name, as `DesignShot` does.
    func setOcclusionDetection(_ enabled: Bool) {
        guard let web = browser?.web else { return }
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        let setter = unsafeBitCast(web.method(for: selector), to: Setter.self)
        setter(web, selector, enabled)
    }

    func perform(_ op: String, _ request: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        guard let browser else { reply(BrowserAgent.fail("The browser pane is closing.")); return }
        let web = browser.web
        switch op {
        case "info":
            reply(BrowserAgent.ok(info()))
        case "open":
            guard let url = request["url"] as? String, !url.isEmpty else {
                reply(BrowserAgent.fail("`leaf browser open` needs an address.")); return
            }
            browser.navigate(url)
            waitForLoad(timeout: request["timeout_ms"] as? Double ?? 15000) { reply(BrowserAgent.ok(self.info())) }
        case "back":
            web.goBack()
            waitForLoad(timeout: 15000) { reply(BrowserAgent.ok(self.info())) }
        case "forward":
            web.goForward()
            waitForLoad(timeout: 15000) { reply(BrowserAgent.ok(self.info())) }
        case "reload":
            web.reload()
            waitForLoad(timeout: 15000) { reply(BrowserAgent.ok(self.info())) }
        case "eval":
            evaluate(request["js"] as? String ?? "", reply: reply)
        case "snapshot":
            var options: [String: Any] = ["interactive": request["interactive"] as? Bool ?? false]
            if let selector = request["selector"] as? String { options["selector"] = selector }
            if let limit = request["limit"] as? Int { options["limit"] = limit }
            web.callAsyncJavaScript(PageScripts.snapshot + "\nreturn window.__leafSnapshot(options);",
                                    arguments: ["options": options], in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    guard let object = value as? [String: Any] else {
                        reply(BrowserAgent.fail("The page gave back no snapshot.")); return
                    }
                    if let error = object["error"] as? String { reply(BrowserAgent.fail(error)); return }
                    reply(BrowserAgent.ok(object))
                case .failure(let error):
                    reply(BrowserAgent.fail("The page didn't let leaf read it (\(error.localizedDescription))."))
                }
            }
        case "console":
            let since = request["since"] as? Int ?? 0
            let levels = Set(request["levels"] as? [String] ?? [])
            let lines = console.filter { $0.seq > since && (levels.isEmpty || levels.contains($0.level)) }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withTime, .withColonSeparatorInTime, .withFractionalSeconds]
            let out: [[String: Any]] = lines.map {
                ["seq": $0.seq, "time": formatter.string(from: $0.time), "level": $0.level, "text": $0.text]
            }
            if request["clear"] as? Bool == true { console.removeAll() }
            reply(BrowserAgent.ok(["lines": out, "last": consoleSeq]))
        case "screenshot":
            let path = request["path"] as? String
            screenshot(marks: [], to: path.map { URL(fileURLWithPath: $0) }) { result in
                switch result {
                case .success(let shot): reply(BrowserAgent.ok(shot))
                case .failure(let error): reply(BrowserAgent.fail(error.message))
                }
            }
        case "click", "hover", "dblclick", "rightclick":
            resolvePoint(request) { point, error in
                guard let point else { reply(BrowserAgent.fail(error ?? "No point to act on.")); return }
                let mods = self.modifiers(request["mods"])
                switch op {
                case "hover":
                    self.move(to: point, mods: mods)
                case "rightclick":
                    self.click(at: point, button: "right", mods: mods, count: 1)
                default:
                    let button = request["button"] as? String ?? "left"
                    let count = op == "dblclick" ? 2 : max(1, request["count"] as? Int ?? 1)
                    self.click(at: point, button: button, mods: mods, count: count)
                }
                // A beat for the page to react before the next request reads it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    reply(BrowserAgent.ok(["x": point.x, "y": point.y]))
                }
            }
        case "drag":
            resolvePath(request["points"] as? [Any] ?? []) { points, error in
                guard let points, points.count >= 2 else {
                    reply(BrowserAgent.fail(error ?? "A drag needs at least two points.")); return
                }
                let duration = max(0, request["duration_ms"] as? Double ?? 500) / 1000
                let steps = max(1, min(600, request["steps"] as? Int ?? max(10, Int(duration * 60))))
                self.drag(points, button: request["button"] as? String ?? "left",
                          mods: self.modifiers(request["mods"]), steps: steps, duration: duration) {
                    reply(BrowserAgent.ok(["from": [points[0].x, points[0].y],
                                           "to": [points[points.count - 1].x, points[points.count - 1].y]]))
                }
            }
        case "mouse":
            mouse(request, reply: reply)
        case "scroll":
            let mods = modifiers(request["mods"])
            let dx = CGFloat(request["dx"] as? Double ?? 0), dy = CGFloat(request["dy"] as? Double ?? 0)
            resolvePoint(request, fallback: centre()) { point, _ in
                let at = point ?? self.centre()
                self.wheel(at: at, dx: dx, dy: dy, mods: mods)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { reply(BrowserAgent.ok()) }
            }
        case "key":
            let keys = request["keys"] as? [String] ?? []
            guard !keys.isEmpty else { reply(BrowserAgent.fail("`leaf browser key` needs a key, such as `enter` or `cmd+a`.")); return }
            focusPage()
            for chord in keys {
                let parts = chord.split(separator: "+").map(String.init)
                let name = parts.last ?? ""
                let mods = modifiers(Array(parts.dropLast()).map { $0.lowercased() })
                key(name, mods: mods)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { reply(BrowserAgent.ok()) }
        case "type":
            focusPage()
            type(request["text"] as? String ?? "")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { reply(BrowserAgent.ok()) }
        case "fill":
            guard let target = target(request) else {
                reply(BrowserAgent.fail("`leaf browser fill` needs an @ref or a CSS selector.")); return
            }
            web.callAsyncJavaScript(PageScripts.snapshot + "\nreturn window.__leafFill(target, text);",
                                    arguments: ["target": target, "text": request["text"] as? String ?? ""],
                                    in: nil, in: .page) { result in
                switch result {
                case .success(let value as String) where value == "ok": reply(BrowserAgent.ok())
                case .success(let value as String) where value == "missing":
                    reply(BrowserAgent.fail(self.missing(target)))
                case .success:
                    reply(BrowserAgent.fail("That element doesn't take text. Click it and use `leaf browser type` instead."))
                case .failure(let error):
                    reply(BrowserAgent.fail("The page didn't let leaf fill it in (\(error.localizedDescription))."))
                }
            }
        case "wait":
            wait(request, reply: reply)
        default:
            reply(BrowserAgent.fail("leaf's browser pane doesn't know `\(op)`. Update leaf so the command and the pane match."))
        }
    }

    func info() -> [String: Any] {
        guard let browser else { return [:] }
        let web = browser.web
        let zoom = web.pageZoom * web.magnification
        return [
            "url": web.url?.absoluteString ?? "",
            "title": web.title ?? "",
            "loading": web.isLoading,
            "viewport": [Double(web.bounds.width / zoom).rounded(), Double(web.bounds.height / zoom).rounded()],
            "zoom": zoom,
            "socket": socket?.path ?? "",
        ]
    }

    func waitForLoad(timeout: Double, then done: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout / 1000)
        // A load may not have started yet when this is first asked.
        func check(_ first: Bool) {
            guard let web = browser?.web else { done(); return }
            if (!web.isLoading && !first) || Date() > deadline { done(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check(false) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check(false) }
    }

    func evaluate(_ js: String, reply: @escaping ([String: Any]) -> Void) {
        guard let web = browser?.web else { return }
        // An expression or statements; a promise is awaited. The value comes
        // back as JSON when it can be, else as text.
        let body = """
            const value = await (0, eval)(code);
            if (value === undefined) return { type: "undefined" };
            try { return { json: JSON.stringify(value) }; } catch (_) { return { text: String(value) }; }
            """
        web.callAsyncJavaScript(body, arguments: ["code": js], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                reply(BrowserAgent.ok(value as? [String: Any] ?? [:]))
            case .failure(let error):
                let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                reply(BrowserAgent.fail("The script threw: \(message)"))
            }
        }
    }

    func wait(_ request: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        let timeout = request["timeout_ms"] as? Double ?? 10000
        if let ms = request["ms"] as? Double {
            DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { reply(BrowserAgent.ok()) }
            return
        }
        let check: String
        if let text = request["text"] as? String {
            check = "return (document.body && document.body.innerText || '').includes(arg);"
            poll(check, arg: text, timeout: timeout, what: "the text \"\(text)\"", reply: reply)
        } else if let selector = request["selector"] as? String {
            check = "const el = document.querySelector(arg); return !!el && el.getClientRects().length > 0;"
            poll(check, arg: selector, timeout: timeout, what: "an element matching \(selector)", reply: reply)
        } else if let js = request["js"] as? String {
            check = "return !!(await (0, eval)(arg));"
            poll(check, arg: js, timeout: timeout, what: "the script to be true", reply: reply)
        } else {
            waitForLoad(timeout: timeout) { reply(BrowserAgent.ok(self.info())) }
        }
    }

    func poll(_ body: String, arg: String, timeout: Double, what: String, reply: @escaping ([String: Any]) -> Void) {
        let deadline = Date().addingTimeInterval(timeout / 1000)
        func attempt() {
            guard let web = browser?.web else { return }
            web.callAsyncJavaScript(body, arguments: ["arg": arg], in: nil, in: .page) { result in
                if case .success(let value) = result, value as? Bool == true {
                    reply(BrowserAgent.ok()); return
                }
                if Date() > deadline {
                    reply(BrowserAgent.fail("Waited \(Int(timeout)) ms for \(what), and it didn't show up."))
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt() }
            }
        }
        attempt()
    }

    // MARK: Where actions land

    func target(_ request: [String: Any]) -> [String: Any]? {
        if let ref = request["ref"] as? String, !ref.isEmpty { return ["ref": ref] }
        if let selector = request["selector"] as? String, !selector.isEmpty { return ["selector": selector] }
        return nil
    }

    func missing(_ target: [String: Any]) -> String {
        if let ref = target["ref"] as? String {
            return "@\(ref.replacingOccurrences(of: "@", with: "")) isn't on the page now. Run `leaf browser snapshot` to see what is."
        }
        return "Nothing on the page matches \(target["selector"] as? String ?? "that selector")."
    }

    func centre() -> CGPoint {
        let size = info()["viewport"] as? [Double] ?? [0, 0]
        return CGPoint(x: size[0] / 2, y: size[1] / 2)
    }

    /// The point a request names: `x` and `y`, or the middle of an @ref or
    /// a selector's element.
    func resolvePoint(_ request: [String: Any], fallback: CGPoint? = nil,
                      _ done: @escaping (CGPoint?, String?) -> Void) {
        if let x = request["x"] as? Double, let y = request["y"] as? Double {
            done(CGPoint(x: x, y: y), nil); return
        }
        guard let target = target(request) else {
            if let fallback { done(fallback, nil) } else { done(nil, "Say where: x y, an @ref or a CSS selector.") }
            return
        }
        browser?.web.callAsyncJavaScript(PageScripts.snapshot + "\nreturn window.__leafTarget(target);",
                                         arguments: ["target": target], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                guard let object = value as? [String: Any], let x = object["x"] as? Double, let y = object["y"] as? Double else {
                    done(nil, self.missing(target)); return
                }
                done(CGPoint(x: x, y: y), nil)
            case .failure(let error):
                done(nil, "The page didn't let leaf find it (\(error.localizedDescription)).")
            }
        }
    }

    /// Each point of a drag: `[x, y]`, or an @ref or selector string.
    func resolvePath(_ items: [Any], _ done: @escaping ([CGPoint]?, String?) -> Void) {
        var points: [CGPoint] = []
        func step(_ index: Int) {
            if index == items.count { done(points, nil); return }
            let item = items[index]
            if let pair = item as? [Double], pair.count == 2 {
                points.append(CGPoint(x: pair[0], y: pair[1]))
                step(index + 1)
                return
            }
            guard let text = item as? String else { done(nil, "A drag point is x,y, an @ref or a CSS selector."); return }
            let request: [String: Any] = text.hasPrefix("@") ? ["ref": String(text.dropFirst())] : ["selector": text]
            resolvePoint(request) { point, error in
                guard let point else { done(nil, error); return }
                points.append(point)
                step(index + 1)
            }
        }
        step(0)
    }

    // MARK: Native input

    func modifiers(_ value: Any?) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for name in value as? [String] ?? [] {
            switch name.lowercased() {
            case "shift": flags.insert(.shift)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "option", "opt": flags.insert(.option)
            case "cmd", "command", "meta", "super": flags.insert(.command)
            default: break
            }
        }
        return flags
    }

    /// A CSS pixel in the viewport, as a point in the browser's window.
    func windowPoint(_ css: CGPoint) -> NSPoint {
        guard let web = browser?.web else { return .zero }
        let zoom = web.pageZoom * web.magnification
        let inView = NSPoint(x: css.x * zoom, y: web.isFlipped ? css.y * zoom : web.bounds.height - css.y * zoom)
        return web.convert(inView, to: nil)
    }

    /// Keeps the window counted as key while the agent acts, and a moment after.
    func acting() {
        browser?.window.agentUntil = Date().addingTimeInterval(1.5)
    }

    func focusPage() {
        guard let browser else { return }
        acting()
        browser.lastInputAt = Date()
        if browser.window.firstResponder !== browser.web { browser.window.makeFirstResponder(browser.web) }
    }

    func post(_ type: NSEvent.EventType, at css: CGPoint, mods: NSEvent.ModifierFlags, clicks: Int, pressure: Float) {
        guard let browser else { return }
        acting()
        browser.lastInputAt = Date()
        let point = windowPoint(css)
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: mods,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: browser.window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: clicks, pressure: pressure) else { return }
        if type == .mouseMoved {
            // WKWebView takes moves only from the owner of its tracking
            // area, as the terminal surface found (src/browser/surface.swift).
            let moved = #selector(NSResponder.mouseMoved(with:))
            let owner = browser.web.trackingAreas.lazy.filter { $0.options.contains(.mouseMoved) }
                .compactMap { $0.owner as AnyObject? }.first { $0.responds(to: moved) }
            _ = owner?.perform(moved, with: event)
            return
        }
        // Straight to the web view: through the window, a press in an app
        // that isn't active only activates it, and WKWebView declines that
        // first click. WebKit sends the event on to the page without a
        // tracking loop, so nothing waits for the release.
        let web = browser.web
        switch type {
        case .leftMouseDown: web.mouseDown(with: event)
        case .leftMouseUp: web.mouseUp(with: event)
        case .leftMouseDragged: web.mouseDragged(with: event)
        case .rightMouseDown: web.rightMouseDown(with: event)
        case .rightMouseUp: web.rightMouseUp(with: event)
        case .rightMouseDragged: web.rightMouseDragged(with: event)
        case .otherMouseDown: web.otherMouseDown(with: event)
        case .otherMouseUp: web.otherMouseUp(with: event)
        case .otherMouseDragged: web.otherMouseDragged(with: event)
        default: NSApp.postEvent(event, atStart: false)
        }
    }

    /// Modifier keys pressed or released on their own, so a page that
    /// watches `keydown` for Shift or Alt sees them held during a drag.
    func flags(_ mods: NSEvent.ModifierFlags) {
        guard let browser, mods != heldMods else { return }
        let codes: [(NSEvent.ModifierFlags, UInt16)] = [(.shift, 56), (.control, 59), (.option, 58), (.command, 55)]
        var now = heldMods
        for (flag, code) in codes where mods.contains(flag) != heldMods.contains(flag) {
            if mods.contains(flag) { now.insert(flag) } else { now.remove(flag) }
            if let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: now,
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: browser.window.windowNumber, context: nil,
                                            characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                            keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        heldMods = mods
    }

    static func types(_ button: String) -> (down: NSEvent.EventType, up: NSEvent.EventType, drag: NSEvent.EventType) {
        switch button {
        case "right": return (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case "middle": return (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
        default: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
        }
    }

    func move(to css: CGPoint, mods: NSEvent.ModifierFlags) {
        pointer = css
        if let button = held.first {
            post(BrowserAgent.types(button).drag, at: css, mods: mods, clicks: 1, pressure: 1)
        } else {
            post(.mouseMoved, at: css, mods: mods, clicks: 0, pressure: 0)
        }
    }

    func click(at css: CGPoint, button: String, mods: NSEvent.ModifierFlags, count: Int) {
        focusPage()
        flags(mods)
        move(to: css, mods: mods)
        let types = BrowserAgent.types(button)
        for clicks in 1...count {
            held.insert(button); syncButtons()
            post(types.down, at: css, mods: mods, clicks: clicks, pressure: 1)
            held.remove(button); syncButtons()
            post(types.up, at: css, mods: mods, clicks: clicks, pressure: 0)
        }
        flags([])
    }

    func drag(_ points: [CGPoint], button: String, mods: NSEvent.ModifierFlags, steps: Int, duration: TimeInterval,
              done: @escaping () -> Void) {
        focusPage()
        flags(mods)
        let types = BrowserAgent.types(button)
        move(to: points[0], mods: mods)
        held.insert(button)
        syncButtons()
        post(types.down, at: points[0], mods: mods, clicks: 1, pressure: 1)
        // The path's length decides how many steps each leg gets.
        var lengths: [CGFloat] = []
        for index in 1..<points.count {
            lengths.append(hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
        }
        let total = max(lengths.reduce(0, +), 1)
        var samples: [CGPoint] = []
        for index in 1..<points.count {
            let count = max(1, Int((CGFloat(steps) * lengths[index - 1] / total).rounded()))
            let from = points[index - 1], to = points[index]
            for step in 1...count {
                let t = CGFloat(step) / CGFloat(count)
                samples.append(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            }
        }
        let interval = duration / Double(max(samples.count, 1))
        func send(_ index: Int) {
            if index == samples.count {
                held.remove(button)
                syncButtons()
                post(types.up, at: samples.last ?? points[0], mods: mods, clicks: 1, pressure: 0)
                pointer = samples.last ?? points[0]
                flags([])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { done() }
                return
            }
            post(types.drag, at: samples[index], mods: mods, clicks: 1, pressure: 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) { send(index + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { send(0) }
    }

    /// `mouse move x y`, `mouse down [button]`, `mouse up [button]`,
    /// `mouse wheel dy [dx]`: one event at a time, for gestures `drag`
    /// doesn't cover.
    func mouse(_ request: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        let action = request["action"] as? String ?? "move"
        let button = request["button"] as? String ?? "left"
        let mods = modifiers(request["mods"])
        focusPage()
        switch action {
        case "move":
            guard let x = request["x"] as? Double, let y = request["y"] as? Double else {
                reply(BrowserAgent.fail("`leaf browser mouse move` needs x and y.")); return
            }
            flags(mods)
            move(to: CGPoint(x: x, y: y), mods: mods)
        case "down":
            flags(mods)
            let now = ProcessInfo.processInfo.systemUptime
            var clicks = 1
            if let last = lastPress, now - last.time < NSEvent.doubleClickInterval,
               abs(last.point.x - pointer.x) < 5, abs(last.point.y - pointer.y) < 5 {
                clicks = last.count + 1
            }
            lastPress = (NSPoint(x: pointer.x, y: pointer.y), now, clicks)
            held.insert(button)
            syncButtons()
            post(BrowserAgent.types(button).down, at: pointer, mods: mods, clicks: clicks, pressure: 1)
        case "up":
            held.remove(button)
            syncButtons()
            post(BrowserAgent.types(button).up, at: pointer, mods: mods, clicks: lastPress?.count ?? 1, pressure: 0)
            if held.isEmpty { flags([]) }
        case "wheel":
            wheel(at: pointer, dx: CGFloat(request["dx"] as? Double ?? 0), dy: CGFloat(request["dy"] as? Double ?? 0), mods: mods)
        default:
            reply(BrowserAgent.fail("`leaf browser mouse` takes move, down, up or wheel.")); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            reply(BrowserAgent.ok(["x": self.pointer.x, "y": self.pointer.y, "held": Array(self.held)]))
        }
    }

    /// Wheel events can only be made through Core Graphics; AppKit reads
    /// their screen position as the position in the window they're sent to.
    /// `dy` is positive downward, as the page's `deltaY` is.
    func wheel(at css: CGPoint, dx: CGFloat, dy: CGFloat, mods: NSEvent.ModifierFlags) {
        guard let browser else { return }
        browser.lastInputAt = Date()
        pointer = css
        let point = windowPoint(css)
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                               wheel1: Int32((-dy).rounded()), wheel2: Int32((-dx).rounded()), wheel3: 0) else { return }
        let top = NSScreen.screens.first?.frame.height ?? 0
        cg.location = CGPoint(x: point.x, y: top - point.y)
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        var flags = CGEventFlags()
        if mods.contains(.shift) { flags.insert(.maskShift) }
        if mods.contains(.control) { flags.insert(.maskControl) }
        if mods.contains(.option) { flags.insert(.maskAlternate) }
        if mods.contains(.command) { flags.insert(.maskCommand) }
        cg.flags = flags
        guard let event = NSEvent(cgEvent: cg) else { return }
        browser.web.scrollWheel(with: event)
    }

    func key(_ name: String, mods: NSEvent.ModifierFlags) {
        guard let browser else { return }
        var flags = mods
        let code: UInt16
        let characters: String
        let unmodified: String
        let lower = name.lowercased()
        let aliases = ["return": "enter", "escape": "esc", "space": " ", "arrowleft": "left", "arrowright": "right",
                       "arrowup": "up", "arrowdown": "down", "del": "delete"]
        let named = aliases[lower] ?? lower
        if let key = Surface.named[named], let scalar = UnicodeScalar(key.character) {
            code = key.code
            characters = String(Character(scalar))
            unmodified = characters
            if key.character >= 0xF700 { flags.insert(.function) }
            if (123...126).contains(key.code) { flags.insert(.numericPad) }
        } else if let first = (named == " " ? " " : name).first, (named == " " ? 1 : name.count) == 1 {
            let small = Character(first.lowercased())
            code = Surface.letterCodes[small] ?? 0
            unmodified = String(small)
            if first.isUppercase { flags.insert(.shift) }
            if mods.contains(.control), let ascii = small.asciiValue, (97...122).contains(ascii) {
                characters = String(Character(UnicodeScalar(ascii - 96)))
            } else {
                characters = String(first)
            }
        } else {
            return
        }
        let window = browser.window
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: unmodified,
                                          isARepeat: false, keyCode: code),
              let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: flags,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: characters, charactersIgnoringModifiers: unmodified,
                                        isARepeat: false, keyCode: code) else { return }
        // The app is never active, so ⌘ shortcuts go to the menu first, as
        // AppKit would offer them to an app in front.
        if flags.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: down) == true { return }
        window.sendEvent(down)
        window.sendEvent(up)
    }

    func type(_ text: String) {
        for character in text {
            switch character {
            case "\n", "\r": key("enter", mods: [])
            case "\t": key("tab", mods: [])
            default:
                guard let browser else { return }
                let string = String(character)
                let small = Character(string.lowercased())
                let code = Surface.letterCodes[small] ?? 0
                let flags: NSEvent.ModifierFlags = character.isUppercase ? .shift : []
                let window = browser.window
                if let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               characters: string, charactersIgnoringModifiers: string,
                                               isARepeat: false, keyCode: code),
                   let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             characters: string, charactersIgnoringModifiers: string,
                                             isARepeat: false, keyCode: code) {
                    window.sendEvent(down)
                    window.sendEvent(up)
                }
            }
        }
    }

    // MARK: Screenshots

    struct ShotError: Error { let message: String }

    static func shotDirectory() -> URL {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home + "/Library/Caches/leaf/browser/shots", isDirectory: true)
    }

    /// The page as it shows now, as a PNG, with `marks` (CSS pixels in the
    /// viewport) outlined and numbered from 1. Shots older than a day go.
    func screenshot(marks: [CGRect?], to path: URL?, done: @escaping (Result<[String: Any], ShotError>) -> Void) {
        guard let web = browser?.web else { done(.failure(ShotError(message: "The browser pane is closing."))); return }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        web.takeSnapshot(with: configuration) { image, error in
            guard let image, let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                done(.failure(ShotError(message: "WebKit couldn't take the picture (\(error?.localizedDescription ?? "no image")).")))
                return
            }
            let zoom = web.pageZoom * web.magnification
            let scale = CGFloat(source.width) / max(web.bounds.width, 1)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: source.width, pixelsHigh: source.height,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: rep) else {
                done(.failure(ShotError(message: "leaf couldn't draw the picture.")))
                return
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            let height = CGFloat(source.height)
            context.cgContext.draw(source, in: CGRect(x: 0, y: 0, width: CGFloat(source.width), height: height))
            for (index, mark) in marks.enumerated() {
                guard let mark else { continue }
                let pixels = CGRect(x: mark.minX * zoom * scale, y: height - mark.maxY * zoom * scale,
                                    width: mark.width * zoom * scale, height: mark.height * zoom * scale)
                let accent = NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
                accent.setStroke()
                let outline = NSBezierPath(rect: pixels.insetBy(dx: -2 * scale, dy: -2 * scale))
                outline.lineWidth = 3 * scale
                outline.stroke()
                let label = "\(index + 1)" as NSString
                let font = NSFont.boldSystemFont(ofSize: 13 * scale)
                let size = label.size(withAttributes: [.font: font])
                let badge = NSRect(x: max(0, pixels.minX - 2 * scale), y: min(height - size.height - 4 * scale, pixels.maxY + 2 * scale),
                                   width: size.width + 10 * scale, height: size.height + 4 * scale)
                accent.setFill()
                NSBezierPath(roundedRect: badge, xRadius: 4 * scale, yRadius: 4 * scale).fill()
                label.draw(at: NSPoint(x: badge.minX + 5 * scale, y: badge.minY + 2 * scale),
                           withAttributes: [.font: font, .foregroundColor: NSColor.white])
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let png = rep.representation(using: .png, properties: [:]) else {
                done(.failure(ShotError(message: "leaf couldn't encode the picture.")))
                return
            }
            let directory = BrowserAgent.shotDirectory()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            BrowserAgent.prune(directory)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let file = path ?? directory.appendingPathComponent("page-\(stamp)-\(Int.random(in: 1000...9999)).png")
            do {
                try png.write(to: file)
            } catch {
                done(.failure(ShotError(message: "leaf couldn't save the picture to \(file.path) (\(error.localizedDescription)).")))
                return
            }
            done(.success([
                "path": file.path,
                "pixels": [source.width, source.height],
                // Screenshot pixels per CSS pixel, to turn a spot in the picture into `x y` for a click.
                "scale": Double(zoom * scale),
            ]))
        }
    }

    static func prune(_ directory: URL) {
        let old = Date().addingTimeInterval(-24 * 3600)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < old { try? FileManager.default.removeItem(at: file) }
        }
    }
}
