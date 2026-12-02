// macOS sender + menu bar app.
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

let configPath = ("~/.config/glide/sender.json" as NSString).expandingTildeInPath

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

func saveConfig(host: String, port: String, token: String) {
    let dir = (configPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let obj: [String: Any] = ["host": host, "port": port, "token": token]
    guard let d = try? JSONSerialization.data(withJSONObject: obj,
                                              options: [.prettyPrinted, .sortedKeys]) else { return }
    try? d.write(to: URL(fileURLWithPath: configPath), options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)
}

// Launching from Finder passes no arguments, so fall back to the config that
// the first terminal run writes.
let launchedFromFinder = CommandLine.arguments.count < 4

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
    var hostText = "", portText = "24800", tokenText = ""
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
        args = [args[0], h, p, t]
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
if args.contains("--save") || loadConfig()["host"] == nil {
    saveConfig(host: args[1], port: args[2], token: args[3])
}
func opt(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return def
}

enum Edge: String { case right, left, top, bottom }
let edge = Edge(rawValue: opt("--edge", "right")) ?? .right
let dims = opt("--remote", "1920x1080").split(separator: "x").compactMap { Double($0) }
let W: Double = dims.count == 2 ? dims[0] : 1920
let H: Double = dims.count == 2 ? dims[1] : 1080
var useClipboard = !args.contains("--no-clipboard")
let debug = args.contains("--debug")
// Pointer gain on the raw device deltas. 1.0 forwards the device counts 1:1;
// the Linux compositor applies its own pointer acceleration on top, so in
// practice something well under 1.0 usually matches the Mac's feel.
var speed = max(0.05, Double(opt("--speed", "0.5")) ?? 0.5)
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
// Hide the Mac cursor while Linux has the pointer (default on).
var hideCursor = !args.contains("--no-hide-cursor")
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

func connectTo(host: String, port: String) -> Int32 {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, port, &hints, &res) == 0, let ai = res else {
        fatal("Cannot find \(host)", "Check the host name or IP address, and that DNS/avahi can resolve it.")
    }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
        fatal("Cannot connect to \(host):\(port)",
              "Is receiver.py running on that machine, and is port \(port) reachable?")
    }
    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

let sock = connectTo(host: args[1], port: args[2])

// The app normally runs from Finder, where stdout goes nowhere. Keep a small log
// so a "why did the pointer do that" question can actually be answered.
let logPath = ("~/Library/Logs/Glide.log" as NSString).expandingTildeInPath
let logQueue = DispatchQueue(label: "glide.log")

func logLine(_ s: String) {
    print(s)
    logQueue.async {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = Data("\(ts) \(s)\n".utf8)
        if let h = FileHandle(forWritingAtPath: logPath) {
            h.seekToEndOfFile()
            h.write(line)
            try? h.close()
        } else {
            try? line.write(to: URL(fileURLWithPath: logPath))
        }
    }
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
var lastHideAttempt = Date.distantPast
func keepCursorHidden() {
    guard hideCursor else { return }
    guard Date().timeIntervalSince(lastHideAttempt) > 0.05 else { return }
    lastHideAttempt = Date()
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
    sendQueue.async {
        let bytes = Array(line.utf8)
        let n = bytes.withUnsafeBytes { write(sock, $0.baseAddress, bytes.count) }
        sendLock.lock(); sendPending -= 1; sendLock.unlock()
        if n < 0 {
            print("connection lost")
            restorePointer()
            exit(1)
        }
    }
}

// Blocking variant, used before the read loop starts (handshake).
func sendSync(_ s: String) {
    let bytes = Array((s + "\n").utf8)
    let n = bytes.withUnsafeBytes { write(sock, $0.baseAddress, bytes.count) }
    if n < 0 { print("connection lost"); restorePointer(); exit(1) }
}

var lineBuf = [CChar](repeating: 0, count: 2_000_000)
func readLine(_ fp: UnsafeMutablePointer<FILE>) -> String? {
    guard fgets(&lineBuf, Int32(lineBuf.count), fp) != nil else { return nil }
    return String(cString: lineBuf).trimmingCharacters(in: .whitespacesAndNewlines)
}

// challenge-response: the token itself never crosses the wire
guard let fp = fdopen(sock, "r") else { fatal("Socket error", "fdopen failed on the connected socket.") }
guard let challenge = readLine(fp), challenge.hasPrefix("CHALLENGE ") else {
    fatal("No challenge from the receiver",
          "That host answered, but not with the Glide v2 handshake. Is receiver.py v2 running there?")
}
let nonce = String(challenge.dropFirst("CHALLENGE ".count))
let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8),
                                          using: SymmetricKey(data: Data(args[3].utf8)))
sendSync("AUTH " + mac.map { String(format: "%02x", $0) }.joined())
// The receiver appends its pointer capability to OK ("OK abs" / "OK rel"); an
// older receiver sends a bare "OK", which simply means relative motion.
let okLine = readLine(fp) ?? ""
guard okLine.hasPrefix("OK") else {
    fatal("Authentication failed", "The receiver rejected the token. Make sure both sides use the same --token.")
}
if absMotion && !okLine.contains("abs") {
    print("receiver has no absolute pointer device (--no-abs?), using relative motion")
    absMotion = false
}
print("connected to \(args[1])")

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

