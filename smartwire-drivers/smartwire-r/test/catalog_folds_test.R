# Offline test (CATALOG-AND-LOAD section 5.1): identifier folding of the named
# catalog functions against
# the in-process fake appliance. The catalog rows of the DDL tests were
# recorded live on NPS 7.2 (the database name is TESTDB, the owner OWNER);
# the expected DDL text is the output of the reference reader
# packaging/catalog_queries.py for the same rows.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/catalog.R"))
source(file.path(here, "test/fake_nps.R"))
# ---- helpers ----------------------------------------------------------------------

# A data row with NULLs (NA) and any number of columns.
fDn <- function(vals) {
  bits <- integer((length(vals) + 7L) %/% 8L)
  for (i in seq_along(vals)) if (!is.na(vals[i])) {
    k <- (i - 1L) %/% 8L + 1L
    bits[k] <- bitwOr(bits[k], bitwShiftL(1L, 7L - (i - 1L) %% 8L))
  }
  b <- as.raw(bits)
  for (v in vals[!is.na(vals)]) b <- c(b, .pack_i32(nchar(v, "bytes") + 4L), charToRaw(v))
  fmsg("D", b)
}
# The answer of one SELECT: the columns (upper case, as NPS sends them) and rows.
answer <- function(cols, rows = list())
  c(fP(), fT(toupper(cols)), if (length(rows)) do.call(c, lapply(rows, fDn)),
    fC(paste("SELECT", length(rows))), fZ())
cols_of <- function(key) unlist(.sw_cat_query_row(.sw_cat_doc(), key, c(11L, 2L))$columns)
ans <- function(key, rows = list()) answer(cols_of(key), rows)
v72 <- function() answer("version", list("Release 7.2.1.11-P2 [Build 7]"))
v112 <- function() answer("version", list("Release 11.2.1.10 [Build 300]"))
# A fake connection whose version is known: the next call sends only its query.
fake_v <- function(version = c(11L, 2L, 1L, 10L)) {
  f <- fake_open()
  f$con$nps_version <- version
  f$con$identifier_case <- "UPPERCASE"      # (section 5.1) a plain name folds with no extra query
  # A call that sends a statement with no queued answer must fail fast,
  # not wait: so a removed guard shows as a failure, not as a hang.
  f$con$query_timeout <- 5
  f
}
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)
must_fail <- function(expr, pattern, class = "smartwire_error") {
  e <- err_of(expr)
  if (is.null(e)) stop("expected an error matching '", pattern, "', but the call succeeded", call. = FALSE)
  if (!inherits(e, class)) stop("expected class ", class, ", got ", paste(class(e), collapse = "/"),
                                ": ", conditionMessage(e), call. = FALSE)
  if (!grepl(pattern, conditionMessage(e), fixed = TRUE))
    stop("expected '", pattern, "' in: ", conditionMessage(e), call. = FALSE)
  e
}
# (#1018) The fake answers are queued before the call, so the driver can
# read its answer while its own last small write still waits in the client
# socket (Nagle). So wait for the statements that a check expects, at most
# 10 s; then wait 0.2 s more, so that one statement too many shows too.
sent_n <- function(f, n) {
  got <- character(0)
  t0 <- Sys.time()
  repeat {
    got <- c(got, fake_sent(f))
    if (length(got) >= n || as.numeric(Sys.time() - t0, units = "secs") > 10) break
    Sys.sleep(0.05)
  }
  Sys.sleep(0.2)
  c(got, fake_sent(f))
}
nothing_sent <- function(f) stopifnot(identical(sent_n(f, 0L), character(0)))
with_file <- function(text, code) {
  p <- tempfile(fileext = ".json")
  if (!is.null(text)) writeBin(charToRaw(text), p)
  old <- options(smartwire.catalog_file = p)
  on.exit({ options(old); unlink(p) })
  code
}


