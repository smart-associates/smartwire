# ---- catalog API and DDL reconstruction (#1018) --------------------------------
#
# Every catalog query and every DDL rule is DATA: the file
# catalog-queries.json, a byte copy of smartwire-drivers/catalog-queries.json
# (#943). This file holds no catalog SQL and no DDL text. A change of a query
# or of a DDL clause is a change of the JSON file, not of this code. The
# reference reader is packaging/catalog_queries.py; this reader gives the same
# SQL text and the same DDL text for the same rows.
#
# The rules of the parameter contract of the file:
# * (section 5.1) A named function reads a name as SQL reads it: a plain name
#   folds to the identifier case of the server (the section identifier_folds
#   of the file), a name in double quotes keeps its case. The generic
#   sw_catalog_query() does not fold: it takes a name as NPS stores it.
# * A pattern is a LIKE pattern. sw_like_escape() makes a pattern that
#   matches one name exactly. NULL means "every name".
# * A value goes into the SQL text through the safe literal function of the
#   driver (.sw_literal: single quotes doubled). An identifier is checked and
#   quoted here (double quotes doubled).
# * A failed read raises an error of class smartwire_error. It never gives an
#   empty data frame. An exact lookup that finds no row raises an error of
#   class smartwire_not_found where the file says empty_means "not_found".
#
# This file needs base R only, so it also works with source() next to
# R/smartwire.R.

#' Catalog API and DDL reconstruction
#'
#' Functions that list the objects of an NPS database and that give the
#' `CREATE` text of an object. Every query and every DDL rule comes from the
#' file `catalog-queries.json` of the package. Each function takes an
#' `sw_connect()` connection or a DBI `SmartwireConnection`.
#'
#' @section Functions:
#' * `sw_databases(con, pattern = NULL)`
#' * `sw_schemas(con, pattern = NULL, database = NULL, include_system = FALSE,
#'   all_databases = FALSE)`
#' * `sw_tables(con, pattern = NULL, schema_pattern = NULL, database = NULL,
#'   objtype_pattern = NULL, include_system = FALSE, all_databases = FALSE)`
#' * `sw_views(con, pattern = NULL, schema_pattern = NULL, database = NULL,
#'   include_system = FALSE, all_databases = FALSE)`
#' * `sw_columns(con, relation, schema = NULL, database = NULL)`
#' * `sw_procedures(con, pattern = NULL, schema_pattern = NULL, database = NULL)`
#' * `sw_synonyms(con, pattern = NULL, schema_pattern = NULL, database = NULL,
#'   all_databases = FALSE)`
#' * `sw_sequences(con, pattern = NULL, schema_pattern = NULL, database = NULL,
#'   include_system = FALSE, all_databases = FALSE)`
#' * `sw_keys(con, relation, schema = NULL, database = NULL)`: a named list of
#'   data frames `primary_key`, `unique_keys`, `foreign_keys` and
#'   `referencing_keys`.
#' * `sw_ddl(con, kind, name, schema = NULL, database = NULL, ...)`: the DDL
#'   text of a `"table"`, `"view"`, `"procedure"` (give `arguments =`, for
#'   example `"(INTEGER, CHARACTER VARYING(20))"`), `"synonym"` or
#'   `"sequence"`. `sw_ddl_statements()` gives the statements one by one.
#' * `sw_catalog_query(con, key, ..., all_databases = FALSE)`: any query of
#'   the file by its key, with its named parameters.
#' * `sw_like_escape(name)`: a LIKE pattern that matches the name only.
#' * `sw_nps_version(con)`: the server version as an integer vector.
#'
#' A pattern is a LIKE pattern; `NULL` matches every name. A name is the name
#' as NPS stores it (an unquoted name is upper case). `schema = NULL` is the
#' current schema; `database = NULL` is the current database.
#' `all_databases = TRUE` reads every database. Each list function gives a
#' data frame with the columns that the file names, as character text (`NA`
#' is NULL). A failed read raises an error of class `smartwire_error`, never
#' an empty data frame. No such object raises an error of class
#' `smartwire_not_found`.
#'
#' @return The list functions return a data frame. `sw_keys()` returns a
#'   named list of data frames. `sw_ddl()` returns one character string, and
#'   `sw_ddl_statements()` a character vector. `sw_catalog_query()` returns a
#'   data frame. `sw_like_escape()` returns a character string.
#'   `sw_nps_version()` returns an integer vector.
#'
#' @name smartwire-catalog
#' @aliases sw_databases sw_schemas sw_tables sw_views sw_columns sw_procedures sw_synonyms sw_sequences sw_keys sw_ddl sw_ddl_statements sw_catalog_query sw_like_escape sw_nps_version
#' @keywords internal
NULL

.SW_CAT_FILE <- "catalog-queries.json"
# The layout version of the file that this reader knows.
.SW_CAT_FILE_VERSION <- 1
.SW_CAT_PARAM_KINDS <- c("value", "like", "int", "identifier")
.SW_CAT_FALSE_TEXTS <- c("", "f", "false", "0", "no")

# (#1018) The folder of this file when it runs through source(): then the
# reader takes inst/catalog-queries.json next to R/, and not the copy of an
# older installed package. NULL in an installed package.
.SW_CAT_HERE <- local({
  here <- NULL
  for (fr in rev(sys.frames())) {
    f <- get0("ofile", envir = fr, inherits = FALSE)
    if (is.character(f) && length(f) == 1L && !is.na(f) && grepl("catalog\\.R$", f)) {
      here <- dirname(normalizePath(f, mustWork = FALSE))
      break
    }
  }
  here
})

# A catalog error: class smartwire_error, so that one handler catches every
# error of the driver.
.sw_cat_error <- function(message, not_found = FALSE) {
  e <- .sw_error(paste0("smartwire catalog: ", message))
  class(e) <- c(if (not_found) "smartwire_not_found", "smartwire_catalog_error", class(e))
  e
}
.sw_cat_stop <- function(...) stop(.sw_cat_error(paste0(...)))

# ---- the file -------------------------------------------------------------------

