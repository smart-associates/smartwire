# The differential test of the compiled row decoder (src/decode.c) against
# the R reference .dbos_decode(). It makes random dbos row descriptors ('X')
# and data rows ('Y') of every type that the driver decodes, NULLs, edge
# values, bad UTF-8 and malformed rows, and decodes the same bytes with
# .sw_push_dbos() twice: with the compiled decoder and without it. The rows,
# the encoding marks, the error text and the SQLSTATE must be identical.
# test/decode_batch_test.R and tests/testthat/test-decode-batch.R use it.

# noise: the rate factor of bad values (bad UTF-8, a NUL byte). Each bad
# value makes a decode error, and the error drops the rows before it.
dec_state <- new.env()
dec_state$noise <- 1

dec_be32 <- function(v) {
  v <- as.numeric(v); if (v < 0) v <- v + 4294967296
  as.raw(c(v %/% 16777216 %% 256, v %/% 65536 %% 256, v %/% 256 %% 256, v %% 256))
}
dec_le <- function(v, n) {     # a whole number (|v| < 2^53) as n little-endian bytes
  v <- as.numeric(v); if (v < 0) v <- v + 2^(8 * n)
  out <- raw(n)
  for (i in seq_len(n)) { out[i] <- as.raw(v %% 256); v <- v %/% 256 }
  out
}
dec_rbytes <- function(n) as.raw(sample.int(256L, n, replace = TRUE) - 1L)

# The bytes of one int64: random, or an edge value.
dec_i64 <- function() {
  switch(sample.int(6L, 1L),
         dec_rbytes(8L),
         c(raw(7), as.raw(0x80)),                          # min
         c(rep(as.raw(0xFF), 7), as.raw(0x7F)),            # max
         rep(as.raw(0xFF), 8),                             # -1
         raw(8),
         dec_le(round(runif(1, -1, 1) * 2^52), 8L))
}

# UTF-8 text with 1- to 4-byte characters; bad = TRUE adds an invalid byte.
dec_utf8 <- function(nchar, bad = FALSE) {
  cps <- sample(c(0x41:0x5A, 0x61:0x7A, 0x20, 0xE9, 0xFC, 0x20AC, 0x4E2D, 0x1F600, 0x10FFFF, 0x7FF, 0x800),
                nchar, replace = TRUE)
  b <- charToRaw(enc2utf8(intToUtf8(cps)))
  if (bad && length(b)) b[sample.int(length(b), 1L)] <- as.raw(sample(c(0x80, 0xC0, 0xFF, 0xED, 0xF5), 1L))
  b
}
# Bytes for a LATIN text: printable, the eight LATIN9 positions, high bytes.
dec_latin <- function(n) as.raw(sample(c(0x20:0x7E, 0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC:0xBE, 0x80:0xFF),
                                       n, replace = TRUE))

# A text value of a char type. 1 in 40 has a NUL byte (the R code stops on it).
dec_text <- function(maxlen, utf8, bad_rate = 0.03) {
  n <- sample(0:maxlen, 1L)
  b <- if (utf8) dec_utf8(n, runif(1) < bad_rate * dec_state$noise) else dec_latin(n)
  if (length(b) && runif(1) < 0.025 * dec_state$noise) b[sample.int(length(b), 1L)] <- as.raw(0)
  b
}

dec_double_bytes <- function() {
  x <- switch(sample.int(12L, 1L),
              runif(1, -1e6, 1e6),
              rnorm(1) * 10^runif(1, -310, 308),
              round(runif(1, -1e15, 1e15)),
              sample(c(1200000, 1e14, 99999999999999, 1e15, 999999999999999, 1e-4, 9.99999e-5,
                       123456789012345, 0.1, 1 / 3, 2 / 3, 1e300, -1e-300, 5e-324,
                       .Machine$double.xmax, -0, 0, 1, -1, 1e16, 123456.5), 1L),
              Inf, -Inf, NaN, NA_real_,
              runif(1) * 10^sample(-6:16, 1L),
              round(runif(1, 0, 10), sample(0:6, 1L)),
              signif(runif(1, -1e12, 1e12), sample(1:6, 1L)),
              runif(1))
  if (runif(1) < 0.05) return(dec_rbytes(8L))         # any bit pattern
  writeBin(x, raw(), size = 8L, endian = "little")
}
dec_float_bytes <- function() {
  x <- switch(sample.int(8L, 1L),
              runif(1, -1e6, 1e6), rnorm(1) * 10^runif(1, -45, 38), round(runif(1, -1e9, 1e9)),
              sample(c(0.1, 1e15, 1200000, 16777217, 3.4e38, 1e-4, 1e-45, -0, 0), 1L),
              Inf, NaN, signif(runif(1, -1e7, 1e7), sample(1:5, 1L)), runif(1))
  if (runif(1) < 0.05) return(dec_rbytes(4L))
  writeBin(x, raw(), size = 4L, endian = "little")
}

