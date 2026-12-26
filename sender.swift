// macOS sender + menu bar app.
//
// READ FIRST: AGENTS.md in this repo explains the pointer-freeze invariants,
// the protocol, and the traps that have already been fixed. Read it before
// changing the event tap, the handoff logic or the connection code.
//
// Build:  ./build.sh                  (builds ./sender and Glide.app)
// Run:    open Glide.app              (menu bar icon; first run asks for permission)
//         ./sender <host> <port> <token> [options]   (same app, from a terminal)
//
// The menu bar icon shows who owns the pointer and offers control toggle,
// pointer speed, clipboard sync and quit. Arguments given on the command line
// are remembered in ~/.config/glide/sender.json, which is what a double-clicked
// Glide.app connects with when it is launched without arguments.
//
//   --edge     which side of the Mac screen the Linux screen sits on:
//              right (default), left, top, bottom
//   --remote   Linux screen size in *logical* pixels (see `wlr-randr`, divide
//              by the output scale). Used to place the cursor on entry and to
//              know when it reaches the return edge.
//   --speed    pointer gain on the raw device deltas (default 0.5). 1.0 means
//              the raw device counts go across 1:1; the Linux side applies its
//              own acceleration on top of that. Raise if sluggish, lower if fast.
//              Tunable live with Ctrl+Opt+Cmd+= / Ctrl+Opt+Cmd+-.
//   --udp      send motion as UDP datagrams instead of through the TCP stream.
//              Implies absolute motion. Best on lossy or relayed links: a late
//              packet costs a frame instead of stalling everything behind it.
//   --batch    ms of motion to accumulate before sending (default 8)
//   --park     Linux coords the cursor is parked at on hand-back, e.g. 1400,880
//   --abs-motion  drive the cursor by absolute position instead of relative
//              deltas. Removes compositor pointer acceleration, so speed is
//              exact and crossing back at an edge is instant. Needs a single
//              Linux output and the receiver's absolute pointer device.
//   --debug    log motion deltas
//
// Hotkeys:   Ctrl+Option+Cmd+L      toggle control Mac <-> Linux
//            Ctrl+Option+Cmd+Esc    quit
//            Cmd+Q                  quit when Glide itself is focused
//
// Needs Input Monitoring + Accessibility for the terminal app you run it from.

import Foundation
import CoreGraphics
import AppKit
import CryptoKit
import ApplicationServices

signal(SIGPIPE, SIG_IGN)

// Menu bar app: no Dock icon and no app-switcher entry. NSApplication has to
// exist before any AppKit UI (the status item, an alert) is created.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// MARK: - arguments

// GLIDE_CONFIG overrides the path so tests can never scribble on the real config.
let configPath = ProcessInfo.processInfo.environment["GLIDE_CONFIG"]
    ?? ("~/.config/glide/sender.json" as NSString).expandingTildeInPath

func doubleField(_ v: Any?) -> Double? {
    if let d = v as? Double { return d }
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
}

func stringField(_ v: Any?) -> String? {
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}

func loadConfig() -> [String: Any] {
    guard let d = FileManager.default.contents(atPath: configPath),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
    return o
}

/// False once the link is closed, either by the menu or by the peer hanging up.
var linkOpen = false
/// True while a connect attempt is in flight. The attempt runs off the main
/// thread, so the menu and pointer stay responsive even against a dead or
/// wedged receiver. Also keeps a second click from starting a competing dial.
var reconnecting = false
/// Bumped for every connection, so a reader thread from an old link cannot
/// report the new one as lost.
var linkGeneration = 0

/// Device keys are stored per host, so switching machines does not leave a key
/// from the wrong one in place.
func storedKeys() -> [String: String] {
    (loadConfig()["keys"] as? [String: String]) ?? [:]
}

func writeConfig(_ obj: [String: Any]) {
    let dir = (configPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    guard let d = try? JSONSerialization.data(withJSONObject: obj,
                                              options: [.prettyPrinted, .sortedKeys]) else { return }
    try? d.write(to: URL(fileURLWithPath: configPath), options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)
}

/// Makes a local edit to the saved config without disturbing the rest of it.
func patchConfig(_ body: (inout [String: Any]) -> Void) {
    var cfg = loadConfig()
    body(&cfg)
    writeConfig(cfg)
}

func saveConfig(host: String, port: String, token: String, options: [String],
                key: String? = nil) {
    var keys = storedKeys()
    if let k = key, !k.isEmpty { keys[host] = k }
    writeConfig(["host": host, "port": port, "token": token,
                 "options": options, "keys": keys])
}

// Launching from Finder passes no arguments, so fall back to the config that
// the first terminal run writes.
let launchedFromFinder = CommandLine.arguments.count < 4

/// Asks for the one-time pairing code shown by receiver.py.
func askForPairingCode() -> String? {
    let alert = NSAlert()
    alert.messageText = "Pair with the Linux machine"
    alert.informativeText = "Type the 6-digit PAIRING CODE from the Linux machine.\n\n"
        + "It expires after 10 minutes and a receiver restart issues a new one. The current "
        + "code is in ~/.config/glide/pairing-code; or read the newest one with:\n\n"
        + "journalctl --user -u glide -n 20 | grep PAIRING | tail -1"
    alert.addButton(withTitle: "Pair")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
    field.placeholderString = "123456"
    alert.accessoryView = field
    app.activate(ignoringOtherApps: true)
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    // Strip spaces someone adds while reading it out, e.g. "123 456".
    return field.stringValue.filter { !$0.isWhitespace }
}

/// Fatal setup error: always on stderr, plus a dialog when there is no terminal
/// to print to (a double-clicked app would otherwise fail completely silently).
func fatal(_ title: String, _ body: String) -> Never {
    FileHandle.standardError.write("\(title): \(body)\n".data(using: .utf8)!)
    if launchedFromFinder {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        app.activate(ignoringOtherApps: true)
        alert.runModal()
    }
    exit(1)
}

/// First-run setup for the .app: there is no terminal to type a command into,
/// so ask for the three values directly and remember them.
func promptForConfig() -> (host: String, port: String, token: String)? {
    // Prefill from what is already saved, so this dialog is an edit and not a
    // retype-everything-every-time form.
    let saved = loadConfig()
    var hostText = stringField(saved["host"]) ?? ""
    var portText = stringField(saved["port"]) ?? "24800"
    var tokenText = stringField(saved["token"]) ?? ""
    var badAttempt = false
    while true {
        let alert = NSAlert()
        alert.messageText = "Connect Glide to your Linux machine"
        alert.informativeText = (badAttempt ? "Please fill in all three fields.\n\n" : "")
            + "Host is the Linux machine's IP or name. The token must match "
            + "the one receiver.py was started with."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 92))
        func field(_ y: CGFloat, _ placeholder: String, _ value: String,
                   secure: Bool = false) -> NSTextField {
            let tf: NSTextField = secure
                ? NSSecureTextField(frame: NSRect(x: 0, y: y, width: 340, height: 24))
                : NSTextField(frame: NSRect(x: 0, y: y, width: 340, height: 24))
            tf.placeholderString = placeholder
            tf.stringValue = value
            box.addSubview(tf)
            return tf
        }
        let host = field(64, "192.168.1.42", hostText)
        let port = field(32, "24800", portText)
        let token = field(0, "token from receiver.py --token", tokenText, secure: true)
        alert.accessoryView = box

        app.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { alert.window.makeFirstResponder(host) }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        hostText = host.stringValue.trimmingCharacters(in: .whitespaces)
        portText = port.stringValue.trimmingCharacters(in: .whitespaces)
        tokenText = token.stringValue
        if !hostText.isEmpty, Int(portText) != nil, !tokenText.isEmpty {
            return (hostText, portText, tokenText)
        }
        badAttempt = true
    }
}

var args = CommandLine.arguments
if args.count < 4 {
    let c = loadConfig()
    if let h = stringField(c["host"]), let p = stringField(c["port"]), let t = stringField(c["token"]) {
        // Remembered flags, so a double-click can use --udp etc. too.
        args = [args[0], h, p, t] + ((c["options"] as? [String]) ?? [])
    } else {
        // Nothing to connect with: ask, whether this was a double-click or a
        // bare `./sender`. Cancelling just exits.
        guard let cfg = promptForConfig() else { exit(0) }
        args = [args[0], cfg.host, cfg.port, cfg.token]
    }
}
// Remember where to connect, so the .app works on the next double-click. Do not
// overwrite an existing config from a command-line run unless --save is given:
// a quick `./sender 127.0.0.1 24892 t` test would otherwise repoint the
// installed app at localhost. The first run (or the config prompt) still saves.
// Flags after host/port/token are remembered too, so `--udp --save` sticks for
// the menu bar app. --save itself is not stored.
if args.contains("--save") || loadConfig()["host"] == nil {
    let extra = Array(args.dropFirst(4)).filter { $0 != "--save" }
    saveConfig(host: args[1], port: args[2], token: args[3], options: extra)
}
/// Flags worth remembering. --code is a one-time secret and --save is a verb.
func persistedOptions() -> [String] {
    Array(args.dropFirst(4)).filter { $0 != "--save" && $0 != "--code" }
}

func opt(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return def
}

enum Edge: String { case right, left, top, bottom }
var edge = Edge(rawValue: opt("--edge", "right")) ?? .right

/// Moves the Linux screen to another side of the Mac and remembers it, by
/// rewriting the --edge value in the saved flag list.
func applyEdge(_ e: Edge) {
    edge = e
    if let i = args.firstIndex(of: "--edge"), i + 1 < args.count {
        args[i + 1] = e.rawValue
    } else {
        args.append(contentsOf: ["--edge", e.rawValue])
    }
    patchConfig { $0["options"] = persistedOptions() }
    logLine("Linux screen edge set to \(e.rawValue)")
}
let dims = opt("--remote", "1920x1080").split(separator: "x").compactMap { Double($0) }
let W: Double = dims.count == 2 ? dims[0] : 1920
let H: Double = dims.count == 2 ? dims[1] : 1080
var useClipboard = !args.contains("--no-clipboard")
let debug = args.contains("--debug")
// Pointer gain on the raw device deltas. 1.0 forwards the device counts 1:1;
// the Linux compositor applies its own pointer acceleration on top, so in
// practice something well under 1.0 usually matches the Mac's feel.
let speedArg = opt("--speed", "")
var speed = max(0.05, speedArg.isEmpty
                ? (doubleField(loadConfig()["speed"]) ?? 0.5)
                : (Double(speedArg) ?? 0.5))

/// Debounced so dragging the slider does not rewrite the file on every tick.
var speedSaveItem: DispatchWorkItem?
func persistSpeed() {
    speedSaveItem?.cancel()
    let value = speed
    let item = DispatchWorkItem { patchConfig { $0["speed"] = value } }
    speedSaveItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
}

