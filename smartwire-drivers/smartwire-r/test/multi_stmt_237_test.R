# Regression test (#237, item 3): a multi-statement text put the rows of every
# SELECT under the column list of the LAST one ("select 1 as a; select 2 as a;
# select 3 as c" gave column C with the rows 1, 2, 3). NPS answers each
# statement with its own row descriptor and tag (live NPS 7.2 and 11.2:
# "SELECT 1; SELECT 2" gives P T D C P T D C Z). Now:
#   - sw_query() gives the result of the LAST row-returning statement only;
#   - sw_query_multi() gives one result per statement, in order;
#   - an error in statement k fails the call; the error carries the results
#     of statements 1 .. k-1.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

three <- function()
  c(fP(), fT("A"), fD("1"), fC("SELECT"),
    fP(), fT("A"), fD("2"), fC("SELECT"),
    fP(), fT("C"), fD("3"), fC("SELECT"), fZ())

# 1. sw_query: only the last SELECT, under its own columns.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, three())
  df <- sw_query(f$con, "select 1 as a; select 2 as a; select 3 as c")
  stopifnot(identical(names(df), "C"), nrow(df) == 1L, identical(df$C, "3"))
  cat("ok sw_query_gives_last_select_only\n")
})

# 2. sw_query_multi: one result per statement, in order.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, three())
  rs <- sw_query_multi(f$con, "select 1 as a; select 2 as a; select 3 as c")
  stopifnot(length(rs) == 3L)
  stopifnot(identical(rs[[1]]$data$A, "1"), identical(rs[[2]]$data$A, "2"),
            identical(rs[[3]]$data$C, "3"), identical(names(rs[[3]]$data), "C"))
  stopifnot(all(vapply(rs, function(r) r$tag, "") == "SELECT"))
  # DML and a SELECT: the count belongs to the INSERT, the rows to the SELECT.
  fake_serve(f, fC("INSERT 0 2"), fT("N"), fD("5"), fC("SELECT"), fC("CREATE TABLE"), fZ())
  rs <- sw_query_multi(f$con, "insert ...; select 5 as n; create table ...")
  stopifnot(length(rs) == 3L, is.null(rs[[1]]$data), rs[[1]]$update_count == 2L,
            identical(rs[[2]]$data$N, "5"), rs[[2]]$update_count == -1L,
            identical(rs[[3]]$tag, "CREATE TABLE"), is.null(rs[[3]]$data))
  cat("ok sw_query_multi_gives_every_result\n")
})

# 3. sw_query on DML + SELECT: the rows of the SELECT, and the update count
# of the INSERT (the last non-negative count of any statement).
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"), fT("N"), fD("5"), fC("SELECT"), fC("COMMIT"), fZ())
  df <- sw_query(f$con, "insert ...; select 5 as n; commit")
  stopifnot(identical(df$N, "5"), sw_update_count(f$con) == 1L)
  fake_serve(f, fC("INSERT 0 4"), fZ())
  stopifnot(sw_execute(f$con, "insert ...") == 4L)
  cat("ok sw_query_dml_then_select\n")
})

# 4. An error in the middle fails the call; sw_query_multi's error carries
# the results before it; the connection stays in step.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fT("A"), fD("1"), fC("SELECT"), fE("Divide by 0"), fZ())
  e <- fake_err(sw_query(f$con, "select 1 as a; select 1/0; select 3"))
  stopifnot(grepl("Divide by 0", conditionMessage(e), fixed = TRUE))
  fake_serve(f, fP(), fT("A"), fD("1"), fC("SELECT"), fE("Divide by 0"), fZ())
  e <- fake_err(sw_query_multi(f$con, "select 1 as a; select 1/0; select 3"))
  stopifnot(inherits(e, "smartwire_error"),
            grepl("Divide by 0", conditionMessage(e), fixed = TRUE),
            length(e$results) == 1L, identical(e$results[[1]]$data$A, "1"))
  fake_serve(f, fT("A"), fD("9"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 9 as a")$A, "9"))
  cat("ok error_in_the_middle_fails_the_call\n")
})

# 5. A data row before any row descriptor is a broken stream: the call fails
# and the connection is closed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fD("1"), fC("SELECT"), fZ())
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(grepl("data row 'D' before a row descriptor 'T'", conditionMessage(e), fixed = TRUE))
  stopifnot(isTRUE(f$con$closed))
  cat("ok data_row_without_descriptor_closes\n")
})
