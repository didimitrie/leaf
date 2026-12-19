// The scripts leaf runs in the browser's pages: pointing at elements on any
// page, keeping the page's console for the agent, and reading the page as a
// list of elements with refs (`leaf browser snapshot`).
//
// They run in the page's own world, because the components behind an element
// (Vue's `__vueParentComponent`, React's fiber, Svelte's `__svelte_meta`) are
// expandos only that world can see. A page can therefore read and replace
// them. Nothing they post can reach the agent by itself: a pick still needs
// the person's own click, and console lines go to the agent only when it
// asks for them, as quoted page output.

enum PageScripts {
    /// Installed at document start. Keeps `console.*`, uncaught errors,
    /// failed loads, unhandled rejections and WebGPU errors, and posts each
    /// to the `leafConsole` handler.
    static let console = #"""
    (() => {
      if (window.__leafConsole) return;
      window.__leafConsole = true;
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.leafConsole;
      if (!handler) return;
      let second = 0, count = 0, dropped = 0;
      const post = (level, text) => {
        const now = Date.now();
        if (now - second > 1000) {
          if (dropped) { try { handler.postMessage({ level: "warn", text: dropped + " console messages dropped (more than 300 a second)" }); } catch (_) {} }
          second = now; count = 0; dropped = 0;
        }
        if (++count > 300) { dropped++; return; }
        try { handler.postMessage({ level, text: String(text).slice(0, 8000) }); } catch (_) {}
      };
      const show = (value) => {
        if (value === undefined) return "undefined";
        if (value === null) return "null";
        const type = typeof value;
        if (type === "string") return value;
        if (type === "function") return "[function " + (value.name || "anonymous") + "]";
        if (type !== "object") return String(value);
        if (value instanceof Error) {
          const head = value.name + ": " + value.message;
          return value.stack ? (value.stack.includes(value.message) ? value.stack : head + "\n" + value.stack) : head;
        }
        if (typeof Element !== "undefined" && value instanceof Element) {
          return "<" + value.tagName.toLowerCase() + (value.id ? "#" + value.id : "") + ">";
        }
        const seen = new WeakSet();
        try {
          return JSON.stringify(value, (key, item) => {
            if (typeof item === "bigint") return String(item);
            if (item && typeof item === "object") {
              if (seen.has(item)) return "[circular]";
              seen.add(item);
            }
            return item;
          }) ?? Object.prototype.toString.call(value);
        } catch (_) {
          return Object.prototype.toString.call(value);
        }
      };
      const join = (args) => {
        args = Array.from(args);
        // `%c` styles say nothing to a reader of text.
        if (typeof args[0] === "string" && args[0].includes("%c")) {
          const styles = (args[0].match(/%c/g) || []).length;
          args = [args[0].replace(/%c/g, "")].concat(args.slice(1 + styles));
        }
        return args.map(show).join(" ");
      };
      for (const level of ["log", "info", "warn", "error", "debug", "trace"]) {
        const original = console[level];
        if (typeof original !== "function") continue;
        console[level] = function (...args) {
          post(level === "trace" ? "debug" : level, join(args));
          return original.apply(this, args);
        };
      }
      const assert = console.assert;
      console.assert = function (condition, ...args) {
        if (!condition) post("error", "Assertion failed: " + join(args));
        return assert.apply(this, [condition, ...args]);
      };
      window.addEventListener("error", (event) => {
        const target = event.target;
        if (target && target !== window && target.tagName) {
          post("error", "Failed to load " + (target.currentSrc || target.src || target.href || "<" + target.tagName.toLowerCase() + ">"));
          return;
        }
        const where = event.filename ? " (" + event.filename + ":" + event.lineno + ":" + event.colno + ")" : "";
        const stack = event.error && event.error.stack ? "\n" + event.error.stack : "";
        post("error", "Uncaught " + event.message + where + stack);
      }, true);
      window.addEventListener("unhandledrejection", (event) => post("error", "Unhandled rejection: " + show(event.reason)));
      // WebGPU validation errors never reach the console API; the device's
      // own event is the only place a page can see them.
      if (window.GPUAdapter && GPUAdapter.prototype.requestDevice) {
        const request = GPUAdapter.prototype.requestDevice;
        GPUAdapter.prototype.requestDevice = async function (...args) {
          const device = await request.apply(this, args);
          try {
            device.addEventListener("uncapturederror", (event) => post("error", "WebGPU: " + (event.error && event.error.message)));
            device.lost.then((info) => post("warn", "WebGPU device lost (" + info.reason + "): " + info.message));
          } catch (_) {}
          return device;
        };
      }
    })();
    """#

    /// Installs the picker (once per document) and starts pointing. A click
    /// picks the element under the pointer and stops; shift+click picks and
    /// goes on. `↑` and `↓` move to the parent and back, `esc` stops.
    static let picker = #"""
    (() => {
      const post = (message) => window.webkit.messageHandlers.leaf.postMessage(message);
      if (!window.__leafPick) {
        const top = "2147483647";
        const box = document.createElement("div");
        const tag = document.createElement("div");
        box.style.cssText = "position:fixed;pointer-events:none;z-index:" + top + ";border:2px solid #3b82f6;background:rgba(59,130,246,.12);border-radius:3px;display:none;box-sizing:border-box;";
        tag.style.cssText = "position:fixed;pointer-events:none;z-index:" + top + ";font:11px/18px -apple-system,system-ui,sans-serif;color:#fff;background:#3b82f6;padding:0 6px;border-radius:4px;display:none;white-space:nowrap;";
        // Select picks elements; Region drags a rectangle. The switch sits
        // at the top of the page while pointing, with `s` and `r` as keys.
        const modes = document.createElement("div");
        modes.style.cssText = "position:fixed;top:10px;left:50%;transform:translateX(-50%);z-index:" + top + ";display:flex;gap:2px;padding:3px;border-radius:9px;background:rgba(24,24,27,.92);box-shadow:0 4px 14px rgba(0,0,0,.25);font:12px/1 -apple-system,system-ui,sans-serif;";
        const modeButtons = {};
        for (const [key, name] of [["select", "Select"], ["region", "Region"]]) {
          const button = document.createElement("button");
          button.textContent = name;
          button.style.cssText = "all:unset;cursor:default;padding:6px 12px;border-radius:6px;color:#e4e4e7;";
          modeButtons[key] = button;
          modes.append(button);
        }
        let mode = "select";
        let drag = null;
        const setMode = (next) => {
          mode = next;
          for (const [key, button] of Object.entries(modeButtons)) {
            button.style.background = key === mode ? "rgba(59,130,246,.35)" : "transparent";
          }
          show(null);
        };
        const onBar = (event) => {
          const path = event.composedPath ? event.composedPath() : [event.target];
          return path.includes(modes);
        };
        let active = false;
        let current = null;
        let below = [];
        let next = 1;
        const picked = new Map();
        const cut = (text, limit) => text.length > limit ? text.slice(0, limit) + "…" : text;
        const deepAt = (x, y) => {
          let el = document.elementFromPoint(x, y);
          while (el && el.shadowRoot) {
            const inner = el.shadowRoot.elementFromPoint(x, y);
            if (!inner || inner === el) break;
            el = inner;
          }
          return el;
        };
        const components = (el) => {
          const found = [];
          const add = (framework, name, file) => {
            const last = found[found.length - 1];
            if (!name && !file) return;
            if (last && last.name === name && last.file === file) return;
            found.push({ framework, name: name || "", file: file || "" });
          };
          for (let node = el; node && !found.length; node = node.parentElement) {
            let instance = node.__vueParentComponent;
            if (instance) {
              for (; instance && found.length < 6; instance = instance.parent) {
                const type = instance.type || {};
                const file = type.__file || "";
                add("Vue", type.__name || type.name || (file ? file.split("/").pop().replace(/\.vue$/, "") : ""), file);
              }
            } else if (node.__vue__) {
              for (let vm = node.__vue__; vm && found.length < 6; vm = vm.$parent) {
                const options = vm.$options || {};
                add("Vue", options.name || options._componentTag || "", options.__file || "");
              }
            }
          }
          for (let node = el; node && !found.length; node = node.parentElement) {
            const key = Object.keys(node).find((k) => k.startsWith("__reactFiber$") || k.startsWith("__reactInternalInstance$"));
            if (!key) continue;
            for (let fiber = node[key]; fiber && found.length < 6; fiber = fiber.return) {
              const type = fiber.type;
              if (!type || typeof type === "string") continue;
              const name = type.displayName || type.name || (type.render && (type.render.displayName || type.render.name)) || "";
              const source = fiber._debugSource;
              if (name) add("React", name, source ? source.fileName + ":" + source.lineNumber : "");
            }
          }
          for (let node = el; node && !found.length; node = node.parentElement) {
            const meta = node.__svelte_meta;
            if (meta && meta.loc) add("Svelte", "", meta.loc.file + ":" + meta.loc.line);
          }
          if (!found.length && window.ng && typeof window.ng.getComponent === "function") {
            for (let node = el; node && found.length < 6; node = node.parentElement) {
              try {
                const component = window.ng.getComponent(node);
                if (component) add("Angular", component.constructor.name, "");
              } catch (_) {}
            }
          }
          return found;
        };
        const selector = (el) => {
          const parts = [];
          for (let node = el; node && node.nodeType === 1 && parts.length < 5; node = node.parentElement) {
            if (node.id && document.querySelectorAll("#" + CSS.escape(node.id)).length === 1) {
              parts.unshift("#" + CSS.escape(node.id));
              break;
            }
            let part = node.tagName.toLowerCase();
            const classes = Array.from(node.classList).filter((c) => !/[:\[\]\/]/.test(c)).slice(0, 2);
            if (classes.length) part += "." + classes.map((c) => CSS.escape(c)).join(".");
            const parent = node.parentElement;
            if (parent) {
              const same = Array.from(parent.children).filter((child) => child.tagName === node.tagName);
              if (same.length > 1) part += ":nth-of-type(" + (same.indexOf(node) + 1) + ")";
            }
            parts.unshift(part);
            if (node === document.body) break;
          }
          return parts.join(" > ");
        };
        const openTag = (el) => {
          let text = "<" + el.tagName.toLowerCase();
          for (const attribute of el.attributes) {
            text += " " + attribute.name + (attribute.value === "" ? "" : '="' + cut(attribute.value, 200).replace(/"/g, "&quot;") + '"');
          }
          return text + ">";
        };
        const markup = (el) => {
          const outer = el.outerHTML;
          if (outer.length <= 1500) return outer;
          const text = cut((el.innerText || el.textContent || "").replace(/\s+/g, " ").trim(), 300);
          return openTag(el) + (text || "…") + "</" + el.tagName.toLowerCase() + ">";
        };
        const rectOf = (el) => {
          const r = el.getBoundingClientRect();
          return [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)];
        };
        const describe = (el) => {
          const [x, y, w, h] = rectOf(el);
          const found = components(el);
          let text = markup(el) + "\nselector: " + selector(el) + "\nat: x " + x + ", y " + y + ", " + w + "×" + h + " (CSS pixels in the viewport)";
          if (found.length) {
            text += "\ncomponents (" + found[0].framework + ", innermost first): " +
              found.map((c) => (c.name || "?") + (c.file ? " (" + c.file + ")" : "")).join(" < ");
          }
          const label = found.length && found[0].name ? found[0].name
            : "<" + el.tagName.toLowerCase() + (el.classList[0] ? "." + el.classList[0] : "") + ">";
          // One line for the agent's prompt: tag, its name as a person
          // reads it, and the innermost component with its file.
          const named = cut((el.getAttribute("aria-label") || el.getAttribute("title") || el.getAttribute("alt") ||
            el.getAttribute("placeholder") || el.innerText || el.textContent || "").replace(/\s+/g, " ").trim(), 50);
          let brief = el.tagName.toLowerCase() + (named ? ' "' + named.replace(/"/g, "'") + '"' : "");
          if (found.length && found[0].name) brief += " in " + found[0].name + (found[0].file ? " (" + found[0].file + ")" : "");
          return { text, label, brief };
        };
        const show = (el) => {
          current = el;
          if (!el) { box.style.display = "none"; tag.style.display = "none"; return; }
          const r = el.getBoundingClientRect();
          Object.assign(box.style, { display: "block", left: r.left + "px", top: r.top + "px", width: r.width + "px", height: r.height + "px" });
          tag.textContent = describe(el).label + "  " + Math.round(r.width) + "×" + Math.round(r.height);
          tag.style.display = "block";
          tag.style.left = Math.max(0, r.left) + "px";
          tag.style.top = (r.top > 22 ? r.top - 20 : Math.min(window.innerHeight - 20, r.bottom + 2)) + "px";
        };
        // Pointing stays on after a pick: the card asks for a comment, and
        // the next click adds to the same pick until it's attached.
        const pick = (el) => {
          if (!el) return;
          const id = next++;
          picked.set(id, el);
          const { text, label, brief } = describe(el);
          post({ element: text, label, brief, comment: "", id, rect: rectOf(el) });
        };
        // A region names the smallest element around it for context.
        const pickRegion = (x, y, w, h) => {
          const id = next++;
          const rect = [Math.round(x), Math.round(y), Math.round(w), Math.round(h)];
          picked.set(id, { rect });
          let around = deepAt(x + w / 2, y + h / 2);
          while (around && around !== document.documentElement) {
            const r = around.getBoundingClientRect();
            if (r.left <= x && r.top <= y && r.right >= x + w && r.bottom >= y + h) break;
            around = around.parentElement;
          }
          let text = "a region of the page\nat: x " + rect[0] + ", y " + rect[1] + ", " + rect[2] + "×" + rect[3] + " (CSS pixels in the viewport)";
          let brief = "region " + rect[2] + "×" + rect[3];
          if (around && around !== document.documentElement) {
            const inside = describe(around);
            text += "\ninside this element:\n" + inside.text;
            brief += " in " + inside.brief;
          }
          post({ element: text, label: "region", brief, comment: "", id, rect });
        };
        const swallow = (event) => {
          if (!active) return;
          if (onBar(event)) {
            if (event.type === "click") setMode(event.target === modeButtons.region ? "region" : "select");
            event.preventDefault();
            event.stopImmediatePropagation();
            return;
          }
          if (mode === "region") region(event);
          event.preventDefault();
          event.stopImmediatePropagation();
        };
        const region = (event) => {
          if (event.type === "pointerdown" && event.button === 0) {
            drag = { x: event.clientX, y: event.clientY };
          } else if (event.type === "pointerup" && drag) {
            const x = Math.min(drag.x, event.clientX), y = Math.min(drag.y, event.clientY);
            const w = Math.abs(event.clientX - drag.x), h = Math.abs(event.clientY - drag.y);
            drag = null;
            show(null);
            if (w > 4 && h > 4) pickRegion(x, y, w, h);
          }
        };
        const onMove = (event) => {
          if (!active || onBar(event)) return;
          if (mode === "region") {
            if (!drag) return;
            const x = Math.min(drag.x, event.clientX), y = Math.min(drag.y, event.clientY);
            Object.assign(box.style, { display: "block", left: x + "px", top: y + "px",
              width: Math.abs(event.clientX - drag.x) + "px", height: Math.abs(event.clientY - drag.y) + "px" });
            tag.style.display = "none";
            return;
          }
          below = [];
          show(deepAt(event.clientX, event.clientY));
        };
        const onClick = (event) => {
          if (!active) return;
          const bar = onBar(event);
          swallow(event);
          if (bar || mode === "region") return;
          pick(current || deepAt(event.clientX, event.clientY));
        };
        const onKey = (event) => {
          if (!active) return;
          if (event.key === "Escape") { swallow(event); api.deactivate(); }
          else if ((event.key === "s" || event.key === "r") && !event.metaKey && !event.ctrlKey && !event.altKey) {
            swallow(event); setMode(event.key === "r" ? "region" : "select");
          }
          else if (event.key === "ArrowUp" && current && current.parentElement && current !== document.body) {
            swallow(event); below.push(current); show(current.parentElement);
          } else if (event.key === "ArrowDown" && below.length) { swallow(event); show(below.pop()); }
          else if (event.key === "Enter" && current && mode === "select") { swallow(event); pick(current); }
        };
        const api = {
          activate() {
            if (active) return;
            active = true;
            document.documentElement.append(box, tag, modes);
            setMode(mode);
            window.addEventListener("pointermove", onMove, true);
            for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "dblclick", "contextmenu", "auxclick"]) window.addEventListener(type, swallow, true);
            window.addEventListener("click", onClick, true);
            window.addEventListener("keydown", onKey, true);
            post({ pointing: true });
          },
          deactivate() {
            if (!active) return;
            active = false;
            show(null);
            drag = null;
            box.remove(); tag.remove(); modes.remove();
            window.removeEventListener("pointermove", onMove, true);
            for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "dblclick", "contextmenu", "auxclick"]) window.removeEventListener(type, swallow, true);
            window.removeEventListener("click", onClick, true);
            window.removeEventListener("keydown", onKey, true);
            post({ pointing: false });
          },
          toggle() { active ? api.deactivate() : api.activate(); },
          rects(ids) {
            return ids.map((id) => {
              const el = picked.get(id);
              if (el && el.rect) return el.rect;
              return el && el.isConnected ? rectOf(el) : null;
            });
          },
          forget(ids) { for (const id of ids) picked.delete(id); },
        };
        window.__leafPick = api;
      }
      window.__leafPick.activate();
      return true;
    })();
    """#

    /// Defines `window.__leafSnapshot`, `__leafRef` and `__leafTarget` once
    /// per document. Prepended to each call, so a new page gets them too.
    static let snapshot = #"""
    if (!window.__leafSnapshot) {
      const refs = new Map();
      const ids = new WeakMap();
      let next = 1;
      const refOf = (el) => {
        let ref = ids.get(el);
        if (!ref) { ref = "e" + next++; ids.set(el, ref); }
        refs.set(ref, new WeakRef(el));
        return ref;
      };
      window.__leafRef = (ref) => {
        const held = refs.get(String(ref).replace(/^@/, ""));
        const el = held && held.deref();
        return el && el.isConnected ? el : null;
      };
      const one = (text) => (text || "").replace(/\s+/g, " ").trim();
      const cut = (text, limit) => text.length > limit ? text.slice(0, limit) + "…" : text;
      const inputRole = { button: "button", submit: "button", reset: "button", image: "button", checkbox: "checkbox",
        radio: "radio", range: "slider", number: "spinbutton", search: "searchbox", color: "button", file: "button" };
      const landmarks = { nav: "navigation", main: "main", header: "banner", footer: "contentinfo", aside: "complementary",
        form: "form", dialog: "dialog", ul: "list", ol: "list", li: "listitem", table: "table", tr: "row",
        td: "cell", th: "columnheader", menu: "list", fieldset: "group", details: "group" };
      const interactiveRoles = new Set(["button", "link", "textbox", "searchbox", "checkbox", "radio", "combobox", "slider",
        "spinbutton", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "option", "treeitem", "listbox",
        "clickable", "canvas", "video", "summary", "iframe"]);
      const roleOf = (el) => {
        const explicit = (el.getAttribute("role") || "").split(" ")[0];
        if (explicit && explicit !== "presentation" && explicit !== "none") return explicit;
        const tag = el.tagName.toLowerCase();
        if (tag === "a" && el.hasAttribute("href")) return "link";
        if (tag === "button") return "button";
        if (tag === "input") return inputRole[(el.type || "text").toLowerCase()] || (el.type === "hidden" ? "" : "textbox");
        if (tag === "textarea") return "textbox";
        if (tag === "select") return el.multiple ? "listbox" : "combobox";
        if (/^h[1-6]$/.test(tag)) return "heading";
        if (tag === "img") return "img";
        if (tag === "canvas" || tag === "video" || tag === "summary" || tag === "iframe") return tag;
        if (el.isContentEditable && (!el.parentElement || !el.parentElement.isContentEditable)) return "textbox";
        return landmarks[tag] || "";
      };
      const nameOf = (el, role) => {
        const label = el.getAttribute("aria-label");
        if (label) return one(label);
        const by = el.getAttribute("aria-labelledby");
        if (by) {
          const text = by.split(/\s+/).map((id) => { const target = document.getElementById(id); return target ? target.textContent : ""; }).join(" ");
          if (one(text)) return one(text);
        }
        if (el.labels && el.labels.length) return one(Array.from(el.labels).map((l) => l.textContent).join(" "));
        if (el.alt) return one(el.alt);
        if (role === "textbox" || role === "searchbox" || role === "combobox") return one(el.placeholder || el.title || "");
        const text = one(el.innerText || el.textContent || "");
        if (text) return text;
        return one(el.title || el.getAttribute("data-tooltip") || el.getAttribute("name") || "");
      };
      const hidden = (el, style) => style.display === "none" || style.visibility === "hidden" || style.visibility === "collapse" ||
        el.getAttribute("aria-hidden") === "true" || (el.hidden === true);
      const sized = (rect) => rect.width > 0 && rect.height > 0;
      const box = (rect) => "(" + Math.round(rect.left) + "," + Math.round(rect.top) + " " + Math.round(rect.width) + "×" + Math.round(rect.height) + ")";
      const childrenOf = (el) => {
        if (el.shadowRoot) return Array.from(el.shadowRoot.children);
        if (el.tagName === "SLOT") return el.assignedElements({ flatten: true });
        return Array.from(el.children);
      };
      window.__leafSnapshot = (options) => {
        options = options || {};
        const onlyInteractive = !!options.interactive;
        const limit = options.limit || 1500;
        const lines = [];
        let truncated = false;
        const out = (depth, text) => {
          if (lines.length >= limit) { truncated = true; return; }
          lines.push("  ".repeat(onlyInteractive ? 0 : depth) + "- " + text);
        };
        const walk = (el, depth, parentPointer) => {
          if (truncated) return;
          const style = getComputedStyle(el);
          if (hidden(el, style)) return;
          const rect = el.getBoundingClientRect();
          const role = roleOf(el);
          const pointer = style.cursor === "pointer";
          const focusable = el.tabIndex >= 0 && el.hasAttribute("tabindex") && el.getAttribute("tabindex") !== "-1";
          let shown = role;
          if (!shown && ((pointer && !parentPointer) || focusable || typeof el.onclick === "function")) shown = "clickable";
          const interactive = interactiveRoles.has(shown) && sized(rect) && style.pointerEvents !== "none";
          let nextDepth = depth;
          if (interactive) {
            const name = cut(nameOf(el, shown), 80);
            let line = shown + (name ? ' "' + name.replace(/"/g, "'") + '"' : "") + " [@" + refOf(el) + "]";
            if (el.disabled) line += " [disabled]";
            if (el.checked === true || el.getAttribute("aria-checked") === "true") line += " [checked]";
            if (el.getAttribute("aria-expanded")) line += " [expanded=" + el.getAttribute("aria-expanded") + "]";
            if (el.getAttribute("aria-selected") === "true") line += " [selected]";
            if ((shown === "textbox" || shown === "searchbox" || shown === "combobox" || shown === "spinbutton" || shown === "slider") && "value" in el && el.value !== "") {
              line += ': "' + cut(String(el.value), 80).replace(/"/g, "'") + '"';
            }
            if (onlyInteractive || shown === "canvas" || shown === "video" || shown === "iframe" || shown === "clickable") line += " " + box(rect);
            out(depth, line);
            nextDepth = depth + 1;
            // A native control's insides are its label.
            if (shown !== "clickable" && shown !== "listbox" && shown !== "tab") return;
          } else if (!onlyInteractive && shown && shown !== "clickable") {
            if (shown === "heading") {
              out(depth, 'heading "' + cut(one(el.innerText || el.textContent || ""), 100) + '" [level=' + el.tagName[1] + "]");
              return;
            }
            if (shown === "img") {
              const name = nameOf(el, shown);
              if (name) out(depth, 'img "' + cut(name, 80) + '"');
              return;
            }
            const name = el.getAttribute("aria-label");
            out(depth, shown + (name ? ' "' + cut(one(name), 80) + '"' : ""));
            nextDepth = depth + 1;
          }
          if (!onlyInteractive && !interactive) {
            let text = "";
            for (const node of el.childNodes) if (node.nodeType === 3) text += node.textContent;
            text = one(text);
            if (text && sized(rect)) out(nextDepth, 'text: "' + cut(text, 100).replace(/"/g, "'") + '"');
          }
          for (const child of childrenOf(el)) walk(child, nextDepth, pointer);
        };
        const root = options.selector ? document.querySelector(options.selector) : document.body;
        if (!root) return { error: "Nothing on the page matches " + options.selector + "." };
        walk(root, 0, false);
        return {
          title: document.title,
          url: location.href,
          viewport: [window.innerWidth, window.innerHeight],
          scroll: [Math.round(window.scrollX), Math.round(window.scrollY)],
          lines,
          truncated,
        };
      };
      // Where an action lands: an element's middle, brought into view
      // first. `{ref}` or `{selector}`.
      window.__leafTarget = (spec) => {
        const el = spec.ref ? window.__leafRef(spec.ref) : document.querySelector(spec.selector);
        if (!el) return null;
        let rect = el.getBoundingClientRect();
        if (rect.bottom < 0 || rect.top > window.innerHeight || rect.right < 0 || rect.left > window.innerWidth) {
          el.scrollIntoView({ block: "center", inline: "center" });
          rect = el.getBoundingClientRect();
        }
        const left = Math.max(rect.left, 0), right = Math.min(rect.right, window.innerWidth);
        const topEdge = Math.max(rect.top, 0), bottom = Math.min(rect.bottom, window.innerHeight);
        return {
          x: (left + right) / 2, y: (topEdge + bottom) / 2,
          rect: [rect.left, rect.top, rect.width, rect.height],
          tag: el.tagName.toLowerCase(),
        };
      };
      // `leaf browser fill`: replaces the value the way typing would, so
      // React's and Vue's input listeners see it.
      window.__leafFill = (spec, text) => {
        const el = spec.ref ? window.__leafRef(spec.ref) : document.querySelector(spec.selector);
        if (!el) return "missing";
        el.focus();
        if (el.isContentEditable) {
          el.textContent = text;
        } else {
          const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype
            : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
          const setter = Object.getOwnPropertyDescriptor(proto, "value");
          if (!setter || !("value" in el)) return "not-editable";
          setter.set.call(el, text);
        }
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
        return "ok";
      };
    }
    """#
}
