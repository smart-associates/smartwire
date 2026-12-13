# Offline: the bulk load load_rows / load_csv (CATALOG-AND-LOAD.md section 7)
# and its rules file bulk-load.json (section 7.3), batch B2.
#
# Runs the REAL load code, catalog code and the external-table exchange against
# a scripted NPS server. The server answers the catalog queries from its own
# tables, sends the 'l' file request, reads the file bytes that the driver
# sends, parses them with the escape rules, checks each value against its
# column type as NPS does, writes the .nzlog of the bad rows ('e' frame), and
# answers MAXERRORS as NPS 7.2 and 11.2 do: when the bad rows REACH the limit
# it sends 'x' (the parser abort), 'e', 'E' and 'Z' (MAXERRORS 0 = no limit).
# Each guard has a case that makes it fire and checks that the dangerous
# action did not happen.
# Run: julia --project=. test/bulk_load_b2_test.jl
include("../src/SmartWire.jl")
using .SmartWire
using Sockets, Dates, Test
const SW = SmartWire

failures = 0
function check(ok::Bool, what::String)
    global failures
    ok || (failures += 1; println(stderr, "FAILED: ", what))
    ok && println("ok   ", what)
end
threw(f) = try f(); nothing catch e; e end
emsg(e) = e === nothing ? "no error" : e isa SW.SmartWireError ? e.msg : sprint(showerror, e)

be32(b) = (Int(b[1]) << 24) | (Int(b[2]) << 16) | (Int(b[3]) << 8) | Int(b[4])
i32(v) = reinterpret(UInt8, [hton(Int32(v))])
cstr(s) = vcat(Vector{UInt8}(s), [0x00])
frame(t::Char, body::Vector{UInt8}=UInt8[]) = vcat(UInt8[UInt8(t), 0, 0, 0, 0], i32(length(body)), body)
tagf(t) = frame('C', cstr(t))
function rowset(names, rows)
    out = frame('T', vcat(UInt8[0, length(names)], (vcat(cstr(n), i32(25), UInt8[0, 4], i32(-1), [0x00]) for n in names)...))
    for r in rows
        n = length(r)
        bm = zeros(UInt8, cld(n, 8)); vals = UInt8[]
        for (k, v) in enumerate(r)
            v === nothing && continue
            bm[(k - 1) ÷ 8 + 1] |= 0x80 >> ((k - 1) % 8)
            b = Vector{UInt8}(string(v)); append!(vals, i32(length(b) + 4)); append!(vals, b)
        end
        out = vcat(out, frame('D', vcat(bm, vals)))
    end
    vcat(out, tagf("SELECT"), frame('Z'))
end
unlit(s) = replace(s, "''" => "'")
unid(s) = replace(s, "\"\"" => "\"")

mutable struct Tbl
    kind::String
    cols::Vector{Tuple{String,String}}
    rows::Vector{Vector{Any}}
end

mutable struct Fake
    port::Int
    seen::Vector{String}
    events::Vector{String}
    tables::Dict{Tuple{String,String},Tbl}
    snap::Any
    case::String
    mode::Symbol
    bytes::Vector{UInt8}           # the file bytes that the client sent
    modes::Dict{String,Int}        # mode bits of the work dir and the file at the INSERT
    sql_file::String               # the file name of the INSERT
    other::String                  # the path of a request the guard must refuse
    blocks::Int
end

const OUTSIDE = mktempdir()
const SECRET = "SECRETVAL"

