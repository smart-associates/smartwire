# (#986) Session settings from the shared catalog session-settings.json.
# Contract: docs/session-settings.md (sections 2 to 6 and 9.1 to 9.9).
# This file is included inside `module SmartWire`. It uses only the standard
# library. Nothing here sends anything: resolve_session gives the checked
# statements, and connect applies them (apply_session!).
#
# The option space is DATA: the rows of the catalog decide the names, the
# types, the limits and the SQL. A site adds or switches rows with the file
# that SMARTWIRE_SESSION_CATALOG names, with no driver release.

const SESSION_CATALOG_FILE = joinpath(@__DIR__, "session-settings.json")
include_dependency(SESSION_CATALOG_FILE)

const ENV_SESSION_PREFIX = "SMARTWIRE_SESSION_"
const ENV_SESSION_CATALOG = "SMARTWIRE_SESSION_CATALOG"
const ENV_SESSION_MACHINE_FILE = "SMARTWIRE_SESSION_MACHINE_FILE"
const ENV_SESSION_USER_FILE = "SMARTWIRE_SESSION_USER_FILE"

# The client settings (apply = client) that this driver implements (9.1.2).
const CLIENT_SETTINGS = ("query_timeout",)
# What a sql_template must not contain (9.1.3).
const TEMPLATE_BANNED = (";", "'", "\"", "--", "/*")

"An error of the session settings: the message names the setting, the file or the row."
session_error(msg::AbstractString) = SmartWireError("session settings: " * msg)

"""
    SmartWire.normalise_setting(name) -> String

(Contract section 3) The one name function, used on both sides of every
lookup: trim, lower case, and `-`, `.` and blanks become `_`.
"""
normalise_setting(name::AbstractString) = replace(lowercase(strip(name)), r"[-. ]" => "_")

struct SettingRow
    rule_order::Int
    name::String
    aliases::Vector{String}
    apply::String                      # "set" or "client"
    sql_template::Union{String,Nothing}
    kind::String                       # bool, int, number, enum, string, timezone
    allowed::Vector{String}
    min::Union{Float64,Nothing}
    max::Union{Float64,Nothing}
    max_length::Union{Int,Nothing}
    is_active::Bool
    reason_excluded::String
end

_num(x) = x isa Real && !(x isa Bool) ? Float64(x) : nothing

