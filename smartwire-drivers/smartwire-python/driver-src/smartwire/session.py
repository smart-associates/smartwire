# Copyright (c) 2026 Smart Associates Limited. Apache License 2.0.
"""Session settings (#102). The contract is docs/session-settings.md.

The catalog file session-settings.json (package data) is the only list of
settings. A site file named by SMARTWIRE_SESSION_CATALOG replaces or adds
rows. This module resolves the settings of one connection from the four
sources, checks every value against its catalog row, and builds the SQL
statements. It does no network I/O: core.Connection runs the statements.
"""
import configparser
import json
import math
import os
import re
import stat
import sys

CATALOG_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "session-settings.json")
ENV_CATALOG = "SMARTWIRE_SESSION_CATALOG"
ENV_MACHINE_FILE = "SMARTWIRE_SESSION_MACHINE_FILE"
ENV_USER_FILE = "SMARTWIRE_SESSION_USER_FILE"
ENV_PREFIX = "SMARTWIRE_SESSION_"
_RESERVED_ENV = (ENV_CATALOG, ENV_MACHINE_FILE, ENV_USER_FILE)

# The uid that must own the machine file. Tests replace it.
MACHINE_FILE_OWNER_UID = 0

_INT_RE = re.compile(r"[+-]?[0-9]+\Z")
_NUMBER_RE = re.compile(r"[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?\Z")
_OFFSET_RE = re.compile(r"\A\s*(UTC|GMT)?\s*[+-]?[0-9]", re.IGNORECASE)
_BOOL_TRUE = ("true", "on", "1", "yes")
_BOOL_FALSE = ("false", "off", "0", "no")


class SettingError(Exception):
    """A session setting that cannot be used. core.py raises it as the
    driver's ProgrammingError."""


def normalise(name):
    """The one name function (section 3): trim, lower case, and '-', '.'
    and spaces become '_'. Every lookup uses it on both sides."""
    text = str(name).strip().lower()
    for ch in "-. ":
        text = text.replace(ch, "_")
    return text


# ---------------------------------------------------------------- catalog

def _read_catalog_file(path, label):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as exc:
        raise SettingError("cannot read the session catalog %s %s: %s"
                           % (label, path, exc))
    rows = data.get("settings") if isinstance(data, dict) else None
    if not isinstance(rows, list):
        raise SettingError("the session catalog %s %s has no 'settings' list"
                           % (label, path))
    for i, row in enumerate(rows):
        if (not isinstance(row, dict) or not isinstance(row.get("name"), str)
                or row.get("apply") not in ("set", "client")
                or not isinstance(row.get("rule_order"), int)
                or not isinstance(row.get("is_active"), bool)):
            raise SettingError(
                "the session catalog %s %s: row %d needs name, rule_order, "
                "apply ('set' or 'client') and is_active" % (label, path, i))
        if (row["is_active"] and row["apply"] == "set"
                and "{value}" not in (row.get("sql_template") or "")):
            raise SettingError(
                "the session catalog %s %s: active row '%s' has no "
                "sql_template with {value}" % (label, path, row["name"]))
    return rows


def load_catalog(env=None):
    """The shipped rows, then the site rows. A site row replaces the shipped
    row with the same normalised name, or adds a row. Returns a dict from
    every normalised name and alias to its row."""
    env = os.environ if env is None else env
    rows = {}
    for row in _read_catalog_file(CATALOG_FILE, "file"):
        rows[normalise(row["name"])] = row
    site = env.get(ENV_CATALOG)
    if site:
        for row in _read_catalog_file(site, "named by " + ENV_CATALOG):
            rows[normalise(row["name"])] = row
    index = {}
    for key, row in rows.items():
        index[key] = row
    for key, row in rows.items():
        for alias in row.get("aliases") or ():
            index.setdefault(normalise(alias), row)
    return index


def lookup(index, name, source):
    row = index.get(normalise(name))
    if row is None:
        raise SettingError("unknown session setting '%s' (from %s)"
                           % (name, source))
    if not row.get("is_active"):
        raise SettingError("session setting '%s' is not enabled: %s (from %s)"
                           % (name, row.get("reason_excluded"), source))
    return row


# ---------------------------------------------------------------- values

def _available_timezones():
    try:
        import zoneinfo
    except ImportError:
        try:
            from backports import zoneinfo
        except ImportError:
            return None
    return zoneinfo.available_timezones()


