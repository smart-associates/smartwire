# Regression test (#456): the Julia driver returned or sent wrong values.
#   DATE/TIMESTAMP before year 1 print as "0044-03-15 BC"
#   INTERVAL keeps the sign of the time part ("-1 day -02:00:00")
#   NCHAR(n) pads to n characters (the descriptor size is n, not 4 * n)
#   a Vector{UInt8} parameter is sent as x'..' hex; any other Vector, Tuple
#   or Dict parameter raises an error (it was sent as its Julia text).
# Run: julia --project=. test/values_456_test.jl
include("../src/SmartWire.jl")
using .SmartWire

failures = 0
function check(got, want, what)
    global failures
    if got == want
        println("ok ", what)
    else
        failures += 1
        println(stderr, "FAILED: $what: got [$got], want [$want]")
    end
end

# A one-field dbos tuple. A varying field is the u16 length (with its 2 bytes)
# then the bytes; a fixed field is the bytes at offset 0.
function one(t, size, payload::Vector{UInt8}; fixed=false)
    d = SmartWire.DbosDesc(0, 0, 1, Int32[t], Int32[size], Int32[0], Int32[0], Bool[fixed])
    SmartWire.dbos_decode(d, vcat(reinterpret(UInt8, [hton(Int32(length(payload)))]), payload), 1)[1]
end
varyingf(b) = vcat(reinterpret(UInt8, [htol(UInt16(length(b) + 2))]), b)
le(x) = collect(reinterpret(UInt8, [htol(x)]))

const DAY = 86_400_000_000
const HR = 3_600_000_000
iv(us, months=0) = one(SmartWire.T_INTERVAL, 12, vcat(le(Int64(us)), le(Int32(months))); fixed=true)
date(y, m, d) = one(SmartWire.T_DATE, 4,
    le(Int32(SmartWire.date2j(y, m, d) - SmartWire.date2j(2000, 1, 1))); fixed=true)
ts(y, m, d, us) = one(SmartWire.T_TIMESTAMP, 8,
    le(Int64((SmartWire.date2j(y, m, d) - SmartWire.date2j(2000, 1, 1)) * DAY + us)); fixed=true)

check(date(2024, 2, 29), "2024-02-29", "date_ad")
check(date(-43, 3, 15), "0044-03-15 BC", "date_bc")
check(date(0, 12, 31), "0001-12-31 BC", "date_year_one_bc")
check(date(1, 1, 1), "0001-01-01", "date_year_one")
check(ts(-43, 3, 15, 12 * HR), "0044-03-15 12:00:00 BC", "timestamp_bc")
check(ts(2024, 2, 29, 1_500_000), "2024-02-29 00:00:01.5", "timestamp_ad")

check(iv(-(DAY + 2 * HR)), "-1 day -02:00:00", "interval_negative_time_keeps_sign")
check(iv(-500_000), "-00:00:00.5", "interval_negative_fraction_only")
check(iv(DAY + 2 * HR), "1 day 02:00:00", "interval_positive")
check(iv(3 * DAY), "3 days", "interval_days_plural")
check(iv(0, 14), "1 year 2 mons", "interval_months")
check(iv(0, -14), "-1 year -2 mons", "interval_negative_months")
check(iv(0), "00:00:00", "interval_zero")

check(one(SmartWire.T_NCHAR, 6, varyingf(Vector{UInt8}("abc"))), "abc   ", "nchar_padded_to_n_chars")
check(one(SmartWire.T_NCHAR, 6, varyingf(Vector{UInt8}("é€"))), "é€    ", "nchar_counts_code_points")
check(one(SmartWire.T_NCHAR, 3, varyingf(Vector{UInt8}("abc"))), "abc", "nchar_full")
check(one(SmartWire.T_NVARCHAR, 6, varyingf(Vector{UInt8}("abc"))), "abc", "nvarchar_not_padded")

check(SmartWire.literal(UInt8[0, 255, 16]), "x'00ff10'", "param_bytes_hex")
check(SmartWire.literal(UInt8[]), "x''", "param_bytes_empty")
check(SmartWire.literal("O'B"), "'O''B'", "param_string")
for bad in (Int[1, 2], ["a"], (1, 2), Dict(1 => 2), Set([1]))
    e = try; SmartWire.literal(bad); nothing; catch e; e; end
    check(e isa SmartWire.SmartWireError, true, "param_$(typeof(bad))_is_error")
end

failures == 0 || (println(stderr, "$failures FAILED"); exit(1))
println("all ok")
