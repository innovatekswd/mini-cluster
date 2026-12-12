#!/usr/bin/env python3
"""Smoke test of an installed MiniCluster on macOS, stdlib only.

Checks what the macOS port changed: host CPU and per-process stats (gopsutil v4
through purego), the virtualization widget's sysctl backend, and a terminal
session (zsh under launchd), end to end through the HTTP and WebSocket API.

Usage: macos_smoke.py [port]
"""
import base64
import json
import os
import re
import socket
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 2016
BASE = f"http://127.0.0.1:{PORT}/api"
failures = []


def check(ok, what, detail=""):
    print(("  ok   " if ok else "  FAIL ") + what + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(what)


def call(path, body=None, token=None, method=None, timeout=60):
    headers = {"content-type": "application/json"}
    if token:
        headers["authorization"] = "Bearer " + token
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, headers=headers,
                                 method=method or ("POST" if body is not None else "GET"))
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        return json.loads(raw) if raw else None


def first_list(obj):
    if isinstance(obj, list):
        return obj
    if isinstance(obj, dict):
        for v in obj.values():
            if isinstance(v, list):
                return v
    return []


# ── Minimal WebSocket client (RFC 6455, text frames, client masking) ─────────
class WS:
    def __init__(self, path):
        self.sock = socket.create_connection(("127.0.0.1", PORT), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\n"
                           f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(1)
            if not chunk:
                raise RuntimeError("websocket handshake: connection closed")
            head += chunk
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise RuntimeError("websocket handshake failed: " + head.decode(errors="replace"))
        self.buf = b""

    def send(self, obj):
        payload = json.dumps(obj).encode()
        header = bytearray([0x81])
        n = len(payload)
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header += struct.pack(">H", n)
        else:
            header.append(0x80 | 127)
            header += struct.pack(">Q", n)
        mask = os.urandom(4)
        header += mask
        self.sock.sendall(bytes(header) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def recv(self, timeout):
        """Next text message as JSON, or None on timeout or close."""
        self.sock.settimeout(timeout)
        try:
            message = b""
            while True:
                b1, b2 = self._read(2)
                n = b2 & 0x7F
                if n == 126:
                    n = struct.unpack(">H", self._read(2))[0]
                elif n == 127:
                    n = struct.unpack(">Q", self._read(8))[0]
                data = self._read(n)
                opcode = b1 & 0x0F
                if opcode == 0x8:
                    return None
                if opcode in (0x9, 0xA):
                    continue  # ping/pong: the server pings; ignoring is fine here
                message += data
                if b1 & 0x80:
                    return json.loads(message)
        except (socket.timeout, EOFError):
            return None


def drain(ws, seconds):
    out, end = "", time.time() + seconds
    while time.time() < end:
        m = ws.recv(max(0.1, end - time.time()))
        if m is None:
            break
        if m.get("type") == "output":
            out += m.get("data", "")
    return out


def main():
    print(f"MiniCluster smoke test on port {PORT}")

    # ── Login ────────────────────────────────────────────────────────────────
    login = call("/auth/login", {"username": "admin", "password": "admin"})
    token = (login or {}).get("accessToken") or (login or {}).get("token")
    check(bool(token), "login as admin")
    if not token:
        return
    # A fresh install makes admin change the default password before anything
    # else is allowed (403 "password change required").
    new_pw = "Smoke-" + base64.b16encode(os.urandom(6)).decode()
    try:
        call("/auth/change-password", {"currentPassword": "admin", "newPassword": new_pw}, token=token)
        login = call("/auth/login", {"username": "admin", "password": new_pw})
        token = login.get("accessToken") or login.get("token")
        check(bool(token), "default password changed and logged in again")
    except urllib.error.HTTPError as e:
        print(f"       (password change skipped: HTTP {e.code})")

    # ── Host metrics: these were empty on macOS with gopsutil v3 and no cgo ──
    snap, deadline = {}, time.time() + 60
    while time.time() < deadline:
        snap = call("/metrics/system", token=token) or {}
        if snap.get("cpuUsagePercent", 0) > 0 and snap.get("totalPhysicalMemory", 0) > 0:
            break
        time.sleep(3)
    check(snap.get("cpuUsagePercent", 0) > 0, "host CPU usage is measured", f"{snap.get('cpuUsagePercent')}%")
    check(snap.get("totalPhysicalMemory", 0) > 0, "host memory is measured",
          f"{snap.get('totalPhysicalMemory', 0) >> 20} MB, {snap.get('memoryUsagePercent', 0):.0f}% used")

    procs, deadline = [], time.time() + 60
    while time.time() < deadline:
        procs = first_list(call("/metrics/processes", token=token))
        if len(procs) > 20:
            break
        time.sleep(3)
    check(len(procs) > 20, "process list is populated", f"{len(procs)} processes")
    ours = [p for p in procs if "minicluster-api" in str(p.get("processName", "")) + str(p.get("exePath", ""))]
    if ours:
        p = ours[0]
        mem = p.get("workingSetMemory") or 0
        check(mem > 0, "per-process memory for minicluster-api", f"{mem >> 20} MB, {p.get('threadCount')} threads")
        check(str(p.get("username", "")) == "root", "minicluster-api runs as root (launchd daemon)", p.get("username"))
    else:
        check(False, "minicluster-api appears in the process list")

    # ── Virtualization (GitHub's Mac runners are VMs) ────────────────────────
    v = call("/system/virtualization", token=token) or {}
    ident, specs = v.get("identity", {}), v.get("specs", {})
    print("       identity:", json.dumps(ident))
    print("       specs:   ", json.dumps(specs))
    check(ident.get("source") == "sysctl", "virtualization identity read via sysctl")
    check(bool(ident.get("model")), "hardware model reported", ident.get("model"))
    check(specs.get("logicalCpus", 0) > 0 and specs.get("visibleMemory", 0) > 0, "CPU and memory specs reported")
    check(bool(ident.get("isVirtual")), "runner detected as a virtual machine", ident.get("hypervisor") or "unknown hypervisor")

    sc = call("/system/virtualization/spec-check", {}, token=token, timeout=120) or {}
    print("       spec check:", json.dumps({k: sc.get(k) for k in ("threads", "effectiveCpus", "efficiencyPercent", "fairnessPercent")}))
    check((sc.get("effectiveCpus") or 0) > 0, "spec check measures delivered CPUs",
          f"{sc.get('effectiveCpus')} of {sc.get('threads')}")

    # ── Terminal: a zsh PTY under launchd, round trip, clean exit ─────────────
    s = call("/terminal/sessions", {"cols": 100, "rows": 30}, token=token)
    sid, pid = s.get("sessionId"), s.get("pid")
    shell = ((call(f"/terminal/sessions/{sid}", token=token) or {}).get("session") or {}).get("shell")
    check(bool(sid), "terminal session created", f"shell={shell} pid={pid}")
    check(str(shell).endswith("zsh"), "terminal shell is zsh", shell)
    ws = WS(f"/api/terminal/sessions/{sid}/attach?access_token={token}")
    drain(ws, 3)
    ws.send({"type": "input", "data": "echo MARK-$((6*7)); uname -s; tput cols\r"})
    out = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07", "", drain(ws, 4))
    check("MARK-42" in out, "terminal runs commands", "MARK-42 echoed" if "MARK-42" in out else out[-200:])
    check("Darwin" in out, "terminal is on macOS")
    ws.send({"type": "resize", "cols": 77, "rows": 20})
    drain(ws, 1)
    ws.send({"type": "input", "data": "tput cols\r"})
    out = drain(ws, 3)
    check("77" in out, "terminal resize reaches the PTY")
    ws.send({"type": "input", "data": "exit\r"})
    drain(ws, 3)
    final = (call(f"/terminal/sessions/{sid}", token=token) or {}).get("session") or {}
    check(final.get("status") == "exited", "shell exit ends the session",
          f"status={final.get('status')} exit={final.get('exitCode')}")
    if pid:
        alive = subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0
        check(not alive, "PTY child process is gone", f"pid {pid}")


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as e:
        failures.append(f"HTTP {e.code} {e.url}: {e.read()[:300]!r}")
        print("  FAIL", failures[-1])
    except Exception as e:  # noqa: BLE001 - report anything as a failure
        failures.append(repr(e))
        print("  FAIL", failures[-1])
    print()
    if failures:
        print(f"{len(failures)} check(s) failed:")
        for f in failures:
            print("  -", f)
        sys.exit(1)
    print("all checks passed")