/// Cancels the debounce and writes immediately, for restart/quit.
func flushSpeedSave() {
    speedSaveItem?.cancel()
    speedSaveItem = nil
    patchConfig { $0["speed"] = speed }
}
var speedStep = max(0.01, Double(opt("--speed-step", "0.05")) ?? 0.05)
// Motion is accumulated for this long before going on the wire. 8 ms is one
// high-refresh frame; the extra latency is imperceptible but it cuts one
// packet per hardware event down to ~125/s.
let batchMs = max(1.0, Double(opt("--batch", "8")) ?? 8)
// Absolute pointer mode: the receiver plants the cursor at the position we
// compute instead of replaying relative deltas, so the compositor's pointer
// acceleration never enters the picture. Position (and therefore edge crossing)
// is then exact at any speed. Requires the receiver's absolute pointer device.
var absMotion = args.contains("--abs-motion")
// Send motion over UDP instead of the TCP stream. Implies absolute mode.
var useUDP = args.contains("--udp")
if useUDP { absMotion = true }
// Hide the Mac cursor while Linux has the pointer (default on).
var hideCursor = !args.contains("--no-hide-cursor")
// What the user asked for, before a connection may downgrade it for a receiver
// that lacks the absolute pointer. Reconnect restores these.
let wantAbsMotion = absMotion
let wantUseUDP = useUDP

// --cmd-super: send Command as the Super/Windows key (KEY_LEFTMETA) instead of
// Ctrl, so Super-based window-manager shortcuts (Omarchy/Hyprland) can be driven
// from a Mac keyboard. Off by default because Cmd+C/Cmd+V would become Super+C.
var cmdAsSuper = args.contains("--cmd-super")

func setCmdAsSuper(_ on: Bool) {
    cmdAsSuper = on
    if on {
        if !args.contains("--cmd-super") { args.append("--cmd-super") }
    } else {
        args.removeAll { $0 == "--cmd-super" }
    }
    patchConfig { $0["options"] = persistedOptions() }
    logLine("command sends super: \(on ? "on" : "off")")
}
// Where the Linux cursor is parked when control returns to the Mac, in Linux pixels.
// Pick a spot with no tabs or buttons under it, e.g. --park 1400,880
let parkParts = opt("--park", "").split(separator: ",").compactMap { Double($0) }
let parkX: Double = parkParts.count == 2 ? parkParts[0] : W - 40
let parkY: Double = parkParts.count == 2 ? parkParts[1] : H - 40
let bounds = CGDisplayBounds(CGMainDisplayID())  // main display, points, top-left origin

// CGEventTypes.h exposes these as "unaccelerated pointer movement" but they are
// missing from the Swift CGEventField enum, so address them by raw value. They
// are Double fields: fractional, and free of the macOS acceleration curve. A
// relative-pointer forwarder wants exactly this, because the integer delta
// fields round sub-pixel movement down to zero.
let unacceleratedX = CGEventField(rawValue: 170)!
let unacceleratedY = CGEventField(rawValue: 171)!

// MARK: - networking

/// Bounds a blocking read. Used for the handshake, where a receiver that
/// accepts the connection but never sends CHALLENGE would otherwise wait
/// forever. Pass 0 for the live link: its reader thread must block normally.
func setReadTimeout(_ fd: Int32, _ seconds: Double) {
    var tv = timeval()
    tv.tv_sec = Int(seconds)
    tv.tv_usec = __darwin_suseconds_t((seconds - Double(Int(seconds))) * 1_000_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// Connects with a deadline. A plain blocking connect() inherits the kernel's
/// TCP retry window, which is over a minute on a dead tailnet path. Because
/// reconnecting is a menu action, that used to freeze the menu bar for exactly
/// that long.
func connectTCP(host: String, port: String, timeout: Double = 4.0) -> Int32? {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, port, &hints, &res) == 0, let ai = res else { return nil }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard fd >= 0 else { return nil }

    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    var connected = connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0
    if !connected && errno == EINPROGRESS {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&pfd, 1, Int32(timeout * 1000)) > 0 {
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            connected = (err == 0)
        }
    }
    guard connected else {
        close(fd)
        return nil
    }
    _ = fcntl(fd, F_SETFL, flags)
    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

// `--scan` lists tailnet machines that speak Glide, then exits.
if args.contains("--scan") {
    if let tool = tailscalePath() {
        for (name, host, online) in tailnetPeers(tool) where online {
            let mode = host == args[1] ? "current"
                     : probeGlide(host: host, port: Int(args[2]) ?? 24800, timeout: 0.8)
            print("\(name)\t\(host)\t\(mode ?? "unreachable")")
        }
    } else {
        print("tailscale CLI not found")
    }
    exit(0)
}

var sock: Int32 = -1

// The app normally runs from Finder, where stdout goes nowhere. Keep a small log
// so a "why did the pointer do that" question can actually be answered.
let logPath = ("~/Library/Logs/Glide.log" as NSString).expandingTildeInPath
let logQueue = DispatchQueue(label: "glide.log")
var logHandle: FileHandle?

func logTimestamp() -> String {
    var t = time_t()
    time(&t)
    var tm = tm()
    gmtime_r(&t, &tm)
    var buf = [CChar](repeating: 0, count: 24)
    _ = strftime(&buf, buf.count, "%Y-%m-%dT%H:%M:%SZ", &tm)
    return String(cString: buf)
}

func logLine(_ s: String) {
    print(s)
    logQueue.async {
        let ts = logTimestamp()
        let line = Data("\(ts) \(s)\n".utf8)
        if logHandle == nil {
            let fm = FileManager.default
            if !fm.fileExists(atPath: logPath) {
                fm.createFile(atPath: logPath, contents: nil)
            }
            logHandle = FileHandle(forWritingAtPath: logPath)
            logHandle?.seekToEndOfFile()
        }
        if let h = logHandle {
            h.write(line)
        } else {
            try? line.write(to: URL(fileURLWithPath: logPath))
        }
    }
}

/// Monotonic nanoseconds for hot-path throttles. Date() allocated a Date per
/// mouse event just to compare against the last throttle timestamp.
@inline(__always) func nowNanos() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

// Hide the local cursor while the other machine owns the pointer. Hiding is the
// only reliable way to keep the Mac pointer out of sight: a session-level event
// tap cannot stop the cursor from being moved, it only stops the click.
var cursorHides = 0

func hidePointer() {
    guard hideCursor else { return }
    CGDisplayHideCursor(CGMainDisplayID())
    cursorHides += 1
}

// macOS re-shows the cursor on pointer motion, so a single hide at handoff does
// not survive. Re-assert it while moving, throttled so it stays cheap.
var lastHideNanos: UInt64 = 0
func keepCursorHidden() {
    guard hideCursor else { return }
    let now = nowNanos()
    guard now &- lastHideNanos > 50_000_000 else { return }
    lastHideNanos = now
    CGDisplayHideCursor(CGMainDisplayID())
    cursorHides += 1
}

func showPointer() {
    while cursorHides > 0 {
        CGDisplayShowCursor(CGMainDisplayID())
        cursorHides -= 1
    }
}

// Restore normal pointer tracking. Every exit path must call this, otherwise a
// crash or a dropped link leaves the Mac cursor disassociated (frozen) or hidden.
func restorePointer() {
    stopPointerWatchdog()
    stopEdgeMonitor()
    setMouseTapEnabled(false)
    CGAssociateMouseAndMouseCursorPosition(1)
    showPointer()
}

// Writes go through a private serial queue. A blocking write() inside the event
// tap callback is what makes macOS disable the tap after a stall (~0.25 s), and
// a disabled tap lets pointer events through to the system again: that is the
// Mac cursor drifting for a few seconds while Linux is supposed to own it.
let sendQueue = DispatchQueue(label: "glide.send", qos: .userInteractive)
let sendLock = NSLock()
var sendPending = 0
let sendMaxPending = 256

func drainSends() { sendQueue.sync {} }

func send(_ s: String) {
    guard linkOpen else { return }
    let line = s + "\n"
    sendLock.lock()
    if s.hasPrefix("M "), sendPending > sendMaxPending {
        // The link is stalled. Motion that old is not worth replaying, and a
        // laggy cursor afterwards is worse than a dropped frame.
        sendLock.unlock()
        return
    }
    sendPending += 1
    sendLock.unlock()
    // Remember which link this write belongs to. A write that was queued just
    // before a reconnect must not report the *new* connection as dead when it
    // fails against the closed socket.
    let generation = linkGeneration
    sendQueue.async {
        let bytes = Array(line.utf8)
        let n = bytes.withUnsafeBytes { write(sock, $0.baseAddress, bytes.count) }
        sendLock.lock(); sendPending -= 1; sendLock.unlock()
        if n < 0 {
            // The peer went away. Do not kill the app: hand the pointer back and
            // leave a Reconnect item in the menu.
            DispatchQueue.main.async { linkLost(generation: generation) }
        }
    }
}

// Blocking variant, used during the handshake.
@discardableResult
func sendSync(_ s: String) -> Bool {
    guard sock >= 0 else { return false }
    let bytes = Array((s + "\n").utf8)
    let n = bytes.withUnsafeBytes { write(sock, $0.baseAddress, bytes.count) }
    return n >= 0
}

// Key/button lines are tiny and repeat constantly ("K 30 1"). Cache the wire
// bytes per (evdev, value) and skip the String interpolation + utf8 array
// allocation on every key event; the write still goes through sendQueue so a
// stalled link can never block the event tap.
var keyWireCache: [Int: [UInt8]] = [:]
func sendKey(_ ev: Int, _ down: Bool) {
    guard linkOpen else { return }
    let cacheKey = (ev << 1) | (down ? 1 : 0)
    let bytes: [UInt8]
    if let cached = keyWireCache[cacheKey] {
        bytes = cached
    } else {
        bytes = Array("K \(ev) \(down ? 1 : 0)\n".utf8)
        keyWireCache[cacheKey] = bytes
    }
    sendLock.lock()
    sendPending += 1
    let generation = linkGeneration
    sendLock.unlock()
    sendQueue.async {
        let n = bytes.withUnsafeBytes { write(sock, $0.baseAddress, bytes.count) }
        sendLock.lock(); sendPending -= 1; sendLock.unlock()
        if n < 0 {
            DispatchQueue.main.async { linkLost(generation: generation) }
        }
    }
}

// MARK: - udp motion channel

// Motion goes out as unreliable datagrams, each carrying an absolute position
// and a sequence number. Over a relay with 400 ms stalls this beats TCP, where
// one late packet holds up everything behind it. Keys, buttons, scroll and
// clipboard stay on the authenticated TCP stream.
var udpSock: Int32 = -1
var udpTokenW0: UInt32 = 0
var udpTokenW1: UInt32 = 0
var motionSeq: UInt32 = 0
var lastTcpMotionNanos: UInt64 = 0
// Older receivers ignore "P <seq> <x> <y>". Only use the sequenced form when
// the receiver advertised the UDP channel, which implies the new protocol.
var seqP = false

func sendAbsLine(_ fx: Int, _ fy: Int, _ seq: UInt32) {
    send(seqP ? "P \(seq) \(fx) \(fy)" : "P \(fx) \(fy)")
}

func nextSeq() -> UInt32 { motionSeq &+= 1; return motionSeq }

func hexToData(_ s: String) -> Data? {
    guard s.count % 2 == 0, !s.isEmpty else { return nil }
    var out = Data(capacity: s.count / 2)
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
        out.append(b)
        i = j
    }
    return out
}

