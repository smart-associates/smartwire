# Test for #986: session settings from the shared catalog (contract
# docs/session-settings.md, sections 2 to 6, 8 and 9.1 to 9.9).
# It uses its own SessionEnv and temporary files: it never reads the session
# files or the environment of the real machine.
# Run: julia --project=. test/session_settings_986_test.jl
include("../src/SmartWire.jl")
using .SmartWire
include("fake_nps_816.jl")
@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))
const SW = SmartWire
threw(f) = try f(); nothing catch e; e end
msgof(e) = e isa SW.SmartWireError ? e.msg : repr(e)
errs(f, parts...) = (e = threw(f); e isa SW.SmartWireError && all(p -> occursin(p, e.msg), parts))

const ME = Sys.iswindows() ? 0 : Int(ccall(:geteuid, Cuint, ()))
const TMP = mktempdir()
# The test user plays root for the machine file (machine_uid = its own uid).
env(vars...; machine_uid=ME, user_uid=ME) = SW.SessionEnv(
    merge(Dict("SMARTWIRE_SESSION_MACHINE_FILE" => "", "SMARTWIRE_SESSION_USER_FILE" => ""), Dict(vars...));
    user_uid=user_uid, machine_uid=machine_uid)
function file(name, text; mode=0o600)
    p = joinpath(TMP, name)
    write(p, text); chmod(p, mode)
    p
end
res(e, s=nothing; host="nps1", port=5480, db="SALES") = SW.resolve_session(host, port, db, s; env=e)
sqls(r) = [x.sql for x in r if x.sql !== nothing]

# ---- the catalog copy equals the source --------------------------------------
src = joinpath(@__DIR__, "..", "..", "session-settings.json")
check(isfile(src) && read(src) == read(SW.SESSION_CATALOG_FILE), "src/session-settings.json equals the shared catalog")
check(length(SW.SHIPPED_SETTINGS) >= 20 && any(r -> r.name == "time_zone", SW.SHIPPED_SETTINGS), "the shipped catalog loads")

# ---- names -----------------------------------------------------------------------
check(SW.normalise_setting("  Time-Zone ") == "time_zone" && SW.normalise_setting("a.b c") == "a_b_c", "the name function")
check(sqls(res(env(), Dict("TimeZone" => "UTC"))) == ["SET TIME ZONE 'UTC'"], "an alias in any case finds its row")
check(errs(() -> res(env(), Dict("no_such" => "1")), "unknown session setting 'no_such' (from connect(session=...))"), "an unknown name is an error with its source")
check(errs(() -> res(env(), Dict("datestyle" => "ISO")), "session setting 'datestyle' is not enabled:", "(from connect"), "an inactive row is an error with its reason")
check(errs(() -> res(env(), ["time_zone" => "UTC", "timezone" => "UTC"]), "is given twice in connect(session=...)", "'time_zone'", "'timezone'"), "a name given twice (name and alias) is an error")

# ---- precedence --------------------------------------------------------------------
mf = file("machine.conf", "# c\n[default]\npriority = LOW\ninlist_threshold = 5\nserializable = on\n; c\n[NPS1:5480/sales]\ninlist_threshold = 6\n[other:5480/SALES]\ninlist_threshold = 99\n")
uf = file("user.conf", "[default]\npriority = HIGH\ntimezone = UTC\n[nps1:5480/SALES]\ntime_zone = Etc/UTC\n")
e1 = env("SMARTWIRE_SESSION_MACHINE_FILE" => mf)
r = res(e1)
check(sqls(r) == ["ALTER SESSION SET PRIORITY TO LOW", "SET INLIST_THRESHOLD TO 6", "SET SERIALIZABLE TO TRUE"],
      "machine file: the target section wins over [default], in rule_order ($(sqls(r)))")
check(occursin("machine session file $mf [NPS1:5480/sales]", r[2].source), "the source names the file and the section")
e2 = env("SMARTWIRE_SESSION_MACHINE_FILE" => mf, "SMARTWIRE_SESSION_USER_FILE" => uf)
r = res(e2)
check(sqls(r)[1:2] == ["SET TIME ZONE 'Etc/UTC'", "ALTER SESSION SET PRIORITY TO HIGH"],
      "the user file wins over the machine file; an alias in [default] and the name in the target is no error")
