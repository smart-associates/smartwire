# dbi.R: the DBI backend of the smartwire package (#988).
#
# The wire protocol lives in smartwire.R (base R only, also usable with
# source()). This file maps the DBI generics onto it:
#   dbConnect(smartwire::Smartwire(), host = , dbname = , user = , password = )
#   dbGetQuery(), dbSendQuery() + dbFetch(res, n) (streamed: the driver holds
#   at most n rows), dbExecute(), dbBind(), dbBegin()/dbCommit()/dbRollback(),
#   dbWithTransaction(), dbListTables(), dbExistsTable(), dbWriteTable(),
#   dbReadTable(), dbRemoveTable(), dbQuoteIdentifier(), dbQuoteString(),
#   dbQuoteLiteral(), dbDataType(), dbGetInfo().
# Columns come back typed (integer, numeric, logical, Date, POSIXct, hms,
# blob, integer64); the sw_* functions keep their character columns.

#' @include smartwire.R
NULL

# ---- driver -------------------------------------------------------------------

#' The SmartWire DBI driver for IBM Netezza (NPS)
#'
#' `Smartwire()` gives the driver object for [DBI::dbConnect()].
#'
#' @return `Smartwire()` returns an object of class `SmartwireDriver`.
#'   `show()` prints a one-line description and returns `NULL` invisibly.
#'   `dbIsValid()` returns `TRUE`. `dbGetInfo()` returns a named list with
#'   `driver.version`, `client.version` and `max.connections`.
#'   `dbDataType()` returns the NPS type name of the R object as a character
#'   string.
#'
#' @examples
#' # These lines need no appliance.
#' drv <- Smartwire()
#' drv
#' dbDataType(drv, 1L)
#' dbDataType(drv, "text")
#'
#' # A connection needs a reachable NPS appliance and a login.
#' \dontrun{
#' library(DBI)
#' con <- dbConnect(smartwire::Smartwire(), host = "nps-host", dbname = "DEV",
#'                  user = "admin", password = "secret")
#' dbGetQuery(con, "SELECT 1 AS one")
#' dbDisconnect(con)
#' }
#' @export
#' @import methods DBI
Smartwire <- function() new("SmartwireDriver")

#' @rdname Smartwire
#' @export
setClass("SmartwireDriver", contains = "DBIDriver")

#' @rdname Smartwire
#' @param object,dbObj A SmartWire DBI object.
#' @export
setMethod("show", "SmartwireDriver", function(object) cat("<SmartwireDriver>\n"))

#' @rdname Smartwire
#' @param ... Not used.
#' @export
setMethod("dbIsValid", "SmartwireDriver", function(dbObj, ...) TRUE)

#' @rdname Smartwire
#' @export
setMethod("dbGetInfo", "SmartwireDriver", function(dbObj, ...)
  list(driver.version = .sw_pkg_version(), client.version = .SW$CLIENT_VERSION,
       max.connections = NA_integer_))

.sw_pkg_version <- function()
  tryCatch(utils::packageVersion("smartwire"), error = function(e) package_version("0.0.0"))

# ---- connection ---------------------------------------------------------------

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setClass("SmartwireConnection", contains = "DBIConnection",
         slots = c(ptr = "environment", bigint = "character", info = "list"))

#' Connect to an NPS appliance through DBI
#'
#' @param drv `Smartwire()`.
#' @param host The host name of the appliance.
#' @param dbname The database name (`database` is accepted too).
#' @param user,password The login.
#' @param port The port, 5480 by default.
#' @param bigint The R type of BIGINT columns: `"integer64"` (the default,
#'   exact, from the bit64 package), `"numeric"` (exact only below 2^53),
#'   `"integer"` (`NA` with a warning outside the 32-bit range) or
#'   `"character"`.
#' @param database Another name for `dbname`.
#' @param fold_names `TRUE` gives a column name that NPS folded to upper case
#'   (only upper-case letters, digits and `_`) in lower case, as most R code
#'   expects: `SELECT 1 AS a` gives the column `a`, not `A`. `FALSE` (the
#'   default) keeps the names that the server sends. With `TRUE`, a name in
#'   lower case only that the driver quotes (table and column names of
#'   `dbWriteTable()`, `dbQuoteIdentifier()` ...) goes to the server in upper
#'   case, so plain SQL with the same name finds the object.
#' @param ... Passed to `sw_connect()` (see [smartwire-package]): `security_level`, `local_data_dir`,
#'   `query_timeout`, `unload_overwrite`, `unload_timestamp`, `drain_seconds`,
#'   `char_varchar_encoding`, `json_encoding`, `session`, and the TLS and
#'   Kerberos options `ssl_verify`, `ssl_root_cert`, `require_forward_secrecy`
#'   and `kerberos`. With `kerberos = TRUE` no `password` is needed.
#' @return A `SmartwireConnection`.
#' @export
setMethod("dbConnect", "SmartwireDriver",
  function(drv, host = NULL, dbname = NULL, user = NULL, password = NULL,
           port = 5480L, ..., bigint = c("integer64", "integer", "numeric", "character"),
           database = NULL, fold_names = FALSE) {
    bigint <- match.arg(bigint)
    if (!is.logical(fold_names) || length(fold_names) != 1L || is.na(fold_names))
      stop("smartwire: fold_names must be TRUE or FALSE", call. = FALSE)
    db <- if (!is.null(dbname)) dbname else database
    # (#988) A Kerberos login (kerberos = TRUE) has no password.
    need <- list(list("host", host), list("dbname", db), list("user", user))
    if (!isTRUE(list(...)$kerberos)) need <- c(need, list(list("password", password)))
    for (a in need)
      if (!is.character(a[[2]]) || length(a[[2]]) != 1L || is.na(a[[2]]) || !nzchar(a[[2]]))
        stop("smartwire: dbConnect() needs ", a[[1]], " as one non-empty string", call. = FALSE)
    con <- sw_connect(host, db, user, password, port = port, ...)
    con$fold_names <- fold_names
    .sw_dbi_wrap(con, bigint, list(host = host, dbname = db, user = user,
                                   port = as.integer(port)))
  })

