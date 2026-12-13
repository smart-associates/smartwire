#!/usr/bin/env python3
"""A loopback "appliance" for the TLS and Kerberos tests of the R driver (#988).

R has no TLS server, so this helper is Python (standard library only). It
speaks the NPS login handshake, upgrades to TLS inside it as NPS does, and
answers simple queries. Each event goes to the log file, one line each, so a
test can prove what the driver sent and whether it went through TLS.

  python3 fake_tls_nps.py --log FILE [--cert PEM --key PEM] [options]

It prints "port N" on stdout when it listens.

Options:
  --mode tls        answer 'S' to security level 2 and 3, 'N' to 0 and 1 (default)
  --mode always     answer 'S' to every level (a server that requires TLS)
  --mode refuse     answer 'N' to every level (a server with no TLS)
  --mode garbage    answer 'S', then send bytes that are not TLS
  --mode sink       no protocol: read what comes, --sink-rate bytes in each
                    0.1 s (0 = read nothing), and log "sink N" at the end
  --auth N          the authentication code to offer: 0 OK (default), 3 password,
                    2 Kerberos (the helper then only logs what it receives)
  --max-tls 1.1     offer nothing above TLS 1.1
  --static-rsa      offer only AES256-SHA256 (TLS 1.2, no forward secrecy)
  --anon            no certificate: offer only anonymous suites (TLS 1.2)
  --lifetime N      end the process after N seconds (default 600)
  --login-stall N   stop the login answer in the middle of a message for N s

SQL that the helper knows:
  a text with SLOW   no answer until a cancel request comes; then 'E' and 'Z'
  a text with DELAY  the answer of one row after 0.6 s
  a text with PAUSE  two rows, a pause of 2.5 s, then 48 rows and the end
  a text with MIDPAUSE  the row message stops in the middle for 4 s
  a text with MIDCLOSE  the row message stops in the middle; then the close
  a text with MIDPARTIAL  (TLS) the row stops; 3 s later a part of a TLS record
  a text with LATE   the complete answer at once; after a cancel request,
                     one more 'E' and 'Z' (the late cancel of NPS 11.2)
  REPLAY <file>      the bytes of the file (a recorded answer), in chunks of
                     1 to 3000 bytes with short pauses, so that messages are
                     cut at every place (test/decode_batch_test.R)
  select ...         one row with the value 1
  any other text     a command tag and 'Z'
"""
import argparse
import os
import random
import socket
import ssl
import struct
import sys
import threading
import time

CANCEL_CODE = 80877102
log_lock = threading.Lock()
cancel_event = threading.Event()


def log(args, text):
    with log_lock:
        with open(args.log, "a") as fh:
            fh.write(text + "\n")


