# smartwire-python 1.17.6+smart.9 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Release `smartwire-python 1.17.6+smart.9`, which stops the CPU loop on a closed connection (issue #9) and announces a client type that NPS 7 can abort (issue #10).

**Architecture:** Two small changes in `driver-src/smartwire`. A wrapper class `_ExactFile` around the socket file makes each short read raise `ConnectionClosedError`, in the handshake and after it. The handshake announces client type ODBC (2), the universal client type of this driver programme, and the driver rewrites each `REMOTESOURCE` value to `odbc`. The release adds the first automated tests of this driver.

**Tech Stack:** Python 3.11, `setuptools` 77 or later (it adds `LICENSE` to the wheel), `wheel`, `scramp`, `looseversion`. Tests are plain scripts, as in `smartwire-python-async/test`.

**Spec:** Issues #9 and #10 of this repository, with their comments. `smartwire-drivers/README.md`, section "The settings (programme rules)". `smartwire-drivers/smartwire-drivers-program/PROTOCOL.md`, section "CLIENT_TYPE (opcode 8)".

## Global Constraints

- All paths are relative to the repository root. `PY` means `smartwire-drivers/smartwire-python`.
- Run each command block with `bash`, from the repository root, and start it with this line: `export PATH=/tmp/sw-py-venv/bin:$PATH`. The login shell on the build machine is zsh and has no `python` command. Check one time: `python -c 'import sys; print(sys.prefix)'` must print `/tmp/sw-py-venv`.
- Work on `main`. Commit after each task. Do not push before Task 5 Step 5.
- Do not write a lab host name, a lab address, a realm or a password in a tracked file. `packaging/tests/test_no_internal_identifiers_in_repo.py` fails the build. Hosts and credentials come from the environment.
- Do NOT copy a file from the `nzpy` copy that `nz_controller` vendors. That copy does not have the September 2026 security fixes of this repository (parameter binding, NUL byte, `bytes` parameters, TLS at level 3, `numeric.py`). Apply only the changes that this plan lists.
- Keep the 3-line Apache-2.0 §4(b) header at the top of `core.py` and `handshake.py` unchanged.
- The distribution name is `smartwire-python`. The import name is `smartwire`. The environment variable `NZPY_CLIENT_TYPE` keeps its existing name (Decision 2).
- Programme rule 2: the release is not complete before a live test passes on one NPS 7.2 appliance and one NPS 11.2 system.
- Each edit script stops with an `AssertionError` when an old text is not present the stated number of times. If that occurs, stop and report it. Do not edit by hand to continue.
- If you do not have the lab hosts or the lab login for a live step, STOP and ask Huw. Do not mark a live step as done from an offline result.

## Decisions (made by Huw on 2026-10-07)

1. **The default changes for each user of the driver: approved.** A session shows as `sql-odbc`, not `unknown` (NPS 7) or `sql-python` (NPS 11).
2. **No new switch.** The only switch is `NZPY_CLIENT_TYPE=python` (or `13`), which the NZC build of this change introduced on 2026-10-06. Checked on 2026-10-07: no smartwire driver has a client type switch of any other kind (environment variable, connection option or DSN key), and the sibling `smartwire-sqlalchemy` fork also keeps its upstream variable names (`NZALCHEMY_LOG_LEVEL`). Code can set `smartwire.handshake.ANNOUNCED_CLIENT_TYPE` before it connects, which is the same convention as `core.REMOTESOURCE_AUTOADAPT`.
3. **Scope: approved.** This release does not change `smartwire-go` (it announces type 12), NZC, FeatureFactory or `pg_smf`. Task 5 files the follow-up issues.

Two design points that follow from the code, for information:

- A closed connection raises the existing `ConnectionClosedError` (a subclass of `InterfaceError`). A connect to a server that closes at once now raises `ConnectionClosedError`, where it raised `ProgrammingError("Error in handshake")`.
- The version is `1.17.6+smart.9`. NZC uses the labels `smart.7` and `smart.8` for different builds of its vendored `nzpy`. `smart.9` is above both.

## Evidence from 2026-10-07 (prototype of this plan's edits, not yet in the repository)

The server matrix for an unload, with `REMOTESOURCE_AUTOADAPT = False`, on the lab NPS 7.2.1.11 and NPS 11.2.1.10 systems:

| Session type | Server | `'odbc'` or `ODBC` | `'python'` | `PYTHON` (no quotes) | `'jdbc'` or `JDBC` |
|---|---|---|---|---|---|
| ODBC (2) | NPS 7.2 | accepted | refused: invalid value | refused: syntax error | refused |
| ODBC (2) | NPS 11.2 | accepted | refused | refused | refused |
| PYTHON (13) | NPS 7.2 | accepted | refused: invalid value | refused: syntax error | accepted |
| PYTHON (13) | NPS 11.2 | refused | accepted | accepted | refused |

So an ODBC session must send `odbc`, with quotes or with no quotes, on both generations. The rewrite must also cover the value with no quotes.

The live test of Task 3, run from the prototype source in the default mode:

```text
[<NPS7>] NPS Release 7.2.1.11-P2 [Build 7] (major 7), driver 1.17.6+smart.8 from <proto>/test/../driver-src/smartwire, announces type 2
[<NPS7>] [OK]   session_type: session 19399 type=sql-odbc
[<NPS7>] [OK]   parameters: parameterised SELECT round trip
[<NPS7>] [OK]   abort: DROP SESSION 19401 ok; victim raised ConnectionClosedError in 0.00s
[<NPS7>] [OK]   exttab: unload (quoted and unquoted option) + load, 2 rows each way
[<NPS11>] NPS Release 11.2.1.10 [Build 300] (major 11), driver 1.17.6+smart.8 from <proto>/test/../driver-src/smartwire, announces type 2
[<NPS11>] [OK]   session_type: session 1193790 type=sql-odbc
[<NPS11>] [OK]   parameters: parameterised SELECT round trip
[<NPS11>] [OK]   abort: DROP SESSION 1193791 ok; victim raised ConnectionClosedError in 0.00s
[<NPS11>] [OK]   exttab: unload (quoted and unquoted option) + load, 2 rows each way
live_e2e: PASS on both generations
```

The same test with `NZPY_CLIENT_TYPE=python`. On NPS 7 the server refuses the `DROP SESSION`, which is the defect of issue #10:

```text
[<NPS7>] NPS Release 7.2.1.11-P2 [Build 7] (major 7), driver 1.17.6+smart.8 from <proto>/test/../driver-src/smartwire, announces type 13
[<NPS7>] [OK]   session_type: session 19407 type=unknown
[<NPS7>] [OK]   parameters: parameterised SELECT round trip
[<NPS7>] [OK]   abort: type 13 session 19408: server refused DROP SESSION with 'invalid client type', as issue #10 states
[<NPS7>] [OK]   exttab: unload (quoted and unquoted option) + load, 2 rows each way
[<NPS11>] NPS Release 11.2.1.10 [Build 300] (major 11), driver 1.17.6+smart.8 from <proto>/test/../driver-src/smartwire, announces type 13
[<NPS11>] [OK]   session_type: session 1193797 type=sql-python
[<NPS11>] [OK]   parameters: parameterised SELECT round trip
[<NPS11>] [OK]   abort: DROP SESSION 1193798 ok; victim raised ConnectionClosedError in 0.00s
[<NPS11>] [OK]   exttab: unload (quoted and unquoted option) + load, 2 rows each way
live_e2e: PASS on both generations
```

## Behaviour changes to put in the change log

- A session of this driver has the client type ODBC. Monitoring that filters sessions by type `python` or `unknown` must change.
- With the default (ODBC) the driver rewrites the `REMOTESOURCE` value `python`, `odbc` or `jdbc` to `odbc` on each NPS generation, with no version probe. The rewrite now also covers a value with no quotes.
- With `smartwire.core.REMOTESOURCE_AUTOADAPT = False` the driver sends the value unchanged. An ODBC session then needs `odbc` in the SQL on both generations.
- A closed connection raises `ConnectionClosedError` at once. It no longer loops, and it no longer raises `struct.error` on a partial frame. A connect to a server that closes at once raises `ConnectionClosedError`, not `ProgrammingError`.
- A login that the server refuses after authentication raises `ProgrammingError("Error in handshake: <reason from the server>")`.
- An unknown value of `NZPY_CLIENT_TYPE` gives a `RuntimeWarning`, and the driver announces ODBC.

## Review Focus

1. A connection that closes AFTER a complete handshake, which is issue #9 itself. Test: `test_closed_after_a_complete_handshake` (a fake server; stock code spins there).
2. A TLS connection: the handshake builds a second socket file after the TLS upgrade. Test: `test_every_socket_file_is_wrapped` (source level only; see "Not covered").
3. A read of 0 bytes on an open connection must return `b""`. Test: `test_zero_length_read_is_not_an_error`.
4. `REMOTESOURCE` with no quotes, and `REMOTESOURCE 'python'`, from an ODBC session on NPS 11. Tests: `test_unquoted_remotesource_is_rewritten_for_an_odbc_session` and step `exttab` of the live test.
5. A user who sets the switch back to type 13, or sets a wrong value. Tests: `test_switch_values`, `test_unknown_switch_value_warns_and_announces_odbc`, `test_the_wire_follows_the_switch`, and the live run with `NZPY_CLIENT_TYPE=python`.

## Not covered by this plan (stated in the release notes)

- Kerberos login with the new client type. `PROTOCOL.md` records that types 2 and 13 take the same authentication path. This plan has no Kerberos test.
- A live test over TLS. The wrapper at the TLS site has a source-level test only.
- A socket timeout during a read. The driver raises `TimeoutError` from the socket file, as before. `timeout=0` (a non-blocking socket) was not usable before this release and is not usable now.
- `Connection._sock` still names the plain socket file after a TLS upgrade, so `close()` does not close the TLS file. This defect is older than this release.

---

### Task 0: Prepare

**Files:**
- Commit: `docs/superpowers/plans/2026-10-07-smartwire-python-smart9.md` (this plan)

- [ ] **Step 1: Update the tree and commit this plan**

```bash
git pull --ff-only
git status --porcelain
```

Expected: exactly one line, `?? docs/superpowers/`. Then:

```bash
git add docs/superpowers/plans/2026-10-07-smartwire-python-smart9.md
git commit -m "Plan: smartwire-python 1.17.6+smart.9 (#9, #10)"
git status --porcelain
```

Expected: no output from the last command.

- [ ] **Step 2: Create the environment**

```bash
"$(pyenv prefix 3.11.6)/bin/python3.11" -m venv /tmp/sw-py-venv
/tmp/sw-py-venv/bin/pip install -q "setuptools>=77" wheel scramp looseversion -r packaging/requirements-dev.txt
export PATH=/tmp/sw-py-venv/bin:$PATH
python -c 'import sys, setuptools, scramp, looseversion, jinja2, yaml; print(sys.prefix, setuptools.__version__)'
```

Expected: `/tmp/sw-py-venv` and a version of 77 or later. If `pyenv prefix 3.11.6` fails, create the environment with `uv venv --seed --python 3.11 /tmp/sw-py-venv`.

- [ ] **Step 3: Record the baseline defect**

```bash
export PATH=/tmp/sw-py-venv/bin:$PATH
cd smartwire-drivers/smartwire-python && python - <<'EOF'
import socket, sys
sys.path.insert(0, "driver-src")
from smartwire import core
a, b = socket.socketpair(); b.close()
f = a.makefile(mode="rwb")
print("short read returns:", f.read(1), "| _ExactFile present:", hasattr(core, "_ExactFile"))
EOF
```

Expected: `short read returns: b'' | _ExactFile present: False`

---

### Task 1: Stop the loop on a closed connection (issue #9)

**Files:**
- Create: `PY/test/closed_connection_test.py`
- Create: `PY/test/handshake_server_test.py`
- Modify: `PY/driver-src/smartwire/core.py` (new class before `class DatabaseError`, and the `makefile` line in `Connection.__init__`)
- Modify: `PY/driver-src/smartwire/handshake.py` (the `makefile` line after `wrap_socket`)

**Interfaces:**
- Produces: `smartwire.core._ExactFile(raw)`, with `read(n=-1)` and pass-through for each other attribute. `read` raises `ConnectionClosedError` when `n > 0` and the result is shorter than `n`.
- `Connection._read`, `._write` and `._flush` keep their names. They are now bound methods of an `_ExactFile` object.
- `handshake_server_test.py` has 3 tests. 2 of them need Task 2 and fail at the end of Task 1. That is expected, and Task 1 Step 4 states it.

- [ ] **Step 1: Write the tests**

Create `PY/test/closed_connection_test.py`:

```python
"""Offline: a closed connection must raise at once, never spin (issue #9).

Runs the REAL response loops of the driver on a local socket pair. No
appliance is necessary. Run: python3 test/closed_connection_test.py
"""
import logging
import os
import socket
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire import core, handshake  # noqa: E402

READ_LIMIT = 200


class Spin(Exception):
    pass


def _file_on_closed_peer(prefix=b""):
    """The driver's own socket file, whose peer sent `prefix` and closed."""
    ours, theirs = socket.socketpair()
    if prefix:
        theirs.sendall(prefix)
    theirs.close()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    reads = {"n": 0}
    exact_read = f.read

    def counted(n=-1):
        reads["n"] += 1
        if reads["n"] > READ_LIMIT:
            raise Spin("%d reads: the loop spins" % reads["n"])
        return exact_read(n)

    return counted, reads


def _connection(read):
    conn = object.__new__(core.Connection)
    conn._read = read
    # Connection.__del__ calls close(), which uses these.
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn._write = conn._flush = lambda *a: None
    conn.log = logging.getLogger("closed-connection-test")
    conn.error = None
    return conn


def _expect_closed(label, fn, reads, max_reads):
    try:
        fn()
    except core.ConnectionClosedError as exc:
        assert reads["n"] <= max_reads, (label, reads["n"])
        assert isinstance(exc, core.InterfaceError), label
        print("ok   %-46s %d read(s): %s" % (label, reads["n"], exc))
        return
    except Spin as exc:
        raise AssertionError("%s: %s" % (label, exc))
    raise AssertionError("%s: no ConnectionClosedError" % label)


def test_result_loop_on_closed_socket():
    read, reads = _file_on_closed_peer()
    conn = _connection(read)
    _expect_closed("connNextResultSet, closed socket",
                   lambda: conn.connNextResultSet(mock.MagicMock()), reads, 1)


def test_result_loop_on_partial_frame():
    # 'C' + 4 bytes + only 2 of the 4 length bytes, then close.
    read, reads = _file_on_closed_peer(b"C" + b"\x00" * 4 + b"\x00\x00")
    conn = _connection(read)
    _expect_closed("connNextResultSet, partial frame",
                   lambda: conn.connNextResultSet(mock.MagicMock()), reads, 3)


def test_handle_messages_on_closed_socket():
    read, reads = _file_on_closed_peer()
    conn = _connection(read)
    _expect_closed("handle_messages, closed socket",
                   lambda: conn.handle_messages(mock.MagicMock()), reads, 1)


def test_handshake_completion_on_closed_socket():
    read, reads = _file_on_closed_peer()
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("closed-connection-test")
    _expect_closed("conn_connection_complete, closed socket",
                   lambda: hs.conn_connection_complete(read), reads, 1)


def test_complete_response_still_returns():
    # 'Z' (READY_FOR_QUERY) + 4 bytes: a normal end of a result set.
    ours, theirs = socket.socketpair()
    theirs.sendall(b"Z" + b"\x00" * 4)
    f = core._ExactFile(ours.makefile(mode="rwb"))
    conn = _connection(f.read)
    assert conn.connNextResultSet(mock.MagicMock()) is True
    theirs.close()
    print("ok   complete response returns True")


def test_zero_length_read_is_not_an_error():
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    assert f.read(0) == b""
    theirs.close()
    ours.close()
    print("ok   read(0) returns b'' on an open connection")


def test_write_and_flush_pass_through():
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    f.write(b"ping")
    f.flush()
    assert theirs.recv(4) == b"ping"
    f.close()
    theirs.close()
    ours.close()
    print("ok   write, flush and close reach the socket file")


def test_wrapper_without_a_raw_file_does_not_recurse():
    import copy
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    try:
        copy.copy(f)          # copy reads attributes before _raw is set
    except RecursionError:
        raise AssertionError("_ExactFile.__getattr__ recurses on _raw")
    except Exception:
        pass                  # any other outcome is acceptable
    theirs.close()
    ours.close()
    print("ok   _ExactFile does not recurse when _raw is not set")


def test_connect_to_a_server_that_closes_at_once():
    """Wiring: the real Connection must put its socket file in _ExactFile.
    Without it the driver reports a plain 'Error in handshake'."""
    import threading
    import smartwire

    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    port = listener.getsockname()[1]

    def accept_and_close():
        # Read the first frame, then send a clean end of file. A close with
        # unread data sends a reset instead, which is a different error.
        peer, _ = listener.accept()
        peer.recv(65536)
        peer.shutdown(socket.SHUT_WR)
        peer.settimeout(5)
        try:
            while peer.recv(65536):
                pass
        except OSError:
            pass
        peer.close()

    t = threading.Thread(target=accept_and_close, daemon=True)
    t.start()
    try:
        smartwire.connect(user="u", host="127.0.0.1", port=port,
                          database="d", password="p", timeout=10)
    except core.ConnectionClosedError as exc:
        print("ok   connect() to a closing server: %s" % exc)
    else:
        raise AssertionError("connect() did not raise ConnectionClosedError")
    finally:
        t.join(5)
        listener.close()


def test_every_socket_file_is_wrapped():
    """The handshake builds a second socket file after the TLS upgrade. An
    unwrapped one brings the spin back for every TLS connection."""
    src_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "..", "driver-src", "smartwire")
    sites = 0
    for name in ("core.py", "handshake.py"):
        text = open(os.path.join(src_dir, name)).read()
        for chunk in text.split(".makefile(")[:-1]:
            sites += 1
            assert chunk.rstrip().endswith("_usock"), name
            assert "_ExactFile(" in chunk[-60:], (
                "%s: a makefile() result is not wrapped in _ExactFile" % name)
    assert sites == 2, sites
    print("ok   both makefile() sites are wrapped in _ExactFile")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("closed_connection_test: %d passed" % len(tests))
```

Create `PY/test/handshake_server_test.py`:

```python
"""Offline: a local fake server that completes, or refuses, the handshake.

These tests drive the REAL smartwire.connect() over a local TCP socket. No
appliance is necessary. Run: python3 test/handshake_server_test.py
"""
import logging
import os
import signal
import socket
import struct
import sys
import threading

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

CLIENT_DONE = 1000
CLIENT_TYPE = 8


def _fake_server(after_handshake):
    """Answer 'N' to each handshake frame, accept the login, send
    `after_handshake`, then close cleanly. Return (listener, thread, seen)."""
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    seen = {"opcodes": [], "client_type": None, "tail": b"", "phase": "start"}

    def recv_exact(peer, n):
        buf = b""
        while len(buf) < n:
            chunk = peer.recv(n - len(buf))
            if not chunk:
                raise EOFError("client closed")
            buf += chunk
        return buf

    def serve():
        peer, _ = listener.accept()
        peer.settimeout(5)
        try:
            while True:
                (length,) = struct.unpack("!i", recv_exact(peer, 4))
                payload = recv_exact(peer, length - 4)
                (opcode,) = struct.unpack("!h", payload[:2])
                seen["opcodes"].append(opcode)
                if opcode == CLIENT_TYPE:
                    (seen["client_type"],) = struct.unpack("!h", payload[2:4])
                if opcode == CLIENT_DONE:      # the client expects no answer
                    break
                peer.sendall(b"N")
            peer.sendall(b"R" + struct.pack("!i", 0))     # login accepted
            peer.sendall(after_handshake)
            seen["phase"] = "handshake-answered"
            peer.shutdown(socket.SHUT_WR)                 # clean end of file
            try:
                while True:
                    chunk = peer.recv(65536)
                    if not chunk:
                        break
                    seen["tail"] += chunk
            except OSError:
                pass
        except Exception as exc:
            seen["phase"] = "server error: %r" % (exc,)
        finally:
            peer.close()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return listener, thread, seen


def _connect(listener):
    return smartwire.connect(user="u", host="127.0.0.1",
                             port=listener.getsockname()[1], database="d",
                             password="p", timeout=10)


def test_closed_after_a_complete_handshake():
    """Issue #9 itself: the handshake completes, then the server goes away.
    The first read after the handshake must raise. Stock nzpy spins here."""
    listener, thread, seen = _fake_server(b"Z" + b"\x00" * 8)
    signal.alarm(20)          # a spin is a hang: make it a failure
    try:
        _connect(listener)
    except core.ConnectionClosedError as exc:
        thread.join(5)
        assert seen["phase"] == "handshake-answered", seen
        assert seen["tail"], "the driver sent nothing after the handshake"
        print("ok   closed after the handshake: %s" % exc)
    else:
        raise AssertionError("no ConnectionClosedError")
    finally:
        signal.alarm(0)
        listener.close()


def test_real_connect_announces_odbc():
    listener, thread, seen = _fake_server(b"Z" + b"\x00" * 8)
    signal.alarm(20)
    try:
        _connect(listener)
    except core.ConnectionClosedError:
        pass
    finally:
        signal.alarm(0)
        thread.join(5)
        listener.close()
    assert seen["client_type"] == 2, seen
    print("ok   a real connect() sends client type 2")


def test_refused_login_reason_reaches_the_caller():
    msg = b"Password authentication failed for user 'U'\x00"
    listener, thread, seen = _fake_server(
        b"E" + b"\x00" * 4 + struct.pack("!i", len(msg)) + msg)
    try:
        _connect(listener)
    except core.ProgrammingError as exc:
        assert str(exc) == ("Error in handshake: Password authentication "
                            "failed for user 'U'"), str(exc)
        print("ok   refused login: %s" % exc)
    else:
        raise AssertionError("no ProgrammingError")
    finally:
        thread.join(5)
        listener.close()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("handshake_server_test: %d passed" % len(tests))
```