func connectUDP(host: String, port: Int) -> Int32 {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_DGRAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { return -1 }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard fd >= 0, connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { return -1 }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    return fd
}

/// Parses "OK abs udp=<port> <hex token>" from the handshake.
func udpEndpoint(in okLine: String) -> (Int, Data)? {
    let parts = okLine.split(separator: " ")
    guard let i = parts.firstIndex(where: { $0.hasPrefix("udp=") }),
          let port = Int(parts[i].dropFirst(4)),
          i + 1 < parts.count,
          let tok = hexToData(String(parts[i + 1])) else { return nil }
    return (port, tok)
}

func sendMotionUDP(_ x: Int, _ y: Int, _ seq: UInt32) {
    guard udpSock >= 0 else { return }
    // <8s token><u32 seq><i32 x><i32 y>, big-endian: a 20-byte stack tuple
    // instead of four Data appends per motion packet.
    var pkt = (udpTokenW0.bigEndian, udpTokenW1.bigEndian, seq.bigEndian,
               Int32(x).bigEndian, Int32(y).bigEndian)
    withUnsafeBytes(of: &pkt) { _ = write(udpSock, $0.baseAddress, 20) }
}

/// Splits the 8-byte UDP token into two big-endian words once per connection.
func setUDPToken(_ tok: Data) {
    udpTokenW0 = 0
    udpTokenW1 = 0
    let b = [UInt8](tok)
    guard b.count == 8 else { return }
    for i in 0..<4 {
        udpTokenW0 = (udpTokenW0 << 8) | UInt32(b[i])
        udpTokenW1 = (udpTokenW1 << 8) | UInt32(b[i + 4])
    }
}

// getline grows its heap buffer only to the longest line actually received;
// the old fixed 2 MB lineBuf was resident for the whole process lifetime.
var lineReadPtr: UnsafeMutablePointer<CChar>?
var lineReadCap = 0
func readLine(_ fp: UnsafeMutablePointer<FILE>) -> String? {
    guard getline(&lineReadPtr, &lineReadCap, fp) >= 0, let p = lineReadPtr else { return nil }
    return String(cString: p).trimmingCharacters(in: .whitespacesAndNewlines)
}

enum ConnectResult {
    case ok
    case badCode
    case failed(String)
}

/// Dialogs only make sense for the bundled app; a terminal run already prints.
let inAppBundle = Bundle.main.bundlePath.hasSuffix(".app")

func warnUser(_ title: String, _ body: String) {
    logLine("\(title): \(body)")
    guard inAppBundle else { return }
    let a = NSAlert()
    a.messageText = title
    a.informativeText = body
    a.addButton(withTitle: "OK")
    app.activate(ignoringOtherApps: true)
    a.runModal()
}

func askToRetry(_ title: String, _ body: String) -> Bool {
    guard inAppBundle else { return false }
    let a = NSAlert()
    a.messageText = title
    a.informativeText = body
    a.addButton(withTitle: "Try Again")
    a.addButton(withTitle: "Cancel")
    app.activate(ignoringOtherApps: true)
    return a.runModal() == .alertFirstButtonReturn
}

/// Runs AppKit work on the main thread. The connect attempt itself runs on a
/// background queue so a stalled receiver cannot freeze the menu bar, but the
/// pairing dialog and result alerts still belong on the main thread.
func onMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread { return body() }
    return DispatchQueue.main.sync(execute: body)
}

func randomHex(_ bytes: Int) -> String {
    var out = ""
    for _ in 0..<bytes { out += String(format: "%02x", UInt8.random(in: 0...255)) }
    return out
}

/// Connects and authenticates. Returns false instead of exiting, so a failed or
/// declined connection just leaves Glide running disconnected for the menu.
func establish(promptForCode: Bool) -> ConnectResult {
    guard let fd = connectTCP(host: args[1], port: args[2]) else {
        return .failed("cannot reach \(args[1]):\(args[2])")
    }
    sock = fd
    guard let fp = fdopen(fd, "r") else {
        close(fd); sock = -1
        return .failed("socket error")
    }
    // A receiver can accept the TCP connection and then not speak (another
    // client attached, or a wedged process). Without this, the challenge read
    // would wait forever.
    setReadTimeout(fd, 5)
    func abort(_ why: String) -> ConnectResult {
        logLine(why)
        fclose(fp)
        sock = -1
        return .failed(why)
    }
    errno = 0
    guard let challenge = readLine(fp) else {
        let timedOut = (errno == EAGAIN || errno == EWOULDBLOCK)
        return abort(timedOut
            ? "\(args[1]) accepted the connection but did not answer in time. "
            + "The receiver may still be attached to an old client; restart it with "
            + "`systemctl --user restart glide` on the Linux machine, then try again."
            : "\(args[1]) did not answer with a Glide handshake")
    }
    guard challenge.hasPrefix("CHALLENGE ") else {
        return abort("\(args[1]) did not answer with a Glide handshake")
    }
    let chParts = challenge.split(separator: " ")
    guard chParts.count >= 2 else { return abort("malformed challenge") }
    let nonce = String(chParts[1])
    let authMode = chParts.count > 2 ? String(chParts[2]) : "token"
    logLine("handshake with \(args[1]): \(authMode) mode")

    func authResponse(_ secret: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8),
                                                  using: SymmetricKey(data: Data(secret.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }
    let deviceName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    var cfgKey = storedKeys()[args[1]] ?? ""

    switch authMode {
    case "token":
        guard sendSync("AUTH " + authResponse(args[3])) else { return abort("send failed") }
    case "key":
        guard !cfgKey.isEmpty else {
            return abort("\(args[1]) wants a paired device and this Mac has no key; choose it from the menu to pair")
        }
        guard sendSync("AUTH " + authResponse(cfgKey)) else { return abort("send failed") }
    default:
        // Pairing needs a human. At launch we refuse rather than interrupt with
        // a dialog before a machine has even been chosen.
        let given = opt("--code", "")
        guard promptForCode || !given.isEmpty else {
            return abort("\(args[1]) needs pairing; choose it from the Linux machine menu")
        }
        let code = given.isEmpty ? (onMain { askForPairingCode() } ?? "") : given
        guard !code.isEmpty else { return abort("pairing cancelled") }
        guard sendSync("AUTH " + authResponse(code)) else { return abort("send failed") }
        errno = 0
        let pairedReply = readLine(fp)
        if pairedReply == nil && (errno == EAGAIN || errno == EWOULDBLOCK) {
            // We authenticated, then the receiver went quiet for the whole 5 s
            // read timeout. Current receiver.py acknowledges PAIRED first;
            // old copies waited for KEY before acknowledging, so each side
            // waited for the other and the Mac hung up without sending a key.
            return abort("\(args[1]) accepted the code but did not answer (5 s timeout). "
                       + "It is likely running an older receiver.py that waits for the KEY "
                       + "before sending PAIRED. Update receiver.py on the Linux machine "
                       + "and restart the receiver.")
        }
        let paired = pairedReply ?? ""
        guard paired == "PAIRED" else {
            logLine("pairing code rejected")
            fclose(fp)
            sock = -1
            return .badCode
        }
        cfgKey = randomHex(32)
        guard sendSync("KEY \(cfgKey) \(deviceName)") else { return abort("send failed") }
        saveConfig(host: args[1], port: args[2], token: args[3],
                   options: Array(args.dropFirst(4)).filter { $0 != "--save" && $0 != "--code" },
                   key: cfgKey)
        logLine("paired with \(args[1]) as \(deviceName)")
    }

    let okLine = readLine(fp) ?? ""
    guard okLine.hasPrefix("OK") else {
        logLine("auth rejected in \(authMode) mode against \(args[1])")
        if authMode == "token" {
            return abort("The Linux machine rejected the saved token. If it is a new machine, "
                       + "either run receiver.py there without --token (pairing mode) and pick it "
                       + "from the Linux machine menu, or give its token via Connect to host….")
        }
        if authMode == "key" {
            return abort("The Linux machine does not recognise this Mac's device key. It may have "
                       + "been reset or re-paired: run receiver.py --pair-new there, then use "
                       + "Forget pairing and pick the machine again.")
        }
        return abort("authentication failed")
    }
    let receiverHasAbs = okLine.split(separator: " ").contains("abs")
    if okLine.contains("udp=") { seqP = true }
    if absMotion && !receiverHasAbs {
        logLine("receiver has no absolute pointer device; using relative motion")
        absMotion = false
    }
    if useUDP {
        if !receiverHasAbs {
            logLine("--udp needs the absolute pointer device; staying on tcp")
            useUDP = false
        } else if let (port, tok) = udpEndpoint(in: okLine) {
            seqP = true
            udpSock = connectUDP(host: args[1], port: port)
            if udpSock >= 0 {
                setUDPToken(tok)
                logLine("motion: udp \(args[1]):\(port)")
            } else {
                logLine("cannot reach udp port \(port); staying on tcp")
            }
        } else {
            logLine("receiver offers no udp channel; staying on tcp")
        }
    }

    linkGeneration += 1
    let generation = linkGeneration
    // The handshake is done; let the reader block normally from here on.
    setReadTimeout(fd, 0)
    linkOpen = true
    logLine("connected to \(args[1])")
    DispatchQueue.main.async {
        if linkOpen && !remote { startEdgeMonitor() }
    }
    DispatchQueue.global().async {
        while let line = readLine(fp) { if useClipboard { handleIncoming(line) } }
        fclose(fp)   // the reader owns the FILE now
        DispatchQueue.main.async {
            if generation == linkGeneration { linkLost(generation: generation) }
        }
    }
    return .ok
}

/// Tears the current link down and dials again without relaunching, so the menu
/// bar icon never blinks out. The dial and handshake run off the main thread:
/// a dead receiver used to freeze the menu (and the pointer) for the kernel's
/// TCP timeout.
func reconnectNow(prompt: Bool = true) {
    guard !reconnecting else { return }
    reconnecting = true

    // Hand control back before touching the socket. If the attempt fails, the
    // Mac must not be left frozen with its pointer captured and no link to
    // forward to.
    if remote { leaveRemote(to: nil) }
    linkOpen = false
    if sock >= 0 { shutdown(sock, SHUT_RDWR); sock = -1 }
    if udpSock >= 0 { close(udpSock); udpSock = -1 }
    seqP = false
    lastSentX = Int.min; lastSentY = Int.min
    absMotion = wantAbsMotion
    useUDP = wantUseUDP
    restorePointer()
    menuBar?.refresh()

    DispatchQueue.global(qos: .userInitiated).async {
        var attempts = 0
        while true {
            let result = establish(promptForCode: prompt)
            var retry = false
            DispatchQueue.main.sync {
                switch result {
                case .ok:
                    reconnecting = false
                    menuBar?.refresh()
                case .badCode:
                    attempts += 1
                    retry = prompt && attempts < 4
                        && askToRetry("Pairing code rejected",
                                      "The Linux machine did not accept that code.\n\n"
                                    + "Codes are one-time, expire after 10 minutes, and a receiver restart "
                                    + "issues a new one. Read the current code on the Linux machine with:\n\n"
                                    + "cat ~/.config/glide/pairing-code\n"
                                    + "journalctl --user -u glide -n 20 | grep PAIRING | tail -1")
                    if !retry {
                        if prompt { warnUser("Not connected", "Pairing was not completed.") }
                        reconnecting = false
                        menuBar?.refresh()
                    }
                case .failed(let why):
                    if prompt { warnUser("Could not connect", why) }
                    reconnecting = false
                    menuBar?.refresh()
                }
            }
            if !retry { return }
        }
    }
}

// Launch connects only when it can do so without asking. A receiver that wants a
// pairing code is left for the menu, so no dialog appears before a machine has
// been chosen. The attempt itself is started after the menu bar exists (see the
// bottom of the file), so a slow host cannot delay the icon appearing.
let pairNowFlag = (loadConfig()["pairNow"] as? Bool) ?? false
if pairNowFlag { patchConfig { $0["pairNow"] = false } }
let launchPrompt = pairNowFlag || !opt("--code", "").isEmpty
let shouldConnectAtLaunch = !args.contains("--choose")

// Filled in once the event tap is live; nil until the menu bar item is built.
var menuBar: MenuBar?

// MARK: - clipboard sync

var lastClip = NSPasteboard.general.string(forType: .string) ?? ""
var lastChange = NSPasteboard.general.changeCount

func handleIncoming(_ line: String) {
    guard line.hasPrefix("C "),
          let d = Data(base64Encoded: String(line.dropFirst(2))),
          let s = String(data: d, encoding: .utf8) else { return }
    DispatchQueue.main.async {
        guard s != lastClip else { return }
        lastClip = s
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        lastChange = pb.changeCount
    }
}

/// The peer closed the connection (or we did). Hand the pointer back and keep
/// running, so reconnecting does not mean relaunching. A caller may pass the
/// generation it was working on, so a write error from an already-replaced
/// link cannot tear down the new one.
func linkLost(generation: Int? = nil) {
    guard linkOpen else { return }
    if let g = generation, g != linkGeneration { return }
    linkOpen = false          // first, so leaveRemote's sends are dropped
    if remote { leaveRemote(to: nil) }
    restorePointer()
    logLine("link closed")
    menuBar?.refresh()
}

func disconnectLink() {
    guard linkOpen else { return }
    if remote { leaveRemote(to: nil) }
    send("R")
    drainSends()
    linkOpen = false
    shutdown(sock, SHUT_RDWR)   // unblocks the reader thread
    restorePointer()
    logLine("disconnected from the Linux machine")
    menuBar?.refresh()
}

// Always scheduled, because the menu can turn sync on later. When it is off the
// guard makes this a no-op, so there is no wakeup cost beyond the timer itself.
let clipTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    guard useClipboard else { return }
    let pb = NSPasteboard.general
    guard pb.changeCount != lastChange else { return }
    lastChange = pb.changeCount
    guard let s = pb.string(forType: .string), s != lastClip,
          s.utf8.count < 500_000 else { return }
    lastClip = s
    send("C " + Data(s.utf8).base64EncodedString())
}
clipTimer.tolerance = 0.5  // lets macOS batch these wake-ups with other activity

