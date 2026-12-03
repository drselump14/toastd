// toastd: on-screen toasts (hs.alert look) and config-defined indicators,
// as a launchd agent. Replaces Hammerspoon's hs.alert / modetoast / mousekeys
// / shottrvi / securewatch / skhd-reload watcher.
//
// Usage:
//   toast daemon                          run the daemon (launchd does this)
//   toast [show] [-i ID] [-d SECS|inf] [-p POS] [-f FONT] [-s SIZE] TEXT...
//                                         show a toast; -i replaces the toast
//                                         with that id and keeps it up until
//                                         `toast hide ID` (unless -d)
//                                         POS: center (default), top, bottom,
//                                         left, right, top-left, top-right,
//                                         bottom-left, bottom-right, or X,Y
//                                         (0..1 of the screen, 0,0 = top-left)
//   toast hide ID                         close one toast
//   toast clear                           close every toast (not indicators)
//   toast on|off|toggle NAME              an indicator from the config
//   toast set NAME VARIANT|base           swap its variant (only while it is on)
//   toast list                            list indicators and the file of each
//   toast reload                          re-read the config (also on save)
//   toast ping                            exit 0 if the daemon answers
//
// A toast whose text starts with a command word needs `show`: `toast show on air`.
//
// Config: ~/.config/toastd/config.yaml (see config.example.yaml): the default
// toast look, the indicators (text, style, screen border, variants, app
// watch) and the watchers. A broken config is refused and the old one kept.
//
// Drop-in indicators: ~/.config/toastd/indicators.d/*.yaml, so other apps can
// install their own. A file is one indicator named after the file
// (shottr.yaml -> shottr), or `indicators: {name: {...}, ...}` for several.
// Files load in name order; a broken file, or a name that is already taken
// (config.yaml wins), is skipped with a warning and never blocks the rest.
//
// The CLI talks to the daemon over a unix socket and waits for its answer, so
// commands from one shell line (`toast clear; toast show x`) arrive in order,
// and a dead daemon is an error (exit 3) instead of a silent no-op.
//
// No privacy permission is needed: app overlays are found through
// CGWindowList (owner + bounds), not Accessibility.

import AppKit
import Carbon
import CoreServices
import Yams

let home = FileManager.default.homeDirectoryForCurrentUser.path
let sockDir = home + "/Library/Application Support/toastd"
let sockPath = sockDir + "/sock"
let configDir = home + "/.config/toastd"
let configPath = configDir + "/config.yaml"
let indicatorsDir = configDir + "/indicators.d"

func warn(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(s)")
    fflush(stdout)
}

func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }

// MARK: - Socket helpers

func sockAddr(_ path: String) -> (sockaddr_un, socklen_t) {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    precondition(bytes.count < MemoryLayout.size(ofValue: addr.sun_path), "socket path too long")
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, b) in bytes.enumerated() { buf[i] = b }
        buf[bytes.count] = 0
    }
    return (addr, socklen_t(MemoryLayout<sockaddr_un>.size))
}

func connectSock() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var (addr, len) = sockAddr(sockPath)
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
    }
    if r != 0 { close(fd); return nil }
    return fd
}

func readAll(_ fd: Int32) -> Data {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        data.append(buf, count: n)
    }
    return data
}

func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { return }
            off += n
        }
    }
}

// MARK: - CLI

let args = Array(CommandLine.arguments.dropFirst())
if args.first != "daemon" {
    if args.isEmpty || args.first == "-h" || args.first == "--help" {
        warn("""
        usage: toast [show] [-i ID] [-d SECS|inf] [-p POS] [-f FONT] [-s SIZE] TEXT...
               POS: center top bottom left right top-left top-right
                    bottom-left bottom-right, or X,Y (0..1, 0,0 = top-left)
               toast hide ID | clear | list | reload | ping
               toast on|off|toggle NAME
               toast set NAME VARIANT|base
               toast daemon
        config: \(configPath)
        drop-in indicators: \(indicatorsDir)/*.yaml
        """)
        exit(args.isEmpty ? 2 : 0)
    }
    guard let fd = connectSock() else {
        warn("toast: daemon not running (launchctl kickstart gui/$(id -u)/com.dr_selump14.toastd)")
        exit(3)
    }
    var payload = Data()
    for a in args { payload.append(a.data(using: .utf8)!); payload.append(0) }
    writeAll(fd, payload)
    shutdown(fd, SHUT_WR)
    let reply = String(decoding: readAll(fd), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    close(fd)
    var lines = reply.components(separatedBy: "\n")
    if lines.first == "ok" {
        lines.removeFirst()
        for l in lines {
            if l.hasPrefix("warning: ") { warn("toast: " + l) } else { print(l) }
        }
        exit(0)
    }
    warn("toast: " + (reply.isEmpty ? "no reply" : reply))
    exit(1)
}

// MARK: - Config values

typealias Dict = [String: Any]

struct ConfigError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func merge(_ dicts: Dict?...) -> Dict {
    var out = Dict()
    for d in dicts { if let d = d { out.merge(d) { _, new in new } } }
    return out
}

func num(_ v: Any?) -> Double? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.doubleValue
}