.sw_cat_path <- function() {
  opt <- getOption("smartwire.catalog_file")
  if (!is.null(opt)) {
    # (#1018) A bad option must not fall back to another file in silence.
    if (!is.character(opt) || length(opt) != 1L || is.na(opt) || !nzchar(opt))
      .sw_cat_stop("the option smartwire.catalog_file must be one file path")
    return(opt)
  }
  if (!is.null(.SW_CAT_HERE)) {
    p <- file.path(dirname(.SW_CAT_HERE), "inst", .SW_CAT_FILE)
    if (file.exists(p)) return(p)
  }
  p <- system.file(.SW_CAT_FILE, package = "smartwire")
  if (nzchar(p)) return(p)
  .sw_cat_stop(.SW_CAT_FILE, " not found: install the package, or source R/catalog.R ",
               "from the driver folder, or set options(smartwire.catalog_file = ...)")
}

# The parsed file. It loads once for each path and file state. A missing,
# broken or newer file is an error: never an empty catalog (#1018).
.sw_cat_doc <- function() {
  path <- .sw_cat_path()
  info <- file.info(path)
  if (is.na(info$size) || isTRUE(info$isdir))
    .sw_cat_stop("cannot read ", path, ": no such file")
  stamp <- paste(normalizePath(path, mustWork = FALSE), info$size, as.numeric(info$mtime))
  if (!is.null(.SW$cat_doc) && identical(.SW$cat_doc_stamp, stamp)) return(.SW$cat_doc)
  bytes <- readBin(path, "raw", info$size)
  txt <- rawToChar(bytes)
  Encoding(txt) <- "UTF-8"
  # (#1018) The JSON reader of the driver stops with a plain error; give it
  # the class and the file name of a catalog error.
  doc <- tryCatch(.sw_json(txt), error = function(e)
    .sw_cat_stop("cannot parse ", path, ": ", conditionMessage(e)))
  .sw_cat_check_doc(doc, path)
  .SW$cat_doc <- doc
  .SW$cat_doc_stamp <- stamp
  doc
}

# The structure that this reader relies on. The full validation is the
# packaging gate; this check makes a damaged or newer file an error at load
# time, and not a wrong answer in the middle of a call.
.sw_cat_check_doc <- function(doc, path) {
  bad <- function(...) .sw_cat_stop(path, ": ", ...)
  is_text <- function(x) is.character(x) && length(x) == 1L && !is.na(x)
  is_num <- function(x) is.numeric(x) && length(x) == 1L && !is.na(x)
  if (!is.list(doc) || is.null(names(doc))) bad("the file must hold a JSON object")
  # (#1018) A newer layout can mean other rules: refuse it, never guess.
  if (!identical(doc$version, .SW_CAT_FILE_VERSION))
    bad("file version ", format(doc$version), " is not supported (this reader reads version ",
        .SW_CAT_FILE_VERSION, ")")
  pc <- doc$parameter_contract
  if (!is.list(pc) || !identical(pc$identifier_case, "stored") || !is_text(pc$like_escape) ||
      nchar(pc$like_escape) != 1L)
    bad("parameter_contract needs identifier_case 'stored' and a like_escape of one character")
  if (!is.list(doc$queries) || !length(doc$queries)) bad("'queries' must be a non-empty list")
  for (i in seq_along(doc$queries)) {
    r <- doc$queries[[i]]
    where <- paste0("queries[", i - 1L, "] ", if (is_text(r$key)) r$key else "")
    if (!is.list(r) || !is_text(r$key) || !is_num(r$rule_order) || !is.logical(r$is_active) ||
        length(r$is_active) != 1L || is.na(r$is_active) || !is_text(r$sql) ||
        !is_text(r$empty_means) || !(r$empty_means %in% c("not_found", "empty")))
      bad(where, " needs key, rule_order, is_active, sql and empty_means")
    cols <- r$columns
    if (!is.list(cols) || !length(cols) || !all(vapply(cols, function(c) is_text(c) && nzchar(c), TRUE)))
      bad(where, ": 'columns' must be a list of names")
    # (#1018) A view name goes into the SQL text as it is: only _v_ names.
    for (v in list(r$view, r$xdb_view))
      if (!is.null(v) && !(is_text(v) && grepl("^_v_[a-z0-9_]+$", v)))
        bad(where, ": 'view' and 'xdb_view' must be _v_ view names")
    if (!is.list(r$params)) bad(where, ": 'params' must be a list")
    for (p in r$params)
      if (!is.list(p) || !is_text(p$name) || !nzchar(p$name) || !is_text(p$kind) ||
          !(p$kind %in% .SW_CAT_PARAM_KINDS))
        bad(where, ": each param needs a name and a kind in ", paste(.SW_CAT_PARAM_KINDS, collapse = ", "))
    for (b in list(r$min_nps, r$max_nps))
      if (!is.null(b) && !(is_text(b) && grepl("^[0-9]+(\\.[0-9]+)*$", b)))
        bad(where, ": min_nps and max_nps must be null or a version such as '7.2'")
  }
  d <- doc$ddl
  if (!is.list(d) || !is.list(d$objects) || !is_text(d$statement_terminator) ||
      !nzchar(d$statement_terminator))
    bad("'ddl' needs objects and statement_terminator")
  for (i in seq_along(d$objects)) {
    o <- d$objects[[i]]
    where <- paste0("ddl.objects[", i - 1L, "]")
    if (!is.list(o) || !is_text(o$object) || !is_num(o$rule_order) || !is.logical(o$is_active) ||
        length(o$is_active) != 1L || is.na(o$is_active) || !is.list(o$sources) ||
        !length(o$sources) || !is_text(o$object_source) || !(o$object_source %in% names(o$sources)) ||
        !is.list(o$clause_order) || !is.list(o$clauses) || !is.list(o$params))
      bad(where, " is not a complete DDL object row")
    for (cn in o$clause_order) {
      cl <- o$clauses[[cn]]
      if (!is.list(cl) || !is_text(cl$template))
        bad(where, " ", o$object, ": clause '", cn, "' needs a template")
      if (!is.null(cl$source) && !(cl$source %in% names(o$sources)))
        bad(where, " ", o$object, ": clause '", cn, "' names an unknown source")
    }
    for (b in list(o$min_nps, o$max_nps))
      if (!is.null(b) && !(is_text(b) && grepl("^[0-9]+(\\.[0-9]+)*$", b)))
        bad(where, ": min_nps and max_nps must be null or a version such as '7.2'")
  }
  invisible(doc)
}

# ---- versions -------------------------------------------------------------------

