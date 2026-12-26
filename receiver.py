#!/usr/bin/env python3
"""Linux receiver: replays the Mac's pointer and keyboard through /dev/uinput and
keeps the clipboard in sync both ways. Works on Wayland (labwc) and X11.
Stdlib only; clipboard sync additionally needs wl-clipboard.

READ FIRST: AGENTS.md in this repo is the agent brief (architecture, protocol,
traps). The SETUP CONTRACT below is the authority for udev, systemd and the
desktop-menu integration.

Run:   python3 receiver.py                     # device pairing (recommended)
       python3 receiver.py --token secret      # legacy shared token
Test:  python3 receiver.py --dry-run           # prints events, touches nothing

===========================================================================
SETUP CONTRACT
===========================================================================
This file is the source of truth for how the service and the desktop menu are
supposed to be wired up. Follow it exactly; do not invent flags.

1. Permissions (once)
----------------------
/dev/uinput must be writable by the user running the receiver. udev rule:

    echo 'KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"' \
      | sudo tee /etc/udev/rules.d/60-glide-uinput.rules
    echo uinput | sudo tee /etc/modules-load.d/uinput.conf
    sudo udevadm control --reload-rules && sudo udevadm trigger
    sudo usermod -aG input "$USER"        # then log out and back in

Never run it as root: the created virtual devices would belong to root, and
the clipboard tools need the user's Wayland session.

2. systemd -- user service, not system
--------------------------------------
Clipboard sync needs WAYLAND_DISPLAY/XDG_RUNTIME_DIR from the graphical
session, which a system service does not have. Use a *user* unit so it starts
with the session:

    # ~/.config/systemd/user/glide.service
    [Unit]
    Description=Glide receiver (Mac pointer/keyboard bridge)
    After=graphical-session.target
    PartOf=graphical-session.target

    [Service]
    Type=simple
    ExecStart=/usr/bin/python3 %h/glide/receiver.py --port 24800
    ExecReload=/bin/kill -HUP $MAINPID
    Restart=on-failure
    RestartSec=2

    [Install]
    WantedBy=graphical-session.target

    systemctl --user daemon-reload
    systemctl --user enable --now glide

Logs:  journalctl --user -u glide -f

If clipboard sync is not wanted, a system unit works too, but then pass
--no-clipboard, and it must still run as a normal user with the input group.

3. Pairing state the menu may read
----------------------------------
* ~/.config/glide/pairing-code   JSON {"code": "482913", "expires": <epoch>}
  Written when a code is generated, deleted when it is used. Show the code
  only while time.time() < expires; otherwise show "no active code".
* ~/.config/glide/paired.json    {"devices": {"<name>": "<hex key>"}}
  The paired machines. Never log or display the key values.

Menu actions map to these commands (all as the desktop user):

  status           systemctl --user is-active glide
  pairing code     read ~/.config/glide/pairing-code (see expiry)
  new code         systemctl --user reload glide      # sends SIGHUP
  forget one       systemctl --user stop glide
                   python3 receiver.py --forget "<name>"
                   systemctl --user start glide
  forget all       systemctl --user stop glide
                   python3 receiver.py --reset-pairing
                   systemctl --user start glide
  live log         journalctl --user -u glide -f

Closing the TCP connection (Mac "Disconnect") is enough to release control:
the receiver releases every held key on disconnect.

===========================================================================
WIRE PROTOCOL (one text line per message on the TCP stream)
===========================================================================
  receiver -> sender   CHALLENGE <nonce>              legacy token mode
                       CHALLENGE <nonce> pair|key     device pairing mode
  sender   -> receiver AUTH <hex hmac-sha256(secret, nonce)>
  receiver -> sender   PAIRED                         (pairing: key follows)
  sender   -> receiver KEY <hex device key> <name>
  receiver -> sender   OK abs|rel [udp=<port> <token hex>]
  sender   -> receiver M <dx> <dy>      relative motion (legacy)
                       P <seq> <x> <y>  absolute position, 0..32767 per axis
                       K <evdev> <0|1>  key / mouse button
                       S <h> <v>        scroll
                       R               release every held key
  both ways            C <base64 utf8>  clipboard text

Motion may also arrive as UDP datagrams, "<8s token><u32 seq><i32 x><i32 y>"
big-endian, carrying the same absolute position and sequence as P.
"""
import base64
import signal
import fcntl
import json
import os
import socket
import struct
import sys
import threading
import time

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
REL_X, REL_Y, REL_HWHEEL, REL_WHEEL = 0, 1, 6, 8
ABS_X, ABS_Y = 0, 1
ABS_MAX = 32767
BTN_CODES = (0x110, 0x111, 0x112)  # left, right, middle
MAX_CLIP = 500_000  # bytes
MAX_CLIP_B64 = 4 * ((MAX_CLIP + 2) // 3)  # base64 chars for MAX_CLIP bytes
# Largest valid wire line is "C " + base64(500,000 bytes) = 666,670 bytes
# (before the newline). Allow headroom, but cap an unterminated line so a
# lost or hostile peer that never sends '\n' cannot grow memory without bound.
MAX_LINE = 1 << 20  # bytes

UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_RELBIT = 0x40045566
UI_SET_ABSBIT = 0x40045567
UI_DEV_SETUP = 0x405C5503
UI_ABS_SETUP = 0x401C5504
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502

# Native struct input_event: timeval(16) + type(2) + code(2) + value(4).
# Reports are built into reusable buffers and sent as one write per contiguous
# run of events for a device, which is the difference between one syscall per
# event and one per key/axis (and zero struct allocations in the hot path).
EV_FMT = struct.Struct("llHHi")
EV_SIZE = EV_FMT.size
I32 = struct.Struct("=i")
_SYN_EVENT = EV_FMT.pack(0, 0, EV_SYN, 0, 0)
MAX_BATCH = 8192  # bytes per uinput write; enough to amortise the syscall


class UInputDevice:
    def __init__(self, name, keys=(), rels=(), abss=()):
        self.lock = threading.Lock()  # key/TCP thread and UDP motion thread share the fd
        try:
            self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        except PermissionError:
            sys.exit(
                "No permission for /dev/uinput. Quick test: run with sudo.\n"
                "Proper fix: udev rule  KERNEL==\"uinput\", GROUP=\"input\", "
                "MODE=\"0660\"  plus your user in the 'input' group."
            )
        except FileNotFoundError:
            sys.exit("/dev/uinput missing. Try: sudo modprobe uinput")
        if keys:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_KEY)
            for c in keys:
                fcntl.ioctl(self.fd, UI_SET_KEYBIT, c)
        if rels:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_REL)
            for c in rels:
                fcntl.ioctl(self.fd, UI_SET_RELBIT, c)
        if abss:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_ABS)
            for c in abss:
                fcntl.ioctl(self.fd, UI_SET_ABSBIT, c)
                # struct uinput_abs_setup: u16 code, 2 pad, absinfo{6 x s32}
                info = struct.pack("=H2x6i", c, 0, 0, ABS_MAX, 0, 0, 0)
                fcntl.ioctl(self.fd, UI_ABS_SETUP, info)
        setup = struct.pack("=HHHH80sI", 0x03, 0x1234, 0x5678, 1, name.encode(), 0)
        fcntl.ioctl(self.fd, UI_DEV_SETUP, setup)
        fcntl.ioctl(self.fd, UI_DEV_CREATE)

    @staticmethod
    def pack(etype, code, value):
        return struct.pack("llHHi", 0, 0, etype, code, value)

    def write(self, data):
        # /dev/uinput is opened non-blocking. If the kernel queue is momentarily
        # full os.write raises EAGAIN and the event is silently lost, which the
        # user sees as a cursor stutter. Retry a little instead of dropping it.
        mv = memoryview(data)
        total = len(mv)
        fd = self.fd
        with self.lock:
            off = 0
            retries = 0
            while off < total:
                chunk = mv if off == 0 else mv[off:]
                try:
                    n = os.write(fd, chunk)
                except BlockingIOError:
                    retries += 1
                    if retries > 50:
                        os.write(fd, chunk)  # last attempt: let a real error surface
                        return
                    time.sleep(0.0002)
                    continue
                if n > 0:
                    off += n
                elif retries >= 50:
                    os.write(fd, chunk)
                    return
                else:
                    retries += 1
                    time.sleep(0.0002)

    def emit(self, etype, code, value):
        self.write(EV_FMT.pack(0, 0, etype, code, value))

    def sync(self):
        self.write(_SYN_EVENT)

    def close(self):
        try:
            fcntl.ioctl(self.fd, UI_DEV_DESTROY)
        finally:
            os.close(self.fd)


