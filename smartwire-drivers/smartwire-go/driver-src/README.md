# nzgo - a pure Go language driver for IBM Performance Server for PostgreSQL
This project provides a native Go language database driver for IBM Performance Server for PostgreSQL.

## Install

The module path `biz.smartassociates/smartwire-go/v12` is not on a public
server, so `go get` fails with "no such host". Point your module at the
`driver-src` folder of this repository with a `replace` directive. Run these
commands in your own module:

```bash
go mod edit -require=biz.smartassociates/smartwire-go/v12@v12.0.12 \
            -replace=biz.smartassociates/smartwire-go/v12=/path/to/smartwire-drivers/smartwire-go/driver-src
go mod tidy
```

Go ignores the version after `@` when a `replace` directive names a folder.
`go mod tidy` adds the dependencies of the driver (`golang-jwt/jwt/v5`, and
`jcmturner/gokrb5/v8` with `golang.org/x/crypto` for Kerberos) to your `go.mod`. Go 1.21 or later is needed. Then import the driver as shown
below. Or vendor the `driver-src` folder into your own tree.

## Docs

For detailed documentation and basic usage examples, run `go doc -all
biz.smartassociates/smartwire-go/v12` in a module that uses the driver. The
module path has no public documentation page.

## Tests

`go test` is used for testing.  See [TESTS.md](TESTS.md) for more details.

## Features

* TLSv1.2 crypto support
* LDAP support
* Transaction support: begin, rollback, commit
* Full support for all IBM PDA data types
* Full DDL, DML query syntax support for IBM PDA
* Full external table support (load and unload)
* Configurable logging feature
* Prepared statement support
* Support JSON, JSONB and JSONPATH datatypes

## Thank you (alphabetical)

Some of these contributions are from the original library `lib/pq` whose
code still exists in here. Below are the contributors for IBM PDA specific
code.

* Abhiskek Jog (abhishekjog)
* Sandeep Powar (sandippawar1412)
* Shabbir Mohammad (shabbir10july)
