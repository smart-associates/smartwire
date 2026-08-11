package biz.smartassociates.smartwire.jdbc.proto;

import java.io.File;
import java.io.IOException;
import java.lang.reflect.Method;

/**
 * GH #5: external-table local paths must stay inside localDataDir.
 *
 * The interesting cases are the escapes, because a naive prefix test on the raw
 * string passes all of them: "..", an absolute path elsewhere, a symlink out,
 * and the sibling-directory trick ("/dataevil" starting with "/data"). Each is
 * checked here against canonicalised paths.
 */
public class ExtTabPathTest {

    public static void main(String[] args) throws Exception {
        File root = new File(System.getProperty("java.io.tmpdir"),
                             "smartwire-exttab-test/allowed");
        File outside = new File(System.getProperty("java.io.tmpdir"),
                                "smartwire-exttab-test/outside");
        File sibling = new File(root.getPath() + "evil");
        root.mkdirs(); outside.mkdirs(); sibling.mkdirs();

        int checks = 0;

        // Unset allowlist: unchanged behaviour, any path allowed.
        checks += expectAllowed("allowlist unset leaves behaviour unchanged",
            null, new File(outside, "anywhere.dat"));

        // Inside the allowlist.
        checks += expectAllowed("a path inside the directory is allowed",
            root.getPath(), new File(root, "data.del"));
        checks += expectAllowed("a nested path inside is allowed",
            root.getPath(), new File(root, "sub/dir/data.del"));

        // Escapes.
        checks += expectRefused("parent traversal is refused",
            root.getPath(), new File(root, "../outside/steal.dat"));
        checks += expectRefused("an absolute path elsewhere is refused",
            root.getPath(), new File(outside, "steal.dat"));
        checks += expectRefused("deep traversal to a system path is refused",
            root.getPath(), new File(root, "../../../../etc/passwd"));
        checks += expectRefused("a sibling dir sharing the prefix is refused",
            root.getPath(), new File(sibling, "steal.dat"));

        // A symlink pointing out of the allowlist must be caught, since
        // canonicalisation is the whole reason to prefer it over a string test.
        File link = new File(root, "escape-link");
        link.delete();
        try {
            java.nio.file.Files.createSymbolicLink(link.toPath(), outside.toPath());
            checks += expectRefused("a symlink out of the directory is refused",
                root.getPath(), new File(link, "steal.dat"));
        } catch (UnsupportedOperationException | IOException e) {
            System.out.println("skip symlink check (not permitted here): " + e.getMessage());
        }

        System.out.println("[OK] ExtTabPathTest: " + checks + " checks passed");
    }

    private static File call(String dir, File candidate) throws Exception {
        WireConnection wc = new WireConnection();
        wc.localDataDir = dir;
        Method m = WireConnection.class.getDeclaredMethod("checkedExtTabFile", File.class);
        m.setAccessible(true);
        try {
            return (File) m.invoke(wc, candidate);
        } catch (java.lang.reflect.InvocationTargetException e) {
            if (e.getCause() instanceof IOException) throw (IOException) e.getCause();
            throw e;
        }
    }

    private static int expectAllowed(String label, String dir, File candidate)
            throws Exception {
        call(dir, candidate);
        System.out.println("ok " + label);
        return 1;
    }

    private static int expectRefused(String label, String dir, File candidate)
            throws Exception {
        try {
            call(dir, candidate);
        } catch (IOException e) {
            if (!e.getMessage().contains("external-table path refused")) {
                throw new AssertionError(label + ": refused with the wrong error: "
                    + e.getMessage());
            }
            System.out.println("ok " + label);
            return 1;
        }
        throw new AssertionError(label + ": path was ALLOWED but must be refused: "
            + candidate.getPath());
    }
}