class Output:
    """The virtual keyboard/mouse, or a printer when dry=True."""

    def __init__(self, dry=False, use_abs=True):
        self.dry = dry
        self.pressed = set()
        self.main = self.absdev = None
        # Static headers for each report layout; only the value fields change.
        def buf(*events):
            return bytearray(b"".join(EV_FMT.pack(0, 0, t, c, v) for t, c, v in events))

        self._rel_xy_buf = buf((EV_REL, REL_X, 0), (EV_REL, REL_Y, 0), (EV_SYN, 0, 0))
        self._rel_xy_mv = memoryview(self._rel_xy_buf)
        self._rel_x_buf = buf((EV_REL, REL_X, 0), (EV_SYN, 0, 0))
        self._rel_x_mv = memoryview(self._rel_x_buf)
        self._rel_y_buf = buf((EV_REL, REL_Y, 0), (EV_SYN, 0, 0))
        self._rel_y_mv = memoryview(self._rel_y_buf)
        self._abs_buf = buf((EV_ABS, ABS_X, 0), (EV_ABS, ABS_Y, 0), (EV_SYN, 0, 0))
        self._abs_mv = memoryview(self._abs_buf)
        # Memoise small repeated reports (key repeats, wheel steps, common
        # relative deltas) so the hot path is lookup + memcpy into the batch.
        self._key_reports = {}
        self._scroll_reports = {}
        self._rel_cache = [None] * (41 * 41)  # deltas -20..20 on both axes
        self._batch = None      # flat [device, items] runs while batching
        self._b_dev = None
        self._b_buf = None
        if dry:
            return
        keys = list(range(1, 249)) + list(BTN_CODES)
        self.main = UInputDevice("kvm-poc", keys=keys,
                                 rels=(REL_X, REL_Y, REL_HWHEEL, REL_WHEEL))
        if use_abs:
            try:
                self.absdev = UInputDevice("kvm-poc-abs", keys=BTN_CODES,
                                           abss=(ABS_X, ABS_Y))
            except OSError as e:
                print("absolute pointer device unavailable:", e,
                      "- cursor will not jump to the entry point")
        time.sleep(0.5)  # let the compositor notice the new devices

    def begin_batch(self):
        """Queue reports for one socket read; end_batch flushes them in order."""
        if not self.dry:
            self._batch = []
            self._b_dev = None
            self._b_buf = None

    def end_batch(self):
        runs = self._batch
        self._batch = None
        self._b_dev = None
        self._b_buf = None
        if runs:
            for i in range(0, len(runs), 2):
                data = b"".join(runs[i + 1])
                if len(data) <= MAX_BATCH:
                    runs[i].write(data)
                else:
                    for off in range(0, len(data), MAX_BATCH):
                        runs[i].write(data[off:off + MAX_BATCH])

    def _deliver(self, dev, mv):
        runs = self._batch
        if runs is None:
            dev.write(mv)
            return
        if self._b_dev is dev:
            self._b_buf.append(mv)
        else:
            buf = [mv]
            self._b_dev = dev
            self._b_buf = buf
            runs.append(dev)
            runs.append(buf)

    def _emit(self, dev, t, c, v):
        if self.dry:
            print(f"emit {'abs' if dev == 'abs' else 'main'} type={t} code={c} value={v}")
        else:
            (self.absdev if dev == "abs" else self.main).emit(t, c, v)

    def _sync(self, dev):
        if self.dry:
            print("sync")
        else:
            (self.absdev if dev == "abs" else self.main).sync()

    def move(self, dx, dy):
        if not dx and not dy:
            return
        if self.dry:
            print(f"emit main type={EV_REL} dx={dx} dy={dy}; sync")
            return
        if -20 <= dx <= 20 and -20 <= dy <= 20:
            idx = (dx + 20) * 41 + (dy + 20)
            report = self._rel_cache[idx]
            if report is None:
                if dx:
                    if dy:
                        report = (EV_FMT.pack(0, 0, EV_REL, REL_X, dx)
                                  + EV_FMT.pack(0, 0, EV_REL, REL_Y, dy) + _SYN_EVENT)
                    else:
                        report = EV_FMT.pack(0, 0, EV_REL, REL_X, dx) + _SYN_EVENT
                else:
                    report = EV_FMT.pack(0, 0, EV_REL, REL_Y, dy) + _SYN_EVENT
                self._rel_cache[idx] = report
            self._deliver(self.main, report)
            return
        if dx:
            if dy:
                b = self._rel_xy_buf
                I32.pack_into(b, 20, dx)
                I32.pack_into(b, 44, dy)
                mv = self._rel_xy_mv
            else:
                b = self._rel_x_buf
                I32.pack_into(b, 20, dx)
                mv = self._rel_x_mv
        else:
            b = self._rel_y_buf
            I32.pack_into(b, 20, dy)
            mv = self._rel_y_mv
        self._deliver(self.main, bytes(mv))

    def key(self, code, val):
        if self.dry:
            self._emit("main", EV_KEY, code, val)
            self._sync("main")
        else:
            ck = (code << 1) | (1 if val else 0)
            report = self._key_reports.get(ck)
            if report is None:
                report = EV_FMT.pack(0, 0, EV_KEY, code, val) + _SYN_EVENT
                if len(self._key_reports) < 1024:
                    self._key_reports[ck] = report
            self._deliver(self.main, report)
        (self.pressed.add if val else self.pressed.discard)(code)

    def scroll(self, h, v):
        if self.dry:
            if v:
                self._emit("main", EV_REL, REL_WHEEL, v)
            if h:
                self._emit("main", EV_REL, REL_HWHEEL, h)
            self._sync("main")
        else:
            k = (h, v)
            report = self._scroll_reports.get(k)
            if report is None:
                if v:
                    if h:
                        report = (EV_FMT.pack(0, 0, EV_REL, REL_WHEEL, v)
                                  + EV_FMT.pack(0, 0, EV_REL, REL_HWHEEL, h) + _SYN_EVENT)
                    else:
                        report = EV_FMT.pack(0, 0, EV_REL, REL_WHEEL, v) + _SYN_EVENT
                elif h:
                    report = EV_FMT.pack(0, 0, EV_REL, REL_HWHEEL, h) + _SYN_EVENT
                else:
                    report = _SYN_EVENT
                if len(self._scroll_reports) < 1024:
                    self._scroll_reports[k] = report
            self._deliver(self.main, report)

    def position(self, x, y):
        if self.dry or self.absdev:
            if x < 0:
                x = 0
            elif x > ABS_MAX:
                x = ABS_MAX
            if y < 0:
                y = 0
            elif y > ABS_MAX:
                y = ABS_MAX
            if self.dry:
                print(f"emit abs type={EV_ABS} x={x} y={y}; sync")
                return
            b = self._abs_buf
            I32.pack_into(b, 20, x)
            I32.pack_into(b, 44, y)
            if self._batch is None:
                self.absdev.write(self._abs_mv)
            else:
                self._deliver(self.absdev, bytes(self._abs_mv))

    def release_all(self):
        for code in list(self.pressed):
            self.key(code, 0)

    def close(self):
        for d in (self.main, self.absdev):
            if d:
                d.close()