- [ ] **Step 2: Run the tests and confirm that they fail**

```bash
export PATH=/tmp/sw-py-venv/bin:$PATH
cd smartwire-drivers/smartwire-python
python test/closed_connection_test.py; echo exit=$?
python test/handshake_server_test.py; echo exit=$?
```

Expected: the first run ends with `AttributeError: module 'smartwire.core' has no attribute '_ExactFile'` and `exit=1`. The second run prints nothing for 20 seconds and then ends with `exit=142` (the alarm signal). That 20-second hang is issue #9 on the unchanged driver: the read loop spins.

- [ ] **Step 3: Apply the edits**

Save this as `/tmp/sw-edit-task1.py` and run `python /tmp/sw-edit-task1.py` from the repository root:

```python
import sys
root = "smartwire-drivers/smartwire-python/driver-src"


def sub(path, old, new, count=1):
    s = open(path).read()
    assert s.count(old) == count, (path, old[:60], s.count(old))
    open(path, "w").write(s.replace(old, new))


core = root + "/smartwire/core.py"
hs = root + "/smartwire/handshake.py"
kb = root + "/smartwire/kerberos.py"

# T1S3
sub(core, '''class DatabaseError(Error):''', '''class _ExactFile(object):
    """The socket file object, with a read that never returns short.

    On a blocking socket, or a socket with a timeout, a buffered socket file
    returns fewer bytes than requested only at end of file: the server (or
    the network) closed the connection. Stock nzpy did not check. Its
    response loops read ``b""``, matched no message type and read again with
    no pause, so one closed connection held one CPU core at 100% until the
    process stopped (smartwire issue #9). Every read now raises
    ConnectionClosedError in that case, in the handshake and after it.
    """

    def __init__(self, raw):
        self._raw = raw

    def read(self, n=-1):
        data = self._raw.read(n)
        if n is not None and n > 0 and len(data) < n:
            raise ConnectionClosedError(
                "server closed the connection (wanted %d bytes, got %d)"
                % (n, len(data)))
        return data

    def __getattr__(self, name):
        if name == "_raw":
            #  Not set yet (for example during copy): do not recurse.
            raise AttributeError(name)
        return getattr(self._raw, name)


class DatabaseError(Error):''')
# T1S4
sub(core, '''            self._sock = self._usock.makefile(mode="rwb")
            if tcp_keepalive:''', '''            self._sock = _ExactFile(self._usock.makefile(mode="rwb"))
            if tcp_keepalive:''')
# T1S5
sub(hs, '''                    self._sock = self._usock.makefile(mode="rwb")''',
        '''                    self._sock = core._ExactFile(
                        self._usock.makefile(mode="rwb"))''')
print("task 1 edits applied")
```

Expected: `task 1 edits applied`. Then read `git diff --stat`. Expected: `core.py` and `handshake.py` only.

- [ ] **Step 4: Run the tests**

```bash
export PATH=/tmp/sw-py-venv/bin:$PATH
cd smartwire-drivers/smartwire-python
python test/closed_connection_test.py; echo exit=$?
python test/handshake_server_test.py; echo exit=$?
```

Expected: the first run prints 10 `ok` lines, `closed_connection_test: 10 passed` and `exit=0`. The second run prints `ok   closed after the handshake: server closed the connection (wanted 1 bytes, got 0)` with no delay, and then fails in `test_real_connect_announces_odbc` with `AssertionError` and `exit=1`. Task 2 makes that test pass.

- [ ] **Step 5: Prove that the tests detect a removed guard**

Make each change by hand, run both test files, confirm the failure, then undo the change by hand. Do not use `git checkout`: the files have uncommitted edits.

| Temporary change | Expected result |
|---|---|
| In `_ExactFile.read`, replace the `if n is not None ...` line with `if False:` | `closed_connection_test` fails, and `handshake_server_test` ends with exit 142 after 20 seconds |
| In `core.py`, remove the `_ExactFile(...)` wrapper from the `makefile` line | The same two failures |
| In `handshake.py`, remove the `core._ExactFile(...)` wrapper | `AssertionError: handshake.py: a makefile() result is not wrapped in _ExactFile` |
| In `core.py`, change `self._read = response.read` to `self._read = getattr(response, '_raw', response).read` | `closed_connection_test` passes; `handshake_server_test` ends with exit 142. Only the fake-server test covers the reads after the handshake |
| In `_ExactFile.__getattr__`, remove the 3 lines of the `_raw` check | `AssertionError: _ExactFile.__getattr__ recurses on _raw` |

After the 5 checks, run Step 4 again. Expected: the same results as in Step 4.

- [ ] **Step 6: Commit**

```bash
git add smartwire-drivers/smartwire-python/test/closed_connection_test.py smartwire-drivers/smartwire-python/test/handshake_server_test.py smartwire-drivers/smartwire-python/driver-src/smartwire/core.py smartwire-drivers/smartwire-python/driver-src/smartwire/handshake.py
git commit -m "smartwire-python: raise on a closed connection, do not spin (#9)"
```

---

### Task 2: Announce ODBC, and report the reason for a refused login (issue #10)

**Files:**
- Create: `PY/test/client_type_test.py`
- Modify: `PY/driver-src/smartwire/handshake.py`
- Modify: `PY/driver-src/smartwire/core.py`
- Modify: `PY/driver-src/smartwire/kerberos.py` (comments only)

**Interfaces:**
- Produces: `handshake.NPSCLIENT_TYPE_ODBC = 2`, `handshake._announced_client_type(env=None) -> int`, `handshake.ANNOUNCED_CLIENT_TYPE` (read one time at import), `Handshake.server_error` (str, `""` when no error).
- Changes: `core._REMOTESOURCE_RE` now has 3 groups: the keyword with its white space, the optional opening quote, the value.

- [ ] **Step 1: Write the failing test**

Create `PY/test/client_type_test.py`:

```python
"""Offline: the driver announces ODBC on the wire (issue #10).

No appliance is necessary. Run: python3 test/client_type_test.py
"""
import logging
import os
import subprocess
import sys
import types
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "driver-src")
sys.path.insert(0, SRC)
# The developer's own setting must not change what this test observes.
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402


def _frames(fn_name, hs_version):
    """Run one real handshake-info function against a peer that answers 'N'
    to every frame. Return the frames that the driver wrote."""
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("client-type-test")
    hs.guardium_clientOS = "test-os"
    hs.guardium_clientOSUser = "tester"
    hs.guardium_clientHostName = "test-host"
    hs.guardium_applName = "test-app"
    written = []
    ok = getattr(hs, fn_name)(
        lambda b: written.append(bytes(b)), lambda n: b"N", lambda: None,
        3, 0, hs_version, "tester", None)
    assert ok is True, (fn_name, ok)
    # The driver writes each frame as a length, then a payload.
    return written[1::2]


def _announced(frames):
    want = core.h_pack(handshake.HSV2_CLIENT_TYPE)
    hits = [f for f in frames if f[:2] == want]
    assert len(hits) == 1, hits
    return core.h_unpack(hits[0][2:4])[0]


def test_default_is_odbc():
    assert handshake.NPSCLIENT_TYPE_ODBC == 2
    assert handshake._announced_client_type({}) == 2
    print("ok   default announcement is ODBC (2)")


def test_switch_values():
    f = handshake._announced_client_type
    cases = [({"NZPY_CLIENT_TYPE": "python"}, 13),
             ({"NZPY_CLIENT_TYPE": " Python "}, 13),
             ({"NZPY_CLIENT_TYPE": "13"}, 13),
             ({"NZPY_CLIENT_TYPE": "odbc"}, 2),
             ({"NZPY_CLIENT_TYPE": "2"}, 2),
             ({"NZPY_CLIENT_TYPE": ""}, 2)]
    with warnings.catch_warnings():
        warnings.simplefilter("error")      # a known value must not warn
        for env, expected in cases:
            assert f(env) == expected, (env, f(env))
    print("ok   %d switch cases" % len(cases))


def test_unknown_switch_value_warns_and_announces_odbc():
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        assert handshake._announced_client_type(
            {"NZPY_CLIENT_TYPE": "pyhton"}) == 2
    assert len(caught) == 1 and "pyhton" in str(caught[0].message), caught
    print("ok   an unknown switch value warns, and the driver announces ODBC")


def test_switch_is_read_from_the_process_environment():
    for value, expected in (("python", "13"), ("", "2")):
        env = dict(os.environ, NZPY_CLIENT_TYPE=value)
        out = subprocess.run(
            [sys.executable, "-c",
             "import sys; sys.path.insert(0, %r); "
             "from smartwire import handshake as h; "
             "print(h.ANNOUNCED_CLIENT_TYPE)" % SRC],
            capture_output=True, text=True, env=env)
        assert out.returncode == 0, out.stderr
        assert out.stdout.strip() == expected, (value, out.stdout)
    print("ok   environment switch reaches ANNOUNCED_CLIENT_TYPE")


def test_the_wire_carries_the_announced_type():
    for fn in ("conn_send_handshake_version2", "conn_send_handshake_version4"):
        for version in (handshake.CP_VERSION_2, handshake.CP_VERSION_6):
            got = _announced(_frames(fn, version))
            assert got == handshake.ANNOUNCED_CLIENT_TYPE == 2, (fn, got)
    print("ok   both handshake functions send type 2 on the wire")


def test_the_wire_follows_the_switch():
    old = handshake.ANNOUNCED_CLIENT_TYPE
    handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
    try:
        for fn in ("conn_send_handshake_version2",
                   "conn_send_handshake_version4"):
            assert _announced(_frames(fn, handshake.CP_VERSION_6)) == 13
    finally:
        handshake.ANNOUNCED_CLIENT_TYPE = old
    print("ok   the wire follows ANNOUNCED_CLIENT_TYPE")


def _cursor(major):
    probes = {"n": 0}
    c = core.Cursor.__new__(core.Cursor)

    def probe():
        probes["n"] += 1
        return major

    c._c = types.SimpleNamespace(log=logging.getLogger("client-type-test"))
    c._nps_major_version = probe
    return c, probes


SQL = ("CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'python' "
       "DELIMITER '|') AS SELECT 1")


def test_remotesource_is_odbc_for_an_odbc_session():
    for major in (7, 11, None):
        c, probes = _cursor(major)
        out = c._adapt_remotesource(SQL)
        assert "REMOTESOURCE 'odbc'" in out, (major, out)
        assert probes["n"] == 0, "no version probe for an ODBC session"
    print("ok   REMOTESOURCE becomes 'odbc' on every generation, no probe")


def test_unquoted_remotesource_is_rewritten_for_an_odbc_session():
    # NPS accepts the value with no quotes. Both generations refuse PYTHON
    # and JDBC from an ODBC session, so this form needs the rewrite too.
    c, _ = _cursor(11)
    cases = [("USING (REMOTESOURCE PYTHON DELIMITER '|')",
              "USING (REMOTESOURCE odbc DELIMITER '|')"),
             ("using (remotesource  jdbc)", "using (remotesource  odbc)"),
             ("USING (REMOTESOURCE 'JDBC')", "USING (REMOTESOURCE 'odbc')"),
             # Not the option: a longer word, and a string that names it.
             ("USING (REMOTESOURCE PYTHONIC)", "USING (REMOTESOURCE PYTHONIC)"),
             ("SELECT 'python' AS REMOTESOURCE_NAME",
              "SELECT 'python' AS REMOTESOURCE_NAME")]
    for sql, expected in cases:
        assert core._REMOTESOURCE_RE.search(sql) is not None or sql == expected
        assert c._adapt_remotesource(sql) == expected, (
            sql, c._adapt_remotesource(sql))
    print("ok   %d quoted and unquoted REMOTESOURCE cases" % len(cases))


def test_remotesource_keeps_the_old_rule_for_a_python_session():
    old = handshake.ANNOUNCED_CLIENT_TYPE
    handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
    try:
        c, _ = _cursor(11)
        assert "REMOTESOURCE 'python'" in c._adapt_remotesource(
            SQL.replace("'python'", "'odbc'"))
        c, _ = _cursor(7)
        assert "REMOTESOURCE 'odbc'" in c._adapt_remotesource(SQL)
        c, _ = _cursor(None)
        assert c._adapt_remotesource(SQL) == SQL
        # The value with no quotes follows the same rule (live matrix of
        # 2026-10-07: NPS 11 refuses ODBC from a python session).
        c, _ = _cursor(11)
        assert c._adapt_remotesource(
            "USING (REMOTESOURCE ODBC)") == "USING (REMOTESOURCE python)"
        c, _ = _cursor(7)
        assert c._adapt_remotesource(
            "USING (REMOTESOURCE JDBC)") == "USING (REMOTESOURCE odbc)"
    finally:
        handshake.ANNOUNCED_CLIENT_TYPE = old
    print("ok   a python session keeps the per-generation rule")


def test_refused_handshake_carries_the_server_reason():
    msg = b"authentication failed for user 'X'\x00"
    stream = [b"E", b"\x00" * 4, core.i_pack(len(msg)), msg]
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("client-type-test")
    hs.server_error = ""
    assert hs.conn_connection_complete(lambda n: stream.pop(0)) is False
    assert hs.server_error == "authentication failed for user 'X'"
    print("ok   server_error holds the reason from the server")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("client_type_test: %d passed" % len(tests))
```

- [ ] **Step 2: Run the test and confirm that it fails**

Run: `export PATH=/tmp/sw-py-venv/bin:$PATH; cd smartwire-drivers/smartwire-python && python test/client_type_test.py; echo exit=$?`
Expected: an `AttributeError` that names `NPSCLIENT_TYPE_ODBC`, and `exit=1`.

- [ ] **Step 3: Apply the edits**

Save this as `/tmp/sw-edit-task2.py` and run `python /tmp/sw-edit-task2.py` from the repository root:

```python
import sys
root = "smartwire-drivers/smartwire-python/driver-src"


def sub(path, old, new, count=1):
    s = open(path).read()
    assert s.count(old) == count, (path, old[:60], s.count(old))
    open(path, "w").write(s.replace(old, new))


core = root + "/smartwire/core.py"
hs = root + "/smartwire/handshake.py"
kb = root + "/smartwire/kerberos.py"

# T2S3
sub(hs, '''from sys import argv
''', '''from sys import argv
from warnings import warn
''')
sub(hs, '''#  Client type python
NPSCLIENT_TYPE_PYTHON = 13
''', '''#  Client type ODBC / OLE-DB
NPSCLIENT_TYPE_ODBC = 2
#  Client type python
NPSCLIENT_TYPE_PYTHON = 13


def _announced_client_type(env=None):
    """The CLIENT_TYPE this driver announces (smartwire issue #10).

    Stock nzpy announces PYTHON (13). NPS 7.x predates that type: it lists
    the session as "unknown", and ``nzsession abort`` and DROP SESSION refuse
    it with 'invalid client type', so nobody can end a hung session. The
    list of client types is compiled into the NPS backend, so only the client
    can change. ODBC (2) is the universal client type of this driver
    programme (see PROTOCOL.md): a first-class client on NPS 7 and NPS 11.

    NZPY_CLIENT_TYPE=python (or 13) restores the stock announcement. This
    is the switch that the NZC build of this change introduced; the driver
    keeps that one name. The value is read one time, when this module is
    imported. Code can also set handshake.ANNOUNCED_CLIENT_TYPE before it
    connects.
    """
    env = environ if env is None else env
    value = env.get("NZPY_CLIENT_TYPE", "").strip().lower()
    if value in ("python", "13"):
        return NPSCLIENT_TYPE_PYTHON
    if value not in ("", "odbc", "2"):
        #  A wrong value must not look like a working switch.
        warn("smartwire: NZPY_CLIENT_TYPE=%r is not known (use 'python' "
             "or 'odbc'); the driver announces ODBC" % value, RuntimeWarning)
    return NPSCLIENT_TYPE_ODBC


ANNOUNCED_CLIENT_TYPE = _announced_client_type()
''')
sub(hs, "core.h_pack(NPSCLIENT_TYPE_PYTHON))", "core.h_pack(ANNOUNCED_CLIENT_TYPE))", 2)
# T2S4
sub(hs, '''    def __init__(self, _usock, _sock, ssl, log, host=None, kerberos=False):
''', '''    def __init__(self, _usock, _sock, ssl, log, host=None, kerberos=False):
        #  The server's own reason for a refused connection, for the caller.
        self.server_error = ""
''')
sub(hs, '''            if response == core.ERROR_RESPONSE:
                error = str(_read(length), 'utf8')
                self.log.warning("Error occured, server response:%s", error)
                return False
''', '''            if response == core.ERROR_RESPONSE:
                error = str(_read(length), 'utf8', 'replace')
                self.log.warning("Error occured, server response:%s", error)
                self.server_error = error.strip().strip("\\x00").strip()
                return False
''')
# T2S5
sub(core, '''            raise ProgrammingError("Error in handshake")''',
    '''            why = hs.server_error
            raise ProgrammingError(
                "Error in handshake" + (": " + why if why else ""))''')
sub(core, '''_REMOTESOURCE_RE = re.compile(r"(remotesource\\s*')(python|odbc|jdbc)(')",
                              re.IGNORECASE)
''', '''#  Group 2 is the opening quote. NPS also accepts the value with no quotes
#  (REMOTESOURCE ODBC), so the quote is optional here.
_REMOTESOURCE_RE = re.compile(
    r"(remotesource\\s*)(')?(python|odbc|jdbc)(?(2)'|\\b)", re.IGNORECASE)
''')
sub(core, '''        under the odbc literal)."""
        major = self._nps_major_version()
        if not major:
            return operation
        target = 'python' if major >= 11 else 'odbc'
        rewritten = _REMOTESOURCE_RE.sub(
            lambda m: m.group(1) + target + m.group(3), operation)
''', '''        under the odbc literal).

        The driver announces ODBC by default (issue #10). 'odbc' is then
        the only value that both generations accept: NPS 7 and NPS 11
        refuse 'python' and 'jdbc' from an ODBC session. The value can have
        quotes or no quotes; the rewrite keeps the form that the SQL has."""
        if handshake.ANNOUNCED_CLIENT_TYPE == handshake.NPSCLIENT_TYPE_ODBC:
            #  No version probe is necessary.
            target, major = 'odbc', 'any'
        else:
            major = self._nps_major_version()
            if not major:
                return operation
            target = 'python' if major >= 11 else 'odbc'

        def _replace(m):
            quote = m.group(2) or ''
            return m.group(1) + quote + target + quote

        rewritten = _REMOTESOURCE_RE.sub(_replace, operation)
''')
# T2S6 comments
sub(core, '''REMOTESOURCE_AUTOADAPT = True
''', '''#
# The python/odbc split above applies only while the driver announces PYTHON
# (NZPY_CLIENT_TYPE=python). By default it announces ODBC (issue #10,
# see handshake.ANNOUNCED_CLIENT_TYPE), and 'odbc' is then what both
# generations accept. NPS 11 refuses 'python' from an ODBC session.
REMOTESOURCE_AUTOADAPT = True
''')
sub(kb, '''# the client asks for. smartwire announces NPSCLIENT_TYPE_PYTHON (13), which a
# live sweep against NPS 7.2 puts on the AUTH_REQ_KRB5 (code 2) path (only
''', '''# the client asks for. smartwire announces ODBC (2) by default (PYTHON (13)
# with NZPY_CLIENT_TYPE=python). A live sweep against NPS 7.2 puts both
# on the AUTH_REQ_KRB5 (code 2) path (only
''')
sub(kb, '''    actually takes (it announces NPSCLIENT_TYPE_PYTHON, which the live
    matrix puts on this path, same as the C driver's ODBC announcement).
''', '''    actually takes (it announces ODBC by default, or PYTHON by request; the
    live matrix puts both on this path, same as the C driver's ODBC
    announcement).
''')
sub(hs, '''#  smartwire takes today (it is offered AUTH_REQ_KRB5, code 2, because it
#  announces NPSCLIENT_TYPE_PYTHON) but implemented so a differently
''', '''#  smartwire takes today (it is offered AUTH_REQ_KRB5, code 2, for the ODBC
#  and PYTHON client types that it can announce) but implemented so a
#  differently
''')
print("task 2 edits applied")
```