"""
    SmartWire.parse_session_catalog(json_text, label) -> Vector{SettingRow}

The rows of a catalog text, with the load-time rules of the contract
(section 2 and 9.1.2 to 9.1.4). A row that breaks a rule throws: a catalog is
never used in part.
"""
function parse_session_catalog(src::AbstractString, label::AbstractString)::Vector{SettingRow}
    doc = try
        v, i = json_value(Vector{UInt8}(src), 1)
        json_ws(Vector{UInt8}(src), i) > ncodeunits(src) || error("text after the JSON value")
        v
    catch e
        e isa InterruptException && rethrow()
        throw(session_error("cannot read the session catalog $label: it is not valid JSON"))
    end
    rows = doc isa AbstractDict ? get(doc, "settings", nothing) : nothing
    rows isa Vector || throw(session_error("the session catalog $label has no 'settings' list"))
    out = SettingRow[]
    for (i, r) in enumerate(rows)
        r isa AbstractDict || throw(session_error("the session catalog $label: row $i is not an object"))
        name = get(r, "name", nothing)
        apply = get(r, "apply", nothing)
        order = get(r, "rule_order", nothing)
        active = get(r, "is_active", nothing)
        aliases = get(r, "aliases", nothing)
        aliases === nothing && (aliases = Any[])
        (name isa String && !isempty(strip(name)) && apply in ("set", "client") && order isa Int &&
         active isa Bool && aliases isa Vector && all(a -> a isa String, aliases)) ||
            throw(session_error("the session catalog $label: row $i needs name, rule_order, " *
                                "apply ('set' or 'client') and is_active"))
        bad(why) = session_error("the session catalog $label: row '$name': $why")
        apply == "client" && !(normalise_setting(name) in CLIENT_SETTINGS) &&
            throw(SmartWireError("session setting '$name': apply=client is not implemented by " *
                                 "this driver (the session catalog $label)"))
        tpl = get(r, "sql_template", nothing)
        tpl === nothing || tpl isa String || throw(bad("sql_template must be a string"))
        if apply == "set" && (tpl !== nothing || active)
            (tpl !== nothing && length(collect(eachmatch(r"\{value\}", tpl))) == 1) ||
                throw(bad("sql_template must contain {value} exactly once"))
            up = uppercase(tpl)
            (startswith(up, "SET ") || startswith(up, "ALTER SESSION SET ")) ||
                throw(bad("sql_template must start with SET or ALTER SESSION SET"))
            for b in TEMPLATE_BANNED
                occursin(b, tpl) && throw(bad("sql_template must not contain $(repr(b))"))
            end
            # The simple-query message ends at a NUL byte, and a line break
            # has no place in one SET statement.
            any(ch -> ch < ' ' || ch == '\x7f', tpl) && throw(bad("sql_template must not contain a control character"))
        end
        kind = get(r, "type", nothing)
        kind isa String || throw(bad("type must be a string"))
        allowed_raw = get(r, "allowed", nothing)
        allowed = String[]
        if allowed_raw isa Vector
            all(a -> a isa String, allowed_raw) || throw(bad("each allowed value must be a string"))
            allowed = String[a for a in allowed_raw]
        end
        if kind == "enum"
            for a in allowed
                occursin(r"^[A-Za-z0-9_]+$", a) ||
                    throw(bad("allowed value $(repr(a)) is not a plain word ([A-Za-z0-9_]+)"))
            end
        end
        ml = get(r, "max_length", nothing)
        reason = get(r, "reason_excluded", nothing)
        push!(out, SettingRow(order, name, String[a for a in aliases], apply, tpl, kind, allowed,
                              _num(get(r, "min", nothing)), _num(get(r, "max", nothing)),
                              ml isa Int && ml >= 0 ? ml : nothing, active,
                              reason isa String ? reason : ""))
    end
    out
end

"(Contract 9.8) The shipped catalog, read and checked once per process."
const SHIPPED_SETTINGS = parse_session_catalog(read(SESSION_CATALOG_FILE, String), "shipped with the driver")

# Every normalised name and alias, mapped to its row. A site row replaces a
# shipped row with the same normalised name (9.9.6) or adds a row. Two rows
# whose names or aliases collide are an error (9.1.5).
function session_index(shipped::Vector{SettingRow}, site::Vector{SettingRow})
    by_name = SettingRow[]
    for r in Iterators.flatten((shipped, site))
        k = normalise_setting(r.name)
        j = findfirst(x -> normalise_setting(x.name) == k, by_name)
        j === nothing ? push!(by_name, r) : (by_name[j] = r)
    end
    index = Dict{String,SettingRow}()
    for r in by_name, n in Iterators.flatten(((r.name,), r.aliases))
        k = normalise_setting(n)
        other = get(index, k, nothing)
        other === nothing || other.name == r.name ||
            throw(session_error("the session catalog: the name '$k' is used by both " *
                                "'$(other.name)' and '$(r.name)'"))
        index[k] = r
    end
    index
end

# ---- files ------------------------------------------------------------------------

"""
The process facts that the file checks need. Tests give their own values, so
no test reads the configuration of the real machine.
"""
struct SessionEnv
    vars::Dict{String,String}
    user_uid::Int
    machine_uid::Int      # 0 (root); a test gives its own uid
end
SessionEnv(vars::AbstractDict; user_uid::Integer=session_euid(), machine_uid::Integer=0) =
    SessionEnv(Dict{String,String}(String(k) => String(v) for (k, v) in vars), Int(user_uid), Int(machine_uid))