# The types: code, fixed width (NA = varying), the size word.
dec_types <- function() {
  list(
    list(t = 13L, w = 1L), list(t = 19L, w = 2L), list(t = 3L, w = 4L), list(t = 20L, w = 8L),
    list(t = 2L, w = 8L), list(t = 4L, w = 4L), list(t = 12L, w = 1L), list(t = 6L, w = 4L),
    list(t = 8L, w = 8L), list(t = 9L, w = 8L), list(t = 10L, w = 12L), list(t = 11L, w = 12L),
    list(t = 7L, w = NA), list(t = 15L, w = NA), list(t = 16L, w = NA), list(t = 21L, w = NA),
    list(t = 18L, w = NA), list(t = 25L, w = NA), list(t = 26L, w = NA), list(t = 30L, w = NA),
    list(t = 31L, w = NA), list(t = 32L, w = NA), list(t = 14L, w = NA), list(t = 23L, w = NA),
    list(t = 22L, w = NA), list(t = 99L, w = NA))
}

# A random table: list(x = 'X' body, cols, spec). Every column has its type,
# size, and fixed or varying layout.
dec_table <- function(ncol, utf8) {
  types <- dec_types()
  spec <- lapply(seq_len(ncol), function(i) {
    ty <- types[[sample.int(length(types), 1L)]]
    t <- ty$t
    size <- 0L; fixed <- TRUE; w <- ty$w
    if (t == 7L) {                                   # NUMERIC(p, s)
      p <- sample(c(1:38, 9L, 10L, 18L, 19L), 1L); s <- sample(0:p, 1L)
      if (runif(1) < 0.1) s <- sample(0:60, 1L)      # scale beyond the digits
      size <- p * 256L + s
      w <- if (p <= 9) 4L else if (p <= 18) 8L else 16L
    } else if (t == 15L) {                           # CHAR(n): fixed width n
      size <- sample(c(1:12, 40L), 1L); w <- size
    } else if (is.na(w)) {
      fixed <- FALSE
      size <- if (t %in% c(21L, 25L)) sample(1:12, 1L) else sample(c(0L, 10L, 100L), 1L)
    } else size <- w
    list(t = t, size = size, fixed = fixed, w = w)
  })
  nf <- ncol
  bitmap <- (nf + 7L) %/% 8L
  off <- 2L + bitmap; vk <- 0L
  for (i in seq_len(nf)) {
    if (spec[[i]]$fixed) { spec[[i]]$offset <- off; off <- off + spec[[i]]$w }
    else { spec[[i]]$offset <- vk; vk <- vk + 1L }
  }
  ffs <- off
  phys <- sample.int(nf) - 1L                        # the null bit of each field
  x <- c(dec_be32(0), dec_be32(1), dec_be32(0), dec_be32(0), dec_be32(0), dec_be32(0),
         dec_be32(ffs), dec_be32(0), dec_be32(nf))
  for (i in seq_len(nf)) {
    s <- spec[[i]]
    x <- c(x, dec_be32(s$t), dec_be32(s$size), dec_be32(0), dec_be32(s$offset),
           dec_be32(phys[i]), dec_be32(0), dec_be32(0), dec_be32(if (s$fixed) 1 else 0), dec_be32(0))
  }
  list(x = x, spec = spec, phys = phys, ffs = ffs, bitmap = bitmap, utf8 = utf8,
       cols = paste0("C", seq_len(nf)))
}

