#!/usr/bin/env Rscript
# Live test of #1063 and #1069 on real appliances.
#   #1063 (NPS 11 and later; NPS 7.2 has no JSON types): a JSON, JSONB and
#          JSONPATH value whose characters all exist in LATIN9, and one with a
#          character outside LATIN9, read back unchanged from a table and
#          from a query with no FROM. json_encoding = "utf8" raises 22021 for
#          the LATIN9 form, and the transaction stays usable.
#   #1069 (NPS 11 and later only: NO cancel test on NPS 7.2):
#          a. sw_cancel() of a streamed result whose complete answer is
#             already received, inside a transaction: no cancel goes, the
#             transaction stays open and COMMIT works.
#          b. A query_timeout inside a transaction on a slow statement:
#             57014, the transaction is failed, ROLLBACK works, the
#             connection stays usable, and the next statement reads its own
#             answer.
# The test creates I1063_J, I1063_B, I1063_P and I1069_T and drops them.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/json_late_cancel_1063_1069_live.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
if (hosts == "" || user == "" || pass == "" || db == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
u <- function(...) intToUtf8(c(...))
L9 <- u(0xE9, 0x20AC)                    # e acute, euro: both in LATIN9
U8 <- u(0xE9, 0x20AC, 0x17C)             # and z with dot: not in LATIN9
same <- function(a, b) length(a) == 1L && !is.na(a) &&
  identical(charToRaw(a), charToRaw(enc2utf8(b))) && identical(Encoding(a), "UTF-8")
failed <- FALSE
check <- function(hi, what, ok, detail = "") {
  if (!isTRUE(ok)) failed <<- TRUE
  cat(if (isTRUE(ok)) "ok  " else "FAIL", sprintf("host%d: %s %s\n", hi, what, detail))
}
quiet <- function(expr) withCallingHandlers(expr, warning = function(w) invokeRestart("muffleWarning"))
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)

