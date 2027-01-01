#!/usr/bin/env python3
# A stand-in for revive-display-rx / revive-input / revive-control in the offline TLS test (reviveos/test-tls.sh).
# Default: serves one connection on stdin/stdout, as a service behind revive-tls does. With --listen PORT it serves plain
# TCP connections itself (the "old iMac": no TLS port, only the plain one; also the baseline of the latency test).
# It speaks first, like revive-control does, and then answers one command per line:
#   env              "env REMOTE_ADDR=<addr> REVIVE_TLS=<1|-> LINES=<n>"
#   echo <text>      "echo <text>"
#   frame <n>        then n raw bytes: answers "ack <n>" once all of them are in (a picture frame)
#   big <n>          answers n bytes of 0x5a, then "\n"
#   pingmode         from now on every chunk that arrives is sent straight back (latency test)
#   quit             ends
# FAKE_START_LOG=<file>: one line is appended each time a service starts (proves a refused handshake started nothing).
import os, sys, socket, threading

def start_log(tag):
    f = os.environ.get("FAKE_START_LOG")
    if f:
        with open(f, "a") as h:
            h.write("%s REMOTE_ADDR=%s\n" % (tag, os.environ.get("REMOTE_ADDR", "-")))

def serve(read, write, addr, tls):
    write(b"hello fake-service %s\n" % (b"tls" if tls else b"plain"))
    buf = b""
    lines = 0
    while True:
        while b"\n" not in buf:
            d = read(65536)
            if not d:
                return
            buf += d
        line, buf = buf.split(b"\n", 1)
        lines += 1
        cmd, _, arg = line.decode("utf-8", "replace").partition(" ")
        if cmd == "env":
            write(("env REMOTE_ADDR=%s REVIVE_TLS=%s LINES=%d\n" % (addr, "1" if tls else "-", lines)).encode())
        elif cmd == "echo":
            write(("echo %s\n" % arg).encode())
        elif cmd == "frame":
            n = int(arg); left = n
            take = min(len(buf), left); buf = buf[take:]; left -= take
            while left > 0:                      # counted, not collected: a frame may be 200 MB
                d = read(min(left, 1 << 20))
                if not d:
                    return
                left -= len(d)
            write(("ack %d\n" % n).encode())
        elif cmd == "big":
            n = int(arg)
            blk = b"\x5a" * 65536
            while n > 0:
                m = min(n, len(blk)); write(blk[:m]); n -= m
            write(b"\n")
        elif cmd == "pingmode":
            write(b"pingmode ok\n")
            if buf:
                write(buf); buf = b""
            while True:
                d = read(65536)
                if not d:
                    return
                write(d)
        elif cmd == "quit":
            return

def stdio():
    start_log("tls" if os.environ.get("REVIVE_TLS") == "1" else "plain-stdio")
    def write(b):
        while b:
            n = os.write(1, b); b = b[n:]
    serve(lambda n: os.read(0, n), write, os.environ.get("REMOTE_ADDR", "-"), os.environ.get("REVIVE_TLS") == "1")

def listen(port):
    srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port)); srv.listen(16)
    sys.stderr.write("fake-service listening on 127.0.0.1:%d\n" % srv.getsockname()[1]); sys.stderr.flush()
    def one(c, a):
        start_log("plain-listen")
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        try:
            serve(lambda n: c.recv(n), c.sendall, a[0], False)
        except OSError:
            pass
        finally:
            c.close()
    while True:
        c, a = srv.accept()
        threading.Thread(target=one, args=(c, a), daemon=True).start()

if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--listen":
        listen(int(sys.argv[2]))
    else:
        stdio()
