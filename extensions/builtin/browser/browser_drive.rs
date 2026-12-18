//! `leaf browser snapshot | click | drag | key | eval | console | screenshot …`:
//! how an agent reads and drives the WebKit browser open in a Rex pane.
//!
//! Each command is one JSON request to the pane's Unix socket
//! (`~/Library/Caches/leaf/browser/<pane>.sock`, served by
//! `src/browser/agent.swift`) and prints its answer. Points are CSS pixels
//! from the viewport's top left, or an `@ref` from the last snapshot, or a
//! CSS selector.

use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use serde_json::{Map, Value, json};

/// The words `leaf browser` takes as commands rather than an address.
pub const COMMANDS: &[&str] = &[
    "panes",
    "info",
    "open",
    "back",
    "forward",
    "reload",
    "snapshot",
    "screenshot",
    "console",
    "eval",
    "click",
    "dblclick",
    "rightclick",
    "hover",
    "drag",
    "mouse",
    "scroll",
    "key",
    "type",
    "fill",
    "wait",
];

pub const USAGE: &str = "Usage: leaf browser <command> [--pane KEY] …
  panes                          list the browser panes an agent can drive
  info                           the page's title, address and viewport size
  open <url> | back | forward | reload
  snapshot [-i] [--selector CSS] the page as a list of elements; -i keeps only what can be acted on
  screenshot [PATH]              save a PNG of the page and print its path
  console [--since N] [--errors] [--clear]   what the page logged
  eval <js>                      run JavaScript in the page and print the result
  click <target> [--button left|right|middle] [--count N]
  dblclick <target> | rightclick <target> | hover <target>
  drag <point> <point> [<point> …] [--button B] [--duration MS] [--steps N]
  mouse move <x> <y> | mouse down [button] | mouse up [button] | mouse wheel <dy> [dx]
  scroll <dy> [dx] [--at <target>]
  key <chord> …                  such as enter, esc, tab, cmd+a, shift+left
  type <text> | fill <target> <text>
  wait <ms> | wait --text T | --selector CSS | --js EXPR | --load [--timeout MS]
A target is @e3 from the last snapshot, x y in CSS pixels, x,y or a CSS selector.
A point in a drag is x,y, @e3 or a CSS selector.
--mods shift,alt,ctrl,cmd holds modifier keys for a click, drag, scroll or mouse event.";

/// Runs `leaf browser <command>` when the first argument is one; `None`
/// leaves `args` to the browser itself.
pub fn run(args: &[String]) -> Option<ExitCode> {
    let first = args.first()?;
    if first == "help" && args.len() == 1 {
        println!("{USAGE}");
        return Some(ExitCode::SUCCESS);
    }
    if !COMMANDS.contains(&first.as_str()) {
        return None;
    }
    Some(match drive(args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(Problem::Usage(message)) => {
            eprintln!("leaf: {message}\n\n{USAGE}");
            ExitCode::from(2)
        }
        Err(Problem::Failed(message)) => {
            eprintln!("leaf: {message}");
            ExitCode::FAILURE
        }
    })
}

#[derive(Debug, PartialEq)]
enum Problem {
    Usage(String),
    Failed(String),
}

/// A command line split into its words and its `--flags`.
#[derive(Debug, Default)]
struct Args {
    words: Vec<String>,
    flags: Map<String, Value>,
}

/// Flags that stand alone; every other flag takes the next word.
const SWITCHES: &[&str] = &["i", "interactive", "errors", "clear", "json", "load"];