for (hi in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- trimws(strsplit(hosts, ",")[[1]][hi])
  con <- sw_connect(host, db, user, pass)
  ver <- sw_query(con, "select version() as v")$V
  major <- as.integer(sub("^Release ([0-9]+).*", "\\1", ver))
  cat(sprintf("host%d: %s\n", hi, ver))
  if (is.na(major) || major < 11L) {
    cat(sprintf("skip host%d: no JSON types before NPS 11, and no cancel test on NPS 7.2\n", hi))
    sw_close(con)
    next
  }
  tabs <- c(JSON = "I1063_J", JSONB = "I1063_B", JSONPATH = "I1063_P")
  drop_all <- function(c2) for (t in c(tabs, "I1069_T"))
    try(sw_query(c2, paste("DROP TABLE", t, "IF EXISTS")), silent = TRUE)
  drop_all(con)
  ok <- tryCatch({
    # ---- #1063 ----------------------------------------------------------------
    con8 <- sw_connect(host, db, user, pass, json_encoding = "utf8")
    for (tn in names(tabs)) {
      val <- function(x) if (tn == "JSONPATH") paste0('$."', x, '"') else paste0('{"a":"', x, '"}')
      sw_query(con, sprintf("CREATE TABLE %s (ID INT, V %s) DISTRIBUTE ON (ID)", tabs[[tn]], tn))
      sw_query_params(con, sprintf("INSERT INTO %s VALUES (1, ?)", tabs[[tn]]), list(val(L9)))
      sw_query_params(con, sprintf("INSERT INTO %s VALUES (2, ?)", tabs[[tn]]), list(val(U8)))
      d <- sw_query(con, sprintf("SELECT ID, V FROM %s ORDER BY ID", tabs[[tn]]))
      # JSONB normalises the text (a space after the colon): compare without blanks.
      nb <- function(x) gsub(" ", "", x, fixed = TRUE)
      check(hi, paste(tn, "table, LATIN9 form reads unchanged"), same(nb(d$V[1]), val(L9)))
      check(hi, paste(tn, "table, UTF-8 form reads unchanged"), same(nb(d$V[2]), val(U8)))
      r1 <- sw_query_params(con, sprintf("SELECT ?::%s AS V", tn), list(val(L9)))
      r2 <- sw_query_params(con, sprintf("SELECT ?::%s AS V", tn), list(val(U8)))
      check(hi, paste(tn, "no FROM, LATIN9 form reads unchanged"), same(nb(r1$V[1]), val(L9)),
            sprintf("(oid %s)", attr(r1, "oids")[1]))
      check(hi, paste(tn, "no FROM, UTF-8 form reads unchanged"), same(nb(r2$V[1]), val(U8)))
      # json_encoding = "utf8": the LATIN9 form is 22021; the transaction stays usable.
      sw_query(con8, "BEGIN")
      e <- err_of(sw_query(con8, sprintf("SELECT V FROM %s WHERE ID = 1", tabs[[tn]])))
      check(hi, paste(tn, "json_encoding utf8 raises 22021 for the LATIN9 form"),
            inherits(e, "smartwire_error") && identical(e$sqlstate, "22021"))
      check(hi, paste(tn, "the decode error keeps the transaction active"),
            identical(sw_transaction_status(con8), "active") &&
              same(nb(sw_query(con8, sprintf("SELECT V FROM %s WHERE ID = 2", tabs[[tn]]))$V), val(U8)))
      sw_query(con8, "ROLLBACK")
    }
    sw_close(con8)

    # ---- #1069 a: cancel after the complete answer ------------------------------
    sw_query(con, "CREATE TABLE I1069_T (ID INT) DISTRIBUTE ON (ID)")
    sw_query(con, "BEGIN")
    sw_query(con, "INSERT INTO I1069_T VALUES (1)")
    res <- sw_send_query(con, "SELECT ID FROM I1069_T")
    Sys.sleep(1.5)                       # the whole answer is received now
    check(hi, "the answer is not parsed before the cancel", !isTRUE(res$eof))
    r <- quiet(err_of(sw_cancel(res)))
    check(hi, "sw_cancel() after the complete answer raises nothing", is.null(r))
    Sys.sleep(1)                         # a late 'E' would be here now
    check(hi, "the transaction stays active", identical(sw_transaction_status(con), "active"))
    d <- sw_query(con, "SELECT COUNT(*) AS N FROM I1069_T")
    check(hi, "the next statement reads its own answer", identical(d$N, "1"))
    sw_query(con, "COMMIT")
    check(hi, "COMMIT works, the row is committed",
          identical(sw_query(con, "SELECT COUNT(*) AS N FROM I1069_T")$N, "1"))

    # ---- #1069 b: a timeout inside a transaction ---------------------------------
    sw_query(con, "INSERT INTO I1069_T SELECT ID + 1 FROM I1069_T")   # 2 rows
    for (k in 1:9) sw_query(con, "INSERT INTO I1069_T SELECT ID FROM I1069_T")  # 1024 rows
    con$query_timeout <- 2
    sw_query(con, "BEGIN")
    sw_query(con, "INSERT INTO I1069_T VALUES (-1)")
    t0 <- Sys.time()
    e <- quiet(err_of(sw_query(con, paste(
      "SELECT COUNT(*) AS N FROM I1069_T A CROSS JOIN I1069_T B CROSS JOIN I1069_T C",
      "WHERE A.ID + B.ID + C.ID < 0"))))
    took <- as.numeric(Sys.time() - t0, units = "secs")
    check(hi, "the slow statement times out with 57014",
          inherits(e, "smartwire_error") && identical(e$sqlstate, "57014"), sprintf("(%.1f s)", took))
    check(hi, "the connection stays open", !isTRUE(con$closed))
    check(hi, "the transaction is failed", identical(sw_transaction_status(con), "failed"))
    e2 <- err_of(sw_query(con, "SELECT 1 AS X"))
    check(hi, "a statement in the failed transaction is refused (25P02)",
          inherits(e2, "smartwire_error") && identical(e2$sqlstate, "25P02"))
    e3 <- err_of(sw_query(con, "COMMIT"))
    check(hi, "COMMIT of the failed transaction raises 40000",
          inherits(e3, "smartwire_error") && identical(e3$sqlstate, "40000"))
    con$query_timeout <- NULL
    Sys.sleep(1)
    check(hi, "after the rollback each statement reads its own answer",
          identical(sw_query(con, "SELECT 41 + 1 AS X")$X, "42") &&
            identical(sw_query(con, "SELECT COUNT(*) AS N FROM I1069_T WHERE ID = -1")$N, "0"))
    TRUE
  }, error = function(e) { check(hi, "no unexpected error", FALSE, conditionMessage(e)); FALSE })
  if (isTRUE(con$closed)) con <- sw_connect(host, db, user, pass)
  if (!identical(sw_transaction_status(con), "idle")) try(sw_query(con, "ROLLBACK"), silent = TRUE)
  drop_all(con)
  left <- sw_query(con, "SELECT COUNT(*) AS N FROM _V_TABLE WHERE TABLENAME LIKE 'I1063\\_%' OR TABLENAME = 'I1069_T'")$N
  check(hi, "the test tables are dropped", identical(left, "0"))
  sw_close(con)
}
if (failed) { cat("FAILED\n"); quit(status = 1) }
cat("all live checks passed\n")