func bool(_ v: Any?, _ dflt: Bool) -> Bool { (v as? Bool) ?? dflt }

// "#RRGGBB" or "#RRGGBBAA"
func color(_ v: Any?, _ key: String) throws -> NSColor? {
    guard let v = v else { return nil }
    guard var s = v as? String else { throw ConfigError("\(key): want \"#RRGGBB[AA]\"") }
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6 || s.count == 8, let n = UInt64(s, radix: 16) else {
        throw ConfigError("\(key): bad colour \(v)")
    }
    let rgba = s.count == 6 ? (n << 8) | 0xFF : n
    func c(_ shift: UInt64) -> CGFloat { CGFloat((rgba >> shift) & 0xFF) / 255 }
    return NSColor(srgbRed: c(24), green: c(16), blue: c(8), alpha: c(0))
}

// Where a toast sits: (x, y) as fractions of the screen's visible frame,
// 0,0 = top-left. Toasts at the same spot stack away from the nearest edge.
struct Position: Hashable {
    var x: CGFloat = 0.5
    var y: CGFloat = 0.5
    static let named: [String: Position] = [
        "center": .init(x: 0.5, y: 0.5), "centre": .init(x: 0.5, y: 0.5),
        "top": .init(x: 0.5, y: 0), "bottom": .init(x: 0.5, y: 1),
        "left": .init(x: 0, y: 0.5), "right": .init(x: 1, y: 0.5),
        "top-left": .init(x: 0, y: 0), "top-right": .init(x: 1, y: 0),
        "bottom-left": .init(x: 0, y: 1), "bottom-right": .init(x: 1, y: 1),
    ]

    init(x: CGFloat = 0.5, y: CGFloat = 0.5) { self.x = x; self.y = y }

    init?(_ s: String) {
        let k = s.lowercased()
        if let p = Self.named[k] { self = p; return }
        let parts = k.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, (0...1).contains(parts[0]), (0...1).contains(parts[1]) else { return nil }
        self.init(x: CGFloat(parts[0]), y: CGFloat(parts[1]))
    }
}

// The toast look when the config says nothing (hs.alert's)
let builtinStyle: Dict = [
    "size": 27, "duration": 2, "position": "center",
    "background": "#000000BF", "text_color": "#FFFFFF",
    "border_color": "#FFFFFF", "border_width": 2,
]

struct Style {
    var font = NSFont.systemFont(ofSize: 27)
    var seconds: Double? = 2 // nil = until hidden
    var position = Position()
    var background = NSColor.black.withAlphaComponent(0.75)
    var textColor = NSColor.white
    var borderColor = NSColor.white
    var borderWidth: CGFloat = 2
    var radius: CGFloat? // nil = round ends, at most 27

    // keys: font size duration position background text_color border_color
    //       border_width radius
    static func build(_ d: Dict) throws -> Style {
        var s = Style()
        let size = num(d["size"]) ?? 27
        guard size > 0 else { throw ConfigError("size: must be > 0") }
        if let name = d["font"] as? String, !name.isEmpty {
            guard let f = NSFont(name: name, size: size) else { throw ConfigError("unknown font: \(name)") }
            s.font = f
        } else {
            s.font = .systemFont(ofSize: size)
        }
        switch d["duration"] {
        case nil: break
        case let str as String where ["inf", "infinite"].contains(str): s.seconds = nil
        case let v:
            guard let n = num(v), n >= 0 else { throw ConfigError("bad duration: \(v!)") }
            s.seconds = n == 0 ? nil : n
        }
        if let p = d["position"] {
            guard let ps = p as? String, let pos = Position(ps) else { throw ConfigError("bad position: \(p)") }
            s.position = pos
        }
        s.background = try color(d["background"], "background") ?? s.background
        s.textColor = try color(d["text_color"], "text_color") ?? s.textColor
        s.borderColor = try color(d["border_color"], "border_color") ?? s.borderColor
        if let w = num(d["border_width"]) { s.borderWidth = CGFloat(w) }
        if let r = num(d["radius"]) { s.radius = CGFloat(r) }
        return s
    }
}