def recv_n(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def read_msg(sock):
    """One handshake message: int32 length (counts itself), then the payload."""
    (n,) = struct.unpack(">i", recv_n(sock, 4))
    return recv_n(sock, n - 4)


def frame(kind, body=b""):
    return kind + b"\x00\x00\x00\x00" + struct.pack(">i", len(body)) + body


def row_answer():
    desc = struct.pack(">h", 1) + b"A\x00" + struct.pack(">ihib", 23, 4, -1, 0)
    row = b"\x80" + struct.pack(">i", 5) + b"1"
    return frame(b"T", desc) + frame(b"D", row) + frame(b"C", b"SELECT 1\x00") + frame(b"Z")


def tls_context(args):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    if args.anon:
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("aNULL:@SECLEVEL=0")
        return ctx
    ctx.load_cert_chain(args.cert, args.key)
    if args.max_tls == "1.1":
        ctx.set_ciphers("ALL:@SECLEVEL=0")
        ctx.minimum_version = ssl.TLSVersion.TLSv1
        ctx.maximum_version = ssl.TLSVersion.TLSv1_1
    if args.static_rsa:
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_ciphers("AES256-SHA256")
    return ctx


def sink(args, sock):
    """Read slowly (or not at all) until the peer closes."""
    total = 0
    try:
        if args.sink_rate <= 0:
            time.sleep(8)                               # take no data
        while True:
            chunk = sock.recv(max(args.sink_rate, 65536) if args.sink_rate <= 0 else args.sink_rate)
            if not chunk:
                break
            total += len(chunk)
            if args.sink_rate > 0:
                time.sleep(0.1)
    except OSError:
        pass
    finally:
        log(args, "sink %d" % total)
        sock.close()


def session(args, sock):
    how = "plain"
    if args.mode == "sink":
        return sink(args, sock)
    try:
        first = recv_n(sock, 8)
        n, code = struct.unpack(">ii", first)
        if n == 16 and code == CANCEL_CODE:
            pid, key = struct.unpack(">ii", recv_n(sock, 8))
            log(args, "cancel %d %d" % (pid, key))
            cancel_event.set()
            return
        log(args, "connect")
        recv_n(sock, n - 8)                             # the rest of CLIENT_BEGIN
        sock.sendall(b"N")
        read_msg(sock)                                  # database
        sock.sendall(b"N")
        (level,) = struct.unpack(">i", read_msg(sock)[2:6])
        log(args, "level %d" % level)
        want_tls = args.mode in ("always", "garbage") or (args.mode == "tls" and level >= 2)
        if not want_tls:
            sock.sendall(b"N")
        else:
            sock.sendall(b"S")
            read_msg(sock)                              # SSL_CONNECT
            if args.mode == "garbage":
                sock.sendall(b"E\x00\x00\x00\x00this is not TLS\n" * 4)
                return
            try:
                sock = tls_context(args).wrap_socket(sock, server_side=True)
            except (ssl.SSLError, OSError) as e:
                log(args, "tls-failed %s" % type(e).__name__)
                return
            how = "tls"
            log(args, "tls %s" % sock.version())
            sock.sendall(b"N")                          # the answer to SSL_CONNECT
        user = read_msg(sock)[2:].rstrip(b"\x00").decode()
        log(args, "user %s %s" % (how, user))
        sock.sendall(b"N")
        for _ in range(3):                              # PROTOCOL, REMOTE_PID, CLIENT_TYPE
            read_msg(sock)
            sock.sendall(b"N")
        read_msg(sock)                                  # CLIENT_DONE: no answer
        sock.sendall(b"R" + struct.pack(">i", args.auth))
        if args.auth == 3:
            log(args, "password %s %s" % (how, read_msg(sock).rstrip(b"\x00").decode()))
        elif args.auth != 0:
            sock.settimeout(1.0)
            try:
                data = sock.recv(4096)
            except socket.timeout:
                data = b""
            log(args, "after-auth-code %d bytes" % len(data))
            return
        if args.login_stall:
            # The login answer stops in the middle of the 'K' message.
            sock.sendall(b"R" + struct.pack(">i", 0) + b"K\x00\x00")
            log(args, "login-stall")
            time.sleep(args.login_stall)
            return
        sock.sendall(b"R" + struct.pack(">i", 0) +
                     b"K" + b"\x00" * 8 + struct.pack(">ii", 4711, -12345) +
                     b"Z" + b"\x00" * 8)
        while True:
            head = sock.recv(1)
            if not head:
                log(args, "eof")
                return
            recv_n(sock, 4)
            sql = b""
            while not sql.endswith(b"\x00"):
                sql += recv_n(sock, 1)
            sql = sql[:-1].decode()
            log(args, "query %s %s" % (how, sql))
            if "SLOW" in sql:
                cancel_event.clear()
                if cancel_event.wait(20):
                    sock.sendall(frame(b"E", b"ERROR:  Query was cancelled.\n\x00") + frame(b"Z"))
                else:
                    sock.sendall(row_answer())
            elif "MIDPARTIAL" in sql and how == "tls":
                # The row message stops after 5 of its bytes. After 3 s the
                # server writes the first 3 bytes of a TLS record header under
                # the TLS layer: the socket becomes readable, but TLS gives no
                # byte. The record never completes; the server closes after a
                # cancel or 6 s.
                whole = row_answer()
                sock.sendall(whole[:whole.index(b"D\x00\x00\x00\x00") + 5])
                cancel_event.clear()
                time.sleep(3)
                os.write(sock.fileno(), b"\x17\x03\x03")
                log(args, "mid-partial")
                cancel_event.wait(6)
                log(args, "mid-partial-end")
                return
            elif "MIDPAUSE" in sql:
                # The row message stops after 5 of its bytes, for 4 s.
                whole = row_answer()
                cut = whole.index(b"D\x00\x00\x00\x00") + 5
                sock.sendall(whole[:cut])
                log(args, "mid-pause")
                time.sleep(4)
                sock.sendall(whole[cut:])
                log(args, "mid-pause-end")
            elif "MIDCLOSE" in sql:
                # The row message stops after 5 of its bytes; then the server
                # closes the connection.
                whole = row_answer()
                sock.sendall(whole[:whole.index(b"D\x00\x00\x00\x00") + 5])
                time.sleep(0.3)
                log(args, "mid-close")
                return
            elif "DELAY" in sql:
                time.sleep(0.6)
                sock.sendall(row_answer())
            elif "PAUSE" in sql:
                # Two rows, a pause of 2.5 s, then the rest of the answer.
                whole = row_answer()
                desc_end = whole.index(b"D\x00\x00\x00\x00")
                row_end = whole.index(b"C\x00\x00\x00\x00")
                row = whole[desc_end:row_end]
                sock.sendall(whole[:desc_end] + row * 2)
                time.sleep(2.5)
                sock.sendall(row * 48 + frame(b"C", b"SELECT 50\x00") + frame(b"Z"))
            elif "LATE" in sql:
                cancel_event.clear()
                sock.sendall(row_answer())
                log(args, "sent")
                if cancel_event.wait(3):
                    sock.sendall(frame(b"E", b"ERROR:  Query was cancelled.\n\x00") + frame(b"Z"))
                    log(args, "late-error-sent")
            elif sql.startswith("REPLAY "):
                with open(sql.split(" ", 1)[1], "rb") as fh:
                    data = fh.read()
                rnd = random.Random(len(data))
                at = 0
                while at < len(data):
                    n = rnd.randint(1, 3000)
                    sock.sendall(data[at:at + n])
                    at += n
                    if rnd.random() < 0.02:
                        time.sleep(0.01)
                log(args, "replayed %d" % len(data))
            elif sql.lower().startswith("select"):
                sock.sendall(row_answer())
            else:
                tag = sql.split()[0].upper().encode() if sql.split() else b"OK"
                sock.sendall(frame(b"C", tag + b"\x00") + frame(b"Z"))
    except (EOFError, OSError, ssl.SSLError) as e:
        log(args, "closed %s %s" % (how, type(e).__name__))
    finally:
        try:
            sock.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--cert")
    ap.add_argument("--key")
    ap.add_argument("--mode", default="tls", choices=["tls", "always", "refuse", "garbage", "sink"])
    ap.add_argument("--auth", type=int, default=0)
    ap.add_argument("--max-tls", default=None)
    ap.add_argument("--static-rsa", action="store_true")
    ap.add_argument("--anon", action="store_true")
    ap.add_argument("--sink-rate", type=int, default=0)
    ap.add_argument("--lifetime", type=float, default=600.0)
    ap.add_argument("--login-stall", type=float, default=0.0)
    args = ap.parse_args()
    if args.mode in ("tls", "always"):
        tls_context(args)                               # a bad setup stops here, loudly
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    # A test that stops early must not leave this process behind.
    killer = threading.Timer(args.lifetime, lambda: os._exit(0))
    killer.daemon = True
    killer.start()
    print("port %d" % srv.getsockname()[1], flush=True)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=session, args=(args, conn), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
