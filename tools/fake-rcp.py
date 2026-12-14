#!/usr/bin/env python3
"""A pretend Yamaha RIVAGE PM, DM7 or DM3 on localhost, for testing Remora without a desk.

Serves RCP (TCP 49280 on 127.0.0.1) as Remora's PM and DM modules expect it (docs/PROTOCOL.md):
`devinfo productname`, channel names, and cue switches as NOTIFY lines, which follow a script.
Exits 1 if the client ever sends anything but `get` or `devinfo`.

  fake-rcp.py --model PM --script "1:in:16,2:in:20:b,3:mix:0" [--for 15]

Script times are seconds after `devinfo`; each step puts one channel on cue (in, st, fx, mix,
mtx or main, numbered from 0 as RCP numbers them) and takes the last one off. A PM has cue A and B: add
`:b` for cue B.

A DM3 also serves its editor port (TCP 50368) as captured on a real DM3 (V3.00, 2026-12-14): a
KeepAlive event each second, the selection when asked with RequestSelectedCH, and a
ChangeSelectedCH for each step of --sel ("2:in:11,4:mix:1", times in seconds after the request,
strips numbered from 0 as above). Every event the fake sends must be acked; the client may send
nothing but RequestSelectedCH and acks, or it exits 1. --no-editor leaves the port closed.

Made up, as no answer has been captured: the PM's product name ("RIVAGE PM10"; the DM's "DM7" and
"DM3" are taken from the model names), and the form of every answer, which is the QL's.
"""
import argparse, socket, sys, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("--model", choices=("PM", "DM7", "DM3"), default="PM")
ap.add_argument("--script", default="")
ap.add_argument("--for", dest="duration", type=float, default=15)
ap.add_argument("--port", type=int, default=49280)
ap.add_argument("--editor-port", type=int, default=50368)
ap.add_argument("--sel", default="")
ap.add_argument("--no-editor", action="store_true")
a = ap.parse_args()

KIND = {"in": "InCh", "st": "StInCh", "fx": "FxRtnCh", "mix": "Mix", "mtx": "Mtrx", "main": "St"}
# How many of each the desk has: a smaller desk answers the rest with errors.
SIZES = {"PM": {"InCh": 144, "Mix": 72, "Mtrx": 36},
         "DM7": {"InCh": 120, "Mix": 48, "Mtrx": 12, "St": 4},
         "DM3": {"InCh": 16, "StInCh": 2, "FxRtnCh": 4, "Mix": 6, "Mtrx": 2, "St": 2}}[a.model]
PRODUCT = {"PM": "RIVAGE PM10", "DM7": "DM7", "DM3": "DM3"}[a.model]
NAMES = {16: "head1", 17: "head2", 18: "head3", 19: "head4", 20: "hh1", 21: "hh2", 22: "hh3", 23: "hh4",
         24: "lec 1", 25: "lec 2", 27: "vt"}
if a.model == "DM3":
    NAMES = {0: "head1", 1: "head2", 4: "hh1", 8: "lec 1", 9: "lec 2"}