// MARK: - Config file

final class Config {
    var defaults: Dict = [:]
    var indicators: [String: Dict] = [:]
    var watchers: [String: Dict] = [:]

    var sources: [String: String] = [:] // indicator -> file it came from
    var warnings: [String] = []          // drop-in files/indicators that were skipped

    static func load() throws -> Config {
        let c = Config()
        if FileManager.default.fileExists(atPath: configPath) {
            let text = try String(contentsOfFile: configPath, encoding: .utf8)
            let root: Any?
            do { root = try Yams.load(yaml: text) } catch { throw ConfigError("config.yaml: \(error)") }
            if let root = root {
                guard let d = normalize(root) as? Dict else { throw ConfigError("config.yaml: top level must be a mapping") }
                c.defaults = d["defaults"] as? Dict ?? [:]
                c.indicators = d["indicators"] as? [String: Dict] ?? [:]
                c.watchers = d["watchers"] as? [String: Dict] ?? [:]
            }
        }
        for n in c.indicators.keys { c.sources[n] = "config.yaml" }
        do { _ = try Style.build(merge(builtinStyle, c.defaults)) } catch { throw ConfigError("defaults: \(error)") }

        let added = c.loadDropIns()
        // config.yaml's own indicators: strict, like the rest of that file
        for n in c.indicators.keys where c.sources[n] == "config.yaml" { try c.validateIndicator(n) }
        // drop-ins: a bad one is dropped, the rest load
        for n in added {
            do { try c.validateIndicator(n) } catch {
                c.warnings.append("\(c.sources[n]!): \(oneLine(error))")
                c.indicators[n] = nil
                c.sources[n] = nil
            }
        }
        return c
    }

    // indicators.d/*.yaml in name order; returns the indicator names it added
    private func loadDropIns() -> [String] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: indicatorsDir) else { return [] }
        var added: [String] = []
        for f in files.sorted() where f.hasSuffix(".yaml") || f.hasSuffix(".yml") {
            let src = "indicators.d/" + f
            do {
                let text = try String(contentsOfFile: indicatorsDir + "/" + f, encoding: .utf8)
                guard let root = try Yams.load(yaml: text) else { throw ConfigError("empty file") }
                guard let d = normalize(root) as? Dict else { throw ConfigError("top level must be a mapping") }
                let fileIndicators: [String: Dict]
                if let m = d["indicators"] {
                    guard let mm = m as? [String: Dict] else { throw ConfigError("indicators: want name: {indicator}") }
                    fileIndicators = mm
                } else {
                    fileIndicators = [((f as NSString).deletingPathExtension): d]
                }
                for (n, m) in fileIndicators.sorted(by: { $0.key < $1.key }) {
                    if let other = sources[n] {
                        warnings.append("\(src): indicator \(n) already defined in \(other), skipped")
                        continue
                    }
                    indicators[n] = m
                    sources[n] = src
                    added.append(n)
                }
            } catch {
                warnings.append("\(src): \(oneLine(error))")
            }
        }
        return added
    }

    // build every style once so typos fail at load, not when a hotkey fires
    func validateIndicator(_ name: String) throws {
        let m = indicators[name] ?? [:]
        for v in [""] + Array((m["variants"] as? [String: Dict] ?? [:]).keys) {
            let label = v.isEmpty ? "indicators.\(name)" : "indicators.\(name).variants.\(v)"
            do {
                _ = try Style.build(indicatorStyleDict(name, v))
                _ = try borderColor(name, v)
            } catch { throw ConfigError("\(label): \(error)") }
        }
        for o in m["off_with"] as? [String] ?? [] where indicators[o] == nil {
            throw ConfigError("indicators.\(name).off_with: no indicator \(o)")
        }
        if let w = m["watch_app"] as? Dict {
            guard w["bundle_id"] is String else { throw ConfigError("indicators.\(name).watch_app: bundle_id missing") }
            for o in (w["on_close"] as? Dict)?["off"] as? [String] ?? [] where indicators[o] == nil {
                throw ConfigError("indicators.\(name).watch_app.on_close.off: no indicator \(o)")
            }
        }
    }

    func variant(_ name: String, _ v: String) -> Dict? {
        v.isEmpty ? [:] : (indicators[name]?["variants"] as? [String: Dict])?[v]
    }

    // defaults < indicator < variant; indicators stay up until turned off
    func indicatorStyleDict(_ name: String, _ v: String) -> Dict {
        merge(builtinStyle, defaults, ["duration": "inf"], indicators[name], variant(name, v))
    }

    func indicatorText(_ name: String, _ v: String) -> String? {
        (variant(name, v)?["text"] ?? indicators[name]?["text"]) as? String
    }

    func border(_ name: String, _ v: String) -> Dict? {
        let base = indicators[name]?["border"] as? Dict
        let over = variant(name, v)?["border"] as? Dict
        return base == nil && over == nil ? nil : merge(base, over)
    }

    func borderColor(_ name: String, _ v: String) throws -> NSColor? {
        guard let b = border(name, v) else { return nil }
        return try color(b["color"] ?? "#FF8C00D9", "border.color")
    }
}