impl Args {
    fn parse(args: &[String]) -> Result<Self, Problem> {
        let mut out = Args::default();
        let mut index = 0;
        while index < args.len() {
            let arg = &args[index];
            let name = arg
                .strip_prefix("--")
                .or_else(|| arg.strip_prefix('-').filter(|rest| *rest == "i"));
            match name {
                // A lone `-` or a negative number is a word, as in `scroll -400`.
                Some(name)
                    if !name.is_empty() && !name.starts_with(|c: char| c.is_ascii_digit()) =>
                {
                    let (name, inline) = match name.split_once('=') {
                        Some((name, value)) => (name, Some(value.to_owned())),
                        None => (name, None),
                    };
                    if SWITCHES.contains(&name) {
                        out.flags.insert(name.to_owned(), Value::Bool(true));
                    } else {
                        let value = match inline {
                            Some(value) => value,
                            None => {
                                index += 1;
                                args.get(index).cloned().ok_or_else(|| {
                                    Problem::Usage(format!("`--{name}` needs a value."))
                                })?
                            }
                        };
                        out.flags.insert(name.to_owned(), Value::String(value));
                    }
                }
                _ => out.words.push(arg.clone()),
            }
            index += 1;
        }
        Ok(out)
    }

    fn flag(&self, name: &str) -> Option<&str> {
        self.flags.get(name).and_then(Value::as_str)
    }

    fn switch(&self, name: &str) -> bool {
        self.flags
            .get(name)
            .is_some_and(|v| v == &Value::Bool(true))
    }

    fn number(&self, name: &str) -> Result<Option<f64>, Problem> {
        self.flag(name)
            .map(|text| {
                text.parse::<f64>()
                    .map_err(|_| Problem::Usage(format!("`--{name}` takes a number, not {text}.")))
            })
            .transpose()
    }

    fn mods(&self) -> Value {
        let mods: Vec<Value> = self
            .flag("mods")
            .unwrap_or("")
            .split([',', '+'])
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .map(|m| Value::String(m.to_lowercase()))
            .collect();
        Value::Array(mods)
    }
}

fn number(text: &str) -> Option<f64> {
    text.trim().parse::<f64>().ok().filter(|n| n.is_finite())
}

/// `x,y` as a pair of numbers.
fn pair(text: &str) -> Option<[f64; 2]> {
    let (x, y) = text.split_once(',')?;
    Some([number(x)?, number(y)?])
}

/// Where a command acts, from its words: `@e3`, `x y`, `x,y` or a selector.
fn target(words: &[String]) -> Result<Map<String, Value>, Problem> {
    let mut out = Map::new();
    match words {
        [x, y] if number(x).is_some() && number(y).is_some() => {
            out.insert("x".into(), json!(number(x)));
            out.insert("y".into(), json!(number(y)));
        }
        [one] => {
            if let Some(reference) = one.strip_prefix('@') {
                out.insert("ref".into(), json!(reference));
            } else if let Some([x, y]) = pair(one) {
                out.insert("x".into(), json!(x));
                out.insert("y".into(), json!(y));
            } else {
                out.insert("selector".into(), json!(one));
            }
        }
        [] => {
            return Err(Problem::Usage(
                "Say where: @e3, x y, x,y or a CSS selector.".into(),
            ));
        }
        _ => {
            return Err(Problem::Usage(
                "One target at a time: @e3, x y, x,y or a CSS selector.".into(),
            ));
        }
    }
    Ok(out)
}