# A connection that has not read identifier_case yet.
fake_n <- function() {
  f <- fake_open()
  f$con$nps_version <- c(11L, 2L, 1L, 10L)
  f$con$query_timeout <- 5
  f
}
case_ans <- function(v) ans("identifier_case", list(v))
doc <- .sw_cat_doc()
fold <- function(x, case = "UPPERCASE") .sw_cat_fold_name(doc, case, x)

local({
  # Rules 2 to 4: plain folds, quoted keeps the case, "" is one quote.
  stopifnot(identical(fold("admin"), "ADMIN"), identical(fold("Orders_1"), "ORDERS_1"))
  stopifnot(identical(fold("ADMIN", "LOWERCASE"), "admin"))
  stopifnot(identical(fold('"MixedCase"'), "MixedCase"), identical(fold("\"O'Brien\""), "O'Brien"))
  stopifnot(identical(fold('"a""b"'), 'a"b'), identical(fold('""""'), '"'))
  stopifnot(identical(fold("  id "), "ID"), identical(fold(' "x y" '), "x y"))
  # NPS folds each character on its own: straße is stored as STRAßE.
  stopifnot(identical(fold("icx_stra\u00dfe"), "ICX_STRA\u00dfE"))
  for (bad in c('"abc', '"a"b"', '"', '"a""'))
    must_fail(fold(bad), "is not complete")
  must_fail(fold("x", "MIXED"), "no active identifier_folds row")
  must_fail(fold(NA_character_), "must be one text")
  cat("ok fold_name\n")
})

local({
  # Rule 1 and 2: the case is read once for each connection, then a plain
  # name folds; the SQL uses the folded name, quoted.
  f <- fake_n(); on.exit(fake_close(f))
  fake_serve(f, case_ans("UPPERCASE"), ans("columns"))
  try(sw_columns(f$con, "orders", schema = "admin"), silent = TRUE)
  got <- sent_n(f, 2)
  stopifnot(grepl("identifier_case", got[1], ignore.case = TRUE), length(got) == 2L)
  stopifnot(grepl("'ORDERS'", got[2], fixed = TRUE), grepl("'ADMIN'", got[2], fixed = TRUE))
  stopifnot(identical(f$con$identifier_case, "UPPERCASE"))
  fake_serve(f, ans("columns"))
  try(sw_columns(f$con, "orders", schema = "admin"), silent = TRUE)
  got <- sent_n(f, 1)
  stopifnot(length(got) == 1L, grepl("'ORDERS'", got, fixed = TRUE))   # no second case query
  cat("ok plain_name_folds_once\n")
})

local({
  # Rule 3: a quoted name keeps its case and needs no identifier_case.
  f <- fake_n(); on.exit(fake_close(f))
  fake_serve(f, ans("columns"))
  try(sw_columns(f$con, '"MixedCase"', schema = '"Sch""ema"'), silent = TRUE)
  got <- sent_n(f, 1)
  stopifnot(length(got) == 1L, grepl("'MixedCase'", got, fixed = TRUE),
            grepl("'Sch\"ema'", got, fixed = TRUE), is.null(f$con$identifier_case))
  # A quoted name that has no closing quote stops before any I/O.
  must_fail(sw_columns(f$con, '"abc', schema = '"S"'), "is not complete")
  nothing_sent(f)
  cat("ok quoted_name_keeps_case\n")
})

local({
  # Rule 5: a LIKE pattern follows the same rule. Rule 6: other values stay.
  f <- fake_v(); on.exit(fake_close(f))
  fake_serve(f, ans("tables"))
  sw_tables(f$con, "ord%", schema_pattern = '"My_Sch"', objtype_pattern = "table")
  got <- sent_n(f, 1)
  stopifnot(grepl("tablename LIKE 'ORD%'", got, fixed = TRUE),
            grepl("schema LIKE 'My_Sch'", got, fixed = TRUE),
            grepl("objtype LIKE 'table'", got, fixed = TRUE))
  fake_serve(f, ans("databases"))
  sw_databases(f$con, "sw%")
  stopifnot(grepl("'SW%'", sent_n(f, 1), fixed = TRUE))
  cat("ok pattern_folds\n")
})