// MARK: - key maps (macOS virtual keycode -> Linux evdev code, US layout)

let keyMap: [Int64: Int] = [
    0: 30, 1: 31, 2: 32, 3: 33, 4: 35, 5: 34, 6: 44, 7: 45, 8: 46, 9: 47,
    10: 86,  // ISO extra key (UK layout)
    11: 48, 12: 16, 13: 17, 14: 18, 15: 19, 16: 21, 17: 20,
    18: 2, 19: 3, 20: 4, 21: 5, 22: 7, 23: 6, 24: 13, 25: 10, 26: 8, 27: 12,
    28: 9, 29: 11, 30: 27, 31: 24, 32: 22, 33: 26, 34: 23, 35: 25,
    36: 28, 37: 38, 38: 36, 39: 40, 40: 37, 41: 39, 42: 43, 43: 51, 44: 53,
    45: 49, 46: 50, 47: 52, 48: 15, 49: 57, 50: 41, 51: 14, 53: 1,
    // modifiers: Cmd is sent as Ctrl so Cmd+C/V/etc. work on Linux
    54: 97, 55: 29, 56: 42, 57: 58, 58: 56, 59: 29, 60: 54, 61: 100, 62: 97,
    122: 59, 120: 60, 99: 61, 118: 62, 96: 63, 97: 64, 98: 65, 100: 66,
    101: 67, 109: 68, 103: 87, 111: 88,
    123: 105, 124: 106, 125: 108, 126: 103,
    117: 111, 115: 102, 119: 107, 116: 104, 121: 109,
]

/// Resolves a macOS virtual keycode to the Linux evdev code to send.
/// With --cmd-super both Command keys become Meta (Super); everything else
/// uses the static table above.
func evdevKey(_ code: Int64) -> Int? {
    if cmdAsSuper {
        if code == 55 { return 125 }   // left Command  -> KEY_LEFTMETA
        if code == 54 { return 126 }   // right Command -> KEY_RIGHTMETA
    }
    return keyMap[code]
}

let modFlag: [Int64: CGEventFlags] = [
    54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
    58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
    57: .maskAlphaShift,
]

// MARK: - handoff state

var ignoreUntilNanos: UInt64 = 0  // ignore synthetic movement our own cursor warp can cause
var remote = false          // true while the Linux machine has control
var armed = true            // false right after returning, until the cursor leaves the edge
var rx = 0.0, ry = 0.0      // true cursor position on the Linux screen, in Linux px
var pin = CGPoint.zero      // where the Mac cursor is parked while Linux has control

// Linux-side equivalent of `armed`. Right after crossing in, the cursor sits a
// few pixels from the shared edge, so a small settle of the hand reads as "pushed
// back out" and bounces control to the Mac. Require a deliberate move inward
// before the return edge goes live.
var remoteArmed = false
var entryX = 0.0, entryY = 0.0
var lastEdgeLogNanos: UInt64 = 0

// Safety net for the Mac pointer while Linux owns it. Running the timer only
// while remote avoids 10 idle wakeups/s for the entire life of the menu bar app.
var pointerWatchdog: Timer?
func startPointerWatchdog() {
    guard pointerWatchdog == nil else { return }
    let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
        guard remote else { return }
        // Backstop: pull the pointer home unconditionally. The position API reports
        // the frozen disassociated value, so a drift test against it is useless —
        // just re-park on a timer as well as on every event.
        CGWarpMouseCursorPosition(pin)
        CGAssociateMouseAndMouseCursorPosition(0)
        keepCursorHidden()
    }
    t.tolerance = 0.05
    pointerWatchdog = t
}
func stopPointerWatchdog() {
    pointerWatchdog?.invalidate()
    pointerWatchdog = nil
}

func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }

// Mouse movement is batched: deltas accumulate and go out in one message about
// every `batchMs`, instead of one network write per hardware event. The flush runs
// as a one-shot timer only while there is pending motion, so the process is idle
// otherwise.
//
// Positions stay Double and only the whole part is transmitted, with the
// fraction carried over to the next flush. Truncating to integers per event is
// what creates a dead zone for slow movement, so never drop the remainder.
var pendDX = 0.0, pendDY = 0.0
var flushScheduled = false
var motionDirty = false
var lastSentX = Int.min, lastSentY = Int.min

@discardableResult
func flushMotion() -> Bool {
    flushScheduled = false
    guard motionDirty else { return false }
    motionDirty = false
    if absMotion {
        // Absolute mode: the receiver just plants the cursor where we say, on a
        // device the compositor does not accelerate. `rx`/`ry` ARE the cursor
        // position, so hitting the edge is known immediately and the return is
        // not delayed by pointer-acceleration drift.
        pendDX = 0; pendDY = 0
        let fx = Int(clamp(rx / W, 0, 1) * 32767)
        let fy = Int(clamp(ry / H, 0, 1) * 32767)
        guard fx != lastSentX || fy != lastSentY else { return false }
        lastSentX = fx; lastSentY = fy
        let seq = nextSeq()
        if udpSock >= 0 {
            sendMotionUDP(fx, fy, seq)
            // Low-rate TCP copy. If the datagrams are being dropped somewhere on
            // the path, the cursor still moves coarsely instead of not at all.
            let now = nowNanos()
            if now &- lastTcpMotionNanos > 250_000_000 {
                lastTcpMotionNanos = now
                sendAbsLine(fx, fy, seq)
            }
        } else {
            sendAbsLine(fx, fy, seq)
        }
        return true
    }
    let dx = Int(pendDX)  // truncates toward zero, keeping the leftover's sign
    let dy = Int(pendDY)
    guard dx != 0 || dy != 0 else { return false }
    pendDX -= Double(dx)
    pendDY -= Double(dy)
    if debug { print("flush M \(dx) \(dy) (carry \(pendDX), \(pendDY))") }
    send("M \(dx) \(dy)")
    return true
}

func queueMotion(dx: Double, dy: Double) {
    // Absolute mode reads rx/ry directly at flush, so the pending accumulators
    // are only needed for relative motion.
    if !absMotion {
        // Deltas arrive already scaled by `speed` (see remoteMove).
        pendDX += dx
        pendDY += dy
    }
    motionDirty = true
    guard !flushScheduled else { return }
    flushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + batchMs / 1000) { flushMotion() }
}