session_euid() = Sys.iswindows() ? 0 : Int(ccall(:geteuid, Cuint, ()))
process_session_env() = SessionEnv(ENV)

_setting(env::SessionEnv, k) = (v = get(env.vars, k, nothing); v === nothing || isempty(v) ? nothing : v)

const REFUSED_LINK = "it is a symbolic link, junction or reparse point"

# Opens a session file or the site catalog, refuses a link (the file or its
# folder), checks the owner and the mode on the OPEN file, and reads that
# same file, so nobody can exchange the file between the check and the read.
# `nothing` when the file does not exist. `trust` is :machine or :user.
function read_checked(path::String, kind::String, trust::Symbol, env::SessionEnv)
    refused(why) = session_error("the $kind $path is refused: $why")
    unreadable(e) = session_error("cannot read the $kind $path: " *
        (e isa Base.IOError ? Base.uverrorname(e.code) : sprint(showerror, e)))
    lst = try
        lstat(path)
    catch e
        e isa InterruptException && rethrow()
        throw(unreadable(e))
    end
    ispath(lst) || return nothing
    if Sys.iswindows()
        # This driver uses only the standard library, which cannot read the
        # owner and the access list of a Windows file. A use without the
        # trust check would be unsafe, so a file that exists is refused.
        throw(refused("the Julia driver cannot check the file security on Windows; use the " *
                      "environment variables SMARTWIRE_SESSION_<NAME> or connect(session=...)"))
    end
    islink(lst) && throw(refused(REFUSED_LINK))
    folder = dirname(path)
    fst = try
        lstat(folder)
    catch e
        e isa InterruptException && rethrow()
        throw(session_error("cannot read the folder of the $kind $path"))
    end
    islink(fst) && throw(refused("its folder $folder is a symbolic link, junction or reparse point"))
    isfile(lst) || throw(refused("it is not a regular file"))
    # O_NOFOLLOW: a link put there after the lstat is not followed.
    # O_NONBLOCK: a FIFO put there after the lstat cannot block the open.
    flags = Base.Filesystem.JL_O_RDONLY | ext_nofollow_flag() | EXT_O_NONBLOCK
    f = try
        Base.Filesystem.open(path, flags)
    catch e
        e isa InterruptException && rethrow()
        throw(unreadable(e))
    end
    try
        st = stat(f)
        # The identity compare refuses a file that was exchanged after the
        # lstat (it also covers a system with no O_NOFOLLOW).
        (st.device == lst.device && st.inode == lst.inode) ||
            throw(refused("it changed while the driver opened it"))
        isfile(st) || throw(refused("it is not a regular file"))
        st.mode & 0o022 == 0 || throw(refused("it is group-writable or world-writable"))
        # (9.5) The owner is compared by numeric uid, never by name.
        ok = trust === :machine ? st.uid == env.machine_uid :
             (st.uid == env.user_uid || st.uid == env.machine_uid)
        ok || throw(refused("it is owned by uid $(st.uid), not " *
                            (trust === :machine ? "root" : "the current user or root")))
        bytes = read(f)
        text = String(bytes)
        isvalid(text) || throw(session_error("cannot parse the $kind $path: it is not UTF-8 text"))
        return (text, st.size, st.mtime)
    catch e
        e isa SmartWireError && rethrow()
        e isa InterruptException && rethrow()
        throw(unreadable(e))
    finally
        Base.Filesystem.close(f)
    end
end