# "Release 7.2.1.11-P2 [Build 7]" or "11.2" -> c(7L, 2L, 1L, 11L).
.sw_cat_parse_version <- function(text) {
  if (!is.character(text) || length(text) != 1L || is.na(text))
    .sw_cat_stop("no NPS version in ", paste(deparse(text), collapse = " "))
  at <- regexpr("Release", text, fixed = TRUE)
  tail <- if (at > 0L) substring(text, at + 7L) else text
  m <- regmatches(tail, regexpr("[0-9]+(\\.[0-9]+)*", tail))
  v <- if (length(m)) suppressWarnings(as.integer(strsplit(m, ".", fixed = TRUE)[[1]])) else integer(0)
  if (!length(v) || anyNA(v)) .sw_cat_stop("no NPS version in '", text, "'")
  v
}

# Compare two versions as tuples: -1, 0 or 1. A shorter prefix is smaller.
.sw_cat_cmp <- function(a, b) {
  for (i in seq_len(min(length(a), length(b))))
    if (a[i] != b[i]) return(if (a[i] < b[i]) -1L else 1L)
  sign(length(a) - length(b))
}

# A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
.sw_cat_in_range <- function(row, version) {
  if (!is.null(row$min_nps)) {
    b <- .sw_cat_parse_version(row$min_nps)
    if (.sw_cat_cmp(version[seq_len(min(length(version), length(b)))], b) < 0L) return(FALSE)
  }
  if (!is.null(row$max_nps)) {
    b <- .sw_cat_parse_version(row$max_nps)
    if (.sw_cat_cmp(version[seq_len(min(length(version), length(b)))], b) > 0L) return(FALSE)
  }
  TRUE
}

# The first active row in rule_order whose version range holds the server
# version. No such row is an error, never a guess (#1018).
.sw_cat_pick <- function(rows, version, what) {
  if (length(rows)) {
    ord <- order(vapply(rows, function(r) as.numeric(r$rule_order), 0))
    for (r in rows[ord]) if (isTRUE(r$is_active) && .sw_cat_in_range(r, version)) return(r)
  }
  .sw_cat_stop("no active row for ", what, " on NPS ", paste(version, collapse = "."))
}

.sw_cat_query_row <- function(doc, key, version)
  .sw_cat_pick(Filter(function(r) identical(r$key, key), doc$queries), version,
               paste0("the catalog query '", key, "'"))

.sw_cat_ddl_object <- function(doc, kind, version)
  .sw_cat_pick(Filter(function(o) identical(o$object, kind), doc$ddl$objects), version,
               paste0("the DDL object '", kind, "'"))

# The connection environment of an sw_connect() or a DBI connection.
.sw_cat_con <- function(con) {
  if (isS4(con)) con <- con@ptr
  # (#1018) Any other object would fail later with an unclear R error.
  if (!is.environment(con))
    .sw_cat_stop("con must be an sw_connect() connection or a DBI SmartwireConnection")
  con
}

# The NPS version of the connection, read once with the 'nps_version' query
# of the file and kept on the connection. dbGetInfo() keeps the same text.
sw_nps_version <- function(con) {
  con <- .sw_cat_con(con)
  if (!is.null(con$nps_version)) return(con$nps_version)
  txt <- con$db_version
  if (is.null(txt)) {
    doc <- .sw_cat_doc()
    rows <- Filter(function(r) identical(r$key, "nps_version") && isTRUE(r$is_active), doc$queries)
    if (!length(rows)) .sw_cat_stop("the catalog file has no active 'nps_version' query")
    # The version query cannot depend on the version: the first active row.
    row <- rows[[order(vapply(rows, function(r) as.numeric(r$rule_order), 0))[1]]]
    df <- .sw_cat_run(con, row, list())
    # (#1018) No row or two rows must not give a guessed version.
    if (nrow(df) != 1L) .sw_cat_stop("the server gave ", nrow(df), " version rows, not 1")
    txt <- df[[1]][1]
  }
  v <- .sw_cat_parse_version(txt)
  con$db_version <- txt
  con$nps_version <- v
  v
}

# ---- names (section 5.1) ---------------------------------------------------------

.sw_cat_folds <- function(doc) {
  spec <- doc$identifier_folds
  if (!is.list(spec) || !is.list(spec$rows) || !is.character(spec$query) ||
      length(spec$query) != 1L)
    .sw_cat_stop("the catalog file has no identifier_folds section")
  spec
}

# The first active row of identifier_folds$rows (rule_order) for the
# identifier_case of the server. An unknown case is an error, never a guess.
.sw_cat_fold_row <- function(doc, case) {
  rows <- Filter(function(r) isTRUE(r$is_active) && identical(r$identifier_case, case),
                 .sw_cat_folds(doc)$rows)
  if (!is.character(case) || length(case) != 1L || !length(rows))
    .sw_cat_stop("no active identifier_folds row for identifier_case ",
                 if (is.character(case) && length(case) == 1L) paste0("'", case, "'") else "(none)")
  row <- rows[[order(vapply(rows, function(r) as.numeric(r$rule_order), 0))[1]]]
  if (!(identical(row$fold, "upper") || identical(row$fold, "lower")))
    .sw_cat_stop("identifier_folds row '", case, "' has the unknown fold '", format(row$fold), "'")
  row
}

# One character at a time, as NPS folds: a character with no single-character
# form stays (icx_straße is stored as ICX_STRAßE).
.sw_cat_fold_text <- function(text, fold) {
  f <- if (identical(fold, "upper")) toupper else tolower
  ch <- strsplit(enc2utf8(text), "", fixed = TRUE)[[1]]
  out <- vapply(ch, function(c) { r <- f(c); if (nchar(r) == 1L) r else c }, "", USE.NAMES = FALSE)
  paste(out, collapse = "")
}

.SW_CAT_BLANKS <- "^[ \t\r\n\f\v]+|[ \t\r\n\f\v]+$"