Expected: `task 2 edits applied`. Then run:

```bash
grep -c "core.h_pack(ANNOUNCED_CLIENT_TYPE))" smartwire-drivers/smartwire-python/driver-src/smartwire/handshake.py
grep -c "NPSCLIENT_TYPE_PYTHON" smartwire-drivers/smartwire-python/driver-src/smartwire/kerberos.py
git diff --stat
```

Expected: `2`, then `0`, then 3 changed files: `core.py`, `handshake.py`, `kerberos.py`.

What the edits do, in the order of the script:

1. `handshake.py`: the constant `NPSCLIENT_TYPE_ODBC`, the function `_announced_client_type`, and `ANNOUNCED_CLIENT_TYPE`. Both handshake functions send `ANNOUNCED_CLIENT_TYPE`.
2. `handshake.py`: `Handshake.server_error` holds the reason from the server. The decode uses `'replace'`, so that text that is not UTF-8 does not hide the reason.
3. `core.py`: the handshake error includes that reason.
4. `core.py`: `_REMOTESOURCE_RE` also matches a value with no quotes, and `_adapt_remotesource` uses `odbc` for an ODBC session with no version probe. The rewrite keeps the quotes that the SQL has.
5. Comments in `core.py`, `kerberos.py` and `handshake.py` that named the announced type.

- [ ] **Step 4: Run the three test files**

```bash
export PATH=/tmp/sw-py-venv/bin:$PATH
cd smartwire-drivers/smartwire-python
python test/client_type_test.py && python test/closed_connection_test.py && python test/handshake_server_test.py; echo exit=$?
NZPY_CLIENT_TYPE=python python test/client_type_test.py | tail -1
```

Expected: `client_type_test: 10 passed`, `closed_connection_test: 10 passed`, `handshake_server_test: 3 passed`, `exit=0`. The last command prints `client_type_test: 10 passed`: the test removes the developer's own setting before it imports the driver.

- [ ] **Step 5: Prove that the tests detect a removed change**

Make each change by hand, run the three test files, confirm the failure, then undo the change by hand.

| Temporary change | Expected result |
|---|---|
| In `conn_send_handshake_version2`, send `core.h_pack(NPSCLIENT_TYPE_PYTHON))` again | `client_type_test`: `AssertionError: ('conn_send_handshake_version2', 13)` |
| Make `_announced_client_type` return `NPSCLIENT_TYPE_PYTHON` on its last line | `client_type_test` fails, and `handshake_server_test` fails in `test_real_connect_announces_odbc` |
| In `_adapt_remotesource`, replace the `if handshake.ANNOUNCED_CLIENT_TYPE == ...` line with `if False:` | `AssertionError: no version probe for an ODBC session` |
| In `_REMOTESOURCE_RE`, change `(')?` to `(')` | `client_type_test` fails in `test_unquoted_remotesource_is_rewritten_for_an_odbc_session` |
| Replace the `self.server_error = error...` line with `pass` | `client_type_test` and `handshake_server_test` fail |
| In `core.py`, raise `ProgrammingError("Error in handshake")` with no reason | `handshake_server_test`: `AssertionError: Error in handshake` |
| Replace the 2-line `warn(...)` call with `pass` | `client_type_test`: `AssertionError: []` |

After the 7 checks, run Step 4 again. Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add smartwire-drivers/smartwire-python/test/client_type_test.py smartwire-drivers/smartwire-python/driver-src/smartwire/
git commit -m "smartwire-python: announce ODBC so NPS 7 can abort a session; report the reason for a refused login (#10)"
```

---

### Task 3: The live test script

**Files:**
- Create: `PY/test/live_e2e.py`

**Interfaces:**
- Consumes: `SMARTWIRE_TEST_HOSTS`, `SMARTWIRE_TEST_USER`, `SMARTWIRE_TEST_PASSWORD`, `SMARTWIRE_TEST_DB` (default `DEVELOPMENT`), `SMARTWIRE_TEST_PORT` (default `5480`), `SMARTWIRE_TEST_SKIP`, `SMARTWIRE_TEST_ALLOW_PARTIAL`, `SMARTWIRE_TEST_INSTALLED`.
- Produces: exit code 0 only when each of the 4 steps ran and passed on one NPS 7.x host and one NPS 11.x host. 1 = a step failed. 2 = a required variable is not set. 3 = INCOMPLETE (a step was skipped, or one generation is absent).

- [ ] **Step 1: Create `PY/test/live_e2e.py`**

```python
"""Live end-to-end test of smartwire-python against real appliances.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create a table, create an
                                 external table and drop a session
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default DEVELOPMENT
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_SKIP          optional, comma-separated step names
    SMARTWIRE_TEST_ALLOW_PARTIAL 1 = do not require both generations
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src

Run: python3 test/live_e2e.py

Exit codes: 0 = every step ran and passed on both generations. 1 = a step
failed. 2 = a required variable is not set. 3 = INCOMPLETE: no step failed,
but a step was skipped or a generation is absent. Only 0 is a release proof.
"""
import os
import shutil
import signal
import sys
import tempfile
import time

# SMARTWIRE_TEST_INSTALLED=1 tests the installed wheel, not driver-src.
if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core, handshake  # noqa: E402

USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "DEVELOPMENT")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
SKIP = {s.strip() for s in os.environ.get("SMARTWIRE_TEST_SKIP", "").split(",")
        if s.strip()}
ALLOW_PARTIAL = os.environ.get("SMARTWIRE_TEST_ALLOW_PARTIAL") == "1"
ODBC = handshake.ANNOUNCED_CLIENT_TYPE == handshake.NPSCLIENT_TYPE_ODBC
HANG_LIMIT = 30


class Hang(Exception):
    pass


def _on_alarm(signum, frame):
    raise Hang("no answer in %d s: a read loop spins or waits" % HANG_LIMIT)


def connect(host):
    return smartwire.connect(user=USER, password=PASSWORD, host=host,
                             port=PORT, database=DB, securityLevel=0,
                             timeout=60)


def one(conn, sql, params=None):
    cur = conn.cursor()
    if params:
        cur.execute(sql, params)
    else:
        cur.execute(sql)
    return cur.fetchall()


def step_session_type(host, conn, major):
    sid = one(conn, "SELECT CURRENT_SID")[0][0]
    kind = str(one(conn, "SELECT TYPE FROM _V_SESSION WHERE ID = %d"
                   % sid)[0][0]).strip()
    if ODBC:
        assert kind == "sql-odbc", "session %s has type %r" % (sid, kind)
    else:
        assert kind != "sql-odbc", "type 13 was requested, got %r" % kind
    return "session %s type=%s" % (sid, kind)


def step_parameters(host, conn, major):
    rows = one(conn, "SELECT ?::INTEGER + 1, ?::VARCHAR(20)", (41, "O'Brien ?"))
    assert rows[0][0] == 42 and rows[0][1] == "O'Brien ?", rows
    return "parameterised SELECT round trip"


def step_abort(host, conn, major):
    """The server must be able to end a session of this driver, and the
    victim must then raise at once (issues #10 and #9). A type 13 session on
    NPS 7 is the opposite case: the server must REFUSE, which is the defect
    that the ODBC announcement removes."""
    victim = connect(host)
    try:
        vsid = one(victim, "SELECT CURRENT_SID")[0][0]
        cur = conn.cursor()
        if not ODBC and major < 11:
            try:
                cur.execute("DROP SESSION %d" % vsid)
            except Exception as exc:
                assert "invalid client type" in str(exc), exc
                return ("type 13 session %s: server refused DROP SESSION "
                        "with 'invalid client type', as issue #10 states"
                        % vsid)
            raise AssertionError("NPS %s dropped a type 13 session" % major)
        cur.execute("DROP SESSION %d" % vsid)
        started = time.time()
        signal.signal(signal.SIGALRM, _on_alarm)
        signal.alarm(HANG_LIMIT)
        try:
            one(victim, "SELECT COUNT(*) FROM _V_TABLE")
        except (core.ConnectionClosedError, ConnectionError) as exc:
            seen = "%s in %.2fs" % (type(exc).__name__, time.time() - started)
        else:
            raise AssertionError("victim session %s still answers after "
                                 "DROP SESSION" % vsid)
        finally:
            signal.alarm(0)
        deadline = time.time() + 5
        while one(conn, "SELECT COUNT(*) FROM _V_SESSION WHERE ID = %d"
                  % vsid)[0][0]:
            assert time.time() < deadline, "session %s is still listed" % vsid
            time.sleep(0.5)
        return "DROP SESSION %s ok; victim raised %s" % (vsid, seen)
    finally:
        try:
            victim.close()
        except Exception:
            pass