# The NPS external-table reader, as the Python test models it.
function check_value(t::String, raw)
    raw === nothing && return (nothing, nothing)
    s = String(copy(raw))
    if t in ("BIGINT", "INTEGER")
        occursin(r"^-?[0-9]+$", s) || return (nothing, "bad integer")
        return (parse(BigInt, s), nothing)
    end
    m = match(r"^NUMERIC\((\d+),(\d+)\)$", t)
    if m !== nothing
        mm = match(r"^-?([0-9]+)(?:\.([0-9]+))?$", s)
        (mm === nothing || length(something(mm[2], "")) > parse(Int, m[2])) && return (nothing, "bad numeric")
        return (s, nothing)
    end
    if t in ("DOUBLE PRECISION", "REAL")
        v = tryparse(Float64, s)
        (v === nothing || isnan(v)) && return (nothing, "bad float")
        return (t == "REAL" && isinf(v) ? 0.0 : v, nothing)
    end
    t == "BOOLEAN" && return s in ("1", "0") ? (s == "1", nothing) : (nothing, "bad boolean")
    t == "DATE" && return occursin(r"^\d{4}-\d{2}-\d{2}$", s) ? (s, nothing) : (nothing, "bad date")
    t == "TIMESTAMP" && return occursin(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?$", s) ? (s, nothing) : (nothing, "bad timestamp")
    t == "TIME" && return occursin(r"^\d{2}:\d{2}:\d{2}(\.\d+)?$", s) ? (s, nothing) : (nothing, "bad time")
    v = if startswith(t, "VARCHAR") || startswith(t, "CHAR")
        String(map(b -> b == 0xa4 ? '€' : Char(b), raw))      # LATIN9, enough for the tests
    elseif startswith(t, "NVARCHAR") || startswith(t, "NATIONAL") || t in ("JSON", "JSONB")
        isvalid(s) || return (nothing, "invalid UTF-8 sequence")
        s
    elseif startswith(t, "VARBINARY")
        return (Vector{UInt8}(raw), nothing)
    else
        isascii(s) || return (nothing, "bad value")
        s
    end
    m = match(r"\((\d+)\)$", t)
    m !== nothing && length(v) > parse(Int, m[1]) && return (nothing, "value too long, \"$v\"")
    (v, nothing)
end

# The records of the load file: '\' escapes the next byte; an unescaped '|'
# ends a field, an unescaped LF a record; the unescaped field \N is NULL.
function parse_file(data::Vector{UInt8})
    records = Vector{Vector{Any}}(); fields = Any[]; buf = UInt8[]; raw = UInt8[]; i = 1
    while i <= length(data)
        b = data[i]
        if b == UInt8('\\') && i < length(data)
            push!(buf, data[i+1]); append!(raw, data[i:i+1]); i += 2; continue
        end
        i += 1
        if b == UInt8('|') || b == UInt8('\n')
            push!(fields, raw == b"\\N" ? nothing : copy(buf))
            empty!(buf); empty!(raw)
            b == UInt8('\n') && (push!(records, fields); fields = Any[])
            continue
        end
        push!(buf, b); push!(raw, b)
    end
    (isempty(fields) && isempty(buf)) || error("the file does not end with a record end")
    records
end

xframe() = vcat(UInt8['x', 0, 0, 0, 0], i32(0))
function eframe(dir, log)
    l = Vector{UInt8}(log)
    vcat(UInt8['e', 0, 0, 0, 0], i32(length(dir) + 1), cstr(dir), cstr("ICX_T.DBX"), i32(1),
         i32(length(l)), l, i32(0))
end
nzlog(bad) = "Found bad records\n\nbad #: input row #(byte offset to last char examined) [field #, declaration] diagnostic\n" *
    "------\n" * join(("$k: $(r)(9) [$(c), $(t)] $(why)\n" for (k, (r, c, t, why)) in enumerate(bad)), "")

function handle_insert(f::Fake, s, take!, sql)
    m = match(r"^INSERT INTO (\"(?:[^\"]|\"\")*\")\.(\"(?:[^\"]|\"\")*\") \((.*?)\) SELECT \* FROM EXTERNAL '((?:[^']|'')*)' \((.*)\) USING \((.*)\)$"s, sql)
    m === nothing && (write(s, vcat(frame('E', cstr("ERROR:  bad insert\n")), frame('Z'))); return)
    key = (unid(m[1][2:end-1]), unid(m[2][2:end-1]))
    file = unlit(m[4]); f.sql_file = file
    defs = [(unid(a[1]), String(a[2])) for a in eachmatch(r"\"((?:[^\"]|\"\")*)\" ([A-Z][A-Z ]*(?:\([0-9, ]+\))?)", m[5])]
    maxerr = parse(Int, match(r"MAXERRORS (\d+)", m[6])[1])
    logdir = unlit(match(r"LOGDIR '((?:[^']|'')*)'", m[6])[1])
    isfile(file) && (f.modes["file"] = Int(filemode(file) & 0o777); f.modes["dir"] = Int(filemode(dirname(file)) & 0o777))
    if f.mode == :never_read
        write(s, vcat(tagf("INSERT 0 3"), frame('Z'))); return
    end
    if f.mode == :unload
        name = f.other
        write(s, vcat(UInt8['u', 0, 0, 0, 0], zeros(UInt8, 26), i32(length(name) + 1), cstr(name))); flush(s)
        take!(4)
        write(s, vcat(UInt8['U', 0, 0, 0, 0], zeros(UInt8, 4), i32(1), i32(5), Vector{UInt8}("DATA!"), i32(3),
                      tagf("INSERT 0 0"), frame('Z')))
        return
    end
    if f.mode == :late_l
        # A server that asks for the client file only after the cancel.
        push!(f.events, "waiting")
        t0 = time()
        while !("cancel" in f.events) && time() - t0 < 15
            sleep(0.02)
        end
        write(s, vcat(UInt8['l', 0, 0, 0, 0], zeros(UInt8, 4), cstr(file), i32(1), i32(0), i32(64))); flush(s)
        take!(4)                                   # the client version
        ans = take!(12)                            # the EXTAB_ERROR frame, no data
        push!(f.events, "late-l " * bytes2hex(ans))
        write(s, vcat(frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z')))
        return
    end
    req = f.mode == :other_file ? f.other : file
    write(s, vcat(UInt8['l', 0, 0, 0, 0], zeros(UInt8, 4), cstr(req), i32(1), i32(0), i32(64))); flush(s)
    take!(4)                                       # the client version
    empty!(f.bytes); f.blocks = 0                  # each load has its own file
    errframe = false
    while true
        st = be32(take!(4))
        if st == 1
            n = be32(take!(4)); append!(f.bytes, take!(n)); f.blocks += 1
        elseif st == 3
            break
        else
            push!(f.events, "frame " * bytes2hex(vcat(i32(st), take!(8)))); errframe = true; break
        end
    end
    push!(f.events, "done-read")
    if errframe
        write(s, vcat(xframe(), frame('E', cstr("ERROR:  Transaction rolled back by client\n")), frame('Z'))); return
    end
    recs = parse_file(f.bytes)
    bad = Tuple{Int,Int,String,String}[]; good = Vector{Any}[]
    for (k, rec) in enumerate(recs)
        row = Any[]; why = nothing
        for (j, raw) in enumerate(rec)
            v, w = check_value(defs[j][2], raw)
            if w !== nothing
                why = (k, j, defs[j][2], f.mode == :unquoted ? "Bad numeric value $(String(copy(raw))) in column $j" :
                                         "$w, \"$(String(copy(raw)))\"")
                break
            end
            push!(row, v)
        end
        why === nothing ? push!(good, row) : push!(bad, why)
    end
    dir = f.mode == :log_outside ? OUTSIDE : logdir
    if f.mode in (:cancel_log, :x_drain)
        t0 = time()
        while !("cancel" in f.events) && time() - t0 < 15
            sleep(0.02)
        end
        write(s, vcat(f.mode == :x_drain ? xframe() : UInt8[], eframe(dir, nzlog(bad)),
                      frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z')))
        return
    end
    if maxerr > 0 && length(bad) >= maxerr && f.mode != :ignore_maxerrors
        write(s, vcat(xframe(), eframe(dir, nzlog(bad)),
                      frame('E', cstr("ERROR:  External Table : count of bad input rows reached maxerrors limit\n")), frame('Z')))
        return
    end
    t = f.tables[key]
    targets = [unid(a[1]) for a in eachmatch(r"\"((?:[^\"]|\"\")*)\"", m[3])]
    for g in good
        push!(t.rows, Any[(k = findfirst(==(n), targets)) === nothing ? nothing : g[k] for (n, _) in t.cols])
    end
    n = f.mode == :tag_over ? 99 : length(good)
    write(s, vcat(eframe(dir, nzlog(bad)), tagf(f.mode == :bad_tag ? "COPY $n" : "INSERT 0 $n"), frame('Z')))
end

function answer(f::Fake, s, take!, sql)
    if sql == "SELECT version() AS version"
        write(s, rowset(["VERSION"], [["Release 11.2.1.10 [Build 1]"]]))
    elseif sql == "SELECT identifier_case"
        write(s, rowset(["IDENTIFIER_CASE"], [[f.case]]))
    elseif sql == "SELECT CURRENT_SCHEMA"
        write(s, rowset(["CURRENT_SCHEMA"], [["ADMIN"]]))
    elseif (m = match(r"FROM _v_relation_column WHERE schema = '((?:[^']|'')*)' AND name = '((?:[^']|'')*)'", sql)) !== nothing
        key = (unlit(m[1]), unlit(m[2]))
        t = get(f.tables, key, nothing)
        names = ["DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE",
                 "ATTNOTNULL", "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"]
        rows = t === nothing ? [] : [["DBX", key[1], key[2], t.kind, k, n, ty, "f", nothing, nothing, "1", "1"]
                                     for (k, (n, ty)) in enumerate(t.cols)]
        write(s, rowset(names, rows))
    elseif (m = match(r"^CREATE TABLE (\"(?:[^\"]|\"\")*\")\.(\"(?:[^\"]|\"\")*\") \((.*)\) DISTRIBUTE ON RANDOM$"s, sql)) !== nothing
        defs = [(unid(a[1]), String(a[2])) for a in eachmatch(r"\"((?:[^\"]|\"\")*)\" ([A-Z][A-Z ]*(?:\([0-9, ]+\))?)", m[3])]
        f.tables[(unid(m[1][2:end-1]), unid(m[2][2:end-1]))] = Tbl("TABLE", defs, [])
        write(s, vcat(tagf("CREATE TABLE"), frame('Z')))
    elseif (m = match(r"^DROP TABLE (\"(?:[^\"]|\"\")*\")\.(\"(?:[^\"]|\"\")*\")$", sql)) !== nothing
        delete!(f.tables, (unid(m[1][2:end-1]), unid(m[2][2:end-1])))
        write(s, vcat(tagf("DROP TABLE"), frame('Z')))
    elseif startswith(sql, "INSERT INTO")
        handle_insert(f, s, take!, sql)
    elseif sql == "BEGIN"
        f.snap = deepcopy(f.tables); write(s, vcat(tagf("BEGIN"), frame('Z')))
    elseif sql == "COMMIT"
        f.snap = nothing; write(s, vcat(tagf("COMMIT"), frame('Z')))
    elseif sql == "ROLLBACK"
        f.snap === nothing || (f.tables = f.snap); f.snap = nothing
        write(s, vcat(tagf("ROLLBACK"), frame('Z')))
    elseif sql == "UNLOAD_FULL"
        # An unload of 4 blocks of 64 KiB to the client file.
        name = "/tmp/icx_unload_full.dat"
        write(s, vcat(UInt8['u', 0, 0, 0, 0], zeros(UInt8, 26), i32(length(name) + 1), cstr(name))); flush(s)
        take!(4)
        blk = fill(UInt8('a'), 65536)
        write(s, vcat(UInt8['U', 0, 0, 0, 0], zeros(UInt8, 4), (vcat(i32(1), i32(length(blk)), blk) for _ in 1:4)...,
                      i32(3), tagf("INSERT 0 4"), frame('Z')))
    elseif sql == "SELECT 42"
        write(s, rowset(["A"], [["42"]]))
    elseif sql == "SLOW"
        t0 = time()
        while !("cancel" in f.events) && time() - t0 < 15
            sleep(0.02)
        end
        write(s, vcat(frame('E', cstr("ERROR:  Query was cancelled.\n")), frame('Z')))
    elseif startswith(lowercase(sql), "set ")
        write(s, vcat(tagf("SET VARIABLE"), frame('Z')))
    else
        write(s, vcat(tagf("OK"), frame('Z')))
    end
    flush(s)
end

function main_conn(f::Fake, s, h)
    while true
        body = read(s, be32(h) - 4)
        ((Int(body[1]) << 8) | Int(body[2])) == 0x03E8 && break
        write(s, UInt8('N')); flush(s)
        h = read(s, 4)
    end
    write(s, vcat(UInt8['R'], i32(0), frame('K', vcat(i32(77), i32(88))), frame('Z'))); flush(s)
    buf = UInt8[]
    function take!(n)
        while length(buf) < n
            more = readavailable(s)
            isempty(more) && error("eof")
            append!(buf, more)
        end
        v = buf[1:n]; buf = buf[n+1:end]; v
    end
    try
        while true
            i = findfirst(==(0x00), buf)
            if !isempty(buf) && buf[1] != UInt8('P')
                push!(f.events, "stray"); close(s); return
            end
            if i === nothing
                more = try readavailable(s) catch; UInt8[] end
                isempty(more) && (push!(f.events, "eof"); return)
                append!(buf, more); continue
            end
            sql = String(buf[6:i-1]); buf = buf[i+1:end]
            push!(f.seen, sql)
            answer(f, s, take!, sql)
        end
    catch e
        # A defect of the fake must not hang the client: show it and close.
        e isa EOFError || occursin("eof", sprint(showerror, e)) || println(stderr, "FAILED: fake server: ", sprint(showerror, e))
        push!(f.events, "eof")
        close(s)
    end
end

function fake(; case="UPPERCASE", mode=:normal, other="")
    srv = listen(ip"127.0.0.1", 0)
    f = Fake(Int(getsockname(srv)[2]), String[], String[], Dict{Tuple{String,String},Tbl}(), nothing,
             case, mode, UInt8[], Dict{String,Int}(), "", other, 0)
    @async while true
        s = try accept(srv) catch; break end
        @async begin
            h = read(s, 4)
            if length(h) == 4 && be32(h) == 16
                read(s, 12); push!(f.events, "cancel"); close(s)
            elseif length(h) == 4
                main_conn(f, s, h)
            end
        end
    end
    f
end
conn(f; kw...) = SW.connect(host="127.0.0.1", port=f.port, database="D", user="u", password="p"; kw...)
is42(c) = try SW.query(c, "SELECT 42").rows == [["42"]] catch; false end
statements(f) = [x for x in f.seen if !startswith(lowercase(x), "set ") && !startswith(x, "SELECT version")]
loads(f) = [x for x in f.seen if startswith(x, "INSERT INTO")]
# A private temporary directory for this run: other test runs on the host
# create smartwire-load-* directories in the shared one at the same time.
const RUN_TMP = mktempdir()
ENV[Sys.iswindows() ? "TMP" : "TMPDIR"] = RUN_TMP
tempdir() == RUN_TMP || error("the test cannot move tempdir() to its own directory")
atexit(() -> rm(RUN_TMP; recursive=true, force=true))
work_dirs() = filter(n -> startswith(n, "smartwire-load-"), readdir(tempdir()))
SW.DRAIN_SECONDS[] = 2.0
@async (sleep(400); println(stderr, "FAILED: watchdog"); exit(1))
# GUARD TESTS NEVER HANG: a guard that is a timeout or a cancel gets its own
# deadline, so a removed guard fails here and does not hang CI.
function within(f, secs, what)
    t = Timer(_ -> (println(stderr, "FAILED: $what did not end in $secs s"); exit(1)), secs)
    try f() finally close(t) end
end

const T = "ICX_JULIA_B2_T"
before_dirs = Set(work_dirs())
no_new_dirs() = isempty(setdiff(Set(work_dirs()), before_dirs))

# ---- 1. a new table from every kind, the file rules, the transaction ---------------------------
f = fake(); c = conn(f)
rows = [(1, 1.5, SW.Decimal(Int128(12345), 2), true, Date(2024, 1, 2), DateTime(2024, 1, 2, 3, 4, 5, 6), Time(7, 8, 9), "a|b\\c", UInt8[0x01, 0x7c, 0x5c]),
        (2, -2.25, SW.Decimal(Int128(-5), 1), false, Date(1999, 12, 31), DateTime(1999, 12, 31), Time(0, 0, 0, 0, 1), "line\nnext\rret", UInt8[0xff]),
        (nothing, nothing, nothing, nothing, nothing, nothing, nothing, "", nothing)]
cols = ["id", "f", "d", "b", "dt", "ts", "tm", "txt", "bin"]
n0 = length(f.seen)
r = SW.load_rows(c, lowercase(T), rows; columns=cols)
check(r isa SW.LoadResult && r.inserted == 3 && r.sent == 3 && r.rejected == 0 && r.created, "1: 3 rows of every kind load into a new table: $r")
check(r.table == "\"ADMIN\".\"$T\"", "1: a plain lower-case name folds to the upper-case table $(r.table)")
t = f.tables[("ADMIN", T)]
check([ty for (_, ty) in t.cols] == ["BIGINT", "DOUBLE PRECISION", "NUMERIC(5,2)", "BOOLEAN", "DATE", "TIMESTAMP",
                                     "TIME", "NVARCHAR(13)", "VARBINARY(3)"], "1: the types come from the type rules: $(t.cols)")
check([n for (n, _) in t.cols] == uppercase.(cols), "1: the column names fold to upper case")
check(t.rows[1][1] == 1 && t.rows[1][2] == 1.5 && t.rows[1][3] == "123.45" && t.rows[1][4] == true &&
      t.rows[1][6] == "2024-01-02 03:04:05.006000" && t.rows[1][7] == "07:08:09" && t.rows[1][8] == "a|b\\c" &&
      t.rows[1][9] == UInt8[0x01, 0x7c, 0x5c], "1: row 1 loads back exactly: $(t.rows[1])")
check(t.rows[2][8] == "line\nnext\rret" && t.rows[2][7] == "00:00:00.000001" && t.rows[2][9] == UInt8[0xff],
      "1: LF and CR in text, microseconds and a high byte load back: $(t.rows[2])")
check(all(isnothing, t.rows[3][[1:7; 9]]) && t.rows[3][8] == "", "1: NULL and the empty string stay apart: $(t.rows[3])")
st = [x for x in f.seen[n0+1:end] if !startswith(lowercase(x), "set ") && !startswith(x, "SELECT version")]
check(st[1] == "SELECT identifier_case" && st[2] == "SELECT CURRENT_SCHEMA" && occursin("_v_relation_column", st[3]) &&
      st[4] == "BEGIN" && startswith(st[5], "CREATE TABLE") && startswith(st[6], "INSERT INTO") && st[7] == "COMMIT",
      "1: identifier_case, schema, columns, then BEGIN, CREATE, INSERT, COMMIT: $(first.(st, 30))")
check(occursin("MAXERRORS 1 ", loads(f)[1]) && occursin("REMOTESOURCE 'odbc'", loads(f)[1]), "1: max_errors 0 sends MAXERRORS 1")
check(occursin(r"LOGDIR '[^']*smartwire-load-[^']*'\)$", loads(f)[1]), "1: LOGDIR is the work directory")
if Sys.iswindows()
    # Windows has no POSIX modes: the work directory is in the per-user
    # temporary directory and takes its ACL.
    check(startswith(lowercase(f.sql_file), lowercase(realpath(RUN_TMP))), "1: the work directory is in the user's temporary directory: $(f.sql_file)")
else
    check(get(f.modes, "dir", 0) == 0o700 && get(f.modes, "file", 0) == 0o600, "1: the work directory is 0700 and the file 0600: $(f.modes)")
end
check(!ispath(dirname(f.sql_file)) && no_new_dirs(), "1: the work directory is removed after the load")
check(f.blocks > 1, "1: the file goes in blocks of the server's size ($(f.blocks))")
check(SW.status_message(c) == "COMMIT" && !c.in_tx, "1: the load committed its own transaction")

# ---- 2. an existing table with VARCHAR and NVARCHAR: LATIN9 and UTF-8, NULL marker text -----------
f.tables[("ADMIN", "ICX_X")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(20)"), ("N", "NATIONAL CHARACTER VARYING(20)")], [])
r = SW.load_rows(c, "icx_x", [Dict("id" => 1, "v" => "€uro", "n" => "€ 中文"), Dict("id" => 2, "v" => "\\N", "n" => "NULL"),
                               Dict("id" => 3, "v" => nothing, "n" => "\\\\N")])
x = f.tables[("ADMIN", "ICX_X")].rows
check(r.inserted == 3 && !r.created, "2: 3 mapping rows load into the existing table")
check(x[1][2] == "€uro" && x[1][3] == "€ 中文", "2: VARCHAR gets LATIN9 bytes, NVARCHAR UTF-8: $(x[1])")
check(x[2][2] == "\\N" && x[2][3] == "NULL" && x[3][2] === nothing && x[3][3] == "\\\\N", "2: the text \\N and NULL load apart: $(x[2:3])")
check(occursin("\"V\" CHARACTER VARYING(20)", loads(f)[end]), "2: the external columns take the types of the table")
n0 = length(f.seen)
e = threw(() -> SW.load_rows(c, "icx_x", [(1, "中", "x")]))
check(e isa SW.SmartWireError && occursin("row 1, column V", e.msg) && occursin("U+4E2D", e.msg) && !occursin("中", e.msg),
      "2: a character that LATIN9 cannot hold names the row, the column and the code point, not the value: $(emsg(e))")
check(!any(x -> startswith(x, "INSERT"), f.seen[n0+1:end]), "2: nothing is sent after the refusal")
e = threw(() -> SW.load_rows(c, "icx_x", [(1, "a\0b", "x")]))
check(e isa SW.SmartWireError && occursin("U+0000", e.msg), "2: a NUL character is refused on the client: $(emsg(e))")
check(no_new_dirs(), "2: no work directory is left after a refusal")

# ---- 3. max_errors: one bad row fails with 0 (parser abort), is counted with 1 -------------------
f.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
e = threw(() -> SW.load_rows(c, "ICX_M", [(1, "ok"), (2, SECRET * "123"), (3, "ok")]))
check(e isa SW.SmartWireError && e.sqlstate == "22000" && e.bad_rows !== nothing && length(e.bad_rows) == 1 &&
      e.bad_rows[1].row == 2 && e.bad_rows[1].column == "V" && occursin(SECRET, e.bad_rows[1].reason) && e.rows_sent == 3,
      "3: max_errors 0: one bad row fails the load and names row 2, column V: $(emsg(e))")
check(!occursin(SECRET, e.msg), "3: the error message holds no field value (EXCEPTION PRIVACY)")
check(isempty(f.tables[("ADMIN", "ICX_M")].rows) && !c.closed && is42(c), "3: nothing is loaded, the connection works after 'x' 'e' 'E' 'Z'")
logger = Test.TestLogger(min_level=Base.CoreLogging.Debug)
r = Base.CoreLogging.with_logger(logger) do
    SW.load_rows(c, "ICX_M", [(1, "ok"), (2, SECRET * "123"), (3, "ok")]; max_errors=1)
end
check(r.inserted == 2 && r.rejected == 1 && length(r.bad_rows) == 1 && r.bad_rows[1].row == 2, "3: max_errors 1: the bad row is counted: $r")
check(occursin("MAXERRORS 2 ", loads(f)[end]), "3: max_errors 1 sends MAXERRORS 2")
loud = [string(l.message) for l in logger.logs if l.level >= Base.CoreLogging.Info]
check(any(m -> occursin("1 rows rejected", m) && occursin("row 2", m), loud) && !any(m -> occursin(SECRET, m), loud),
      "3: the WARNING names row 2 and holds no field value (LOG PRIVACY): $loud")
check(any(l -> l.level == Base.CoreLogging.Debug && occursin(SECRET, string(l.message)), logger.logs), "3: the server reason goes to DEBUG")
check(any(m -> occursin("3 rows sent, 2 inserted, 1 rejected", m), loud), "3: the INFO line gives sent and inserted")

# ---- 4. a server that ignores MAXERRORS, a tag above the rows sent ---------------------------
f2 = fake(mode=:ignore_maxerrors); c2 = conn(f2)
f2.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
e = threw(() -> SW.load_rows(c2, "ICX_M", [(1, "ok"), (2, "toolong")]))
check(e isa SW.SmartWireError && e.sqlstate == "22000" && occursin("inserted 1 of 2 rows", e.msg) && "ROLLBACK" in f2.seen,
      "4: a server that ignores MAXERRORS: the client check fails the load and rolls back: $(emsg(e))")
check(isempty(f2.tables[("ADMIN", "ICX_M")].rows), "4: the row is not committed")
f3 = fake(mode=:tag_over); c3 = conn(f3)
f3.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER")], [])
e = threw(() -> SW.load_rows(c3, "ICX_M", [(1,)]))
check(e isa SW.SmartWireError && occursin("inserted 99 rows, but 1 were sent", e.msg) && "ROLLBACK" in f3.seen &&
      isempty(f3.tables[("ADMIN", "ICX_M")].rows), "4: inserted > sent fails and rolls back: $(emsg(e))")
f4 = fake(mode=:bad_tag); c4 = conn(f4)
f4.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER")], [])
e = threw(() -> SW.load_rows(c4, "ICX_M", [(1,)]))
check(e isa SW.SmartWireError && occursin("gave no row count", e.msg) && "ROLLBACK" in f4.seen &&
      isempty(f4.tables[("ADMIN", "ICX_M")].rows), "4: a tag that is not INSERT fails and rolls back: $(emsg(e))")

# ---- 5. the file guard: only the load's own file, no unload, logs only in the work dir ---------
victim = joinpath(OUTSIDE, "victim.txt"); write(victim, "PRIVATE")
f4 = fake(mode=:other_file, other=victim); c4 = conn(f4)
e = threw(() -> SW.load_rows(c4, "ICX_G", [(1,)]; columns=["id"]))
check(e isa SW.SmartWireError && occursin("load sent only its own temporary file", e.msg), "5: a request for another file fails the load: $(emsg(e))")
check(isempty(f4.bytes) && any(x -> startswith(x, "frame 00000002"), f4.events), "5: no byte of the other file is sent; the 12-byte error frame is")
check(!haskey(f4.tables, ("ADMIN", "ICX_G")) && "ROLLBACK" in f4.seen && !c4.closed && is42(c4), "5: the created table rolls back; the connection works")
unl = joinpath(OUTSIDE, "unload.dat")
f5 = fake(mode=:unload, other=unl); c5 = conn(f5)
e = threw(() -> SW.load_rows(c5, "ICX_G", [(1,)]; columns=["id"]))
check(e isa SW.SmartWireError && occursin("unload refused", e.msg) && !ispath(unl), "5: an unload request in the load writes no file and fails: $(emsg(e))")
check(!haskey(f5.tables, ("ADMIN", "ICX_G")) && !c5.closed && is42(c5), "5: the load rolls back; the connection works")
f6 = fake(mode=:log_outside); c6 = conn(f6)
f6.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER")], [])
e = threw(() -> SW.load_rows(c6, "ICX_M", [(1,)]))
check(e isa SW.SmartWireError && occursin("outside the work directory", e.msg) && isempty(readdir(OUTSIDE) ∩ ["ICX_T.DBX.nzlog"]),
      "5: a log file outside the work directory is refused, nothing is written there: $(emsg(e))")
check(isempty(f6.tables[("ADMIN", "ICX_M")].rows), "5: the load with the refused log rolls back")
f7 = fake(mode=:never_read); c7 = conn(f7)
e = threw(() -> SW.load_rows(c7, "ICX_G", [(1,)]; columns=["id"]))
check(e isa SW.SmartWireError && occursin("did not read the client file", e.msg) && !haskey(f7.tables, ("ADMIN", "ICX_G")),
      "5: a count from a file the server never read fails the load: $(emsg(e))")
check(no_new_dirs(), "5: no work directory is left after the refusals")

# ---- 6. the caller's transaction: never commit; a failed load marks it failed ----------------------
SW.query(c7, "BEGIN")
n0 = length(f7.seen)
l6 = Test.TestLogger(min_level=Base.CoreLogging.Warn)
e = Base.CoreLogging.with_logger(l6) do
    threw(() -> SW.load_rows(c7, "ICX_G", [(1,)]; columns=["id"]))
end
seen6 = f7.seen[n0+1:end]
check(e isa SW.SmartWireError && occursin("send ROLLBACK", e.msg), "6: the error in the caller's transaction names ROLLBACK: $(emsg(e))")
check(!("COMMIT" in seen6) && !("BEGIN" in seen6), "6: no BEGIN and no COMMIT: $seen6")
# FAILED LOAD IN CALLER TX: the INSERT went out, so the transaction is failed.
check(c7.in_tx && c7.tx_failed, "6: the caller's transaction is marked failed after the failed load")
n1 = length(f7.seen)
e = threw(() -> SW.query(c7, "COMMIT"))
check(e isa SW.SmartWireError && !("COMMIT" in f7.seen[n1+1:end]), "6: COMMIT then throws and is not sent: $(emsg(e))")
SW.query(c7, "ROLLBACK")
check(!c7.in_tx && !c7.tx_failed && !haskey(f7.tables, ("ADMIN", "ICX_G")) && is42(c7),
      "6: ROLLBACK works and removes the created table")
f8 = fake(); c8 = conn(f8)
SW.query(c8, "BEGIN")
n0 = length(f8.seen)
r = SW.load_rows(c8, "ICX_G", [(1,), (2,)]; columns=["id"])
check(r.inserted == 2 && !("COMMIT" in f8.seen[n0+1:end]) && c8.in_tx, "6: a load in the caller's transaction never commits")
SW.query(c8, "ROLLBACK")
check(!haskey(f8.tables, ("ADMIN", "ICX_G")), "6: the caller's ROLLBACK removes the created table and the rows")

# ---- 7. names: the catalog fold, the four refusals, duplicates, trim -------------------------------
f9 = fake(); c9 = conn(f9)
r = SW.load_rows(c9, "\"Mixed\"", [(1,)]; columns=["\"lower\"", ])
check(haskey(f9.tables, ("ADMIN", "Mixed")) && f9.tables[("ADMIN", "Mixed")].cols[1][1] == "lower", "7: a quoted name keeps its case")
r = SW.load_rows(c9, " icx_straße ", [(1, 2)]; columns=[" id", "name "], schema="admin")
check(haskey(f9.tables, ("ADMIN", "ICX_STRAßE")) && first.(f9.tables[("ADMIN", "ICX_STRAßE")].cols) == ["ID", "NAME"],
      "7: blanks around a plain name go (NAME TRIM); ß stays in the upper-case table name")
r = SW.load_rows(c9, "\"a.b\"", [(1,)]; columns=["\"x.y\""])
check(haskey(f9.tables, ("ADMIN", "a.b")), "7: a quoted name with '.' is one name")
r = SW.load_rows(c9, "icx_q", [(1,)]; columns=["\" a \""])
check(first.(f9.tables[("ADMIN", "ICX_Q")].cols) == [" a "], "7: a quoted name keeps the blanks inside its quotes")
hdr = joinpath(mktempdir(), "h.csv"); write(hdr, "id, name\n1,x\n")
r = SW.load_csv(c9, "icx_hdr", hdr)
check(first.(f9.tables[("ADMIN", "ICX_HDR")].cols) == ["ID", "NAME"], "7: the CSV header 'id, name' gives ID and NAME (NAME TRIM)")
rm(dirname(hdr); recursive=true)
n0 = length(f9.seen)
for (what, thunk) in [("plain dotted table", () -> SW.load_rows(c9, "sales.orders", [(1,)]; columns=["id"])),
                      ("dotted schema", () -> SW.load_rows(c9, "t", [(1,)]; columns=["id"], schema="a.b")),
                      ("dotted column", () -> SW.load_rows(c9, "t", [(1,)]; columns=["price.usd"])),
                      ("dotted mapping key", () -> SW.load_rows(c9, "t", [Dict("a.b" => 1)])),
                      ("empty quoted name", () -> SW.load_rows(c9, "\"\"", [(1,)]; columns=["id"])),
                      ("quote inside a plain name", () -> SW.load_rows(c9, "a\"b", [(1,)]; columns=["id"])),
                      ("lone quote", () -> SW.load_rows(c9, "\"abc", [(1,)]; columns=["id"])),
                      ("only blanks", () -> SW.load_rows(c9, "  ", [(1,)]; columns=["id"])),
                      ("duplicate columns a, a", () -> SW.load_rows(c9, "t", [(1, 2)]; columns=["a", "a"])),
                      ("duplicate columns a, A", () -> SW.load_rows(c9, "t", [(1, 2)]; columns=["a", "A"])),
                      ("duplicate columns a, \"A\"", () -> SW.load_rows(c9, "t", [(1, 2)]; columns=["a", "\"A\""])),
                      ("create value", () -> SW.load_rows(c9, "t", [(1,)]; columns=["id"], create="always")),
                      ("max_errors -1", () -> SW.load_rows(c9, "t", [(1,)]; columns=["id"], max_errors=-1)),
                      ("max_errors true", () -> SW.load_rows(c9, "t", [(1,)]; columns=["id"], max_errors=true)),
                      ("bad type text", () -> SW.load_rows(c9, "t", [(1,)]; columns=["id" => "INT; DROP TABLE x"]))]
    local e = threw(thunk)
    check(e isa ArgumentError, "7: $what is a programming error: $(emsg(e))")
end
check(!any(x -> startswith(x, "CREATE") || startswith(x, "INSERT") || x == "BEGIN", f9.seen[n0+1:end]),
      "7: no CREATE, INSERT or BEGIN after the refusals")
check(no_new_dirs(), "7: no work directory after the refusals")
fl = fake(case="LOWERCASE"); cl = conn(fl)
SW.load_rows(cl, "Orders", [(1,)]; columns=["Id"])
check(haskey(fl.tables, ("admin", "orders")) || haskey(fl.tables, ("ADMIN", "orders")), "7: a LOWERCASE server folds a plain name to lower case: $(keys(fl.tables))")
fu = fake(case="WEIRD"); cu = conn(fu)
e = threw(() -> SW.load_rows(cu, "t", [(1,)]; columns=["id"]))
check(e isa SW.SmartWireError && occursin("identifier_case", e.msg) && !any(x -> startswith(x, "CREATE") || x == "BEGIN", fu.seen),
      "7: an unknown identifier_case is the catalog error, before any CREATE or BEGIN: $(emsg(e))")
f9.tables[("ADMIN", "ICX_V")] = Tbl("VIEW", [("ID", "INTEGER")], [])
e = threw(() -> SW.load_rows(c9, "icx_v", [(1,)]))
check(e isa ArgumentError && occursin("is a VIEW, not a table", e.msg), "7: a view is refused")
n0 = length(f9.seen)
e = threw(() -> SW.load_rows(c9, "nosuch", [(1,)]; columns=["id"], create="never"))
check(e isa SW.SmartWireError && occursin("does not exist", e.msg) && !any(x -> startswith(x, "CREATE"), f9.seen[n0+1:end]),
      "7: create=\"never\" and no table: an error, no CREATE")
e = threw(() -> SW.load_rows(c9, "icx_x2", [Dict("a" => 1), Dict("a" => 1, "b" => 2)]))
check(e isa ArgumentError && occursin("row 2 has the keys", e.msg), "7: a mapping row with an extra key is refused (no value is dropped)")
e = threw(() -> SW.load_rows(c9, "icx_x2", [(1, "a"), (2,)]; columns=["a", "b"]))
check(e isa ArgumentError && occursin("row 2 has 1 values", e.msg), "7: a short row is refused")
e = threw(() -> SW.load_rows(c9, "icx_x2", [(1, "a"), (2, 3)]; columns=["a", "b"]))
check(e isa ArgumentError && occursin("holds integer and text values", e.msg), "7: a kind conflict in load_rows names the column")
e = threw(() -> SW.load_rows(c9, "icx_x2", [(1, :sym)]; columns=["a", "b"]))
check(e isa SW.SmartWireError && occursin("row 1, column B", e.msg) && occursin("Symbol", e.msg), "7: a value of another type names the row and the column")

# ---- 8. empty loads, the type rules as data, inf into REAL -------------------------------------
n0 = length(f9.seen)
e = threw(() -> SW.load_rows(c9, "icx_empty", []; columns=["a", "b" => "INTEGER"]))
check(e isa ArgumentError && occursin("column A has no value", e.msg) && !any(x -> startswith(x, "CREATE"), f9.seen[n0+1:end]),
      "8: an empty load into a new table with an untyped column is an error, no CREATE: $(emsg(e))")
r = SW.load_rows(c9, "icx_empty", []; columns=["a" => "BIGINT"])
check(r.sent == 0 && r.inserted == 0 && r.created && !any(x -> startswith(x, "INSERT"), f9.seen[n0+1:end]),
      "8: an empty load with given types creates the table and sends no INSERT")
saved = SW.LOAD_DOC[]
try
    doc = copy(saved)                 # a shallow copy: the compiled patterns stay shared
    doc["type_rules"] = vcat(Any[Dict{String,Any}("rule_order" => 5, "is_active" => true, "min_nps" => "7.2", "max_nps" => nothing,
                                              "kind" => "integer", "template" => "INTEGER",
                                              "limits" => Any[Dict{String,Any}("stat" => "max_value", "max" => 2147483647)])], saved["type_rules"])
    SW.LOAD_DOC[] = doc
    SW.load_rows(c9, "icx_rule", [(5,)]; columns=["a"])
    check(f9.tables[("ADMIN", "ICX_RULE")].cols == [("A", "INTEGER")], "8: a new type_rules row changes the CREATE TABLE (rules are data)")
finally
    SW.LOAD_DOC[] = saved
end
f9.tables[("ADMIN", "ICX_R")] = Tbl("TABLE", [("F", "REAL"), ("N", "NUMERIC(10,4)")], [])
e = threw(() -> SW.load_rows(c9, "icx_r", [(Inf, 1.0)]))
check(e isa SW.SmartWireError && occursin("infinite REAL", e.msg), "8: inf into REAL is refused on the client: $(emsg(e))")
e = threw(() -> SW.load_rows(c9, "icx_r", [(1.0e-7, 1.0e-4), (NaN32, 2.5)]))
check(e isa SW.SmartWireError && e.bad_rows !== nothing && length(e.bad_rows) == 1 && e.bad_rows[1].column == "F",
      "8: NaN is left to the server, which refuses it as a bad row: $(emsg(e))")
check(occursin("0.0001", String(copy(f9.bytes))) && !occursin("1.0e-4", String(copy(f9.bytes))), "8: a float into NUMERIC goes positional")
n0 = length(f9.seen)
e = threw(() -> SW.load_rows(c9, "icx_tn", [(Time(1, 2, 3),), (Time(1, 2, 3, 0, 0, 5),)]; columns=["t"]))
check(e isa SW.SmartWireError && occursin("row 2", e.msg) && occursin("nanoseconds", e.msg) &&
      !any(x -> startswith(x, "CREATE") || startswith(x, "INSERT"), f9.seen[n0+1:end]),
      "8: a Time with nanoseconds is refused on the client and names the row; nothing is sent: $(emsg(e))")

# ---- 9. load_csv: header, every row, quoted line breaks, the line map ----------------------------
dir = mktempdir()
csv = joinpath(dir, "a.csv")
write(csv, "\ufeffid,amount,when,code,note\r\n1,1.5,2024-01-02,00123,\"a, \"\"b\"\"\"\r\n\r\n2,2,2024-02-30,7,\"two\nlines\"\n3,1e3,2024-03-04,8,\n4,,2024-03-05,9,\"\"\n")
fc = fake(); cc = conn(fc)
r = SW.load_csv(cc, "icx_csv", csv)
tc = fc.tables[("ADMIN", "ICX_CSV")]
check(r.inserted == 4 && [ty for (_, ty) in tc.cols] == ["BIGINT", "DOUBLE PRECISION", "NVARCHAR(10)", "NVARCHAR(5)", "NVARCHAR(9)"],
      "9: every row decides the types (2024-02-30 is text, 00123 is text, 1e3 makes a float): $(tc.cols)")
check(tc.rows[1][5] == "a, \"b\"" && tc.rows[2][5] == "two\nlines" && tc.rows[3][5] === nothing && tc.rows[4][5] == "",
      "9: a quoted field keeps the delimiter, quotes and LF; unquoted empty is NULL, \"\" is empty: $([x[5] for x in tc.rows])")
check(tc.rows[1][1] == 1 && tc.rows[4][2] === nothing, "9: the BOM is gone from the first header name")
fc.tables[("ADMIN", "ICX_CSV2")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(3)")], [])
csv2 = joinpath(dir, "b.csv")
write(csv2, "id,v\n1,ok\n\n2,\"a\nb\"\n3,$SECRET\n")
e = threw(() -> SW.load_csv(cc, "icx_csv2", csv2))
check(e isa SW.SmartWireError && e.bad_rows !== nothing && length(e.bad_rows) == 1 && e.bad_rows[1].row == 3 &&
      e.bad_rows[1].line == 6 && occursin("row 3 line 6", e.msg) && !occursin(SECRET, e.msg),
      "9: a bad CSV row names its record and its line (after an empty line and a quoted LF): $(emsg(e))")
m = SW.CsvLineMap(); for l in 2:100_001 SW.add_line!(m, l) end
check(length(m.records) == 1 && SW.line_of(m, 100_000) == 100_001, "9: the line map keeps one entry for 100000 plain records (SPARSE CSV LINE MAP)")
n0 = length(fc.seen)
for (what, text, frag) in [("header a,a", "qq,qq\n1,2\n", "CSV header columns 1 and 2 are the same name"),
                           ("header a,A", "qq,QQ\n1,2\n", "CSV header columns 1 and 2 are the same name"),
                           ("dotted header", "qq.zz\n1\n", "the CSV header name in column 1: a plain name must not hold '.'"),
                           ("quote in a header name", "id,q\"z\n1,2\n", "the CSV header name in column 2: a plain name must not hold a double quote"),
                           ("empty header name", "a,\n1,2\n", "empty name in column 2"),
                           ("short record", "a,b\n1\n", "line 2 has 1 fields"),
                           ("text after a closing quote", "a\n\"x\"y\n", "follows a closing quote"),
                           ("no closing quote", "a\n\"x\n", "no closing quote")]
    p = joinpath(dir, "bad.csv"); write(p, text)
    local e = threw(() -> SW.load_csv(cc, "icx_bad", p))
    check(e isa ArgumentError && occursin(frag, e.msg), "9: $what is refused: $(emsg(e))")
    # A CSV header name is file content: the message names its position only.
    e isa ArgumentError && check(!occursin("qq", lowercase(e.msg)) && !occursin("zz", e.msg), "9: $what: no header text in the message")
end
p = joinpath(dir, "nocol.csv"); write(p, "id,qqx\n1,2\n")
e = threw(() -> SW.load_csv(cc, "icx_csv2", p))
check(e isa ArgumentError && occursin("has no column for the CSV header column 2", e.msg) && !occursin("QQX", uppercase(e.msg)),
      "9: a header name with no table column is named by its position: $(emsg(e))")
check(!any(x -> startswith(x, "CREATE") || startswith(x, "INSERT"), fc.seen[n0+1:end]), "9: the CSV refusals send no CREATE or INSERT")
p = joinpath(dir, "latin.csv"); write(p, UInt8[0x61, 0x0a, 0xe9, 0x0a])
e = threw(() -> SW.load_csv(cc, "icx_bad", p))
check(e isa SW.SmartWireError && occursin("line 2 of the CSV file is not UTF-8", e.msg), "9: a byte that is not UTF-8 names its line")
p = joinpath(dir, "semi.csv"); write(p, "a;b\r1;'x;y'\r2;''\r")
r = SW.load_csv(cc, "icx_semi", p; delimiter=';', quotechar='\'')
check(r.inserted == 2 && fc.tables[("ADMIN", "ICX_SEMI")].rows[1][2] == "x;y", "9: CR record ends, another delimiter and quote")
e = threw(() -> SW.load_csv(cc, "icx_semi", p; delimiter='\n'))
check(e isa ArgumentError, "9: LF as the delimiter is refused")
check(no_new_dirs(), "9: no work directory is left")

# ---- 10. ERROR CODE, CANCEL CLEANUP, PARSER ABORT in the drain ----------------------------------
fx = fake(mode=:cancel_log); cx = conn(fx)
fx.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
SW.set_query_timeout!(cx, 0.5)
e = within(30, "10: the timeout guard") do
    threw(() -> SW.load_rows(cx, "ICX_M", [(1, "ok"), (2, "toolong")]; max_errors=5))
end
check(e isa SW.SmartWireError && e.sqlstate == "57014" && e.bad_rows !== nothing && length(e.bad_rows) == 1,
      "10: one logged bad row, max_errors 5 and a timeout: the caller sees 57014, with the bad row attached: $(emsg(e)) $(e isa SW.SmartWireError ? e.sqlstate : "")")
check("cancel" in fx.events && !cx.closed && no_new_dirs(), "10: the cancel goes out, the log frame is read, the connection stays open, no work dir is left")
SW.set_query_timeout!(cx, 0)
check(is42(cx), "10: the connection works after the timeout")
fd = fake(mode=:x_drain); cd = conn(fd)
fd.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER")], [])
task = current_task()
watch = @async begin
    t0 = time()
    while !("done-read" in fd.events) && time() - t0 < 10
        sleep(0.01)
    end
    sleep(0.3)
    istaskdone(task) || schedule(task, InterruptException(); error=true)
end
res = within(30, "10: the cancel guard") do
    try SW.load_rows(cd, "ICX_M", [(1,), (2,)]) catch err; err end
end
wait(watch)
check(res isa InterruptException, "10: the interrupt reaches the caller: $res")
check(!cd.closed && "cancel" in fd.events && is42(cd), "10: the drain reads 'x' and 'e' on to 'Z' and keeps the connection (PARSER ABORT)")
check(no_new_dirs() && "ROLLBACK" in fd.seen, "10: the work directory is removed after the drain; the load rolled back")
# A file request ('l') that comes only after the cancel: the drain answers
# with the 12-byte EXTAB_ERROR frame and sends no byte of the file.
fl = fake(mode=:late_l); cl = conn(fl)
fl.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER")], [])
task = current_task()
watch = @async begin
    t0 = time()
    while !("waiting" in fl.events) && time() - t0 < 10
        sleep(0.01)
    end
    sleep(0.3)
    istaskdone(task) || schedule(task, InterruptException(); error=true)
end
e = within(30, "10: the late file request") do
    try SW.load_rows(cl, "ICX_M", [(1,), (2,)]) catch err; err end
end
wait(watch)
late = filter(x -> startswith(x, "late-l "), fl.events)
check(e isa InterruptException && "cancel" in fl.events, "10: an interrupt during the load: the cancel goes out: $e")
check(length(late) == 1 && late[1] == "late-l " * bytes2hex(SW.EXT_LOAD_ERROR_FRAME) && fl.blocks == 0,
      "10: the drain answers the late 'l' with the error frame and sends no data: $late")
check(!cl.closed && is42(cl) && no_new_dirs(), "10: the connection works and no work directory is left")

# ---- 11. TRANSACTION GUARD: the driver's own ROLLBACK passes the guard -----------------------------
fg = fake(); cg = conn(fg)
SW.set_query_timeout!(cg, 0.3)
e = within(30, "11: the timeout in the block") do
    threw(() -> SW.transaction(cg) do
        SW.query(cg, "SLOW")
    end)
end
SW.set_query_timeout!(cg, 0)
check(e isa SW.SmartWireError && e.sqlstate == "57014" && fg.seen[end] == "ROLLBACK" && !cg.in_tx && !cg.tx_block,
      "11: a timeout inside transaction(): the driver's ROLLBACK is sent: $(emsg(e)) $(fg.seen[end-2:end])")
check(is42(cg), "11: the connection works after it")
e = threw(() -> SW.transaction(() -> SW.query(cg, "ROLLBACK"), cg))
check(e isa SW.SmartWireError && occursin("inside SmartWire.transaction", e.msg), "11: a caller ROLLBACK inside the block is still refused")
check(!cg.in_tx && is42(cg), "11: the block rolled back with the driver's own ROLLBACK")

# ---- 12. local_data_dir with no secure walk (LOCAL_DATA_DIR LOGS OFF LINUX) ---------------------------
root = mktempdir()
fr = fake(); cr = conn(fr; local_data_dir=root)
fr.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
SW.EXT_NOFOLLOW_OVERRIDE[] = 0
try
    local e = threw(() -> SW.load_rows(cr, "ICX_M", [(1, "ok"), (2, "toolong")]))
    check(e isa SW.SmartWireError && e.bad_rows !== nothing && length(e.bad_rows) == 1 && e.bad_rows[1].row == 2,
          "12: the forced portable branch: max_errors 0 gives the bad-rows error naming row 2: $(emsg(e))")
    check(startswith(fr.sql_file, realpath(root)) && isempty(readdir(root)), "12: the work directory was inside local_data_dir and is gone")
finally
    SW.EXT_NOFOLLOW_OVERRIDE[] = nothing
end

# ---- 13. Windows path rules (no \\?\ in SQL, containment on the normal form) ---------------------
# File identity: an inode of 0 (no identity on some Windows file systems) is never the same file.
fid(dev, ino) = (device=dev, inode=ino)
check(SW.same_file(fid(1, 5), fid(1, 5)) && !SW.same_file(fid(1, 5), fid(1, 6)) && !SW.same_file(fid(1, 5), fid(2, 5)) &&
      !SW.same_file(fid(1, 0), fid(1, 0)) && !SW.same_file(fid(1, 0), fid(1, 5)), "13: same_file: inode 0 is never the same file")
check(SW.no_verbatim("\\\\?\\C:\\Users\\a") == "C:\\Users\\a" && SW.no_verbatim("\\\\?\\UNC\\srv\\share\\x") == "\\\\srv\\share\\x" &&
      SW.no_verbatim("/tmp/x") == "/tmp/x", "13: the \\\\?\\ prefix goes")
check(SW.path_inside("/a/b/c", "/a/b") && !SW.path_inside("/a/bc", "/a/b") && !SW.path_inside("/a/b", "/a/b") &&
      SW.path_inside("/x", "/"), "13: path_inside needs a separator after the root")
let cz = SW.Connection(SW.Sockets.TCPSocket(), C_NULL, C_NULL, "", "", "", root, nothing, false)
    check(SW.checked_ext_path(cz, joinpath(root, "..", "x.dat")) === nothing, "13: '..' out of local_data_dir is refused")
    check(SW.checked_ext_path(cz, joinpath(root, "f.dat")) == joinpath(realpath(root), "f.dat"), "13: a file inside passes")
end

# ---- 14. RULE KEYS: a key or value that the reader does not implement is an error -------------------
src = read(SW.LOAD_FILE, String)
for (what, from, to) in [("csv_rules key", "\"strip_bom\": true,", "\"strip_bom\": true, \"trim\": true,"),
                         ("csv encoding", "\"encoding\": \"utf-8\",\n    \"strip_bom\"", "\"encoding\": \"latin1\",\n    \"strip_bom\""),
                         ("column encoding", "\"encoding\": \"ascii\"", "\"encoding\": \"ebcdic\""),
                         ("float form", "\"form\": \"shortest\"", "\"form\": \"engineering\""),
                         ("escape key", "\"null_marker\": \"\\\\N\",", "\"null_marker\": \"\\\\N\", \"quote\": \"x\","),
                         # RULE KEYS DETAIL (review of PR #1123): one bad copy for each check.
                         ("type limit stat", "\"stat\": \"min_value\", \"min\": -9223372036854775808",
                                             "\"stat\": \"min_valu\", \"min\": -9223372036854775808"),
                         ("type limit key", "\"stat\": \"min_value\", \"min\": -9223372036854775808",
                                            "\"stat\": \"min_value\", \"min\": -9223372036854775808, \"step\": 1"),
                         ("template placeholder", "\"template\": \"NUMERIC({precision},0)\"",
                                                  "\"template\": \"NUMERIC({precison},0)\""),
                         ("option placeholder", "\"value\": \"{logdir}\"", "\"value\": \"{log_dir}\""),
                         ("ignore_case value", "\"ignore_case\": true", "\"ignore_case\": \"yes\""),
                         ("two-character escape", "\"escape\": \"\\\\\"", "\"escape\": \"\\\\\\\\\"")]
    occursin(from, src) && count(from, src) == 1 || (check(false, "14: the test text for $what is in the file once"); continue)
    local e = threw(() -> SW.parse_load_document(replace(src, from => to; count=1)))
    check(e isa SW.SmartWireError && occursin("does not implement", e.msg), "14: an unknown $what is refused: $(emsg(e))")
end
check(SW.parse_load_document(src) isa AbstractDict, "14: the shipped file parses")
# RULE KEYS AND is_active: a switched-off row may name a value that the driver
# does not implement; the same value in an active row is refused (above).
off = replace(src, "{\"rule_order\": 1000, \"is_active\": true, \"format_type_pattern\": \"^.*\$\", \"encoding\": \"ascii\"" =>
                   "{\"rule_order\": 1000, \"is_active\": false, \"format_type_pattern\": \"^.*\$\", \"encoding\": \"ebcdic\""; count=1)
check(off != src, "14: the test text for the inactive row is in the file")
e = threw(() -> SW.parse_load_document(off))
check(e === nothing, "14: an inactive row with an unknown encoding is accepted: $(emsg(e))")
refusal_on = "\"is_active\": true, \"status\": \"enabled\", \"min_nps\": \"7.2\", \"max_nps\": null, \"format_type_pattern\": \"^REAL\""
check(count(refusal_on, src) == 1 && count("\"ignore_case\": true", src) == 1, "14: the test text for the inactive value refusal is in the file once")
off2 = replace(replace(src, refusal_on => replace(refusal_on, "\"is_active\": true" => "\"is_active\": false"); count=1),
               "\"ignore_case\": true" => "\"ignore_case\": \"yes\""; count=1)
e = threw(() -> SW.parse_load_document(off2))
check(e === nothing, "14: an inactive value refusal with a bad ignore_case is not checked: $(emsg(e))")
# csv_rules.strip_bom is honoured for both values.
function first_field(strip)
    rules = copy(SW.LOAD_DOC[]["csv_rules"]); rules["strip_bom"] = strip
    out = Any[]
    SW.csv_records((l, r) -> push!(out, copy(r)), "t", SW.ByteIn(IOBuffer("\ufeffid,v\n1,2\n")), ',', '"', rules)
    out[1][1]
end
check(first_field(true) == "id", "14: strip_bom true removes the BOM")
check(first_field(false) == "\ufeffid", "14: strip_bom false keeps the BOM in the first value")

# ---- 15. TYPE-RULE MESSAGE: no field value in the error -------------------------------------------
ft = fake(); ct = conn(ft)
big = big"1000000000000000000000000000000000000001"
e = threw(() -> SW.load_rows(ct, "ICX_BIG", [(big,)]; columns=["n"]))
check(e isa SW.SmartWireError && occursin("no type rule fits", e.msg) && occursin("precision=40", e.msg) &&
      !occursin(string(big), e.msg) && !occursin("min_value", e.msg) && !occursin("max_value", e.msg),
      "15: a 40-digit integer: the error names the precision, not the value: $(emsg(e))")
check(isempty(loads(ft)) && no_new_dirs(), "15: nothing was sent and no work dir is left")
check(read(SW.LOAD_FILE) == read(joinpath(@__DIR__, "..", "..", "bulk-load.json")), "14: src/bulk-load.json is a byte-equal copy of the master file")

# ---- 18. SERVER REASON CLASS v2: no part of the server's reason in a message or a log line ---------
# The fake gives reasons with an UNQUOTED value: letters only ('Smithers') and mixed ('12345abc').
fq = fake(mode=:unquoted); cq = conn(fq)
fq.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
vals = [(1, "ok"), (2, "Smithers"), (3, "12345abc")]
leaks(m) = any(x -> occursin(x, m), ("Smith", "12345", "abc", "Bad numeric", "numeric value"))
e = threw(() -> SW.load_rows(cq, "ICX_M", vals))
check(e isa SW.SmartWireError && e.bad_rows !== nothing && length(e.bad_rows) == 2 &&
      occursin("Smithers", e.bad_rows[1].reason) && occursin("12345abc", e.bad_rows[2].reason),
      "18: the full server reasons stay in bad_rows: $(emsg(e))")
check(e isa SW.SmartWireError && !leaks(e.msg) && occursin("row 2 (column V): refused by the server", e.msg) &&
      e.sqlstate == "22000", "18: the exception text holds no part of the server reason: $(emsg(e))")
lq = Test.TestLogger(min_level=Base.CoreLogging.Debug)
rq = Base.CoreLogging.with_logger(lq) do
    SW.load_rows(cq, "ICX_M", vals; max_errors=2)
end
loud = [string(l.message) for l in lq.logs if l.level >= Base.CoreLogging.Info]
check(rq.rejected == 2 && any(m -> occursin("refused by the server", m), loud) && !any(leaks, loud),
      "18: no INFO or WARNING line holds a part of the server reason: $loud")
check(any(l -> l.level == Base.CoreLogging.Debug && occursin("Smithers", string(l.message)), lq.logs),
      "18: the full reason is at DEBUG")

# ---- 16. CANCEL CLEANUP: a log write that fails is a WARNING; the read goes on to 'Z' --------------
if Sys.islinux() && ispath("/dev/full")
    fw = fake(); cw = conn(fw)
    fw.tables[("ADMIN", "ICX_M")] = Tbl("TABLE", [("ID", "INTEGER"), ("V", "CHARACTER VARYING(5)")], [])
    # The log file is /dev/full: every write fails with "no space left".
    # The replaced method stays for the rest of the run: keep this section near the end.
    SW.eval(:(load_log_open(c::Connection, p::AbstractString) = open("/dev/full", "w")))
    wl = Test.TestLogger(min_level=Base.CoreLogging.Warn)
    rw = try
        Base.CoreLogging.with_logger(wl) do
            SW.load_rows(cw, "ICX_M", [(1, "ok"), (2, "toolong"), (3, "ok")]; max_errors=1)
        end
    catch err
        err
    end
    msgs = [string(l.message) for l in wl.logs]
    check(rw isa SW.LoadResult && rw.inserted == 2 && rw.rejected == 1,
          "16: a failed log write does not stop the load: $(rw isa Exception ? emsg(rw) : rw)")
    check(any(m -> occursin("could not be", m) && occursin("log file", m), msgs), "16: the failed log write is a WARNING: $msgs")
    check(!cw.closed && is42(cw) && no_new_dirs(), "16: the connection works and no work dir is left")
    # A log larger than the stream buffer: the write itself fails.
    wl2 = Test.TestLogger(min_level=Base.CoreLogging.Warn)
    many = [(k, isodd(k) ? "ok" : "toolong") for k in 1:6000]
    rw2 = try
        Base.CoreLogging.with_logger(wl2) do
            SW.load_rows(cw, "ICX_M", many; max_errors=3000)
        end
    catch err
        err
    end
    msgs2 = [string(l.message) for l in wl2.logs]
    check(rw2 isa SW.LoadResult && rw2.inserted == 3000 && rw2.rejected == 3000,
          "16: a large failed log write does not stop the load: $(rw2 isa Exception ? emsg(rw2) : rw2)")
    check(any(m -> occursin("could not be written", m), msgs2), "16: the failed write is a WARNING: $(first.(msgs2, 120))")
    check(!cw.closed && is42(cw) && no_new_dirs(), "16: the connection works after the large failed log")
end

# ---- 17. an unload whose client file cannot be written fails; it never reads as a success ----------
if Sys.islinux() && ispath("/dev/full")
    fu = fake(); cu = conn(fu; unload_overwrite=true)
    # The client file is /dev/full: every write fails with "no space left".
    SW.eval(:(open_ext_write(c::Connection, target; excl::Bool=false) = open("/dev/full", "w")))
    e = within(30, "17: the unload") do
        threw(() -> SW.query(cu, "UNLOAD_FULL"))
    end
    check(e isa SW.SmartWireError && occursin("client file could not be written", e.msg),
          "17: a failed write of the unload file fails the statement: $(emsg(e))")
    check(!cu.closed && is42(cu), "17: the connection works after the failed unload")
end


if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
