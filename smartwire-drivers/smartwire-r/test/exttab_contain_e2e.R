#!/usr/bin/env Rscript
# Live proof of external-table path containment (GH #5), both generations.
#
# Negative-paired: an allowed unload must still work, and a path outside the
# allowlist must be REFUSED with nothing written. The traversal and
# sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
# check passes both.
#
#   SMARTWIRE_TEST_HOSTS="a,b" Rscript test/exttab_contain_e2e.R
src <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src)

hosts_env <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
if (hosts_env == "") { cat("set SMARTWIRE_TEST_HOSTS\n"); quit(status = 2) }
failures <- 0

for (host in strsplit(hosts_env, ",")[[1]]) {
  tag <- gsub("\\.", "_", host)
  allowed <- file.path(tempdir(), paste0("sw_allowed_", Sys.getpid(), "_", tag))
  sibling <- paste0(allowed, "evil")      # shares the prefix, is NOT inside
  dir.create(allowed, showWarnings = FALSE, recursive = TRUE)
  dir.create(sibling, showWarnings = FALSE, recursive = TRUE)
  inside <- file.path(allowed, "unload.dat")

  con <- sw_connect(host, "DEVELOPMENT", "admin", "password",
                    local_data_dir = allowed)
  try(sw_execute(con, "DROP TABLE r_contain_t"), silent = TRUE)
  sw_execute(con, "CREATE TABLE r_contain_t (i int, v varchar(10))")
  sw_execute(con, "INSERT INTO r_contain_t VALUES (1, 'a')")

  unload <- function(p) sprintf(paste0(
    "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' ",
    "ENCODING 'internal') AS SELECT i, v FROM r_contain_t"), p)

  ok <- tryCatch({ sw_execute(con, unload(inside)); TRUE }, error = function(e) conditionMessage(e))
  if (isTRUE(ok) && file.exists(inside) && file.size(inside) > 0) {
    cat(sprintf("[%s] [OK] unload inside local_data_dir -> written normally\n", host))
  } else {
    cat(sprintf("[%s] [FAIL] unload inside -> %s\n", host, if (isTRUE(ok)) "no data written" else ok))
    failures <- failures + 1
  }

  cases <- list(
    list("outside local_data_dir", file.path(tempdir(), paste0("sw_escape_", Sys.getpid(), ".dat"))),
    list("sibling sharing the prefix", file.path(sibling, "unload.dat")),
    list("..-traversal", file.path(allowed, "..", paste0("sw_trav_", Sys.getpid(), ".dat"))))
  for (cs in cases) {
    label <- cs[[1]]; path <- cs[[2]]
    if (file.exists(path)) unlink(path)
    res <- tryCatch({ sw_execute(con, unload(path)); "ALLOWED" },
                    error = function(e) conditionMessage(e))
    if (identical(res, "ALLOWED")) {
      cat(sprintf("[%s] [FAIL] %s -> the unload was ALLOWED\n", host, label)); failures <- failures + 1
    } else if (grepl("outside the configured local_data_dir", res, fixed = TRUE)) {
      if (file.exists(path)) {
        cat(sprintf("[%s] [FAIL] %s -> refused but file created\n", host, label)); failures <- failures + 1
      } else {
        cat(sprintf("[%s] [OK] %s -> refused, nothing written\n", host, label))
      }
    } else {
      cat(sprintf("[%s] [FAIL] %s -> wrong error: %s\n", host, label, res)); failures <- failures + 1
    }
  }

  # the connection must still be in sync after refusals
  after <- tryCatch(sw_query(con, "SELECT 1"), error = function(e) NULL)
  if (!is.null(after) && after[1, 1] == "1") {
    cat(sprintf("[%s] [OK] connection still in sync after refusals\n", host))
  } else {
    cat(sprintf("[%s] [FAIL] connection unusable after refusals\n", host)); failures <- failures + 1
  }

  try(sw_execute(con, "DROP TABLE r_contain_t"), silent = TRUE)
  sw_close(con)
  unlink(c(allowed, sibling), recursive = TRUE)
}

cat(if (failures == 0) "\nall checks passed\n" else sprintf("\n%d CHECK(S) FAILED\n", failures))
quit(status = if (failures == 0) 0 else 1)