# A DBI connection around an sw_connect() connection. Tests wrap a fake one.
.sw_dbi_wrap <- function(con, bigint = "integer64", info = list()) {
  con$dbi_result <- NULL
  new("SmartwireConnection", ptr = con, bigint = bigint, info = info)
}

#' @rdname dbConnect-SmartwireDriver-method
#' @param conn,dbObj,object A `SmartwireConnection`.
#' @export
setMethod("dbDisconnect", "SmartwireConnection", function(conn, ...) {
  if (!dbIsValid(conn)) {
    warning("smartwire: the connection is closed already", call. = FALSE)
    return(invisible(FALSE))
  }
  r <- conn@ptr$dbi_result
  if (!is.null(r) && !identical(r$state, "cleared")) {
    warning("smartwire: dbDisconnect() closed an open result; call dbClearResult() first",
            call. = FALSE)
    .sw_dbi_clear(r)
  }
  sw_close(conn@ptr)
  invisible(TRUE)
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbIsValid", "SmartwireConnection", function(dbObj, ...)
  !isTRUE(dbObj@ptr$closed))

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("show", "SmartwireConnection", function(object) {
  i <- object@info
  cat("<SmartwireConnection>", if (length(i$dbname)) paste0(i$user, "@", i$host, ":", i$port, "/", i$dbname),
      if (!dbIsValid(object)) "(closed)", "\n")
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbGetInfo", "SmartwireConnection", function(dbObj, ...) {
  .sw_dbi_check_con(dbObj)
  p <- dbObj@ptr
  # The server version comes from the server on the first call only.
  if (is.null(p$db_version)) {
    v <- .sw_dbi_buffered(dbObj, "SELECT VERSION() AS v")
    p$db_version <- v$data[[1]][1]
  }
  i <- dbObj@info
  list(dbname = i$dbname, db.version = p$db_version, username = i$user,
       host = i$host, port = i$port, client.version = .SW$CLIENT_VERSION,
       transaction.status = sw_transaction_status(p))
})

.sw_dbi_check_con <- function(conn) {
  if (!dbIsValid(conn))
    stop(.sw_error(paste0("connection is closed",
                          if (!is.null(conn@ptr$broken)) paste0(": ", conn@ptr$broken))))
  invisible(conn)
}

# ---- data types -----------------------------------------------------------------

# (#988) The NPS type of an R vector. A character column gets NVARCHAR, so
# every Unicode character fits (VARCHAR holds LATIN9 only). The width grows
# with the data: NPS has no unbounded text type, and a row holds at most
# 64 KiB.
.sw_dbi_type <- function(obj) {
  if (is.factor(obj)) return(.sw_dbi_text_type(levels(obj)))
  if (inherits(obj, "integer64")) return("BIGINT")
  if (inherits(obj, "POSIXt")) return("TIMESTAMP")
  if (inherits(obj, "Date")) return("DATE")
  if (inherits(obj, "difftime")) return("TIME")
  if (inherits(obj, "blob") || (is.list(obj) && all(vapply(obj, function(x) is.null(x) || is.raw(x), TRUE)))) {
    n <- suppressWarnings(max(0L, vapply(obj, length, 0L)))
    return(sprintf("VARBINARY(%d)", min(64000L, max(255L, n))))
  }
  if (is.data.frame(obj)) return(vapply(obj, .sw_dbi_type, ""))
  if (is.logical(obj)) return("BOOLEAN")
  if (is.integer(obj)) return("INTEGER")
  if (is.numeric(obj)) return("DOUBLE PRECISION")
  if (is.character(obj)) return(.sw_dbi_text_type(obj))
  if (is.raw(obj)) return(sprintf("VARBINARY(%d)", min(64000L, max(255L, length(obj)))))
  stop("smartwire: no NPS type for an R object of class ", class(obj)[1], call. = FALSE)
}
.sw_dbi_text_type <- function(x) {
  n <- if (length(x)) suppressWarnings(max(0L, nchar(x, type = "chars", allowNA = TRUE),
                                           na.rm = TRUE)) else 0L
  sprintf("NVARCHAR(%d)", min(16000L, max(255L, n)))
}

#' @rdname Smartwire
#' @param obj An R object.
#' @export
setMethod("dbDataType", "SmartwireDriver", function(dbObj, obj, ...) .sw_dbi_type(obj))

#' @rdname dbConnect-SmartwireDriver-method
#' @param obj An R object.
#' @export
setMethod("dbDataType", "SmartwireConnection", function(dbObj, obj, ...) .sw_dbi_type(obj))

# ---- quoting --------------------------------------------------------------------

# (#988) One SQL literal per element. Risk class: SQL built from values. A
# string is single-quoted with each quote doubled (on NPS a backslash is a
# plain character). The quote goes in with fixed = TRUE, so no character of
# the value is read as a pattern or a back reference. R strings cannot hold
# a NUL byte. Numbers use .sw_literal(): the shortest text that reads back
# as the same double, and an error for NaN and infinity (no SQL literal).
.sw_dbi_literals <- function(x) {
  if (is.factor(x)) x <- as.character(x)
  if (inherits(x, "POSIXlt")) x <- as.POSIXct(x)
  n <- length(x)
  if (n == 0L) return(character(0))
  if (inherits(x, "blob") || (is.list(x) && !is.data.frame(x))) {
    return(vapply(x, function(v) {
      if (is.null(v) || (length(v) == 1L && !is.raw(v) && is.na(v))) "NULL"
      # A typed literal: an untyped x'..' (UNKBINARY) does not mix with NULL
      # or text in a UNION (measured on NPS 7.2 and 11.2).
      else if (is.raw(v)) paste0(.sw_literal(v), "::VARBINARY(", max(1L, length(v)), ")")
      else stop("smartwire: a list parameter must hold raw vectors or NULL", call. = FALSE)
    }, ""))
  }
  # NaN is no NULL: .sw_literal() refuses it (it has no SQL literal).
  na <- if (is.double(x) && !inherits(x, "integer64")) is.na(x) & !is.nan(x) else is.na(x)
  out <- rep("NULL", n)
  ok <- which(!na)
  if (!length(ok)) return(out)
  out[ok] <- if (inherits(x, "integer64")) {
    paste0(" ", as.character(x[ok]))
  } else if (inherits(x, "POSIXt")) {
    paste0(.sw_quote(.sw_fmt_posixct(as.POSIXct(x[ok]))), "::TIMESTAMP")
  } else if (inherits(x, "Date")) {
    paste0(.sw_quote(.sw_fmt_date(x[ok])), "::DATE")
  } else if (inherits(x, "difftime")) {
    paste0(.sw_quote(.sw_fmt_hms(x[ok])), "::TIME")
  } else if (is.logical(x)) {
    ifelse(x[ok], "true", "false")
  } else if (is.numeric(x)) {
    vapply(x[ok], .sw_literal, "")
  } else if (is.character(x)) {
    .sw_quote(x[ok])
  } else {
    stop("smartwire: no SQL literal for an R object of class ", class(x)[1], call. = FALSE)
  }
  out
}
.sw_quote <- function(s) paste0("'", gsub("'", "''", enc2utf8(s), fixed = TRUE), "'")

# Date, POSIXct and hms as the text NPS reads. A year before 1 is "BC".
.sw_fmt_date <- function(d) {
  lt <- as.POSIXlt(d, tz = "UTC")
  y <- lt$year + 1900L
  ifelse(y >= 1L, sprintf("%04d-%02d-%02d", y, lt$mon + 1L, lt$mday),
         sprintf("%04d-%02d-%02d BC", 1L - y, lt$mon + 1L, lt$mday))
}
.sw_fmt_posixct <- function(t) {
  s <- as.numeric(t)
  days <- floor(s / 86400)
  secs <- s - days * 86400
  micro <- round(secs * 1e6)
  # A rounding to the next day carries.
  carry <- micro >= 86400e6
  days[carry] <- days[carry] + 1; micro[carry] <- micro[carry] - 86400e6
  d <- .sw_fmt_date(as.Date(days, origin = "1970-01-01"))
  bc <- grepl(" BC$", d)
  base <- sub(" BC$", "", d)
  paste0(base, " ", .sw_fmt_micro(micro), ifelse(bc, " BC", ""))
}
.sw_fmt_hms <- function(x) {
  s <- as.numeric(x, units = "secs")
  if (any(s < 0 | s >= 86400))
    stop("smartwire: a TIME value must be from 00:00:00 to below 24:00:00", call. = FALSE)
  .sw_fmt_micro(round(s * 1e6))
}
.sw_fmt_micro <- function(micro) {
  sec <- micro %/% 1e6; frac <- micro - sec * 1e6
  t <- sprintf("%02d:%02d:%02d", as.integer(sec %/% 3600), as.integer((sec %% 3600) %/% 60),
               as.integer(sec %% 60))
  ifelse(frac > 0, paste0(t, ".", sub("0+$", "", sprintf("%06d", as.integer(frac)))), t)
}

#' @rdname dbConnect-SmartwireDriver-method
#' @param x The values to quote.
#' @export
setMethod("dbQuoteLiteral", "SmartwireConnection", function(conn, x, ...) {
  if (is(x, "SQL")) return(x)
  SQL(.sw_dbi_literals(x), names = names(x))
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbQuoteString", c("SmartwireConnection", "character"), function(conn, x, ...) {
  if (is(x, "SQL")) return(x)
  out <- rep("NULL", length(x))
  ok <- !is.na(x)
  out[ok] <- .sw_quote(x[ok])
  SQL(out, names = names(x))
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbQuoteString", c("SmartwireConnection", "SQL"), function(conn, x, ...) x)

# (#988) fold_names = TRUE: a name in lower case only (letters, digits, _)
# goes to the server in upper case, the form NPS gives an unquoted name.
# So dbWriteTable(con, "sales", df) makes SALES, plain SQL "select a from
# sales" finds it, and the names come back in lower case.
.sw_fold_in <- function(x, con) {
  if (!isTRUE(con$fold_names)) return(x)
  low <- !is.na(x) & grepl("^[a-z_][a-z0-9_]*$", x)
  x[low] <- toupper(x[low])
  x
}
.sw_fold_out <- function(x, con) {
  if (!isTRUE(con$fold_names)) return(x)
  up <- !is.na(x) & grepl("^[A-Z_][A-Z0-9_]*$", x)
  x[up] <- tolower(x[up])
  x
}

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbQuoteIdentifier", c("SmartwireConnection", "character"), function(conn, x, ...) {
  if (is(x, "SQL")) return(x)
  if (anyNA(x)) stop(.sw_error("an identifier cannot be NA"))
  # DBI: an empty vector gives an empty SQL vector. paste0() would give one
  # quoted empty name, and the caller would see a name that is not there.
  if (!length(x)) return(SQL(character(), names = names(x)))
  y <- .sw_fold_in(x, conn@ptr)
  SQL(paste0('"', gsub('"', '""', y, fixed = TRUE), '"'), names = names(x))
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbUnquoteIdentifier", c("SmartwireConnection", "SQL"), function(conn, x, ...) {
  ids <- callNextMethod()
  if (!isTRUE(conn@ptr$fold_names)) return(ids)
  lapply(ids, function(id) {
    n <- id@name
    n[] <- .sw_fold_out(unname(n), conn@ptr)
    do.call(Id, as.list(n))
  })
})

# ---- results --------------------------------------------------------------------

#' DBI results of the SmartWire driver
#'
#' A query result streams: `dbFetch(res, n)` reads at most `n` rows from the
#' socket, so memory stays flat for any result size. `dbClearResult()` before
#' the end reads the rest of the answer and drops it (no cancel request).
#' Only one result is open on a connection: a new `dbSendQuery()` closes the
#' old one with a warning.
#'
#' @name SmartwireResult-class
#' @param res,dbObj,object A `SmartwireResult`.
#' @param n The number of rows: -1 or `Inf` for all.
#' @param params A list of values, one element for each `?` placeholder.
#' @param ... Not used.
#' @export
setClass("SmartwireResult", contains = "DBIResult",
         slots = c(conn = "SmartwireConnection", ptr = "environment"))

#' @rdname dbConnect-SmartwireDriver-method
#' @param statement The SQL text.
#' @param params Values for the `?` placeholders (see [DBI::dbBind()]).
#' @param immediate Not used: NPS has one way to run a statement.
#' @export
setMethod("dbSendQuery", c("SmartwireConnection", "character"),
  function(conn, statement, params = NULL, ..., immediate = NULL)
    .sw_dbi_send(conn, statement, params, "query"))

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbSendStatement", c("SmartwireConnection", "character"),
  function(conn, statement, params = NULL, ..., immediate = NULL)
    .sw_dbi_send(conn, statement, params, "statement"))

