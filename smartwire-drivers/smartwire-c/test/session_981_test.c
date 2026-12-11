/*
 * Regression test for #981 (session settings, docs/session-settings.md).
 *
 * Part A runs the resolve step with no network: the catalog, the four
 * sources and their precedence, every value type, the quoting of a string,
 * the site catalog (a row switched off, a row added, bad rows), and the
 * trust and parse checks of the files.
 *
 * Part B connects to a forked fake appliance and reads back what the
 * client sent: the SET statements in rule_order after the bootstrap, no
 * extra statement when nothing is given, a failed SET that fails the
 * connect and closes the socket, a bad value that opens no socket, and an
 * old struct size that never reads the new field.
 *
 * Unity build: the test calls the static functions of smartwire.c.
 */
#define _GNU_SOURCE
#define SMARTWIRE_NO_TLS
#include "../src/smartwire.c"
#include <arpa/inet.h>
#include <assert.h>
#include <sys/wait.h>

static int failures;
#define CHECK(cond, ...) do { int ok_ = (cond); \
    if (ok_) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static char dir[64];
static char err[2048];

static void write_file(const char *path, const char *text, mode_t mode)
{
    unlink(path);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(fd >= 0);
    assert(write(fd, text, strlen(text)) == (ssize_t)strlen(text));
    close(fd);
    assert(chmod(path, mode) == 0);
}

static char *path_of(const char *name)
{
    static char p[4][256];
    static int k;
    k = (k + 1) % 4;
    snprintf(p[k], sizeof p[k], "%s/%s", dir, name);
    return p[k];
}

/* Remove every SMARTWIRE_SESSION_* variable of the test environment. */
static void clear_env(void)
{
    for (;;) {
        char name[256] = "";
        for (char **ep = environ; *ep; ep++)
            if (strncmp(*ep, "SMARTWIRE_SESSION_", 18) == 0) {
                snprintf(name, sizeof name, "%.*s", (int)(strchr(*ep, '=') - *ep), *ep);
                break;
            }
        if (!name[0]) return;
        unsetenv(name);
    }
    /* No machine or user file unless a test names one. */
}

static void no_files(void)
{
    clear_env();
    setenv("SMARTWIRE_SESSION_MACHINE_FILE", "", 1);
    setenv("SMARTWIRE_SESSION_USER_FILE", "", 1);
}

static sw_sres S;

/* Resolve for host h1, port 5480, database DB. 0 or -1. */
static int res(const char *const *pairs)
{
    sw_sres_free(&S);
    err[0] = 0;
    return sw_session_resolve("h1", 5480, "DB", pairs, &S, err, sizeof err);
}

static const sw_spick *pick(const char *name)
{
    const sw_srow *r = sw_slookup(&S, name);       /* a name or an alias */
    for (int i = 0; r && i < S.npicks; i++)
        if (S.picks[i].row == r) return &S.picks[i];
    return NULL;
}

static const char *lit(const char *name)
{
    const sw_spick *p = pick(name);
    return p ? p->lit : "(none)";
}

static const char *src(const char *name)
{
    const sw_spick *p = pick(name);
    return p ? p->source : "(none)";
}

/* One value through the connection source: the literal, or NULL (err). */
static const char *one(const char *name, const char *value)
{
    const char *const pairs[] = { name, value, NULL };
    return res(pairs) == 0 ? lit(name) : NULL;
}

static void value_ok(const char *name, const char *value, const char *want)
{
    const char *got = one(name, value);
    CHECK(got && strcmp(got, want) == 0, "%s = [%s] gives the literal %s (got %s; %s)",
          name, value, want, got ? got : "(error)", got ? "" : err);
}

static void value_bad(const char *name, const char *value, const char *needle)
{
    const char *got = one(name, value);
    CHECK(!got && strstr(err, needle) && strstr(err, "(from smartwire_opts.session)"),
          "%s = [%.40s] is refused with '%s' (got %s: %s)", name, value, needle,
          got ? got : "(error)", err);
}

