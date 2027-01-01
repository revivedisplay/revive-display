#!/usr/bin/env python3
# A recorder between a client and a server on loopback, for the offline TLS test (reviveos/test-tls.sh):
#   tap.py LISTEN_PORT TARGET_PORT RECORD_FILE
# Every byte that passes in either direction is appended to RECORD_FILE, so the test can look at what a person on the
# network would see.
import socket, sys, threading

listen_port, target_port, record = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
lock = threading.Lock()

def pump(a, b, rec):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            with lock:
                rec.write(d); rec.flush()
            b.sendall(d)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass

def one(c, rec):
    try:
        s = socket.create_connection(("127.0.0.1", target_port))
    except OSError:
        c.close(); return
    for x in (c, s):
        x.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    threading.Thread(target=pump, args=(c, s, rec), daemon=True).start()
    threading.Thread(target=pump, args=(s, c, rec), daemon=True).start()

srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", listen_port)); srv.listen(16)
rec = open(record, "ab")
while True:
    c, _ = srv.accept()
    one(c, rec)