DispatchQueue.global().async {
    while let line = readLine(fp) { if useClipboard { handleIncoming(line) } }
    print("receiver closed the connection")
    restorePointer()   // never leave the Mac cursor frozen/disassociated
    exit(1)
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

let modFlag: [Int64: CGEventFlags] = [
    54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
    58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
    57: .maskAlphaShift,
]

// MARK: - handoff state

var ignoreUntil = Date.distantPast  // ignore the synthetic movement our own cursor warp can cause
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
var lastEdgeLog = Date.distantPast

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
var lastSentX = Int.min, lastSentY = Int.min

@discardableResult
func flushMotion() -> Bool {
    flushScheduled = false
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
        if debug { print("flush P \(fx) \(fy)") }
        send("P \(fx) \(fy)")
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
    // Deltas arrive already scaled by `speed` (see remoteMove).
    pendDX += dx
    pendDY += dy
    guard !flushScheduled else { return }
    flushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + batchMs / 1000) { flushMotion() }
}

func sendPos() {
    let fx = Int(clamp(rx / W, 0, 1) * 32767)
    let fy = Int(clamp(ry / H, 0, 1) * 32767)
    lastSentX = fx; lastSentY = fy
    send("P \(fx) \(fy)")
}

func enterRemote(x: Double, y: Double) {
    pendDX = 0; pendDY = 0  // don't drag Mac-side leftovers onto the remote
    remote = true
    // Park the Mac cursor in the middle of the menu bar: nothing there highlights on
    // hover, and it avoids the Dock and screen corners (Hot Corners, Mission Control).
    pin = CGPoint(x: bounds.midX, y: bounds.minY + 12)
    ignoreUntil = Date().addingTimeInterval(0.15)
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
    remoteArmed = false
    // move the Linux cursor off whatever it was resting on, then release keys
    send("P \(Int(clamp(parkX / W, 0, 1) * 32767)) \(Int(clamp(parkY / H, 0, 1) * 32767))")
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
    menuBar?.refresh()
}