.sw_dbi_send <- function(conn, statement, params, kind) {
  .sw_dbi_check_con(conn)
  if (!is.character(statement) || length(statement) != 1L || is.na(statement))
    stop(.sw_error("statement must be one character string (not NA)"))
  statement <- as.character(statement)
  .sw_dbi_close_previous(conn)
  r <- new.env(parent = emptyenv())
  r$sql <- statement; r$kind <- kind; r$state <- "pending"
  r$con <- conn@ptr; r$bigint <- conn@bigint
  r$stream <- NULL; r$buf <- NULL; r$pos <- 0L
  r$cols <- NULL; r$oids <- NULL
  r$affected <- NA_real_; r$fetched <- 0
  # (#80) The '?' outside literals, quoted names and comments.
  r$n_params <- length(.sw_placeholder_positions(strsplit(statement, "")[[1]]))
  res <- new("SmartwireResult", conn = conn, ptr = r)
  conn@ptr$dbi_result <- r
  # A failed send leaves no open result behind: the caller never gets it.
  ok <- FALSE
  on.exit(if (!ok) { r$state <- "cleared"; r$stream <- NULL
                     if (identical(conn@ptr$dbi_result, r)) conn@ptr$dbi_result <- NULL },
          add = TRUE)
  if (!is.null(params)) .sw_dbi_bind(r, params)
  else if (r$n_params == 0L) .sw_dbi_run(r, list(statement))
  ok <- TRUE
  res
}

