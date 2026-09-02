# Tests

`go test` is used for testing.

## Offline

```
go build ./...
go vet ./...
go test ./...
```

Clean on any machine — no appliance, no network, no credentials. Every test in
`testInterfaces_test.go` needs a live appliance, so all 24 report `SKIP` with a
reason (`go test -v ./...` names each one). `ok` with nothing having run is
**not** coverage; the skip reasons are the honest signal.

The driver's own offline regression checks live in the smartwire-go directory
above this one, not in this vendored fork source.

## Live

Point the suite at a reachable appliance:

```
SMARTWIRE_TEST_HOSTS=<appliance> go test -v ./...
```

`SMARTWIRE_TEST_HOSTS` is the same comma-separated variable every other driver
harness in this programme reads; this suite is single-connection and uses the
first entry. Optional overrides:

| Variable | Default |
|---|---|
| `SMARTWIRE_TEST_DB` | `DEVELOPMENT` |
| `SMARTWIRE_TEST_USER` | `admin` |
| `SMARTWIRE_TEST_PASSWORD` | `password` |
| `SMARTWIRE_TEST_GO_CONNINFO` | *(unset — supplies the whole connection string verbatim, ignoring all of the above)* |

Nothing is hardcoded: no hostname or credential is committed. The composed
string sets `logLevel=OFF`, because nzgo writes its log file into the process
CWD and would otherwise litter the source tree; use
`SMARTWIRE_TEST_GO_CONNINFO` if you want to exercise logging.

The JSON/JSONB/JSONPATH tests self-skip against servers older than the release
that introduced each type, so a full pass on NPS 7.x legitimately shows skips.

## Benchmarks

```
SMARTWIRE_TEST_HOSTS=<appliance> go test -bench .
```
