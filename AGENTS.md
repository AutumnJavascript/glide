# AGENTS.md — Glide

Read this before touching anything. It is the map; the code is the truth.
If something here disagrees with the code, trust the code and fix this file.

---

## 1. What Glide is

A two-machine KVM bridge:

- **macOS sender** (`sender.swift`, Swift, menu bar app) — captures the pointer and
  keyboard through a `CGEventTap`, and sends them to Linux.
- **Linux receiver** (`receiver.py`, Python stdlib, `/dev/uinput`) — replays them
  as real input events and keeps the clipboard in sync (`wl-clipboard`).

There is **no video streaming**. Each machine has its own display. The Mac cursor
crosses a chosen screen edge; while it does, the Mac pointer is hidden and Linux
receives the events. Cross back through the opposite edge to return.

Networking is usually Tailscale (the campus Wi-Fi isolates clients, so the
connection is relayed through DERP, ~20 ms baseline with occasional spikes).

---

## 2. Repository layout

| Path | What it is |
|---|---|
| `sender.swift` | The whole macOS side. ~1850 lines, single file, top-to-bottom script style. |
| `receiver.py` | The whole Linux side. Its **module docstring is the setup contract** (udev, systemd, pairing code file, desktop-menu commands). Read it. |
| `build.sh` | Builds `./sender` and signs `Glide.app` with an Apple Development identity. |
| `install.sh` | Build → sign → stop running copy → replace `/Applications/Glide.app` → relaunch. **This is the only deploy step.** |
| `backup/` | Old snapshot from the first "good state" (not tracked). |
| `d.md` | Personal run notes. Contains the token + host. **Untracked — never commit it.** |
| `Glide.app/` | Build output (gitignored). |
| `AGENTS.md` | This file. |

`git log` is the design history; the commit messages explain *why* each change was
made. Read it before reverting something that looks odd.

---

## 3. Build, run, deploy

```sh
# Deploy the Mac side (build + sign + replace /Applications + relaunch):
./install.sh

# Run from the terminal instead (same binary, args are honoured):
./sender <host> <port> <token-or-unused> [flags]

# Receiver (Linux). Pairing is the default; no token needed:
python3 receiver.py                       # prints a 6-digit PAIRING CODE
python3 receiver.py --token <secret>      # legacy shared-token mode
python3 receiver.py --dry-run             # prints events, needs no /dev/uinput
```

### Deploy rules

- **The user runs the installed copy from Finder** (`/Applications/Glide.app`).
  Rebuilding `./sender` does **not** update it — run `./install.sh`.
- `install.sh` kills the old instance by PID (SIGTERM, handled cleanly by the app),
  waits, `ditto`s the bundle, verifies the signature, relaunches.
- `swiftc` output is **not** byte-reproducible (random `LC_UUID`) and `codesign`
  rewrites the binary, so whole-file hashes always disagree. To check whether the
  installed app matches the source, compare `otool -X -s __TEXT __text`:
  ```sh
  swiftc -O sender.swift -o /tmp/fresh
  otool -X -s __TEXT __text /tmp/fresh       | tail -n +2 | tr -d ' \n' | shasum -a 256
  otool -X -s __TEXT __text /Applications/Glide.app/Contents/MacOS/glide | tail -n +2 | tr -d ' \n' | shasum -a 256
  ```
- Signing matters: TCC (Input Monitoring / Accessibility) is keyed to the signing
  identity. `build.sh` picks an Apple Development identity automatically; an
  ad-hoc build would make macOS forget the grant on every reinstall.
- `swiftc` warnings about `@Sendable` / concurrently-executed globals are expected
  (Swift 5 mode); only errors fail the build.

### Sender flags