# A plain name folds; a name in double quotes keeps its case (the quotes go,
# "" is one quote). A name that starts with a quote must end with one.
.sw_cat_fold_name <- function(doc, case, text) {
  if (!is.character(text) || length(text) != 1L || is.na(text))
    .sw_cat_stop("a name must be one text (not NA), not ",
                 if (is.character(text)) paste("length", length(text)) else class(text)[1])
  text <- gsub(.SW_CAT_BLANKS, "", text)
  if (startsWith(text, '"')) {
    n <- nchar(text)
    body <- if (n >= 2L && endsWith(text, '"')) substr(text, 2L, n - 1L) else NULL
    if (is.null(body) || grepl('"', gsub('""', "", body, fixed = TRUE), fixed = TRUE))
      .sw_cat_stop("the quoted name ", text, " is not complete: a quote inside must be doubled")
    return(gsub('""', '"', body, fixed = TRUE))
  }
  .sw_cat_fold_text(text, .sw_cat_fold_row(doc, case)$fold)
}

# The identifier_case of the server, read once for each connection.
.sw_cat_identifier_case <- function(con) {
  con <- .sw_cat_con(con)
  if (!is.null(con$identifier_case)) return(con$identifier_case)
  doc <- .sw_cat_doc()
  spec <- .sw_cat_folds(doc)
  df <- .sw_cat_fetch(con, doc, spec$query, sw_nps_version(con), list())
  if (nrow(df) != 1L)
    .sw_cat_stop("the server gave ", nrow(df), " identifier_case rows, not 1")
  value <- df$identifier_case[1]
  .sw_cat_fold_row(doc, value)      # an unknown case is an error now
  con$identifier_case <- value
  value
}

# The parameters of a named function with each name and LIKE pattern read by
# .sw_cat_fold_name(). A NULL, a number, an object type and the arguments of
# a procedure stay as they are; a wrong type is refused later with the rest.
.sw_cat_fold_params <- function(con, params) {
  doc <- .sw_cat_doc()
  spec <- .sw_cat_folds(doc)
  names_ok <- c(unlist(spec$name_params), unlist(spec$pattern_params))
  case <- NULL
  for (k in names(params)) {
    v <- params[[k]]
    if (!(k %in% names_ok) || is.null(v)) next
    if (is.character(v) && length(v) == 1L && !is.na(v) &&
        !startsWith(gsub(.SW_CAT_BLANKS, "", v), '"') && is.null(case))
      case <- .sw_cat_identifier_case(con)      # only for a plain name
    params[[k]] <- if (is.character(v) && length(v) == 1L && !is.na(v))
      .sw_cat_fold_name(doc, case, v) else v
  }
  params
}

# ---- SQL building -----------------------------------------------------------------

# A quoted identifier: "..." with each " doubled. NPS refuses a double quote
# in a name, but the quote is doubled all the same, so that no name can end
# the quoted text.
.sw_cat_ident <- function(x, what = "an identifier") {
  # (#1018) Only one text: a number, a vector or a raw value must not reach
  # the SQL text as an identifier.
  if (!is.character(x) || length(x) != 1L || is.na(x))
    .sw_cat_stop(what, " must be one text (not NA), not ",
                 if (is.character(x)) paste("length", length(x)) else class(x)[1])
  # (#1018) An empty name must not mean "the current database".
  if (!nzchar(x)) .sw_cat_stop(what, " must not be empty")
  # An R string cannot hold a NUL character: the parser refuses "a\0b" and
  # rawToChar() refuses a zero byte. So no NUL check is needed here.
  paste0('"', gsub('"', '""', x, fixed = TRUE), '"')
}

# A LIKE pattern that matches the name and nothing else: the like_escape of
# the file before each '_', '%' and escape character.
sw_like_escape <- function(name) {
  # (#1018) NA has no pattern: "NA" would match the name NA.
  if (!is.character(name) || anyNA(name))
    .sw_cat_stop("sw_like_escape() needs text with no NA")
  esc <- .sw_cat_doc()$parameter_contract$like_escape
  # Character by character: a regex replacement would read '\' in the text.
  vapply(name, function(s) {
    ch <- strsplit(s, "", fixed = TRUE)[[1]]
    hit <- ch %in% c("_", "%", esc)
    ch[hit] <- paste0(esc, ch[hit])
    paste(ch, collapse = "")
  }, "", USE.NAMES = FALSE)
}

# One parameter value, checked by its kind. A wrong type is an error here:
# the driver must not send a number where the catalog holds a name.
.sw_cat_value <- function(key, p, v) {
  where <- paste0("query '", key, "': the parameter '", p$name, "'")
  if (identical(p$kind, "int")) {
    # (#1018) A whole number only: a text or a fraction must not reach the
    # SQL text as a number.
    if (is.logical(v) || !is.numeric(v) || length(v) != 1L || !is.finite(v) ||
        v != round(v) || abs(v) >= 2^53)
      .sw_cat_stop(where, " must be one whole number")
    return(v)
  }
  # (#1018) One text only: a vector would put several values or none in
  # the SQL text, and a number is not a name.
  if (!is.character(v) || length(v) != 1L)
    .sw_cat_stop(where, " must be one text, not ",
                 if (is.character(v)) paste("length", length(v)) else class(v)[1])
  v
}

# The int as SQL text. A negative number gets a leading space, so that a '-'
# before it in a template can never make a '--' comment.
.sw_cat_int_sql <- function(v) {
  s <- formatC(v, format = "f", digits = 0, big.mark = "")
  if (v < 0) paste0(" ", s) else s
}

