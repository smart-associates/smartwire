package biz.smartassociates.smartwire.jdbc.proto;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * (#47) winSsoHelperPath must be an absolute local path to an existing
 * regular file. UNC and relative paths are refused before any process starts.
 * Plain main() test, no JUnit.
 *
 * Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.proto.SspiHelperPathTest
 */
public class SspiHelperPathTest {

    private static int checks = 0;

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    private static String refusal(String path) {
        try {
            SspiHelperClient.tryLocate(path);
            return null;
        } catch (IOException e) {
            return e.getMessage();
        }
    }

    public static void main(String[] args) throws Exception {
        String m = refusal("\\\\evil-host\\share\\helper.exe");
        check(m != null && m.contains("UNC"), "UNC backslash path refused, got: " + m);
        m = refusal("//evil-host/share/helper.exe");
        check(m != null && m.contains("UNC"), "UNC slash path refused, got: " + m);
        // mixed separators and device forms (a raw startsWith check missed these)
        for (String bad : new String[]{"\\/srv\\s\\x.exe", "/\\srv\\s\\x.exe",
                "\\\\?\\UNC\\srv\\s\\x.exe", "\\\\.\\C:\\x.exe"}) {
            m = refusal(bad);
            check(m != null && m.contains("UNC"), "network/device form refused: " + bad + ", got: " + m);
        }
        m = refusal("C:x.exe");
        check(m != null && m.contains("not an absolute"), "drive-relative path refused, got: " + m);
        m = refusal("helper.exe");
        check(m != null && m.contains("not an absolute"), "relative path refused, got: " + m);
        m = refusal("../helper.exe");
        check(m != null && m.contains("not an absolute"), "relative ../ path refused, got: " + m);

        Path missing = Path.of(System.getProperty("java.io.tmpdir"), "sw47_missing_" + System.nanoTime());
        m = refusal(missing.toString());
        check(m != null && m.contains("no file exists"), "absolute missing file refused, got: " + m);

        Path dir = Files.createTempDirectory("sw47");
        try {
            m = refusal(dir.toString());
            check(m != null && m.contains("no file exists"), "a directory is not a regular file, got: " + m);
            Path f = Files.createFile(dir.resolve("helper.exe"));
            check(SspiHelperClient.tryLocate(f.toString()).equals(f.toRealPath()), "absolute existing regular file accepted");
        } finally {
            Files.walk(dir).sorted(java.util.Comparator.reverseOrder()).forEach(p -> p.toFile().delete());
        }
        System.out.println("[OK] SspiHelperPathTest: " + checks + " checks passed");
    }
}