// warnings go one per line (CLI, log, toast): fold YAML parser errors,
// which come with the source line and a ^ marker
func oneLine(_ e: Any) -> String {
    "\(e)".split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && $0 != "^" }.joined(separator: " ")
}

// Yams gives [AnyHashable: Any] mappings; the config code wants [String: Any]
func normalize(_ v: Any) -> Any {
    if let d = v as? [AnyHashable: Any] {
        var out = Dict()
        for (k, val) in d { out["\(k.base)"] = normalize(val) }
        return out
    }
    if let a = v as? [Any] { return a.map(normalize) }
    return v
}

// MARK: - File watcher

final class FSWatch {
    private var stream: FSEventStreamRef?
    private let match: (String) -> Bool
    private let delay: Double
    private let handler: () -> Void
    private var pending: DispatchWorkItem?

    init(dir: String, delay: Double, match: @escaping (String) -> Bool, handler: @escaping () -> Void) {
        self.match = match
        self.delay = delay
        self.handler = handler
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            let me = Unmanaged<FSWatch>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            if list.prefix(count).contains(where: me.match) { me.schedule() }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, cb, &ctx, [dir] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, .main)
            FSEventStreamStart(s)
        }
    }

    private func schedule() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.handler() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    func stop() {
        pending?.cancel()
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
        stream = nil
    }

    deinit { stop() }
}

// MARK: - Toasts

final class Toast {
    let id: String?
    let position: Position
    let panel: NSPanel
    var timer: DispatchWorkItem?
    var size: NSSize { panel.frame.size }

    init(id: String?, text: String, style: Style) {
        self.id = id
        position = style.position
        let label = NSTextField(labelWithString: text)
        label.font = style.font
        label.textColor = style.textColor
        label.alignment = .left
        label.sizeToFit()

        let pad = style.font.pointSize / 2 + 8
        let size = NSSize(width: ceil(label.frame.width + pad * 2), height: ceil(label.frame.height + pad * 1.4))
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.wantsLayer = true
        box.layer?.backgroundColor = style.background.cgColor
        box.layer?.cornerRadius = style.radius ?? min(27, size.height / 2)
        box.layer?.borderColor = style.borderColor.cgColor
        box.layer?.borderWidth = style.borderWidth
        label.frame.origin = NSPoint(x: pad, y: (size.height - label.frame.height) / 2)
        box.addSubview(label)
        panel.contentView = box
    }
}

final class Toaster {
    private var toasts: [Toast] = []
    private let gap: CGFloat = 6
    private let fade = 0.15
    private let margin: CGFloat = 24