# The SQL text of one query row: {FROM}, {FROM:_v_x} and {IDENT:x} become
# quoted identifiers, each :name becomes a literal. ONE pass over the
# template: text that one placeholder puts in is never scanned again, so a
# value with ":schema" or "{IDENT:x}" in it stays inside its quotes. Quoted
# text and '::' casts of the template stay as they are.
#
# A parameter that is absent, NULL or NA takes its default. A required
# parameter with no value is an error, never a NULL: "schema LIKE NULL"
# gives no row, which reads as "no tables".
.sw_cat_build <- function(row, params = list(), xdb = FALSE) {
  key <- row$key
  # (#1018) A parameter without a name cannot be matched to the row.
  if (length(params) && (is.null(names(params)) || any(!nzchar(names(params))) ||
                         anyDuplicated(names(params))))
    .sw_cat_stop("query '", key, "': each parameter needs one unique name")
  defs <- row$params
  names(defs) <- vapply(defs, function(p) p$name, "")
  unknown <- setdiff(names(params), names(defs))
  # (#1018) A misspelt name must not fall back to the default in silence.
  if (length(unknown))
    .sw_cat_stop("query '", key, "' has no parameter ", paste(sort(unknown), collapse = ", "),
                 " (it has: ", paste(names(defs), collapse = ", "), ")")
  values <- list()
  for (nm in names(defs)) {
    p <- defs[[nm]]
    v <- params[[nm]]
    if (!is.null(v) && length(v) == 1L && is.atomic(v) && is.na(v)) v <- NULL
    if (is.null(v)) v <- p$default
    if (!is.null(v)) v <- .sw_cat_value(key, p, v)
    # (#1018) A required parameter with no value is an error, never a NULL.
    if (is.null(v) && isTRUE(p$required))
      .sw_cat_stop("query '", key, "' needs the parameter '", nm, "'")
    values[nm] <- list(v)
  }
  sql <- row$sql
  ch <- strsplit(sql, "", fixed = TRUE)[[1]]
  n <- length(ch)
  out <- character(0)
  i <- 1L
  start <- 1L                       # the first character not yet copied
  emit <- function(upto, text) {
    if (upto >= start) out <<- c(out, paste(ch[start:upto], collapse = ""))
    out <<- c(out, text)
  }
  rest <- function(from) if (from <= n) paste(ch[from:n], collapse = "") else ""
  while (i <= n) {
    c1 <- ch[i]
    if (c1 == "'" || c1 == '"') {                 # quoted text of the template
      j <- i + 1L
      while (j <= n) {
        if (ch[j] == c1) {
          if (j + 1L <= n && ch[j + 1L] == c1) { j <- j + 2L; next }
          break
        }
        j <- j + 1L
      }
      i <- j + 1L
      next
    }
    if (c1 == ":") {
      if (i + 1L <= n && ch[i + 1L] == ":") { i <- i + 2L; next }   # a cast
      m <- regmatches(rest(i + 1L), regexpr("^[A-Za-z_][A-Za-z0-9_]*", rest(i + 1L)))
      if (length(m)) {
        p <- defs[[m]]
        # (#1018) Only a value parameter of the row may become a literal; an
        # identifier goes in through {IDENT:...} only.
        if (is.null(p) || identical(p$kind, "identifier"))
          .sw_cat_stop("query '", key, "' uses :", m, ", which is not a value parameter of the row")
        v <- values[[m]]
        # (#1018) "x = NULL" is never true: no row would read as "no object".
        if (is.null(v)) .sw_cat_stop("query '", key, "' needs the parameter '", m, "'")
        lit <- if (identical(p$kind, "int")) .sw_cat_int_sql(v) else .sw_literal(v)
        emit(i - 1L, lit)
        i <- i + 1L + nchar(m)
        start <- i
        next
      }
    }
    if (c1 == "{") {
      r <- rest(i)
      m <- regmatches(r, regexpr("^\\{(FROM(:_v_[a-z0-9_]+)?|IDENT:[a-z_][a-z0-9_]*)\\}", r))
      if (length(m)) {
        if (startsWith(m, "{FROM")) {
          view <- if (nchar(m) > 6L) substr(m, 7L, nchar(m) - 1L)
                  else if (xdb) row$xdb_view else row$view
          # (#1018) No view: never SQL with an empty FROM.
          if (is.null(view)) .sw_cat_stop("query '", key, "' uses {FROM} but has no view")
          db <- values[["database"]]
          text <- if (!is.null(db) && !xdb) paste0(.sw_cat_ident(db, "the database"), "..", view) else view
        } else {
          nm <- substr(m, 8L, nchar(m) - 1L)
          # (#1018) Only an identifier parameter may go into the SQL text as
          # a name.
          if (is.null(defs[[nm]]) || !identical(defs[[nm]]$kind, "identifier"))
            .sw_cat_stop("query '", key, "': {IDENT:", nm, "} is not an identifier parameter")
          # (#1018) No name: never an empty or NULL identifier.
          if (is.null(values[[nm]])) .sw_cat_stop("query '", key, "' needs the identifier '", nm, "'")
          text <- .sw_cat_ident(values[[nm]], paste0("the identifier '", nm, "'"))
        }
        emit(i - 1L, text)
        i <- i + nchar(m)
        start <- i
        next
      }
    }
    i <- i + 1L
  }
  if (start <= n) out <- c(out, paste(ch[start:n], collapse = ""))
  paste(out, collapse = "")
}

# ---- reading ------------------------------------------------------------------------

# Run one query row and give its rows. Every failure of the statement
# propagates: a failed read is never an empty data frame.
.sw_cat_run <- function(con, row, params, xdb = FALSE) {
  sql <- .sw_cat_build(row, params, xdb)
  rs <- .sw_run(con, sql)
  sets <- Filter(function(r) !is.null(r$data), rs)
  # (#1018) A statement with no row set must not read as "no rows".
  if (length(sets) != 1L)
    .sw_cat_stop("query '", row$key, "' gave ", length(sets), " row sets, not 1")
  df <- sets[[1]]$data
  want <- unlist(row$columns)
  # (#1018) A view of another NPS version with other columns must not put a
  # value under a wrong name.
  if (!identical(tolower(names(df)), tolower(want)))
    .sw_cat_stop("query '", row$key, "': the server gave the columns ",
                 paste(names(df), collapse = ", "), ", and the catalog file names ",
                 paste(want, collapse = ", "))
  names(df) <- want
  rownames(df) <- NULL
  df
}

.sw_cat_describe <- function(params) {
  keep <- Filter(Negate(is.null), params)
  if (!length(keep)) return("")
  paste0(" (", paste(names(keep), vapply(keep, function(v) paste(format(v), collapse = ","), ""),
                     sep = "=", collapse = ", "), ")")
}

# One query by its key, with empty_means applied.
.sw_cat_fetch <- function(con, doc, key, version, params, xdb = FALSE) {
  row <- .sw_cat_query_row(doc, key, version)
  df <- .sw_cat_run(con, row, params, xdb)
  # (#1018) No row of an exact lookup means no such object: an error, never
  # an empty answer.
  if (!nrow(df) && identical(row$empty_means, "not_found"))
    stop(.sw_cat_error(paste0("query '", key, "' found no row: no such object",
                              .sw_cat_describe(params)), not_found = TRUE))
  df
}