/// The request a command line makes, or `None` for `panes`.
fn request(args: &[String]) -> Result<Value, Problem> {
    let (command, rest) = args.split_first().expect("a command");
    let parsed = Args::parse(rest)?;
    let words = &parsed.words;
    let mut request = Map::new();
    request.insert("op".into(), json!(command));
    match command.as_str() {
        "info" | "back" | "forward" | "reload" => {}
        "open" => {
            let [url] = words.as_slice() else {
                return Err(Problem::Usage(
                    "`leaf browser open` takes one address.".into(),
                ));
            };
            request.insert("url".into(), json!(url));
        }
        "snapshot" => {
            request.insert(
                "interactive".into(),
                json!(parsed.switch("i") || parsed.switch("interactive")),
            );
            if let Some(selector) = parsed.flag("selector") {
                request.insert("selector".into(), json!(selector));
            }
            if let Some(limit) = parsed.number("limit")? {
                request.insert("limit".into(), json!(limit as i64));
            }
        }
        "screenshot" => {
            if let [path] = words.as_slice() {
                let path = PathBuf::from(path);
                let path = if path.is_absolute() {
                    path
                } else {
                    std::env::current_dir()
                        .map_err(|e| {
                            Problem::Failed(format!("couldn't read this directory ({e})."))
                        })?
                        .join(path)
                };
                request.insert("path".into(), json!(path));
            }
        }
        "console" => {
            if let Some(since) = parsed.number("since")? {
                request.insert("since".into(), json!(since as i64));
            }
            if parsed.switch("errors") {
                request.insert("levels".into(), json!(["error", "warn"]));
            } else if let Some(levels) = parsed.flag("level") {
                let levels: Vec<&str> = levels.split(',').map(str::trim).collect();
                request.insert("levels".into(), json!(levels));
            }
            request.insert("clear".into(), json!(parsed.switch("clear")));
        }
        "eval" => {
            if words.is_empty() {
                return Err(Problem::Usage("`leaf browser eval` needs a script.".into()));
            }
            request.insert("js".into(), json!(words.join(" ")));
        }
        "click" | "dblclick" | "rightclick" | "hover" => {
            request.extend(target(words)?);
            if let Some(button) = parsed.flag("button") {
                request.insert("button".into(), json!(button));
            }
            if let Some(count) = parsed.number("count")? {
                request.insert("count".into(), json!(count as i64));
            }
        }
        "drag" => {
            if words.len() < 2 {
                return Err(Problem::Usage(
                    "A drag needs at least two points, such as `leaf browser drag 400,300 600,300`.".into(),
                ));
            }
            let points: Vec<Value> = words
                .iter()
                .map(|word| match pair(word) {
                    Some(point) => json!(point),
                    None => json!(word),
                })
                .collect();
            request.insert("points".into(), Value::Array(points));
            if let Some(button) = parsed.flag("button") {
                request.insert("button".into(), json!(button));
            }
            let duration = parsed.number("duration")?.unwrap_or(500.0);
            request.insert("duration_ms".into(), json!(duration));
            request.insert("timeout_ms".into(), json!(duration));
            if let Some(steps) = parsed.number("steps")? {
                request.insert("steps".into(), json!(steps as i64));
            }
        }
        "mouse" => {
            let Some((action, rest)) = words.split_first() else {
                return Err(Problem::Usage(
                    "`leaf browser mouse` takes move, down, up or wheel.".into(),
                ));
            };
            request.insert("action".into(), json!(action));
            match (action.as_str(), rest) {
                ("move", [x, y]) if number(x).is_some() && number(y).is_some() => {
                    request.insert("x".into(), json!(number(x)));
                    request.insert("y".into(), json!(number(y)));
                }
                ("move", [point]) if pair(point).is_some() => {
                    let [x, y] = pair(point).expect("checked");
                    request.insert("x".into(), json!(x));
                    request.insert("y".into(), json!(y));
                }
                ("down" | "up", []) => {}
                ("down" | "up", [button]) => {
                    request.insert("button".into(), json!(button));
                }
                ("wheel", [dy]) if number(dy).is_some() => {
                    request.insert("dy".into(), json!(number(dy)));
                }
                ("wheel", [dy, dx]) if number(dy).is_some() && number(dx).is_some() => {
                    request.insert("dy".into(), json!(number(dy)));
                    request.insert("dx".into(), json!(number(dx)));
                }
                _ => {
                    return Err(Problem::Usage(
                        "Use `mouse move X Y`, `mouse down [left|right|middle]`, `mouse up [button]` or `mouse wheel DY [DX]`.".into(),
                    ));
                }
            }
        }
        "scroll" => {
            let (dy, dx) = match words.as_slice() {
                [dy] => (number(dy), Some(0.0)),
                [dy, dx] => (number(dy), number(dx)),
                _ => (None, None),
            };
            let (Some(dy), Some(dx)) = (dy, dx) else {
                return Err(Problem::Usage(
                    "`leaf browser scroll` takes how far down in CSS pixels, then how far right: `scroll 400` or `scroll 0 200`.".into(),
                ));
            };
            request.insert("dy".into(), json!(dy));
            request.insert("dx".into(), json!(dx));
            if let Some(at) = parsed.flag("at") {
                let words: Vec<String> = at.split_whitespace().map(str::to_owned).collect();
                request.extend(target(&words)?);
            }
        }
        "key" => {
            if words.is_empty() {
                return Err(Problem::Usage(
                    "`leaf browser key` needs a key, such as `enter` or `cmd+a`.".into(),
                ));
            }
            request.insert("keys".into(), json!(words));
        }
        "type" => {
            if words.is_empty() {
                return Err(Problem::Usage(
                    "`leaf browser type` needs the text to type.".into(),
                ));
            }
            request.insert("text".into(), json!(words.join(" ")));
        }
        "fill" => {
            let Some((spot, text)) = words.split_first() else {
                return Err(Problem::Usage(
                    "`leaf browser fill` takes a target and the text, such as `fill @e3 hello`."
                        .into(),
                ));
            };
            request.extend(target(std::slice::from_ref(spot))?);
            request.insert("text".into(), json!(text.join(" ")));
        }
        "wait" => {
            let timeout = parsed.number("timeout")?.unwrap_or(10_000.0);
            request.insert("timeout_ms".into(), json!(timeout));
            if let Some(text) = parsed.flag("text") {
                request.insert("text".into(), json!(text));
            } else if let Some(selector) = parsed.flag("selector") {
                request.insert("selector".into(), json!(selector));
            } else if let Some(js) = parsed.flag("js") {
                request.insert("js".into(), json!(js));
            } else if let [ms] = words.as_slice() {
                let ms = number(ms).ok_or_else(|| {
                    Problem::Usage(format!("`leaf browser wait` takes milliseconds, not {ms}."))
                })?;
                request.insert("ms".into(), json!(ms));
                request.insert("timeout_ms".into(), json!(ms));
            } else if !parsed.switch("load") {
                return Err(Problem::Usage(
                    "Wait for what: `wait 500`, `--text T`, `--selector CSS`, `--js EXPR` or `--load`.".into(),
                ));
            }
        }
        other => {
            return Err(Problem::Usage(format!(
                "`{other}` isn't a browser command."
            )));
        }
    }
    if parsed.flags.contains_key("mods") {
        request.insert("mods".into(), parsed.mods());
    }
    Ok(Value::Object(request))
}