e3 = env("SMARTWIRE_SESSION_MACHINE_FILE" => mf, "SMARTWIRE_SESSION_USER_FILE" => uf,
         "SMARTWIRE_SESSION_PRIORITY" => "critical", "SMARTWIRE_SESSION_QUERY-TIMEOUT" => "30")
r = res(e3)
check("ALTER SESSION SET PRIORITY TO CRITICAL" in sqls(r), "the environment wins over the files")
qt = only(filter(x -> x.name == "query_timeout", r))
check(qt.apply == "client" && qt.sql === nothing && qt.value == "30", "query_timeout is a client setting with no SQL")
r = res(e3, (priority="normal", statement_timeout=7))
check("ALTER SESSION SET PRIORITY TO NORMAL" in sqls(r) && only(filter(x -> x.name == "query_timeout", r)).value == "7",
      "connect(session=...) wins over the environment")
check(isempty(res(env())), "no setting: nothing to apply")
check(isempty(sqls(res(e1; host="elsewhere"))) == false && !("SET INLIST_THRESHOLD TO 6" in sqls(res(e1; host="elsewhere"))),
      "another host gets only [default]")
check(!("SET INLIST_THRESHOLD TO 6" in sqls(res(e1; port=5481))) && !("SET INLIST_THRESHOLD TO 6" in sqls(res(e1; db="X"))),
      "another port or database gets only [default]")

# ---- every type ---------------------------------------------------------------------
one(name, v) = only(sqls(res(env(), Dict(name => v))))
for (v, lit) in (("true", "TRUE"), ("ON", "TRUE"), ("1", "TRUE"), ("Yes", "TRUE"), ("false", "FALSE"), ("off", "FALSE"), ("0", "FALSE"), ("NO", "FALSE"), (true, "TRUE"))
    check(one("serializable", v) == "SET SERIALIZABLE TO $lit", "bool $(repr(v))")
end
check(errs(() -> one("serializable", "maybe"), "session setting 'serializable'", "is not true/false"), "bool: a bad value")
check(one("inlist_threshold", " 12 ") == "SET INLIST_THRESHOLD TO 12" && one("inlist_threshold", "+2") == "SET INLIST_THRESHOLD TO 2", "int: good values")
for bad in ("1", "2147483648", "1.5", "1e3", "0x10", "", "99999999999999999999", "9"^65, "٣")
    check(errs(() -> one("inlist_threshold", bad), "session setting 'inlist_threshold'"), "int: $(repr(first(bad, 12))) is the value error")
end
check(errs(() -> one("inlist_threshold", "99999999999999999999"), "does not fit in a 64-bit integer"), "int: an overflow is the value error")
check(errs(() -> one("inlist_threshold", "9"^65), "too long"), "int: more than 64 characters fails before the parse")
check(one("factrel_size_threshold", "1000") == "SET FACTREL_SIZE_THRESHOLD TO 1000" &&
      one("factrel_size_threshold", "1.5e20") == "SET FACTREL_SIZE_THRESHOLD TO 1.5e20" &&
      one("factrel_size_threshold", "1E15") == "SET FACTREL_SIZE_THRESHOLD TO 1e15" &&
      one("factrel_size_threshold", "2500.5") == "SET FACTREL_SIZE_THRESHOLD TO 2.5005e3", "number: good values and their literals")
for bad in ("999", "abc", "1e999", "NaN", "Inf", "-inf", "1e", ".", "1,5", "0x1p3", "1_000", "1"^65)
    check(errs(() -> one("factrel_size_threshold", bad), "session setting 'factrel_size_threshold'"), "number: $(repr(first(bad, 12))) is the value error")
end
for (v, lit) in ((1e15, "1e15"), (1.5e20, "1.5e20"), (1e-7, "1e-7"), (2.5e-10, "2.5e-10"), (5.0, "5"), (-3.0, "-3"), (0.5, "5e-1"), (-1234.5, "-1.2345e3"), (999999999999999.0, "999999999999999"), (1e300, "1e300"), (0.0001, "1e-4"))
    check(SW.number_literal(v) == lit, "number literal of $v is $lit ($(SW.number_literal(v)))")