    func show(_ text: String, id: String?, style: Style) {
        if let id = id { hide(id, animated: false) }
        let t = Toast(id: id, text: text, style: style)
        toasts.append(t)
        layout()
        t.panel.alphaValue = 0
        t.panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = fade; t.panel.animator().alphaValue = 1 }
        if let s = style.seconds {
            let work = DispatchWorkItem { [weak self, weak t] in
                if let t = t { self?.remove(t, animated: true) }
            }
            t.timer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: work)
        }
    }

    func hide(_ id: String, animated: Bool = true) {
        for t in toasts where t.id == id { remove(t, animated: animated) }
    }

    // `toast clear`: everything except indicator toasts, which belong to their indicator
    func clear() {
        for t in toasts where !(t.id?.hasPrefix("ind:") ?? false) { remove(t, animated: false) }
    }

    private func remove(_ t: Toast, animated: Bool) {
        guard let i = toasts.firstIndex(where: { $0 === t }) else { return }
        toasts.remove(at: i)
        t.timer?.cancel()
        let panel = t.panel
        if animated {
            NSAnimationContext.runAnimationGroup({ $0.duration = fade; panel.animator().alphaValue = 0 },
                                                 completionHandler: { panel.orderOut(nil) })
        } else {
            panel.orderOut(nil)
        }
        layout()
    }

    // On the screen with the focused window. Default (center) is hs.alert's
    // spot: first toast centred, the rest stacked below. Toasts in the bottom
    // half stack upwards instead, so they never run off the screen.
    func layout() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let f = screen.visibleFrame.insetBy(dx: margin, dy: margin)
        var next: [Position: CGFloat] = [:] // y edge for the next toast at that spot
        for t in toasts {
            let s = t.size
            let p = t.position
            let x = f.minX + (f.width - s.width) * p.x
            let up = p.y > 0.5
            let y: CGFloat
            if let edge = next[p] {
                y = up ? edge + gap : edge - gap - s.height
            } else {
                let anchor = f.maxY - f.height * p.y
                y = min(max(anchor - s.height / 2, f.minY), f.maxY - s.height)
            }
            next[p] = up ? y + s.height : y
            t.panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }
}

// MARK: - Indicators

// An indicator is a named marker defined in the config: a toast that stays
// up, an optional coloured border round every screen, variants that swap
// text/style while it is on, and an optional app watch that turns it off when
// that app's full-screen window closes. Whoever owns the real state
// (Karabiner, skhd) turns it on and off with `toast on|off NAME`.
final class Indicators {
    let toaster: Toaster
    var config: Config
    private var active: [String: String] = [:] // name -> variant ("" = base)
    private var borders: [String: [NSPanel]] = [:]
    private var watches: [String: Timer] = [:]

    init(toaster: Toaster, config: Config) {
        self.toaster = toaster
        self.config = config
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            for (n, v) in self.active { try? self.render(n, v) }
        }
    }

    // verb: on | off | toggle | set (variant: a variant name or "base")
    func command(_ verb: String, _ name: String, _ variant: String?) throws {
        if verb == "off" && config.indicators[name] == nil { return } // nothing to turn off
        guard let m = config.indicators[name] else {
            let known = config.indicators.keys.sorted().joined(separator: ", ")
            throw ConfigError("unknown indicator \(name) (config has: \(known.isEmpty ? "none" : known))")
        }
        switch verb {
        case "on": try on(name)
        case "off": off(name)
        case "toggle": if active[name] == nil { try on(name) } else { off(name) }
        default: // set
            let v = variant ?? "base"
            if v != "base" && (m["variants"] as? [String: Dict])?[v] == nil {
                throw ConfigError("indicator \(name) has no variant \(v)")
            }
            if active[name] != nil { try render(name, v == "base" ? "" : v) }
        }
    }

    private func on(_ name: String) throws {
        try render(name, "")
        startWatch(name)
    }

    private func render(_ name: String, _ v: String) throws {
        let style = try Style.build(config.indicatorStyleDict(name, v))
        active[name] = v
        if let text = config.indicatorText(name, v), !text.isEmpty {
            toaster.show(text, id: "ind:" + name, style: style)
        } else {
            toaster.hide("ind:" + name, animated: false)
        }
        drawBorder(name, v)
    }

    func off(_ name: String) {
        guard active.removeValue(forKey: name) != nil else { return }
        watches.removeValue(forKey: name)?.invalidate()
        for b in borders.removeValue(forKey: name) ?? [] { b.orderOut(nil) }
        toaster.hide("ind:" + name)
        for o in config.indicators[name]?["off_with"] as? [String] ?? [] { off(o) }
    }

    // after a reload: redraw what is on, drop indicators the config lost
    func reconfigure(_ c: Config) {
        config = c
        for (n, v) in active {
            if c.indicators[n] == nil || c.variant(n, v) == nil { off(n); continue }
            try? render(n, v)
        }
    }

    private func drawBorder(_ name: String, _ v: String) {
        for b in borders.removeValue(forKey: name) ?? [] { b.orderOut(nil) }
        guard let b = config.border(name, v), let col = try? config.borderColor(name, v) else { return }
        let width = CGFloat(num(b["width"]) ?? 6)
        var panels: [NSPanel] = []
        for screen in NSScreen.screens {
            let p = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
            p.ignoresMouseEvents = true
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.wantsLayer = true
            view.layer?.borderColor = col.cgColor
            view.layer?.borderWidth = width
            p.contentView = view
            p.setFrame(screen.frame, display: true)
            p.orderFrontRegardless()
            panels.append(p)
        }
        borders[name] = panels
    }

    // watch_app: { bundle_id, grace, timeout, on_close: { run: [argv], off: [indicators] } }
    // The indicator turns off when the app's screen-sized window closes (or never opens
    // within `grace` seconds, or after `timeout`).
    private func startWatch(_ name: String) {
        watches.removeValue(forKey: name)?.invalidate()
        guard let w = config.indicators[name]?["watch_app"] as? Dict, let bundle = w["bundle_id"] as? String else { return }
        let grace = num(w["grace"]) ?? 3
        let timeout = num(w["timeout"]) ?? 300
        var seen = false
        let started = Date()
        watches[name] = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            let elapsed = Date().timeIntervalSince(started)
            if Self.fullScreenWindow(of: bundle) {
                if !seen { log("\(name): \(bundle) window open") }
                seen = true
                if elapsed > timeout { self?.appClosed(name, w) }
            } else if seen || elapsed > grace {
                self?.appClosed(name, w)
            }
        }
    }

    private func appClosed(_ name: String, _ w: Dict) {
        log("\(name): app window closed, ending indicator")
        off(name)
        let close = w["on_close"] as? Dict ?? [:]
        for o in close["off"] as? [String] ?? [] { off(o) }
        if let argv = close["run"] as? [String], let exe = argv.first {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: expand(exe))
            p.arguments = Array(argv.dropFirst())
            do { try p.run() } catch { log("\(name): on_close.run failed: \(error)") }
        }
    }

    static func fullScreenWindow(of bundle: String) -> Bool {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map { $0.processIdentifier })
        guard !pids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]] else { return false }
        let sizes = NSScreen.screens.map { $0.frame.size }
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let bw = b["Width"], let bh = b["Height"] else { continue }
            if sizes.contains(where: { bw >= $0.width - 1 && bh >= $0.height - 1 }) { return true }
        }
        return false
    }
}