# A second open result would read the rows of the first one: close it.
.sw_dbi_close_previous <- function(conn) {
  r <- conn@ptr$dbi_result
  if (!is.null(r) && !identical(r$state, "cleared")) {
    warning("smartwire: a new statement closed the open result of this connection",
            call. = FALSE)
    .sw_dbi_clear(r)
  }
}

# Run the statements of one bind (a list of SQL texts, one for each row of
# the parameters). A single query streams. Anything else is read whole:
# the row sets of several statements are joined, and the counts add up.
.sw_dbi_run <- function(r, texts) {
  r$stream <- NULL; r$buf <- NULL; r$pos <- 0L; r$affected <- NA_real_
  con <- r$con
  if (r$kind == "query" && length(texts) == 1L &&
      length(.sw_statement_keywords(texts[[1]])) <= 1L) {
    r$state <- "running"
    r$stream <- sw_send_query(con, texts[[1]])
    r$cols <- r$stream$cols; r$oids <- r$stream$oids
    r$state <- "open"
    if (is.null(r$cols)) {
      # No row set: the answer has ended already.
      r$affected <- max(con$update_count, 0)
      r$stream <- NULL
    }
    return(invisible())
  }
  r$state <- "running"
  total <- 0; frames <- list()
  # (#988) Statements of a multi-row bind go in batches of 500 per round
  # trip. A failed batch stops the call; .sw_batch_note says which
  # statements ran and whether they are committed.
  chunk <- if (r$kind == "statement") 500L else 1L
  for (s in split(texts, ceiling(seq_along(texts) / chunk))) {
    rs <- .sw_run(con, paste(unlist(s), collapse = ";\n"))
    if (con$update_count > 0) total <- total + con$update_count
    for (x in rs) if (!is.null(x$data)) {
      frames[[length(frames) + 1L]] <- x$data
      if (is.null(r$cols)) { r$cols <- names(x$data); r$oids <- attr(x$data, "oids") }
    }
  }
  r$affected <- total
  if (length(frames)) {
    r$buf <- do.call(rbind, lapply(frames, function(f) { attr(f, "oids") <- NULL; f }))
    names(r$buf) <- r$cols
  }
  r$state <- "open"
  invisible()
}

# A buffered run of one SQL text for the driver itself (catalog queries).
.sw_dbi_buffered <- function(conn, sql) {
  rs <- .sw_run(conn@ptr, sql)
  for (x in rev(rs)) if (!is.null(x$data)) return(x)
  list(data = data.frame())
}

.sw_dbi_clear <- function(r) {
  if (!is.null(r$stream) && identical(r$stream$state, "open")) {
    ok <- tryCatch(sw_clear_result(r$stream), error = function(e) {
      .sw_warn("the rest of the result could not be read: ", conditionMessage(e))
      FALSE
    })
  }
  r$state <- "cleared"; r$stream <- NULL; r$buf <- NULL
  if (identical(r$con$dbi_result, r)) r$con$dbi_result <- NULL
  invisible(TRUE)
}

.sw_dbi_check_res <- function(res) {
  r <- res@ptr
  if (identical(r$state, "cleared")) stop(.sw_error("the result is cleared"))
  if (identical(r$state, "pending"))
    stop(.sw_error("the statement has placeholders: call dbBind() first"))
  if (isTRUE(r$con$closed)) stop(.sw_error("connection is closed"))
  r
}