fn drive(args: &[String]) -> Result<(), Problem> {
    let parsed = Args::parse(&args[1..])?;
    let json_out = parsed.switch("json");
    let pane = parsed.flag("pane").map(str::to_owned).or_else(|| {
        std::env::var("LEAF_BROWSER_PANE")
            .ok()
            .filter(|p| !p.is_empty())
    });
    if args[0] == "panes" {
        return list_panes(json_out);
    }
    let request = request(&strip(args, &["pane", "json"]))?;
    let socket = pick_pane(pane.as_deref())?;
    let answer = ask(&socket, &request)?;
    if json_out {
        println!("{answer}");
        return Ok(());
    }
    print(&args[0], &answer);
    Ok(())
}

/// `args` without the flags only `drive` reads.
fn strip(args: &[String], names: &[&str]) -> Vec<String> {
    let mut out = Vec::new();
    let mut skip = false;
    for arg in args {
        if skip {
            skip = false;
            continue;
        }
        let name = arg.strip_prefix("--").unwrap_or("");
        let (bare, inline) = match name.split_once('=') {
            Some((bare, _)) => (bare, true),
            None => (name, false),
        };
        if names.contains(&bare) {
            skip = !inline && !SWITCHES.contains(&bare);
            continue;
        }
        out.push(arg.clone());
    }
    out
}