def step_exttab(host, conn, major):
    table = "SW_PY_E2E_%d" % os.getpid()
    workdir = tempfile.mkdtemp(prefix="sw_py_e2e_")
    path = os.path.join(workdir, "unload.dat")
    cur = conn.cursor()
    try:
        cur.execute("CREATE TABLE %s (I INTEGER, V VARCHAR(20))" % table)
        cur.execute("INSERT INTO %s VALUES (1, 'one')" % table)
        cur.execute("INSERT INTO %s VALUES (2, 'two')" % table)
        # 'python' on purpose: the driver must rewrite it for this session.
        # The second pass uses the value with no quotes.
        for option in ("REMOTESOURCE 'python'", "REMOTESOURCE ODBC"):
            if os.path.exists(path):
                os.unlink(path)
            cur.execute("CREATE EXTERNAL TABLE '%s' USING (%s DELIMITER '|') "
                        "AS SELECT * FROM %s" % (path, option, table))
            data = sorted(open(path).read().split())
            assert data == ["1|one", "2|two"], (option, data)
        cur.execute("DELETE FROM %s" % table)
        cur.execute("INSERT INTO %s SELECT * FROM EXTERNAL '%s' "
                    "SAMEAS %s USING (REMOTESOURCE 'python' DELIMITER '|')"
                    % (table, path, table))
        n = one(conn, "SELECT COUNT(*) FROM %s" % table)[0][0]
        assert n == 2, n
        return "unload (quoted and unquoted option) + load, 2 rows each way"
    finally:
        try:
            cur.execute("DROP TABLE %s" % table)
        except Exception as exc:  # report, do not hide the first error
            print("  [warn] cleanup: DROP TABLE %s failed: %s" % (table, exc))
        shutil.rmtree(workdir, ignore_errors=True)


STEPS = [("session_type", step_session_type), ("parameters", step_parameters),
         ("abort", step_abort), ("exttab", step_exttab)]


def run(host):
    """Return (failed, skipped, major) for one host."""
    try:
        conn = connect(host)
    except Exception as exc:
        print("[%s] [FAIL] connect: %s: %s" % (host, type(exc).__name__, exc))
        return 1, 0, None
    version = str(one(conn, "SELECT SYSTEM_SOFTWARE_VERSION "
                      "FROM _V_SYSTEM_INFO")[0][0])
    digits = "".join(ch if ch.isdigit() else " " for ch in version).split()
    major = int(digits[0])
    print("[%s] NPS %s (major %d), driver %s from %s, announces type %d" % (
        host, version, major, smartwire.__version__,
        os.path.dirname(smartwire.__file__), handshake.ANNOUNCED_CLIENT_TYPE))
    failed = skipped = 0
    for name, step in STEPS:
        if name in SKIP:
            skipped += 1
            print("[%s] [SKIP] %s (SMARTWIRE_TEST_SKIP)" % (host, name))
            continue
        try:
            print("[%s] [OK]   %s: %s" % (host, name, step(host, conn, major)))
        except Exception as exc:
            failed += 1
            print("[%s] [FAIL] %s: %s: %s" % (host, name,
                                               type(exc).__name__, exc))
            try:
                conn.rollback()
            except Exception:
                pass
    try:
        conn.close()
    except Exception:
        pass
    return failed, skipped, major


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts or not USER or not PASSWORD:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD")
        return 2
    results = [run(h) for h in hosts]
    failed = sum(r[0] for r in results)
    skipped = sum(r[1] for r in results)
    majors = {r[2] for r in results if r[2] is not None}
    both = any(m < 11 for m in majors) and any(m >= 11 for m in majors)
    if failed:
        print("live_e2e: %d step(s) FAILED" % failed)
        return 1
    reasons = []
    if skipped:
        reasons.append("%d step(s) skipped" % skipped)
    if not both:
        reasons.append("need one NPS 7.x and one NPS 11.x host, got majors %s"
                       % sorted(majors))
    if reasons and not (ALLOW_PARTIAL and not skipped):
        print("live_e2e: INCOMPLETE (%s)" % "; ".join(reasons))
        return 3
    if reasons:
        print("live_e2e: PASS for one generation only (%s)" % reasons[0])
        return 3
    print("live_e2e: PASS on both generations")
    return 0


if __name__ == "__main__":
    sys.exit(main())
```

- [ ] **Step 2: Check the script with no appliance**

Run: `export PATH=/tmp/sw-py-venv/bin:$PATH; cd smartwire-drivers/smartwire-python && env -u SMARTWIRE_TEST_HOSTS python test/live_e2e.py; echo exit=$?`
Expected: `set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD` and `exit=2`.

- [ ] **Step 3: Run it on both lab appliances from the source tree**

CAUTION: the step `abort` runs `DROP SESSION` on a session that the script opened itself. The step `exttab` creates and drops one table named `SW_PY_E2E_<pid>` in `SMARTWIRE_TEST_DB`. Use the `DEVELOPMENT` database of the two lab appliances. Do not use a database that an application uses.

If you do not have the two lab hosts and the lab login, STOP and ask Huw.

Set `SMARTWIRE_TEST_HOSTS` (the NPS 7.2 host, a comma, the NPS 11.2 host), `SMARTWIRE_TEST_USER` and `SMARTWIRE_TEST_PASSWORD` in the shell. Do not write them to a file in the repository.

Run: `export PATH=/tmp/sw-py-venv/bin:$PATH; cd smartwire-drivers/smartwire-python && python test/live_e2e.py; echo exit=$?`

Expected: for each host, one header line with `announces type 2` and 4 `[OK]` lines, as in the section "Evidence from 2026-10-07". Then `live_e2e: PASS on both generations` and `exit=0`. An `INCOMPLETE` line or exit 3 is not a pass.

- [ ] **Step 4: Commit**

```bash
git add smartwire-drivers/smartwire-python/test/live_e2e.py
git commit -m "smartwire-python: live end-to-end test (session type, abort, parameters, external table)"
```

---

### Task 4: Version 1.17.6+smart.9, the wheel, the documents and CI

**Files:**
- Modify: `PY/driver-src/setup.py`, `PY/driver-src/smartwire/_version.py`
- Modify: `PY/driver-src/README-SMART.md`, `PY/README.md`, `PY/SKILL.md`, `smartwire-drivers/README.md`, `smartwire-drivers/smartwire-drivers-program/PROTOCOL.md`, `smartwire-drivers/ibm-community-post.md`
- Modify: `smartwire-drivers/smartwire-sqlalchemy/README.md`, `smartwire-drivers/smartwire-sqlalchemy/SKILL.md`, `smartwire-drivers/smartwire-sqlalchemy/driver-src/README-SMART.md`
- Modify: `NOTICE`, `LICENSE`, `.github/workflows/ci.yml`
- Replace: the `smart.8` wheel in `PY/wheels/` and its copy in `smartwire-drivers/smartwire-sqlalchemy/wheels/` with the `smart.9` wheel

- [ ] **Step 1: Change the version, and each document statement that the release makes false**

Save this as `/tmp/sw-edit-docs.py` and run `python /tmp/sw-edit-docs.py` from the repository root:

```python
"""Version references and the statements that smart.9 makes false.
Run from the repository root. Each old text must be present exactly once."""
PY = "smartwire-drivers/smartwire-python/"
SA = "smartwire-drivers/smartwire-sqlalchemy/"
OLD_WHL = "smartwire_python-1.17.6+smart.8-py3-none-any.whl"
NEW_WHL = "smartwire_python-1.17.6+smart.9-py3-none-any.whl"
NOTE = ("As of `smart.9` the driver announces client type ODBC (2) and "
        "always sends `REMOTESOURCE 'odbc'`, with no version probe. ")