// MARK: - Watchers

func watcherStyle(_ c: Config, _ w: Dict, _ durationKey: String, _ dflt: Double) -> Style {
    let d = merge(builtinStyle, c.defaults, w["style"] as? Dict, ["duration": num(w[durationKey]) ?? dflt])
    return (try? Style.build(d)) ?? Style()
}

// watchers.secure_input: toast when an app grabs Secure Keyboard Entry
// (skhd's event tap gets no keys then). {app} = the app holding it.
final class SecureWatch {
    let toaster: Toaster
    let config: Config
    let cfg: Dict
    private(set) var wasOn = false
    private var timer: Timer?

    // wasOn: the previous watcher's state, so a reload does not repeat a toast
    init(toaster: Toaster, config: Config, cfg: Dict, wasOn: Bool) {
        self.toaster = toaster
        self.config = config
        self.cfg = cfg
        self.wasOn = wasOn
        timer = Timer.scheduledTimer(withTimeInterval: num(cfg["interval"]) ?? 2, repeats: true) { [weak self] _ in
            self?.check()
        }
        check()
    }

    func stop() { timer?.invalidate() }

    static func holder() -> String? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]] else { return nil }
        for u in users {
            if let pid = u["kCGSSessionSecureInputPID"] as? Int, pid != 0 {
                return NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName ?? "pid \(pid)"
            }
        }
        return nil
    }

    func check() {
        let on = IsSecureEventInputEnabled()
        if on == wasOn { return }
        wasOn = on
        if on {
            let who = Self.holder() ?? "unknown app"
            log("secure input on (\(who))")
            let text = (cfg["on_text"] as? String ?? "Secure input ON ({app})").replacingOccurrences(of: "{app}", with: who)
            toaster.show(text, id: nil, style: watcherStyle(config, cfg, "on_duration", 5))
        } else {
            log("secure input off")
            toaster.show(cfg["off_text"] as? String ?? "Secure input off",
                         id: nil, style: watcherStyle(config, cfg, "off_duration", 1.5))
        }
    }
}

// watchers.skhd_reload: skhd.zig hotloads its config by itself; this only
// reports what skhd logged after a save, e.g. a parse error ({error}).
final class SkhdWatch {
    let toaster: Toaster
    let config: Config
    let cfg: Dict
    private let file: String
    private let errlog: String
    private let process: String
    private var logPos: UInt64 = 0
    private var watch: FSWatch?