#' @rdname SmartwireResult-class
#' @export
setMethod("dbFetch", "SmartwireResult", function(res, n = -1, ...) {
  r <- .sw_dbi_check_res(res)
  # DBI: n = NA gives a number of rows that the driver picks (at least one).
  if (length(n) == 1L && is.logical(n) && is.na(n)) n <- .SW_DBI_NA_ROWS
  if (!is.numeric(n) || length(n) != 1L || is.na(n) ||
      (n < 0 && n != -1) || (is.finite(n) && n != round(n)))
    stop(.sw_error("n must be -1, Inf, NA or a whole number of rows >= 0"))
  if (is.null(r$cols)) {
    if (!isTRUE(r$zero_bind))
      warning("smartwire: the statement returns no rows; use dbExecute()", call. = FALSE)
    return(data.frame())
  }
  want <- if (n < 0 || is.infinite(n)) -1 else n
  df <- if (want == 0) {
    .sw_frame(r$cols, r$oids, list())
  } else if (!is.null(r$stream)) {
    x <- sw_fetch(r$stream, want)
    if (is.null(x)) .sw_frame(r$cols, r$oids, list()) else x
  } else {
    total <- if (is.null(r$buf)) 0L else nrow(r$buf)
    k <- if (want < 0) total - r$pos else min(want, total - r$pos)
    idx <- if (k > 0) (r$pos + 1L):(r$pos + k) else integer(0)
    r$pos <- r$pos + length(idx)
    if (is.null(r$buf)) .sw_frame(r$cols, r$oids, list()) else r$buf[idx, , drop = FALSE]
  }
  r$fetched <- r$fetched + nrow(df)
  .sw_dbi_names(.sw_dbi_typed(df, r$oids, r$bigint), r$con)
})

.SW_DBI_NA_ROWS <- 1000L

# (#988) fold_names: a name that NPS folded to upper case goes to lower case.
.sw_dbi_names <- function(df, con) {
  names(df) <- .sw_fold_out(names(df), con)
  df
}

