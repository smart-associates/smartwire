# The entry point of `Pkg.test("SmartWire")`. It runs the OFFLINE tests only:
# test/unit_tests.jl and every test/*_test.jl. These tests use a loopback fake
# appliance and need no NPS host. The live tests (*_live.jl, *_e2e.jl) need a
# real appliance, so this file does not run them.
#
# Each test file is a script that includes src/SmartWire.jl as a module and
# ends with exit(1) on a failure. So each file runs in its own Julia process,
# the same way as the CI steps (julia --project=. test/<file>). A file that
# fails gives a failed @test with its name, and the other files still run.
#
# The tests in test/interfaces/ need the registry packages DBInterface and
# Tables, so they have their own environment and this file does not run them.
using Test

const TEST_DIR = @__DIR__
const PROJECT = dirname(TEST_DIR)

# Discover the files, so that a new offline test runs here with no edit.
const OFFLINE_TESTS = sort!(vcat(["unit_tests.jl"],
    filter(f -> endswith(f, "_test.jl"), readdir(TEST_DIR))))

@testset "SmartWire offline tests" begin
    for file in OFFLINE_TESTS
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$PROJECT $(joinpath(TEST_DIR, file))`
        # Run from the package folder, as CI does, because some tests use
        # paths that are relative to it.
        ok = success(pipeline(Cmd(cmd; dir=PROJECT); stdout=stdout, stderr=stderr))
        @test ok
        ok || @error "SmartWire offline test failed" file
    end
end