# A list query for every database. It reads the xdb_view of the row (one
# query). NPS refuses that view to a user without the right ("Permission
# denied"); then the reader reads the view of each database. A database that
# refuses the read fails the whole call: a part of the answer is never the
# answer.
.sw_cat_all_databases <- function(con, doc, key, version, params) {
  row <- .sw_cat_query_row(doc, key, version)
  # (#1018) A query with no _xdb view has no "all databases" form.
  if (is.null(row$xdb_view)) .sw_cat_stop("query '", key, "' has no cross-database view")
  # (#1018) Each database read sets the database itself: a database argument
  # would be ignored in silence.
  if (!is.null(params[["database"]]))
    .sw_cat_stop("query '", key, "' for all databases takes no database parameter")
  xerr <- NULL
  # (#1018) In an open transaction a refused statement fails the
  # transaction. So the reader does not try the _xdb view there, and reads
  # each database at once.
  if (!isTRUE(con$in_tx)) {
    got <- tryCatch(list(rows = .sw_cat_fetch(con, doc, key, version, params, xdb = TRUE)),
                    smartwire_error = function(e) list(error = e))
    if (!is.null(got$rows)) return(got$rows)
    # (#1018) Only the refusal of the right falls back; every other error
    # (a broken connection, a wrong column) is the answer.
    if (!grepl("permission denied", tolower(conditionMessage(got$error)), fixed = TRUE))
      stop(got$error)
    xerr <- got$error
  }
  dbs <- .sw_cat_fetch(con, doc, "databases", version, list())
  parts <- lapply(dbs$database, function(d) {
    p <- params
    p[["database"]] <- d
    tryCatch(.sw_cat_fetch(con, doc, key, version, p), smartwire_error = function(e) {
      e$message <- paste0(conditionMessage(e), " (database \"", d, "\"",
                          if (!is.null(xerr)) paste0("; the cross-database view: ", conditionMessage(xerr)),
                          ")")
      stop(e)
    })
  })
  if (!length(parts)) {
    # No database at all: the rows of the current database (none) keep the
    # columns of the file.
    return(.sw_cat_fetch(con, doc, key, version, params)[0, , drop = FALSE])
  }
  out <- do.call(rbind, parts)
  rownames(out) <- NULL
  out
}

.sw_cat_flag <- function(x, what) {
  # (#1018) NA or a text must not switch a mode on or off in silence.
  if (!is.logical(x) || length(x) != 1L || is.na(x)) .sw_cat_stop(what, " must be TRUE or FALSE")
  x
}

# Run the catalog query `key` of the file with its named parameters. This is
# the generic entry point: a query row that a later file adds works with no
# new code.
sw_catalog_query <- function(con, key, ..., all_databases = FALSE) {
  con <- .sw_cat_con(con)
  if (!is.character(key) || length(key) != 1L || is.na(key))
    .sw_cat_stop("key must be one query key of the file")
  all_databases <- .sw_cat_flag(all_databases, "all_databases")
  doc <- .sw_cat_doc()
  version <- sw_nps_version(con)
  params <- list(...)
  if (all_databases) .sw_cat_all_databases(con, doc, key, version, params)
  else .sw_cat_fetch(con, doc, key, version, params)
}

# min_objid / min_schemaid 0 lists the system objects too.
.sw_cat_system <- function(params, name, include_system) {
  if (.sw_cat_flag(include_system, "include_system")) params[[name]] <- 0
  params
}

# A named function: each name and LIKE pattern is read by section 5.1 first.
.sw_cat_list <- function(con, key, params, all_databases)
  do.call(sw_catalog_query, c(list(con, key), .sw_cat_fold_params(con, params),
                              list(all_databases = all_databases)))

sw_databases <- function(con, pattern = NULL)
  .sw_cat_list(con, "databases", list(database_pattern = pattern), FALSE)

sw_schemas <- function(con, pattern = NULL, database = NULL, include_system = FALSE,
                       all_databases = FALSE)
  .sw_cat_list(con, "schemas", .sw_cat_system(
    list(database = database, schema_pattern = pattern), "min_schemaid", include_system),
    all_databases)

sw_tables <- function(con, pattern = NULL, schema_pattern = NULL, database = NULL,
                      objtype_pattern = NULL, include_system = FALSE, all_databases = FALSE)
  .sw_cat_list(con, "tables", .sw_cat_system(
    list(database = database, schema_pattern = schema_pattern, table_pattern = pattern,
         objtype_pattern = objtype_pattern), "min_objid", include_system), all_databases)

sw_views <- function(con, pattern = NULL, schema_pattern = NULL, database = NULL,
                     include_system = FALSE, all_databases = FALSE)
  .sw_cat_list(con, "views", .sw_cat_system(
    list(database = database, schema_pattern = schema_pattern, view_pattern = pattern),
    "min_objid", include_system), all_databases)

sw_procedures <- function(con, pattern = NULL, schema_pattern = NULL, database = NULL)
  .sw_cat_list(con, "procedures", list(database = database, schema_pattern = schema_pattern,
                                       procedure_pattern = pattern), FALSE)

sw_synonyms <- function(con, pattern = NULL, schema_pattern = NULL, database = NULL,
                        all_databases = FALSE)
  .sw_cat_list(con, "synonyms", list(database = database, schema_pattern = schema_pattern,
                                     synonym_pattern = pattern), all_databases)

sw_sequences <- function(con, pattern = NULL, schema_pattern = NULL, database = NULL,
                         include_system = FALSE, all_databases = FALSE)
  .sw_cat_list(con, "sequences", .sw_cat_system(
    list(database = database, schema_pattern = schema_pattern, sequence_pattern = pattern),
    "min_objid", include_system), all_databases)

# The current database and schema of the session: the default of a NULL
# database or schema in an exact lookup. Read on each call, because SET
# SCHEMA can change the schema. This is session state, not a catalog query.
.sw_cat_session <- function(con) {
  df <- sw_query(con, "SELECT CURRENT_CATALOG AS database, CURRENT_SCHEMA AS schema")
  # (#1018) No row or a NULL name must not become an empty or wrong name.
  if (!is.data.frame(df) || nrow(df) != 1L || ncol(df) != 2L || anyNA(df[1, ]))
    .sw_cat_stop("the server did not give the current database and schema")
  list(database = df[[1]][1], schema = df[[2]][1])
}

.sw_cat_schema <- function(con, schema) if (is.null(schema)) .sw_cat_session(con)$schema else schema