// Mac cursor hit the configured edge while pushing outward?
func tryEnter(loc: CGPoint, dx: Double, dy: Double) -> Bool {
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
    if atConfiguredEdge, Date().timeIntervalSince(lastEdgeLog) > 1 {
        lastEdgeLog = Date()
        logLine("edge: cursor at \(edge.rawValue) edge, armed=\(armed), d=(\(Int(dx)),\(Int(dy))) — switching=\(armed)")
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
    let fx = clamp(rx / W, 0, 1), fy = clamp(ry / H, 0, 1)
    var back: CGPoint? = nil
    let m: Double = 10  // dead zone: a deliberate push past the edge is needed to return
    let k: Double = 4    // land just inside the edge, not 80pt into the screen
    switch edge {
    case .right where remoteArmed && rx < -m:
        back = CGPoint(x: bounds.maxX - k,
                       y: clamp(bounds.minY + fy * bounds.height, bounds.minY + k, bounds.maxY - k))
    case .left where remoteArmed && rx > W - 1 + m:
        back = CGPoint(x: bounds.minX + k,
                       y: clamp(bounds.minY + fy * bounds.height, bounds.minY + k, bounds.maxY - k))
    case .top where remoteArmed && ry > H - 1 + m:
        back = CGPoint(x: clamp(bounds.minX + fx * bounds.width, bounds.minX + k, bounds.maxX - k),
                       y: bounds.minY + k)
    case .bottom where remoteArmed && ry < -m:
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

// MARK: - menu bar

/// Status item + menu. The menu is rebuilt every time it opens (see
/// `menuNeedsUpdate`) so it always reflects live state, and the icon is
/// refreshed immediately on a handoff so the menu bar shows who owns the pointer.
final class MenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    /// True while the event tap is unavailable because the bundle has not been
    /// granted Input Monitoring / Accessibility yet.
    var needsPermission = false

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false   // we set isEnabled explicitly on the info rows
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        refresh()
    }

    func refresh() {
        guard let button = item.button else { return }
        let image = NSImage(systemSymbolName: remote ? "cursorarrow.motionlines" : "cursorarrow",
                            accessibilityDescription: "Glide")
        image?.isTemplate = true
        button.image = image
        button.contentTintColor = needsPermission ? .systemOrange
                               : remote ? .controlAccentColor : nil
        button.toolTip = needsPermission
            ? "Glide needs Input Monitoring and Accessibility permission — click to fix"
            : remote
            ? "Glide — Linux has the pointer (⌃⌥⌘L takes it back)"
            : "Glide — this Mac has the pointer (⌃⌥⌘L sends it to Linux)"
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
            add(to: menu, "Quit Glide", #selector(quit))
            return
        }

        let status = NSMenuItem(title: remote ? "Controlling Linux" : "Controlling this Mac",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        add(to: menu, remote ? "Take pointer back to Mac" : "Send pointer to Linux",
            #selector(toggleControl))

        let speedItem = NSMenuItem(title: String(format: "Pointer speed %.2f×", speed),
                                   action: nil, keyEquivalent: "")
        let speedMenu = NSMenu()
        speedMenu.autoenablesItems = false
        add(to: speedMenu, "Faster", #selector(faster))
        add(to: speedMenu, "Slower", #selector(slower))
        add(to: speedMenu, "Reset to 0.50×", #selector(resetSpeed))
        speedItem.submenu = speedMenu
        menu.addItem(speedItem)

        let clip = add(to: menu, "Sync clipboard", #selector(toggleClipboard))
        clip.state = useClipboard ? .on : .off

        menu.addItem(.separator())
        let info = NSMenuItem(title: "Linux screen \(Int(W))×\(Int(H)) · edge \(edge.rawValue)",
                              action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())

        add(to: menu, "Quit Glide", #selector(quit))
    }

    @discardableResult
    private func add(to: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        to.addItem(mi)
        return mi
    }

    @objc private func toggleControl() {
        if remote { leaveRemote(to: nil) } else { enterRemote(x: W / 2, y: H / 2) }
        refresh()
    }

    @objc private func faster() { speed = clamp(speed + speedStep, 0.05, 8) }
    @objc private func slower() { speed = clamp(speed - speedStep, 0.05, 8) }
    @objc private func resetSpeed() { speed = 0.5 }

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
        if remote { send("R") }
        drainSends()
        restorePointer()
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-n", Bundle.main.bundlePath]
            try? p.run()
        }
        exit(0)
    }

    @objc private func quit() {
        if remote { send("R") }
        drainSends()          // let the R reach the wire before we exit
        restorePointer()      // never leave the Mac cursor frozen
        exit(0)
    }
}

// MARK: - event tap

var tap: CFMachPort?

let callback: CGEventTapCallBack = { _, type, event, _ in
    let pass = Unmanaged.passUnretained(event)

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        // macOS disables a tap whose callback stalled, and it re-associates the
        // mouse when it does. Re-enable the tap and re-freeze the pointer, but do
        // not warp: warping can re-associate again and start a feedback loop.
        logLine("tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input")), re-enabling")
        if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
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
        if dx == 0 && dy == 0 && Date() > ignoreUntil {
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
        send("K \(code) \(down ? 1 : 0)")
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
                if remote { leaveRemote(to: nil) } else { enterRemote(x: W / 2, y: H / 2) }
            }
            return nil
        }
        // Ctrl+Opt+Cmd+= / - adjusts pointer gain live, so speed can be dialled
        // in while moving the cursor instead of restarting with a new --speed.
        if combo && (code == 24 || code == 27) {
            if type == .keyDown {
                speed = clamp(speed + (code == 24 ? speedStep : -speedStep), 0.05, 8)
                print("speed \(String(format: "%.2f", speed))x" +
                      (remote ? "" : " (will apply on the Linux side)"))
            }
            return nil
        }
        guard remote else { return pass }
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0, let ev = keyMap[code] {
            flushMotion()
            send("K \(ev) \(type == .keyDown ? 1 : 0)")
        }
        return nil

    case .flagsChanged:
        // forwarded but never swallowed, so the Mac can't be left with a stuck modifier
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if remote, let flag = modFlag[code], let ev = keyMap[code] {
            send("K \(ev) \(event.flags.contains(flag) ? 1 : 0)")
        }
        return pass

    default:
        return pass
    }
}

let types: [CGEventType] = [
    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
    .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
]
let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

func installTap() -> Bool {
    if tap != nil { return true }
    guard let t = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask, callback: callback, userInfo: nil) else {
        logLine("event tap refused (permission missing?)")
        return false
    }
    tap = t
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: t, enable: true)
    logLine("event tap installed")
    return true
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
        print("permission granted, event tap installed")
    }
}

// Safety net for the Mac pointer while Linux owns it. Disassociation is not
// reliable enough to depend on: if it lapses the cursor follows the mouse across
// the Mac, which can trigger Hot Corners and the Dock. So the cursor is hidden
// (see hidePointer) AND pulled back to the parked spot, which is now invisible.
var lastDriftLog = Date.distantPast
var lastBeat = Date.distantPast
let pointerWatchdog = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
    guard remote else { return }
    // Backstop: pull the pointer home unconditionally. The position API reports
    // the frozen disassociated value, so a drift test against it is useless —
    // just re-park on a timer as well as on every event.
    CGWarpMouseCursorPosition(pin)
    CGAssociateMouseAndMouseCursorPosition(0)
    keepCursorHidden()
}
pointerWatchdog.tolerance = 0.05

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

print("Glide is in the menu bar. Linux is on the \(edge.rawValue) of this screen (\(Int(W))x\(Int(H))), speed \(String(format: "%.2f", speed))x, batch \(Int(batchMs))ms, motion \(absMotion ? "absolute" : "relative"). Menu icon or Ctrl+Opt+Cmd+L to switch. Speed: Ctrl+Opt+Cmd+= / -. Quit: Ctrl+Opt+Cmd+Esc or the menu.")
app.run()
