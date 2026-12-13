#!/usr/bin/env bash
#
# Run the smartwire-jdbc test suite.
#
# WHY THIS EXISTS (GH #12): the test classes are plain classes with
# `public static void main`, and the pom declares no JUnit dependency and no
# surefire configuration. Surefire matched the *Test class names, found no
# framework, and reported "Tests run: 0 ... Failures: 0" as SUCCESS -- so
# `mvn test` passed while executing nothing at all, including
# WireErrorFrameTest, the regression guard for the decoded-ErrorResponse fix.
# A suite that reports green while running nothing is worse than no suite,
# because it reads as coverage.
#
# The main()-style tests are deliberate: the shipped jar has ZERO dependencies,
# and customer hosts with restricted egress build offline (`mvn -o`), where a
# test-scoped JUnit that must resolve from a remote repo is a liability. So
# rather than add a framework, this script runs the checks the way they were
# written and -- unlike surefire -- fails when one fails.
#
# Usage:
#   ./run-tests.sh            offline checks only (what CI runs)
#   ./run-tests.sh --live     also run the E2E checks against real appliances
#
# The E2E checks need a live appliance and are SKIPPED unless --live is passed
# AND the env they read is set. They are never silently counted as passes:
# every skip is printed, and the summary distinguishes skipped from passed.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

LIVE=0
[ "${1:-}" = "--live" ] && LIVE=1