edits = {
 PY + "driver-src/README-SMART.md": [
  ("(`1.17.6+smart.8`)", "(`1.17.6+smart.9`)"),
  ("smartwire_python-1.17.6+smart.7-py3-none-any.whl", NEW_WHL),
  ("with one functional patch: **external tables work on NPS 7.x**.\n",
   "with one functional patch: **external tables work on NPS 7.x**.\n\n"
   "> " + NOTE + "The table and \"The patch\" below describe the driver "
   "with `NZPY_CLIENT_TYPE=python`, which was the only mode before "
   "`smart.9`. See the `smart.9` section at the end of this file.\n"),
 ],
 PY + "README.md": [
  ("(`1.17.6+smart.8`)", "(`1.17.6+smart.9`)"),
  ("wheels/" + OLD_WHL, "wheels/" + NEW_WHL),
  ("smartwire_python-1.17.6+smart.8.dist-info", "smartwire_python-1.17.6+smart.9.dist-info"),
  ("The literal is adapted to the server generation, so the same SQL works on 7.x and 11.x, load and unload |",
   "The driver announces client type ODBC and sends `REMOTESOURCE 'odbc'`, which both generations accept, so the same SQL works on 7.x and 11.x, load and unload |"),
  ("Write it once, in one dialect. The driver adapts the literal to whichever\nappliance generation it is connected to.",
   "Write it once, in one dialect. The driver rewrites the `REMOTESOURCE` value\nto `odbc`, which every appliance generation accepts from this driver."),
  ("Five files differ from IBM master\n(`__init__.py`, `_version.py`, `core.py`, `handshake.py`, `setup.py`);",
   "Six files differ from IBM master\n(`__init__.py`, `_version.py`, `core.py`, `handshake.py`, `numeric.py`,\n`setup.py`); `kerberos.py` is a wholly new file;"),
 ],
 PY + "SKILL.md": [
  ("## Canonical version: `1.17.6+smart.8`", "## Canonical version: `1.17.6+smart.9`"),
  ("wheels/" + OLD_WHL, "wheels/" + NEW_WHL),
  ("`+smart.7` wheel is the source of truth.", "current wheel is the source of truth."),
  ("## What the patch does\n", "## What the patch does\n\n> " + NOTE + "The rule below applies only with "
   "`NZPY_CLIENT_TYPE=python`. `REMOTESOURCE` with no quotes follows the same rule.\n\n"),
  ("- smartwire-python announces `NPSCLIENT_TYPE_PYTHON` (13) → the appliance offers the",
   "- smartwire-python announces ODBC (2) by default (`NPSCLIENT_TYPE_PYTHON` (13) with\n  `NZPY_CLIENT_TYPE=python`); for both types the appliance offers the"),
  ("NPS 11+ behaviour and cost are unchanged from stock. The per-connection\nversion probe fires only when REMOTESOURCE/param statements are actually\nused and is cached.",
   "NPS 11+ behaviour and cost are unchanged from stock. The per-connection\nversion probe fires only when a parameterised statement is actually used\n(and, with `NZPY_CLIENT_TYPE=python`, a REMOTESOURCE statement) and is cached."),
 ],
 "smartwire-drivers/README.md": [
  ("(1.17.6+smart.8)", "(1.17.6+smart.9)"),
  ("generations. C and Rust announce CLIENT_TYPE=ODBC(2) and are offered legacy",
   "generations. C, Rust and (from `smart.9`) Python announce CLIENT_TYPE=ODBC(2) and are offered legacy"),
 ],
 "smartwire-drivers/smartwire-drivers-program/PROTOCOL.md": [
  ("(nzpy fork, 1.17.6+smart.8)", "(nzpy fork, 1.17.6+smart.9)"),
  ("(The existing nzpy/nzgo forks instead keep their\nnative identity + version-gated adaptation — both approaches work; the\nODBC-announce path is simply simpler and is the recommended default going\nforward.)",
   "(The nzgo fork instead keeps its native identity + version-gated\nadaptation. The nzpy fork did the same until `1.17.6+smart.9`, which\nannounces ODBC: NPS 7 cannot abort a session of a client type that it does\nnot know, so the native identity left hung sessions that nobody could end.)"),
 ],
 "smartwire-drivers/ibm-community-post.md": [
  ("Our build detects the server generation once per connection and adapts the literal, so the same REMOTESOURCE 'python' SQL works on 7.x and 11.x, both unload and reload.",
   "Our build announces the ODBC client type and sends REMOTESOURCE 'odbc', which both generations accept, so the same SQL works on 7.x and 11.x, both unload and reload."),
 ],
 SA + "README.md": [(OLD_WHL, NEW_WHL)],
 SA + "SKILL.md": [(OLD_WHL, NEW_WHL, 2)],
 SA + "driver-src/README-SMART.md": [("smartwire_python-1.17.6+smart.7-py3-none-any.whl", NEW_WHL)],
 "NOTICE": [("smartwire_python-1.17.6+smart.8.dist-info", "smartwire_python-1.17.6+smart.9.dist-info"), (OLD_WHL, NEW_WHL)],
 "LICENSE": [("smartwire_python-1.17.6+smart.8`", "smartwire_python-1.17.6+smart.9`")],
 PY + "driver-src/setup.py": [("version='1.17.6+smart.8',", "version='1.17.6+smart.9',")],
 PY + "driver-src/smartwire/_version.py": [('version = "1.17.6+smart.8"', 'version = "1.17.6+smart.9"')],
}
for path, items in edits.items():
    s = open(path).read()
    for item in items:
        old, new, count = (item + (1,))[:3]
        assert s.count(old) == count, (path, old[:60], s.count(old))
        s = s.replace(old, new)
    open(path, "w").write(s)
print("ok: %d files" % len(edits))
```

Expected: `ok: 13 files`. Then run:

```bash
grep -rn "smart\.8" --include="*.md" --include="*.py" --include="*.yml" --include="*.cfg" . NOTICE LICENSE | grep -v "^./packaging/proof/" | grep -v "docs/superpowers/"
```

Expected: exactly 1 line, the change-log heading `## smart.8 (September 2026)` in `PY/driver-src/README-SMART.md`.

- [ ] **Step 2: Add the release section to `PY/driver-src/README-SMART.md`**

Add this text at the end of the file. It has no statement about live verification: Task 5 adds that statement with the proof.

```markdown

## smart.9 (October 2026) — closed connection raises; ODBC client type

- **A closed connection raises `ConnectionClosedError` at once.** A buffered
  socket file returns fewer bytes than requested only at end of file. The
  response loops did not check: they read `b""`, matched no message type and
  read again with no pause, so one closed connection held one CPU core at
  100% until the process stopped. A partial frame raised `struct.error`.
  Each read now goes through `core._ExactFile`, in the handshake and after
  it, on the plain socket and on the TLS socket. A connect to a server that
  closes at once now raises `ConnectionClosedError`, not `ProgrammingError`.
  This defect is in upstream.
- **The driver announces client type ODBC (2), not PYTHON (13).** NPS 7.x
  does not know type 13. It lists the session as `unknown`, and
  `nzsession abort` and `DROP SESSION` refuse it with `invalid client type`,
  so nobody can end a hung session. Type 2 is the universal client type of
  the driver programme (see PROTOCOL.md). A session now shows as `sql-odbc`:
  change any monitoring that filters sessions by the type `python` or
  `unknown`. `NZPY_CLIENT_TYPE=python` (or `13`) restores the old
  announcement. The driver reads it one time, at import, and warns about a
  value that it does not know.
- **`REMOTESOURCE` becomes `odbc` on every generation** while the driver
  announces ODBC, with no version probe. Both generations refuse `python`
  and `jdbc` from an ODBC session. The rewrite now also covers a value with
  no quotes (`REMOTESOURCE PYTHON`). With `REMOTESOURCE_AUTOADAPT = False`,
  write `odbc` in the SQL yourself.
- **A login that the server refuses after authentication reports the
  reason:** `ProgrammingError("Error in handshake: <reason>")`.
- **First automated tests of this driver:** `test/closed_connection_test.py`,
  `test/handshake_server_test.py` and `test/client_type_test.py` (offline,
  run in CI) and `test/live_e2e.py`.

Not verified in this release: Kerberos login and TLS with the new client
type, and a socket timeout during a read.
```

- [ ] **Step 3: Build the wheel and replace both copies**

```bash
set -euo pipefail
export PATH=/tmp/sw-py-venv/bin:$PATH
( cd smartwire-drivers/smartwire-python/driver-src && rm -rf dist build smartwire_python.egg-info && python setup.py -q bdist_wheel && ls dist )
NEW=smartwire_python-1.17.6+smart.9-py3-none-any.whl
OLD=smartwire_python-1.17.6+smart.8-py3-none-any.whl
test -f "smartwire-drivers/smartwire-python/driver-src/dist/$NEW"
git rm -q "smartwire-drivers/smartwire-python/wheels/$OLD" "smartwire-drivers/smartwire-sqlalchemy/wheels/$OLD"
# git removes a directory when it removes the last file in it.
mkdir -p smartwire-drivers/smartwire-python/wheels smartwire-drivers/smartwire-sqlalchemy/wheels
cp "smartwire-drivers/smartwire-python/driver-src/dist/$NEW" smartwire-drivers/smartwire-python/wheels/
cp "smartwire-drivers/smartwire-python/driver-src/dist/$NEW" smartwire-drivers/smartwire-sqlalchemy/wheels/
python - <<'EOF'
import zipfile
z = zipfile.ZipFile("smartwire-drivers/smartwire-python/wheels/smartwire_python-1.17.6+smart.9-py3-none-any.whl")
names = z.namelist()
lic = "smartwire_python-1.17.6+smart.9.dist-info/licenses/LICENSE"
assert lic in names, names
assert len(z.read(lic)) == 11444, len(z.read(lic))
assert b"_ExactFile" in z.read("smartwire/core.py")
assert b"ANNOUNCED_CLIENT_TYPE" in z.read("smartwire/handshake.py")
meta = z.read("smartwire_python-1.17.6+smart.9.dist-info/METADATA").decode()
assert "Name: smartwire-python" in meta and "Version: 1.17.6+smart.9" in meta
print("wheel ok:", len(names), "members")
EOF
```

Expected: `ls dist` prints the `smart.9` wheel name, then `wheel ok: 11 members`. Because of `set -e`, a failed build stops the block before `git rm`. If the LICENSE assertion fails, the `setuptools` version is too old: see Task 0 Step 2.

- [ ] **Step 4: Add the offline tests to CI**

In `.github/workflows/ci.yml`, job `python`, add this step directly above the step `- name: rebuild both wheels from driver-src`:

```yaml
      - name: smartwire-python offline tests
        working-directory: smartwire-drivers/smartwire-python
        run: |
          pip install scramp looseversion
          python test/closed_connection_test.py
          python test/handshake_server_test.py
          python test/client_type_test.py
```

Check the YAML: `python -c "import yaml; yaml.safe_load(open('.github/workflows/ci.yml')); print('yaml ok')"`.

- [ ] **Step 5: Stage the files, then run the gates**

The packaging tests read the wheels from the git index. Stage first, or the tests do not see the new wheels.

```bash
set -euo pipefail
export PATH=/tmp/sw-py-venv/bin:$PATH
git add -A smartwire-drivers NOTICE LICENSE .github/workflows/ci.yml
git ls-files '*.whl'
```

Expected: 3 lines, and 2 of them name `smart.9`.

1. A clean rebuild in a second directory must match both shipped copies:

```bash
set -euo pipefail
export PATH=/tmp/sw-py-venv/bin:$PATH
rm -rf /tmp/sw-rebuild && cp -R smartwire-drivers/smartwire-python/driver-src /tmp/sw-rebuild
( cd /tmp/sw-rebuild && rm -rf dist build smartwire_python.egg-info && python setup.py -q bdist_wheel )
python - <<'EOF'
import glob, hashlib, zipfile
built = glob.glob("/tmp/sw-rebuild/dist/*.whl")
assert len(built) == 1, built
def code(p):
    z = zipfile.ZipFile(p)
    return {n: hashlib.sha256(z.read(n)).hexdigest() for n in z.namelist() if ".dist-info/" not in n}
for shipped in ("smartwire-drivers/smartwire-python/wheels/smartwire_python-1.17.6+smart.9-py3-none-any.whl",
                "smartwire-drivers/smartwire-sqlalchemy/wheels/smartwire_python-1.17.6+smart.9-py3-none-any.whl"):
    assert code(shipped) == code(built[0]) and len(code(shipped)) == 6, shipped
print("2 shipped wheels match a clean rebuild, 6 code members each")
EOF
```