static void part_a_values(void)
{
    no_files();
    CHECK(res(NULL) == 0 && S.npicks == 0, "nothing given: no setting (%s)", err);

    /* names and aliases */
    value_ok("Time-Zone", "UTC", "'UTC'");
    value_ok(" timezone ", "utc", "'UTC'");
    value_ok("application.name", "etl", "'etl'");
    value_bad("no_such_setting", "1", "unknown session setting 'no_such_setting'");
    value_bad("datestyle", "ISO", "session setting 'datestyle' is not enabled: ");
    {
        const char *const twice[] = { "time_zone", "UTC", "timezone", "UTC", NULL };
        CHECK(res(twice) == -1 && strstr(err, "session setting 'time_zone' is given twice in "
                                         "smartwire_opts.session (as 'time_zone' and 'timezone')"),
              "a name and its alias in one source: refused (%s)", err);
        const char *const nullv[] = { "priority", NULL, NULL };
        CHECK(res(nullv) == -1 && strstr(err, "the value is NULL"), "a NULL value: refused (%s)", err);
    }

    /* bool */
    value_ok("serializable", "On", "TRUE");
    value_ok("enable_seqscan", " no ", "FALSE");
    value_ok("enable_seqscan", "1", "TRUE");
    value_bad("enable_seqscan", "maybe", "is not true/false/on/off/1/0/yes/no");

    /* int */
    value_ok("inlist_threshold", "+5", "5");
    value_ok("inlist_threshold", " 2147483647 ", "2147483647");
    value_bad("inlist_threshold", "1", "is less than the minimum");
    value_bad("inlist_threshold", "2147483648", "is more than the maximum");
    value_bad("inlist_threshold", "99999999999999999999", "does not fit in a 64-bit integer");
    value_bad("inlist_threshold", "5.0", "is not a decimal integer");
    value_bad("inlist_threshold", "0x10", "is not a decimal integer");
    value_bad("inlist_threshold", "", "is not a decimal integer");
    value_bad("inlist_threshold", "0000000000000000000000000000000000000000000000000000000000000000005",
              "characters is too long for a number");
    value_ok("query_timeout", "600", "600");
    CHECK(pick("query_timeout") && pick("query_timeout")->ival == 600, "query_timeout keeps 600 s");
    value_bad("statement_timeout", "2147484", "is more than the maximum");
    value_bad("query_timeout", "-1", "is less than the minimum");

    /* number (9.3, 9.9.5) */
    value_ok("factrel_size_threshold", "1000", "1000");
    value_ok("factrel_size_threshold", "+1.5e20", "1.5e20");
    value_ok("factrel_size_threshold", "1e15", "1e15");
    value_ok("factrel_size_threshold", "2500.5", "2.5005e3");
    value_ok("factrel_size_threshold", "123456789012345", "123456789012345");
    value_ok("factrel_size_threshold", "1234.", "1234");
    value_bad("factrel_size_threshold", "999.99", "is less than the minimum");
    value_bad("factrel_size_threshold", "1e999", "is not a finite number");
    value_bad("factrel_size_threshold", "inf", "is not a decimal number");
    value_bad("factrel_size_threshold", "nan", "is not a decimal number");
    value_bad("factrel_size_threshold", "1,5", "is not a decimal number");
    value_bad("factrel_size_threshold", "1e", "is not a decimal number");
    value_bad("factrel_size_threshold", ".", "is not a decimal number");

    /* enum */
    value_ok("priority", "low", "LOW");
    value_ok("priority", " Critical ", "CRITICAL");
    value_bad("priority", "urgent", "is not one of LOW, NORMAL, HIGH, CRITICAL");
    value_bad("priority", "low; drop table t", "is not one of");

    /* string: never trimmed, the quote doubled, printable ASCII only */
    value_ok("client_application_name", " a ", "' a '");
    value_ok("client_application_name", "x'; DROP TABLE t; --", "'x''; DROP TABLE t; --'");
    value_bad("client_application_name", "a\x01" "b", "only printable ASCII (0x20..0x7E)");
    value_bad("client_application_name", "caf\xc3\xa9", "only printable ASCII (0x20..0x7E)");
    {
        char big[600];
        memset(big, 'a', 512); big[512] = 0;
        CHECK(one("client_user_id", big) && strlen(lit("client_user_id")) == 514,
              "a string of 512 characters (the maximum) is accepted");
        big[512] = 'a'; big[513] = 0;
        value_bad("client_user_id", big, "513 characters is more than the maximum 512");
    }

    /* timezone (9.3) */
    value_ok("time_zone", "europe/warsaw", "'Europe/Warsaw'");
    value_ok("time_zone", "Etc/utc", "'Etc/UTC'");
    value_bad("time_zone", "+05:30", "is an offset");
    value_bad("time_zone", "GMT+5", "is an offset");
    value_bad("time_zone", "Etc/GMT-3", "is an offset");
    value_bad("time_zone", "utc+1", "is an offset");
    value_bad("time_zone", "5", "is an offset");
    value_bad("time_zone", "Mars/Olympus_Mons", "is not a time zone name that this client knows");
    value_bad("time_zone", "Europe/Warsaw'", "is not a time zone name that this client knows");
}

