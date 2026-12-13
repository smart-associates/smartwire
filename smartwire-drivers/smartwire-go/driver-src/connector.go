package smartwire

import (
	"context"
	"database/sql/driver"
	"errors"
	"fmt"
	"os"
	"strings"
)

// Connector represents a fixed configuration for the pq driver with a given
// name. Connector satisfies the database/sql/driver Connector interface and
// can be used to create any number of DB Conn's via the database/sql OpenDB
// function.
//
// See https://golang.org/pkg/database/sql/driver/#Connector.
// See https://golang.org/pkg/database/sql/#OpenDB.
type Connector struct {
	opts          values
	dialer        Dialer
	noticeHandler func(notice string)
	onConnect     func(ctx context.Context, c driver.Conn) error
}

// SetOnConnect sets a function that the Connector calls on each new
// connection, after the login and the session settings and before the
// connection goes to database/sql. Use it to set up a session, for
// example to run SET statements. The connection c implements
// driver.ExecerContext and driver.QueryerContext.
//
//   - A nil function removes the hook. A hook set now does not change a
//     connection that is already open.
//   - When the function returns an error, or panics, the Connector closes
//     the connection and returns the error (a panic goes on) to the caller
//     of Connect. database/sql then reports it as the error of the call
//     that needed the connection.
//   - A transaction that the function leaves open is an error: the
//     Connector rolls it back by the close and returns an error that says
//     so. A pooled connection must never start with an open transaction.
//   - The function must not keep c after it returns.
func (c *Connector) SetOnConnect(fn func(ctx context.Context, c driver.Conn) error) {
	c.onConnect = fn
}

// SetNoticeHandler sets a function that the driver calls for each server
// notice (NoticeResponse) on the connections that this Connector opens later,
// for example EXPLAIN plans and SHOW answers. The driver calls it when the
// statement's response is fully read, once for each notice that the statement
// keeps (at most 100, in order). It runs on the goroutine that runs the
// statement, so it must not block and must not use the connection. A panic
// in it is logged and ignored. The text is the server text without the
// trailing newline.
// See also NoticeReader for the notices of the last statement (GH #152).
func (c *Connector) SetNoticeHandler(h func(notice string)) {
	c.noticeHandler = h
}

// Connect returns a connection to the database using the fixed configuration
// of this Connector. Context is not used.
func (c *Connector) Connect(ctx context.Context) (driver.Conn, error) {
	return c.open(ctx)
}

// Driver returnst the underlying driver of this Connector.
func (c *Connector) Driver() driver.Driver {
	return &Driver{}
}

// NewConnector returns a connector for the pq driver in a fixed configuration
// with the given dsn. The returned connector can be used to create any number
// of equivalent Conn's. The returned connector is intended to be used with
// database/sql.OpenDB.
//
// See https://golang.org/pkg/database/sql/driver/#Connector.
// See https://golang.org/pkg/database/sql/#OpenDB.
func NewConnector(dsn string) (*Connector, error) {
	var err error
	o := make(values)

	// A number of defaults are applied here, in this order:
	//
	// * Very low precedence defaults applied in every situation
	// * Environment variables
	// * Explicitly passed connection information
	o["host"] = "localhost"
	// #750: the NPS port is 5480 (doc.go and all other drivers). 5432 sent
	// the login, with the password, to whatever listens there, often PostgreSQL.
	o["port"] = "5480"
	// N.B.: Extra float digits should be set to 3, but that breaks
	// Postgres 8.4 and older, where the max is 2.
	o["extra_float_digits"] = "2"
	for k, v := range parseEnviron(os.Environ()) {
		o[k] = v
	}

	if strings.HasPrefix(dsn, "postgres://") || strings.HasPrefix(dsn, "postgresql://") {
		dsn, err = ParseURL(dsn)
		if err != nil {
			return nil, err
		}
	}

	// #750: a URL with a scheme that the driver does not know (for example
	// smartwire://u:secret@h/db?k=v) is not a key=value string. Refuse it here,
	// with an error that does not show the URL, because it holds the password.
	// Only a "://" before the first "=" marks a URL: a key=value value (for
	// example password='a://b') can hold "://" too.
	if first := strings.Fields(dsn); len(first) > 0 {
		if i := strings.Index(first[0], "://"); i > 0 && !strings.Contains(first[0][:i], "=") {
			return nil, errMissingEquals(first[0])
		}
	}
	if err := parseOpts(dsn, o); err != nil {
		return nil, err
	}
	// #226: a key or a security value that the driver does not know fails
	// here, before any network I/O, and does not give a cleartext session.
	if err := checkConnKeys(o); err != nil {
		return nil, err
	}
	if err := checkSecurityConfig(o); err != nil {
		return nil, err
	}
	// #531: port, connect_timeout and extra_float_digits fail here, with
	// the key name, before any network I/O.
	if err := checkConnValues(o); err != nil {
		return nil, err
	}
	// #257: a wrong keepalive value fails here, before any network I/O.
	if _, err := keepaliveFromOpts(o); err != nil {
		return nil, err
	}
	// #946: an unknown char_varchar_encoding fails here, before any network
	// I/O. It must never fall back to LATIN9 in silence.
	if err := checkCharVarcharEncoding(o); err != nil {
		return nil, err
	}
	// #1063: an unknown json_encoding fails here, before any network I/O.
	if err := checkJSONEncoding(o); err != nil {
		return nil, err
	}
	// #979: a wrong Kerberos key fails here, before any network I/O.
	if err := checkKerberosConfig(o); err != nil {
		return nil, err
	}
	// #979: an empty session.<name> key fails here.
	if err := checkSessionKeys(o); err != nil {
		return nil, err
	}

	// Use the "fallback" application name if necessary
	if fallback, ok := o["fallback_application_name"]; ok {
		if _, ok := o["application_name"]; !ok {
			o["application_name"] = fallback
		}
	}

	// We can't work with any client_encoding other than UTF-8 currently.
	// However, we have historically allowed the user to set it to UTF-8
	// explicitly, and there's no reason to break such programs, so allow that.
	// Note that the "options" setting could also set client_encoding, but
	// parsing its value is not worth it.  Instead, we always explicitly send
	// client_encoding as a separate run-time parameter, which should override
	// anything set in options.
	if enc, ok := o["client_encoding"]; ok && !isUTF8(enc) {
		return nil, errors.New("client_encoding must be absent or 'UTF8'")
	}
	o["client_encoding"] = "UTF8"
	// DateStyle needs a similar treatment.
	if datestyle, ok := o["datestyle"]; ok {
		if datestyle != "ISO, MDY" {
			return nil, fmt.Errorf("setting datestyle must be absent or %v; got %v", "ISO, MDY", datestyle)
		}
	} else {
		o["datestyle"] = "ISO, MDY"
	}

	// If a user is not provided by any other means, the last
	// resort is to use the current operating system provided user
	// name.
	if _, ok := o["user"]; !ok {
		u, err := userCurrent()
		if err != nil {
			return nil, err
		}
		o["user"] = u
	}

	return &Connector{opts: o, dialer: defaultDialer{}}, nil
}