end
check(one("priority", "low") == "ALTER SESSION SET PRIORITY TO LOW", "enum: any case gives the allowed spelling")
check(errs(() -> one("priority", "URGENT"), "is not one of LOW, NORMAL, HIGH, CRITICAL"), "enum: a bad value")
check(one("client_application_name", "Finance ETL") == "SET CLIENT_APPLICATION_NAME TO 'Finance ETL'", "string")
check(errs(() -> one("client_application_name", "é"), "only printable ASCII"), "string: a character that is not ASCII")
check(errs(() -> one("client_application_name", "a\nb"), "only printable ASCII"), "string: a control character")
check(errs(() -> one("client_application_name", "a\0b"), "only printable ASCII"), "string: a NUL byte")
check(errs(() -> one("client_application_name", "x"^513), "more than the maximum 512"), "string: too long")
check(one("client_application_name", "x"^512) == "SET CLIENT_APPLICATION_NAME TO '" * "x"^512 * "'", "string: the maximum length")
# Quoting: one literal, and DROP never outside the quotes.
q = one("client_application_name", "x'; DROP TABLE t; --")
check(q == "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'", "a quote is doubled: one literal ($q)")
check(one("client_application_name", "\\1 \$1 {value}") == "SET CLIENT_APPLICATION_NAME TO '\\1 \$1 {value}'", "no escape or group reference is read in a value")

# time zones: a fixed zone folder, so the test does not need the system's
zdir = joinpath(TMP, "zones"); mkpath(joinpath(zdir, "Europe")); mkpath(joinpath(zdir, "right", "Europe"))
write(joinpath(zdir, "Europe", "Warsaw"), "TZif2 rest"); write(joinpath(zdir, "Europe", "NotAZone"), "text")
write(joinpath(zdir, "right", "Europe", "Paris"), "TZif2")
ez = env("TZDIR" => zdir)
tz(v) = only(sqls(res(ez, Dict("time_zone" => v))))
check(tz("europe/WARSAW") == "SET TIME ZONE 'Europe/Warsaw'", "timezone: any case gives the canonical spelling")
check(tz("utc") == "SET TIME ZONE 'UTC'" && tz("ETC/utc") == "SET TIME ZONE 'Etc/UTC'", "timezone: UTC and Etc/UTC")
for bad in ("+05:30", "-3", "5", "GMT+2", "Etc/GMT-5", "utc1", "UT+1", "Europe/+1", "Europe/NotAZone", "right/Europe/Paris", "Mars/Olympus", "Europe/Warsaw'; x")
    check(errs(() -> tz(bad), "session setting 'time_zone'"), "timezone: $(repr(bad)) is refused")
end
check(errs(() -> only(sqls(res(env("TZDIR" => joinpath(TMP, "none")), Dict("time_zone" => "Europe/Warsaw")))), "no time zone database"), "timezone: no database is said so")

# ---- files: format ------------------------------------------------------------------
ef(text; mode=0o600) = env("SMARTWIRE_SESSION_USER_FILE" => file("f.conf", text; mode=mode))
check(errs(() -> res(ef("priority = LOW\n")), "line 1", "no [section] header"), "a key before a section: path and line")
check(errs(() -> res(ef("[default]\nnonsense\n")), "f.conf", "line 2", "not 'key = value'"), "a line that is not key = value")
check(errs(() -> res(ef("[default\n")), "line 1"), "a broken section header")
check(errs(() -> res(ef("[default]\npriority = LOW\nPRIORITY = HIGH\n")), "is given twice", "[default]"), "a key twice in one section")
check(errs(() -> res(ef("[default]\n[nps1:5480/SALES]\n[NPS1:5480/sales ]\n")), "both match this connection", "line 2", "line 3") ||
      errs(() -> res(ef("[default]\n[nps1:5480/SALES]\n[NPS1:5480/sales ]\n")), "given twice"), "two headers that match the target")
check(errs(() -> res(ef("[default]\nbogus = 1\n")), "unknown session setting 'bogus'", "user session file"), "an unknown name in a file is an error with the file")
check(isempty(res(env("SMARTWIRE_SESSION_USER_FILE" => joinpath(TMP, "missing.conf")))), "a missing file is not an error")
check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => "relative.conf")), "not absolute"), "a relative path is refused")
check(sqls(res(ef("[default]\r\npriority = low\r\n"))) == ["ALTER SESSION SET PRIORITY TO LOW"], "CRLF line ends")