# The value bytes of a varying column of type t.
dec_varying <- function(t, utf8) {
  if (t %in% c(14L, 23L, 22L)) return(dec_rbytes(sample(0:20, 1L)))
  if (t %in% c(25L, 26L, 99L)) return(dec_text(10L, TRUE))
  if (t %in% c(30L, 31L, 32L)) return(dec_text(12L, runif(1) < 0.7, bad_rate = 0))
  dec_text(12L, utf8)
}

# One random row of the table: a 'Y' body. bad = TRUE breaks it.
dec_row <- function(tb, bad = FALSE) {
  spec <- tb$spec; nf <- length(spec)
  fixed <- raw(tb$ffs - 2L - tb$bitmap)
  nulls <- integer(tb$bitmap)
  var <- list()
  for (i in seq_len(nf)) {
    s <- spec[[i]]
    if (runif(1) < 0.1) {
      ph <- tb$phys[i]
      nulls[ph %/% 8L + 1L] <- bitwOr(nulls[ph %/% 8L + 1L], bitwShiftL(1L, ph %% 8L))
    }
    if (s$fixed) {
      t <- s$t
      v <- if (t == 13L) dec_rbytes(1L)
           else if (t == 19L) sample(list(dec_rbytes(2L), as.raw(c(0, 0x80)), as.raw(c(0xFF, 0x7F))), 1L)[[1]]
           else if (t == 3L || t == 6L) sample(list(dec_rbytes(4L), as.raw(c(0, 0, 0, 0x80)),
                                               as.raw(c(0xFF, 0xFF, 0xFF, 0x7F)),
                                               dec_le(sample(-800000:3000000, 1L), 4L)), 1L)[[1]]
           else if (t == 20L) dec_i64()
           else if (t == 2L) dec_double_bytes()
           else if (t == 4L) dec_float_bytes()
           else if (t == 12L) as.raw(sample(c(0, 1, 2, 255), 1L))
           else if (t %in% c(8L, 9L)) {
             if (runif(1) < 0.5) dec_i64()
             else dec_le(round(runif(1, if (t == 8L) 0 else -6e16, if (t == 8L) 86400e6 else 2.5e17)) +
                           sample(c(0, 0, 500000, 1, 10), 1L), 8L)
           } else if (t %in% c(10L, 11L)) {
             c(if (runif(1) < 0.5) dec_i64() else dec_le(round(runif(1, -9e15, 9e15)), 8L),
               if (t == 11L) dec_le(sample(c(-50400L, 0L, 19800L, 3600L, -2147483647L,
                                             sample(-86400:86400, 1L)), 1L), 4L)
               else if (runif(1) < 0.3) dec_rbytes(4L) else dec_le(sample(-40:40, 1L), 4L))
           } else if (t == 7L) {
             w <- s$w
             if (runif(1) < 0.3) dec_rbytes(w)
             else {                                 # a small value, sign extended
               v <- round(runif(1, -1e6, 1e6)) * sample(c(1, 1000, 1e6), 1L)
               b <- dec_le(abs(v), 8L)[seq_len(min(8L, w))]
               if (w > 8L) b <- c(b, raw(w - 8L))
               words <- lapply(seq_len(w / 4L), function(k) b[(4L * k - 3L):(4L * k)])
               b <- unlist(rev(words))              # most significant word first
               if (v < 0) {                         # two's complement over all words
                 iv <- 255L - as.integer(b)
                 carry <- 1L
                 for (k in rev(seq_len(w / 4L))) for (j in (4L * k - 3L):(4L * k)) {
                   iv[j] <- iv[j] + carry; carry <- iv[j] %/% 256L; iv[j] <- iv[j] %% 256L
                 }
                 b <- as.raw(iv)
               }
               b
             }
           } else if (t == 15L) {
             tx <- dec_text(s$size, tb$utf8)
             if (tb$utf8) { if (length(tx) > s$size) tx <- dec_latin(0L)
                            c(tx, rep(charToRaw(" "), s$size - length(tx))) }
             else c(tx, rep(charToRaw(" "), s$size - length(tx)))[seq_len(s$size)]
           }
      fixed[(s$offset - 2L - tb$bitmap) + seq_along(v)] <- v
    } else {
      v <- dec_varying(s$t, tb$utf8)
      len <- length(v) + 2L
      piece <- c(dec_le(len, 2L), v)
      if (len %% 2L) piece <- c(piece, as.raw(0))
      var[[length(var) + 1L]] <- piece
    }
  }
  rec <- c(as.raw(c(0x12, 0x34)), as.raw(nulls), fixed, unlist(var))
  if (bad) {
    k <- sample.int(5L, 1L)
    if (k == 1L) rec <- rec[seq_len(max(1L, length(rec) - sample.int(6L, 1L)))]  # cut
    else if (k == 2L && length(var)) {                                          # bad varying length
      at <- tb$ffs + 1L
      rec[at] <- as.raw(sample(c(0, 1, 255), 1L)); rec[at + 1L] <- as.raw(sample(c(0, 255), 1L))
    } else if (k == 3L) rec <- c(rec, dec_rbytes(3L))                           # trailing bytes
    else if (k == 4L) return(c(dec_be32(length(rec) + 10L), rec))              # length past the body
    else return(c(dec_be32(sample(c(0, -1), 1L)), rec))                          # length 0 or negative
  }
  c(dec_be32(length(rec)), rec)
}