| Flag | Meaning |
|---|---|
| `--edge right\|left\|top\|bottom` | which side of the Mac the Linux screen is on (default right) |
| `--remote WxH` | Linux logical screen size; default `1920x1080`. **Must match `wlr-randr` ÷ scale** |
| `--speed N` | pointer gain; in absolute mode ≈ px per device count. Default from config, else 0.5 |
| `--batch ms` | motion flush interval, default 8 |
| `--abs-motion` | drive the pointer by absolute position (no compositor acceleration) |
| `--udp` | send motion over UDP; **implies `--abs-motion`** |
| `--no-hide-cursor` | do not hide the Mac cursor while Linux owns it |
| `--code 123456` | one-time pairing code (never persisted) |
| `--choose` | launch disconnected; connect only from the menu |
| `--save` | write the given args into the config (normally the config is only written on first run or from the menu) |
| `--scan` | print tailnet peers that speak Glide, then exit |
| `--park X,Y` | Linux coords to park the cursor at on hand-back |
| `--debug` | per-event logging |
| `--no-clipboard` | disable clipboard sync |

### Receiver flags

`--host` (default `0.0.0.0`), `--port` (default `24800`), `--token` (enables legacy
mode), `--pair-new`, `--pair-minutes`, `--forget NAME`, `--reset-pairing`,
`--dry-run`, `--no-abs`, `--no-clipboard`.

---

## 4. State files (do not corrupt these)

**Mac** — `~/.config/glide/sender.json` (0600):

```json
{
  "host": "<linux-tailnet-ip>",
  "port": "24800",
  "token": "…",                      // legacy token, ignored when the receiver uses pairing
  "options": ["--edge","right","--remote","1920x1280","--udp"],
  "keys": { "<linux-tailnet-ip>": "<64 hex device key>" },
  "speed": 1.03,
  "pairNow": true                    // one-shot, only if present
}
```

- `options` holds remembered flags (written by `saveConfig`, `applyEdge`,
  `persistSpeed`, and pairing success). `--save` and `--code` are never persisted.
- `keys` is per host. `speed` is written debounced (0.6 s) and flushed on quit/restart.
- **`GLIDE_CONFIG=/path` overrides the config path.** Use it for every test so you
  cannot scribble on the real config. (This has happened repeatedly.)

**Linux** — `~/.config/glide/`:

- `paired.json` — `{"devices": {"<name>": "<hex key>"}}` (0600). Never print/log keys.
- `pairing-code` — `{"code": "482913", "expires": <unix time>}` (0600), written when
  a code exists, deleted the moment it is used. The desktop menu reads this.
- `~/.config/glide/pairing-code` is regenerated on SIGHUP
  (`systemctl --user reload glide`).

**Logs**: `~/Library/Logs/Glide.log` (macOS, always), `journalctl --user -u glide`
(Linux). First stop when debugging.

---

## 5. Wire protocol

One text line per message over TCP (port 24800), plus an optional UDP motion channel.

```
receiver → sender  CHALLENGE <nonce>                 legacy shared-token mode
                   CHALLENGE <nonce> pair|key        pairing mode
sender   → receiver AUTH <hex hmac-sha256(secret, nonce)>
receiver → sender  PAIRED                            (pair mode: key follows)
sender   → receiver KEY <hex device key> <name>      (pair mode)
receiver → sender  OK abs|rel [udp=<port> <hex token>]
sender   → receiver P <seq> <x> <y>                  absolute pos, 0..32767/axis
                   M <dx> <dy>                       relative motion (legacy)
                   K <evdev> <0|1>                   key / mouse button
                   S <h> <v>                         scroll
                   R                                 release every held key
both ways            C <base64 utf8>                 clipboard text
```

- `secret` = legacy token, the pairing code (pair mode), or the stored device key.
- The `OK` line also carries the receiver's pointer capability (`abs`/`rel`) and,
  on newer receivers, the UDP endpoint.
- **UDP motion**: `<8s token><u32 seq><i32 x><i32 y>` big-endian, same absolute
  position and sequence as `P`. The receiver drops any packet older than the newest
  seen (shared sequence across TCP `P` and UDP). TCP `P` is also sent every 250 ms
  as a coarse fallback.
- The receiver serves **one client at a time** (listen backlog 8). A probe or a
  second Mac will sit unanswered until the first disconnects.

---

## 6. How the pointer freeze works (read this before changing it)

This took many iterations to get right. The invariants:

1. **The event tap is a session tap** (`.cgSessionEventTap`, head insert, default
   tap). Swallowing a move there does *not* stop the cursor by itself — only the
   warp below does.