# (machine file, user file); `nothing` for a file that is switched off or has
# no base folder (9.4). Never a relative path.
function session_paths(env::SessionEnv)
    if Sys.iswindows()
        pd = _setting(env, "ProgramData"); ad = _setting(env, "APPDATA")
        machine = pd === nothing ? nothing : pd * "\\SmartWire\\session.conf"
        user = ad === nothing ? nothing : ad * "\\SmartWire\\session.conf"
    else
        home = _setting(env, "HOME")
        machine = "/etc/smartwire/session.conf"
        user = home === nothing ? nothing : rstrip(home, '/') * "/.smartwire/session.conf"
    end
    (machine === nothing || user === nothing) &&
        @debug "smartwire: a base folder variable is missing or empty; that session file is not used"
    # An empty value switches the file off.
    haskey(env.vars, ENV_SESSION_MACHINE_FILE) && (machine = _setting(env, ENV_SESSION_MACHINE_FILE))
    haskey(env.vars, ENV_SESSION_USER_FILE) && (user = _setting(env, ENV_SESSION_USER_FILE))
    for p in (machine, user)
        p === nothing || isabspath(p) || throw(session_error("the session file path $(repr(p)) is not absolute"))
    end
    (machine, user)
end

# True when the header `host:port/database` names this connection target,
# case-insensitive. The host may hold ':' (IPv6): the last ":<digits>/" splits.
function section_matches(section::AbstractString, host::AbstractString, port::Integer, database::AbstractString)
    m = match(r"^(.+):([0-9]+)/(.+)$"s, strip(section))
    m === nothing && return false
    p = tryparse(Int, m.captures[2])
    p !== nothing && p == port && lowercase(m.captures[1]) == lowercase(host) &&
        lowercase(m.captures[3]) == lowercase(database)
end

# The INI text of one file: `[default]` first, then the section of this
# target. Each section is its own source (9.2). Returns (section, pairs).
function parse_session_file(text::AbstractString, path, kind, host, port, database)
    bad(n, why) = session_error("cannot parse the $kind $path: line $n: $why")
    sections = Tuple{String,Int,Vector{Pair{String,String}}}[]
    for (n, raw) in enumerate(split(text, '\n'))
        line = strip(raw)
        (isempty(line) || startswith(line, '#') || startswith(line, ';')) && continue
        if startswith(line, '[')
            endswith(line, ']') || throw(bad(n, "a section header must end with ']'"))
            h = String(strip(line[2:prevind(line, lastindex(line))]))
            isempty(h) && throw(bad(n, "an empty section header"))
            any(s -> lowercase(s[1]) == lowercase(h), sections) &&
                throw(bad(n, "section [$h] is given twice"))
            push!(sections, (h, n, Pair{String,String}[]))
            continue
        end
        eq = findfirst('=', line)
        eq === nothing && throw(bad(n, "not 'key = value'"))
        isempty(sections) && throw(bad(n, "no [section] header before it"))
        k = String(strip(line[1:prevind(line, eq)]))
        isempty(k) && throw(bad(n, "not 'key = value'"))
        push!(sections[end][3], k => String(strip(line[nextind(line, eq):end])))
    end
    out = [(s, v) for (s, _, v) in sections if lowercase(s) == "default"]
    targets = [x for x in sections if section_matches(x[1], host, port, database)]
    length(targets) > 1 && throw(session_error("the $kind $path: sections [$(targets[1][1])] " *
        "(line $(targets[1][2])) and [$(targets[2][1])] (line $(targets[2][2])) both match this connection"))
    for (s, _, v) in targets
        push!(out, (s, v))
    end
    out
end

# ---- values -------------------------------------------------------------------------

# (9.8) {lower-case name => canonical name} of the client's time zone
# database, read once per process for each folder. Empty when there is none.
const ZONE_CACHE = Dict{String,Dict{String,String}}()
const ZONE_LOCK = ReentrantLock()
function session_zones(tzdir::Union{String,Nothing})
    root = tzdir === nothing ? "/usr/share/zoneinfo" : tzdir
    lock(ZONE_LOCK) do
        get!(ZONE_CACHE, root) do
            out = Dict{String,String}()
            walk_zones!(out, root, "")
            out
        end
    end