#' @rdname SmartwireResult-class
#' @export
setMethod("dbHasCompleted", "SmartwireResult", function(res, ...) {
  r <- res@ptr
  if (identical(r$state, "cleared")) stop(.sw_error("the result is cleared"))
  if (identical(r$state, "pending")) return(FALSE)
  if (!is.null(r$stream)) return(sw_has_completed(r$stream))
  is.null(r$buf) || r$pos >= nrow(r$buf)
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbClearResult", "SmartwireResult", function(res, ...) {
  r <- res@ptr
  if (identical(r$state, "cleared")) {
    warning("smartwire: the result is cleared already", call. = FALSE)
    return(invisible(TRUE))
  }
  .sw_dbi_clear(r)
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbIsValid", "SmartwireResult", function(dbObj, ...)
  !identical(dbObj@ptr$state, "cleared") && !isTRUE(dbObj@ptr$con$closed))

#' @rdname SmartwireResult-class
#' @export
setMethod("dbGetStatement", "SmartwireResult", function(res, ...) {
  if (identical(res@ptr$state, "cleared")) stop(.sw_error("the result is cleared"))
  res@ptr$sql
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbGetRowCount", "SmartwireResult", function(res, ...) {
  if (identical(res@ptr$state, "cleared")) stop(.sw_error("the result is cleared"))
  res@ptr$fetched
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbGetRowsAffected", "SmartwireResult", function(res, ...) {
  r <- res@ptr
  if (identical(r$state, "cleared")) stop(.sw_error("the result is cleared"))
  if (identical(r$state, "pending")) return(NA_integer_)
  if (!is.null(r$cols) || is.na(r$affected)) return(0)    # a query changes no rows
  r$affected
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbColumnInfo", "SmartwireResult", function(res, ...) {
  r <- .sw_dbi_check_res(res)
  if (is.null(r$cols)) return(data.frame(name = character(0), type = character(0)))
  empty <- .sw_dbi_typed(.sw_frame(r$cols, r$oids, list()), r$oids, r$bigint)
  data.frame(name = names(.sw_dbi_names(empty, r$con)),
             type = vapply(empty, function(x) class(x)[1], ""),
             .oid = r$oids, stringsAsFactors = FALSE)
})

#' @rdname SmartwireResult-class
#' @export
setMethod("show", "SmartwireResult", function(object)
  cat("<SmartwireResult>", object@ptr$state, "\n"))

#' @rdname SmartwireResult-class
#' @export
setMethod("dbGetInfo", "SmartwireResult", function(dbObj, ...) {
  r <- dbObj@ptr
  list(statement = r$sql, row.count = r$fetched,
       rows.affected = if (is.na(r$affected)) 0 else r$affected,
       has.completed = if (identical(r$state, "cleared")) TRUE else dbHasCompleted(dbObj))
})

#' @rdname SmartwireResult-class
#' @export
setMethod("dbBind", "SmartwireResult", function(res, params, ...) {
  r <- res@ptr
  if (identical(r$state, "cleared")) stop(.sw_error("the result is cleared"))
  .sw_dbi_bind(r, params)
  invisible(res)
})

# (#988) Bind and run. NPS has no server-side bind on its simple-query
# channel, so each row of the parameters becomes one SQL text with literals
# (.sw_dbi_literals, the risk class "SQL built from values"). The '?'
# positions come from the same scanner as sw_query_params() (#80): a '?' in
# a literal, a quoted name or a comment is no placeholder.
.sw_dbi_bind <- function(r, params) {
  if (r$n_params == 0L)
    stop(.sw_error("the statement has no placeholders: there is nothing to bind"))
  if (is.null(params) || !(is.list(params) || is.atomic(params)))
    stop(.sw_error("params must be a list or a vector of values"))
  # A vector gives one value for each placeholder (DBI).
  # Keep the names of the vector: the '?' placeholders are positional, and
  # the names check below must see a named vector and refuse it.
  if (!is.list(params)) {
    nm <- names(params)
    params <- lapply(seq_along(params), function(i) unname(params[i]))
    names(params) <- nm
  }
  params <- as.list(params)
  if (any(vapply(params, is.factor, TRUE)))
    warning("smartwire: a factor parameter is bound as character", call. = FALSE)
  if (length(params) != r$n_params)
    stop(.sw_error(sprintf("the statement has %d placeholder(s), but %d parameter(s) were given",
                           r$n_params, length(params))))
  if (!is.null(names(params)) && any(nzchar(names(params))))
    stop(.sw_error("the placeholders are positional ('?'): give the parameters without names"))
  lens <- vapply(params, length, 0L)
  if (length(unique(lens)) > 1L)
    stop(.sw_error("all parameters must have the same length"))
  # A previous bind of this result: drop its rows first.
  if (!is.null(r$stream) && identical(r$stream$state, "open")) sw_clear_result(r$stream)
  n <- if (length(lens)) lens[1] else 1L
  lits <- lapply(params, .sw_dbi_literals)
  chars <- strsplit(r$sql, "")[[1]]
  pos <- .sw_placeholder_positions(chars)
  texts <- lapply(seq_len(n), function(i) {
    ch <- chars
    for (k in seq_along(pos)) ch[pos[k]] <- lits[[k]][i]
    paste(ch, collapse = "")
  })
  r$fetched <- 0
  r$zero_bind <- !length(texts)
  if (!length(texts)) {
    # Zero rows of parameters: nothing runs, the result is empty.
    r$state <- "open"; r$affected <- 0; r$stream <- NULL; r$buf <- NULL
    return(invisible())
  }
  .sw_dbi_run(r, texts)
}

# ---- typed columns ----------------------------------------------------------------

# (#988) The R type of each column, from the type OID that NPS sends in the
# row descriptor. The sw_* functions keep character columns; DBI gives typed
# ones. A value that does not convert is an error, never a silent NA.
.sw_dbi_typed <- function(df, oids, bigint = "integer64") {
  attr(df, "oids") <- NULL
  for (i in seq_along(df)) df[[i]] <- .sw_dbi_col(df[[i]], oids[i], bigint, names(df)[i])
  rownames(df) <- NULL
  df
}

.sw_dbi_col <- function(x, oid, bigint, name = "") {
  conv <- function(v, f) {
    out <- suppressWarnings(f(v))
    bad <- !is.na(v) & is.na(out)
    if (any(bad))
      stop(.sw_error(sprintf("column %s: the value '%s' does not convert to %s",
                             name, substr(v[which(bad)[1]], 1L, 40L), class(out)[1]),
                     sqlstate = "22018"))
    out
  }
  switch(as.character(oid),
    "16" = conv(x, function(v) { o <- rep(NA, length(v)); o[v %in% c("true", "t")] <- TRUE
                                 o[v %in% c("false", "f")] <- FALSE; o }),
    "21" = , "23" = , "2500" = conv(x, as.integer),
    "20" = switch(bigint,
                  integer64 = conv(x, bit64::as.integer64),
                  numeric = conv(x, as.numeric),
                  integer = {
                    v <- as.numeric(x)
                    big <- !is.na(v) & abs(v) > .Machine$integer.max
                    if (any(big)) warning("smartwire: column ", name,
                                          ": a BIGINT value is outside the integer range; it is NA",
                                          call. = FALSE)
                    v[big] <- NA
                    as.integer(v)
                  },
                  x),
    "700" = , "701" = , "1700" = conv(x, as.numeric),
    "1082" = conv(x, .sw_as_date),
    "1114" = , "1184" = conv(x, .sw_as_posixct),
    "1083" = conv(x, .sw_as_hms),
    "17" = , "2568" = , "2569" = .sw_as_blob(x),
    x)
}

# "YYYY-MM-DD[ BC]" -> Date.
.sw_as_date <- function(x) {
  out <- as.Date(rep(NA_real_, length(x)), origin = "1970-01-01")
  ok <- !is.na(x)
  if (!any(ok)) return(out)
  v <- x[ok]
  bc <- grepl(" BC$", v)
  out[ok][!bc] <- as.Date(v[!bc], format = "%Y-%m-%d")
  if (any(bc)) {
    m <- regmatches(v[bc], regexec("^([0-9]+)-([0-9]+)-([0-9]+)", v[bc]))
    days <- vapply(m, function(p) if (length(p) == 4L)
      .date2j(1 - as.numeric(p[2]), as.numeric(p[3]), as.numeric(p[4])) - .date2j(1970, 1, 1)
      else NA_real_, 0)
    out[ok][bc] <- as.Date(days, origin = "1970-01-01")
  }
  out
}

# "YYYY-MM-DD HH:MM:SS[.ffffff][ BC]" -> POSIXct in UTC (NPS TIMESTAMP has
# no time zone; the driver reads and writes it as UTC).
.sw_as_posixct <- function(x) {
  out <- rep(NA_real_, length(x))
  ok <- !is.na(x)
  if (any(ok)) {
    v <- x[ok]
    bc <- grepl(" BC$", v)
    d <- .sw_as_date(sub(" .*$", "", v))
    d[bc] <- .sw_as_date(paste0(sub(" .*$", "", v[bc]), " BC"))
    tm <- sub("^[^ ]+ ([^ ]+).*$", "\\1", v)
    out[ok] <- as.numeric(d) * 86400 + as.numeric(.sw_as_hms(tm))
  }
  as.POSIXct(out, origin = "1970-01-01", tz = "UTC")
}

# "HH:MM:SS[.ffffff]" -> hms (a difftime in seconds).
.sw_as_hms <- function(x) {
  secs <- rep(NA_real_, length(x))
  ok <- !is.na(x)
  m <- regmatches(x[ok], regexec("^([0-9]+):([0-9]+):([0-9]+(\\.[0-9]*)?)$", x[ok]))
  secs[ok] <- vapply(m, function(p) if (length(p) >= 4L)
    as.numeric(p[2]) * 3600 + as.numeric(p[3]) * 60 + as.numeric(p[4]) else NA_real_, 0)
  hms::hms(seconds = secs)
}

# Lower-case hex text (the sw_* form of binary) -> blob.
.sw_as_blob <- function(x) {
  blob::as_blob(lapply(x, function(h) {
    if (is.na(h)) return(NULL)
    if (!nzchar(h)) return(raw(0))
    as.raw(strtoi(substring(h, seq(1L, nchar(h), 2L), seq(2L, nchar(h), 2L)), 16L))
  }))
}

# ---- transactions ---------------------------------------------------------------

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbBegin", "SmartwireConnection", function(conn, ...) {
  .sw_dbi_check_con(conn)
  if (!identical(sw_transaction_status(conn@ptr), "idle"))
    stop(.sw_error("a transaction is open already; NPS has no nested transactions",
                   sqlstate = "25001"))
  .sw_run(conn@ptr, "BEGIN")
  invisible(TRUE)
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbCommit", "SmartwireConnection", function(conn, ...) {
  .sw_dbi_check_con(conn)
  if (identical(sw_transaction_status(conn@ptr), "idle"))
    stop(.sw_error("no transaction is open (call dbBegin() first)", sqlstate = "25000"))
  # (#237) A COMMIT of a failed transaction becomes a ROLLBACK and an error
  # with SQLSTATE 40000: nothing may read as committed.
  .sw_run(conn@ptr, "COMMIT")
  invisible(TRUE)
})

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbRollback", "SmartwireConnection", function(conn, ...) {
  .sw_dbi_check_con(conn)
  if (identical(sw_transaction_status(conn@ptr), "idle"))
    stop(.sw_error("no transaction is open (call dbBegin() first)", sqlstate = "25000"))
  .sw_run(conn@ptr, "ROLLBACK")
  invisible(TRUE)
})