# Checks that run anywhere: no appliance, no network, no credentials.
OFFLINE_TESTS=(
  biz.smartassociates.smartwire.jdbc.proto.WireErrorFrameTest
  biz.smartassociates.smartwire.jdbc.SmartWirePreparedStatementLiteralTest
  biz.smartassociates.smartwire.jdbc.DbeaverInstallerTest
  biz.smartassociates.smartwire.jdbc.SslVerifyParamTest
  biz.smartassociates.smartwire.jdbc.proto.ExtTabPathTest
  biz.smartassociates.smartwire.jdbc.proto.ExtTabLoadErrorTest
  biz.smartassociates.smartwire.jdbc.proto.ExtLoadFrame292Test
  biz.smartassociates.smartwire.jdbc.ExtFiles351Test
  biz.smartassociates.smartwire.jdbc.LogOutside350Test
  biz.smartassociates.smartwire.jdbc.proto.KeepAlive257Test
  biz.smartassociates.smartwire.jdbc.KeepAliveParams257Test
  biz.smartassociates.smartwire.jdbc.Meta281Test
  biz.smartassociates.smartwire.jdbc.LoadOutcome320Test
  biz.smartassociates.smartwire.jdbc.Meta320Test
  biz.smartassociates.smartwire.jdbc.proto.ExtTabLinkTest
  biz.smartassociates.smartwire.jdbc.proto.DbosDescriptorBoundsTest
  biz.smartassociates.smartwire.jdbc.proto.ServerLengthBoundsTest
  biz.smartassociates.smartwire.jdbc.proto.SspiHelperPathTest
  biz.smartassociates.smartwire.jdbc.proto.TlsStripTest
  biz.smartassociates.smartwire.jdbc.proto.KerberosMutualAuthTest
  biz.smartassociates.smartwire.jdbc.SessionSettingsTest
  biz.smartassociates.smartwire.jdbc.Binary331Test
  biz.smartassociates.smartwire.jdbc.Bind358Test
  biz.smartassociates.smartwire.jdbc.proto.Decode357Test
  biz.smartassociates.smartwire.jdbc.Meta347Test
  biz.smartassociates.smartwire.jdbc.Props348Test
  biz.smartassociates.smartwire.jdbc.Props381Test
  biz.smartassociates.smartwire.jdbc.Central352Test
  biz.smartassociates.smartwire.jdbc.proto.Quiet352Test
  biz.smartassociates.smartwire.jdbc.Large401Test
  biz.smartassociates.smartwire.jdbc.Contract402Test
  biz.smartassociates.smartwire.jdbc.TimestampMicros405Test
  biz.smartassociates.smartwire.jdbc.Meta404Test
  biz.smartassociates.smartwire.jdbc.Temporal359Test
  biz.smartassociates.smartwire.jdbc.Escape400Test
  biz.smartassociates.smartwire.jdbc.Pool349Test
  biz.smartassociates.smartwire.jdbc.Binary354Test
  biz.smartassociates.smartwire.jdbc.Privs423Test
  biz.smartassociates.smartwire.jdbc.Lob403Test
  biz.smartassociates.smartwire.jdbc.Cancel465Test
  biz.smartassociates.smartwire.jdbc.LoginTimeout464Test
  biz.smartassociates.smartwire.jdbc.proto.Tls463Test
  biz.smartassociates.smartwire.jdbc.Oom473Test
  biz.smartassociates.smartwire.jdbc.DrainFrames474Test
  biz.smartassociates.smartwire.jdbc.DateStyle478Test
  biz.smartassociates.smartwire.jdbc.Url509Test
  biz.smartassociates.smartwire.jdbc.Geometry792Test
  biz.smartassociates.smartwire.jdbc.DstGap792Test
  biz.smartassociates.smartwire.jdbc.Locate510Test
  biz.smartassociates.smartwire.jdbc.Meta504Test
  biz.smartassociates.smartwire.jdbc.Meta506Test
  biz.smartassociates.smartwire.jdbc.Nullable765Test
  biz.smartassociates.smartwire.jdbc.Meta505Test
  biz.smartassociates.smartwire.jdbc.Meta545Test
  biz.smartassociates.smartwire.jdbc.Types544Test
  biz.smartassociates.smartwire.jdbc.Float507Test
  biz.smartassociates.smartwire.jdbc.NString479Test
  biz.smartassociates.smartwire.jdbc.Locale474Test
  biz.smartassociates.smartwire.jdbc.Url597Test
  biz.smartassociates.smartwire.jdbc.Hold598Test
  biz.smartassociates.smartwire.jdbc.Module599Test
  biz.smartassociates.smartwire.jdbc.LargeCount598Test
  biz.smartassociates.smartwire.jdbc.LocaleRoot633Test
  biz.smartassociates.smartwire.jdbc.proto.Unload466Test
  biz.smartassociates.smartwire.jdbc.proto.Unload656Test
  biz.smartassociates.smartwire.jdbc.proto.UnloadTimestamp656Test
  biz.smartassociates.smartwire.jdbc.LogExclusive656Test
  biz.smartassociates.smartwire.jdbc.NoFrom674Test
  biz.smartassociates.smartwire.jdbc.TimeBind685Test
  biz.smartassociates.smartwire.jdbc.proto.ConnectErrors686Test
  biz.smartassociates.smartwire.jdbc.UnloadCleanup862Test
  biz.smartassociates.smartwire.jdbc.proto.AuthCode2786Test
  biz.smartassociates.smartwire.jdbc.State861Test
  biz.smartassociates.smartwire.jdbc.proto.KerberosCause867Test
  biz.smartassociates.smartwire.jdbc.Ext871Test
  biz.smartassociates.smartwire.jdbc.Batch872Test
  biz.smartassociates.smartwire.jdbc.NChar688Test
  biz.smartassociates.smartwire.jdbc.Escape689Test
  biz.smartassociates.smartwire.jdbc.ClientInfo691Test
  biz.smartassociates.smartwire.jdbc.RowCountTotal635Test
  biz.smartassociates.smartwire.jdbc.Hostile740Test
  biz.smartassociates.smartwire.jdbc.CharEncoding956Test
  biz.smartassociates.smartwire.jdbc.Utf8Strict996Test
  biz.smartassociates.smartwire.jdbc.CallableBatch989Test
  biz.smartassociates.smartwire.jdbc.DataSource989Test
  biz.smartassociates.smartwire.jdbc.CliHelpTest
  biz.smartassociates.smartwire.jdbc.Json1044Test
  # CATALOG-AND-LOAD.md batch B2: a CR ends a '--' comment; the bulk load (fake server).
  biz.smartassociates.smartwire.jdbc.CrLineEndB2Test
  biz.smartassociates.smartwire.jdbc.BulkLoadB2Test
  # Follow-up rules of the load (review of #1117): log with localDataDir, sparse line map, rule keys, privacy, name trim.
  biz.smartassociates.smartwire.jdbc.LoadRulesFuTest
  # Decode-speed pass of the row path: the same values and texts as before (RowDecodeBench is the speed check, not run here).
  biz.smartassociates.smartwire.jdbc.RowDecodePerfTest
  biz.smartassociates.smartwire.jdbc.RowDecodeOracleTest
  biz.smartassociates.smartwire.jdbc.proto.RowDecodeFmtTest
)