fn print(command: &str, answer: &Value) {
    match command {
        "info" | "open" | "back" | "forward" | "reload" => {
            println!("{}", answer["title"].as_str().unwrap_or(""));
            println!("{}", answer["url"].as_str().unwrap_or(""));
            if let Some([w, h]) = answer["viewport"].as_array().map(|v| {
                [
                    v.first().and_then(Value::as_f64),
                    v.get(1).and_then(Value::as_f64),
                ]
            }) {
                println!(
                    "viewport {}×{} CSS pixels",
                    w.unwrap_or(0.0),
                    h.unwrap_or(0.0)
                );
            }
        }
        "snapshot" => {
            println!("Page: {}", answer["title"].as_str().unwrap_or(""));
            println!("Address: {}", answer["url"].as_str().unwrap_or(""));
            let size = &answer["viewport"];
            let scroll = &answer["scroll"];
            println!(
                "Viewport: {}×{} CSS pixels, scrolled to {},{}",
                size[0], size[1], scroll[0], scroll[1]
            );
            for line in answer["lines"].as_array().into_iter().flatten() {
                println!("{}", line.as_str().unwrap_or(""));
            }
            if answer["truncated"].as_bool() == Some(true) {
                println!(
                    "… cut short. Narrow it with --selector, or use -i for only what can be acted on."
                );
            }
        }
        "screenshot" => {
            println!("{}", answer["path"].as_str().unwrap_or(""));
            let pixels = &answer["pixels"];
            println!(
                "{}×{} pixels, {} pixels per CSS pixel",
                pixels[0],
                pixels[1],
                answer["scale"]
                    .as_f64()
                    .map(|s| format!("{s:.2}"))
                    .unwrap_or_default()
            );
        }
        "console" => {
            for line in answer["lines"].as_array().into_iter().flatten() {
                println!(
                    "#{} {} {:5} {}",
                    line["seq"],
                    line["time"].as_str().unwrap_or(""),
                    line["level"].as_str().unwrap_or(""),
                    clip(line["text"].as_str().unwrap_or(""))
                );
            }
            eprintln!(
                "(the newest is #{}; `leaf browser console --since {}` shows only what comes after)",
                answer["last"], answer["last"]
            );
        }
        "eval" => {
            if let Some(json) = answer["json"].as_str() {
                println!("{json}");
            } else if let Some(text) = answer["text"].as_str() {
                println!("{text}");
            } else {
                println!("undefined");
            }
        }
        _ => {}
    }
}

fn socket_dir() -> Result<PathBuf, Problem> {
    let home = std::env::var_os("HOME").ok_or_else(|| {
        Problem::Failed("HOME is unset, so leaf can't find the browser panes.".into())
    })?;
    Ok(PathBuf::from(home).join("Library/Caches/leaf/browser"))
}

/// The panes listening now, by key. A socket nobody answers on is left by
/// a pane that crashed, and goes.
fn live_panes() -> Result<Vec<(String, PathBuf)>, Problem> {
    let dir = socket_dir()?;
    let mut panes = Vec::new();
    for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
        let path = entry.path();
        let Some(key) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".sock"))
        else {
            continue;
        };
        if connect(&path).is_ok() {
            panes.push((key.to_owned(), path));
        } else {
            let _ = std::fs::remove_file(&path);
        }
    }
    panes.sort();
    Ok(panes)
}