# ---- tables ---------------------------------------------------------------------

# (#943, #988, #1018) The catalog queries of every driver are data: the
# file catalog-queries.json, a byte copy of the master in
# smartwire-drivers/. R/catalog.R reads it (versions, placeholders, quoting,
# empty_means); the DBI methods below use that reader.

# The SQL of one catalog query, with its parameters as literals. The
# readers always give the server version; version = NULL takes the first
# active row in rule_order, for the offline test of the SQL text only.
.sw_catalog_sql <- function(key, args = list(), version = NULL) {
  doc <- .sw_cat_doc()
  row <- if (is.null(version)) {
    rows <- Filter(function(r) identical(r$key, key) && isTRUE(r$is_active), doc$queries)
    if (!length(rows)) stop(.sw_cat_error(paste0("no active catalog query '", key, "'")))
    rows[[order(vapply(rows, function(r) as.numeric(r$rule_order), 0))[1]]]
  } else .sw_cat_query_row(doc, key, version)
  .sw_cat_build(row, args)
}

# A LIKE pattern that matches the text exactly (the like_escape of the file).
.sw_like_exact <- function(s) sw_like_escape(s)

.sw_current_schema <- function(conn) {
  p <- conn@ptr
  if (is.null(p$current_schema)) {
    d <- .sw_dbi_buffered(conn, "SELECT CURRENT_SCHEMA AS s")$data
    # (#1018) No row or a NULL must not become the schema NA: the catalog
    # read would then look in no schema and say "no tables".
    if (nrow(d) != 1L || !ncol(d) || is.na(d[[1]][1]))
      stop(.sw_error("the server did not give the current schema"))
    p$current_schema <- d[[1]][1]
  }
  p$current_schema
}

# Table and view names of the current schema (or of one schema).
# (#1018) The full reader of R/catalog.R: the row for the server version,
# the columns checked against the file, and a failed read is an error,
# never "no tables".
.sw_list_relations <- function(conn, name = NULL, schema = NULL) {
  sch <- if (is.null(schema)) .sw_current_schema(conn) else .sw_fold_in(schema, conn@ptr)
  pat <- if (is.null(name)) "%" else .sw_like_exact(.sw_fold_in(name, conn@ptr))
  t <- sw_catalog_query(conn@ptr, "tables", schema_pattern = .sw_like_exact(sch), table_pattern = pat)
  v <- sw_catalog_query(conn@ptr, "views", schema_pattern = .sw_like_exact(sch), view_pattern = pat)
  c(t$tablename, v$viewname)
}

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbListTables", "SmartwireConnection", function(conn, ...) {
  .sw_dbi_check_con(conn)
  .sw_fold_out(.sw_list_relations(conn), conn@ptr)
})

# The schema and table of a table name: a plain string is one identifier
# (DBI rule), an SQL or Id object may name a schema too.
.sw_table_parts <- function(conn, name) {
  if (is(name, "Id")) {
    n <- name@name
    nm <- names(n)
    # DBI >= 1.2 allows an Id with unnamed parts: the last is the table.
    if (is.null(nm) || !"table" %in% nm)
      return(list(schema = if (length(n) >= 2L) unname(n[[length(n) - 1L]]) else NULL,
                  table = unname(n[[length(n)]])))
    return(list(schema = if ("schema" %in% nm) unname(n[["schema"]]) else NULL,
                table = unname(n[["table"]])))
  }
  if (is(name, "SQL")) return(.sw_table_parts(conn, dbUnquoteIdentifier(conn, name)[[1]]))
  if (!is.character(name) || length(name) != 1L || is.na(name))
    stop(.sw_error("the table name must be one string, an Id or SQL"))
  list(schema = NULL, table = name)
}

#' @rdname dbConnect-SmartwireDriver-method
#' @param name A table name: a string (one identifier), [DBI::Id()] or [DBI::SQL()].
#' @export
setMethod("dbExistsTable", c("SmartwireConnection", "character"), function(conn, name, ...) {
  .sw_dbi_check_con(conn)
  p <- .sw_table_parts(conn, name)
  length(.sw_list_relations(conn, p$table, p$schema)) > 0L
})

#' @rdname dbConnect-SmartwireDriver-method
#' @param temporary For `dbRemoveTable()`: not used (NPS drops a temporary
#'   table with DROP TABLE). For `dbWriteTable()`: create a TEMP table.
#' @param fail_if_missing If `FALSE`, a missing table is no error.
#' @export
setMethod("dbRemoveTable", c("SmartwireConnection", "character"),
  function(conn, name, ..., temporary = FALSE, fail_if_missing = TRUE) {
    .sw_dbi_check_con(conn)
    if (!isTRUE(fail_if_missing) && !dbExistsTable(conn, name)) return(invisible(TRUE))
    .sw_run(conn@ptr, paste("DROP TABLE", .sw_qname(conn, name)))
    invisible(TRUE)
  })

.sw_qname <- function(conn, name) {
  if (is(name, "SQL")) return(as.character(name))
  as.character(dbQuoteIdentifier(conn, name))
}