# Checks that need a real appliance. Each names the env var it requires so a
# skip says WHY, not just that it happened.
LIVE_TESTS=(
  "JdbcE2E:SMARTWIRE_TEST_HOSTS"
  "DbosE2E:SMARTWIRE_TEST_HOSTS"
  "MetaE2E:SMARTWIRE_TEST_HOSTS"
  "biz.smartassociates.smartwire.jdbc.Escape400E2E:SMARTWIRE_TEST_HOSTS"
  "biz.smartassociates.smartwire.jdbc.Read792E2E:SMARTWIRE_TEST_HOSTS"
  # #816: streamed result sets, early close, a second statement while a set is open.
  # The 1,000,000-row check is by hand on NPS 11.2 only: java -Xmx64m ... Stream816E2E big
  "biz.smartassociates.smartwire.jdbc.Stream816E2E:SMARTWIRE_TEST_HOSTS"
  "biz.smartassociates.smartwire.jdbc.Conn828E2E:SMARTWIRE_TEST_HOSTS"
  "PrepE2E:SMARTWIRE_TEST_HOSTS"
  "ExtTabE2E:SMARTWIRE_TEST_HOSTS"
  # #656: an unload refuses an existing file unless unloadOverwrite=true. Also needs SMARTWIRE_TEST_DB (a scratch database).
  "biz.smartassociates.smartwire.jdbc.Unload656E2E:SMARTWIRE_TEST_HOSTS"
  # CATALOG-AND-LOAD.md sections 3 to 5: catalog lists, external-table DDL, exportDdl. Also needs SMARTWIRE_TEST_DB.
  "biz.smartassociates.smartwire.jdbc.CatalogExtE2E:SMARTWIRE_TEST_HOSTS"
  # CATALOG-AND-LOAD.md batch B1: the name fold, #944 refusals, transaction(work), onConnect, getStatusMessage.
  # Also needs SMARTWIRE_TEST_DB. Objects ICX_JDBC_B1_*, dropped at the end.
  "biz.smartassociates.smartwire.jdbc.CatalogB1E2E:SMARTWIRE_TEST_HOSTS"
# CATALOG-AND-LOAD.md 7.4: the bulk load. Also needs SMARTWIRE_TEST_DB. Objects ICX_JDBC_B2_*, dropped at the end.
"biz.smartassociates.smartwire.jdbc.BulkLoadB2E2E:SMARTWIRE_TEST_HOSTS"
"biz.smartassociates.smartwire.jdbc.BatchLoadAutoE2E:SMARTWIRE_TEST_HOSTS"
  "LiveConnectTest:SMARTWIRE_TEST_HOSTS"
  "TlsTest:SMARTWIRE_TEST_HOSTS"
  # Proves sslVerify actually verifies, which TlsTest does not: it only shows
  # that TLS connects with verification OFF. Needs the appliance certificates on
  # disk (one <host>.pem per appliance) because pinning is the entire point.
  "TlsVerifyTest:SMARTWIRE_TEST_CERT_DIR"
  "JarTest:SMARTWIRE_TEST_HOSTS"
  "KrbE2E:SMARTWIRE_TEST_KRB_HOST"
  # #102: session settings applied, SHOWn back, the timeout default (the cancel itself: CancelDrainE2E).
  # #765: it logs in with the Kerberos ticket, not SMARTWIRE_TEST_USER/_PASSWORD. Set all of
  # SMARTWIRE_LIVE_HOSTS (host names that match the appliance keytabs), SMARTWIRE_LIVE_USER
  # (the Kerberos user), SMARTWIRE_LIVE_DATABASE=<database> and SMARTWIRE_LIVE_EXTRA=kerberos=true,
  # with KRB5CCNAME on a valid ticket. With the hosts set and no user it FAILS on purpose.
  "biz.smartassociates.smartwire.jdbc.SessionSettingsE2E:SMARTWIRE_LIVE_HOSTS"
  # #149 #150 #151 #141 #138: empty SQL, multiple results, warnings, no user, batches.
  "StatementE2E:SMARTWIRE_TEST_HOSTS"
  # #188: timeout and cancel() send the cancel request and drain; light NZPLSQL loop, never a cross join.
  "CancelDrainE2E:SMARTWIRE_TEST_HOSTS"
  # #134: forward-secrecy WARNING, and requireForwardSecrecy refusal (NPS 7.2) or connect (NPS 11.2).
  "biz.smartassociates.smartwire.jdbc.ForwardSecrecyE2E:SMARTWIRE_TEST_HOSTS"
  # #216: TLS connect and SELECT 1; refusal names the fix when the JVM disables TLS_RSA_* (NPS 7.x).
  "biz.smartassociates.smartwire.jdbc.StaticRsaE2E:SMARTWIRE_TEST_HOSTS"
  # #184: batchExternalTable fast path: type matrix against the loop, all-or-nothing, transactions, timeout.
  "biz.smartassociates.smartwire.jdbc.Batch184E2E:SMARTWIRE_TEST_HOSTS"
  # #268: extreme REAL, DOUBLE and NUMERIC binds stored and read back exactly.
  "biz.smartassociates.smartwire.jdbc.Float268E2E:SMARTWIRE_TEST_HOSTS"
  # #228: getColumns types and sizes, foreign keys, version numbers.
  "biz.smartassociates.smartwire.jdbc.Meta228E2E:SMARTWIRE_TEST_HOSTS"
  # #229: result types of BYTEINT, TIMESTAMP, INTERVAL, TIMETZ; getObject classes; getBoolean.
  "biz.smartassociates.smartwire.jdbc.Types229E2E:SMARTWIRE_TEST_HOSTS"
  # #282 (#249): a COMMIT that the server answers with "COMMIT ignored" throws 40000.
  "biz.smartassociates.smartwire.jdbc.Commit282E2E:SMARTWIRE_TEST_HOSTS"
  # #292: a failed local-file load keeps the session (missing file, refused path, read error mid-file, transaction).
  "biz.smartassociates.smartwire.jdbc.proto.ExtLoad292E2E:SMARTWIRE_TEST_HOSTS"
  # #257: TCP keepalive on by default, the properties, off, and under TLS (options read back).
  "biz.smartassociates.smartwire.jdbc.KeepAlive257E2E:SMARTWIRE_TEST_HOSTS"
  # #281: ResultSetMetaData precision, scale and display size from the row typmod.
  "biz.smartassociates.smartwire.jdbc.Meta281E2E:SMARTWIRE_TEST_HOSTS"
  # #331: all 256 byte values written with setBytes and read back with getBytes, getObject and getString.
  "biz.smartassociates.smartwire.jdbc.Binary331E2E:SMARTWIRE_TEST_HOSTS"
  # #358: setTime milliseconds, setDouble as DOUBLE PRECISION, setObject with a target type.
  "biz.smartassociates.smartwire.jdbc.Bind358E2E:SMARTWIRE_TEST_HOSTS"
  # #357: INTERVAL sign, BC dates and timestamps, NCHAR padding match the server text.
  "biz.smartassociates.smartwire.jdbc.Decode357E2E:SMARTWIRE_TEST_HOSTS"
  # #347: SW347_CASE and "sw347_case" stay apart in getTables, getColumns and getPrimaryKeys.
  "biz.smartassociates.smartwire.jdbc.Meta347E2E:SMARTWIRE_TEST_HOSTS"
  # #348: lower-case security keys act as the canonical key; an unknown key fails with HY024.
  "biz.smartassociates.smartwire.jdbc.Props348E2E:SMARTWIRE_TEST_HOSTS"
  # #359: java.time getObject and setObject, Calendar overloads, BC values.
  "biz.smartassociates.smartwire.jdbc.Temporal359E2E:SMARTWIRE_TEST_HOSTS"
  # #349: isValid on a stalled relay, SQLSTATE of server errors, setReadOnly, setCatalog, getSchema.
  "biz.smartassociates.smartwire.jdbc.Pool349E2E:SMARTWIRE_TEST_HOSTS"
  # #354: ST_GEOMETRY bytes from a table and a cast, 64000-byte VARBINARY, 64001 refused.
  "biz.smartassociates.smartwire.jdbc.Binary354E2E:SMARTWIRE_TEST_HOSTS"
  # #423: getTablePrivileges of a new table gives its owner with SELECT, INSERT, UPDATE, DELETE.
  "biz.smartassociates.smartwire.jdbc.Privs423E2E:SMARTWIRE_TEST_HOSTS"
  # #403: streams, Clob and Blob written and read back over NVARCHAR and VARBINARY.
  "biz.smartassociates.smartwire.jdbc.Lob403E2E:SMARTWIRE_TEST_HOSTS"
  # #465: timeout and cancel give 57014 on NPS 11.2 (skips NPS 7.x, #188).
  "biz.smartassociates.smartwire.jdbc.Cancel465E2E:SMARTWIRE_TEST_HOSTS"
  # #464: DriverManager.setLoginTimeout(3) bounds a dead-host connect; a login to each appliance works.
  "biz.smartassociates.smartwire.jdbc.LoginTimeout464E2E:SMARTWIRE_TEST_HOSTS"
  # #463: sslVerify=ca with no securityLevel asks for TLS; wrong cert refused; missing file named; empty sslRootCert unset.
  "biz.smartassociates.smartwire.jdbc.Tls463E2E:SMARTWIRE_TEST_CERTS"
  # #504: REMARKS and COLUMN_DEF from the catalog.
  "biz.smartassociates.smartwire.jdbc.Meta504E2E:SMARTWIRE_TEST_HOSTS"
  # #506: ResultSetMetaData source table, writability, nullability and type names.
  "biz.smartassociates.smartwire.jdbc.Meta506E2E:SMARTWIRE_TEST_HOSTS"
  # #505: TYPE_NAME without size and in getTypeInfo; external tables in getTables.
  "biz.smartassociates.smartwire.jdbc.Meta505E2E:SMARTWIRE_TEST_HOSTS"
  # #545: NULL sort flags; every metadata cell has the class its metadata names.
  "biz.smartassociates.smartwire.jdbc.Meta545E2E:SMARTWIRE_TEST_HOSTS"
  # #544: literal and NULL columns are VARCHAR; INTERVAL has a size.
  "biz.smartassociates.smartwire.jdbc.Types544E2E:SMARTWIRE_TEST_HOSTS"
  # #507: computed FLOAT4 nan, inf, -inf read as Float values.
  "biz.smartassociates.smartwire.jdbc.Float507E2E:SMARTWIRE_TEST_HOSTS"
  # #479: N setters into NVARCHAR; RETURN_GENERATED_KEYS refused before the INSERT.
  "biz.smartassociates.smartwire.jdbc.NString479E2E:SMARTWIRE_TEST_HOSTS"
  # #474: TIME ms and BC binds, and date/time reads, under ar-SA and th-TH-TH.
  "biz.smartassociates.smartwire.jdbc.Locale474E2E:SMARTWIRE_TEST_HOSTS"
  # #597: %xx URL login, bracketed IPv6 address, no database refused with 08001.
  "biz.smartassociates.smartwire.jdbc.Url597E2E:SMARTWIRE_TEST_HOSTS"
  # #598: holdability and downgrade warnings, closeOnCompletion.
  "biz.smartassociates.smartwire.jdbc.Hold598E2E:SMARTWIRE_TEST_HOSTS"
  # #473: OutOfMemoryError mid-result cancels and drains (NPS 11.2 only; needs java -Xmx64m, so run it by hand).
  # #478: SET DATESTYLE GERMAN and RESET DATESTYLE refused; ISO runs; dates still read.
  "biz.smartassociates.smartwire.jdbc.DateStyle478E2E:SMARTWIRE_TEST_HOSTS"
  # #956: char_varchar_encoding latin9, latin1 and utf8 read LATIN9 and UTF-8 bytes of table I956_ENC; unknown value HY024. Needs SMARTWIRE_TEST_DB.
  "biz.smartassociates.smartwire.jdbc.CharEncoding956E2E:SMARTWIRE_TEST_HOSTS"
  # #996: strict UTF-8 keeps valid NVARCHAR, NCHAR, text-row and catalog values unchanged (table I996_NV). Needs SMARTWIRE_TEST_DB.
  "biz.smartassociates.smartwire.jdbc.Utf8Strict996E2E:SMARTWIRE_TEST_HOSTS"
  # #989: DataSource, pooled handle close (rollback, drain, reuse) and CallableStatement batch (objects I989_*). Needs SMARTWIRE_TEST_DB.
  "biz.smartassociates.smartwire.jdbc.Parity989E2E:SMARTWIRE_TEST_HOSTS"
)