end
function walk_zones!(out, dir, prefix)
    names = try readdir(dir) catch; return end
    for name in names
        rel = isempty(prefix) ? name : prefix * "/" * name
        p = joinpath(dir, name)
        if isdir(p)
            # "right" and "posix" hold copies of every zone, not zone names.
            isempty(prefix) && name in ("right", "posix") && continue
            walk_zones!(out, p, rel)
        elseif !(name in ("posixrules", "localtime")) && isfile(p)
            magic = try open(io -> read(io, 4), p) catch; UInt8[] end
            magic == b"TZif" && (out[lowercase(rel)] = rel)
        end
    end
end

# (9.3) NPS falls back to UTC in silence for an offset, so it is refused.
const ZONE_OFFSET = r"(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]"i
const INT_TEXT = r"^[+-]?[0-9]+$"
const NUMBER_TEXT = r"^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$"

"""
    SmartWire.number_literal(v::Float64) -> String

(Contract 9.9.5) The SQL literal of a finite number: the integer digits when
the value is integral with a magnitude below 1e15, else the scientific form
of the shortest round-trip digits (`1e15`, `1.5e20`, `1e-7`, `2.5e-10`).
"""
function number_literal(v::Float64)::String
    isfinite(v) || throw(ArgumentError("not a finite number"))
    v == trunc(v) && abs(v) < 1e15 && return string(Int64(v))
    s = string(abs(v))                      # the shortest round-trip text
    mant, ex = occursin('e', s) ? (split(s, 'e')[1], parse(Int, split(s, 'e')[2])) : (s, 0)
    ip, fp = occursin('.', mant) ? split(mant, '.') : (mant, "")
    digits = lstrip(ip * fp, '0')
    lead = length(ip * fp) - length(digits)       # zeros removed at the front
    ex += length(ip) - lead - 1                   # the exponent of the first digit
    digits = rstrip(digits, '0')
    (v < 0 ? "-" : "") * digits[1:1] * (length(digits) > 1 ? "." * digits[2:end] : "") * "e" * string(ex)
end

_bound(v::Float64) = v == trunc(v) && abs(v) < 1e15 ? string(Int64(v)) : string(v)

# Checks the value against the row; returns (checked value, SQL literal).
# The literal is built from the checked value only (section 5): raw input
# never reaches SQL.
function setting_literal(row::SettingRow, value::AbstractString, source::AbstractString;
                         tzdir::Union{String,Nothing}=nothing)
    bad(why) = SmartWireError("session setting '$(row.name)': $why (from $source)")
    text = row.kind == "string" ? String(value) : String(strip(value))
    shown = repr(first(text, 80))
    function range(n)
        row.min !== nothing && n < row.min && throw(bad("$shown is less than the minimum $(_bound(row.min))"))
        row.max !== nothing && n > row.max && throw(bad("$shown is more than the maximum $(_bound(row.max))"))
    end
    if row.kind == "bool"
        low = lowercase(text)
        low in ("true", "on", "1", "yes") && return ("true", "TRUE")
        low in ("false", "off", "0", "no") && return ("false", "FALSE")
        throw(bad("$shown is not true/false/on/off/1/0/yes/no"))
    elseif row.kind in ("int", "number")
        # (9.9.2) Before any parse: a long input is the normal value error.
        length(text) > 64 && throw(bad("$(length(text)) characters is too long for a number"))
        if row.kind == "int"
            occursin(INT_TEXT, text) || throw(bad("$shown is not a decimal integer"))
            n = tryparse(Int64, text)
            n === nothing && throw(bad("$shown does not fit in a 64-bit integer"))
            range(n)
            return (string(n), string(n))
        end
        occursin(NUMBER_TEXT, text) || throw(bad("$shown is not a decimal number"))
        x = tryparse(Float64, text)
        (x === nothing || !isfinite(x)) && throw(bad("$shown is not a finite number"))
        range(x)
        lit = number_literal(x)
        return (lit, lit)
    elseif row.kind == "enum"
        j = findfirst(a -> lowercase(a) == lowercase(text), row.allowed)
        j === nothing && throw(bad("$shown is not one of $(join(row.allowed, ", "))"))
        up = uppercase(row.allowed[j])
        return (up, up)
    elseif row.kind == "string"
        j = findfirst(ch -> !(' ' <= ch <= '~'), text)
        j === nothing || throw(bad("only printable ASCII (0x20..0x7E) is accepted, not $(repr(text[j]))"))
        row.max_length !== nothing && length(text) > row.max_length &&
            throw(bad("$(length(text)) characters is more than the maximum $(row.max_length)"))
        return (text, "'" * replace(text, "'" => "''") * "'")
    elseif row.kind == "timezone"
        occursin(ZONE_OFFSET, text) &&
            throw(bad("$shown is an offset; give an IANA zone name such as Europe/Warsaw"))
        low = lowercase(text)
        canonical = if low == "utc"
            "UTC"
        elseif low == "etc/utc"
            "Etc/UTC"
        else
            z = session_zones(tzdir)
            c = get(z, low, nothing)
            c === nothing && throw(bad("$shown is not a time zone name that this client knows" *
                (isempty(z) ? " (the client has no time zone database: install the tzdata " *
                              "package or set TZDIR)" : "")))
            c
        end
        # A file name of the zone database could hold any byte: the literal
        # takes only the characters of a zone name.
        occursin(r"^[A-Za-z0-9_/\-]+$", canonical) || throw(bad("$shown is not a valid zone name"))
        return (canonical, "'" * canonical * "'")
    end
    throw(bad("the catalog type $(repr(row.kind)) is not supported by this driver"))