    init(toaster: Toaster, config: Config, cfg: Dict) {
        self.toaster = toaster
        self.config = config
        self.cfg = cfg
        file = expand(cfg["config"] as? String ?? "~/.config/skhd/skhdrc")
        errlog = expand(cfg["log"] as? String ?? "~/Library/Logs/skhd.log")
        process = cfg["process"] as? String ?? "skhd"
        logPos = ((try? FileManager.default.attributesOfItem(atPath: errlog))?[.size] as? UInt64) ?? 0
        let target = file
        watch = FSWatch(dir: (file as NSString).deletingLastPathComponent, delay: num(cfg["delay"]) ?? 1.5,
                        match: { $0 == target }, handler: { [weak self] in self?.check() })
    }

    func stop() { watch?.stop() }

    private func running() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", process]
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return true }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func check() {
        var new = ""
        if let h = FileHandle(forReadingAtPath: errlog) {
            let size = h.seekToEndOfFile()
            if size < logPos { logPos = 0 } // log rotated
            h.seek(toFileOffset: logPos)
            new = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
            logPos = size
            h.closeFile()
        }
        func first(_ pattern: String) -> String? {
            guard let r = new.range(of: pattern, options: .regularExpression) else { return nil }
            return String(new[r])
        }
        let err = first(#"#\d+:\d+[^\n]*"#) ?? first(#"[^\n]*[Ee]rror[^\n]*"#)
        if !running() {
            toaster.show(cfg["down_text"] as? String ?? "\(process) is not running",
                         id: nil, style: watcherStyle(config, cfg, "error_duration", 8))
        } else if let e = err {
            let text = (cfg["error_text"] as? String ?? "config not reloaded:\n{error}").replacingOccurrences(of: "{error}", with: e)
            toaster.show(text, id: nil, style: watcherStyle(config, cfg, "error_duration", 8))
        } else {
            toaster.show(cfg["ok_text"] as? String ?? "\(process) config reloaded",
                         id: nil, style: watcherStyle(config, cfg, "ok_duration", 1))
        }
    }
}

// MARK: - Daemon

final class Daemon: NSObject, NSApplicationDelegate {
    let toaster = Toaster()
    var config = Config()
    lazy var indicators = Indicators(toaster: toaster, config: config)
    var secure: SecureWatch?
    var skhd: SkhdWatch?
    var configWatch: FSWatch?
    var listenFD: Int32 = -1
    var acceptSource: DispatchSourceRead?
    let io = DispatchQueue(label: "toastd.io")

    func applicationDidFinishLaunching(_ n: Notification) {
        listen()
        try? FileManager.default.createDirectory(atPath: indicatorsDir, withIntermediateDirectories: true)
        if let err = reload() {
            toaster.show("toastd: " + err, id: nil, style: Style(seconds: 8))
        } else {
            showWarnings()
        }
        // FSEvents streams are recursive: this also sees indicators.d/
        let isConfig: (String) -> Bool = { p in
            p == configPath || (p.hasPrefix(indicatorsDir + "/") && (p.hasSuffix(".yaml") || p.hasSuffix(".yml")))
        }
        configWatch = FSWatch(dir: configDir, delay: 0.3, match: isConfig) { [weak self] in
            guard let self = self else { return }
            if let err = self.reload() {
                self.toaster.show("toastd config not loaded, old one kept:\n" + err, id: nil, style: Style(seconds: 8))
            } else if self.config.warnings.isEmpty {
                self.toaster.show("toastd config reloaded", id: nil, style: Style(seconds: 1))
            } else {
                self.showWarnings()
            }
        }
        log("toastd started, socket \(sockPath), config \(configPath)")
    }

    func showWarnings() {
        guard !config.warnings.isEmpty else { return }
        toaster.show("toastd: skipped\n" + config.warnings.joined(separator: "\n"), id: nil, style: Style(seconds: 8))
    }