echo "=== compiling (offline maven; no test-scoped deps to resolve) ==="
if ! mvn -q -o test-compile; then
  echo "FAIL: test-compile failed" >&2
  exit 1
fi

CP="target/classes:target/test-classes"
passed=0; failed=0; skipped=0
declare -a FAILED_NAMES=()

run_one() {
  local cls="$1"
  # Each check prints its own progress; capture output so a failure can be
  # shown in full while a pass stays a single line.
  local out
  if out=$(java -cp "$CP" "$cls" 2>&1); then
    echo "  PASS  $cls"
    passed=$((passed + 1))
  else
    echo "  FAIL  $cls"
    echo "$out" | sed 's/^/        /'
    failed=$((failed + 1))
    FAILED_NAMES+=("$cls")
  fi
}

echo "=== offline checks ==="
for cls in "${OFFLINE_TESTS[@]}"; do
  run_one "$cls"
done

echo "=== live E2E checks ==="
if [ "$LIVE" -eq 0 ]; then
  echo "  SKIP  all ${#LIVE_TESTS[@]} E2E checks (no --live flag)"
  skipped=$((skipped + ${#LIVE_TESTS[@]}))
else
  for entry in "${LIVE_TESTS[@]}"; do
    cls="${entry%%:*}"; var="${entry##*:}"
    if [ -z "${!var:-}" ]; then
      echo "  SKIP  $cls ($var not set)"
      skipped=$((skipped + 1))
    else
      run_one "$cls"
    fi
  done
fi

echo "=== summary ==="
echo "  passed=$passed failed=$failed skipped=$skipped"
if [ "$failed" -gt 0 ]; then
  echo "  failing: ${FAILED_NAMES[*]}"
  exit 1
fi
# A run where nothing executed must not look like success -- that is the exact
# GH #12 failure mode this script replaces.
if [ "$passed" -eq 0 ]; then
  echo "  FAIL: zero checks executed (this is the GH #12 bug; do not treat as a pass)" >&2
  exit 1
fi
echo "  OK"
