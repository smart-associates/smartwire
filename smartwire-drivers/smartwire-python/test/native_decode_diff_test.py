"""Offline differential test: the optional native row decoder
(smartwire_speedups) and the pure-Python decoder give the SAME result for
every frame: the same values with the same types, or the same error.

The frames come from a generator: every NZ type that Res_read_dbos_tuple
handles (and the ones it skips), edge values, NULL bitmaps, fixed and
varying fields, valid and corrupt records, all encoding settings. The test
runs each frame through core.Connection.Res_read_dbos_tuple twice, once with
the extension and once without, and fails on any difference.
It also checks that the extension does serve the valid frames (a decoder
that always answers None would pass the first check and be useless).

Run: python3 test/native_decode_diff_test.py
Needs the built extension (cd speedups && maturin build --release, then
install the wheel or put its folder on PYTHONPATH). With no extension the
test prints SKIP and exits 0; set SMARTWIRE_REQUIRE_NATIVE=1 to make a
missing extension a failure (CI of the extension must set it).
"""
import io
import logging
import math
import os
import random
import struct
import subprocess
import sys
import types
from collections import deque

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
os.environ.pop("SMARTWIRE_NO_NATIVE", None)
from smartwire import core  # noqa: E402

NATIVE = core._native

T = core  # the NzType constants


def i_pack(n):
    return struct.pack("!i", n)


# ----------------------------------------------------------------- generator
def rnd_text(r, kind):
    """Bytes of a text value: ASCII, LATIN9, valid UTF-8 or garbage."""
    n = r.choice([0, 1, 2, 5, 17, 40])
    pick = r.random()
    if pick < 0.35:
        return bytes(r.randrange(32, 127) for _ in range(n))
    if pick < 0.55:
        return bytes(r.randrange(0, 256) for _ in range(n))
    if pick < 0.85:
        return "".join(r.choice("aé€Ž漢😀x ") for _ in range(n)).encode("utf8")
    return bytes(r.choice([0x80, 0xC3, 0xA9, 0xFF, 0x41, 0xE2, 0x82])
                 for _ in range(n))


def rnd_int(r, size):
    lim = 1 << (8 * size - 1)
    return r.choice([0, 1, -1, lim - 1, -lim, r.randrange(-lim, lim),
                     r.randrange(max(-1000, -lim), min(1000, lim))])