end

# ---- resolve ------------------------------------------------------------------------

"One setting of a connection after precedence: what the driver applies."
struct ResolvedSetting
    name::String
    apply::String
    sql::Union{String,Nothing}     # the SET statement; nothing for a client setting
    value::String                  # the checked value
    source::String
    rule_order::Int
end

# (9.8) The parsed site catalog, kept while its path, size and modification
# time stay the same. The TRUST check runs on every connect (9.9.1): only the
# parsing is saved.
const SITE_CACHE = Ref{Any}(nothing)
const SITE_LOCK = ReentrantLock()

function site_rows(env::SessionEnv)::Vector{SettingRow}
    p = _setting(env, ENV_SESSION_CATALOG)
    p === nothing && return SettingRow[]
    label = "named by $ENV_SESSION_CATALOG ($p)"
    isabspath(p) || throw(session_error("the session catalog $label: the path is not absolute"))
    got = read_checked(p, "site catalog", :machine, env)
    got === nothing && throw(session_error("cannot read the session catalog $label: the file does not exist"))
    text, size, mtime = got
    lock(SITE_LOCK) do
        k = (p, size, mtime, hash(text))
        hit = SITE_CACHE[]
        hit !== nothing && hit[1] == k && return hit[2]
        rows = parse_session_catalog(text, label)
        SITE_CACHE[] = (k, rows)
        rows
    end
end

_session_pairs(::Nothing) = Pair{String,String}[]
function _session_pairs(session)
    session isa Union{AbstractDict,NamedTuple,AbstractVector{<:Pair},Base.Pairs} ||
        throw(session_error("connect(session=...) must be a Dict, a NamedTuple or a list of " *
                            "pairs (name => value); nothing was sent"))
    out = Pair{String,String}[]
    for (k, v) in pairs(session isa AbstractVector ? Dict(session) : session)
        (v === nothing || v === missing) &&
            throw(session_error("connect(session=...): the value of '$k' is $(repr(v)); nothing was sent"))
        push!(out, String(string(k)) => (v isa Bool ? (v ? "true" : "false") : String(string(v))))
    end
    session isa AbstractVector && length(session) != length(out) &&
        throw(session_error("connect(session=...): a name is given twice; nothing was sent"))
    out
end