2. **`event.location` is the real pointer position. `CGEvent(source: nil)` returns
   the frozen/disassociated position and is useless for drift detection.** This was
   the bug that broke the freeze: a watchdog that compared `CGEvent(source: nil)`
   against `pin` never saw drift. Use `event.location` (mouse branch) and
   `CGEvent(source: nil)` only as a liveness/fallback probe.
3. **`CGWarpMouseCursorPosition` can re-associate an intentionally disassociated
   cursor** on some macOS versions. That is why the code warps *only* to re-park:
   - per event while remote, if `event.location` is >1 px from `pin` → warp + disassociate;
   - a 0.1 s watchdog that warps to `pin` unconditionally as a backstop.
   Do not add a warp that runs while doing anything else.
4. **Hide the cursor** (`CGDisplayHideCursor`, re-asserted via `keepCursorHidden()`
   at most 20×/s) because macOS re-shows it on pointer motion.
   `restorePointer()` (associate + show) **must** run on every exit path.
5. **Use the unaccelerated fields** `kCGEventUnacceleratedPointerMovementX/Y`
   (raw 170/171, Doubles). The plain `mouseEventDeltaX/Y` fields are integers and
   truncate slow motion to 0, which used to create a dead zone and stutter. If the
   unaccelerated fields read 0 and no warp just happened, fall back to the integer
   deltas.
6. **Never do blocking socket I/O inside the tap callback.** A stalled link makes
   macOS disable the tap (`.tapDisabledByTimeout`), which releases the cursor.
   `send()` goes through a serial queue; relative `M` motion is dropped when the backlog
   exceeds 256 (other messages always queue). On tap-disable, re-enable and re-assert the freeze.
7. **Scaling happens once**, in `remoteMove`: `rx/ry` (true Linux pixel position)
   and the bytes on the wire both use `dx * speed`. Mixing raw counts into `rx`
   broke the return-edge mapping.
8. **Edge crossing must not flap or stall**:
   - Enter: `tryEnter` needs the cursor at the configured edge, `armed == true`,
     and an outward delta (`dx > 0` for right, etc.) from the *unaccelerated*
     field, which stays non-zero while the cursor is pinned.
   - `remoteArmed` requires moving 30 px inward on Linux before the return edge
     goes live.
   - Return: `rx < -10` (or the mirror) in Linux px; the Mac cursor lands 4 pt
     inside the chosen edge.
   - `armed` re-arms as soon as the cursor is not within 1 px of any edge.
   - Do **not** take the pointer when `!linkOpen`: `tryEnter`, the toggle hotkey
     and the menu toggle all no-op.
9. Coordinates are points on the main display (`CGDisplayBounds(CGMainDisplayID())`),
   top-left origin. `pin` is `(bounds.midX, bounds.minY + 12)` — the menu bar, chosen
   so hovering there highlights nothing and avoids Hot Corners / the Dock.

Motion batching: `queueMotion` accumulates `Double` deltas; `flushMotion` sends
whole pixels and carries the fraction. Never truncate per event.

---

## 7. Auth and pairing

- **Legacy token**: `--token` on the receiver → `CHALLENGE <nonce>` → HMAC with the
  token. Still fully supported.
- **Device pairing** (default when `--token` is absent):
  1. receiver has no devices (or a fresh code) → prints a 6-digit code, writes
     `~/.config/glide/pairing-code`, answers `CHALLENGE <nonce> pair`;
  2. sender computes HMAC over the nonce with the code → `AUTH` → `PAIRED`;
  3. sender generates a random 32-byte key → `KEY <hex> <deviceName>`;
  4. both store it; later connections are `CHALLENGE <nonce> key` and are silent.
  Codes are one-time, expire after 10 minutes, and die on use. A restart of the
  receiver always issues a new one.
- **Forgetting** must happen on both sides: Mac menu *Forget pairing* (drops
  `keys[host]`), and on Linux `receiver.py --reset-pairing` or `--forget "<name>"`.
  A receiver that knows a device and has no active code answers `key`; a Mac with
  no key is refused with an explicit message.
- Pairing is only attempted when the user actually picked a machine: choosing a
  device sets a one-shot `pairNow` flag and calls `reconnectNow()`. At launch, a
  receiver in `pair` mode leaves Glide disconnected instead of prompting.