# ---- files: trust (POSIX) -----------------------------------------------------------
if !Sys.iswindows()
    good = "[default]\npriority = LOW\n"
    for mode in (0o620, 0o602, 0o666)
        check(errs(() -> res(ef(good; mode=mode)), "is refused", "group-writable or world-writable"), "mode $(string(mode, base=8)) is refused")
    end
    p = file("owned.conf", good)
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => p; user_uid=ME + 1, machine_uid=ME + 2)), "is refused", "owned by uid $ME"), "a user file of another owner is refused")
    check(sqls(res(env("SMARTWIRE_SESSION_USER_FILE" => p; user_uid=ME + 1, machine_uid=ME))) == ["ALTER SESSION SET PRIORITY TO LOW"], "a user file owned by root is accepted")
    check(errs(() -> res(env("SMARTWIRE_SESSION_MACHINE_FILE" => p; user_uid=ME, machine_uid=ME + 2)), "is refused", "not root"), "a machine file not owned by root is refused")
    link = joinpath(TMP, "link.conf"); symlink(p, link)
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => link)), "is refused", "symbolic link"), "a link is refused")
    realdir = joinpath(TMP, "real"); mkpath(realdir); write(joinpath(realdir, "s.conf"), good); chmod(joinpath(realdir, "s.conf"), 0o600)
    ldir = joinpath(TMP, "ldir"); symlink(realdir, ldir)
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => joinpath(ldir, "s.conf"))), "is refused", "its folder"), "a folder that is a link is refused")
    fifo = joinpath(TMP, "fifo.conf"); run(`mkfifo $fifo`)
    t0 = time()
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => fifo)), "is refused", "not a regular file") && time() - t0 < 5, "a FIFO is refused and does not block")
    d = joinpath(TMP, "adir.conf"); mkpath(d)
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => d)), "is refused", "not a regular file"), "a folder is refused")
    bin = file("bin.conf", UInt8[0x5b, 0xff, 0x5d])
    check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => bin)), "not UTF-8"), "a file that is not UTF-8 text is an error")
    un = file("unreadable.conf", good; mode=0o000)
    ME == 0 || check(errs(() -> res(env("SMARTWIRE_SESSION_USER_FILE" => un)), "cannot read"), "a file that cannot be read is an error, never skipped")
end

# ---- the site catalog ---------------------------------------------------------------
row(; name, order=500, apply="set", tpl="SET $(uppercase(name)) TO {value}", typ="int", active=true, extra="") =
    "{\"rule_order\": $order, \"name\": \"$name\", \"aliases\": [], \"apply\": \"$apply\", " *
    "\"sql_template\": $(tpl === nothing ? "null" : repr(tpl)), \"type\": \"$typ\", \"is_active\": $active, " *
    "\"reason_excluded\": \"switched off by the site\"$extra}"
site(rows...; mode=0o600) = file("site.json", "{\"settings\": [" * join(rows, ",") * "]}"; mode=mode)
es(rows...; kw...) = env("SMARTWIRE_SESSION_CATALOG" => site(rows...; kw...))
check(errs(() -> res(es(row(name="priority", active=false)), Dict("priority" => "LOW")), "'priority' is not enabled: switched off by the site"),
      "a site row switches a shipped row off (no code change)")
check(sqls(res(es(row(name="my_new_knob")), Dict("my-new-knob" => "5"))) == ["SET MY_NEW_KNOB TO 5"], "a site row adds a new setting (no code change)")
check(sqls(res(es(row(name="Time-Zone", tpl="SET TIME ZONE {value}", typ="string")), Dict("time_zone" => "x"))) == ["SET TIME ZONE 'x'"],
      "a site row replaces a shipped row by its normalised name")
bad_rows = [
    (row(name="q2", apply="client", tpl=nothing), "apply=client is not implemented by this driver"),
    (row(name="a", tpl="SET A TO {value}; DROP TABLE t"), "must not contain \";\""),
    (row(name="a", tpl="SET A TO {value} -- x"), "must not contain \"--\""),
    (row(name="a", tpl="SET A TO {value} /* x"), "must not contain \"/*\""),
    (row(name="a", tpl="SET A TO '{value}"), "must not contain \"'\""),
    (row(name="a", tpl="SET A TO {value} {value}"), "exactly once"),
    (row(name="a", tpl="SET A TO 1"), "exactly once"),
    (row(name="a", tpl="DROP TABLE {value}"), "must start with SET or ALTER SESSION SET"),
    (row(name="a", tpl=nothing), "exactly once"),
    (row(name="a", typ="enum", extra=", \"allowed\": [\"OK\", \"x y\"]"), "not a plain word"),
    (row(name="timezone"), "is used by both"),
    ("{\"name\": \"a\"}", "needs name, rule_order"),
]
for (rw, why) in bad_rows
    check(errs(() -> res(es(rw)), why), "a bad site row is an error at load: $why")