Expected: `2 shipped wheels match a clean rebuild, 6 code members each`. Do not use the CI block for this check: it prints "match" when it finds no built wheel.

2. The install check in a new environment:

```bash
set -euo pipefail
rm -rf /tmp/sw-wheel-venv
"$(pyenv prefix 3.11.6)/bin/python3.11" -m venv /tmp/sw-wheel-venv
/tmp/sw-wheel-venv/bin/pip install -q scramp looseversion
/tmp/sw-wheel-venv/bin/pip install -q --no-deps --force-reinstall smartwire-drivers/smartwire-python/wheels/smartwire_python-1.17.6+smart.9-py3-none-any.whl
( cd /tmp && /tmp/sw-wheel-venv/bin/python -c "import smartwire, smartwire.handshake as h, smartwire.core as c; print(smartwire.__version__, h.ANNOUNCED_CLIENT_TYPE, hasattr(c, '_ExactFile'), smartwire.__file__)" )
```

Expected: `1.17.6+smart.9 2 True /tmp/sw-wheel-venv/...`. The path must be inside `/tmp/sw-wheel-venv`.

3. The packaging tests: `( export PATH=/tmp/sw-py-venv/bin:$PATH; cd packaging && python -m pytest tests -q )`
Expected: all tests pass, with no collection error. `test_no_internal_identifiers_in_repo.py` and `test_trademark_attribution.py` are part of this run.

4. The three offline tests, as in Task 2 Step 4. Expected: 10, 10 and 3 passed.

- [ ] **Step 6: Commit**

```bash
git status --short
git commit -m "smartwire-python 1.17.6+smart.9: closed connection raises, ODBC client type (#9, #10)"
```

Read the `git status --short` output before the commit. Expected: the two `smart.8` wheels deleted, the two `smart.9` wheels added, and the files that this task names. No `dist`, `build` or `egg-info` directory.

---

### Task 5: Live verification of the wheel on both generations, then release

**Files:**
- Create: `packaging/proof/transcripts/python-smart9-live.log`
- Modify: `PY/driver-src/README-SMART.md` (one paragraph at the end)

If a file under `driver-src` changes at any point in this task: repeat Task 4 Steps 3, 5 and 6, and start this task again from Step 1.

- [ ] **Step 1: Confirm that the installed wheel is the committed source**

```bash
set -euo pipefail
for f in core.py handshake.py kerberos.py numeric.py; do
  a=$(shasum -a 256 "smartwire-drivers/smartwire-python/driver-src/smartwire/$f" | cut -d' ' -f1)
  b=$(shasum -a 256 "$(/tmp/sw-wheel-venv/bin/python -c 'import smartwire, os; print(os.path.dirname(smartwire.__file__))')/$f" | cut -d' ' -f1)
  test "$a" = "$b" && echo "same $f" || { echo "DIFFERENT $f"; exit 1; }
done
```

Expected: 4 lines that start with `same`.

- [ ] **Step 2: Run the live test from the INSTALLED wheel on both appliances**

Read the CAUTION in Task 3 Step 3 first. If you do not have the two lab hosts and the lab login, STOP and ask Huw. Do not release on one generation.

```bash
cd smartwire-drivers/smartwire-python
SMARTWIRE_TEST_INSTALLED=1 /tmp/sw-wheel-venv/bin/python test/live_e2e.py 2>&1 | tee /tmp/sw-live-default.log; echo "exit=${PIPESTATUS[0]}"
```

Expected: for EACH host, the header line names `driver 1.17.6+smart.9 from /tmp/sw-wheel-venv/...` and `announces type 2`, then 4 `[OK]` lines. The last line is `live_e2e: PASS on both generations`, and `exit=0`.

- [ ] **Step 3: Watch the server refuse the old client type**

```bash
cd smartwire-drivers/smartwire-python
NZPY_CLIENT_TYPE=python SMARTWIRE_TEST_INSTALLED=1 /tmp/sw-wheel-venv/bin/python test/live_e2e.py 2>&1 | tee /tmp/sw-live-type13.log; echo "exit=${PIPESTATUS[0]}"
```

Expected: each header line has `announces type 13`. On the NPS 7.x host: `session_type` reports `type=unknown`, and `abort` reports `server refused DROP SESSION with 'invalid client type'`. On the NPS 11.x host: `type=sql-python`, and `abort` reports `DROP SESSION ... ok`. `live_e2e: PASS on both generations`, `exit=0`.

This is the refusal that issue #10 describes. Step 2 is the proof that the default no longer has it.

- [ ] **Step 4: Write the transcript and the verification statement**

1. Create `packaging/proof/transcripts/python-smart9-live.log` from the two log files. Replace each host name and each address with `<NPS7>` or `<NPS11>`. Check: `( export PATH=/tmp/sw-py-venv/bin:$PATH; cd packaging && python -m pytest tests/test_no_internal_identifiers_in_repo.py -q )` must pass after `git add` of the transcript.
2. Add this paragraph at the end of `PY/driver-src/README-SMART.md`, directly above the line that starts with `Not verified in this release`:

```markdown
Verified live from the installed wheel on one NPS 7.2 appliance and one
NPS 11.2 system (transcript: `packaging/proof/transcripts/python-smart9-live.log`):
session type `sql-odbc`; `DROP SESSION` ends the session and the client
raises `ConnectionClosedError` at once; parameterised SELECT; external table
unload with a quoted and an unquoted `REMOTESOURCE` value, and load. With
`NZPY_CLIENT_TYPE=python`, NPS 7.2 refuses `DROP SESSION` with
`invalid client type`.

```

3. `README-SMART.md` is not in the wheel, so the wheel does not change. Confirm it: run gate 1 of Task 4 Step 5 again. Expected: the same `2 shipped wheels match` line.

- [ ] **Step 5: Commit, push, and watch CI**

```bash
git add packaging/proof/transcripts/python-smart9-live.log smartwire-drivers/smartwire-python/driver-src/README-SMART.md
git commit -m "smartwire-python smart.9: live proof on NPS 7.2 and NPS 11.2 (#9, #10)"
git pull --ff-only && git push
gh run list --limit 3
```

If `git pull --ff-only` fails, STOP and tell Huw. Do not rebase the wheel commit without a repeat of Task 4 Step 5.

Wait for the CI run of the pushed commit. Expected: the job `python drivers` passes, with the new step `smartwire-python offline tests`. If CI fails, find the cause before any other work.

- [ ] **Step 6: Close the issues and file the follow-up work**

1. Close #9 and #10 with a comment that names the commit and the transcript.
2. File these items, each with the facts from this plan:
   - `Ringerrr/nz_controller`, comment on #666: take `smartwire-python 1.17.6+smart.9` in place of the vendored `nzpy`. It adds the closed-connection fix and the September security fixes that the vendored copy does not have. The import name changes from `nzpy` to `smartwire`. `NZPY_CLIENT_TYPE` keeps its name.
   - `Ringerrr/FeatureFactory`, comment on #177: move from IBM `nzpy` 1.17.7 to `smartwire-python 1.17.6+smart.9`, test external tables, then remove `_guard_against_eof`.
   - This repository: `smartwire-go` announces client type 12. Check `nzsession abort` on NPS 7 for a Go session.
   - This repository: Kerberos and TLS live tests for `smartwire-python`, and `Connection._sock` after a TLS upgrade.
   - This repository: the CI step `shipped wheels must match the driver-src rebuild` passes when it finds no built wheel, and it never checks the copy in `smartwire-sqlalchemy/wheels/`.
   - The `pg_smf` repository: it vendors an older wheel and pins `smartwire-python==`.
3. Tell Adam in Slack that the build is ready, with the link to the wheel and the change log.

---

## Rollback

The release is one wheel file and source edits in one repository. No user installs it automatically.

1. `git revert` the commits of Tasks 1 to 5 on `main`, newest first, and push. The revert restores the two `smart.8` wheel files whole.
2. A user who installed `smart.9` and needs the old client type sets `NZPY_CLIENT_TYPE=python`. That switch needs no new build.
3. No database object changes. The live test drops its own table.

## Review findings not adopted

Two adversarial reviews ran on 2026-10-07 (runtime and wire behaviour; release mechanics). Each finding is in this plan, with these exceptions:

- **Reject `timeout=0` in `Connection.__init__`.** A non-blocking socket was not usable before this release. The change is outside issues #9 and #10. The `_ExactFile` docstring now states the mode that it needs.
- **A behavioural TLS test with a stub `ssl` context.** The reviewer proposed it and did not write it. It is in the follow-up issue for TLS tests. The source-level test stays.
- **`LOGDIR` on the external table load in the live test.** The option syntax is not verified on both generations. The script removes its own work directory.
- **`smartwire-sqlalchemy/driver-src/README-SMART.md` names an old sqlalchemy wheel (`smart.3`).** It is a different package and is not part of this release.
- **`core.py` comments near the `ANALYZE` prepare still say "python client".** The prepare rule depends on the server version, not on the client type, and the live step `parameters` passes on both generations as an ODBC session. The comments are in the follow-up list.

## Second review round, after execution of Tasks 1 to 5 (2026-10-07)

A third reviewer checked the amended plan while the tasks ran. These findings changed the code after the first live proof, before any push. The edit scripts above are therefore not the final source: the commits are.

- **The `REMOTESOURCE` pattern also matched text that is not the option** (a string value such as `'REMOTESOURCE python'`, an alias, `remotesource.odbc`). The pattern now needs a word boundary on the left and a real end on the right, and `Cursor.execute` rewrites only a statement that has the keyword `EXTERNAL`.
- **The rewrite read the module value at execute time.** A connection now records the type that it announced.
- **The live test did not prove the rewrite of a value with no quotes.** Its second pass now sends `REMOTESOURCE JDBC`, which both generations refuse from an ODBC session.
- New tests: `Cursor.execute` through the real method, `REMOTESOURCE_AUTOADAPT = False`, a reason that is not UTF-8, a wrong switch value with warnings as errors. Each test in `handshake_server_test.py` now runs under the 20-second alarm, and the fake server no longer waits 5 seconds.
- Not adopted: atomic edit scripts and the PATH line in each block (the plan is executed); the note position in `SKILL.md`.

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
