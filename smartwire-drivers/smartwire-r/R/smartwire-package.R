#' smartwire: a native driver and DBI backend for IBM Netezza (NPS)
#'
#' Two interfaces share one wire-protocol implementation:
#'
#' * The DBI backend: [Smartwire()] with [DBI::dbConnect()], [DBI::dbGetQuery()],
#'   [DBI::dbSendQuery()] and [DBI::dbFetch()] (streamed in chunks of `n` rows),
#'   [DBI::dbExecute()], [DBI::dbBind()], transactions, [DBI::dbWriteTable()] and
#'   the other table helpers. Result columns are typed.
#' * The low-level `sw_*` functions. They need base R only, so the file
#'   `R/smartwire.R` also works with `source()` where no package can be
#'   installed. Their result columns are character text, exactly as the
#'   appliance prints the values; `attr(df, "oids")` holds the type OIDs.
#'
#' @section The sw_* functions:
#' * `sw_connect(host, database, user, password = NULL, port = 5480L, security_level = 0L,
#'   local_data_dir = NULL, query_timeout = NULL, unload_overwrite = FALSE,
#'   unload_timestamp = FALSE, drain_seconds = NULL, char_varchar_encoding = "latin9",
#'   json_encoding = "auto", session = NULL, ssl_verify = NULL, ssl_root_cert = NULL,
#'   require_forward_secrecy = FALSE, kerberos = FALSE)` opens a connection. `json_encoding`
#'   ("auto", "utf8" or "latin9") sets the decode of JSON, JSONB and JSONPATH
#'   values. `session` is a named list of NPS session settings.
#' * TLS: `security_level` 2 prefers TLS and 3 requires it. `ssl_verify` is
#'   "none", "ca" or "full"; `ssl_root_cert` is a PEM file with the appliance
#'   certificate or its CA; `require_forward_secrecy = TRUE` refuses a session
#'   without forward secrecy. `sw_tls_info(con)` gives the protocol, the cipher,
#'   the lowest accepted protocol version and the certificate of the server. `kerberos = TRUE` logs in with the
#'   Kerberos ticket of the caller. TLS and Kerberos need the compiled code of
#'   the package (OpenSSL, krb5); without it the driver refuses them.
#' * `sw_session_settings()` lists the session settings that the driver knows.
#' * `sw_close(con)` closes it. A busy connection is cancelled and drained first.
#' * `sw_query(con, sql)` gives the rows of the last row set as a data frame.
#' * `sw_query_multi(con, sql)` gives one result for each statement.
#' * `sw_query_params(con, sql, params)` binds `?` placeholders as literals.
#' * `sw_execute(con, sql)` gives the affected-row count.
#' * `sw_update_count(con)` gives the count of the last call.
#' * `sw_transaction_status(con)` gives "idle", "active", "failed" or "closed".
#' * `sw_send_query(con, sql, timeout)`, `sw_fetch(res, n)`, `sw_has_completed(res)`,
#'   `sw_clear_result(res)`, `sw_cancel(res)` and `sw_column_info(res)` stream a result.
#' * `sw_notices(con)` gives the NOTICE texts of the last call (at most 100).
#' * `sw_databases()`, `sw_schemas()`, `sw_tables()`, `sw_views()`, `sw_columns()`,
#'   `sw_procedures()`, `sw_synonyms()`, `sw_sequences()` and `sw_keys()` read the
#'   catalog; `sw_ddl(con, kind, name)` gives the CREATE statement of an object.
#'
#' See the README of the driver for every rule of these functions.
#'
#' @return `sw_connect()` returns a connection object (an environment).
#'   `sw_query()` returns a data frame of character columns, or `NULL`
#'   invisibly when the SQL returns no rows. `sw_query_multi()` returns a
#'   list with one result (a list) for each statement. `sw_execute()` and
#'   `sw_update_count()` return the affected-row count. `sw_send_query()`
#'   returns a result object of class `smartwire_result`, and `sw_fetch()`
#'   the next rows as a data frame. `sw_has_completed()` returns `TRUE` or
#'   `FALSE`. `sw_transaction_status()` returns a character string.
#'   `sw_tls_info()` returns a named list, or `NULL` for an unsecured
#'   session. `sw_notices()` returns a character vector.
#'   `sw_session_settings()` returns a data frame. `sw_close()`,
#'   `sw_clear_result()` and `sw_cancel()` return `TRUE` or `FALSE`
#'   invisibly.
#'
#' @name smartwire-package
#' @aliases smartwire sw_connect sw_close sw_query sw_query_multi sw_query_params sw_execute sw_update_count sw_transaction_status sw_send_query sw_fetch sw_has_completed sw_clear_result sw_cancel sw_column_info sw_notices sw_session_settings sw_tls_info print.smartwire_result
#' @rawNamespace exportPattern("^sw_")
#' @useDynLib smartwire, .registration = TRUE, .fixes = "C_"
#' @keywords internal
"_PACKAGE"