local({
  # Rule 8: the generic call does not fold. The session default schema is a
  # stored name and does not fold.
  f <- fake_v(); on.exit(fake_close(f))
  fake_serve(f, ans("columns"))
  try(sw_catalog_query(f$con, "columns", schema = "admin", relation = "orders"), silent = TRUE)
  got <- sent_n(f, 1)
  stopifnot(grepl("'admin'", got, fixed = TRUE), grepl("'orders'", got, fixed = TRUE))
  fake_serve(f, answer(c("database", "schema"), list(c("Db1", "MixedSch"))), ans("columns"))
  try(sw_columns(f$con, "orders"), silent = TRUE)
  got <- sent_n(f, 2)
  stopifnot(grepl("schema = 'MixedSch' AND name = 'ORDERS'", got[2], fixed = TRUE))
  cat("ok generic_call_does_not_fold\n")
})

local({
  # Rule 7: an identifier_case with no active row is an error, never a guess.
  f <- fake_n(); on.exit(fake_close(f))
  fake_serve(f, case_ans("MIXEDCASE"))
  must_fail(sw_columns(f$con, "t", schema = "s"), "no active identifier_folds row")
  sent_n(f, 1)
  # Two rows from the server are not one case.
  g <- fake_n(); on.exit(fake_close(g), add = TRUE)
  fake_serve(g, ans("identifier_case", list("UPPERCASE", "LOWERCASE")))
  must_fail(sw_columns(g$con, "t", schema = "s"), "2 identifier_case rows, not 1")
  sent_n(g, 1)
  cat("ok unknown_case_is_error\n")
})

local({
  # Rule 2 as data: the fold comes from the row, not from the code. A file
  # whose UPPERCASE row says 'lower' folds to lower case; a LOWERCASE server
  # folds to lower case with the shipped file.
  txt <- readChar(file.path(here, "inst", "catalog-queries.json"),
                  file.size(file.path(here, "inst", "catalog-queries.json")), useBytes = TRUE)
  Encoding(txt) <- "UTF-8"
  changed <- sub('"fold": "upper"', '"fold": "lower"', txt, fixed = TRUE)
  stopifnot(!identical(changed, txt))
  with_file(changed, {
    f <- fake_v(); on.exit(fake_close(f))
    fake_serve(f, ans("columns"))
    try(sw_columns(f$con, "ORDERS", schema = "ADMIN"), silent = TRUE)
    got <- sent_n(f, 1)
    stopifnot(grepl("'orders'", got, fixed = TRUE), grepl("'admin'", got, fixed = TRUE))
  })
  f <- fake_n(); on.exit(fake_close(f), add = TRUE)
  fake_serve(f, case_ans("LOWERCASE"), ans("columns"))
  try(sw_columns(f$con, "ORDERS", schema = "ADMIN"), silent = TRUE)
  got <- sent_n(f, 2)
  stopifnot(grepl("'orders'", got[2], fixed = TRUE))
  cat("ok fold_is_data\n")
})

local({
  # DDL and keys fold the name, the schema and the database.
  f <- fake_v(); on.exit(fake_close(f))
  fake_serve(f, ans("table"))
  try(sw_ddl_statements(f$con, "table", "orders", schema = "admin", database = "testdb"), silent = TRUE)
  got <- sent_n(f, 1)
  stopifnot(length(got) >= 1L, grepl("ORDERS", got[1], fixed = TRUE), grepl("ADMIN", got[1], fixed = TRUE),
            !grepl("orders", got[1], fixed = TRUE))
  fake_serve(f, ans("table"))
  try(sw_keys(f$con, '"Mixed"', schema = "admin"), silent = TRUE)
  got <- sent_n(f, 1)
  stopifnot(grepl("'Mixed'", got[1], fixed = TRUE), grepl("'ADMIN'", got[1], fixed = TRUE))
  cat("ok ddl_and_keys_fold\n")
})

cat("all catalog_folds offline checks passed\n")