def _which(cmd):
    """shutil.which without importing shutil's compression/lzma modules."""
    for d in os.environ.get("PATH", "").split(os.pathsep):
        p = os.path.join(d or ".", cmd)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


class Clipboard:
    """Text clipboard via wl-clipboard (wl-copy / wl-paste).

    The incoming worker and the outgoing --watch thread touch ``last`` from
    different threads.  Keep the check-and-set atomic so an incoming wl-copy
    is recorded before it runs (no echo) and the resulting local change is not
    mistaken for a new local copy while it is still being applied.
    """

    def __init__(self, enabled):
        self.enabled = bool(enabled and _which("wl-copy") and _which("wl-paste"))
        self.last = None
        self._lock = threading.Lock()
        self._applying = None

    def get(self):
        import subprocess
        try:
            r = subprocess.run(["wl-paste", "--no-newline"], capture_output=True, timeout=2)
            if r.returncode != 0:
                return None
            return r.stdout.decode("utf-8")
        except (subprocess.SubprocessError, UnicodeDecodeError, OSError):
            return None

    def seed(self, text):
        with self._lock:
            self.last = text
            self._applying = None

    def claim_outgoing(self, text):
        """Atomically record a local clipboard change for sending, or reject it
        if it is our own incoming text (including a pending wl-copy event)."""
        with self._lock:
            if text == self.last or text == self._applying:
                return False
            self.last = text
            return True

    def _copy(self, text):
        import subprocess
        try:
            subprocess.run(["wl-copy"], input=text.encode(), timeout=5,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (subprocess.SubprocessError, OSError):
            pass

    def set(self, text):
        with self._lock:
            self.last = text
            self._applying = text
        try:
            self._copy(text)
        finally:
            with self._lock:
                if self._applying == text:
                    self.last = text
                    self._applying = None

    def apply_remote(self, text):
        with self._lock:
            if text == self.last or text == self._applying:
                return
            self.last = text
            self._applying = text
        try:
            self._copy(text)
        finally:
            with self._lock:
                if self._applying == text:
                    # wl-copy overwrites the selection; remember that even if
                    # a local copy raced with us, so its watcher event is not
                    # echoed back to the sender.
                    self.last = text
                    self._applying = None


def _clip_seed_last(clip, text):
    seed = getattr(clip, "seed", None)
    if seed is not None:
        seed(text)
    else:
        clip.last = text


def _clip_claim_outgoing(clip, text):
    claim = getattr(clip, "claim_outgoing", None)
    if claim is not None:
        return claim(text)
    if text == getattr(clip, "last", None):
        return False
    clip.last = text
    return True


def _clip_apply_remote(clip, text):
    apply_remote = getattr(clip, "apply_remote", None)
    if apply_remote is not None:
        apply_remote(text)
        return
    if text == getattr(clip, "last", None):
        return
    try:
        clip.last = text
    except Exception:
        pass
    clip.set(text)


class IncomingClipboard:
    """Applies received C payloads off the TCP reader and motion lock.

    The reader only enqueues the raw base64 payload.  A daemon worker decodes
    it, enforces the 500,000-byte UTF-8 cap and calls clip.set() in arrival
    order, so a slow or wedged wl-copy cannot stall pointer/keyboard input.
    Pending work is bounded by item count and bytes; when full the oldest
    pending payload is dropped, keeping the newest update and arrival order of
    everything retained (memory stays bounded regardless of send rate).
    """

    MAX_PENDING_ITEMS = 64
    MAX_PENDING_BYTES = 1_000_000

    def __init__(self, clip):
        self.clip = clip
        self._cond = threading.Condition()
        self._pending = []
        self._pending_bytes = 0
        self._closed = False
        self._thread = None

    def _enqueue(self, item):
        n = len(item)
        if n == 0 or n > MAX_CLIP_B64 + 64:
            return
        with self._cond:
            if self._closed:
                return
            if self._thread is None:
                self._thread = threading.Thread(
                    target=self._run, name="glide-clip-in", daemon=True)
                self._thread.start()
            while self._pending and (
                len(self._pending) >= self.MAX_PENDING_ITEMS
                or self._pending_bytes + n > self.MAX_PENDING_BYTES
            ):
                old = self._pending.pop(0)
                self._pending_bytes -= len(old)
            self._pending.append(item)
            self._pending_bytes += n
            self._cond.notify()

    def submit_line(self, line):
        """Enqueue one raw C line (already bytes from the socket reader)."""
        if isinstance(line, str):
            line = line.encode("utf-8", "replace")
        if not isinstance(line, (bytes, bytearray)):
            return
        self._enqueue(line)

    def submit(self, payload):
        """Convenience for a bare base64 payload (used by handle_line/tests)."""
        if isinstance(payload, str):
            payload = payload.encode("ascii", "ignore")
        if not isinstance(payload, (bytes, bytearray)):
            return
        self._enqueue(b"C " + bytes(payload))

    def close(self):
        """Cancel queued updates without waiting for an in-flight wl-copy."""
        with self._cond:
            self._closed = True
            self._pending.clear()
            self._pending_bytes = 0
            self._cond.notify_all()

    def _run(self):
        while True:
            with self._cond:
                while not self._pending and not self._closed:
                    self._cond.wait()
                if self._closed:
                    return
                payload = self._pending.pop(0)
                self._pending_bytes -= len(payload)
            self._apply(payload)

    def _apply(self, line):
        if isinstance(line, str):
            line = line.encode("utf-8", "replace")
        s = line.lstrip()
        # Canonical "C <base64>" (extra embedded whitespace is rejected by
        # strict base64 validation below).  Avoid line.split()'s large copy.
        if len(s) < 2 or s[0] != 67 or s[1] > 32:
            return
        payload = s[1:].strip()
        if not payload or len(payload) > MAX_CLIP_B64 or len(payload) % 4:
            return
        if b"=" in payload[:-4]:
            return
        # Decode in chunks and yield the GIL between them: a 500 KB payload is
        # otherwise a ~4 ms uninterruptible C call that would still add tail
        # latency to the UDP motion thread.
        raw = bytearray()
        step = 16384
        n = len(payload)
        for off in range(0, n, step):
            part = payload[off:off + step]
            try:
                chunk = base64.b64decode(part, validate=True)
            except (ValueError, TypeError):
                return
            if len(raw) + len(chunk) > MAX_CLIP:
                return
            raw += chunk
            if off + step < n:
                time.sleep(0.0002)
        if not raw:
            return
        try:
            text = bytes(raw).decode("utf-8")
        except UnicodeDecodeError:
            return
        if not text:
            return
        try:
            _clip_apply_remote(self.clip, text)
        except Exception:
            pass


_SLOT_CLIP_SINKS = {}
_SLOT_CLIP_SINKS_LOCK = threading.Lock()


def _default_clip_sink(clip):
    sink = getattr(clip, "_glide_clip_sink", None)
    if sink is not None:
        return sink
    with _SLOT_CLIP_SINKS_LOCK:
        sink = getattr(clip, "_glide_clip_sink", None)
        if sink is None:
            try:
                sink = _SLOT_CLIP_SINKS.get(id(clip))
            except TypeError:
                sink = None
        if sink is None:
            sink = IncomingClipboard(clip)
            try:
                clip._glide_clip_sink = sink
            except (AttributeError, TypeError):
                _SLOT_CLIP_SINKS[id(clip)] = sink
        return sink


def _submit_incoming(clip, payload, sink=None):
    if clip is None or not clip.enabled:
        return
    if sink is None:
        sink = _default_clip_sink(clip)
    sink.submit(payload)


def _submit_incoming_line(clip, line, sink=None):
    if clip is None or not clip.enabled:
        return
    if sink is None:
        sink = _default_clip_sink(clip)
    sink.submit_line(line)


class MotionState:
    """Drops out-of-order motion.

    TCP and UDP carry the same 32-bit sequence number, so a packet that arrives
    late on either channel cannot drag the cursor backwards.
    """

    def __init__(self):
        self.seq = None
        # Serialises seq check + position write between the TCP and UDP paths;
        # batched TCP reports must not overwrite a newer UDP datagram.
        self.lock = threading.Lock()

    def take(self, seq):
        if self.seq is not None and ((seq - self.seq) & 0xFFFFFFFF) >= 0x80000000:
            return False
        self.seq = seq
        return True


UDP_FMT = ">8sIii"  # token, seq, x, y
UDP_STRUCT = struct.Struct(UDP_FMT)
UDP_SIZE = UDP_STRUCT.size


def udp_motion_loop(udp, udp_token, peer_ip, out, motion, stop):
    """Unreliable, idempotent absolute positioning.

    A dropped or late datagram is simply superseded by the next one, so a relay
    stall costs a frame instead of blocking the TCP stream behind it.
    """
    buf = bytearray(64)
    unpack = UDP_STRUCT.unpack_from
    take = motion.take
    position = out.position
    recv = udp.recvfrom_into
    last_rx = 0
    while not stop.is_set():
        try:
            n, addr = recv(buf, 64)
        except socket.timeout:
            continue
        except OSError:
            break
        now = time.monotonic_ns()
        # A backlog of datagrams only has one useful endpoint: the newest
        # position. Only pay for draining when packets are arriving back to
        # back (a sender batches at ~8 ms, so isolated packets skip it); a
        # non-blocking recv is used just for the drain.
        with motion.lock:
            latest = None
            if n == UDP_SIZE and addr[0] == peer_ip:
                tok, seq, x, y = unpack(buf)
                if tok == udp_token and take(seq):
                    latest = (x, y)
            if now - last_rx < 1_000_000:
                try:
                    udp.settimeout(0)
                    while True:
                        try:
                            n, addr = recv(buf, 64)
                        except (BlockingIOError, socket.timeout):
                            break
                        except OSError:
                            return
                        if n != UDP_SIZE or addr[0] != peer_ip:
                            continue
                        tok, seq, x, y = unpack(buf)
                        if tok == udp_token and take(seq):
                            latest = (x, y)
                except OSError:
                    return
                finally:
                    try:
                        udp.settimeout(0.25)
                    except OSError:
                        pass
            if latest is not None:
                position(latest[0], latest[1])
        last_rx = time.monotonic_ns()


def handle_line(out, clip, line, motion=None, clip_sink=None, clip_out=None):
    # Bytes on the live path (handle_client reads makefile("rb")); str kept
    # working for callers/tests that invoke handle_line directly.
    if type(line) is str:
        line = line.encode()
    c = line[0] if line else 0
    if c <= 32:                      # blank / leading whitespace
        line = line.lstrip()
        if not line:
            return
        c = line[0]
    if c == 80:                      # P <seq> <x> <y>  or legacy P <x> <y>
        parts = line.split()
        n = len(parts)
        if n == 4:
            if motion is None or motion.take(int(parts[1])):
                out.position(int(parts[2]), int(parts[3]))
        elif n == 3:
            out.position(int(parts[1]), int(parts[2]))
    elif c == 77:                    # M <dx> <dy>
        parts = line.split()
        if len(parts) == 3:
            out.move(int(parts[1]), int(parts[2]))
    elif c == 75:                    # K <evdev> <0|1>
        parts = line.split()
        if len(parts) == 3:
            out.key(int(parts[1]), int(parts[2]))
    elif c == 83:                    # S <h> <v>
        parts = line.split()
        if len(parts) == 3:
            out.scroll(int(parts[1]), int(parts[2]))
    elif c == 82:                    # R
        out.release_all()
    elif c == 67:                    # C <base64>
        parts = line.split()
        if len(parts) == 2 and clip is not None and clip.enabled:
            if clip_out is not None:
                clip_out.append(line)
            else:
                _submit_incoming(clip, parts[1], clip_sink)


def handle_lines(out, clip, lines, motion, clip_sink=None):
    """Process one socket read's complete lines, non-dry.

    Consecutive absolute positions within a read are idempotent (only the
    newest one matters for where the cursor ends up), so they are coalesced
    until the next non-motion event or the end of the read. Reports are queued
    per contiguous device run by Output.begin_batch/end_batch, preserving
    cross-device order while cutting writes by orders of magnitude in a burst.
    """
    if out.dry:
        for line in lines:
            if line:
                try:
                    handle_line(out, clip, line, motion, clip_sink)
                except (ValueError, IndexError):
                    pass
        return
    pending_clips = []
    with motion.lock:
        out.begin_batch()
        runs = out._batch
        cur_dev = None
        cur_buf = None
        main = out.main
        position = out.position
        release = out.release_all
        key_reports = out._key_reports
        scroll_reports = out._scroll_reports
        rel_cache = out._rel_cache
        pressed = out.pressed
        key_get = key_reports.get
        scroll_get = scroll_reports.get
        pressed_add = pressed.add
        pressed_discard = pressed.discard
        ev_pack = EV_FMT.pack
        syn = _SYN_EVENT
        last_seq = motion.seq
        try:
            pending_line = None
            for line in lines:
                if not line:
                    continue
                c = line[0]
                if c == 80:              # P
                    try:
                        p = line.split()
                        n = len(p)
                        if n == 4:
                            seq = int(p[1])
                            if last_seq is None or ((seq - last_seq) & 0xFFFFFFFF) < 0x80000000:
                                last_seq = seq
                                pending_line = line
                        elif n == 3:
                            pending_line = line
                    except ValueError:
                        pass
                    continue
                if pending_line is not None:
                    q = pending_line.split()
                    pending_line = None
                    try:
                        position(int(q[-2]), int(q[-1]))
                    except (ValueError, IndexError):
                        pass
                    cur_dev = out._b_dev
                    cur_buf = out._b_buf
                try:
                    if c == 77:              # M
                        p = line.split()
                        if len(p) == 3:
                            dx = int(p[1])
                            dy = int(p[2])
                            if dx or dy:
                                report = None
                                if -20 <= dx <= 20 and -20 <= dy <= 20:
                                    ix = (dx + 20) * 41 + (dy + 20)
                                    report = rel_cache[ix]
                                if report is None:
                                    if dx:
                                        if dy:
                                            report = (ev_pack(0, 0, EV_REL, REL_X, dx)
                                                      + ev_pack(0, 0, EV_REL, REL_Y, dy) + syn)
                                        else:
                                            report = ev_pack(0, 0, EV_REL, REL_X, dx) + syn
                                    else:
                                        report = ev_pack(0, 0, EV_REL, REL_Y, dy) + syn
                                    if -20 <= dx <= 20 and -20 <= dy <= 20:
                                        rel_cache[ix] = report
                                if cur_dev is main:
                                    cur_buf.append(report)
                                else:
                                    cur_buf = [report]
                                    cur_dev = main
                                    out._b_dev = main
                                    out._b_buf = cur_buf
                                    runs.append(main)
                                    runs.append(cur_buf)
                    elif c == 75:            # K
                        p = line.split()
                        if len(p) == 3:
                            code = int(p[1])
                            val = int(p[2])
                            ck = (code << 1) | (1 if val else 0)
                            report = key_get(ck)
                            if report is None:
                                report = ev_pack(0, 0, EV_KEY, code, val) + syn
                                if len(key_reports) < 1024:
                                    key_reports[ck] = report
                            if cur_dev is main:
                                cur_buf.append(report)
                            else:
                                cur_buf = [report]
                                cur_dev = main
                                out._b_dev = main
                                out._b_buf = cur_buf
                                runs.append(main)
                                runs.append(cur_buf)
                            if val:
                                pressed_add(code)
                            else:
                                pressed_discard(code)
                    elif c == 83:            # S
                        p = line.split()
                        if len(p) == 3:
                            h = int(p[1])
                            v = int(p[2])
                            kv = (h, v)
                            report = scroll_get(kv)
                            if report is None:
                                if v:
                                    if h:
                                        report = (ev_pack(0, 0, EV_REL, REL_WHEEL, v)
                                                  + ev_pack(0, 0, EV_REL, REL_HWHEEL, h) + syn)
                                    else:
                                        report = ev_pack(0, 0, EV_REL, REL_WHEEL, v) + syn
                                elif h:
                                    report = ev_pack(0, 0, EV_REL, REL_HWHEEL, h) + syn
                                else:
                                    report = syn
                                if len(scroll_reports) < 1024:
                                    scroll_reports[kv] = report
                            if cur_dev is main:
                                cur_buf.append(report)
                            else:
                                cur_buf = [report]
                                cur_dev = main
                                out._b_dev = main
                                out._b_buf = cur_buf
                                runs.append(main)
                                runs.append(cur_buf)
                    elif c == 82:            # R
                        release()
                        cur_dev = out._b_dev
                        cur_buf = out._b_buf
                    elif c == 67:            # C
                        if clip is not None and clip.enabled:
                            # Queue the raw line and parse/decode/set it in the
                            # worker after motion.lock is released: clipboard
                            # work is independent of input ordering and must
                            # never stall UDP/TCP motion.
                            pending_clips.append(line)
                    elif c <= 32:            # leading whitespace / blank
                        handle_line(out, clip, line, motion, clip_sink,
                                    pending_clips)
                        cur_dev = out._b_dev
                        cur_buf = out._b_buf
                except (ValueError, IndexError):
                    pass
            if pending_line is not None:
                q = pending_line.split()
                try:
                    position(int(q[-2]), int(q[-1]))
                except (ValueError, IndexError):
                    pass
        finally:
            motion.seq = last_seq
            out.end_batch()
    if pending_clips:
        for line in pending_clips:
            _submit_incoming_line(clip, line, clip_sink)


def poll_clipboard(clip, send_line, stop):
    while not stop.wait(0.7):
        text = clip.get()
        if text and len(text.encode()) <= MAX_CLIP and _clip_claim_outgoing(clip, text):
            try:
                send_line("C " + base64.b64encode(text.encode()).decode())
            except OSError:
                return


def watch_clipboard(clip, send_line, stop):
    """Event-driven: wl-paste --watch runs a command only when the clipboard
    changes, so nothing wakes up while it is idle. Falls back to polling if
    --watch is unavailable."""
    import subprocess
    cmd = ["wl-paste", "--watch", "sh", "-c", "base64 -w0; echo"]
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
    except OSError:
        return poll_clipboard(clip, send_line, stop)

    def reaper():
        stop.wait()
        proc.terminate()

    threading.Thread(target=reaper, daemon=True).start()
    for line in proc.stdout:
        try:
            text = base64.b64decode(line.strip()).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            continue  # empty or non-text clipboard (e.g. an image)
        if text and len(text.encode()) <= MAX_CLIP and _clip_claim_outgoing(clip, text):
            try:
                send_line("C " + base64.b64encode(text.encode()).decode())
            except OSError:
                break
    proc.wait()
    if not stop.is_set():  # --watch died on its own: fall back to polling
        poll_clipboard(clip, send_line, stop)


def install_signals(pairing, minutes):
    """SIGHUP -> fresh pairing code, so `systemctl --user reload glide` is the
    desktop menu's "new pairing code" action."""

    def on_hup(_signum, _frame):
        print("paired: " + (", ".join(sorted(pairing.devices)) or "none"), flush=True)
        code = pairing.new_code(minutes)
        print("PAIRING CODE: %s   (valid %d min)" % (code, minutes), flush=True)

    try:
        signal.signal(signal.SIGHUP, on_hup)
    except (ValueError, OSError):
        pass


# Tiny pure-Python SHA-256/HMAC for the handshake. Importing hashlib pulls in
# OpenSSL (~2.5 MB RSS and ~10 ms at startup) only to hash a 32-byte nonce a
# couple of times per connection; this keeps the idle receiver lean.
_SHA256_K = (
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
)


def _sha256(data):
    h0, h1, h2, h3, h4, h5, h6, h7 = (
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    )
    bitlen = len(data) * 8
    data = data + b"\x80" + b"\x00" * ((55 - len(data)) % 64) + bitlen.to_bytes(8, "big")
    for off in range(0, len(data), 64):
        w = list(struct.unpack_from(">16I", data, off)) + [0] * 48
        for i in range(16, 64):
            x, y = w[i - 15], w[i - 2]
            s0 = (((x >> 7) | (x << 25)) ^ ((x >> 18) | (x << 14)) ^ (x >> 3)) & 0xFFFFFFFF
            s1 = (((y >> 17) | (y << 15)) ^ ((y >> 19) | (y << 13)) ^ (y >> 10)) & 0xFFFFFFFF
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF
        a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i in range(64):
            s1 = (((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))) & 0xFFFFFFFF
            ch = (e & f) ^ (~e & g)
            t1 = (h + s1 + ch + _SHA256_K[i] + w[i]) & 0xFFFFFFFF
            s0 = (((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))) & 0xFFFFFFFF
            maj = (a & b) ^ (a & c) ^ (b & c)
            t2 = (s0 + maj) & 0xFFFFFFFF
            h, g, f, e, d, c, b, a = (
                g, f, e, (d + t1) & 0xFFFFFFFF, c, b, a, (t1 + t2) & 0xFFFFFFFF,
            )
        h0 = (h0 + a) & 0xFFFFFFFF
        h1 = (h1 + b) & 0xFFFFFFFF
        h2 = (h2 + c) & 0xFFFFFFFF
        h3 = (h3 + d) & 0xFFFFFFFF
        h4 = (h4 + e) & 0xFFFFFFFF
        h5 = (h5 + f) & 0xFFFFFFFF
        h6 = (h6 + g) & 0xFFFFFFFF
        h7 = (h7 + h) & 0xFFFFFFFF
    return struct.pack(">8I", h0, h1, h2, h3, h4, h5, h6, h7)


def _compare_digest(a, b):
    if len(a) != len(b):
        return False
    diff = 0
    for x, y in zip(a, b):
        if type(x) is str:
            x, y = ord(x), ord(y)
        diff |= x ^ y
    return diff == 0


def hmac_hex(secret, nonce):
    key = secret.encode()
    if len(key) > 64:
        key = _sha256(key)
    key = key + b"\x00" * (64 - len(key))
    ipad = bytes(b ^ 0x36 for b in key)
    opad = bytes(b ^ 0x5C for b in key)
    return _sha256(opad + _sha256(ipad + nonce.encode())).hex()


# Pure-Python HMAC costs ~0.9 ms per key, which is fine for the usual one or
# two paired devices and keeps hashlib/OpenSSL (lazy import below, ~5 ms and
# several MB RSS) out of normal startup. A large paired-device set makes scanning
# all keys in pure Python cost tens to thousands of ms per handshake; from
# this many devices on, lazily load hashlib/hmac once and use native SHA-256.
_FAST_HMAC_MIN_DEVICES = 8
_native_hmac = None


def _native_hmac_modules():
    global _native_hmac
    mods = _native_hmac
    if mods is None:
        import hashlib
        import hmac
        mods = _native_hmac = (hashlib, hmac)
    return mods


class Pairing:
    """Device pairing.

    The first connection is authorised with a short one-time code printed here.
    The client then hands over a long random device key, which is what every
    later connection uses. The code dies as soon as it is used (or expires), so
    it is not a reusable password.
    """

    def __init__(self):
        self.path = os.path.expanduser("~/.config/glide/paired.json")
        self.devices = {}
        self.code = None
        self.expires = 0.0
        self.load()

    def load(self):
        try:
            with open(self.path) as f:
                self.devices = json.load(f).get("devices", {}) or {}
        except (OSError, ValueError):
            self.devices = {}

    def save(self):
        d = os.path.dirname(self.path)
        os.makedirs(d, mode=0o700, exist_ok=True)
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"devices": self.devices}, f, indent=2)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)

    @property
    def code_path(self):
        return os.path.expanduser("~/.config/glide/pairing-code")

    def new_code(self, minutes=10):
        # No leading zero: a code shown or copied without it (a 6-digit code
        # formatted as a number by a menu, or typed by hand) would be a mismatch.
        self.code = str(int.from_bytes(os.urandom(4), "big") % 900_000 + 100_000)
        self.expires = time.time() + minutes * 60
        # Published for the desktop menu; it shows the code while it is fresh.
        try:
            d = os.path.dirname(self.code_path)
            os.makedirs(d, mode=0o700, exist_ok=True)
            tmp = self.code_path + ".tmp"
            with open(tmp, "w") as f:
                f.write(json.dumps({"code": self.code, "expires": int(self.expires)}))
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.code_path)
        except OSError:
            pass
        return self.code

    def clear_code(self):
        self.code = None
        try:
            os.unlink(self.code_path)
        except OSError:
            pass

    def code_valid(self):
        return bool(self.code) and time.time() < self.expires

    def verify(self, nonce, response):
        if len(self.devices) < _FAST_HMAC_MIN_DEVICES:
            # Small paired-device sets keep the original lean pure-Python path.
            if self.code_valid():
                candidates = [self.code]
                # Also accept the code typed without a leading zero, for codes left
                # over from an older version that could generate one.
                try:
                    if len(self.code) == 6 and self.code.startswith("0"):
                        candidates.append(str(int(self.code)))
                except ValueError:
                    pass
                for cand in candidates:
                    if _compare_digest(response, hmac_hex(cand, nonce)):
                        return "pair"
            for key in self.devices.values():
                if _compare_digest(response, hmac_hex(key, nonce)):
                    return "key"
            return None
        hashlib, hmac = _native_hmac_modules()
        nonce_b = nonce.encode()
        response_b = response.encode("utf-8")
        if self.code_valid():
            candidates = [self.code]
            try:
                if len(self.code) == 6 and self.code.startswith("0"):
                    candidates.append(str(int(self.code)))
            except ValueError:
                pass
            for cand in candidates:
                expected = hmac.new(cand.encode(), nonce_b, hashlib.sha256).hexdigest()
                if hmac.compare_digest(response_b, expected.encode("ascii")):
                    return "pair"
        for key in self.devices.values():
            expected = hmac.new(key.encode(), nonce_b, hashlib.sha256).hexdigest()
            if hmac.compare_digest(response_b, expected.encode("ascii")):
                return "key"
        return None

    def add(self, name, key):
        self.devices[name] = key
        self.save()
        self.clear_code()         # one-time