fn pick_pane(wanted: Option<&str>) -> Result<PathBuf, Problem> {
    let panes = live_panes()?;
    if let Some(wanted) = wanted {
        return panes
            .into_iter()
            .find(|(key, _)| key == wanted || wanted.ends_with(key.as_str()))
            .map(|(_, path)| path)
            .ok_or_else(|| {
                Problem::Failed(format!(
                    "No browser pane {wanted} is open. Run `leaf browser panes` to see which are."
                ))
            });
    }
    match panes.len() {
        0 => Err(Problem::Failed(
            "No leaf browser is open for an agent to drive. Open one with `leaf browser --overlay <url>` or `leaf browser --webkit <url>` in a Rex pane, then try again.".into(),
        )),
        1 => Ok(panes.into_iter().next().expect("one").1),
        _ => {
            let listing: Vec<String> = panes
                .iter()
                .map(|(key, path)| {
                    let page = ask(path, &json!({"op": "info"}))
                        .map(|info| format!("{}  {}", info["title"].as_str().unwrap_or(""), info["url"].as_str().unwrap_or("")))
                        .unwrap_or_default();
                    format!("  {key}  {page}")
                })
                .collect();
            Err(Problem::Failed(format!(
                "{} browser panes are open. Say which with --pane:\n{}",
                panes.len(),
                listing.join("\n")
            )))
        }
    }
}

fn list_panes(json_out: bool) -> Result<(), Problem> {
    let panes = live_panes()?;
    if panes.is_empty() {
        eprintln!(
            "No leaf browser is open. Open one with `leaf browser --overlay <url>` in a Rex pane."
        );
        return Ok(());
    }
    for (key, path) in panes {
        let info = ask(&path, &json!({"op": "info"})).unwrap_or(Value::Null);
        if json_out {
            println!("{}", json!({"pane": key, "info": info}));
        } else {
            println!(
                "{key}  {}  {}",
                info["title"].as_str().unwrap_or(""),
                info["url"].as_str().unwrap_or("")
            );
        }
    }
    Ok(())
}

#[cfg(unix)]
fn connect(path: &std::path::Path) -> std::io::Result<std::os::unix::net::UnixStream> {
    std::os::unix::net::UnixStream::connect(path)
}

#[cfg(not(unix))]
fn connect(_: &std::path::Path) -> std::io::Result<std::fs::File> {
    Err(std::io::Error::other("the browser pane runs on macOS only"))
}

/// One request to the pane at `socket`, and its answer.
fn ask(socket: &std::path::Path, request: &Value) -> Result<Value, Problem> {
    use std::io::{Read, Write};
    let mut stream = connect(socket).map_err(|e| {
        Problem::Failed(format!(
            "The browser pane stopped listening ({e}). Nothing was sent. Run `leaf browser panes` to see which are open."
        ))
    })?;
    let waits = request["timeout_ms"].as_f64().unwrap_or(0.0) / 1000.0;
    #[cfg(unix)]
    let _ = stream.set_read_timeout(Some(Duration::from_secs_f64(waits.min(120.0) + 20.0)));
    #[cfg(not(unix))]
    let _ = (waits, Duration::ZERO);
    let mut line = serde_json::to_vec(request).map_err(|e| Problem::Failed(e.to_string()))?;
    line.push(b'\n');
    stream.write_all(&line).map_err(|e| {
        Problem::Failed(format!(
            "The browser pane stopped listening ({e}). Nothing was sent."
        ))
    })?;
    let mut reply = String::new();
    stream.read_to_string(&mut reply).map_err(|e| {
        Problem::Failed(format!(
            "The browser pane didn't answer ({e}). The action may or may not have happened; run `leaf browser screenshot` to check."
        ))
    })?;
    let reply: Value = serde_json::from_str(reply.trim()).map_err(|e| {
        Problem::Failed(format!(
            "The browser pane answered with something leaf couldn't read ({e}). Close the pane and open it again, so it matches this leaf."
        ))
    })?;
    if let Some(message) = reply["failed"]["message"].as_str() {
        return Err(Problem::Failed(message.to_owned()));
    }
    Ok(reply.get("ok").cloned().unwrap_or(Value::Null))
}

/// Longest console line `leaf browser console` prints. Pages log whole
/// documents at times (an Apollo error URL is 4,000 characters); `--json`
/// keeps every character.
const CONSOLE_LINE: usize = 600;