func sendPos() {
    let fx = Int(clamp(rx / W, 0, 1) * 32767)
    let fy = Int(clamp(ry / H, 0, 1) * 32767)
    lastSentX = fx; lastSentY = fy
    let seq = nextSeq()
    sendAbsLine(fx, fy, seq)
    sendMotionUDP(fx, fy, seq)
    lastTcpMotionNanos = nowNanos()
}

func enterRemote(x: Double, y: Double) {
    pendDX = 0; pendDY = 0  // don't drag Mac-side leftovers onto the remote
    motionDirty = false
    stopEdgeMonitor()
    remote = true
    // Mouse events are only tapped while Linux owns the pointer or the cursor
    // is near the configured edge. Enable the mouse tap before returning to
    // the run loop so the very next move is captured.
    setMouseTapEnabled(true)
    // Park the Mac cursor in the middle of the menu bar: nothing there highlights on
    // hover, and it avoids the Dock and screen corners (Hot Corners, Mission Control).
    pin = CGPoint(x: bounds.midX, y: bounds.minY + 12)
    ignoreUntilNanos = nowNanos() &+ 150_000_000
    startPointerWatchdog()
    CGWarpMouseCursorPosition(pin)
    let err = CGAssociateMouseAndMouseCursorPosition(0)  // freeze the Mac cursor
    hidePointer()
    logLine("-> Linux  associate(0)=\(err.rawValue) hides=\(cursorHides)")
    // enter a little inside the edge, so jitter doesn't count as "going back"
    rx = clamp(x, 20, W - 21)
    ry = clamp(y, 20, H - 21)
    entryX = rx; entryY = ry
    remoteArmed = false
    send("R")
    sendPos()
    menuBar?.refresh()
    print("-> Linux")
}
func leaveRemote(to p: CGPoint?) {
    if debug { print("leaving: est=(\(Int(rx)),\(Int(ry)))") }
    flushMotion()
    remote = false
    setMouseTapEnabled(false)
    stopPointerWatchdog()
    remoteArmed = false
    // move the Linux cursor off whatever it was resting on, then release keys
    let px = Int(clamp(parkX / W, 0, 1) * 32767)
    let py = Int(clamp(parkY / H, 0, 1) * 32767)
    sendAbsLine(px, py, nextSeq())
    send("R")
    CGAssociateMouseAndMouseCursorPosition(1)
    showPointer()
    logLine("<- Mac  hides=\(cursorHides)")
    armed = false
    if let p = p {
        CGWarpMouseCursorPosition(p)
        // The window server sometimes ignores a warp issued in the same turn as
        // the re-association, which leaves the cursor back at the parked
        // menu-bar spot. Check the real cursor and re-issue once if needed.
        if let loc = CGEvent(source: nil)?.location,
           abs(loc.x - p.x) > 6 || abs(loc.y - p.y) > 6 {
            CGWarpMouseCursorPosition(p)
            if debug {
                let now = CGEvent(source: nil)?.location ?? .zero
                print("warp retry: wanted (\(Int(p.x)),\(Int(p.y))) got (\(Int(now.x)),\(Int(now.y)))")
            }
        }
    }
    print("<- Mac")
    if linkOpen { startEdgeMonitor() }
    menuBar?.refresh()
}

// Mac cursor hit the configured edge while pushing outward?
func tryEnter(loc: CGPoint, dx: Double, dy: Double) -> Bool {
    // No link means nowhere to send the pointer: let it behave normally at the
    // screen edge instead of freezing it for a machine we are not talking to.
    guard linkOpen else { return false }
    // fast path: nothing to do unless the cursor is touching the screen edges
    let nearEdge = loc.x >= bounds.maxX - 1 || loc.x <= bounds.minX ||
                   loc.y <= bounds.minY || loc.y >= bounds.maxY - 1
    guard nearEdge else { armed = true; return false }
    let atConfiguredEdge: Bool
    switch edge {
    case .right:  atConfiguredEdge = loc.x >= bounds.maxX - 1
    case .left:   atConfiguredEdge = loc.x <= bounds.minX
    case .top:    atConfiguredEdge = loc.y <= bounds.minY
    case .bottom: atConfiguredEdge = loc.y >= bounds.maxY - 1
    }
    if atConfiguredEdge {
        let now = nowNanos()
        if now &- lastEdgeLogNanos > 1_000_000_000 {
            lastEdgeLogNanos = now
            logLine("edge: cursor at \(edge.rawValue) edge, armed=\(armed), d=(\(Int(dx)),\(Int(dy))) — switching=\(armed)")
        }
    }
    guard armed else { return false }   // just came back: wait until the cursor moves away
    let fx = clamp((loc.x - bounds.minX) / bounds.width, 0, 1)
    let fy = clamp((loc.y - bounds.minY) / bounds.height, 0, 1)
    switch edge {
    case .right where loc.x >= bounds.maxX - 1 && dx > 0:  enterRemote(x: 0, y: fy * H)
    case .left where loc.x <= bounds.minX && dx < 0:       enterRemote(x: W - 1, y: fy * H)
    case .top where loc.y <= bounds.minY && dy < 0:        enterRemote(x: fx * W, y: H - 1)
    case .bottom where loc.y >= bounds.maxY - 1 && dy > 0: enterRemote(x: fx * W, y: 0)
    default: return false
    }
    return true
}

// Cursor is on Linux: move it, or hand control back at the return edge.
func remoteMove(dx: Double, dy: Double) {
    // Scale exactly once, here. The same scaled value drives both the estimate
    // and the bytes on the wire, so the estimate cannot drift relative to what
    // Linux actually receives (it used to run away at speed != 1.0, which is why
    // the cursor came back at a corner instead of the edge).
    let sx = dx * speed, sy = dy * speed
    rx += sx
    ry += sy
    if debug { print("remote d=(\(sx),\(sy)) est=(\(Int(rx)),\(Int(ry))) of \(Int(W))x\(Int(H))") }
    // Arm the return edge only after a deliberate move away from it.
    if !remoteArmed {
        let margin: Double = 30
        switch edge {
        case .right where rx > entryX + margin:  remoteArmed = true
        case .left where rx < entryX - margin:   remoteArmed = true
        case .top where ry < entryY - margin:    remoteArmed = true
        case .bottom where ry > entryY + margin: remoteArmed = true
        default: break
        }
    }
    var back: CGPoint? = nil
    let m: Double = 10  // dead zone: a deliberate push past the edge is needed to return
    let k: Double = 4    // land just inside the edge, not 80pt into the screen
    switch edge {
    case .right where remoteArmed && rx < -m:
        let fy = clamp(ry / H, 0, 1)
        back = CGPoint(x: bounds.maxX - k,
                       y: clamp(bounds.minY + fy * bounds.height, bounds.minY + k, bounds.maxY - k))
    case .left where remoteArmed && rx > W - 1 + m:
        let fy = clamp(ry / H, 0, 1)
        back = CGPoint(x: bounds.minX + k,
                       y: clamp(bounds.minY + fy * bounds.height, bounds.minY + k, bounds.maxY - k))
    case .top where remoteArmed && ry > H - 1 + m:
        let fx = clamp(rx / W, 0, 1)
        back = CGPoint(x: clamp(bounds.minX + fx * bounds.width, bounds.minX + k, bounds.maxX - k),
                       y: bounds.minY + k)
    case .bottom where remoteArmed && ry < -m:
        let fx = clamp(rx / W, 0, 1)
        back = CGPoint(x: clamp(bounds.minX + fx * bounds.width, bounds.minX + k, bounds.maxX - k),
                       y: bounds.maxY - k)
    default: break
    }
    if let p = back {
        if debug { print("return at (\(Int(p.x)),\(Int(p.y))) from est(\(Int(rx)),\(Int(ry)))") }
        leaveRemote(to: p)
        return
    }
    // keep the estimate just past each edge, so a deliberate push can still return
    rx = clamp(rx, -m - 1, W + m)
    ry = clamp(ry, -m - 1, H + m)
    queueMotion(dx: sx, dy: sy)
}

// MARK: - discovery