def handle_client(conn, out, clip, token, pairing):
    conn.settimeout(10)
    lock = threading.Lock()

    def send_line(s):
        with lock:
            conn.sendall((s + "\n").encode())

    nonce = os.urandom(16).hex()
    # Binary lines on the live path (no UTF-8 decode / universal-newline work
    # per event); only the few handshake lines are decoded.
    f = conn.makefile("rb")

    if token:
        # Legacy shared token: unchanged behaviour for existing setups.
        send_line("CHALLENGE " + nonce)
        reply = f.readline().decode("utf-8", "replace").strip()
        expected = "AUTH " + hmac_hex(token, nonce)
        if not _compare_digest(reply.encode(), expected.encode()):
            print("authentication failed, dropping")
            return
        how = "token"
    else:
        mode = "key" if pairing.devices and not pairing.code_valid() else "pair"
        send_line("CHALLENGE %s %s" % (nonce, mode))
        reply = f.readline().decode("utf-8", "replace").strip()
        parts = reply.split()
        how = pairing.verify(nonce, parts[1]) if len(parts) == 2 and parts[0] == "AUTH" else None
        if how is None:
            print("authentication failed, dropping")
            return
        if how == "pair":
            # Acknowledge before reading KEY: the client waits for PAIRED before
            # it sends its key, so reading first would deadlock both sides.
            send_line("PAIRED")
            kp = f.readline().decode("utf-8", "replace").strip().split(None, 2)
            if len(kp) != 3 or kp[0] != "KEY" or len(kp[1]) < 32:
                print("pairing failed: bad key message")
                return
            pairing.add(kp[2][:64], kp[1])
            print("paired new device: %s" % kp[2][:64])
    # UDP motion channel. Mouse movement is latency-sensitive and loss-tolerant:
    # each packet carries an absolute, sequenced position, so sending it
    # unreliably means a relay stall costs a frame instead of blocking the TCP
    # stream behind it. Keys, buttons, scroll and clipboard stay on TCP.
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 16)
    udp.bind(("", 0))
    udp.settimeout(0.25)
    udp_port = udp.getsockname()[1]
    udp_token = os.urandom(8)
    motion = MotionState()
    peer_ip = conn.getpeername()[0]

    send_line("OK " + ("abs" if out.absdev else "rel")
              + " udp=%d %s" % (udp_port, udp_token.hex()))
    conn.settimeout(None)
    print("authenticated (motion over udp %d)" % udp_port)

    stop = threading.Event()
    threading.Thread(target=udp_motion_loop,
                     args=(udp, udp_token, peer_ip, out, motion, stop),
                     daemon=True).start()

    clip_sink = None
    if clip.enabled:
        _clip_seed_last(clip, clip.get())  # don't push whatever was already copied
        clip_sink = IncomingClipboard(clip)
        threading.Thread(target=watch_clipboard, args=(clip, send_line, stop),
                         daemon=True).start()
    try:
        # read1() returns as soon as anything is available (never waits to fill
        # the buffer), so an isolated key is still replayed immediately. Each
        # chunk is processed in one pass: absolute positions coalesce and the
        # uinput reports are written per contiguous device run.
        #
        # Reassembly is O(n): once a partial line is pending it is kept in a
        # bytearray, each read scans only the newly read chunk for '\n', and
        # the buffer is only copied/split when a line actually completes.
        pending = bytearray()
        while True:
            chunk = f.read1(16384)
            if not chunk:
                break
            if not pending:
                lines = chunk.split(b"\n")
                tail = lines.pop()
                if lines:
                    handle_lines(out, clip, lines, motion)
                if tail:
                    if len(tail) > MAX_LINE:
                        print("line too long, dropping connection")
                        return
                    pending.extend(tail)
                continue
            start = len(pending)
            nl = chunk.find(b"\n")
            if nl < 0:
                if start + len(chunk) > MAX_LINE:
                    print("line too long, dropping connection")
                    return
                pending.extend(chunk)
                continue
            if start + nl > MAX_LINE:
                print("line too long, dropping connection")
                return
            pending.extend(chunk)
            data = bytes(pending)
            lines = data.split(b"\n")
            tail = lines.pop()
            pending.clear()
            if tail:
                pending.extend(tail)
            if lines:
                handle_lines(out, clip, lines, motion, clip_sink)
        if pending:
            handle_lines(out, clip, [bytes(pending)], motion, clip_sink)
    except OSError:
        pass
    finally:
        stop.set()
        if clip_sink is not None:
            clip_sink.close()  # drop queued clipboard work; never join wl-copy
        udp.close()
        out.release_all()  # never leave a key stuck down


