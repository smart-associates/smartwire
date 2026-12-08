# Regression test (#263 review): the external-table channel through the
# query loop. Every message type byte, also 'u', 'U', 'l', 'e' and 'x', is
# followed by a 4-byte marker. The #263 reader first left the marker of these
# messages unread, so every unload broke the connection (found live).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

local({
  f <- fake_open()
  on.exit(fake_close(f))
  dir <- tempfile("sw263ext"); dir.create(dir)
  target <- file.path(dir, "out.dat")
  name <- charToRaw(target)
  u <- c(charToRaw("u"), raw(4), raw(10), raw(16), .pack_i32(length(name)), name)
  data <- charToRaw("1|a\n2|b\n")
  U <- c(charToRaw("U"), raw(4), raw(4), .pack_i32(.SW$EXTAB_DATA), .pack_i32(length(data)),
         data, .pack_i32(.SW$EXTAB_DONE))
  fake_serve(f, u, U, fC("CREATE EXTERNAL TABLE"), fZ())
  r <- sw_query_multi(f$con, sprintf("create external table '%s' using (remotesource 'odbc') as select 1", target))
  stopifnot(identical(r[[1]]$tag, "CREATE EXTERNAL TABLE"), !isTRUE(f$con$closed))
  stopifnot(identical(readBin(target, "raw", 100), data))
  fake_serve(f, fT("A"), fD("9"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 9 as a")$A, "9"))
  unlink(dir, recursive = TRUE)
  cat("ok unload_through_query_loop\n")
})

# An unknown type byte, also 0x00, fails with a message that names it.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, as.raw(0), raw(4))
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(grepl("unexpected message type 0x00", conditionMessage(e), fixed = TRUE),
            isTRUE(f$con$closed))
  cat("ok type_byte_zero_named\n")
})