def to_literal(row, value, source):
    """Check value against the row; return (checked value, SQL literal).
    The literal is built from the checked value only (section 5)."""
    kind = row.get("type")
    name = row["name"]

    def bad(why):
        return SettingError("session setting '%s': %s (from %s)"
                            % (name, why, source))

    if isinstance(value, bool) and kind != "bool":
        raise bad("a %s value is needed, not %r" % (kind, value))
    if kind == "string":
        if not isinstance(value, str):
            raise bad("a string is needed, not %r" % (value,))
        text = value
    else:
        text = str(value).strip()

    if kind == "bool":
        if isinstance(value, bool):
            flag = value
        elif text.lower() in _BOOL_TRUE:
            flag = True
        elif text.lower() in _BOOL_FALSE:
            flag = False
        else:
            raise bad("%r is not true/false/on/off/1/0/yes/no" % (value,))
        return flag, ("TRUE" if flag else "FALSE")

    if kind == "int":
        if not _INT_RE.match(text):
            raise bad("%r is not a decimal integer" % (value,))
        number = int(text)
        _check_range(row, number, bad)
        return number, str(number)

    if kind == "number":
        if not _NUMBER_RE.match(text):
            raise bad("%r is not a decimal number" % (value,))
        number = float(text)
        if not math.isfinite(number):
            raise bad("%r is not a finite number" % (value,))
        _check_range(row, number, bad)
        return number, repr(number)

    if kind == "enum":
        for allowed in row.get("allowed") or ():
            if text.lower() == str(allowed).lower():
                return str(allowed).upper(), str(allowed).upper()
        raise bad("%r is not one of %s"
                  % (value, ", ".join(row.get("allowed") or ())))

    if kind == "string":
        for ch in text:
            if not " " <= ch <= "~":
                raise bad("only printable ASCII (0x20..0x7E) is accepted, "
                          "not %r" % (ch,))
        limit = row.get("max_length")
        if limit is not None and len(text) > limit:
            raise bad("%d characters is more than the maximum %d"
                      % (len(text), limit))
        return text, "'" + text.replace("'", "''") + "'"

    if kind == "timezone":
        if _OFFSET_RE.match(text):
            raise bad("%r is an offset; give an IANA zone name such as "
                      "Europe/Warsaw" % (value,))
        if text != "UTC":
            zones = _available_timezones()
            if zones is None:
                raise bad("the time zone cannot be checked: this Python (%d.%d)"
                          " has no zoneinfo module; use Python 3.9 or later, or "
                          "install backports.zoneinfo" % sys.version_info[:2])
            if text not in zones:
                raise bad("%r is not a time zone name that this client knows%s"
                          % (value, "" if zones else
                             " (the client has no time zone database: "
                             "install the tzdata package)"))
        return text, "'" + text + "'"

    raise bad("the catalog type %r is not supported by this driver" % (kind,))


def _check_range(row, number, bad):
    low, high = row.get("min"), row.get("max")
    if low is not None and number < low:
        raise bad("%s is less than the minimum %s" % (number, low))
    if high is not None and number > high:
        raise bad("%s is more than the maximum %s" % (number, high))


# ---------------------------------------------------------------- sources

def default_paths(env=None):
    env = os.environ if env is None else env
    if os.name == "nt":
        machine = os.path.join(env.get("ProgramData", r"C:\ProgramData"),
                               "SmartWire", "session.conf")
        user = os.path.join(env.get("APPDATA", ""), "SmartWire",
                            "session.conf")
    else:
        machine = "/etc/smartwire/session.conf"
        user = os.path.join(os.path.expanduser("~"), ".smartwire",
                            "session.conf")
    machine = env.get(ENV_MACHINE_FILE, machine)
    user = env.get(ENV_USER_FILE, user)
    return machine or None, user or None


# Windows (#102 security review): C:\ProgramData lets a standard user create
# files, so the machine file and its folder must be owned by, and writable
# only by, these SIDs.
TRUSTED_SIDS = frozenset((
    "S-1-5-18",          # SYSTEM
    "S-1-5-32-544",      # Administrators
    "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
))
# write data/add file, append/add subdir, write EA, delete child, DELETE,
# WRITE_DAC, WRITE_OWNER, MAXIMUM_ALLOWED, GENERIC_ALL, GENERIC_WRITE
WRITE_MASK = (0x2 | 0x4 | 0x10 | 0x40 | 0x10000 | 0x40000 | 0x80000
              | 0x02000000 | 0x10000000 | 0x40000000)