static void part_a_sources(void)
{
    char *mf = path_of("machine.conf"), *uf = path_of("user.conf");
    clear_env();
    setenv("SMARTWIRE_SESSION_MACHINE_FILE", mf, 1);
    setenv("SMARTWIRE_SESSION_USER_FILE", uf, 1);
    sw_machine_owner_uid = geteuid();     /* this test owns the machine file */
    write_file(mf, "# machine\n[default]\npriority = low\ntime_zone = UTC\n"
                   "inlist_threshold = 7\n\n[other:5480/DB]\npriority = critical\n"
                   "[h1:5481/DB]\npriority = critical\n", 0644);
    write_file(uf, "; user\n[default]\npriority = normal\ninlist_threshold = 8\n", 0600);
    setenv("SMARTWIRE_SESSION_PRIORITY", "high", 1);
    const char *const conn[] = { "priority", "critical", NULL };
    CHECK(res(conn) == 0 && strcmp(lit("priority"), "CRITICAL") == 0 &&
          strcmp(src("priority"), "smartwire_opts.session") == 0,
          "the connection wins over the environment (%s from %s; %s)", lit("priority"), src("priority"), err);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "HIGH") == 0 &&
          strcmp(src("priority"), "environment SMARTWIRE_SESSION_*") == 0,
          "the environment wins over the user file (%s from %s; %s)", lit("priority"), src("priority"), err);
    unsetenv("SMARTWIRE_SESSION_PRIORITY");
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "NORMAL") == 0 && strstr(src("priority"), "user file ") &&
          strcmp(lit("inlist_threshold"), "8") == 0 && strcmp(lit("time_zone"), "'UTC'") == 0 &&
          strstr(src("time_zone"), "machine file ") && strstr(src("time_zone"), "[default]"),
          "the user file wins over the machine file, setting by setting (%s from %s; %s)",
          lit("priority"), src("priority"), err);
    setenv("SMARTWIRE_SESSION_USER_FILE", "", 1);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "an empty SMARTWIRE_SESSION_USER_FILE switches the user file off (%s; %s)", lit("priority"), err);
    setenv("SMARTWIRE_SESSION_USER_FILE", uf, 1);

    /* the environment name is normalised; the path variables are no settings */
    setenv("SMARTWIRE_SESSION_Client-Application-Name", "envapp", 1);
    CHECK(res(NULL) == 0 && strcmp(lit("client_application_name"), "'envapp'") == 0,
          "SMARTWIRE_SESSION_Client-Application-Name is client_application_name (%s; %s)",
          lit("client_application_name"), err);
    setenv("SMARTWIRE_SESSION_APPLICATION_NAME", "twice", 1);
    CHECK(res(NULL) == -1 && strstr(err, "is given twice in environment SMARTWIRE_SESSION_*"),
          "a name and its alias in the environment: refused (%s)", err);
    unsetenv("SMARTWIRE_SESSION_APPLICATION_NAME");
    unsetenv("SMARTWIRE_SESSION_Client-Application-Name");
    setenv("SMARTWIRE_SESSION_NO_SUCH", "1", 1);
    CHECK(res(NULL) == -1 && strstr(err, "unknown session setting 'NO_SUCH' (from environment SMARTWIRE_SESSION_*)"),
          "an unknown environment name: refused (%s)", err);
    unsetenv("SMARTWIRE_SESSION_NO_SUCH");

    /* the target section wins over [default]; alias in the target is no error */
    write_file(uf, "[default]\ntime_zone = UTC\n[ H1:5480/db ]\ntimezone = Europe/Warsaw\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("time_zone"), "'Europe/Warsaw'") == 0 &&
          strstr(src("time_zone"), "[ H1:5480/db ]"),
          "[host:port/database] wins over [default], case-insensitive (%s from %s; %s)",
          lit("time_zone"), src("time_zone"), err);
    write_file(uf, "[default]\n[h1:5480/DB]\npriority = low\n\n[H1:5480/db]\npriority = high\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "sections [h1:5480/DB] (line 2) and [H1:5480/db] (line 5) "
                                    "both match this connection"),
          "two sections for one target: refused with both lines (%s)", err);
    write_file(uf, "[default]\ntime_zone = UTC\ntimezone = UTC\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "is given twice in user file ") && strstr(err, "[default]"),
          "a name and its alias in one section: refused (%s)", err);

    /* parse errors give the path and the line */
    write_file(uf, "priority = low\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "line 1: no [section] header before it") && strstr(err, uf),
          "a key before any section: refused with the line (%s)", err);
    write_file(uf, "[default]\n\n# c\npriority low\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "line 4: not 'key = value'"),
          "a line with no '=': refused with the line (%s)", err);
    write_file(uf, "[default]\npriority = low\nPRIORITY = high\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "line 3: the key 'PRIORITY' is given twice"),
          "a key given twice: refused (%s)", err);
    write_file(uf, "[default]\nclient_user_id = caf\xe9\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "the text is not valid UTF-8"),
          "a file that is not UTF-8: refused (%s)", err);
    /* (#1033 review) An empty section is skipped: it has no keys, and its
     * NULL key array must not reach sw_ssource() (an offset on a NULL
     * pointer, seen by UBSan). */
    write_file(uf, "[default]\n[h1:5480/DB]\npriority = low\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "an empty [default] section and a target section (%s; %s)", lit("priority"), err);
    /* (#1033 review) The rules of Python configparser (the Python driver
     * reads the same files): a comment after the header, and an indented
     * line continues the value of the key above it. */
    write_file(uf, "[default]  # note\npriority = low\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "[default]  # note: a comment after the header (%s; %s)", lit("priority"), err);
    write_file(uf, "[default] ; note\npriority = low\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "[default] ; note: a comment after the header (%s; %s)", lit("priority"), err);
    write_file(uf, "[default] priority = low\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "line 1: text after the [section] header"),
          "text after a header that is no comment: refused, not ignored (%s)", err);
    write_file(uf, "[default]\npriority =\n  # c\n  low\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "an indented line continues an empty value: 'low' (%s; %s)", lit("priority"), err);
    write_file(uf, "[default]\npriority = low\n  time_zone = UTC\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "session setting 'priority'") && strstr(err, "is not one of") &&
          !pick("time_zone"),
          "an indented key line continues the value above it, as in Python (%s)", err);
    write_file(uf, "[default]\nclient_application_name = a\n\n  b\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "only printable ASCII"),
          "a continued string value holds line breaks: refused (%s)", err);
    write_file(uf, "  [default]\n  priority = low\n\ttime_zone = UTC\n", 0600);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0 && strcmp(lit("time_zone"), "'UTC'") == 0,
          "keys with the indent of the header are keys, not continuations (%s; %s)", lit("priority"), err);
    write_file(uf, "[default]\npriority = urgent\n", 0600);
    CHECK(res(NULL) == -1 && strstr(err, "session setting 'priority': 'urgent' is not one of") &&
          strstr(err, "(from user file ") && strstr(err, "[default])"),
          "a bad value in a file names the file and the section (%s)", err);

    /* trust (4.1, 9.5) */
    write_file(uf, "[default]\npriority = low\n", 0620);
    CHECK(res(NULL) == -1 && strstr(err, "is refused: it is group-writable or world-writable"),
          "a group-writable user file: refused (%s)", err);
    write_file(uf, "[default]\npriority = low\n", 0602);
    CHECK(res(NULL) == -1 && strstr(err, "is refused: it is group-writable or world-writable"),
          "a world-writable user file: refused (%s)", err);
    write_file(uf, "[default]\npriority = low\n", 0600);
    char *link = path_of("link.conf");
    unlink(link);
    assert(symlink(uf, link) == 0);
    setenv("SMARTWIRE_SESSION_USER_FILE", link, 1);
    CHECK(res(NULL) == -1 && strstr(err, "is refused: it is a symbolic link"),
          "a user file that is a symbolic link: refused (%s)", err);
    char *ldir = path_of("linkdir");
    unlink(ldir);
    assert(symlink(dir, ldir) == 0);
    char via[300];
    snprintf(via, sizeof via, "%s/user.conf", ldir);
    setenv("SMARTWIRE_SESSION_USER_FILE", via, 1);
    CHECK(res(NULL) == -1 && strstr(err, "its folder") && strstr(err, "is a symbolic link"),
          "a user file in a folder that is a symbolic link: refused (%s)", err);
    setenv("SMARTWIRE_SESSION_USER_FILE", "relative/session.conf", 1);
    CHECK(res(NULL) == -1 && strstr(err, "is not absolute"), "a relative path: refused (%s)", err);
    setenv("SMARTWIRE_SESSION_USER_FILE", path_of("missing.conf"), 1);
    CHECK(res(NULL) == 0, "a missing user file: no error (%s)", err);
    setenv("SMARTWIRE_SESSION_USER_FILE", dir, 1);
    CHECK(res(NULL) == -1 && strstr(err, "is refused: it is not a regular file"),
          "a folder in place of the file: refused (%s)", err);
    setenv("SMARTWIRE_SESSION_USER_FILE", uf, 1);
    /* the machine file must be owned by the machine uid; the user file may
     * be owned by this user */
    sw_machine_owner_uid = geteuid() + 1;
    CHECK(res(NULL) == -1 && strstr(err, "the machine session file") &&
          strstr(err, "is refused: it is owned by uid") && strstr(err, "not root"),
          "a machine file with another owner: refused (%s)", err);
    setenv("SMARTWIRE_SESSION_MACHINE_FILE", "", 1);
    CHECK(res(NULL) == 0 && strcmp(lit("priority"), "LOW") == 0,
          "a user file owned by the current user: accepted (%s; %s)", lit("priority"), err);
    sw_machine_owner_uid = geteuid();
}

static void site(const char *rows)
{
    char text[4096];
    snprintf(text, sizeof text, "{\"version\": 1, \"settings\": [%s]}", rows);
    write_file(path_of("site.json"), text, 0644);
    setenv("SMARTWIRE_SESSION_CATALOG", path_of("site.json"), 1);
}

static void part_a_site(void)
{
    no_files();
    sw_machine_owner_uid = geteuid();
    /* switch a shipped row off */
    site("{\"rule_order\": 10, \"name\": \"time_zone\", \"aliases\": [\"timezone\"], \"apply\": \"set\","
         " \"sql_template\": \"SET TIME ZONE {value}\", \"type\": \"timezone\", \"is_active\": false,"
         " \"reason_excluded\": \"I981 site policy\"}");
    value_bad("timezone", "UTC", "session setting 'timezone' is not enabled: I981 site policy");
    CHECK(one("priority", "low") != NULL, "the other shipped rows stay (%s)", err);
    /* add a row: a new SET setting with no code change */
    site("{\"rule_order\": 5, \"name\": \"i981_new\", \"apply\": \"set\","
         " \"sql_template\": \"SET I981_NEW TO {value}\", \"type\": \"int\", \"min\": 1, \"max\": 9,"
         " \"is_active\": true}");
    {
        const char *const pairs[] = { "priority", "low", "I981-New", "3", NULL };
        CHECK(res(pairs) == 0 && S.npicks == 2 && strcmp(S.picks[0].row->name, "i981_new") == 0 &&
              strcmp(S.picks[0].lit, "3") == 0,
              "a site row adds a setting, first by rule_order 5 (%s)", err);
    }
    value_bad("i981_new", "10", "is more than the maximum");
    /* (#1033 review) A site catalog that raises the max of query_timeout
     * cannot overflow the int milliseconds of the connection. */
    site("{\"rule_order\": 1, \"name\": \"query_timeout\", \"apply\": \"client\", \"type\": \"int\","
         " \"min\": -5, \"max\": 1000000000000, \"is_active\": true}");
    value_ok("query_timeout", "2147483", "2147483");
    value_bad("query_timeout", "2147484", "seconds is outside 0 to 2147483");
    value_bad("query_timeout", "-1", "seconds is outside 0 to 2147483");
    /* bad site rows fail at load time */
    struct { const char *row, *needle; } bad[] = {
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SET A TO {value}; DROP TABLE T\", \"type\": \"int\", \"is_active\": true}",
          "sql_template must not contain ';'" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SET A TO {value} -- x\", \"type\": \"int\", \"is_active\": true}",
          "sql_template must not contain '--'" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SET A TO '{value}'\", \"type\": \"int\", \"is_active\": true}",
          "sql_template must not contain \"'\"" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SET A TO {value} /* {value} */\", \"type\": \"int\", \"is_active\": true}",
          "sql_template must contain {value} exactly once" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SELECT {value}\", \"type\": \"int\", \"is_active\": true}",
          "sql_template must start with SET or ALTER SESSION SET" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"client\", \"type\": \"int\","
          " \"is_active\": true}",
          "session setting 'i981_a': apply=client is not implemented by this driver" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"sql_template\": "
          "\"SET A TO {value}\", \"type\": \"enum\", \"allowed\": [\"ok\", \"no way\"], \"is_active\": true}",
          "an allowed value is not a plain word" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"aliases\": [\"Priority\"], \"apply\": \"set\","
          " \"sql_template\": \"SET A TO {value}\", \"type\": \"int\", \"is_active\": true}",
          "the session catalog: the name 'priority' is used by both 'priority' and 'i981_a'" },
        { "{\"rule_order\": \"1\", \"name\": \"i981_a\", \"apply\": \"set\", \"is_active\": false}",
          "row 0 needs name, rule_order, apply ('set' or 'client') and is_active" },
        { "{\"rule_order\": 1, \"name\": \"i981_a\", \"apply\": \"set\", \"is_active\": false,}",
          "cannot read the session catalog named by SMARTWIRE_SESSION_CATALOG" },
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        site(bad[i].row);
        CHECK(res(NULL) == -1 && strstr(err, bad[i].needle), "bad site row %zu: refused with '%s' (%s)",
              i, bad[i].needle, err);
    }
    /* the site catalog gets the machine trust checks */
    site("");
    CHECK(res(NULL) == 0, "an empty site catalog: accepted (%s)", err);
    chmod(path_of("site.json"), 0664);
    CHECK(res(NULL) == -1 && strstr(err, "the site catalog session file") &&
          strstr(err, "group-writable or world-writable"), "a group-writable site catalog: refused (%s)", err);
    chmod(path_of("site.json"), 0644);
    sw_machine_owner_uid = geteuid() + 1;
    CHECK(res(NULL) == -1 && strstr(err, "it is owned by uid"), "a site catalog with another owner: refused (%s)", err);
    sw_machine_owner_uid = geteuid();
    setenv("SMARTWIRE_SESSION_CATALOG", path_of("no-site.json"), 1);
    CHECK(res(NULL) == -1 && strstr(err, "the file does not exist"), "a missing site catalog: an error (%s)", err);
    unsetenv("SMARTWIRE_SESSION_CATALOG");
}

/* ---- part B: a forked fake appliance --------------------------------------- */

typedef struct { pid_t pid; int port; int log_fd; } fake;

static int rd_full(int fd, void *b, size_t n)
{
    while (n) {
        ssize_t r = read(fd, b, n);
        if (r <= 0) return -1;
        b = (char *)b + r; n -= (size_t)r;
    }
    return 0;
}

static void wr(int fd, const void *b, size_t n) { if (write(fd, b, n) != (ssize_t)n) _exit(3); }

static void frame_out(int fd, char t, const char *body)
{
    size_t n = body ? strlen(body) + 1 : 0;
    unsigned char h[9] = { (unsigned char)t, 0, 0, 0, 0, (unsigned char)(n >> 24), (unsigned char)(n >> 16),
                           (unsigned char)(n >> 8), (unsigned char)n };
    wr(fd, h, 9);
    if (n) wr(fd, body, n);
}

/* The child logs each query as "Q <sql>" and ends with "EOF" (the client
 * closed) or "NOCONN" (no client came within 2 s). A query that contains
 * fail_on gets an error answer. */
static void fake_start(fake *f, const char *fail_on)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1) == 0);
    socklen_t al = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    f->port = ntohs(a.sin_port);
    int lp[2];
    assert(pipe(lp) == 0);
    f->pid = fork();
    assert(f->pid >= 0);
    if (f->pid == 0) {
        close(lp[0]);
        int L = lp[1];
        alarm(20);
        struct pollfd pf = { lfd, POLLIN, 0 };
        if (poll(&pf, 1, 2000) != 1) { wr(L, "NOCONN\n", 7); _exit(0); }
        int fd = accept(lfd, NULL, NULL);
        if (fd < 0) _exit(2);
        for (;;) {                                    /* handshake: 'N' until 1000 */
            unsigned char h[4], p[512];
            if (rd_full(fd, h, 4)) { wr(L, "EOF\n", 4); _exit(0); }
            uint32_t total = ((uint32_t)h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
            if (total < 6 || total - 4 > sizeof p || rd_full(fd, p, total - 4)) _exit(3);
            if (((p[0] << 8) | p[1]) == 1000) break;
            wr(fd, "N", 1);
        }
        unsigned char ok[5] = { 'R', 0, 0, 0, 0 };
        wr(fd, ok, 5);
        frame_out(fd, 'Z', NULL);
        for (;;) {
            unsigned char t, h4[4], ch;
            char q[2048]; size_t ql = 0;
            if (rd_full(fd, &t, 1) || t != 'P' || rd_full(fd, h4, 4)) { wr(L, "EOF\n", 4); _exit(0); }
            do {
                if (rd_full(fd, &ch, 1)) { wr(L, "EOF\n", 4); _exit(0); }
                if (ql < sizeof q - 1) q[ql++] = (char)ch;
            } while (ch);
            q[ql] = 0;
            char line[2100];
            int n = snprintf(line, sizeof line, "Q %s\n", q);
            wr(L, line, (size_t)n);
            if (fail_on && strstr(q, fail_on)) frame_out(fd, 'E', "ERROR:  I981 the fake refuses this SET\n");
            else frame_out(fd, 'C', "SET VARIABLE");
            frame_out(fd, 'Z', NULL);
        }
    }
    close(lp[1]);
    close(lfd);
    f->log_fd = lp[0];
}