---

## 8. Discovery (menu → Linux machine)

- No mDNS: it cannot cross the relayed Tailscale path and the campus Wi-Fi isolates
  clients. Instead the sender runs `tailscale status --json`, takes online peers'
  100.x addresses, and probes TCP port 24800 by reading the `CHALLENGE` line
  (`probeGlide`). The challenge reveals the mode: `pair` → "needs pairing",
  `key` → "paired", timeout → "busy", connect fail → omitted, offline → greyed.
- Scanning happens **when the menu opens** (`menuWillOpen`), throttled to 1 s.
  There is no background timer and no manual Rescan row (a menu item would dismiss
  the menu; a button looked wrong).
- Do **not** probe the currently attached host (the receiver serves one client, so
  it would just report busy); while disconnected it is probed like any other peer,
  otherwise the row you want is disabled.
- Probes are suppressed while a connect attempt is in flight (`reconnecting`).

---

## 9. Menu bar app

`MenuBar` is the `NSMenuDelegate`; the menu is rebuilt in `menuNeedsUpdate`.

- **Status glyph** (`statusIcon`): two panes laid out like the screens, filled pane
  = which machine owns the pointer; template image. Disconnected dims it, orange =
  permissions needed.
- Rows: status, *Send pointer to Linux / Take pointer back to Mac*, **Disconnect**
  (or **Reconnect** when down), **Forget pairing** (only if a key exists),
  **Linux machine ▸** (live discovery), **Linux screen edge ▸** (Right/Left/Top/Bottom,
  ticked; applies live via `applyEdge` and is persisted), **Pointer speed xx×`
  + slider (0.05–4.0, live, persisted), **Sync clipboard**, info row, **Quit**.
- **Reconnect, device switch, forget, connect-to-host all reconnect in-process**
  (`reconnectNow`). It tears down the socket/UDP, restores `wantAbsMotion` /
  `wantUseUDP`, then calls `establish()` on a **background queue** with a 4 s
  connect deadline and a 5 s handshake read deadline (a dead tailnet path otherwise
  freezes the menu for the kernel's ~1 min TCP timeout). `reconnecting` guards
  against re-entry; AppKit work goes through `onMain`.
- `linkLost(generation:)` ignores reports from a superseded connection
  (`linkGeneration`). The reader thread owns and closes its `FILE`.
- `restart()` is only for the permission flow; it waits for this PID to disappear
  before `open`ing the bundle, so two icons never flap.
- Disconnect: hands the pointer back, sends `R`, drops socket + UDP, keeps running
  with `linkOpen == false`; the menu then offers Reconnect.
- Permission flow: `AXIsProcessTrustedWithOptions` prompts; the tap is retried every
  2 s while the menu bar item stays alive.

Hotkeys: Ctrl+Opt+Cmd+L toggle control, Ctrl+Opt+Cmd+= / − speed, Ctrl+Opt+Cmd+Esc quit.
(These are handled in the tap callback, before forwarding.)

---

## 10. Receiver internals

- `/dev/uinput`: two devices — `main` (keyboard + relative pointer + wheel) and an
  absolute pointer (`kvm-poc-abs`) used for `P`. `UI_ABS_SETUP` maps 0..32767 across
  the compositor layout; **absolute mode assumes a single Linux output**.
- Writes go through `UInputDevice.write`, which retries `EAGAIN` (non-blocking fd)
  and holds a lock (TCP keys thread + UDP motion thread share the fd). Reports are
  batched: X+Y+SYN in one write.
- `position()` only acts when `absdev` exists; `--no-abs` removes absolute support
  and makes the sender fall back to relative motion.
- `handle_line` handles `M`, `P <seq> <x> <y>`, `P <x> <y>`, `K`, `S`, `R`, `C`.
- `MotionState` drops out-of-order motion (wraparound-safe comparison).
- Per-connection keepalive (TCP_KEEPIDLE 15, KEEPINTVL 5, KEEPCNT 3) so a sleeping
  laptop doesn't leave a half-open client blocking the single slot.
- Clipboard: `wl-paste --watch` (falls back to polling); outgoing clip is polled 1×/s
  on the Mac.
- `install_signals` handles SIGHUP → new pairing code (systemd `ExecReload`).
- `--dry-run` creates no devices and needs no uinput.

The systemd/udev/desktop-menu contract lives in the **module docstring** of
`receiver.py`. Summary: `--user` service (clipboard needs the Wayland session),
`After=graphical-session.target`, `ExecReload=/bin/kill -HUP $MAINPID`,
`Restart=on-failure`; udev rule gives the `input` group rw on `/dev/uinput`; never
run as root. The desktop menu reads `~/.config/glide/pairing-code` and maps
actions to `systemctl --user` commands listed there.

---

## 11. Hard-won gotchas (do not regress)

| Trap | What happens | Fix / rule |
|---|---|---|
| Test writes the real config | pairing success saves host/port, so a `127.0.0.1` test repoints the installed app | always run tests with `GLIDE_CONFIG=/tmp/…`; restore `~/.config/glide/sender.json` afterwards |
| `CGEvent(source: nil)` for drift | reports the frozen position → cursor follows the mouse invisibly | use `event.location`; never gate warping on `CGEvent(source: nil)` |
| Integer mouse deltas | slow motion truncates to 0 → dead zone + stutter | use unaccelerated Double fields (170/171) |
| Blocking `write()` in the tap | tap disabled → cursor free; menu freezes | serial `sendQueue`, tap re-enable handling |
| Relaunching to reconnect | two menu bar icons flap | reconnect in-process (`reconnectNow`) |
| `open -n` in `restart()` | replacement starts before old exits | wait for old PID first |
| Probing while attached | receiver is single-client → "busy", or steals handshake | skip current host when attached; skip probes while reconnecting |
| Pairing code "rejected" | codes are one-time/10 min, restart issues a new one | read the newest `PAIRING` line from the journal or the code file |
| Forgetting on one side only | receiver answers `key`, Mac has no key → refused | forget both sides, or receiver `--pair-new` |
| `--remote` mismatch | vertical mapping / return height / abs placement all off | verify with `wlr-randr` (logical pixels) |
| stale `Glide.app` | rebuilding `./sender` doesn't change the app the user launches | `./install.sh`; verify with `__TEXT,__text` hash |
| committing `d.md` | leaks the token/host | it is untracked on purpose |

**Testing the sender without a receiver**: run `receiver.py --dry-run --port <p>`
locally. For pairing tests, read the code from the receiver's output and pass
`--code`, with `GLIDE_CONFIG` pointed at a temp file. `./sender … --scan` prints
discovered tailnet peers and their mode.

**Checking the installed app**: compare `__TEXT,__text` hashes (see §3), check
`~/Library/Logs/Glide.log` for `event tap installed` / `motion: udp` / `connected to`,
and `lsof -a -p <pid> -i TCP` for the established connection.

---

## 12. Known limitations / open items

- **Tailscale is relayed** (`relay "lhr"`, no direct path) because the uni Wi-Fi
  isolates clients and blocks P2P. Expect ~20 ms + occasional spikes; UDP motion
  exists to tolerate this. Do not "fix" the network config from here.
- `--remote 1920x1280` in the saved options has never been confirmed against
  `wlr-randr`; if vertical positions look off, that's the first thing to check.
- Absolute mode (and therefore `--udp`) requires a single Linux output.
- The Linux desktop-menu/systemd integration is documented, not implemented, in
  this repo (it lives on the Debian box).
- No Windows/Linux sender; Swift + CoreGraphics only (see commit history for why
  it's Swift rather than Rust: it is almost entirely Apple framework calls).

---

## 13. Conventions

- Single-file scripts, no dependencies beyond stdlib/Foundation/AppKit/CryptoKit.
- Comments explain *why*; the ones about past bugs are load-bearing — keep them.
- Commit messages: imperative subject, body says what broke and why the fix works.
- Never commit `d.md`, `Glide.app/`, `sender`, `__pycache__/`, `backup/`.
- After changing `sender.swift`: `./install.sh`, then check the log. After changing
  `receiver.py`: copy it to the Debian box and restart the receiver service.
