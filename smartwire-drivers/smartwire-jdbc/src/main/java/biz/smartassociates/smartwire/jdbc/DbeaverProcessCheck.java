package biz.smartassociates.smartwire.jdbc;

import java.util.HashSet;
import java.util.Optional;
import java.util.Set;
import java.util.stream.Stream;

/**
 * Detects a currently-running DBeaver process, pure JDK, no native calls.
 *
 * WHY this guard exists at all: DBeaver loads {@code drivers.xml} into an
 * in-memory registry at startup and REWRITES the file from that registry
 * whenever it exits. An edit made to the file while DBeaver is running is
 * therefore silently discarded a few seconds after DBeaver's next restart --
 * observed live during this feature's own field testing. Detecting a live
 * DBeaver process and refusing outright is the single most important
 * behaviour in this tool: without it, a user could run the installer, see
 * "success", and then watch their own change vanish with no error at all.
 */
final class DbeaverProcessCheck {

    private DbeaverProcessCheck() {}

    /**
     * Best-effort scan of the CURRENT user's own process list (the JVM can
     * only see processes it has permission to see -- there is no
     * cross-user enumeration here, satisfying the "current user only"
     * requirement as a side effect) for anything that looks like a DBeaver
     * launch: the executable name or any argument mentioning "dbeaver"
     * (case-insensitive covers dbeaver.exe, dbeaver, DBeaver.app's launcher,
     * and the "-Dcom...dbeaver" style JVM args some launchers use).
     */
    static boolean isDbeaverRunning() {
        // Exclude our OWN process AND every ancestor of it before matching.
        // Our command-line flags (--install-dbeaver, --uninstall-dbeaver,
        // --dbeaver-config) all contain the substring "dbeaver" -- and so
        // does any parent shell that launched us with those same flags
        // (e.g. `sh -c "java -jar smartwirejdbc.jar --install-dbeaver ..."`,
        // whose own command line repeats the same text). Excluding only the
        // current PID was not enough: a live test caught the parent shell
        // itself tripping the match. Walking the whole ancestor chain is
        // the only way to guarantee we never flag our own invocation.
        Set<Long> selfAndAncestors = new HashSet<>();
        Optional<ProcessHandle> cursor = Optional.of(ProcessHandle.current());
        while (cursor.isPresent()) {
            ProcessHandle ph = cursor.get();
            selfAndAncestors.add(ph.pid());
            cursor = ph.parent();
        }
        try (Stream<ProcessHandle> processes = ProcessHandle.allProcesses()) {
            return processes.filter(ph -> !selfAndAncestors.contains(ph.pid()))
                    .anyMatch(DbeaverProcessCheck::looksLikeDbeaver);
        } catch (Exception e) {
            // A SecurityManager or restrictive sandbox could make process
            // enumeration throw. We deliberately do NOT treat that as "not
            // running" -- silently proceeding past a check we could not
            // perform would defeat the whole point of the guard. Instead we
            // let the caller decide (see Cli.checkDbeaverNotRunning), which
            // surfaces this as an explicit, actionable message rather than
            // pretending the check passed.
            throw new IllegalStateException("Could not enumerate running processes: " + e.getMessage(), e);
        }
    }

    private static boolean looksLikeDbeaver(ProcessHandle ph) {
        ProcessHandle.Info info = ph.info();
        String command = info.command().orElse("");
        if (containsDbeaver(command)) return true;
        String[] args = info.arguments().orElse(new String[0]);
        for (String a : args) {
            if (containsDbeaver(a)) return true;
        }
        // Some platforms only expose the full command line as one string
        // rather than a split argv -- check that too.
        return containsDbeaver(info.commandLine().orElse(""));
    }

    private static boolean containsDbeaver(String s) {
        return s != null && s.toLowerCase(java.util.Locale.ROOT).contains("dbeaver");
    }
}
