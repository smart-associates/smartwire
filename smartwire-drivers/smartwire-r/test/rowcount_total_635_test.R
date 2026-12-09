# Test for #635: for one sw_query or sw_execute of a text with several
# statements, the row count is the TOTAL of its INSERT, UPDATE and DELETE
# statements (owner rule, as the Go driver). A text with none of them keeps
# the last count (-1: a SELECT or DDL statement has no count). Before,
# sw_update_count() was the count of the LAST statement that had one, so
# "insert 3; update 2; select 1" gave 2.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 3"), fC("UPDATE 2"), fT("A"), fD("1"), fC("SELECT"), fZ())
  df <- sw_query(f$con, "insert ...; update ...; select 1 as a")
  stopifnot(identical(df$A, "1"), sw_update_count(f$con) == 5L)
  cat("ok sw_query_total_of_insert_update_select\n")
  fake_serve(f, fC("INSERT 0 3"), fC("UPDATE 2"), fT("A"), fD("1"), fC("SELECT"), fZ())
  stopifnot(sw_execute(f$con, "insert ...; update ...; select 1 as a") == 5L)
  cat("ok sw_execute_total\n")
  fake_serve(f, fC("DELETE 4"), fC("INSERT 0 1"), fZ())
  stopifnot(sw_execute(f$con, "delete ...; insert ...") == 5L)
  cat("ok sw_execute_delete_then_insert\n")
  fake_serve(f, fC("INSERT 0 3"), fC("UPDATE 2"), fT("A"), fD("1"), fC("SELECT"), fZ())
  rs <- sw_query_multi(f$con, "insert ...; update ...; select 1 as a")
  stopifnot(identical(vapply(rs, function(r) r$update_count, 1L), c(3L, 2L, -1L)))
  cat("ok sw_query_multi_keeps_each_count\n")
  fake_serve(f, fC("CREATE TABLE"), fT("A"), fD("5"), fC("SELECT"), fZ())
  sw_query(f$con, "create ...; select 5 as a")
  stopifnot(sw_update_count(f$con) == -1L)
  fake_serve(f, fC("CREATE TABLE"), fT("A"), fD("5"), fC("SELECT"), fZ())
  stopifnot(sw_execute(f$con, "create ...; select 5 as a") == 0L)
  cat("ok no_dml_keeps_the_last_count\n")
  fake_serve(f, fC("UPDATE 2"), fZ())
  stopifnot(sw_execute(f$con, "update ...") == 2L)
  cat("ok one_update_keeps_its_count\n")
})
cat("ALL #635 TESTS PASSED\n")
