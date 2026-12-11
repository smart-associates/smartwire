/*
Package smartwire is a pure Go language driver for the database/sql package to work with IBM PDA (aka Netezza)

In most cases clients will use the database/sql package instead of
using this package directly. For example:

	import (
		"database/sql"

		_ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
	)

	func main() {
		connStr := "user=nz dbname=db1 sslmode=verify-full "
		db, err := sql.Open("smartwire", connStr)
		if err != nil {
			log.Fatal(err)
		}

		age := 21
		rows, err := db.Query("SELECT name FROM users WHERE age = ?", age)
		…
	}

# Logging

smartwire defines a simple logger interface. Set logLevel to control logging verbosity and logPath to specify log file path.
By default logging will be enabled with logLevel=Info and current directory as logPath.

You can configure logLevel and logPath (i.e. log file directory) as per your requirement.

There is one more configuration parameter with logger "additionalLogFile". This parameter can be used to set additional logger file.
additionalLogFile can be used to enable writing logs to stdout, this can be achieved by simply setting
"additionalLogFile=stdout"

Valid values for 'logLevel' are : "OFF" , "DEBUG", "INFO" and "FATAL".
logLevel=OFF can be used to turn off logging. It will turn of both internal and additionalLogFile logs.

These logger configuration parameters should be mentinoed in connection string.

The log is process-wide. A connection string with no logLevel does not change
it. The first connection string with a logLevel sets it, and a later connection
string with a different logLevel, logPath or additionalLogFile gets an error.

# SecurityLevel

The level of security (SSL/TLS) that the driver uses for the connection to the data store.

onlyUnSecured: The driver does not use SSL.
preferredUnSecured: If the server provides a choice, the driver does not use SSL.
preferredSecured: If the server provides a choice, the driver uses SSL.
onlySecured: The driver does not connect unless an SSL connection is available.

Similarly, Netezza server has above securityLevel.

Cases which would fail:
Client tries to connect with 'Only secured' or 'Preferred secured' mode while server is 'Only Unsecured' mode.
Client tries to connect with 'Only secured' or 'Preferred secured' mode while server is 'Preferred Unsecured' mode.
Client tries to connect with 'Only Unsecured' or 'Preferred Unsecured' mode while server is 'Only Secured' mode.
Client tries to connect with 'Only Unsecured' or 'Preferred Unsecured' mode while server is 'Preferred Secured' mode.

Below are the securityLevel you can pass in connection string :

	0: Preferred Unsecured session
	1: Only Unsecured session
	2: Preferred Secured session
	3: Only Secured session

# Connection String

Use Open to create a database handle with connection parameters:

	db, err := sql.Open("smartwire", "<connection string>")

The Go Netezza Driver supports the following connection syntaxes (or data source name formats):

	"host=localhost user=admin dbname=db1 port=5480 password=password sslmode=require sslrootcert=C:/Users/root31.crt securityLevel=3 logLevel=Info logPath=./ additionalLogFile=stdout"

In this case, application is running from NPS server itself so using 'localhost'.
Golang driver should connect on port 5480(postgres port). The user is admin,
password is password, database is db1, sslmode is require, and the location of the root
certificate file is C:/Users/root31.crt with securityLevel as 'Only Secured session'

# Connection Parameters

When establishing a connection using smartwire you are expected to
supply a connection string containing zero or more parameters.
Below are subset of the connection parameters supported by smartwire.

The following special connection parameters are supported:

  - dbname - The name of the database to connect to
  - user - The user to sign in as
  - password - The user's password
  - host - The host to connect to. Values that start with / are for unix
    domain sockets. (default is localhost)
  - port - The port to bind to. (default is 5480)
  - sslmode - Whether to demand TLS. With no sslmode, securityLevel
    alone decides (default 0, prefer unsecured: usually cleartext).
    require, verify-ca and verify-full demand TLS: securityLevel 0 then
    asks for level 2, and a server that declines TLS gives an error
    before any login data is sent.
  - sslcert - Cert file location. The file must contain PEM encoded data.
  - sslkey - Key file location. The file must contain PEM encoded data.
  - sslrootcert - The location of the root certificate file. The file
    must contain PEM encoded data.
  - logLevel - Log Level[Info/Debug/Fatal/Off]
  - logPath - Path to write log files
  - additionalLogFile - Additional log file can be mentioned here or stdout
    (additionalLogPath is an alias)
  - securityLevel - 0, 1, 2 or 3 (see SecurityLevel above; default 0)
  - require_forward_secrecy - true refuses a TLS 1.2 session with the RSA
    key exchange (no forward secrecy) before any authentication data is
    sent. The default (false) connects and writes one WARNING line to
    SecurityWarnings (stderr by default; SetOutput(io.Discard) silences
    it). true also demands TLS: securityLevel 0 (the default) then asks
    for TLS like level 2, and a server that declines TLS, or
    securityLevel=1, gives an error before any login data is sent.

Valid values for sslmode are:

  - disable - No TLS request from sslmode (an error with securityLevel 2
    or 3, require_forward_secrecy=true or sslrootcert)
  - require - Always TLS (skip verification)
  - verify-ca - Always TLS (verify that the certificate presented by the
    server was signed by a trusted CA)
  - verify-full - Always TLS (verify the CA and the host name)

An unknown key (key names are case sensitive), an sslmode or a
securityLevel that is not in these lists, sslmode require, verify-ca
or verify-full with securityLevel=1, and an sslrootcert file that does
not exist give an error before the driver connects.

The driver also reads PGSSLMODE from the environment. The libpq values
prefer and allow are refused: unset PGSSLMODE, set it to require or
disable, or set sslmode in the connection string (it wins).

Quote a password that contains a space: password='with space'.

Use single quotes for values that contain whitespace:

	"user=nz password='with spaces'"

A backslash will escape the next character in values:

	"user=space\ man password='it\'s valid'"

Note that the connection parameter client_encoding (which sets the
text encoding for the connection) may be set but must be "UTF8",
matching with the same rules as Postgres. It is an error to provide
any other value.

# Queries

database/sql does not dictate any specific format for parameter markers
in query strings, but smartwire uses the Netezza-specific parameter markers i.e. '?',
as shown below.

	rows, err := db.Query(`SELECT name FROM users WHERE favorite_fruit = ?
		OR age = ? `, "orange", 64)

First parameter marker in the query would be replaced by first arguement,
second parameter marker in the query would be replaced by second arguement
and so on.

smartwire supports the RowsAffected() method of the Result type in database/sql.

	var row int
	result, err := db.Exec(`INSERT INTO users(name, favorite_fruit, age)
		VALUES('beatrice', 'starfruit', 93) )
	if err == nil {
		row, _ := result.RowsAffected()
	}

For additional instructions on querying see the documentation for the database/sql package.
smartwire also supports transaction queries as specified in database/sql package https://github.com/golang/go/wiki/SQLInterface.

Transactions are started by calling Begin.

	tx, err := conn.Begin()
	if err != nil {
		return err
	}
	// Rollback is safe to call even if the tx is already closed, so if
	// the tx commits successfully, this is a no-op
	defer tx.Rollback()

	_, err = tx.Exec("insert into foo(id) values (1)")
	if err != nil {
		return err
	}

	err = tx.Commit()
	if err != nil {
		return err
	}

# Supported Data Types

This package returns the following Go types for values from the Netezza backend:

  - integer types byteint, smallint, integer and bigint are all returned as int64
  - floating-point types real and double precision are both returned as float64
  - character types char, varchar, nchar and nvarchar are returned as string
  - date, time, timetz and timestamp are returned as time.Time. A time has the
    date 0000-01-01. A timetz keeps its zone offset. A date or timestamp before
    year 1 follows the astronomical year (1 BC is year 0).
  - interval is returned as string, in the text form of the server
  - numeric is returned as string, so that no precision is lost
  - varbinary is returned as []byte
  - the boolean type is returned as bool
  - geometry (st_geometry) is returned as string from a table column and as
    []byte from an expression

A NULL is returned as nil.

# External table

You can unload data from an IBM Netezza database table on a Netezza host system to a remote client.
This unload does not remove rows from the database but instead stores the unloaded data in a flat file
(external table) that is suitable for loading back into a Netezza database.
Below query would create a file 'et1.txt' on remote system from Netezza table t2 with data delimeted by '|'.

	result, err := db.Exec("create external table et1 'C:\\et1.txt' using (remotesource 'golang' delim '|') as select * from t2;")
	if err != nil {
		fmt.Println("Error in creating external table", err)
	} else {
		fmt.Println("External Table created successfully")
	}

See https://www.ibm.com/support/knowledgecenter/en/SSULQD_7.2.1/com.ibm.nz.load.doc/t_load_unloading_data_remote_client_sys.html
for more information about external table
*/
package smartwire