fn clip(text: &str) -> String {
    let count = text.chars().count();
    if count <= CONSOLE_LINE {
        return text.to_string();
    }
    let kept: String = text.chars().take(CONSOLE_LINE).collect();
    format!(
        "{kept}… ({} more characters; `--json` shows all)",
        count - CONSOLE_LINE
    )
}

#[cfg(test)]
mod tests {
    #[test]
    fn long_console_lines_are_clipped_and_say_how_to_see_the_rest() {
        let long = "x".repeat(CONSOLE_LINE + 25);
        let shown = clip(&long);
        assert!(shown.starts_with(&"x".repeat(CONSOLE_LINE)));
        assert!(shown.ends_with("(25 more characters; `--json` shows all)"));
        assert_eq!(clip("short"), "short");
    }

    use super::*;

    fn words(line: &str) -> Vec<String> {
        line.split_whitespace().map(str::to_owned).collect()
    }

    #[test]
    fn a_ref_a_pair_and_two_numbers_all_name_a_point() {
        assert_eq!(request(&words("click @e3")).unwrap()["ref"], "e3");
        let pair = request(&words("click 10,20")).unwrap();
        assert_eq!(
            (pair["x"].as_f64(), pair["y"].as_f64()),
            (Some(10.0), Some(20.0))
        );
        let two = request(&words("hover 10 20")).unwrap();
        assert_eq!(
            (two["x"].as_f64(), two["y"].as_f64()),
            (Some(10.0), Some(20.0))
        );
        assert_eq!(request(&words("click .save")).unwrap()["selector"], ".save");
    }

    #[test]
    fn a_drag_keeps_its_points_in_order_with_modifiers_and_timing() {
        let drag = request(&words(
            "drag 500,500 @e4 450,480 --mods shift,alt --duration 800",
        ))
        .unwrap();
        assert_eq!(
            drag["points"],
            json!([[500.0, 500.0], "@e4", [450.0, 480.0]])
        );
        assert_eq!(drag["mods"], json!(["shift", "alt"]));
        assert_eq!(drag["duration_ms"], json!(800.0));
        assert_eq!(drag["timeout_ms"], json!(800.0));
    }

    #[test]
    fn a_drag_with_one_point_is_a_usage_error() {
        assert!(matches!(
            request(&words("drag 1,2")),
            Err(Problem::Usage(_))
        ));
    }

    #[test]
    fn negative_numbers_are_words_not_flags() {
        let scroll = request(&words("scroll -400")).unwrap();
        assert_eq!(scroll["dy"], json!(-400.0));
        assert_eq!(scroll["dx"], json!(0.0));
    }

    #[test]
    fn mouse_takes_one_event_at_a_time() {
        let down = request(&words("mouse down right --mods ctrl")).unwrap();
        assert_eq!(
            (down["action"].as_str(), down["button"].as_str()),
            (Some("down"), Some("right"))
        );
        assert_eq!(down["mods"], json!(["ctrl"]));
        let wheel = request(&words("mouse wheel 120 -30")).unwrap();
        assert_eq!(
            (wheel["dy"].as_f64(), wheel["dx"].as_f64()),
            (Some(120.0), Some(-30.0))
        );
        assert!(matches!(
            request(&words("mouse jump")),
            Err(Problem::Usage(_))
        ));
    }

    #[test]
    fn snapshot_reads_the_interactive_switch_and_a_selector() {
        let snap = request(&words("snapshot -i --selector main")).unwrap();
        assert_eq!(snap["interactive"], json!(true));
        assert_eq!(snap["selector"], "main");
    }

    #[test]
    fn the_pane_and_json_flags_stay_out_of_the_request() {
        let args = words("click @e2 --pane abc --json");
        assert_eq!(strip(&args, &["pane", "json"]), words("click @e2"));
        assert_eq!(
            strip(&words("info --pane=abc"), &["pane", "json"]),
            words("info")
        );
    }

    #[test]
    fn an_address_is_not_a_command() {
        assert!(run(&words("example.org")).is_none());
        assert!(run(&words("http://localhost:3000")).is_none());
    }
}
