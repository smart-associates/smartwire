#!/usr/bin/env Rscript
# Live test (#1018) of the catalog API and the DDL reconstruction on real
# appliances, with the plain driver files (no package needed):
#   1. Make the test objects I1018_*: two tables with keys, NOT NULL,
#      DEFAULT, DISTRIBUTE ON and ORGANIZE ON, a RANDOM table, a table with
#      quoted names, a view, a sequence, a synonym and a procedure.
#   2. List them with each sw_* function; check the values.
#   3. Render the DDL of each object. Compare it with the DDL of the Python
#      reference reader (packaging/catalog_queries.py with the Python
#      driver of this repository) when python3 can run it.
#   4. Run the DDL under new names (I1018_*_COPY) and compare the catalog
#      rows of the copy with the rows of the original.
#   5. Drop every test object, also after a failure.
# Small statements only: NPS 7.2 restarts when a client closes its socket
# while a statement runs, so every statement runs to its end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/catalog_1018_live.R
# Exit codes: 0 = pass on every host; 1 = a check failed; 2 = not set up.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/catalog.R"))

hosts <- trimws(strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]])
hosts <- hosts[nzchar(hosts)]
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
port <- as.integer(Sys.getenv("SMARTWIRE_TEST_PORT", "5480"))
if (!length(hosts) || user == "" || pass == "" || db == "") {
  cat("SKIP: set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}

failed <- 0L
refused <- character(0)
check <- function(label, what, ok, detail = "") {
  if (!isTRUE(ok)) failed <<- failed + 1L
  cat(if (isTRUE(ok)) "ok  " else "FAIL", label, what, detail, "\n")
}

SETUP <- list(
  parent = "CREATE TABLE I1018_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL,
    CONSTRAINT I1018_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I1018_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
  t = "CREATE TABLE I1018_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x',
    AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER,
    NOTE NATIONAL CHARACTER VARYING(30), FLAG BOOLEAN DEFAULT FALSE, B BYTEINT, S SMALLINT NOT NULL DEFAULT 7,
    G BIGINT, F DOUBLE PRECISION, R REAL, D DATE DEFAULT CURRENT_DATE, TM TIME, C CHAR(3) DEFAULT 'ab',
    NC NCHAR(4), VB VARBINARY(16),
    CONSTRAINT I1018_T_PK PRIMARY KEY (ID, CUST), CONSTRAINT I1018_T_UQ UNIQUE (AMT, CREATED),
    CONSTRAINT I1018_T_FK FOREIGN KEY (PID) REFERENCES I1018_PARENT (ID) ON DELETE CASCADE)
    DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
  r = "CREATE TABLE I1018_R (X INTEGER) DISTRIBUTE ON RANDOM",
  # Quoted names: mixed case, a reserved word, a space and a hyphen, and a
  # foreign key of two columns.
  mixed = paste0('CREATE TABLE "I1018_Mixed" ("select" INTEGER NOT NULL, "Col Q-x" VARCHAR(20) NOT NULL, ',
                 '"lower_c" INTEGER, CONSTRAINT "i1018_mixed_fk" FOREIGN KEY ("select", "Col Q-x") ',
                 'REFERENCES I1018_T (ID, CUST)) DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")'),
  tcomment = "COMMENT ON TABLE I1018_T IS 'issue 1018 table'",
  ccomment = "COMMENT ON COLUMN I1018_T.CUST IS 'customer''s name'",
  view = "CREATE VIEW I1018_V AS SELECT ID, CUST FROM I1018_T WHERE AMT > 0",
  vcomment = "COMMENT ON VIEW I1018_V IS 'issue 1018 view'",
  seq = "CREATE SEQUENCE I1018_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
  syn = "CREATE SYNONYM I1018_S FOR I1018_T",
  proc = paste0("CREATE OR REPLACE PROCEDURE I1018_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER ",
                "LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC"),
  pcomment = "COMMENT ON PROCEDURE I1018_P(INTEGER, VARCHAR(20)) IS 'issue 1018 procedure'")
PROC_ARGS <- "(INTEGER, CHARACTER VARYING(20))"
# Dependants first; the copies first of all.
DROPS <- c("DROP SYNONYM I1018_S_COPY", "DROP SYNONYM I1018_S", "DROP VIEW I1018_V_COPY", "DROP VIEW I1018_V",
           "DROP PROCEDURE I1018_P_COPY(INTEGER, VARCHAR(20))", "DROP PROCEDURE I1018_P(INTEGER, VARCHAR(20))",
           "DROP SEQUENCE I1018_SEQ_COPY", "DROP SEQUENCE I1018_SEQ",
           'DROP TABLE "I1018_Mixed_COPY"', 'DROP TABLE "I1018_Mixed"',
           "DROP TABLE I1018_T_COPY", "DROP TABLE I1018_T", "DROP TABLE I1018_PARENT_COPY",
           "DROP TABLE I1018_PARENT", "DROP TABLE I1018_R_COPY", "DROP TABLE I1018_R")
TABLES <- c("I1018_PARENT", "I1018_T", "I1018_R", "I1018_Mixed")
# A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as
# the CREATE wrote it: the rendered DDL quotes it.
VOLATILE <- c("objid", "createdate", "schemaid", "proceduresignature")

connect <- function(host) {
  try_once <- function() sw_connect(host, db, user, pass, port = port)
  tryCatch(try_once(), error = function(e) {
    # Many agents share the lab: one wait and one retry on a refused socket.
    if (!grepl("refused", conditionMessage(e), ignore.case = TRUE)) stop(e)
    cat("connection refused; one retry in 60 s\n")
    Sys.sleep(60)
    try_once()
  })
}

# The objects of the plan of the DDL round trip: kind, name, extra arguments.
plan_of <- function(created) {
  p <- lapply(intersect(c("I1018_PARENT", "I1018_T", "I1018_R", "I1018_Mixed"), created),
              function(n) list(kind = "table", name = n))
  if ("I1018_V" %in% created) p <- c(p, list(list(kind = "view", name = "I1018_V")))
  if ("I1018_P" %in% created) p <- c(p, list(list(kind = "procedure", name = "I1018_P", arguments = PROC_ARGS)))
  if ("I1018_SEQ" %in% created) p <- c(p, list(list(kind = "sequence", name = "I1018_SEQ")))
  if ("I1018_S" %in% created) p <- c(p, list(list(kind = "synonym", name = "I1018_S")))
  p
}

ddl_of <- function(con, o, schema, name = o$name) {
  args <- list(con, o$kind, name, schema = schema, database = db)
  if (!is.null(o$arguments)) args$arguments <- o$arguments
  do.call(sw_ddl_statements, args)
}

# A copy under a new name: each quoted I1018 name gets the suffix _COPY.
# Unquoted names (the text of a view or a procedure) stay as they are.
copy_ddl <- function(stmts) {
  vapply(stmts, function(s) {
    m <- gregexpr('"[Ii]1018_[^"]*"', s)
    hits <- regmatches(s, m)[[1]]
    if (!length(hits)) return(s)
    rest <- regmatches(s, m, invert = TRUE)[[1]]
    new <- paste0(substr(hits, 1L, nchar(hits) - 1L), '_COPY"')
    paste(c(rbind(rest[-length(rest)], new), rest[length(rest)]), collapse = "")
  }, "", USE.NAMES = FALSE)
}
uncopy <- function(x) if (is.character(x)) gsub("_COPY", "", x, fixed = TRUE) else x

# The catalog rows of one object, without the values that a re-create
# changes, and with the copy names mapped back.
snapshot <- function(con, kind, name, schema) {
  p <- list(database = db, schema = schema)
  q <- function(key, ...) {
    df <- do.call(sw_catalog_query, c(list(con, key), p, list(...)))
    df <- df[, setdiff(names(df), VOLATILE), drop = FALSE]
    df[] <- lapply(df, uncopy)
    df
  }
  switch(kind,
    table = c(list(table = q("table", relation = name), columns = q("columns", relation = name)),
              lapply(c(distribution_columns = "distribution_columns", organize_columns = "organize_columns",
                       primary_key = "primary_key", unique_keys = "unique_keys",
                       foreign_keys = "foreign_keys", referencing_keys = "referencing_keys"),
                     function(k) q(k, relation = name))),
    view = list(view = q("view", view = name), columns = q("columns", relation = name)),
    procedure = list(procedure = q("procedure_definition", procedure = name, arguments = PROC_ARGS)),
    synonym = list(synonym = q("synonym", synonym = name)),
    sequence = list(sequence = {
      df <- sw_catalog_query(con, "sequence_attributes", database = db, schema = schema, sequence = name)
      df[] <- lapply(df, uncopy)
      df
    }))
}

# The DDL of the Python reference reader for the same objects, or NULL with
# the reason when python3 or the reference cannot run here.
PY <- '
import json, os, sys
root = sys.argv[1]
sys.path.insert(0, os.path.join(root, "packaging"))
sys.path.insert(0, os.path.join(root, "smartwire-drivers", "smartwire-python", "driver-src"))
import catalog_queries as cq
import smartwire
conn = smartwire.connect(host=os.environ["SW1018_HOST"], port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                         database=os.environ["SMARTWIRE_TEST_DB"], user=os.environ["SMARTWIRE_TEST_USER"],
                         password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40)
conn.autocommit = True
cur = conn.cursor()
doc = cq.load()
cur.execute("SELECT version()")
version = cq.parse_version(cur.fetchall()[0][0])
def fetch(key, params):
    sql, values = cq.build(cq.query(doc, key, version), params)
    cur.execute(sql, tuple(values)) if values else cur.execute(sql)
    names = [d[0].lower() for d in cur.description]
    return cq.check_rows(cq.query(doc, key, version), [dict(zip(names, r)) for r in cur.fetchall()])
out = {}
for item in json.loads(os.environ["SW1018_PLAN"]):
    params = {"database": os.environ["SMARTWIRE_TEST_DB"], "schema": os.environ["SW1018_SCHEMA"]}
    own = {"table": "relation", "view": "view", "procedure": "procedure", "synonym": "synonym", "sequence": "sequence"}
    params[own[item["kind"]]] = item["name"]
    if item.get("arguments"):
        params["arguments"] = item["arguments"]
    out[item["name"]] = cq.render_ddl(doc, item["kind"], version, params, fetch)
conn.close()
print(json.dumps(out))
'
python_ddl <- function(host, schema, plan) {
  root <- normalizePath(file.path(here, "..", ".."), mustWork = FALSE)
  if (!file.exists(file.path(root, "packaging", "catalog_queries.py")))
    return(list(skip = "packaging/catalog_queries.py is not here"))
  if (!nzchar(Sys.which("python3"))) return(list(skip = "python3 is not on the PATH"))
  js <- paste0("[", paste(vapply(plan, function(o) sprintf('{"kind": "%s", "name": "%s"%s}', o$kind, o$name,
    if (is.null(o$arguments)) "" else sprintf(', "arguments": "%s"', o$arguments)), ""), collapse = ", "), "]")
  f <- tempfile(fileext = ".py")
  writeLines(PY, f)
  on.exit(unlink(f))
  old <- Sys.getenv(c("SW1018_HOST", "SW1018_SCHEMA", "SW1018_PLAN"), unset = NA)
  Sys.setenv(SW1018_HOST = host, SW1018_SCHEMA = schema, SW1018_PLAN = js)
  on.exit(for (k in names(old)) if (is.na(old[[k]])) Sys.unsetenv(k) else do.call(Sys.setenv, as.list(old[k])),
          add = TRUE)
  out <- suppressWarnings(system2("python3", c(f, shQuote(root)), stdout = TRUE, stderr = TRUE))
  status <- attr(out, "status")
  if (!is.null(status) && status != 0L)
    return(list(error = paste(tail(out, 3), collapse = " | ")))
  list(ddl = .sw_json(paste(out, collapse = "\n")))
}

run_host <- function(hi, host) {
  label <- sprintf("host%d:", hi)
  con <- connect(host)
  closed <- FALSE
  run <- function(sql) sw_execute(con, sql)
  drop_all <- function() for (q in DROPS)
    tryCatch(run(q), smartwire_error = function(e) NULL)  # not there: nothing to drop
  on.exit({
    if (!closed) {
      drop_all()
      left <- sw_query(con, "SELECT count(*) AS n FROM _v_object_data WHERE objname LIKE 'I1018%'")$N
      check(label, "every test object dropped", identical(left, "0"), paste(left, "left"))
      sw_close(con)
    }
  }, add = TRUE)
  version <- sw_nps_version(con)
  label <- sprintf("host%d NPS %s:", hi, paste(version[1:2], collapse = "."))
  check(label, "sw_nps_version", length(version) >= 2L && version[1] %in% c(7L, 11L),
        paste(version, collapse = "."))
  drop_all()
  created <- character(0)
  object_of <- c(parent = "I1018_PARENT", t = "I1018_T", r = "I1018_R", mixed = "I1018_Mixed",
                 view = "I1018_V", seq = "I1018_SEQ", syn = "I1018_S", proc = "I1018_P")
  for (k in names(SETUP)) {
    ok <- tryCatch({ run(SETUP[[k]]); TRUE }, smartwire_error = function(e) conditionMessage(e))
    if (isTRUE(ok)) {
      if (k %in% names(object_of)) created <- c(created, object_of[[k]])
    } else if (grepl("permission denied|not authorized|privilege", ok, ignore.case = TRUE)) {
      refused <<- c(refused, sprintf("%s %s: %s", label, k, ok))
      cat("SKIP", label, k, "refused by the server:", ok, "\n")
    } else {
      check(label, paste("setup", k), FALSE, ok)
    }
  }
  sess <- .sw_cat_session(con)
  schema <- sess$schema
  check(label, "current database", identical(sess$database, db))

  # ---- the list functions
  dbs <- sw_databases(con, sw_like_escape(db))
  check(label, "sw_databases", identical(dbs$database, db))
  check(label, "sw_schemas", identical(sw_schemas(con, sw_like_escape(schema))$schema, schema))
  tabs <- sw_tables(con, "I1018%", schema_pattern = schema)
  want_tabs <- sort(intersect(TABLES, created))
  check(label, "sw_tables", identical(sort(tabs$tablename), want_tabs) && all(tabs$objtype == "TABLE"),
        paste(tabs$tablename, collapse = ","))
  tabs_all <- sw_tables(con, "I1018%", schema_pattern = schema, all_databases = TRUE)
  check(label, "sw_tables(all_databases = TRUE)",
        identical(sort(tabs_all$tablename), want_tabs) && all(tabs_all$database == db))
  t1 <- sw_tables(con, sw_like_escape("I1018_T"), schema_pattern = schema)
  check(label, "LIKE escape: I1018\\_T is exact", identical(t1$tablename, "I1018_T"))
  # "I1018_R": an unescaped '_' after I1018 matches any one character.
  t2 <- sw_tables(con, "I1018_R", schema_pattern = schema)
  check(label, "sw_tables with a pattern", identical(t2$tablename, "I1018_R"))
  check(label, "table description", identical(tabs$description[tabs$tablename == "I1018_T"], "issue 1018 table"))
  cols <- sw_columns(con, "I1018_T")
  check(label, "sw_columns (current schema)",
        identical(cols$attname[1:6], c("ID", "CUST", "AMT", "CREATED", "PID", "NOTE")) &&
          identical(cols$format_type[3], "NUMERIC(12,3)") && grepl("'x'", cols$coldefault[2]) &&
          identical(cols$coldefault[3], "0") && identical(cols$description[2], "customer's name"),
        paste(cols$attname, cols$format_type, cols$attnotnull, cols$coldefault, sep = "/", collapse = " "))
  check(label, "attnotnull is a true value only where NOT NULL",
        identical(vapply(cols$attnotnull, .sw_cat_is_true, TRUE, USE.NAMES = FALSE),
                  cols$attname %in% c("ID", "CUST", "S")))
  mixed <- sw_columns(con, "I1018_Mixed", schema = schema, database = db)
  check(label, "sw_columns of quoted names", identical(mixed$attname, c("select", "Col Q-x", "lower_c")))
  e <- tryCatch(sw_columns(con, "I1018_NONE", schema = schema), error = function(e) e)
  check(label, "sw_columns of a missing table is smartwire_not_found", inherits(e, "smartwire_not_found"))
  e <- tryCatch(sw_keys(con, "I1018_NONE", schema = schema), error = function(e) e)
  check(label, "sw_keys of a missing table is smartwire_not_found", inherits(e, "smartwire_not_found"))
  k <- sw_keys(con, "I1018_T", schema = schema)
  check(label, "sw_keys primary key", identical(k$primary_key$attname, c("ID", "CUST")) &&
          all(k$primary_key$constraintname == "I1018_T_PK"))
  check(label, "sw_keys unique key", identical(k$unique_keys$attname, c("AMT", "CREATED")))
  check(label, "sw_keys foreign key", identical(k$foreign_keys$pkrelation, "I1018_PARENT") &&
          identical(k$foreign_keys$del_type, "CASCADE"))
  check(label, "sw_keys referencing keys", identical(sort(unique(k$referencing_keys$constraintname)),
                                                     "i1018_mixed_fk"))
  kr <- sw_keys(con, "I1018_R", schema = schema)
  check(label, "sw_keys of a table with no key: empty lists",
        all(vapply(kr, nrow, 0L) == 0L) && identical(names(kr), .SW_CAT_KEY_QUERIES))
  v <- sw_views(con, "I1018%", schema_pattern = schema)
  check(label, "sw_views", identical(v$viewname, intersect("I1018_V", created)) &&
          identical(v$description, rep("issue 1018 view", nrow(v))))
  check(label, "sw_views(all_databases = TRUE)",
        identical(sw_views(con, "I1018%", schema_pattern = schema, all_databases = TRUE)$viewname, v$viewname))
  s <- sw_sequences(con, "I1018%", schema_pattern = schema)
  check(label, "sw_sequences", identical(s$seqname, intersect("I1018_SEQ", created)))
  y <- sw_synonyms(con, "I1018%", schema_pattern = schema)
  check(label, "sw_synonyms", identical(y$synonym_name, intersect("I1018_S", created)) &&
          identical(y$refobjname, rep("I1018_T", nrow(y))))
  p <- sw_procedures(con, "I1018%", schema_pattern = schema)
  check(label, "sw_procedures", identical(p$procedure, intersect("I1018_P", created)) &&
          identical(p$arguments, rep(PROC_ARGS, nrow(p))))

  # ---- DDL
  plan <- plan_of(created)
  ddl <- list()
  for (o in plan) {
    ddl[[o$name]] <- tryCatch(ddl_of(con, o, schema), error = function(e) {
      check(label, paste("DDL", o$kind, o$name), FALSE, conditionMessage(e))
      NULL
    })
  }
  cat(sprintf("---- %s rendered DDL\n%s\n----\n", label, paste(unlist(ddl), collapse = "\n")))
  td <- paste(ddl[["I1018_T"]], collapse = "\n")
  check(label, "table DDL has the clauses",
        grepl('"CUST" CHARACTER VARYING(20) DEFAULT', td, fixed = TRUE) && grepl("NOT NULL", td, fixed = TRUE) &&
          grepl('DISTRIBUTE ON ("CUST", "ID")', td, fixed = TRUE) &&
          grepl('ORGANIZE ON ("CREATED", "AMT")', td, fixed = TRUE) &&
          grepl('PRIMARY KEY ("ID", "CUST")', td, fixed = TRUE) && grepl("ON DELETE CASCADE", td, fixed = TRUE))
  check(label, "RANDOM table DDL", any(grepl("DISTRIBUTE ON RANDOM;", ddl[["I1018_R"]], fixed = TRUE)))
  e <- tryCatch(sw_ddl(con, "table", "I1018_NONE", schema = schema), error = function(e) e)
  check(label, "DDL of a missing table is smartwire_not_found", inherits(e, "smartwire_not_found"))
  e <- tryCatch(sw_ddl(con, "table", "I1018_V", schema = schema), error = function(e) e)
  check(label, "table DDL of a view is refused", inherits(e, "smartwire_not_found"))

  # ---- the same DDL as the Python reference reader
  py <- python_ddl(host, schema, plan)
  if (!is.null(py$skip)) {
    cat("SKIP", label, "Python reference comparison:", py$skip, "\n")
  } else if (!is.null(py$error)) {
    check(label, "Python reference ran", FALSE, py$error)
  } else {
    for (o in plan)
      check(label, paste("DDL equals the Python reference:", o$kind, o$name),
            identical(unlist(py$ddl[[o$name]]), ddl[[o$name]]))
  }

  # ---- run the DDL under new names; compare the catalog rows
  before <- lapply(plan, function(o) snapshot(con, o$kind, o$name, schema))
  for (o in plan) {
    stmts <- copy_ddl(ddl[[o$name]])
    ok <- tryCatch({ for (st in stmts) run(st); TRUE }, smartwire_error = function(e) conditionMessage(e))
    check(label, paste("copy DDL runs:", o$kind, o$name), isTRUE(ok), if (!isTRUE(ok)) ok else "")
  }
  for (i in seq_along(plan)) {
    o <- plan[[i]]
    cp <- paste0(o$name, "_COPY")
    after <- tryCatch(snapshot(con, o$kind, cp, schema), error = function(e) conditionMessage(e))
    same <- identical(before[[i]], after)
    detail <- if (same) "" else paste(capture.output(str(list(before = before[[i]], after = after))), collapse = " ")
    check(label, paste("catalog rows of the copy equal the original:", o$kind, o$name), same, substr(detail, 1, 600))
    d2 <- tryCatch(uncopy(ddl_of(con, o, schema, cp)), error = function(e) conditionMessage(e))
    check(label, paste("DDL of the copy equals the original:", o$kind, o$name), identical(d2, ddl[[o$name]]))
  }

  # ---- the DBI methods use the same reader (an installed package only)
  if (requireNamespace("DBI", quietly = TRUE) && requireNamespace("smartwire", quietly = TRUE) &&
      "sw_catalog_query" %in% getNamespaceExports("smartwire")) {
    dcon <- DBI::dbConnect(smartwire::Smartwire(), host = host, dbname = db, user = user, password = pass,
                           port = port)
    lt <- DBI::dbListTables(dcon)
    check(label, "DBI dbListTables", all(c(intersect(TABLES, created), intersect("I1018_V", created)) %in% lt))
    check(label, "DBI dbExistsTable", DBI::dbExistsTable(dcon, "I1018_T") && DBI::dbExistsTable(dcon, "I1018_V") &&
            !DBI::dbExistsTable(dcon, "I1018_t") && !DBI::dbExistsTable(dcon, "I1018_NONE"))
    check(label, "sw_tables on a DBI connection",
          identical(sort(setdiff(smartwire::sw_tables(dcon, "I1018%", schema_pattern = schema)$tablename,
                                 paste0(TABLES, "_COPY"))), want_tabs))
    DBI::dbDisconnect(dcon)
  } else {
    cat("SKIP", label, "DBI checks: the installed smartwire package has no catalog API\n")
  }

  drop_all()
  left <- sw_query(con, "SELECT count(*) AS n FROM _v_object_data WHERE objname LIKE 'I1018%'")$N
  check(label, "every test object dropped", identical(left, "0"), paste(left, "left"))
  sw_close(con)
  closed <- TRUE
}

for (hi in seq_along(hosts)) {
  tryCatch(run_host(hi, hosts[hi]), error = function(e) {
    failed <<- failed + 1L
    cat("FAIL host", hi, "run:", conditionMessage(e), "\n")
  })
}
if (length(refused)) cat("refused by the server (privileges):\n", paste(" ", refused, collapse = "\n"), "\n")
if (failed) {
  cat(failed, "checks failed\n")
  quit(status = 1)
}
cat("all live checks passed\n")