# Decode the bodies with .sw_push_dbos(), compiled (TRUE) or R only (FALSE).
dec_run <- function(tb, bodies, compiled, char_enc, json_enc, stop_at_err = FALSE) {
  old <- options(smartwire.compiled_decode = compiled)
  on.exit(options(old))
  con <- new.env(parent = emptyenv()); con$char_enc <- char_enc; con$json_enc <- json_enc
  st <- new.env(parent = emptyenv())
  st$cols <- tb$cols; st$rows <- list(); st$err <- NULL; st$err_sqlstate <- NULL
  st$dbos <- .dbos_parse(tb$x)
  .sw_push_dbos(con, st, bodies, stop_at_err)
  # The data frame of the rows (.sw_frame() has a compiled path too), and of
  # their first row only (the frame of one row).
  oids <- rep(25L, length(tb$cols))
  list(rows = st$rows, err = st$err, sqlstate = st$err_sqlstate,
       enc = lapply(st$rows, Encoding),
       frame = .sw_frame(tb$cols, oids, st$rows),
       frame1 = .sw_frame(tb$cols, oids, st$rows[seq_len(min(1L, length(st$rows)))]))
}

# n tables of `rows` rows each. Gives the number of compared values; stops at
# the first difference with the bytes of the row.
dec_differential <- function(n_tables, rows, seed, bad_rate = 0.02, noise = 1) {
  set.seed(seed)
  dec_state$noise <- noise
  on.exit(dec_state$noise <- 1)
  stopifnot(is.loaded("sw_r_dbos_rows", PACKAGE = "smartwire"))
  values <- 0; errors <- 0
  for (k in seq_len(n_tables)) {
    char_enc <- sample(c("latin9", "latin1", "utf8"), 1L)
    json_enc <- sample(c("auto", "utf8", "latin9"), 1L)
    tb <- dec_table(sample(1:14, 1L), utf8 = char_enc == "utf8")
    bodies <- lapply(seq_len(rows), function(i) dec_row(tb, bad = runif(1) < bad_rate))
    ncol_seen <- length(tb$cols) + sample(c(0L, 0L, 0L, -1L, 2L), 1L)  # R decodes min(cols, fields)
    tb2 <- tb; tb2$cols <- paste0("C", seq_len(max(0L, ncol_seen)))
    for (sae in c(FALSE, TRUE)) {
      a <- dec_run(tb2, bodies, FALSE, char_enc, json_enc, sae)
      b <- dec_run(tb2, bodies, TRUE, char_enc, json_enc, sae)
      if (!identical(a, b)) {
        i <- which(!mapply(identical, a$rows[seq_len(min(length(a$rows), length(b$rows)))],
                           b$rows[seq_len(min(length(a$rows), length(b$rows)))]))
        stop(sprintf(paste("compiled and R decode differ (seed %d, table %d, %s/%s, stop_at_err %s):",
                           "R %d rows err %s; compiled %d rows err %s; first differing row %s:\n%s\nvs\n%s"),
                     seed, k, char_enc, json_enc, sae, length(a$rows), format(a$err),
                     length(b$rows), format(b$err), if (length(i)) i[1] else "none",
                     if (length(i)) paste(deparse(a$rows[[i[1]]]), collapse = "") else "",
                     if (length(i)) paste(deparse(b$rows[[i[1]]]), collapse = "") else ""))
      }
      values <- values + sum(lengths(a$rows))
      errors <- errors + !is.null(a$err)
    }
  }
  c(values = values, errors = errors)
}