/// Tailscale's CLI, wherever it happens to be installed. The GUI app ships a
/// usable copy too, so Finder launches (minimal PATH) still work.
func tailscalePath() -> String? {
    let candidates = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Online tailnet peers, as (name, address) pairs.
func tailnetPeers(_ tool: String) -> [(String, String, Bool)] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = ["status", "--json"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let peers = obj["Peer"] as? [String: Any] else { return [] }
    var out: [(String, String, Bool)] = []
    for case let d as [String: Any] in peers.values {
        guard let ips = d["TailscaleIPs"] as? [String],
              let host = ips.first(where: { $0.contains(".") }) else { continue }
        let name = (d["HostName"] as? String) ?? host
        out.append((name, host, (d["Online"] as? Bool) == true))
    }
    return out
}

/// Connects and reads the CHALLENGE line, which also reveals how this receiver
/// wants to be authenticated. "busy" means something accepted the TCP
/// connection but did not speak Glide in time (usually another client attached).
func probeGlide(host: String, port: Int, timeout: Double) -> String? {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { return nil }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    var connected = connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0
    if !connected && errno == EINPROGRESS {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&pfd, 1, Int32(timeout * 1000)) > 0 {
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            connected = err == 0
        }
    }
    guard connected else { return nil }
    _ = fcntl(fd, F_SETFL, flags)
    var tv = timeval()
    // A zero timeval means "block forever", so make sure the sub-second part
    // survives: a 0.8 s timeout must not become 0 s.
    tv.tv_sec = Int(timeout)
    tv.tv_usec = __darwin_suseconds_t((timeout - Double(Int(timeout))) * 1_000_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var buf = [CChar](repeating: 0, count: 256)
    let n = read(fd, &buf, 255)
    guard n > 0 else { return "busy" }
    let line = String(cString: buf)
    guard line.hasPrefix("CHALLENGE") else { return "busy" }
    let parts = line.split(separator: " ")
    return parts.count > 2 ? String(parts[2]) : "token"
}

/// (name, host, mode) discovered devices; mode nil entries are not stored.
var discovered: [(String, String, String)] = []
var discoveryRunning = false
let discoverLock = NSLock()

var lastScan = Date.distantPast

/// Scans the tailnet. On completion `onDone` runs on the main thread so an open
/// menu can be repopulated in place.
func refreshDevices(force: Bool = false, onDone: (() -> Void)? = nil) {
    // A probe is a real client as far as the receiver is concerned, and it only
    // serves one at a time. Probing while a connect is in flight can steal the
    // handshake or make the receiver look busy.
    guard !reconnecting else { onDone?(); return }
    guard !discoveryRunning, let tool = tailscalePath() else { return }
    guard force || Date().timeIntervalSince(lastScan) > 1 else { onDone?(); return }
    discoveryRunning = true
    lastScan = Date()
    let port = Int(args[2]) ?? 24800
    DispatchQueue.global(qos: .utility).async {
        let peers = tailnetPeers(tool)
        var found: [(String, String, String)] = []
        let lock = NSLock()
        let current = args[1]
        // Only skip probing the saved host while we are actually attached to it.
        // Disconnected, it is the machine the user most wants to click, so it
        // must be probed and stay enabled.
        let attached = linkOpen
        DispatchQueue.concurrentPerform(iterations: peers.count) { i in
            let (name, host, online) = peers[i]
            guard online else {
                lock.lock(); found.append((name, host, "offline")); lock.unlock()
                return
            }
            if attached && host == current {
                // Ourselves: the receiver serves one client, so probing would
                // just report "busy". Show it as connected instead.
                lock.lock(); found.append((name, host, "current")); lock.unlock()
                return
            }
            if let mode = probeGlide(host: host, port: port, timeout: 0.5) {
                lock.lock(); found.append((name, host, mode)); lock.unlock()
            }
        }
        DispatchQueue.main.async {
            discovered = found.sorted { $0.0.lowercased() < $1.0.lowercased() }
            discoveryRunning = false
            onDone?()
        }
    }
}

// MARK: - menu bar

/// The status glyph: two little displays, laid out the same way as the screens
/// themselves. Whichever machine owns the pointer is filled in, so a glance
/// says "the pointer is over there" before the tooltip is read. The glyph is a
/// template image, so the menu bar supplies its own light/dark ink; the state
/// change is the fill, not a loud tint.
// Refresh runs on every handoff; the glyph only depends on these few states.
var statusIconCache: [String: NSImage] = [:]
func statusIcon(connected: Bool, remote: Bool, edge: Edge) -> NSImage {
    let cacheKey = "\(connected)-\(remote)-\(edge.rawValue)"
    if let cached = statusIconCache[cacheKey] { return cached }
    let size = NSSize(width: 22, height: 18)
    let image = NSImage(size: size, flipped: false) { _ in
        NSColor.black.setFill()
        NSColor.black.setStroke()

        let vertical = (edge == .top || edge == .bottom)
        let paneW: CGFloat = vertical ? 10.6 : 8.6
        let paneH: CGFloat = vertical ? 4.9 : 6.4
        let gap: CGFloat = vertical ? 1.8 : 2.4
        let totalW = vertical ? paneW : paneW * 2 + gap
        let totalH = vertical ? paneH * 2 + gap : paneH
        let x0 = (size.width - totalW) / 2
        let y0 = (size.height - totalH) / 2 + 1.6

        // This Mac's screen first; the Linux one sits on the chosen side.
        let mac: NSRect, linux: NSRect
        if vertical {
            let linuxBelow = (edge == .bottom)
            mac = NSRect(x: x0, y: linuxBelow ? y0 + paneH + gap : y0,
                         width: paneW, height: paneH)
            linux = NSRect(x: x0, y: linuxBelow ? y0 : y0 + paneH + gap,
                           width: paneW, height: paneH)
        } else {
            let linuxRight = (edge == .right)
            mac = NSRect(x: linuxRight ? x0 : x0 + paneW + gap, y: y0,
                         width: paneW, height: paneH)
            linux = NSRect(x: linuxRight ? x0 + paneW + gap : x0, y: y0,
                           width: paneW, height: paneH)
        }

        func drawPane(_ r: NSRect, filled: Bool) {
            let p = NSBezierPath(roundedRect: r, xRadius: 1.7, yRadius: 1.7)
            p.lineWidth = 1.25
            filled ? p.fill() : p.stroke()
        }
        drawPane(mac, filled: connected && !remote)
        drawPane(linux, filled: connected && remote)

        // A pointer resting just below the shared edge. It makes the glyph read
        // as "the cursor moves between screens" rather than as two generic
        // displays, and it disappears when there is no link to move across.
        guard connected else { return true }
        let arrow: [(CGFloat, CGFloat)] = [
            (0, 0), (0, 9), (2.1, 7.2), (3.6, 10.7), (5, 10.1), (3.5, 6.7), (5.9, 6.7),
        ]
        let s: CGFloat = vertical ? 0.44 : 0.48
        let origin = NSPoint(x: vertical ? x0 + totalW + 1.6 : (size.width - 5.9 * s) / 2,
                             y: vertical ? y0 + totalH / 2 : y0 - 1.1)
        let pointer = NSBezierPath()
        for (i, p) in arrow.enumerated() {
            let q = NSPoint(x: origin.x + p.0 * s, y: origin.y - p.1 * s)
            if i == 0 { pointer.move(to: q) } else { pointer.line(to: q) }
        }
        pointer.close()
        pointer.fill()
        return true
    }
    image.isTemplate = true
    statusIconCache[cacheKey] = image
    return image
}

/// Status item + menu. The menu is rebuilt every time it opens (see
/// `menuNeedsUpdate`) so it always reflects live state, and the icon is
/// refreshed immediately on a handoff so the menu bar shows who owns the pointer.
final class MenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    /// True while the event tap is unavailable because the bundle has not been
    /// granted Input Monitoring / Accessibility yet.
    var needsPermission = false
    /// Live label above the speed slider, updated while dragging.
    private var speedLabel: NSMenuItem?
    private var sliderContainer: NSView?
    private var speedSlider: NSSlider?
    /// The "Linux machine" submenu, kept so a scan that finishes while the menu
    /// is open can repopulate it in place.
    private var devicesMenu: NSMenu?

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false   // we set isEnabled explicitly on the info rows
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        installMainMenu()
        refresh()
    }

    /// An accessory app still answers the standard Quit key equivalent only if
    /// it has a main menu to route ⌘Q to. Without this, ⌘Q while Glide is
    /// focused (its menu open or a dialog up) did nothing at all.
    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Glide")
        let quitItem = NSMenuItem(title: "Quit Glide", action: #selector(quit), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    func refresh() {
        guard let button = item.button else { return }
        let icon = statusIcon(connected: linkOpen, remote: remote, edge: edge)
        icon.accessibilityDescription = needsPermission ? "Glide needs permission"
            : reconnecting ? "Glide reconnecting"
            : !linkOpen ? "Glide disconnected"
            : remote ? "Glide: Linux has the pointer"
            : "Glide: this Mac has the pointer"
        button.image = icon
        // The filled pane already says who owns the pointer. Keep the ink
        // monochrome on purpose: tinting the whole glyph blue on every handoff
        // is far louder than the state is worth.
        button.contentTintColor = needsPermission ? .systemOrange
                               : !linkOpen ? .secondaryLabelColor : nil
        button.toolTip = needsPermission
            ? "Glide needs Input Monitoring and Accessibility permission — click to fix"
            : reconnecting
            ? "Glide — reconnecting to the Linux machine…"
            : !linkOpen
            ? "Glide — disconnected from the Linux machine"
            : remote
            ? "Glide — Linux has the pointer (⌃⌥⌘L takes it back)"
            : "Glide — this Mac has the pointer (⌃⌥⌘L sends it to Linux)"
    }

    /// Devices are scanned when the menu opens, not on a background timer.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        refreshDevices { [weak self] in
            guard let self, let devices = self.devicesMenu else { return }
            self.fillDevices(devices)
        }
    }

    private func fillDevices(_ devicesMenu: NSMenu) {
        devicesMenu.removeAllItems()
        if discovered.isEmpty {
            let row = NSMenuItem(title: discoveryRunning ? "Scanning…" : "None found",
                                 action: nil, keyEquivalent: "")
            row.isEnabled = false
            devicesMenu.addItem(row)
        } else {
            for (name, host, mode) in discovered {
                let state: String
                switch mode {
                case "current": state = "connected"
                case "offline": state = "offline"
                case "pair":    state = "needs pairing"
                case "key":     state = "paired"
                case "busy":    state = "in use"
                default:        state = "token"
                }
                let row = NSMenuItem(title: "\(name) — \(state)",
                                     action: #selector(connectTo(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = host
                row.state = (host == args[1]) ? .on : .off
                if mode == "offline" || mode == "current" || reconnecting { row.isEnabled = false }
                devicesMenu.addItem(row)
            }
        }
        devicesMenu.addItem(.separator())
        let hostItem = add(to: devicesMenu, "Connect to host…", #selector(askForHost))
        hostItem.isEnabled = !reconnecting
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // First run (or after a rebuild changed the signature): the only useful
        // things to offer are the two permission panes and a way out.
        if needsPermission {
            let warn = NSMenuItem(title: "Allow Glide in Privacy & Security",
                                  action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            menu.addItem(.separator())
            add(to: menu, "Open Input Monitoring settings…", #selector(openInputMonitoring))
            add(to: menu, "Open Accessibility settings…", #selector(openAccessibility))
            menu.addItem(.separator())
            add(to: menu, "Restart Glide", #selector(restart))
            add(to: menu, "Quit Glide", #selector(quit), key: "q")
            return
        }

        let status = NSMenuItem(title: reconnecting ? "Connecting…"
                                        : remote ? "Controlling Linux"
                                        : (linkOpen ? "Controlling this Mac" : "Disconnected"),
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        if linkOpen {
            add(to: menu, remote ? "Take pointer back to Mac" : "Send pointer to Linux",
                #selector(toggleControl))
            add(to: menu, "Disconnect", #selector(doDisconnect))
            if storedKeys()[args[1]] != nil {
                add(to: menu, "Forget pairing", #selector(forgetPairing))
            }
        } else {
            let reconnect = add(to: menu, reconnecting ? "Connecting…" : "Reconnect",
                                #selector(doReconnect))
            reconnect.isEnabled = !reconnecting
        }

        let devicesItem = NSMenuItem(title: "Linux machine", action: nil, keyEquivalent: "")
        devicesItem.isEnabled = true   // a submenu row, never a command
        let devicesMenu = NSMenu()
        devicesMenu.autoenablesItems = false
        self.devicesMenu = devicesMenu
        fillDevices(devicesMenu)
        devicesItem.submenu = devicesMenu
        menu.addItem(devicesItem)

        let edgeItem = NSMenuItem(title: "Linux screen edge", action: nil, keyEquivalent: "")
        let edgeMenu = NSMenu()
        edgeMenu.autoenablesItems = false
        for candidate in [Edge.right, .left, .top, .bottom] {
            let row = NSMenuItem(title: candidate.rawValue.capitalized,
                                 action: #selector(pickEdge(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = candidate.rawValue
            row.state = (edge == candidate) ? .on : .off
            edgeMenu.addItem(row)
        }
        edgeItem.submenu = edgeMenu
        menu.addItem(edgeItem)

        // Opt-in: lets a Mac keyboard drive Super-based window-manager shortcuts.
        let superItem = add(to: menu, "Command sends Super", #selector(toggleCmdSuper))
        superItem.state = cmdAsSuper ? .on : .off

        let speedItem = NSMenuItem(title: String(format: "Pointer speed %.2f×", speed),
                                   action: nil, keyEquivalent: "")
        speedItem.isEnabled = false
        speedLabel = speedItem
        menu.addItem(speedItem)

        // A slider item view sits flush against the menu's left edge, so wrap it
        // in a container and give it the same width as the widest row. That is
        // what keeps it centred under the text instead of jammed left.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let slider = NSSlider(value: speed, minValue: 0.05, maxValue: 4.0,
                              target: self, action: #selector(speedChanged(_:)))
        slider.isContinuous = true            // update while dragging, not on release
        slider.controlSize = .small
        slider.frame = NSRect(x: 16, y: 2, width: 188, height: 20)
        container.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = container
        menu.addItem(sliderItem)
        sliderContainer = container
        speedSlider = slider

        let clip = add(to: menu, "Sync clipboard", #selector(toggleClipboard))
        clip.state = useClipboard ? .on : .off

        menu.addItem(.separator())
        let info = NSMenuItem(title: "Linux screen \(Int(W))×\(Int(H)) · edge \(edge.rawValue)",
                              action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())

        add(to: menu, "Quit Glide", #selector(quit), key: "q")
        layoutSpeedSlider()
    }

    /// Sizes the slider container to the widest menu row so the track is inset
    /// evenly instead of hugging the left edge.
    private func layoutSpeedSlider() {
        guard let container = sliderContainer, let slider = speedSlider else { return }
        let font = NSFont.menuFont(ofSize: 0)
        var widest: CGFloat = 0
        for item in menu.items where item.view == nil && !item.isSeparatorItem {
            widest = max(widest, (item.title as NSString).size(withAttributes: [.font: font]).width)
        }
        let width = max(200, widest + 52)
        container.frame = NSRect(x: 0, y: 0, width: width, height: 24)
        slider.frame = NSRect(x: 18, y: 2, width: width - 36, height: 20)
    }

    @discardableResult
    private func add(to: NSMenu, _ title: String, _ action: Selector,
                     key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { mi.keyEquivalentModifierMask = [.command] }
        mi.target = self
        to.addItem(mi)
        return mi
    }

    @objc private func toggleControl() {
        guard linkOpen else { return refresh() }
        if remote { leaveRemote(to: nil) } else { enterRemote(x: W / 2, y: H / 2) }
        refresh()
    }

    /// Drops this Mac's stored device key for the current host. The Linux side
    /// must also be told (--reset-pairing or --pair-new) before it will offer a
    /// new code, because it stops advertising pairing once it knows a device.
    @objc private func forgetPairing() {
        let host = args[1]
        var keys = storedKeys()
        guard keys[host] != nil else { return }
        let alert = NSAlert()
        alert.messageText = "Forget pairing with \(host)?"
        alert.informativeText = "This Mac will need the Linux machine's pairing code to connect again. "
            + "Run receiver.py --reset-pairing or --pair-new on the Linux machine first, or it will keep refusing."
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        app.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        keys[host] = nil
        patchConfig { $0["keys"] = keys }
        logLine("forgot pairing for \(host)")
        reconnectNow()
        refresh()
    }

    @objc private func doDisconnect() {
        disconnectLink()
        refresh()
    }

    /// Rebuilds the socket and handshake in place, without touching the menu
    /// bar item. The dial itself runs off the main thread.
    @objc private func doReconnect() {
        reconnectNow()
        refresh()
    }

    @objc private func rescanDevices() {
        refreshDevices(force: true) { [weak self] in
            guard let self, let devices = self.devicesMenu else { return }
            self.fillDevices(devices)
        }
        refresh()
    }

    /// Switching machine rewrites the saved target and relaunches, which is the
    /// only clean way to drop the existing socket and event-tap state.
    @objc private func connectTo(_ item: NSMenuItem) {
        guard let host = item.representedObject as? String else { return }
        let sameHost = stringField(loadConfig()["host"]) == host
        saveConfig(host: host, port: args[2],
                   token: sameHost ? (stringField(loadConfig()["token"]) ?? "") : "",
                   options: persistedOptions())
        args[1] = host            // choosing it is consent to pair
        reconnectNow()
        refresh()
    }

    @objc private func askForHost() {
        guard let cfg = promptForConfig() else { return }
        saveConfig(host: cfg.host, port: cfg.port, token: cfg.token,
                   options: persistedOptions())
        args[1] = cfg.host
        args[2] = cfg.port
        args[3] = cfg.token
        reconnectNow()
        refresh()
    }

    @objc private func toggleCmdSuper() {
        setCmdAsSuper(!cmdAsSuper)
        refresh()
    }

    @objc private func pickEdge(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let e = Edge(rawValue: raw) else { return }
        applyEdge(e)
        refresh()
    }

    @objc private func speedChanged(_ sender: NSSlider) {
        speed = clamp(sender.doubleValue, 0.05, 8)
        speedLabel?.title = String(format: "Pointer speed %.2f×", speed)
        persistSpeed()
    }

    @objc private func toggleClipboard() {
        useClipboard.toggle()
        if useClipboard {
            // Start from what is on the pasteboard now, so turning sync on does
            // not immediately push an old clipboard to the other machine.
            let pb = NSPasteboard.general
            lastClip = pb.string(forType: .string) ?? ""
            lastChange = pb.changeCount
        }
        refresh()
    }

    @objc private func openInputMonitoring() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    @objc private func openAccessibility() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    private func openSettings(_ s: String) {
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }

    /// macOS often keeps reporting "not trusted" for a process that was already
    /// running when the switch was flipped, so offer a clean relaunch.
    @objc private func restart() {
        flushSpeedSave()
        if remote { send("R") }
        drainSends()
        restorePointer()
        if Bundle.main.bundlePath.hasSuffix(".app") {
            // `open -n` would start the replacement before this process is gone,
            // so two menu bar icons flap. Wait for our pid to disappear first.
            let path = Bundle.main.bundlePath
            let pid = ProcessInfo.processInfo.processIdentifier
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c",
                           "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; /usr/bin/open \"\(path)\""]
            try? p.run()
        }
        exit(0)
    }

    @objc private func quit() {
        flushSpeedSave()
        if remote { send("R") }
        drainSends()          // let the R reach the wire before we exit
        restorePointer()      // never leave the Mac cursor frozen
        exit(0)
    }
}

// MARK: - event tap

// The mouse is tapped only while Linux owns the pointer, or while the cursor
// is within `edgeArmMargin` of the configured edge. The rest of the time a
// one-shot global mouse-moved monitor wakes the cursor poll, and the poll
// returns to the zero-wakeup monitor once the pointer stops. A session event
// tap gets a callback for every mouse move even when local mode only passes
// the event through; on a 1000 Hz mouse that dominates the app's CPU. Polling
// only while the pointer is moving still arms the raw tap before the edge is
// reached, and the tap itself catches the actual outward movement.
var keyTap: CFMachPort?
var mouseTap: CFMachPort?
var mouseTapEnabled = false
var edgePollTimer: Timer?
var edgeWakeMonitor: Any?
var edgePollLast: CGPoint?
var edgeIdleTicks = 0
let edgeArmMargin: CGFloat = 100
let edgeArmRelease: CGFloat = 124  // hysteresis so the tap does not flap at the boundary

func setMouseTapEnabled(_ on: Bool) {
    guard mouseTap != nil else { return }
    if on == mouseTapEnabled { return }
    mouseTapEnabled = on
    CGEvent.tapEnable(tap: mouseTap!, enable: on)
}

func nearConfiguredEdge(_ loc: CGPoint, _ margin: CGFloat) -> Bool {
    switch edge {
    case .right:
        return loc.x >= bounds.maxX - margin && loc.x <= bounds.maxX
    case .left:
        return loc.x <= bounds.minX + margin && loc.x >= bounds.minX
    case .top:
        return loc.y <= bounds.minY + margin && loc.y >= bounds.minY
    case .bottom:
        return loc.y >= bounds.maxY - margin && loc.y <= bounds.maxY
    }
}

func removeEdgeWakeMonitor() {
    if let m = edgeWakeMonitor {
        NSEvent.removeMonitor(m)
        edgeWakeMonitor = nil
    }
}

func stopEdgePoll() {
    edgePollTimer?.invalidate()
    edgePollTimer = nil
    edgePollLast = nil
    edgeIdleTicks = 0
}

func installEdgeWakeMonitor() {
    guard edgeWakeMonitor == nil, linkOpen, !remote,
          keyTap != nil, mouseTap != nil, !mouseTapEnabled else { return }
    edgeWakeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { _ in
        guard linkOpen, !remote, edgePollTimer == nil, !mouseTapEnabled else { return }
        removeEdgeWakeMonitor()
        startEdgeActivePoll()
    }
    // If global monitors are unavailable, fall back to the low-rate poll
    // rather than losing edge crossings entirely.
    if edgeWakeMonitor == nil { startEdgeActivePoll() }
}

func startEdgeActivePoll() {
    guard linkOpen, !remote, keyTap != nil, mouseTap != nil, !mouseTapEnabled else { return }
    if edgePollTimer != nil { return }
    edgePollLast = CGEvent(source: nil)?.location
    edgeIdleTicks = 0
    let t = Timer(timeInterval: 0.033, repeats: true) { _ in pollEdge() }
    t.tolerance = 0.008
    RunLoop.main.add(t, forMode: .common)
    edgePollTimer = t
}

func startEdgeMonitor() {
    guard linkOpen, !remote, keyTap != nil, mouseTap != nil else { return }
    if edgePollTimer != nil || edgeWakeMonitor != nil || mouseTapEnabled { return }
    let loc = CGEvent(source: nil)?.location
    edgePollLast = loc
    if let loc, nearConfiguredEdge(loc, edgeArmMargin) {
        setMouseTapEnabled(true)
    } else {
        installEdgeWakeMonitor()
    }
}

func stopEdgeMonitor() {
    stopEdgePoll()
    removeEdgeWakeMonitor()
}

func pollEdge() {
    guard linkOpen, !remote, keyTap != nil, mouseTap != nil else {
        stopEdgeMonitor()
        return
    }
    let loc = CGEvent(source: nil)?.location ?? edgePollLast ?? .zero
    let prev = edgePollLast ?? loc
    edgePollLast = loc

    // Same re-arm rule as the tap fast path: once clear of every screen edge
    // the cursor is allowed to cross on its next approach.
    let nearAny = loc.x >= bounds.maxX - 1 || loc.x <= bounds.minX ||
                  loc.y <= bounds.minY || loc.y >= bounds.maxY - 1
    if !nearAny { armed = true }

    if nearConfiguredEdge(loc, edgeArmMargin) {
        // Close enough that the raw tap can take over immediately.
        setMouseTapEnabled(true)
        stopEdgePoll()
    } else {
        if loc != prev { edgeIdleTicks = 0 } else { edgeIdleTicks += 1 }
        if edgeIdleTicks >= 10 {
            stopEdgePoll()
            installEdgeWakeMonitor()
            return
        }
    }

    // A fast flick can land exactly on the edge between two polls. The tap
    // normally catches the raw outward delta first; this covers the gap.
    guard nearAny, armed, NSEvent.pressedMouseButtons == 0 else { return }
    let dx = loc.x - prev.x, dy = loc.y - prev.y
    guard dx != 0 || dy != 0 else { return }
    let atEdge: Bool
    switch edge {
    case .right:  atEdge = loc.x >= bounds.maxX - 1 && dx > 0
    case .left:   atEdge = loc.x <= bounds.minX && dx < 0
    case .top:    atEdge = loc.y <= bounds.minY && dy < 0
    case .bottom: atEdge = loc.y >= bounds.maxY - 1 && dy > 0
    }
    guard atEdge else { return }
    let fx = clamp((loc.x - bounds.minX) / bounds.width, 0, 1)
    let fy = clamp((loc.y - bounds.minY) / bounds.height, 0, 1)
    switch edge {
    case .right:  enterRemote(x: 0, y: fy * H)
    case .left:   enterRemote(x: W - 1, y: fy * H)
    case .top:    enterRemote(x: fx * W, y: H - 1)
    case .bottom: enterRemote(x: fx * W, y: 0)
    }
}

let callback: CGEventTapCallBack = { _, type, event, _ in
    let pass = Unmanaged.passUnretained(event)

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        // macOS disables a tap whose callback stalled, and it re-associates the
        // mouse when it does. Re-enable the tap and re-freeze the pointer, but do
        // not warp: warping can re-associate again and start a feedback loop.
        // Deliberately disabling the mouse tap on hand-back also reports
        // tapDisabledByUserInput; don't log that expected off-state every time.
        if remote {
            logLine("tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input")), re-enabling")
        }
        if let kt = keyTap { CGEvent.tapEnable(tap: kt, enable: true) }
        if let mt = mouseTap, remote || mouseTapEnabled {
            CGEvent.tapEnable(tap: mt, enable: true)
        }
        if remote { CGAssociateMouseAndMouseCursorPosition(0) }
        return pass
    }

    switch type {
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        // Device movement, not cursor movement. This stays non-zero while the
        // cursor is pinned against a screen edge, whereas the integer
        // cursor-delta field reads 0 there. Edge crossing used to depend on the
        // latter, so once the cursor was parked on the edge a continued swipe
        // produced nothing until enough movement popped a fresh cursor pixel.
        var dx = event.getDoubleValueField(unacceleratedX)
        var dy = event.getDoubleValueField(unacceleratedY)
        if dx == 0 && dy == 0 && nowNanos() >= ignoreUntilNanos {
            // Fallback for older macOS / devices: integer deltas. Only trust
            // them outside the window after a cursor warp, whose jump would
            // otherwise be forwarded as real motion.
            dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
        }
        if remote {
            if dx != 0 || dy != 0 { remoteMove(dx: dx, dy: dy) }
            // Park the cursor from the event's own position. This is the part
            // that actually held the pointer still: CGEvent(source: nil) reports
            // the frozen disassociated position, so a watchdog based on it never
            // sees the pointer move. The event location does reflect it.
            let l = event.location
            if abs(l.x - pin.x) > 1 || abs(l.y - pin.y) > 1 {
                CGWarpMouseCursorPosition(pin)
                CGAssociateMouseAndMouseCursorPosition(0)
            }
            keepCursorHidden()
            return nil
        }
        // Local mode only taps the mouse near the configured edge. Once the
        // cursor leaves the edge band, switch the tap off again and go back to
        // the zero-cost wake monitor; ordinary Mac mouse movement stays free.
        if !nearConfiguredEdge(event.location, edgeArmRelease) {
            setMouseTapEnabled(false)
            installEdgeWakeMonitor()
            return pass
        }
        // only plain moves start a crossing, never a drag in progress
        if type == .mouseMoved, tryEnter(loc: event.location, dx: dx, dy: dy) { return nil }
        return pass

    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
         .otherMouseDown, .otherMouseUp:
        guard remote else { return pass }
        let code: Int
        switch type {
        case .leftMouseDown, .leftMouseUp: code = 272
        case .rightMouseDown, .rightMouseUp: code = 273
        default: code = 274
        }
        let down = (type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown)
        flushMotion()
        sendKey(code, down)
        return nil

    case .scrollWheel:
        guard remote else { return pass }
        let v = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let h = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        if v != 0 || h != 0 { flushMotion(); send("S \(-h) \(v)") }
        return nil

    case .keyDown, .keyUp:
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let combo = event.flags.contains([.maskControl, .maskAlternate, .maskCommand])
        if type == .keyDown && combo && code == 53 {      // Ctrl+Opt+Cmd+Esc
            if remote { send("R") }
            drainSends()   // let the R reach the wire before we exit
            restorePointer()
            print("quit"); exit(0)
        }
        if combo && code == 37 {                          // Ctrl+Opt+Cmd+L
            if type == .keyDown {
                if !linkOpen {
                    logLine("toggle ignored: disconnected")
                } else if remote {
                    leaveRemote(to: nil)
                } else {
                    enterRemote(x: W / 2, y: H / 2)
                }
            }
            return nil
        }
        // Standard ⌘Q while Glide itself is focused (status menu open or a
        // dialog up): let AppKit's main menu handle it instead of forwarding it
        // to Linux. Only when another app is frontmost does remote mode keep
        // swallowing it for the Linux side.
        if code == 12, type == .keyDown,
           event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]) == .maskCommand,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            return pass
        }
        // Ctrl+Opt+Cmd+= / - adjusts pointer gain live, so speed can be dialled
        // in while moving the cursor instead of restarting with a new --speed.
        if combo && (code == 24 || code == 27) {
            if type == .keyDown {
                speed = clamp(speed + (code == 24 ? speedStep : -speedStep), 0.05, 8)
                persistSpeed()
                print("speed \(String(format: "%.2f", speed))x" +
                      (remote ? "" : " (will apply on the Linux side)"))
            }
            return nil
        }
        guard remote else { return pass }
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0, let ev = evdevKey(code) {
            let down = (type == .keyDown)
            flushMotion()
            if debug {
                logLine("key mac=\(code) ev=\(ev) \(down ? "down" : "up") alt=\(event.flags.contains(.maskAlternate)) shift=\(event.flags.contains(.maskShift))")
            }
            sendKey(ev, down)
        }
        return nil

    case .flagsChanged:
        // forwarded but never swallowed, so the Mac can't be left with a stuck modifier
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if remote, let flag = modFlag[code], let ev = evdevKey(code) {
            let down = event.flags.contains(flag)
            if debug { logLine("mod mac=\(code) ev=\(ev) \(down ? "down" : "up")") }
            sendKey(ev, down)
        }
        return pass

    default:
        return pass
    }
}

let keyTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
let mouseTypes: [CGEventType] = [
    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
    .otherMouseDown, .otherMouseUp, .scrollWheel,
]
func eventMask(_ types: [CGEventType]) -> CGEventMask {
    types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
}
let keyMask = eventMask(keyTypes)
let mouseMask = eventMask(mouseTypes)

func installTap() -> Bool {
    if keyTap == nil {
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: keyMask, callback: callback, userInfo: nil) else {
            logLine("event tap refused (permission missing?)")
            return false
        }
        keyTap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }
    if mouseTap == nil {
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mouseMask, callback: callback, userInfo: nil) else {
            logLine("event tap refused (permission missing?)")
            return false
        }
        mouseTap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        // Local mode only turns this on near the configured edge or once Linux
        // owns the pointer, so mouse movement costs nothing the rest of the time.
        mouseTapEnabled = false
        CGEvent.tapEnable(tap: t, enable: false)
    } else if keyTap != nil, mouseTapEnabled {
        CGEvent.tapEnable(tap: mouseTap!, enable: true)
    }
    logLine("event tap installed")
    return keyTap != nil && mouseTap != nil
}

// A fresh .app has its own TCC identity, so the tap is denied until the user
// grants this bundle Input Monitoring and Accessibility. Accessibility trust is
// queryable; Input Monitoring is not, so a refused tap also counts as "not
// granted". Ask macOS for its prompt, keep the menu bar item alive, and retry:
// exiting here would let a double-click fail with no visible reason at all.
let trusted = AXIsProcessTrustedWithOptions(
    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)

menuBar = MenuBar()
menuBar?.needsPermission = !(trusted && installTap())

if menuBar?.needsPermission == true {
    print("waiting for Input Monitoring + Accessibility permission…")
    _ = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { timer in
        guard AXIsProcessTrusted(), installTap() else { return }
        timer.invalidate()
        menuBar?.needsPermission = false
        menuBar?.refresh()
        if linkOpen && !remote { startEdgeMonitor() }
        print("permission granted, event tap installed")
    }
}

// Terminate cleanly on SIGTERM/SIGINT (pkill during an install, Ctrl-C from a
// terminal, Activity Monitor). Without this the process dies while the cursor is
// disassociated and the Mac pointer stays frozen — a bad way to find out a
// rebuild replaced the app.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        if remote { send("R") }
        drainSends()
        restorePointer()
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

// Start the first connection only now that the menu bar exists. A dead or
// wedged receiver then delays the connection, not the icon appearing.
if shouldConnectAtLaunch { reconnectNow(prompt: launchPrompt) }

logLine("Glide is in the menu bar. Linux is on the \(edge.rawValue) of this screen (\(Int(W))x\(Int(H))), speed \(String(format: "%.2f", speed))x, batch \(Int(batchMs))ms, motion \(absMotion ? "absolute" : "relative")\(udpSock >= 0 ? "+udp" : ""), Cmd=\(cmdAsSuper ? "Super" : "Ctrl"). Menu icon or Ctrl+Opt+Cmd+L to switch. Speed: Ctrl+Opt+Cmd+= / -. Quit: Ctrl+Opt+Cmd+Esc or the menu.")
app.run()
