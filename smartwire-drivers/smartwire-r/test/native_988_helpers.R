# Helpers of the TLS and Kerberos tests (#988). They build the package from
# a COPY of the driver folder (so the source tree stays clean), make test
# certificates with the openssl command, and start test/fake_tls_nps.py.
# No key or certificate is ever written into the repository.
here <- if (file.exists("R/smartwire.R")) "." else ".."
here <- normalizePath(here)
work <- tempfile("sw988_"); dir.create(work)

# Build and install the package into a new library. env: configure switches.
build_pkg <- function(name, env = character(0)) {
  src <- file.path(work, paste0("src_", name)); dir.create(src)
  for (f in c("DESCRIPTION", "NAMESPACE", "LICENSE", "configure", "configure.win", "cleanup",
                "cleanup.win", "R", "src", "inst", "man"))
    file.copy(file.path(here, f), src, recursive = TRUE, copy.mode = TRUE)
  unlink(file.path(src, "src", c("Makevars", "Makevars.win", "smartwire.o", "smartwire.so")))
  lib <- file.path(work, paste0("lib_", name)); dir.create(lib)
  out <- suppressWarnings(system2(file.path(R.home("bin"), "R"),
                 c("CMD", "INSTALL", "--no-docs", "--no-multiarch", paste0("--library=", lib), src),
                 stdout = TRUE, stderr = TRUE, env = env))
  if (!file.exists(file.path(lib, "smartwire", "DESCRIPTION")))
    stop("the package build failed:\n", paste(out, collapse = "\n"))
  list(lib = lib, log = out)
}

openssl <- function(...) {
  out <- suppressWarnings(system2("openssl", c(...), stdout = TRUE, stderr = TRUE))
  if (!is.null(attr(out, "status"))) stop("openssl failed: ", paste(out, collapse = "\n"))
  invisible(out)
}
# A CA: list(key, cert).
make_ca <- function(name) {
  key <- file.path(work, paste0(name, ".key")); crt <- file.path(work, paste0(name, ".pem"))
  openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", crt,
          "-days", "2", "-subj", paste0("/CN=", name),
          "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=keyCertSign")
  list(key = key, cert = crt)
}
# A server certificate that the CA signs, with the given subjectAltName.
make_cert <- function(name, ca, san) {
  key <- file.path(work, paste0(name, ".key")); csr <- file.path(work, paste0(name, ".csr"))
  crt <- file.path(work, paste0(name, ".pem")); ext <- file.path(work, paste0(name, ".ext"))
  writeLines(c(paste0("subjectAltName=", san), "basicConstraints=CA:FALSE"), ext)
  openssl("req", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", csr,
          "-subj", paste0("/CN=", name))
  openssl("x509", "-req", "-in", csr, "-CA", ca$cert, "-CAkey", ca$key, "-CAcreateserial",
          "-out", crt, "-days", "2", "-extfile", ext)
  list(key = key, cert = crt)
}

# Every fake appliance stops when this R process ends, also after an error
# (on.exit() does nothing at the top level of a script).
fake_pids <- new.env()
reg.finalizer(fake_pids, function(e) for (p in e$all) tools::pskill(p), onexit = TRUE)

# Start the fake appliance. list(port, log = function() lines, stop = function()).
fake_tls_start <- function(args = character(0), cert = NULL) {
  logf <- tempfile("fake_", work, ".log"); file.create(logf)
  outf <- tempfile("fake_", work, ".out")
  errf <- tempfile("fake_", work, ".err")
  pidf <- tempfile("fake_", work, ".pid")
  py <- Sys.which("python3")
  cmd <- paste(shQuote(py), shQuote(file.path(here, "test", "fake_tls_nps.py")),
               "--log", shQuote(logf),
               if (!is.null(cert)) paste("--cert", shQuote(cert$cert), "--key", shQuote(cert$key)),
               paste(args, collapse = " "),
               ">", shQuote(outf), "2>", shQuote(errf), "& echo $! >", shQuote(pidf))
  system(cmd)
  port <- NA
  for (i in 1:100) {
    l <- if (file.exists(outf)) readLines(outf, warn = FALSE) else character(0)
    if (length(l) && grepl("^port ", l[1])) { port <- as.integer(sub("port ", "", l[1])); break }
    Sys.sleep(0.05)
  }
  if (is.na(port))
    stop("the fake appliance did not start: ", paste(readLines(errf, warn = FALSE), collapse = "\n"))
  pid <- as.integer(readLines(pidf))
  fake_pids$all <- c(fake_pids$all, pid)
  list(port = port, log = function() readLines(logf, warn = FALSE),
       reset = function() invisible(file.create(logf)),
       stop = function() invisible(tools::pskill(pid)))
}
# Wait until a line that matches the pattern is in the log.
fake_tls_wait <- function(f, pattern, secs = 5) {
  end <- Sys.time() + secs
  repeat {
    l <- f$log()
    if (any(grepl(pattern, l))) return(l)
    if (Sys.time() > end) stop("no '", pattern, "' in the log: ", paste(l, collapse = " | "))
    Sys.sleep(0.05)
  }
}
# The error text of an expression that must fail.
must_fail <- function(expr, pattern) {
  m <- tryCatch({ force(expr); NULL }, error = function(e) conditionMessage(e))
  if (is.null(m)) stop("the call did not fail; it must fail with: ", pattern)
  if (!grepl(pattern, m, fixed = TRUE)) stop("wrong error: ", m, "\n  wanted: ", pattern)
  invisible(m)
}