def serve(out, clip, host, port, token, pairing):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(8)  # leave room for discovery probes; still one client at a time
    print(f"listening on {host}:{port} (clipboard sync: {'on' if clip.enabled else 'off'})")
    while True:
        conn, addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        # A laptop that sleeps or changes Tailscale paths can leave a half-open
        # connection behind. Without keepalive the kernel may keep it forever,
        # and since this server handles one client at a time, every new
        # connection then sits in the backlog unanswered ("busy" from the Mac).
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        for opt, value in (("TCP_KEEPIDLE", 15), ("TCP_KEEPINTVL", 5), ("TCP_KEEPCNT", 3)):
            if hasattr(socket, opt):
                conn.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), value)
        print("connection from", addr[0])
        try:
            handle_client(conn, out, clip, token, pairing)
        except OSError:
            pass
        finally:
            conn.close()
            print("disconnected")


_USAGE = """usage: receiver.py [-h] [--host HOST] [--port PORT] [--token TOKEN] [--reset-pairing]
                   [--forget NAME] [--pair-new] [--pair-minutes PAIR_MINUTES] [--dry-run]
                   [--no-abs] [--no-clipboard]"""


def _parse_args(argv):
    class A:
        pass
    a = A()
    a.host = "0.0.0.0"
    a.port = 24800
    a.token = None
    a.reset_pairing = False
    a.forget = None
    a.pair_new = False
    a.pair_minutes = 10
    a.dry_run = False
    a.no_abs = False
    a.no_clipboard = False
    i = 0
    n = len(argv)
    while i < n:
        arg = argv[i]
        if arg in ("-h", "--help"):
            print(_USAGE)
            raise SystemExit(0)
        name, sep, inline = arg.partition("=")
        if name in ("--host", "--port", "--token", "--forget", "--pair-minutes"):
            if sep:
                val = inline
            elif i + 1 < n:
                i += 1
                val = argv[i]
            else:
                print("receiver.py: error: argument %s expected one argument" % name, file=sys.stderr)
                raise SystemExit(2)
            if name == "--host":
                a.host = val
            elif name == "--token":
                a.token = val
            elif name == "--forget":
                a.forget = val
            else:
                try:
                    num = int(val)
                except ValueError:
                    print("receiver.py: error: argument %s: invalid int value: %r" % (name, val), file=sys.stderr)
                    raise SystemExit(2)
                if name == "--port":
                    a.port = num
                else:
                    a.pair_minutes = num
        elif name == "--reset-pairing" and not sep:
            a.reset_pairing = True
        elif name == "--pair-new" and not sep:
            a.pair_new = True
        elif name == "--dry-run" and not sep:
            a.dry_run = True
        elif name == "--no-abs" and not sep:
            a.no_abs = True
        elif name == "--no-clipboard" and not sep:
            a.no_clipboard = True
        else:
            print("receiver.py: error: unrecognized arguments: %s" % arg, file=sys.stderr)
            print(_USAGE, file=sys.stderr)
            raise SystemExit(2)
        i += 1
    return a