def name(kind, i):
    if kind == "InCh":
        return NAMES.get(i, f"ch{i + 1:2d}")
    if kind == "St":
        return ("ST A", "ST B")[i // 2] if a.model == "DM7" else "STEREO"
    return {"StInCh": "ST", "FxRtnCh": "FX", "Mix": "MIX", "Mtrx": "MTRX"}[kind] + f"{i + 1}"


script = []
for step in (s for s in a.script.split(",") if s):
    p = step.split(":")
    script.append((float(p[0]), KIND[p[1]], int(p[2]), 1 if p[3:] == ["b"] else 0))

t0 = time.time()
violations, gets = [], {}


def log(*x):
    print(f"{time.time()-t0:6.2f} fake-rcp {a.model}:", *x, flush=True)


def client(conn):
    f = conn.makefile("rwb", buffering=0)
    opened = threading.Event()
    alive = [True]

    def player():
        opened.wait()
        start, last = time.time(), None
        for t, kind, i, y in script:
            time.sleep(max(0, start + t - time.time()))
            if not alive[0]:
                return
            try:
                if last:
                    f.write(f'NOTIFY set MIXER:Current/Cue/{last[0]}/On {last[1]} {last[2]} 0 "OFF"\n'.encode())
                f.write(f'NOTIFY set MIXER:Current/Cue/{kind}/On {i} {y} 1 "ON"\n'.encode())
            except OSError:
                return
            last = (kind, i, y)
            log(f"cue {'B' if y else 'A'} on {kind} {i}")

    threading.Thread(target=player, daemon=True).start()
    for raw in f:
        line = raw.decode(errors="replace").strip()
        if not (line.startswith("get ") or line.startswith("devinfo ")):
            violations.append(line)
            log("VIOLATION:", line)
            continue
        if line == "devinfo productname":
            f.write(f'OK devinfo productname "{PRODUCT}"\n'.encode())
            opened.set()
            continue
        p = line.split()
        path = p[1] if len(p) > 1 else ""
        gets[path] = gets.get(path, 0) + 1
        kind = path.split("/")[1] if path.startswith("MIXER:Current/") and path.endswith("/Label/Name") else None
        if kind in SIZES and len(p) >= 4 and int(p[2]) < SIZES[kind]:
            f.write(f'OK get {path} {p[2]} {p[3]} "{name(kind, int(p[2]))}"\n'.encode())
        else:
            f.write(f"ERROR {line} InvalidArgument\n".encode())
    alive[0] = False
    log("client gone")


def serve():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", a.port))
    s.listen(4)
    while True:
        c, _ = s.accept()
        log("client connected")
        threading.Thread(target=client, args=(c,), daemon=True).start()


# --- the DM3's editor port -------------------------------------------------------------------
import struct

# Strip IDs (CHINFO) as captured: a base per kind, plus the index (from 0) times 2^20.
SEL_BASE = {"in": 0x0C0316C9, "st": 0x140F7609, "fx": 0x180B110C, "mix": 0x240280BC,
            "mtx": 0x3806800C, "main": 0x340A80B8}
sel_script = []
for step in (x for x in a.sel.split(",") if x):
    p = step.split(":")
    sel_script.append((float(p[0]), SEL_BASE[p[1]] + (int(p[2]) << 20), f"{p[1]} {p[2]}"))
unacked = []


def eevt(name, arg="", ack=False):
    def st(x):
        b = x.encode() + b"\0"
        return b"\x31" + struct.pack(">I", len(b)) + b
    body = bytes([3, 1, 0x10 if ack else 1, 4]) + b"\x14\0\0\0\1\0\0\0\0" * 2 + st(name) + st(arg)
    inner = b"\x11" + struct.pack(">I", len(body)) + body
    return b"EEVT" + struct.pack(">I", len(inner)) + inner


def editor_client(conn):
    lock = threading.Lock()
    current = [SEL_BASE["in"]]
    alive = [True]
    asked = threading.Event()

    def send(frame):
        with lock:
            unacked.append(frame)
            conn.sendall(frame)

    def keepalive():
        while alive[0]:
            time.sleep(1)
            try:
                send(eevt("KeepAlive"))
            except OSError:
                return

    def player():
        asked.wait()
        start = time.time()
        for t, sid, what in sel_script:
            time.sleep(max(0, start + t - time.time()))
            if not alive[0]:
                return
            current[0] = sid
            try:
                send(eevt("ChangeSelectedCH", f"CHINFO:{sid}"))
            except OSError:
                return
            log(f"SEL {what}")

    threading.Thread(target=keepalive, daemon=True).start()
    threading.Thread(target=player, daemon=True).start()
    buf = b""
    while True:
        try:
            d = conn.recv(65536)
        except OSError:
            break
        if not d:
            break
        buf += d
        while len(buf) >= 8:
            n = struct.unpack(">I", buf[4:8])[0]
            if len(buf) < 8 + n:
                break
            f, buf = buf[:8 + n], buf[8 + n:]
            if f[:4] == b"EEVT" and f[13:17] == bytes([3, 1, 0x10, 4]):
                orig = f[:15] + b"\x01" + f[16:]
                with lock:
                    if orig in unacked:
                        unacked.remove(orig)
                continue
            if f == eevt("RequestSelectedCH"):
                conn.sendall(eevt("RequestSelectedCH", ack=True))
                send(eevt("ChangeSelectedCH", f"CHINFO:{current[0]}"))
                asked.set()
                log("editor port: RequestSelectedCH answered")
                continue
            violations.append(f.hex())
            log("VIOLATION on the editor port:", f[:40])
    alive[0] = False
    log("editor client gone")


def serve_editor():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", a.editor_port))
    s.listen(3)
    while True:
        c, _ = s.accept()
        log("editor client connected")
        threading.Thread(target=editor_client, args=(c,), daemon=True).start()


threading.Thread(target=serve, daemon=True).start()
log(f"listening on TCP {a.port}")
if a.model == "DM3" and not a.no_editor:
    threading.Thread(target=serve_editor, daemon=True).start()
    log(f"editor port on TCP {a.editor_port}")
time.sleep(a.duration)
log("gets: " + ", ".join(f"{k.split(':')[1]} {v}" for k, v in sorted(gets.items())))
late = [f for f in unacked if b"KeepAlive" not in f]
if late:
    log(f"{len(late)} events never acked")
log(f"done, {len(violations)} violations")
sys.exit(1 if violations or late else 0)