    // nil on success, else the error (old config kept); skipped drop-ins
    // are in config.warnings
    func reload() -> String? {
        let c: Config
        do { c = try Config.load() } catch {
            log("config error: \(error)")
            return "\(error)"
        }
        config = c
        indicators.reconfigure(c)
        let secureWasOn = secure?.wasOn ?? false
        secure?.stop(); secure = nil
        skhd?.stop(); skhd = nil
        if let w = c.watchers["secure_input"], bool(w["enabled"], true) {
            secure = SecureWatch(toaster: toaster, config: c, cfg: w, wasOn: secureWasOn)
        }
        if let w = c.watchers["skhd_reload"], bool(w["enabled"], true) {
            skhd = SkhdWatch(toaster: toaster, config: c, cfg: w)
        }
        for w in c.warnings { log("skipped: \(w)") }
        log("config loaded: \(c.indicators.count) indicators, watchers: \(secure != nil ? "secure_input " : "")\(skhd != nil ? "skhd_reload" : "")")
        return nil
    }

    func run(_ a: [String]) -> String {
        guard let cmd = a.first else { return "empty command" }
        switch cmd {
        case "ping":
            return "ok"
        case "reload":
            if let err = reload() { return err }
            return (["ok"] + config.warnings.map { "warning: " + $0 }).joined(separator: "\n")
        case "list":
            let rows = config.indicators.keys.sorted().map { n -> String in
                let vs = (config.indicators[n]?["variants"] as? [String: Dict] ?? [:]).keys.sorted()
                let name = vs.isEmpty ? n : "\(n) [\(vs.joined(separator: ","))]"
                return name.padding(toLength: max(28, name.count + 2), withPad: " ", startingAt: 0) + config.sources[n]!
            }
            return (["ok"] + rows + config.warnings.map { "warning: " + $0 }).joined(separator: "\n")
        case "clear":
            toaster.clear()
            return "ok"
        case "hide":
            guard a.count == 2 else { return "usage: toast hide ID" }
            toaster.hide(a[1])
            return "ok"
        case "on", "off", "toggle":
            guard a.count == 2 else { return "usage: toast \(cmd) NAME" }
            do { try indicators.command(cmd, a[1], nil) } catch { return "\(error)" }
            return "ok"
        case "set":
            guard a.count == 3 else { return "usage: toast set NAME VARIANT|base" }
            do { try indicators.command("set", a[1], a[2]) } catch { return "\(error)" }
            return "ok"
        case "show":
            return show(Array(a.dropFirst()))
        default:
            return show(a)
        }
    }

    func show(_ a: [String]) -> String {
        var over = Dict()
        var id: String?
        var i = 0
        var words: [String] = []
        let flags = ["-d": "duration", "-p": "position", "-f": "font", "-s": "size"]
        while i < a.count {
            let x = a[i]
            if x == "-i" || flags[x] != nil {
                guard i + 1 < a.count else { return "\(x) needs a value" }
                let v = a[i + 1]
                if x == "-i" {
                    id = v
                } else if x == "-d" || x == "-s" {
                    if let n = Double(v) { over[flags[x]!] = n } else { over[flags[x]!] = v }
                } else {
                    over[flags[x]!] = v
                }
                i += 2
            } else if x == "--" {
                words += a[(i + 1)...]
                i = a.count
            } else {
                words.append(x)
                i += 1
            }
        }
        let text = words.joined(separator: " ")
        if text.isEmpty { return "no text" }
        if id != nil && over["duration"] == nil { over["duration"] = "inf" }
        do {
            let style = try Style.build(merge(builtinStyle, config.defaults, over))
            toaster.show(text, id: id, style: style)
        } catch { return "\(error)" }
        return "ok"
    }

    // MARK: socket server

    func listen() {
        try? FileManager.default.createDirectory(atPath: sockDir, withIntermediateDirectories: true)
        if let fd = connectSock() {
            close(fd)
            log("another toastd is already listening on \(sockPath), exiting")
            exit(0)
        }
        unlink(sockPath)
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        var (addr, len) = sockAddr(sockPath)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(self.listenFD, $0, len) }
        }
        guard listenFD >= 0, r == 0, Darwin.listen(listenFD, 16) == 0 else {
            log("cannot listen on \(sockPath): \(String(cString: strerror(errno)))")
            exit(1)
        }
        chmod(sockPath, 0o600)
        let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: io)
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            let c = accept(self.listenFD, nil, nil)
            if c < 0 { return }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let data = readAll(c)
            var parts = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            if parts.last == "" { parts.removeLast() }
            // run on the main thread (AppKit), reply when it is done so the
            // caller's next command sees this one's effect
            let reply = DispatchQueue.main.sync { self.run(parts) }
            writeAll(c, (reply + "\n").data(using: .utf8)!)
            close(c)
        }
        src.resume()
        acceptSource = src
    }
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let daemon = Daemon()
app.delegate = daemon
app.run()
