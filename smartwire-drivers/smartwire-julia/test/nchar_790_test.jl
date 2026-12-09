# Regression test (#790): NCHAR(n) is padded to n characters. Base rpad pads
# to the display width, so an emoji (width 2) lost a blank and U+FEFF
# (width 0) gained one.
# Run: julia --project=. test/nchar_790_test.jl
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

function nchar(s, n)
    b = Vector{UInt8}(codeunits(s))
    payload = vcat(reinterpret(UInt8, [htol(UInt16(length(b) + 2))]), b)
    d = SmartWire.DbosDesc(0, 0, 1, Int32[SmartWire.T_NCHAR], Int32[n], Int32[0], Int32[0], Bool[false])
    SmartWire.dbos_decode(d, vcat(reinterpret(UInt8, [hton(Int32(length(payload)))]), payload), 1)[1]
end

for (s, name) in [("\U1F600x", "emoji"), ("\UFEFFbom", "bom"), ("ab", "plain"), ("äé€", "latin")]
    got = nchar(s, 10)
    check(length(got), 10, "$name has 10 characters")
    check(got, s * " "^(10 - length(s)), "$name keeps its blanks")
end
check(nchar("abcdef", 4), "abcdef", "a value longer than n is not cut")

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
