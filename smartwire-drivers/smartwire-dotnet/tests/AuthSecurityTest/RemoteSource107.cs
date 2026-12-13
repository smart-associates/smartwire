using SmartAssociates.SmartWire.Protocol;

// (#107) The REMOTESOURCE rewrite changes only the option value, never text
// in a string literal, a quoted identifier, a comment or another word. Same
// cases as the JDBC RemoteSourceTest.
internal static class RemoteSource107
{
    private static void Eq(string? input, string? want)
    {
        var got = RemoteSource.Rewrite(input);
        T.Check(got == want, $"#107 rewrite({input})\n  got  {got}\n  want {want}");
    }

    public static void Run()
    {
        const string ext = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE ";
        Eq(ext + "'jdbc' DELIMITER '|') AS SELECT 1", ext + "'odbc' DELIMITER '|') AS SELECT 1");
        Eq(ext + "'JDBC')", ext + "'odbc')");
        Eq(ext + "'dotnet')", ext + "'odbc')");
        Eq(ext + "jdbc DELIMITER '|')", ext + "odbc DELIMITER '|')");
        Eq(ext + "jdbc)", ext + "odbc)");
        Eq("insert into t select * from external '/tmp/x' (a int) using (remotesource 'jdbc')",
           "insert into t select * from external '/tmp/x' (a int) using (remotesource 'odbc')");
        Eq("CREATE EXTERNAL TABLE '/tmp/x' USING (RemoteSource\n\t'Jdbc')", "CREATE EXTERNAL TABLE '/tmp/x' USING (RemoteSource\n\t'odbc')");
        Eq("SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCE 'jdbc') UNION SELECT * FROM EXTERNAL 'b' USING (REMOTESOURCE jdbc)",
           "SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCE 'odbc') UNION SELECT * FROM EXTERNAL 'b' USING (REMOTESOURCE odbc)");
        Eq(ext + "'odbc')", ext + "'odbc')");
        Eq(ext + "'python')", ext + "'python')");
        Eq(ext + "'jdbcx')", ext + "'jdbcx')");
        Eq(ext + "jdbc_x)", ext + "jdbc_x)");
        Eq(ext + "'jdbc ')", ext + "'jdbc ')");
        Eq("SELECT 'x' AS remotesource, 1 AS jdbc", "SELECT 'x' AS remotesource, 1 AS jdbc");
        Eq("UPDATE t SET note = 'REMOTESOURCE ''jdbc''' WHERE id = 1", "UPDATE t SET note = 'REMOTESOURCE ''jdbc''' WHERE id = 1");
        const string lit = "SELECT 'USING (REMOTESOURCE ''jdbc'')' FROM EXTERNAL '/tmp/x' (a int) USING (REMOTESOURCE 'odbc')";
        Eq(lit, lit);
        const string qid = "CREATE EXTERNAL TABLE \"remotesource jdbc\" ('/tmp/x') USING (REMOTESOURCE 'odbc')";
        Eq(qid, qid);
        const string cm = "-- REMOTESOURCE 'jdbc'\nCREATE EXTERNAL TABLE '/x' USING (REMOTESOURCE 'odbc') /* remotesource jdbc */ AS SELECT 1";
        Eq(cm, cm);
        // Batch B1: NPS block comments nest. The word inside the nested comment stays a comment; the
        // option after the comment is still rewritten.
        const string nested = "/* a /* b */ remotesource jdbc */ CREATE EXTERNAL TABLE '/x' USING (REMOTESOURCE ";
        Eq(nested + "'jdbc') AS SELECT 1", nested + "'odbc') AS SELECT 1");
        const string nestedOnly = "CREATE EXTERNAL TABLE '/x' USING (DELIMITER '|') /* a /* b */ REMOTESOURCE 'jdbc' */ AS SELECT 1";
        Eq(nestedOnly, nestedOnly);
        Eq("SELECT * FROM EXTERNAL 'a' WHERE my_remotesource 'jdbc'", "SELECT * FROM EXTERNAL 'a' WHERE my_remotesource 'jdbc'");
        Eq("SELECT t.remotesource FROM EXTERNAL 'a' (remotesource varchar(9))", "SELECT t.remotesource FROM EXTERNAL 'a' (remotesource varchar(9))");
        Eq("SELECT remotesource.jdbc FROM EXTERNAL 'a'", "SELECT remotesource.jdbc FROM EXTERNAL 'a'");
        Eq("SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCEjdbc)", "SELECT * FROM EXTERNAL 'a' USING (REMOTESOURCEjdbc)");
        Eq("CREATE EXTERNAL TABLE 'a USING (REMOTESOURCE 'jdbc'", "CREATE EXTERNAL TABLE 'a USING (REMOTESOURCE 'jdbc'");
        Eq("CREATE EXTERNAL /* REMOTESOURCE 'jdbc'", "CREATE EXTERNAL /* REMOTESOURCE 'jdbc'");
        Eq(null, null);
    }
}