#' @rdname dbConnect-SmartwireDriver-method
#' @param value A data frame.
#' @param row.names See [DBI::sqlRownamesToColumn()].
#' @param overwrite Drop and create the table first.
#' @param append Append to an existing table.
#' @param field.types A named character vector of NPS types for some columns.
#' @export
setMethod("dbWriteTable", c("SmartwireConnection", "character", "data.frame"),
  function(conn, name, value, ..., row.names = FALSE, overwrite = FALSE, append = FALSE,
           field.types = NULL, temporary = FALSE) {
    .sw_dbi_check_con(conn)
    # Check every argument before the first SQL: a refused call must not
    # leave a created table behind.
    if (length(name) != 1L || is.na(name))
      stop(.sw_error("name must be one table name"))
    if (!is.logical(overwrite) || length(overwrite) != 1L || is.na(overwrite) ||
        !is.logical(append) || length(append) != 1L || is.na(append) ||
        !is.logical(temporary) || length(temporary) != 1L || is.na(temporary))
      stop(.sw_error("overwrite, append and temporary must each be TRUE or FALSE"))
    if (overwrite && append) stop(.sw_error("overwrite and append cannot both be TRUE"))
    if (!(is.null(row.names) || (is.logical(row.names) && length(row.names) == 1L) ||
          (is.character(row.names) && length(row.names) == 1L && !is.na(row.names))))
      stop(.sw_error("row.names must be NULL, TRUE, FALSE, NA or one column name"))
    if (!is.null(field.types) && (!is.character(field.types) || is.null(names(field.types))))
      stop(.sw_error("field.types must be a named character vector"))
    # A duplicate name would let the last type win in silence.
    if (anyDuplicated(names(field.types)))
      stop(.sw_error("field.types names a column more than once"))
    if (append && !is.null(field.types))
      stop(.sw_error("field.types cannot be used with append = TRUE"))
    value <- sqlRownamesToColumn(value, row.names)
    if (!is.null(field.types) && !all(names(field.types) %in% names(value)))
      stop(.sw_error("field.types names a column that the data frame does not have"))
    exists <- dbExistsTable(conn, name)
    if (exists && !overwrite && !append)
      stop(.sw_error(paste0("table ", .sw_qname(conn, name),
                            " exists already; use overwrite = TRUE or append = TRUE")))
    # (#988) One transaction for the whole write, so a failure leaves the
    # table as it was. Inside a caller's transaction, the caller commits.
    own <- identical(sw_transaction_status(conn@ptr), "idle")
    if (own) dbBegin(conn)
    ok <- FALSE
    on.exit(if (!ok && own && !isTRUE(conn@ptr$closed) &&
                !identical(sw_transaction_status(conn@ptr), "idle"))
              tryCatch(dbRollback(conn), error = function(e)
                .sw_warn("the ROLLBACK after a failed dbWriteTable() failed: ", conditionMessage(e))),
            add = TRUE)
    if (exists && overwrite) dbRemoveTable(conn, name)
    if (!exists || overwrite) {
      types <- vapply(value, .sw_dbi_type, "")
      if (!is.null(field.types)) types[names(field.types)] <- field.types
      .sw_dbi_create(conn, name, types, temporary)
    }
    if (nrow(value)) .sw_dbi_append(conn, name, value)
    if (own) dbCommit(conn)
    ok <- TRUE
    invisible(TRUE)
  })

.sw_dbi_create <- function(conn, name, types, temporary = FALSE) {
  cols <- paste(dbQuoteIdentifier(conn, names(types)), types, collapse = ",\n  ")
  .sw_run(conn@ptr, paste0("CREATE ", if (temporary) "TEMP ", "TABLE ", .sw_qname(conn, name),
                           " (\n  ", cols, "\n)"))
}

#' @rdname dbConnect-SmartwireDriver-method
#' @param fields Column types: a named character vector, or a data frame.
#' @export
setMethod("dbCreateTable", "SmartwireConnection",
  function(conn, name, fields, ..., row.names = NULL, temporary = FALSE) {
    .sw_dbi_check_con(conn)
    if (!is.null(row.names)) stop(.sw_error("row.names must be NULL for dbCreateTable()"))
    if (!is.logical(temporary) || length(temporary) != 1L || is.na(temporary))
      stop(.sw_error("temporary must be TRUE or FALSE"))
    types <- if (is.data.frame(fields)) vapply(fields, .sw_dbi_type, "") else fields
    if (!is.character(types) || is.null(names(types)))
      stop(.sw_error("fields must be a data frame or a named character vector"))
    .sw_dbi_create(conn, name, types, temporary)
    invisible(TRUE)
  })

#' @rdname dbConnect-SmartwireDriver-method
#' @export
setMethod("dbAppendTable", "SmartwireConnection", function(conn, name, value, ..., row.names = NULL) {
  .sw_dbi_check_con(conn)
  if (!is.null(row.names)) stop(.sw_error("row.names must be NULL for dbAppendTable()"))
  if (!is.data.frame(value)) stop(.sw_error("value must be a data frame"))
  # DBI: an append writes a factor as character, with a warning.
  if (any(vapply(value, is.factor, TRUE)))
    warning("smartwire: a factor column is written as character", call. = FALSE)
  own <- identical(sw_transaction_status(conn@ptr), "idle") && nrow(value) > 500L
  if (own) dbBegin(conn)
  ok <- FALSE
  on.exit(if (!ok && own && !isTRUE(conn@ptr$closed) &&
              !identical(sw_transaction_status(conn@ptr), "idle"))
            tryCatch(dbRollback(conn), error = function(e)
              .sw_warn("the ROLLBACK after a failed dbAppendTable() failed: ", conditionMessage(e))),
          add = TRUE)
  n <- .sw_dbi_append(conn, name, value)
  if (own) dbCommit(conn)
  ok <- TRUE
  n
})

# INSERT statements with literals, 500 per round trip. The count is read
# back from the server tags, never assumed.
.sw_dbi_append <- function(conn, name, value) {
  if (!nrow(value)) return(0)
  cols <- paste(dbQuoteIdentifier(conn, names(value)), collapse = ", ")
  lits <- lapply(value, .sw_dbi_literals)
  rows <- do.call(paste, c(lits, sep = ", "))
  head <- paste0("INSERT INTO ", .sw_qname(conn, name), " (", cols, ") VALUES (")
  total <- 0
  for (s in split(rows, ceiling(seq_along(rows) / 500L))) {
    .sw_run(conn@ptr, paste0(head, s, ")", collapse = ";\n"))
    total <- total + max(conn@ptr$update_count, 0)
  }
  if (total != nrow(value))
    stop(.sw_error(sprintf("the server inserted %.0f row(s) of %d", total, nrow(value))))
  total
}
