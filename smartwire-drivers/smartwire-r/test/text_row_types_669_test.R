# Test for #669: a query with no FROM (the text 'D' row path) gives the same
# BOOLEAN and VARBINARY value as the table path: "true"/"false" and lower-case
# hex text ("00ff", as #454 decided for binary). NPS sends t/f and the text
# X'00FF'. Before the fix the driver gave those texts as they came.
# Offline: the fake appliance of test/fake_nps.R.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# A row descriptor with the given oids.
fT2 <- function(names, oids) {
  b <- .pack_i16(length(names))
  for (i in seq_along(names))
    b <- c(b, charToRaw(names[i]), as.raw(0), .pack_i32(oids[i]), .pack_i16(4L),
           .pack_i32(-1L), as.raw(0))
  fmsg("T", b)
}

local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fT2(c("B", "F", "VB", "HL", "E", "T"), c(16L, 16L, 2568L, 2569L, 2568L, 25L)),
             fD(c("t", "f", "X'00FF'", "X'0102'", "X''", "t")), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select types")
  stopifnot(identical(df$B, "true"), identical(df$F, "false"))
  stopifnot(identical(df$VB, "00ff"), identical(df$HL, "0102"))
  stopifnot(identical(df$E, ""), identical(df$T, "t"))
  cat("ok bool_and_varbinary_text_row\n")
})

# A malformed VARBINARY text is an error and the connection stays in step.
for (bad in c("00FF", "X'0'", "X'zz'")) local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fT2("VB", 2568L), fD(bad), fC("SELECT"), fZ())
  e <- fake_err(sw_query(f$con, "select bad"))
  stopifnot(inherits(e, "smartwire_error"), grepl("VARBINARY text is not", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
  cat("ok malformed_varbinary_is_error:", bad, "\n")
})
cat("all ok\n")