sw_columns <- function(con, relation, schema = NULL, database = NULL) {
  con <- .sw_cat_con(con)
  p <- .sw_cat_fold_params(con, list(database = database, schema = schema, relation = relation))
  sw_catalog_query(con, "columns", database = p$database, schema = .sw_cat_schema(con, p$schema),
                   relation = p$relation)
}

.SW_CAT_KEY_QUERIES <- c("primary_key", "unique_keys", "foreign_keys", "referencing_keys")

# The keys of one table: a named list with one data frame for each key
# query, one row for each key column. The table must exist.
sw_keys <- function(con, relation, schema = NULL, database = NULL) {
  con <- .sw_cat_con(con)
  doc <- .sw_cat_doc()
  version <- sw_nps_version(con)
  p <- .sw_cat_fold_params(con, list(database = database, schema = schema, relation = relation))
  params <- list(database = p$database, schema = .sw_cat_schema(con, p$schema),
                 relation = p$relation)
  # (#1018) The key queries give no row for a table with no key AND for a
  # table that does not exist. The 'table' query tells the two apart, so
  # "no keys" never hides a wrong name.
  .sw_cat_fetch(con, doc, "table", version, params)
  out <- lapply(.SW_CAT_KEY_QUERIES, function(k) .sw_cat_fetch(con, doc, k, version, params))
  names(out) <- .SW_CAT_KEY_QUERIES
  out
}

# ---- DDL ------------------------------------------------------------------------------

# 'if': a BOOLEAN test. NULL is false.
.sw_cat_is_true <- function(v) {
  if (is.null(v) || length(v) != 1L || is.na(v)) return(FALSE)
  if (is.logical(v)) return(v)
  if (is.numeric(v)) return(v != 0)
  !(tolower(trimws(as.character(v))) %in% .SW_CAT_FALSE_TEXTS)
}

# 'if_set': a value is there. DEFAULT 0 is set although 0 is not true.
.sw_cat_is_set <- function(v)
  !is.null(v) && length(v) == 1L && !is.na(v) && nzchar(as.character(v))

.sw_cat_passes <- function(spec, get) {
  f <- spec[["if"]]
  if (!is.null(f) && nzchar(f) && !.sw_cat_is_true(get(f))) return(FALSE)
  f <- spec[["if_set"]]
  if (!is.null(f) && nzchar(f) && !.sw_cat_is_set(get(f))) return(FALSE)
  TRUE
}

# Fill a DDL template: {field} the raw text, {field:ident} a quoted
# identifier, {field:literal} a string literal. The text is put together
# from the pieces: no regex replacement reads '\' or '$' in a value.
.sw_cat_format <- function(template, get) {
  m <- gregexpr("\\{[a-z_][a-z0-9_]*(:(ident|literal))?\\}", template)
  hits <- regmatches(template, m)[[1]]
  if (!length(hits)) return(template)
  between <- regmatches(template, m, invert = TRUE)[[1]]
  vals <- vapply(hits, function(h) {
    inner <- substr(h, 2L, nchar(h) - 1L)
    parts <- strsplit(inner, ":", fixed = TRUE)[[1]]
    v <- get(parts[1])
    mode <- if (length(parts) > 1L) parts[2] else ""
    if (nzchar(mode)) {
      # (#1018) A NULL name or comment must not become "" or 'NA' in DDL.
      if (is.null(v) || length(v) != 1L || is.na(v))
        .sw_cat_stop("the DDL field '", parts[1], "' is NULL")
      if (mode == "ident") return(.sw_cat_ident(as.character(v), paste0("the DDL field '", parts[1], "'")))
      return(.sw_literal(as.character(v)))
    }
    if (is.null(v) || length(v) != 1L || is.na(v)) "" else as.character(v)
  }, "", USE.NAMES = FALSE)
  out <- character(0)
  for (k in seq_along(vals)) out <- c(out, between[k], vals[k])
  paste(c(out, between[length(between)]), collapse = "")
}

.sw_cat_lookup <- function(clause, row, obj_row, params, extra) {
  parts <- clause$parts
  get <- function(name) {
    if (name %in% names(extra)) return(extra[[name]])
    if (!is.null(parts) && name %in% names(parts)) {
      p <- parts[[name]]
      tpl <- if (.sw_cat_passes(p, get)) p$then else if (is.null(p[["else"]])) "" else p[["else"]]
      return(.sw_cat_format(tpl, get))
    }
    for (src in list(row, obj_row, params))
      if (!is.null(src) && name %in% names(src)) return(src[[name]])
    .sw_cat_stop("the DDL field '", name, "' is not in the row, the object row or the parameters")
  }
  get
}

.sw_cat_rows <- function(df) {
  lapply(seq_len(nrow(df)), function(i) {
    r <- lapply(df, function(col) col[[i]])
    names(r) <- names(df)
    r
  })
}