def main():
    args = _parse_args(sys.argv[1:])

    pairing = Pairing()
    if args.reset_pairing:
        pairing.devices = {}
        pairing.save()
        print("paired devices forgotten; restart to get a pairing code")
        return
    if args.forget:
        if pairing.devices.pop(args.forget, None) is not None:
            pairing.save()
            print("forgot %s (restart with --pair-new to pair it again)" % args.forget)
        else:
            print("no paired device called %r" % args.forget)
            if pairing.devices:
                print("paired: " + ", ".join(sorted(pairing.devices)))
        return
    if args.token:
        print("auth: legacy shared token")
    else:
        if args.pair_new or not pairing.devices:
            pairing.new_code(args.pair_minutes)
        if pairing.devices:
            print("paired: " + ", ".join(sorted(pairing.devices)))
        if pairing.code_valid():
            print()
            print("  PAIRING CODE: %s   (valid %d min, enter it on the Mac)"
                  % (pairing.code, args.pair_minutes))
            print("  also written to ~/.config/glide/pairing-code")
            print()
        install_signals(pairing, args.pair_minutes)

    out = Output(dry=args.dry_run, use_abs=not args.no_abs)
    clip = Clipboard(not args.no_clipboard)
    try:
        serve(out, clip, args.host, args.port, args.token, pairing)
    except KeyboardInterrupt:
        pass
    finally:
        out.close()


if __name__ == "__main__":
    main()