"""
    SmartWire.resolve_session(host, port, database, session=nothing; env) -> Vector{ResolvedSetting}

(#986, contract section 4) The settings of one connection after precedence:
machine file < user file < environment (`SMARTWIRE_SESSION_<NAME>`) <
`connect(session=...)`, in `rule_order`. Every bad name, value, file or
catalog row throws; nothing is skipped. It sends nothing.
"""
function resolve_session(host::AbstractString, port::Integer, database::AbstractString,
                         session=nothing; env::SessionEnv=process_session_env())
    index = session_index(SHIPPED_SETTINGS, site_rows(env))
    machine, user = session_paths(env)
    sources = Tuple{String,Vector{Pair{String,String}}}[]
    for (path, kind, trust) in ((machine, "machine session file", :machine), (user, "user session file", :user))
        path === nothing && continue
        got = read_checked(path, kind, trust, env)
        got === nothing && continue
        for (sec, values) in parse_session_file(got[1], path, kind, host, port, database)
            push!(sources, ("$kind $path [$sec]", values))
        end
    end
    reserved = (ENV_SESSION_CATALOG, ENV_SESSION_MACHINE_FILE, ENV_SESSION_USER_FILE)
    envs = [String(k[length(ENV_SESSION_PREFIX)+1:end]) => v for (k, v) in env.vars
            if startswith(k, ENV_SESSION_PREFIX) && !(k in reserved)]
    sort!(envs; by=first)
    push!(sources, ("environment $(ENV_SESSION_PREFIX)*", envs))
    push!(sources, ("connect(session=...)", _session_pairs(session)))

    chosen = Dict{String,Tuple{SettingRow,String,String}}()
    for (source, values) in sources
        seen = Dict{String,String}()
        for (name, value) in values
            row = get(index, normalise_setting(name), nothing)
            row === nothing && throw(SmartWireError("unknown session setting '$name' (from $source)"))
            row.is_active || throw(SmartWireError("session setting '$name' is not enabled: " *
                                                  "$(row.reason_excluded) (from $source)"))
            key = normalise_setting(row.name)
            haskey(seen, key) && throw(SmartWireError("session setting '$(row.name)' is given twice " *
                "in $source (as '$(seen[key])' and '$name')"))
            seen[key] = name
            chosen[key] = (row, value, source)       # a higher source replaces a lower one
        end
    end
    tzdir = _setting(env, "TZDIR")
    out = ResolvedSetting[]
    for (row, value, source) in values(chosen)
        checked, lit = setting_literal(row, value, source; tzdir=tzdir)
        # A String pattern with a String replacement: Julia reads no escape
        # or group reference in the literal (the template has {value} once).
        sql = row.apply == "set" ? replace(row.sql_template, "{value}" => lit) : nothing
        push!(out, ResolvedSetting(row.name, row.apply, sql, checked, source, row.rule_order))
    end
    sort!(out; by=r -> (r.rule_order, r.name))
end

"""
    SmartWire.session_settings(c) -> Vector of (name, value, source)

(#986) The session settings that `connect` applied to this connection, in
the order of the catalog.
"""
session_settings(c::Connection) = copy(c.session_applied)

# (Contract section 6) After the login: the active `set` rows in rule_order,
# one statement each. A failed statement fails the connect (the caller closes
# the socket); it is never skipped. No setting, no round trip.
function apply_session!(c::Connection, settings::Vector{ResolvedSetting})
    for s in settings
        if s.apply == "client"
            # 9.1.2: the only client setting is query_timeout (seconds).
            c.query_timeout = parse(Float64, s.value)
        else
            try
                run_call(c, s.sql; timeout=0)
            catch e
                e isa SmartWireError || rethrow()
                throw(SmartWireError("session setting '$(s.name)' (from $(s.source)) failed: " *
                    "$(e.msg); the connection is closed", Result[], e.sqlstate, e.sqlstate_rule))
            end
        end
        @debug "smartwire: applied session setting" name = s.name value = s.value source = s.source
        push!(c.session_applied, (s.name, s.value, s.source))
    end
    nothing
end
