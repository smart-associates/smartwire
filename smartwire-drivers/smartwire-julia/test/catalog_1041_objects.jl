# The test objects of the #1041 live test (names I1041_*), in the order of
# creation. Quoted names: mixed case, a reserved word, a blank and a hyphen.
# NPS refuses a double quote inside a name, so no name holds one.
const I1041_SETUP = [
    "CREATE TABLE I1041_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL," *
    " CONSTRAINT I1041_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I1041_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I1041_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x'," *
    " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER," *
    " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I1041_T_PK PRIMARY KEY (ID, CUST)," *
    " CONSTRAINT I1041_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I1041_T_FK FOREIGN KEY (PID)" *
    " REFERENCES I1041_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I1041_R (X INTEGER) DISTRIBUTE ON RANDOM",
    "CREATE TABLE \"I1041_Mixed\" (\"select\" INTEGER NOT NULL, \"Col Q-x\" VARCHAR(20) NOT NULL, \"lower_c\" INTEGER," *
    " CONSTRAINT \"i1041_mixed_fk\" FOREIGN KEY (\"select\", \"Col Q-x\") REFERENCES I1041_T (ID, CUST))" *
    " DISTRIBUTE ON (\"Col Q-x\") ORGANIZE ON (\"lower_c\")",
    "COMMENT ON TABLE I1041_T IS 'issue 1041 table'",
    "COMMENT ON COLUMN I1041_T.CUST IS 'customer''s name'",
    "CREATE VIEW I1041_V AS SELECT ID, CUST FROM I1041_T WHERE AMT > 0",
    "COMMENT ON VIEW I1041_V IS 'issue 1041 view'",
    "CREATE SYNONYM I1041_S FOR I1041_T",
    "CREATE SEQUENCE I1041_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I1041_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER" *
    " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR \$1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I1041_P(INTEGER, VARCHAR(20)) IS 'issue 1041 procedure'",
]
# Drops in an order that the foreign keys allow. Each may fail when the object is not there.
const I1041_DROPS = [
    "DROP PROCEDURE I1041_P(INTEGER, VARCHAR(20))", "DROP SEQUENCE I1041_SEQ", "DROP SYNONYM I1041_S",
    "DROP VIEW I1041_V", "DROP TABLE \"I1041_Mixed\"", "DROP TABLE I1041_R", "DROP TABLE I1041_T",
    "DROP TABLE I1041_PARENT",
]
# (kind, stored name) in the order in which the DDL can run again.
const I1041_OBJECTS = [("table", "I1041_PARENT"), ("table", "I1041_T"), ("table", "I1041_R"),
                       ("table", "I1041_Mixed"), ("view", "I1041_V"), ("synonym", "I1041_S"),
                       ("sequence", "I1041_SEQ"), ("procedure", "I1041_P")]
