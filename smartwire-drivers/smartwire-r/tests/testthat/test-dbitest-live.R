# (#988) The DBItest suite against a real appliance. It runs only when the
# lab variables are set (SMARTWIRE_TEST_HOSTS: the first host is used,
# SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB). DBItest
# creates its own tables (named dbit...) and drops each one after its test.
# The skip list names each part that does not apply to NPS, with the reason.

live_args <- function() {
  hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
  if (!nzchar(hosts) || !requireNamespace("DBItest", quietly = TRUE)) return(NULL)
  list(host = trimws(strsplit(hosts, ",")[[1]][1]), dbname = Sys.getenv("SMARTWIRE_TEST_DB"),
       user = Sys.getenv("SMARTWIRE_TEST_USER"), password = Sys.getenv("SMARTWIRE_TEST_PASSWORD"))
}

# Each skipped part, with the reason:
DBITEST_SKIP <- c(
  # The package is named smartwire, not R...: a naming choice of the project.
  "package_name",
  # DBI asks for a silent overflow with bigint = "integer". The driver gives
  # NA with a warning instead: a value must never change in silence.
  "connect_bigint_integer",
  # NPS refuses a double quote inside an identifier ("invalid identifier ...
  # contains an invalid character"), measured on NPS 11.2.
  "quote_identifier_special", "create_roundtrip_quotes",
  "append_roundtrip_quotes_column_names", "roundtrip_quotes_column_names",
  # NPS refuses a TEMP table with the name of a permanent table ("object
  # already exists"), measured on NPS 7.2 and 11.2.
  "remove_table_temporary_arg"
)
args <- live_args()
if (is.null(args)) {
  test_that("DBItest live suite", skip("SMARTWIRE_TEST_HOSTS is not set or DBItest is missing"))
} else {
  DBItest::make_context(
    Smartwire(), c(args, fold_names = TRUE),
    tweaks = DBItest::tweaks(
      constructor_name = "Smartwire",
      placeholder_pattern = "?",
      constructor_relax_args = TRUE,
      date_cast = function(x) paste0("'", x, "'::DATE"),
      time_cast = function(x) paste0("'", x, "'::TIME"),
      timestamp_cast = function(x) paste0("'", x, "'::TIMESTAMP"),
      is_null_check = function(x) paste0("(", x, " IS NULL)"),
      temporary_tables = TRUE,
      dbitest_version = "1.8.0"
    ),
    name = "smartwire")
  DBItest::test_all(skip = DBITEST_SKIP)
}