ACCESS_ALLOWED_ACE_TYPE = 0
ACCESS_DENIED_ACE_TYPE = 1
INHERIT_ONLY_ACE = 0x08


def windows_acl_verdict(kind, owner_sid, aces, user_sid=None):
    """Pure decision over a Windows security descriptor.

    aces is None for a NULL DACL (everyone has full access), else a list of
    (ace type, ace flags, SID string or None, access mask). Returns None
    when the object is acceptable, else the reason it is refused."""
    if kind == "user":
        if owner_sid != user_sid:
            return "it is owned by %s, not the current user" % owner_sid
        return None
    if owner_sid not in TRUSTED_SIDS:
        return ("it is owned by %s, not SYSTEM, Administrators or "
                "TrustedInstaller" % owner_sid)
    if aces is None:
        return "it has no DACL, so every user can write it"
    for ace_type, flags, sid, mask in aces:
        if flags & INHERIT_ONLY_ACE:
            continue        # applies to children only, not to this object
        if ace_type == ACCESS_DENIED_ACE_TYPE:
            continue
        if ace_type != ACCESS_ALLOWED_ACE_TYPE:
            if mask is None or mask & WRITE_MASK:
                return ("it has an allow entry of type %d that the driver "
                        "cannot check" % ace_type)
            continue
        if mask & WRITE_MASK and sid not in TRUSTED_SIDS:
            return "%s may write or change it (mask 0x%08x)" % (sid, mask)
    return None


FILE_ATTRIBUTE_REPARSE_POINT = 0x400


def _is_link(st):
    """A symlink, junction or other reparse point (os.lstat result)."""
    return (stat.S_ISLNK(st.st_mode)
            or bool(getattr(st, "st_file_attributes", 0)
                    & FILE_ATTRIBUTE_REPARSE_POINT))


def _advapi():
    import ctypes
    from ctypes import wintypes
    advapi = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    PV = ctypes.c_void_p
    PPV = ctypes.POINTER(ctypes.c_void_p)
    advapi.GetSecurityInfo.argtypes = [wintypes.HANDLE, wintypes.DWORD,
                                       wintypes.DWORD, PPV, PPV, PPV, PPV,
                                       PPV]
    advapi.GetSecurityInfo.restype = wintypes.DWORD
    advapi.GetNamedSecurityInfoW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD,
                                             wintypes.DWORD, PPV, PPV, PPV,
                                             PPV, PPV]
    advapi.GetNamedSecurityInfoW.restype = wintypes.DWORD
    advapi.ConvertSidToStringSidW.argtypes = [PV, ctypes.POINTER(
        wintypes.LPWSTR)]
    advapi.ConvertSidToStringSidW.restype = wintypes.BOOL
    advapi.GetAce.argtypes = [PV, wintypes.DWORD, PPV]
    advapi.GetAce.restype = wintypes.BOOL
    advapi.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD,
                                        ctypes.POINTER(wintypes.HANDLE)]
    advapi.OpenProcessToken.restype = wintypes.BOOL
    advapi.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, PV,
                                           wintypes.DWORD,
                                           ctypes.POINTER(wintypes.DWORD)]
    advapi.GetTokenInformation.restype = wintypes.BOOL
    kernel.LocalFree.argtypes = [PV]
    kernel.LocalFree.restype = PV
    kernel.GetCurrentProcess.argtypes = []
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.CloseHandle.restype = wintypes.BOOL
    return ctypes, wintypes, advapi, kernel