def make_field(r, nztype):
    """(fixed?, field_size, true_size, payload bytes, extra)."""
    if nztype in (T.NzTypeInt1, T.NzTypeInt2, T.NzTypeInt, T.NzTypeInt8):
        size = {T.NzTypeInt1: 1, T.NzTypeInt2: 2, T.NzTypeInt: 4,
                T.NzTypeInt8: 8}[nztype]
        return True, size, size, int(rnd_int(r, size)).to_bytes(
            size, "little", signed=True)
    if nztype == T.NzTypeDouble:
        v = r.choice([0.0, -0.0, 1.5, -2.5e10, 1e-310, float("inf"),
                      float("-inf"), float("nan"), r.uniform(-1e12, 1e12)])
        return True, 8, 8, struct.pack("<d", v)
    if nztype == T.NzTypeFloat:
        raw = r.choice([struct.pack("<f", 1.25), struct.pack("<f", -0.0),
                        struct.pack("<I", 0x7fc00000),
                        struct.pack("<I", 0x7f800000),
                        struct.pack("<I", r.getrandbits(32))])
        return True, 4, 4, raw
    if nztype == T.NzTypeBool:
        return True, 1, 1, bytes([r.choice([0, 1, 1, 2, 255])])
    if nztype == T.NzTypeDate:
        d = r.choice([0, -1, 1, -365, -730119, -730120, -730121,
                      2958465 - 730119, 2958466 - 730119, -2451545,
                      -2451546, r.randrange(-3000000, 4000000)])
        return True, 4, 4, struct.pack("<i", d)
    if nztype == T.NzTypeTime:
        t = r.choice([0, 1, 999999, 86399999999, 86400000000, -1,
                      12 * 3600 * 10 ** 6 + 345678, 1 << 40,
                      r.randrange(0, 86400000000)])
        return True, 8, 8, struct.pack("<q", t)
    if nztype == T.NzTypeTimestamp:
        day = 86400000000
        if r.random() < 0.1:  # abstime, 4 bytes
            return True, 4, 4, struct.pack("<i", r.randrange(-10 ** 9, 2 * 10 ** 9))
        t = r.choice([0, 1, -1, day, -day, 3661000042, (-2451545 - 1) * day,
                      -2451545 * day, -2451545 * day - 1,
                      (2958466 - 100) * day, (2958466 + 5) * day,
                      -(730119 + 800000) * day,
                      r.randrange(-2 * 10 ** 17, 2 * 10 ** 17),
                      r.randrange(-10 ** 15, 10 ** 15)])
        return True, 8, 8, struct.pack("<q", t)
    if nztype == T.NzTypeNumeric:
        prec = r.choice([1, 4, 9, 10, 18, 19, 30, 38])
        scale = r.choice([0, 1, prec // 2, prec - 1, prec])
        parts = 1 if prec <= 9 else 2 if prec <= 18 else 4
        true_parts = parts
        if r.random() < 0.05:
            true_parts = r.choice([1, 2, 3, 4, 8])  # count mismatch
        if r.random() < 0.03:
            scale = r.choice([38, 40, 255])
        limit = min(10 ** prec - 1, (1 << (32 * parts - 1)) - 1)
        if r.random() < 0.15:
            v = r.getrandbits(32 * parts)  # any bits, may be 38+ digits
        else:
            v = r.choice([0, 1, -1, limit, -limit, r.randint(-limit, limit)])
        words = [(v >> (32 * (parts - 1 - i))) & 0xffffffff
                 for i in range(parts)]
        raw = b"".join(struct.pack("<I", w) for w in words)
        if r.random() < 0.03:
            raw = raw[:r.randrange(0, len(raw))]
        return True, (prec << 8) | (scale & 0xff), 4 * true_parts, raw
    if nztype == T.NzTypeChar:
        n = r.choice([1, 3, 8, 20])
        raw = rnd_text(r, "char")[:n].ljust(n, b" ")
        return True, n, n, raw
    if nztype in (T.NzTypeInterval, T.NzTypeTimeTz):
        return True, 12, 12, struct.pack("<qi", r.randrange(-10 ** 11, 10 ** 11),
                                         r.randrange(-30, 30))
    if nztype in (T.NzTypeRecAddr, T.NzTypeMoney):
        return True, 8, 8, struct.pack("<q", r.randrange(0, 1000))
    # varying: u16 length word (including itself) and the bytes
    raw = rnd_text(r, "var")
    n = r.choice([1, 4, 10, 30]) if nztype == T.NzTypeNChar else len(raw)
    return False, n, 0, raw


VARYING = [T.NzTypeVarChar, T.NzTypeNChar, T.NzTypeNVarChar,
           T.NzTypeVarBinary, T.NzTypeGeometry, T.NzTypeJson, T.NzTypeJsonb,
           T.NzTypeJsonpath, T.NzTypeVarFixedChar, T.NzTypeVector,
           T.NzTypeUnknown]
FIXED = [T.NzTypeInt1, T.NzTypeInt2, T.NzTypeInt, T.NzTypeInt8,
         T.NzTypeDouble, T.NzTypeFloat, T.NzTypeBool, T.NzTypeDate,
         T.NzTypeTime, T.NzTypeTimestamp, T.NzTypeNumeric, T.NzTypeChar,
         T.NzTypeInterval, T.NzTypeTimeTz, T.NzTypeMoney, T.NzTypeRecAddr]
ALL_TYPES = VARYING + FIXED


def make_frame(r, types_list, nulls_allowed, corrupt):
    """(tupdesc, frame bytes)."""
    n = len(types_list)
    fields = [make_field(r, t) for t in types_list]
    bitmaplen = (n + 7) // 8
    bits = bytearray(bitmaplen)
    perm = list(range(n))
    if r.random() < 0.3:
        r.shuffle(perm)
    for c in range(n):
        if nulls_allowed and r.random() < 0.25:
            bits[perm[c] // 8] |= 1 << (perm[c] % 8)
    body = bytearray(b"\x00\x00" + bytes(bits))
    offsets = [0] * n
    for c, (fixed, _, _, payload) in enumerate(fields):
        if fixed:
            offsets[c] = len(body)
            body += payload
    fixed_size = len(body)
    vdex = 0
    for c, (fixed, _, _, payload) in enumerate(fields):
        if not fixed:
            offsets[c] = vdex
            vdex += 1
            body += struct.pack("<H", 2 + len(payload)) + payload
            if (2 + len(payload)) % 2:
                body += b"\x00"
    td = core.DbosTupleDesc()
    td.numFields = n
    td.nullsAllowed = 1 if nulls_allowed else 0
    td.fixedFieldsSize = fixed_size
    for c in range(n):
        td.field_type.append(types_list[c])
        td.field_size.append(fields[c][1])
        td.field_trueSize.append(fields[c][2])
        td.field_offset.append(offsets[c])
        td.field_physField.append(perm[c])
        td.field_fixedSize.append(1 if fields[c][0] else 0)
        td.field_logField.append(c)
        td.field_nullAllowed.append(1)
        td.field_springField.append(0)
    data = bytes(body)
    if corrupt:
        how = r.randrange(5)
        b = bytearray(data)
        if how == 0 and b:
            b = b[:r.randrange(0, len(b))]
        elif how == 1 and b:
            for _ in range(r.randrange(1, 4)):
                b[r.randrange(len(b))] = r.randrange(256)
        elif how == 2 and len(b) > fixed_size + 1:
            b[fixed_size:fixed_size + 2] = r.choice(
                [b"\x00\x00", b"\x01\x00", b"\xff\xff", b"\x03\x00"])
        elif how == 3:
            td.fixedFieldsSize = r.choice([0, 1, len(b), len(b) + 5, -1])
        else:
            td.field_offset[r.randrange(n)] = r.choice([-1, 10 ** 6, n + 1])
        data = bytes(b)
    return td, data


# -------------------------------------------------------------------- driver
def conn_with(frame, char_enc, client_enc, json_enc, text_values, debug):
    stream = io.BytesIO(i_pack(0) + i_pack(len(frame)) + frame)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    log = logging.getLogger("smartwire.nativetest")
    log.handlers[:] = [logging.NullHandler()]
    log.propagate = False
    log.setLevel(logging.DEBUG if debug else logging.WARNING)
    conn.log = log
    conn._char_varchar_encoding = char_enc
    conn._client_encoding = client_enc
    conn._json_encoding = json_enc
    conn._text_values = text_values
    return conn


def canon(value):
    if isinstance(value, float) and math.isnan(value):
        return ("float", "nan", struct.pack("<d", value))
    return (type(value).__name__, repr(value))


def run(td, frame, native, cfg):
    core._native = NATIVE if native else None
    conn = conn_with(frame, *cfg)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    td._native_plan = None
    try:
        core.Connection.Res_read_dbos_tuple(conn, cursor, td)
    except Exception as e:  # noqa: BLE001
        return ("error", type(e).__name__, repr(e.args))
    finally:
        core._native = NATIVE
    return ("row", [canon(v) for v in cursor._cached_rows[0]]
            if cursor._cached_rows else None)


CONFIGS = [  # char_enc, client_enc, json_enc, text_values, debug
    ("latin9", "utf8", "auto", False, False),
    ("utf8", "latin9", "latin9", False, False),
    ("utf8", "utf8", "utf8", False, False),
    ("cp1252", "cp1252", "auto", False, False),     # codec the extension skips
    ("iso8859-15", "utf-8", "auto", False, False),  # other names, same codecs
    ("latin9", "utf8", "auto", True, False),        # text_values: Python only
    ("latin9", "utf8", "auto", False, True),        # DEBUG on: Python only
]


def frames(seed, count):
    r = random.Random(seed)
    for i in range(count):
        nulls = r.random() < 0.6
        corrupt = r.random() < 0.15
        if r.random() < 0.5:
            tl = [r.choice(ALL_TYPES) for _ in range(r.randrange(1, 12))]
        else:  # one type in many columns: every type gets its own run
            tl = [r.choice(ALL_TYPES)] * r.randrange(1, 4)
        td, data = make_frame(r, tl, nulls, corrupt)
        yield td, data, corrupt, tl


def test_every_type_alone_and_mixed():
    differences = []
    total = served = clean = 0
    for td, data, corrupt, tl in frames(20261213, 6000):
        for cfg in CONFIGS:
            a = run(td, data, True, cfg)
            b = run(td, data, False, cfg)
            total += 1
            if a != b:
                differences.append((tl, cfg, a, b))
            if not corrupt and cfg[3] is False and cfg[4] is False:
                clean += 1
                conn = conn_with(data, *cfg)
                core._native = NATIVE
                plan = core._native_plan(conn, td)
                if plan and plan.decode(data) is not None:
                    served += 1
    assert not differences, "%d differences, first: %r" % (
        len(differences), differences[0])
    ratio = served / clean
    assert ratio > 0.25, "the extension served only %.0f%% of valid frames" % (
        100 * ratio)
    print("ok   %d frame runs equal (native vs pure); extension served "
          "%.0f%% of the valid frames" % (total, 100 * ratio))


def test_each_supported_type_is_served_natively():
    r = random.Random(5)
    supported = [t for t in ALL_TYPES if t in core._NATIVE_KIND]
    for t in supported:
        hit = 0
        for _ in range(60):
            td, data = make_frame(r, [t], False, False)
            conn = conn_with(data, "latin9", "utf8", "auto", False, False)
            plan = core._native_plan(conn, td)
            assert plan, t
            if plan.decode(data) is not None:
                hit += 1
        assert hit > 10, "type %d is never served natively (%d/60)" % (t, hit)
    print("ok   each of the %d supported types is served natively"
          % len(supported))


def test_known_edges():
    cfg = CONFIGS[0]
    cases = {
        "date BC": (T.NzTypeDate, struct.pack("<i", -800000)),
        "date year 9999": (T.NzTypeDate, struct.pack("<i", 2958465 - 730119)),
        "timestamp BC": (T.NzTypeTimestamp,
                         struct.pack("<q", -2451545 * 86400000000 - 5)),
        "time 24h": (T.NzTypeTime, struct.pack("<q", 86400000000)),
        "numeric 38 digits": (T.NzTypeNumeric, None),
    }
    for name, (t, raw) in cases.items():
        r = random.Random(1)
        td, data = make_frame(r, [t], False, False)
        if raw is not None:
            off = td.field_offset[0]
            data = data[:off] + raw + data[off + len(raw):]
        assert run(td, data, True, cfg) == run(td, data, False, cfg), name
    print("ok   BC, year 9999, 24h and 38-digit edge cases equal")


def test_no_extension_is_the_default_path():
    code = (
        "import os, sys\n"
        "os.environ['SMARTWIRE_NO_NATIVE'] = '1'\n"
        "sys.path.insert(0, %r)\n"
        "from smartwire import core\n"
        "assert core._native is None and not core.native_decoder_active()\n"
        "print('forced-pure')\n" % os.path.join(HERE, "..", "driver-src"))
    out = subprocess.run([sys.executable, "-c", code],
                         capture_output=True, text=True, env=dict(
                             os.environ, PYTHONPATH=os.pathsep.join(
                                 p for p in sys.path if p)))
    assert out.returncode == 0 and "forced-pure" in out.stdout, out
    # The module imports with no extension on the path at all.
    # None in sys.modules makes "import smartwire_speedups" fail as if it
    # were not installed, also when the CI job has installed it.
    code2 = code.replace("os.environ['SMARTWIRE_NO_NATIVE'] = '1'\n",
                         "sys.modules['smartwire_speedups'] = None\n")
    env = dict(os.environ)
    env.pop("PYTHONPATH", None)
    out = subprocess.run([sys.executable, "-c", code2],
                         capture_output=True, text=True, env=env)
    assert out.returncode == 0, out.stderr
    print("ok   SMARTWIRE_NO_NATIVE=1 and a missing extension give pure Python")


def test_wrong_abi_extension_is_refused():
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "smartwire_speedups.py"), "w") as f:
            f.write("ABI = 999\nclass Plan: pass\n")
        code = (
            "import sys\nsys.path.insert(0, %r)\nsys.path.insert(0, %r)\n"
            "from smartwire import core\n"
            "assert core._native is None\nprint('refused')\n"
            % (d, os.path.join(HERE, "..", "driver-src")))
        out = subprocess.run([sys.executable, "-c", code],
                             capture_output=True, text=True)
        assert out.returncode == 0 and "refused" in out.stdout, out
        assert "ABI 999" in out.stderr, out.stderr  # one warning, not silent
    print("ok   an extension with another ABI is refused with a warning")


def run_hook(td, frame, cfg):
    """Like run(), but with core._native as the caller set it."""
    conn = conn_with(frame, *cfg)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    td._native_plan = None
    try:
        core.Connection.Res_read_dbos_tuple(conn, cursor, td)
    except Exception as e:  # noqa: BLE001
        return ("error", type(e).__name__, repr(e.args))
    return ("row", [canon(v) for v in cursor._cached_rows[0]]
            if cursor._cached_rows else None)


def test_fuzz_random_bytes_and_plans():
    """Random bytes against random plans (also plans that match no frame):
    no crash; native gives the same value as pure Python, or declines."""
    r = random.Random(20261214)
    runs = declined = served = 0
    cfg = CONFIGS[0]
    for i in range(4000):
        tl = [r.choice(ALL_TYPES) for _ in range(r.randrange(1, 8))]
        td, data = make_frame(r, tl, r.random() < 0.5, r.random() < 0.3)
        mode = i % 4
        if mode == 1:    # random bytes of random length
            data = bytes(r.randrange(256) for _ in range(r.randrange(0, 80)))
        elif mode == 2:  # a frame of another plan: it matches no frame
            _, data = make_frame(r, [r.choice(ALL_TYPES) for _ in range(
                r.randrange(1, 8))], r.random() < 0.5, False)
        elif mode == 3 and data:  # flip a few bytes of a good frame
            b = bytearray(data)
            for _ in range(r.randrange(1, 4)):
                b[r.randrange(len(b))] = r.randrange(256)
            data = bytes(b)
        runs += 1
        assert run(td, data, True, cfg) == run(td, data, False, cfg), (i, tl)
        if i % 25 == 0:  # the extension fails on this frame: Python decides
            core._native = types.SimpleNamespace(
                Plan=_FakeNative(ValueError("injected")).Plan)
            try:
                assert run_hook(td, data, cfg) == run(td, data, False, cfg), i
            finally:
                core._native = NATIVE
        core._native = NATIVE
        plan = core._native_plan(conn_with(data, *cfg), td)
        if not plan:
            continue
        got = plan.decode(data)  # must not raise
        if got is None:
            declined += 1
        else:
            served += 1
            assert run(td, data, False, cfg) == (
                "row", [canon(v) for v in got]), (i, tl)
    assert served > 100 and declined > 100, (served, declined)
    print("ok   fuzz: %d runs, native served %d, declined %d, no crash"
          % (runs, served, declined))


class _RaisingPlan:
    """A native Plan whose decode fails, as after a Rust panic or a Decimal
    error inside the extension."""
    def __init__(self, exc):
        self.exc = exc

    def decode(self, data):
        raise self.exc


class _FakeNative:
    def __init__(self, exc):
        self.exc = exc

    def Plan(self, *a):
        return _RaisingPlan(self.exc)


def test_native_failure_falls_back_with_one_warning():
    class Panic(BaseException):  # pyo3_runtime.PanicException is one
        pass
    for exc in (Panic("boom"), ValueError("bad date"), OverflowError("x")):
        r = random.Random(7)
        td, data = make_frame(r, [T.NzTypeInt, T.NzTypeVarChar], False, False)
        cfg = CONFIGS[0]
        want = run(td, data, False, cfg)
        # Plan.__init__ of the fake raises on decode only; the hook builds
        # the plan with core._native_plan, which calls _native.Plan.
        core._native = types.SimpleNamespace(Plan=_FakeNative(exc).Plan)
        conn = conn_with(data + data + data, *cfg)
        records = []
        h = logging.Handler()
        h.emit = records.append
        conn.log.addHandler(h)
        got = []
        try:
            for _ in range(3):  # three rows, one connection
                conn._read = io.BytesIO(
                    i_pack(0) + i_pack(len(data)) + data).read
                cur = types.SimpleNamespace(_cached_rows=deque())
                td._native_plan = getattr(td, "_native_plan", None)
                core.Connection.Res_read_dbos_tuple(conn, cur, td)
                got.append(("row", [canon(v) for v in cur._cached_rows[0]]))
        finally:
            core._native = NATIVE
        assert all(g == want for g in got), (got, want)
        warns = [x for x in records if x.levelno == logging.WARNING]
        assert len(warns) == 1, len(warns)
    print("ok   a failing native decode falls back to Python, one WARNING "
          "per connection")


def test_plan_is_rebuilt_when_an_encoding_changes():
    if NATIVE is None:
        return
    r = random.Random(3)
    td, data = make_frame(r, [T.NzTypeVarChar], False, False)
    cfg = CONFIGS[0]
    conn = conn_with(data, *cfg)
    core._native = NATIVE
    keys = []
    orig = core._native_plan
    def spy(c, t):
        keys.append((c._char_varchar_encoding, c._client_encoding))
        return orig(c, t)
    core._native_plan = spy
    try:
        cur = types.SimpleNamespace(_cached_rows=deque())
        td._native_plan = None
        for ce in ("utf8", "utf8", "latin9"):
            conn._client_encoding = ce  # as handle_PARAMETER_STATUS does
            conn._read = io.BytesIO(i_pack(0) + i_pack(len(data)) + data).read
            core.Connection.Res_read_dbos_tuple(conn, cur, td)
    finally:
        core._native_plan = orig
    assert keys == [("latin9", "utf8"), ("latin9", "latin9")], keys
    print("ok   the cached Plan is rebuilt when client_encoding changes")


if __name__ == "__main__":
    test_no_extension_is_the_default_path()
    test_wrong_abi_extension_is_refused()
    if NATIVE is None:
        if os.environ.get("SMARTWIRE_REQUIRE_NATIVE") == "1":
            print("FAIL smartwire_speedups is not installed")
            sys.exit(1)
        print("SKIP differential checks: smartwire_speedups is not installed")
        sys.exit(0)
    test_native_failure_falls_back_with_one_warning()
    test_plan_is_rebuilt_when_an_encoding_changes()
    test_fuzz_random_bytes_and_plans()
    test_known_edges()
    test_each_supported_type_is_served_natively()
    test_every_type_alone_and_mixed()
    print("all ok")
