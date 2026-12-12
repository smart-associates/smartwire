# Regression test (#753, the R part). A Kerberos-mapped user: the server asks
# for authentication code 2. Without kerberos = TRUE the driver stops, and
# the text must say Kerberos, say that NPS sends this code also for a user
# name that does not exist, and name the option (#988: the driver has
# Kerberos login now). Another unknown code keeps its old text.
# sw_connect() opens its own socket and R runs one thread, so the fake
# appliance runs in a child Rscript. It plays the handshake answers (all 'N'),
# sends the code, and then reads until the driver closes the socket.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

connect_with_code <- function(code) {
  dir <- tempfile("sw753_"); dir.create(dir)
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  writeBin(c(rep(charToRaw("N"), 7L),            # version, db, ssl, 4 x HSV2
             charToRaw("R"), .pack_i32(code)),
           file.path(dir, "answer.bin"))
  port <- NULL
  for (p in sample(20000:60000, 50)) {
    s <- tryCatch(serverSocket(p), error = function(e) NULL)
    if (!is.null(s)) { close(s); port <- p; break }
  }
  stopifnot(!is.null(port))
  child <- sprintf(paste(
    "srv <- serverSocket(%d); file.create('%s/ready')",
    "ss <- socketAccept(srv, blocking = TRUE, open = 'r+b', timeout = 20)",
    "writeBin(readBin('%s/answer.bin', 'raw', 4096L), ss); flush(ss)",
    "repeat if (length(readBin(ss, 'raw', 4096L)) == 0) break",
    "close(ss); close(srv)", sep = "; "), port, dir, dir)
  system2(file.path(R.home("bin"), "Rscript"), c("-e", shQuote(child)),
          wait = FALSE, stdout = FALSE, stderr = FALSE)
  for (i in 1:200) if (file.exists(file.path(dir, "ready"))) break else Sys.sleep(0.05)
  stopifnot(file.exists(file.path(dir, "ready")))
  fake_err(sw_connect("127.0.0.1", "SWTEST", "adam", "x", port = port))
}
local({
  m <- conditionMessage(connect_with_code(2L))
  stopifnot(grepl("Kerberos", m, fixed = TRUE),
            grepl("authentication code 2", m, fixed = TRUE),
            grepl("kerberos = TRUE", m, fixed = TRUE),
            grepl("README", m, fixed = TRUE),
            grepl("for user 'adam'", m, fixed = TRUE),
            grepl("user name does not exist", m, fixed = TRUE),
            !grepl("^unsupported auth code", m))
  cat("ok code_2_names_kerberos_the_option_and_the_unknown_user_cause\n")
  # Code 1 is Kerberos 4, which no driver has: the text says so.
  m <- conditionMessage(connect_with_code(1L))
  stopifnot(grepl("Kerberos 4", m, fixed = TRUE),
            grepl("authentication code 1", m, fixed = TRUE),
            grepl("does not support", m, fixed = TRUE),
            grepl("README", m, fixed = TRUE),
            grepl("user does not exist", m, fixed = TRUE),
            !grepl("^unsupported auth code", m))
  cat("ok code_1_names_kerberos_4\n")
  m <- conditionMessage(connect_with_code(99L))
  stopifnot(identical(m, "unsupported auth code 99"))
  cat("ok an_unknown_code_keeps_its_text\n")
})
