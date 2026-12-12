#!/usr/bin/env python3
"""A fake smartwire-gss-helper for the offline test of #1072.

It speaks the frame protocol of c_src/smartwire_gss_helper.c (a 4-byte
big-endian length, then the body) and uses no Kerberos library. The mode
comes from the environment variable FAKE_GSS_MODE:
  ok        'I' gives an AP-REQ (0x6e + the host), 'R' with the AP-REP
            0x6f "good" gives 'O', any other AP-REP gives 'E'
  noticket  'I' gives 'E'
  garbage   'I' gives a token that is not an AP-REQ
  die       'I' is as ok; the program exits when 'R' comes
  maybe     'R' gives an answer that is not 'O' and not 'E'
Each request is also written, one line, to the file FAKE_GSS_LOG.
"""
import os
import struct
import sys


def read_frame():
    head = sys.stdin.buffer.read(4)
    if len(head) < 4:
        return None
    (n,) = struct.unpack(">I", head)
    return sys.stdin.buffer.read(n)


def send(body):
    sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
    sys.stdout.buffer.flush()


def main():
    mode = os.environ.get("FAKE_GSS_MODE", "ok")
    log = os.environ.get("FAKE_GSS_LOG")
    while True:
        body = read_frame()
        if body is None:
            return 0
        if log:
            with open(log, "a") as handle:
                handle.write(body[:1].decode("latin1") + " " + body[1:].hex() + "\n")
        if body[:1] == b"I":
            if mode == "noticket":
                send(b"Eno Kerberos ticket: run kinit and try again")
            elif mode == "garbage":
                send(b"T\x00\x01\x02")
            else:
                send(b"T\x6e" + body[1:])
        elif body[:1] == b"R":
            if mode == "die":
                return 3
            if mode == "maybe":
                send(b"?")
            elif body[1:] == b"\x6fgood":
                send(b"O")
            else:
                send(b"Ethe AP-REP of the server failed the mutual authentication check")
        else:
            send(b"Eunknown request")


if __name__ == "__main__":
    sys.exit(main())