# validUTF8() of R against the check of the compiled decoder: every 1- and
# 2-byte text, and 3- and 4-byte texts on all lead and second bytes, as
# NVARCHAR values. Each text that the compiled code accepts must give the
# value of R, and R must refuse each text that the compiled code refuses
# (NUL bytes and bad UTF-8: no text of this table is valid and refused).
dec_utf8_table <- function() {
  texts <- list()
  for (a in 1:255) texts[[length(texts) + 1L]] <- as.raw(a)
  for (a in 0xC0:0xFF) for (b in c(0x00:0x40, 0x7F:0xC1, 0xFF))
    if (b != 0) texts[[length(texts) + 1L]] <- as.raw(c(a, b))
  for (a in 0xE0:0xFF) for (b in c(0x7F:0xC1)) for (c in c(0x7F, 0x80, 0xBF, 0xC0))
    texts[[length(texts) + 1L]] <- as.raw(c(a, b, c))
  for (a in 0xF0:0xF7) for (b in c(0x7F:0xC0)) for (c in c(0x80, 0xBF))
    for (d in c(0x7F, 0x80, 0xBF, 0xC0)) texts[[length(texts) + 1L]] <- as.raw(c(a, b, c, d))
  texts
}
dec_utf8_check <- function() {
  texts <- dec_utf8_table()
  # One NVARCHAR column; each text is one row.
  x <- c(dec_be32(0), dec_be32(0), dec_be32(0), dec_be32(0), dec_be32(0), dec_be32(0),
         dec_be32(2), dec_be32(0), dec_be32(1),
         dec_be32(26), dec_be32(100), dec_be32(0), dec_be32(0), dec_be32(0), dec_be32(0),
         dec_be32(0), dec_be32(0), dec_be32(0))
  bodies <- lapply(texts, function(v) {
    piece <- c(dec_le(length(v) + 2L, 2L), v)
    if (length(piece) %% 2L) piece <- c(piece, as.raw(0))
    rec <- c(as.raw(c(0, 0)), piece)
    c(dec_be32(length(rec)), rec)
  })
  # Each row that the compiled decoder gives must be the row of the R
  # decoder; each row that it leaves to R (its stop) is decoded by R anyway.
  d <- .dbos_parse(x)
  ok <- 0L; i <- 1L
  while (i <= length(bodies)) {
    r <- .Call("sw_r_dbos_rows", d, bodies, i, 1L, "latin9", "auto", PACKAGE = "smartwire")
    for (k in seq_along(r$rows)) {
      j <- i + k - 1L
      want <- .dbos_decode(d, bodies[[j]], 1L, "latin9", "C1", "auto")
      if (!identical(r$rows[[k]], want) || !identical(Encoding(r$rows[[k]]), Encoding(want)))
        stop("compiled and R UTF-8 decode differ on bytes ", paste(texts[[j]], collapse = " "))
      ok <- ok + 1L
    }
    if (is.na(r$stop)) break
    j <- r$stop
    # The compiled code refused this text: R must refuse it too.
    v <- tryCatch(.dbos_decode(d, bodies[[j]], 1L, "latin9", "C1", "auto"), error = function(e) NULL)
    if (!is.null(v)) stop("the compiled decoder refused bytes that R accepts: ",
                          paste(texts[[j]], collapse = " "))
    ok <- ok + 1L
    i <- j + 1L
  }
  ok
}