end
check(errs(() -> res(env("SMARTWIRE_SESSION_CATALOG" => file("broken.json", "{\"settings\": ["))), "not valid JSON"), "a malformed site catalog is an error")
check(errs(() -> res(env("SMARTWIRE_SESSION_CATALOG" => joinpath(TMP, "nofile.json"))), "does not exist"), "a missing site catalog is an error, never ignored")
if !Sys.iswindows()
    check(errs(() -> res(es(row(name="my_new_knob"); mode=0o666)), "site catalog", "is refused"), "a world-writable site catalog is refused")
    check(errs(() -> res(env("SMARTWIRE_SESSION_CATALOG" => site(row(name="my_new_knob")); machine_uid=ME + 1)), "is refused", "not root"),
          "a site catalog not owned by root is refused")
    # (9.9.1) The trust check runs on every connect: the parse cache never saves it.
    p = site(row(name="my_new_knob")); ec = env("SMARTWIRE_SESSION_CATALOG" => p)
    check(!isempty(res(ec, Dict("my_new_knob" => "1"))), "the site catalog loads (and is cached)")
    chmod(p, 0o666)
    check(errs(() -> res(ec, Dict("my_new_knob" => "1")), "is refused"), "the cached catalog is refused after its mode changed")
end

# ---- through connect: apply, order, failure -----------------------------------------
const FAIL_SET = Ref(false)
f = fake_nps() do f, s, sql
    write(s, vcat(rowdesc("x"), datarow(1), tagmsg("SELECT 1"), ready())); flush(s)
end
# The fake answers every SET itself; a refused SET needs its own fake.
g = fake_nps() do f, s, sql
    write(s, vcat(errmsg("ERROR:  'ALTER SESSION SET PRIORITY TO LOW' permission denied"), ready())); flush(s)
end
n0 = length(f.seen)
c = fake_conn(f)
check(length(f.seen) - n0 == 3 && isempty(SW.session_settings(c)), "no setting: no extra round trip ($(f.seen[n0+1:end]))")
SW.close(c)
n0 = length(f.seen)
c = fake_conn(f; session=Dict("serializable" => true, "time_zone" => "UTC", "query_timeout" => 12, "client_application_name" => "it's"))
check(f.seen[n0+1] == "SET CLIENT_VERSION = 'Release 12.0.5.0'", "SET CLIENT_VERSION stays the first statement (#1024)")
check(f.seen[n0+4:end] == ["SET TIME ZONE 'UTC'", "SET CLIENT_APPLICATION_NAME TO 'it''s'", "SET SERIALIZABLE TO TRUE"],
      "the settings go after the driver's own statements, in rule_order ($(f.seen[n0+4:end]))")
check(SW.query_timeout(c) == 12.0, "query_timeout sets the default timeout of the connection")
check([x[1] for x in SW.session_settings(c)] == ["time_zone", "client_application_name", "query_timeout", "serializable"] &&
      all(x -> x[3] == "connect(session=...)", SW.session_settings(c)), "session_settings lists what was applied, with the source")
SW.close(c)
n0 = length(f.seen)
e = threw(() -> fake_conn(f; session=Dict("no_such" => 1)))
check(e isa SW.SmartWireError && occursin("unknown session setting", e.msg) && length(f.seen) == n0, "a bad setting fails before any I/O")
# A refused SET fails the connect and closes the socket. The fake `g`
# answers the driver's own SETs, and refuses ALTER SESSION.
e = threw(() -> fake_conn(g; session=Dict("priority" => "low")))
check(e isa SW.SmartWireError && occursin("session setting 'priority' (from connect(session=...)) failed", e.msg) &&
      occursin("permission denied", e.msg), "a failed setting fails the connect with name, server text and source ($(msgof(e)))")
timedwait(() -> g.eof, 5.0)
check(g.eof, "the socket is closed after the failed setting")
close(f.srv); close(g.srv)
rm(TMP; recursive=true, force=true)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