/* Wait for the child, then return its log. */
static char *fake_log(fake *f)
{
    static char buf[8192];
    size_t n = 0;
    ssize_t r;
    while (n < sizeof buf - 1 && (r = read(f->log_fd, buf + n, sizeof buf - 1 - n)) > 0) n += (size_t)r;
    buf[n] = 0;
    close(f->log_fd);
    int st;
    waitpid(f->pid, &st, 0);
    return buf;
}

/* (#1024) CLIENT_VERSION is the first session statement: NPS 11.2 refuses
 * the JSON types to an older or missing client version. */
#define BOOT "Q SET CLIENT_VERSION = 'Release 12.0.5.0'\nQ set nz_encoding to 'utf8'\nQ set DateStyle to 'ISO'\n"

static smartwire_conn *conn(fake *f, const char *const *sess, size_t size)
{
    smartwire_opts o;
    memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = f->port; o.database = "DB";
    o.user = "u981"; o.password = "dummy"; o.security_level = 0;
    o.session = sess;
    err[0] = 0;
    return smartwire_connect_opts2(&o, size, 0, err, sizeof err);
}

static void part_b(void)
{
    no_files();
    fake f;

    fake_start(&f, NULL);
    smartwire_conn *c = conn(&f, NULL, sizeof(smartwire_opts));
    CHECK(c != NULL, "no setting: connects (%s)", err);
    if (c) smartwire_close(c);
    char *log = fake_log(&f);
    CHECK(strcmp(log, BOOT "EOF\n") == 0, "no setting: no extra statement after the bootstrap [%s]", log);

    const char *const sess[] = { "priority", "low", "client_application_name", "a'b",
                                 "time_zone", "UTC", "query_timeout", "5", NULL };
    fake_start(&f, NULL);
    c = conn(&f, sess, sizeof(smartwire_opts));
    CHECK(c != NULL && c->query_timeout_ms == 5000, "settings: connects, query_timeout 5 s (%s)", err);
    if (c) smartwire_close(c);
    log = fake_log(&f);
    CHECK(strcmp(log, BOOT "Q SET TIME ZONE 'UTC'\nQ SET CLIENT_APPLICATION_NAME TO 'a''b'\n"
                      "Q ALTER SESSION SET PRIORITY TO LOW\nEOF\n") == 0,
          "settings: one SET each, in rule_order, after the bootstrap [%s]", log);

    fake_start(&f, "PRIORITY");
    c = conn(&f, sess, sizeof(smartwire_opts));
    log = fake_log(&f);
    CHECK(c == NULL && strstr(err, "session setting 'priority' failed: ") &&
          strstr(err, "I981 the fake refuses this SET") && strstr(err, "(from smartwire_opts.session)"),
          "a failed SET fails the connect with the name, the server text and the source (%s)", err);
    CHECK(strstr(log, "Q ALTER SESSION SET PRIORITY TO LOW\nEOF\n") != NULL,
          "a failed SET: nothing runs after it, and the socket is closed [%s]", log);
    if (c) smartwire_close(c);

    const char *const badv[] = { "priority", "urgent", NULL };
    fake_start(&f, NULL);
    c = conn(&f, badv, sizeof(smartwire_opts));
    log = fake_log(&f);
    CHECK(c == NULL && strstr(err, "is not one of") && strcmp(log, "NOCONN\n") == 0,
          "a bad value fails before any network I/O (%s) [%s]", err, log);
    if (c) smartwire_close(c);

    /* a caller built with the 0.2.11 header: the field is never read */
    fake_start(&f, NULL);
    c = conn(&f, badv, SW_OPTS_SIZE_ENC);
    CHECK(c != NULL, "an old struct size: session is not read (%s)", err);
    if (c) smartwire_close(c);
    log = fake_log(&f);
    CHECK(strcmp(log, BOOT "EOF\n") == 0, "an old struct size: no SET [%s]", log);

    /* a size that ends inside the pointer: the field is never read */
    fake_start(&f, NULL);
    c = conn(&f, badv, offsetof(smartwire_opts, session) + 4);
    CHECK(c != NULL, "a size that cuts the session pointer: session is not read (%s)", err);
    if (c) smartwire_close(c);
    log = fake_log(&f);
    CHECK(strcmp(log, BOOT "EOF\n") == 0, "a size that cuts the session pointer: no SET [%s]", log);

    /* the files apply to the positional entry point too */
    char *uf = path_of("user.conf");
    write_file(uf, "[default]\npriority = high\n", 0600);
    setenv("SMARTWIRE_SESSION_USER_FILE", uf, 1);
    fake_start(&f, NULL);
    c = smartwire_connect("127.0.0.1", f.port, "DB", "u981", "dummy", 0, err, sizeof err);
    CHECK(c != NULL, "smartwire_connect with a user file: connects (%s)", err);
    if (c) smartwire_close(c);
    log = fake_log(&f);
    CHECK(strcmp(log, BOOT "Q ALTER SESSION SET PRIORITY TO HIGH\nEOF\n") == 0,
          "smartwire_connect applies the user file [%s]", log);
    setenv("SMARTWIRE_SESSION_USER_FILE", "", 1);
}

int main(void)
{
    snprintf(dir, sizeof dir, "/tmp/sw981-session-XXXXXX");
    assert(mkdtemp(dir));
    /* The catalog copy in the library is the shipped file (the generator
     * check of `make check` compares the bytes); here: it parses. */
    pthread_once(&sw_ship_once, sw_ship_load);
    CHECK(!sw_ship_bad && sw_ship.n >= 20, "the shipped catalog loads: %d rows (%s)", sw_ship.n, sw_ship_err);
    part_a_values();
    part_a_sources();
    part_a_site();
    part_b();
    sw_sres_free(&S);
    char cmd[128];
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd) != 0) fprintf(stderr, "cleanup of %s failed\n", dir);
    if (failures) { fprintf(stderr, "%d check(s) FAILED\n", failures); return 1; }
    printf("all session settings checks passed\n");
    return 0;
}