# The DDL statements of one object, from the rows that fetch(key, params)
# gives: the same algorithm as packaging/catalog_queries.py render_ddl().
.sw_cat_render <- function(doc, kind, version, params, fetch) {
  obj <- .sw_cat_ddl_object(doc, kind, version)
  term <- doc$ddl$statement_terminator
  rows <- list()
  for (src in names(obj$sources)) {
    key <- obj$sources[[src]]
    names_q <- vapply(.sw_cat_query_row(doc, key, version)$params, function(p) p$name, "")
    rows[[src]] <- .sw_cat_rows(fetch(key, params[names(params) %in% names_q]))
  }
  found <- rows[[obj$object_source]]
  # (#1018) Two object rows (an _xdb view, a name in two schemas) must not
  # give the DDL of one of them.
  if (length(found) != 1L)
    .sw_cat_stop(kind, .sw_cat_describe(params), ": ", length(found), " object rows, not 1")
  obj_row <- found[[1]]
  for (g in obj$guards) {
    v <- obj_row[[g$field]]
    bad <- (!is.null(g[["in"]]) && !(.sw_cat_is_set(v) && as.character(v) %in% unlist(g[["in"]]))) ||
      (isTRUE(g$set) && !.sw_cat_is_set(v))
    # (#1018) The file refuses this object (an external table, a sequence
    # of an unknown type): no DDL, never wrong DDL.
    if (bad)
      .sw_cat_stop(kind, .sw_cat_describe(params), ": ", g$field, " is '",
                   if (is.null(v) || is.na(v)) "NULL" else v, "': ", g$reason)
  }
  statements <- character(0)
  current <- 0L
  for (cname in unlist(obj$clause_order)) {
    clause <- obj$clauses[[cname]]
    src_rows <- if (!is.null(clause$source)) rows[[clause$source]] else list(obj_row)
    src_rows <- Filter(function(r) .sw_cat_passes(clause, function(f) r[[f]]), src_rows)
    pre <- if (is.null(clause$prefix)) "" else clause$prefix
    suf <- if (is.null(clause$suffix)) "" else clause$suffix
    items <- character(0)
    gb <- clause$group_by
    if (!is.null(gb)) {
      keys <- vapply(src_rows, function(r) {
        if (gb == "*") return("*")
        v <- r[[gb]]
        if (is.null(v) || is.na(v)) "\001NULL" else paste0("=", v)
      }, "")
      for (k in unique(keys)) {
        grp <- src_rows[keys == k]
        extra <- list()
        for (ln in names(clause$lists)) {
          f <- clause$lists[[ln]]
          extra[[ln]] <- paste(vapply(grp, function(r)
            .sw_cat_ident(if (is.null(r[[f]])) NA_character_ else as.character(r[[f]]),
                          paste0("the DDL field '", f, "'")), ""), collapse = ", ")
        }
        items <- c(items, .sw_cat_format(clause$template,
                                         .sw_cat_lookup(clause, grp[[1]], obj_row, params, extra)))
      }
    } else {
      for (r in src_rows)
        items <- c(items, .sw_cat_format(clause$template,
                                         .sw_cat_lookup(clause, r, obj_row, params, list())))
    }
    if (length(items)) {
      if (!is.null(clause$source) && isTRUE(clause$new_statement)) {
        statements <- c(statements, paste0(pre, items, suf))
        current <- 0L
        next
      }
      sep <- if (is.null(clause$separator)) "" else clause$separator
      text <- paste0(pre, paste(items, collapse = sep), suf)
    } else if (!is.null(clause$source) && !is.null(clause$if_empty)) {
      text <- clause$if_empty
    } else next
    if (isTRUE(clause$new_statement) || current == 0L) {
      statements <- c(statements, text)
      current <- length(statements)
    } else {
      statements[current] <- paste0(statements[current], text)
    }
  }
  vapply(statements, function(s) {
    if (endsWith(sub("[[:space:]]+$", "", s), term)) s else paste0(sub("\n+$", "", s), term)
  }, "", USE.NAMES = FALSE)
}

# The parameters of a DDL object row from the call arguments. The object
# name is the first parameter of the row that is not 'database' or
# 'schema'; every other parameter is a named argument (for a procedure:
# arguments = "(INTEGER, CHARACTER VARYING(20))").
.sw_cat_ddl_params <- function(con, obj, kind, name, schema, database, more) {
  defs <- vapply(obj$params, function(p) p$name, "")
  own <- setdiff(defs, c("database", "schema"))
  if (!length(own)) .sw_cat_stop("the DDL object '", kind, "' has no name parameter")
  if (length(more) && (is.null(names(more)) || any(!nzchar(names(more)))))
    .sw_cat_stop("sw_ddl(): each extra argument needs a name")
  extra <- setdiff(names(more), own[-1])
  if (length(extra))
    .sw_cat_stop("sw_ddl('", kind, "') has no parameter ", paste(extra, collapse = ", "),
                 " (it has: ", if (length(own) > 1L) paste(own[-1], collapse = ", ") else "none", ")")
  # (section 5.1) The name, schema and database fold first, under the
  # parameter name of the DDL row. The session default of a NULL schema or
  # database is a stored name and does not fold.
  given <- list(); given[own[1]] <- list(name)
  given["schema"] <- list(schema); given["database"] <- list(database)
  given <- .sw_cat_fold_params(con, given)
  name <- given[[own[1]]]; schema <- given$schema; database <- given$database
  required <- function(nm) any(vapply(obj$params, function(p) identical(p$name, nm) && isTRUE(p$required), TRUE))
  session <- NULL
  if ("schema" %in% defs && is.null(schema)) {
    session <- .sw_cat_session(con)
    schema <- session$schema
  }
  # A required database (the sequence attributes read the sequence by its
  # three-part name) defaults to the current database.
  if ("database" %in% defs && is.null(database) && required("database")) {
    if (is.null(session)) session <- .sw_cat_session(con)
    database <- session$database
  }
  params <- list()
  params[[own[1]]] <- name
  if ("schema" %in% defs) params["schema"] <- list(schema)
  if ("database" %in% defs && !is.null(database)) params["database"] <- list(database)
  for (k in names(more)) params[k] <- list(more[[k]])
  params
}

# The DDL of one object as a character vector of statements, in the order
# in which they must run. Each statement ends with the terminator of the
# file (';'). No such object: an error of class smartwire_not_found. The
# rules of the file refuse the object (an external table, for example): an
# error with the reason. The call never gives empty or partial DDL.
sw_ddl_statements <- function(con, kind, name, schema = NULL, database = NULL, ...) {
  con <- .sw_cat_con(con)
  if (!is.character(kind) || length(kind) != 1L || is.na(kind))
    .sw_cat_stop("kind must be one text: table, view, procedure, synonym or sequence")
  kind <- tolower(kind)
  doc <- .sw_cat_doc()
  version <- sw_nps_version(con)
  obj <- .sw_cat_ddl_object(doc, kind, version)
  params <- .sw_cat_ddl_params(con, obj, kind, name, schema, database, list(...))
  fetch <- function(key, p) .sw_cat_fetch(con, doc, key, version, p)
  out <- .sw_cat_render(doc, kind, version, params, fetch)
  # (#1018) No statement is no DDL: an error, never an empty text.
  if (!length(out)) .sw_cat_stop(kind, .sw_cat_describe(params), ": the rules gave no DDL")
  out
}

# The DDL of one object as one text: the statements, each on a new line. To
# run the DDL, send each statement of sw_ddl_statements() on its own: the
# body of a procedure holds ';' characters.
sw_ddl <- function(con, kind, name, schema = NULL, database = NULL, ...)
  paste(sw_ddl_statements(con, kind, name, schema = schema, database = database, ...),
        collapse = "\n")
