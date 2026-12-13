#!/usr/bin/env Rscript
# Live test (CATALOG-AND-LOAD section 5.1) of identifier folding on real
# appliances, with the plain driver files. It makes FOLDS_PLAIN and
# "Folds_Mixed" in the test database, reads them with plain and quoted
# names, and drops both, also after a failure.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/catalog_folds_live.R
# Exit codes: 0 = pass on every host; 1 = a check failed; 2 = not set up.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/catalog.R"))
hosts <- trimws(strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]])
hosts <- hosts[nzchar(hosts)]
user <- Sys.getenv("SMARTWIRE_TEST_USER"); pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB"); port <- as.integer(Sys.getenv("SMARTWIRE_TEST_PORT", "5480"))
if (!length(hosts) || user == "" || pass == "" || db == "") {
  cat("SKIP: set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
failed <- 0L
check <- function(label, what, ok) {
  if (!isTRUE(ok)) failed <<- failed + 1L
  cat(if (isTRUE(ok)) "ok  " else "FAIL", label, what, "\n")
}
for (h in hosts) {
  label <- paste0("host", match(h, hosts))
  con <- sw_connect(h, db, user, pass, port = port)
  drops <- c("DROP TABLE FOLDS_PLAIN", 'DROP TABLE "Folds_Mixed"')
  quiet <- function(sql) try(sw_execute(con, sql), silent = TRUE)
  for (d in drops) quiet(d)
  tryCatch({
    sw_execute(con, "CREATE TABLE FOLDS_PLAIN (ID INTEGER, V VARCHAR(5)) DISTRIBUTE ON RANDOM")
    sw_execute(con, 'CREATE TABLE "Folds_Mixed" ("Col_A" INTEGER) DISTRIBUTE ON RANDOM')
    check(label, "identifier_case is UPPERCASE", identical(.sw_cat_identifier_case(con), "UPPERCASE"))
    cs <- sw_columns(con, "folds_plain", schema = "admin")
    check(label, "plain name folds (columns)", identical(sort(cs$attname), c("ID", "V")))
    cm <- sw_columns(con, '"Folds_Mixed"', schema = "admin")
    check(label, "quoted mixed case finds the table", identical(cm$attname, "Col_A"))
    r <- try(sw_columns(con, "Folds_Mixed", schema = "admin"), silent = TRUE)
    check(label, "plain name of a mixed-case table is not found",
          inherits(r, "try-error") && inherits(attr(r, "condition"), "smartwire_not_found"))
    t <- sw_tables(con, "folds_%", schema_pattern = "admin")
    check(label, "plain pattern folds", identical(sort(t$tablename), c("FOLDS_PLAIN")))
    t <- sw_tables(con, '"Folds_%"', schema_pattern = "admin")
    check(label, "quoted pattern keeps case", identical(t$tablename, "Folds_Mixed"))
    d1 <- sw_ddl(con, "table", "folds_plain", schema = "admin")
    check(label, "ddl plain", grepl("FOLDS_PLAIN", d1, fixed = TRUE))
    d2 <- sw_ddl(con, "table", '"Folds_Mixed"', schema = "admin")
    check(label, "ddl quoted quotes the generated name", grepl('"Folds_Mixed"', d2, fixed = TRUE))
    k <- sw_keys(con, '"Folds_Mixed"', schema = "admin")
    check(label, "keys quoted", is.list(k) && length(k) == 4L)
    g <- sw_catalog_query(con, "columns", schema = "ADMIN", relation = "Folds_Mixed")
    check(label, "generic call takes the stored name", identical(g$attname, "Col_A"))
  }, error = function(e) { failed <<- failed + 1L; cat("FAIL", label, conditionMessage(e), "\n") },
  finally = { for (d in drops) quiet(d); try(sw_close(con), silent = TRUE) })
}
cat(if (failed) paste(failed, "checks failed\n") else "all catalog_folds live checks passed\n")
quit(status = if (failed) 1L else 0L)