def _sid_text(ctypes, wintypes, advapi, kernel, psid):
    out = wintypes.LPWSTR()
    if not advapi.ConvertSidToStringSidW(psid, ctypes.byref(out)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        return out.value
    finally:
        kernel.LocalFree(ctypes.cast(out, ctypes.c_void_p))


def _windows_security(target):
    """(owner SID, aces) through advapi32, with no pywin32. target is an
    open file handle (int, from msvcrt.get_osfhandle) or a path (str)."""
    ctypes, wintypes, advapi, kernel = _advapi()
    owner = ctypes.c_void_p()
    dacl = ctypes.c_void_p()
    sd = ctypes.c_void_p()
    if isinstance(target, int):
        rc = advapi.GetSecurityInfo(target, 1, 0x1 | 0x4, ctypes.byref(owner),
                                    None, ctypes.byref(dacl), None,
                                    ctypes.byref(sd))
    else:
        rc = advapi.GetNamedSecurityInfoW(target, 1, 0x1 | 0x4,
                                          ctypes.byref(owner), None,
                                          ctypes.byref(dacl), None,
                                          ctypes.byref(sd))
    if rc != 0:
        raise OSError(rc, "GetSecurityInfo failed")
    try:
        owner_sid = _sid_text(ctypes, wintypes, advapi, kernel, owner.value)
        if not dacl.value:
            return owner_sid, None
        count = ctypes.cast(dacl.value + 4,
                            ctypes.POINTER(wintypes.WORD)).contents.value
        aces = []
        for i in range(count):
            ace = ctypes.c_void_p()
            if not advapi.GetAce(dacl, i, ctypes.byref(ace)):
                raise ctypes.WinError(ctypes.get_last_error())
            raw = ctypes.cast(ace.value, ctypes.POINTER(ctypes.c_ubyte))
            ace_type, flags = raw[0], raw[1]
            if ace_type in (ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE):
                mask = ctypes.cast(ace.value + 4, ctypes.POINTER(
                    wintypes.DWORD)).contents.value
                aces.append((ace_type, flags, _sid_text(
                    ctypes, wintypes, advapi, kernel, ace.value + 8), mask))
            else:
                aces.append((ace_type, flags, None, None))
        return owner_sid, aces
    finally:
        kernel.LocalFree(sd)


def _windows_user_sid():
    ctypes, wintypes, advapi, kernel = _advapi()
    token = wintypes.HANDLE()
    if not advapi.OpenProcessToken(kernel.GetCurrentProcess(), 0x8,
                                   ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        size = wintypes.DWORD()
        advapi.GetTokenInformation(token, 1, None, 0, ctypes.byref(size))
        buf = ctypes.create_string_buffer(size.value)
        if not advapi.GetTokenInformation(token, 1, buf, size,
                                          ctypes.byref(size)):
            raise ctypes.WinError(ctypes.get_last_error())
        psid = ctypes.cast(buf, ctypes.POINTER(ctypes.c_void_p)).contents.value
        return _sid_text(ctypes, wintypes, advapi, kernel, psid)
    finally:
        kernel.CloseHandle(token)


def _check_windows(path, kind, fd):
    """The open file (by handle) and, for the machine file, its folder (by
    path, after the reparse check)."""
    import msvcrt
    targets = [(path, msvcrt.get_osfhandle(fd))]
    if kind == "machine":
        folder = os.path.dirname(os.path.abspath(path))
        targets.append((folder, folder))
    user_sid = _windows_user_sid() if kind == "user" else None
    for label, target in targets:
        try:
            owner_sid, aces = _windows_security(target)
        except OSError as exc:
            raise SettingError("the %s session file %s is refused: cannot "
                               "read the security of %s: %s"
                               % (kind, path, label, exc))
        why = windows_acl_verdict(kind, owner_sid, aces, user_sid)
        if why:
            raise SettingError("the %s session file %s is refused: %s%s"
                               % (kind, path, "" if label == path else
                                  "its folder %s: " % label, why))


def _check_owner(path, st, kind, fd=None):
    """st is os.fstat of the open fd: the check and the read use one file."""
    if os.name == "nt":
        _check_windows(path, kind, fd)
        return
    if os.name != "posix":
        return
    if not stat.S_ISREG(st.st_mode):
        raise SettingError("the %s session file %s is refused: it is not a "
                           "regular file" % (kind, path))
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        raise SettingError("the %s session file %s is refused: it is group-"
                           "writable or world-writable" % (kind, path))
    want = MACHINE_FILE_OWNER_UID if kind == "machine" else os.geteuid()
    if st.st_uid != want:
        raise SettingError("the %s session file %s is refused: it is owned by "
                           "uid %d, not %s" % (kind, path, st.st_uid,
                                               "root" if kind == "machine"
                                               else "the current user"))


def _open_checked(path, kind):
    """Refuse a link or reparse point (the file or its folder), open the
    file, check it through the open descriptor, and return a text file
    object on that descriptor. None when the file does not exist."""
    try:
        lst = os.lstat(path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise SettingError("cannot read the %s session file %s: %s"
                           % (kind, path, exc))
    folder = os.path.dirname(os.path.abspath(path))
    if _is_link(lst):
        raise SettingError("the %s session file %s is refused: it is a "
                           "symbolic link, junction or reparse point"
                           % (kind, path))
    try:
        if _is_link(os.lstat(folder)):
            raise SettingError("the %s session file %s is refused: its folder"
                               " %s is a symbolic link, junction or reparse "
                               "point" % (kind, path, folder))
    except OSError as exc:
        raise SettingError("cannot read the folder of the %s session file "
                           "%s: %s" % (kind, path, exc))
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) \
        | getattr(os, "O_BINARY", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        raise SettingError("cannot read the %s session file %s: %s"
                           % (kind, path, exc))
    try:
        _check_owner(path, os.fstat(fd), kind, fd)
        return open(fd, "r", encoding="utf-8", closefd=True)
    except BaseException:
        os.close(fd)
        raise


def _section_matches(section, host, port, database):
    m = re.match(r"\A(.+):([0-9]+)/(.+)\Z", section.strip())
    if not m:
        return False
    return (m.group(1).lower() == str(host or "").lower()
            and int(m.group(2)) == int(port)
            and m.group(3).lower() == str(database or "").lower())


def read_file(path, kind, host, port, database):
    """Returns {key: value} for this target: [default], then the matching
    [host:port/database] section on top. A missing file gives {}."""
    f = _open_checked(path, kind)
    if f is None:
        return {}
    # Only '=' separates key and value: ':' stays free for the
    # [host:port/database] section names (configparser never splits a
    # section header).
    parser = configparser.ConfigParser(
        delimiters=("=",), comment_prefixes=("#", ";"),
        inline_comment_prefixes=None, interpolation=None,
        default_section="\x00none", strict=True)
    try:
        with f:
            parser.read_file(f, source=path)
    except configparser.MissingSectionHeaderError as exc:
        raise SettingError("cannot parse the %s session file %s: line %s: "
                           "no [section] header before it"
                           % (kind, path, exc.lineno))
    except configparser.ParsingError as exc:
        lines = ", ".join(str(n) for n, _ in exc.errors)
        raise SettingError("cannot parse the %s session file %s: line %s: "
                           "not 'key = value'" % (kind, path, lines))
    except configparser.Error as exc:
        line = getattr(exc, "lineno", None)
        raise SettingError("cannot parse the %s session file %s%s: %s"
                           % (kind, path, "" if line is None
                              else ": line %s" % line, exc.message))
    except (OSError, UnicodeDecodeError) as exc:
        raise SettingError("cannot read the %s session file %s: %s"
                           % (kind, path, exc))
    values = {}
    for section in parser.sections():
        if section.strip().lower() == "default":
            values.update(parser.items(section))
    for section in parser.sections():
        if _section_matches(section, host, port, database):
            values.update(parser.items(section))
    return values


def resolve(host, port, database, session=None, env=None):
    """The settings of one connection, after precedence (section 4).

    Returns a list of (row, checked value, literal, source) in rule_order.
    Raises SettingError for any bad name, value or file."""
    env = os.environ if env is None else env
    index = load_catalog(env)
    machine, user = default_paths(env)
    sources = []
    if machine:
        sources.append(("machine file " + machine,
                        read_file(machine, "machine", host, port, database)))
    if user:
        sources.append(("user file " + user,
                        read_file(user, "user", host, port, database)))
    env_values = {}
    for key, value in env.items():
        if key.startswith(ENV_PREFIX) and key not in _RESERVED_ENV:
            env_values["%s" % key[len(ENV_PREFIX):]] = value
    sources.append(("environment " + ENV_PREFIX + "*", env_values))
    if session is not None:
        if not isinstance(session, dict):
            raise SettingError("connect(session=...) must be a dict, not %s"
                               % type(session).__name__)
        sources.append(("connect(session=...)", session))

    chosen = {}
    for source, values in sources:
        seen = {}
        for name, value in values.items():
            row = lookup(index, name, source)
            key = normalise(row["name"])
            if key in seen:
                raise SettingError("session setting '%s' is given twice in "
                                   "%s (as '%s' and '%s')"
                                   % (row["name"], source, seen[key], name))
            seen[key] = name
            chosen[key] = (row, value, source)

    result = []
    for row, value, source in chosen.values():
        checked, literal = to_literal(row, value, source)
        result.append((row, checked, literal, source))
    result.sort(key=lambda r: r[0]["rule_order"])
    return result


def statements(resolved):
    """(row, sql, checked value, source) for each active 'set' row."""
    out = []
    for row, checked, literal, source in resolved:
        if row["apply"] == "set":
            out.append((row, row["sql_template"].replace("{value}", literal),
                        checked, source))
    return out
