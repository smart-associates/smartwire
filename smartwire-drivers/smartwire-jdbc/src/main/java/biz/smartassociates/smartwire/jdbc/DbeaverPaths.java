package biz.smartassociates.smartwire.jdbc;

import java.io.IOException;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * Locates DBeaver's per-OS {@code drivers.xml} for the CURRENT operating-
 * system user only.
 *
 * WHY this class exists standalone (rather than inline in the CLI): every
 * path here is security-sensitive — DBeaver stores each user's saved
 * connections and driver registry in a per-user workspace, and the operator
 * requirement is absolute: this tool must never read, write, or even glob
 * outside the invoking user's own profile. Keeping the path arithmetic in
 * one small, pure, unit-testable class makes that guarantee reviewable in
 * isolation from process launching and XML mutation.
 */
final class DbeaverPaths {

    private DbeaverPaths() {}

    /**
     * Returns the ordered list of paths this tool will look for, given an
     * OS name, an environment map, and the current user's home directory.
     * Pure w.r.t. its arguments except for one directory listing (the
     * Windows Store "Packages\DBeaverCorp.*" glob) which is scoped to the
     * caller-supplied {@code localAppData} — never any other user's
     * directory, and never a machine-wide search.
     *
     * Order matches the field-verified layout in issue #9: Windows Store
     * build first (it is the redirected, easy-to-miss one), then the
     * standalone/portable layout, then macOS, then Linux. Only the entries
     * matching the running OS are meaningful; the others are harmless
     * no-ops so callers can stay simple.
     */
    static List<Path> candidates(String osName, Map<String, String> env, Path home) {
        List<Path> out = new ArrayList<>();
        String os = osName == null ? "" : osName.toLowerCase(java.util.Locale.ROOT);

        if (os.contains("win")) {
            String localAppData = env.get("LOCALAPPDATA");
            if (localAppData != null && !localAppData.isEmpty()) {
                Path packages = Paths.get(localAppData, "Packages");
                // The MSIX/Store package folder name embeds a per-install hash
                // we cannot predict (e.g. "DBeaverCorp.DBeaverCE_<hash>") --
                // glob it, but ONLY inside the current user's own
                // LOCALAPPDATA\Packages, never a machine-wide or other-user
                // search. Failure to list (folder absent) is not an error --
                // it just means this candidate contributes nothing.
                for (Path pkg : listDirsStartingWith(packages, "DBeaverCorp")) {
                    out.add(pkg.resolve("LocalCache").resolve("Roaming").resolve("DBeaverData")
                            .resolve("workspace6").resolve(".metadata").resolve(".config").resolve("drivers.xml"));
                }
            }
            String appData = env.get("APPDATA");
            if (appData != null && !appData.isEmpty()) {
                out.add(Paths.get(appData, "DBeaverData", "workspace6", ".metadata", ".config", "drivers.xml"));
            }
        } else if (os.contains("mac") || os.contains("darwin")) {
            out.add(home.resolve("Library").resolve("DBeaverData").resolve("workspace6")
                    .resolve(".metadata").resolve(".config").resolve("drivers.xml"));
        } else {
            // Linux and anything else POSIX-ish (BSD, etc.) share the XDG-style layout.
            out.add(home.resolve(".local").resolve("share").resolve("DBeaverData").resolve("workspace6")
                    .resolve(".metadata").resolve(".config").resolve("drivers.xml"));
        }
        return out;
    }

    /** Lists immediate subdirectories of {@code parent} whose name starts with {@code prefix}. Never throws on a missing parent. */
    private static List<Path> listDirsStartingWith(Path parent, String prefix) {
        List<Path> matches = new ArrayList<>();
        if (parent == null || !Files.isDirectory(parent)) {
            return matches;
        }
        try (DirectoryStream<Path> stream = Files.newDirectoryStream(parent, p -> {
            return Files.isDirectory(p) && p.getFileName().toString().startsWith(prefix);
        })) {
            for (Path p : stream) matches.add(p);
        } catch (IOException e) {
            // Directory disappeared or is unreadable -- treat as "no match", not a fatal error;
            // other candidates (standalone APPDATA path) may still resolve.
        }
        return matches;
    }

    /**
     * Refuses any path that resolves outside the current user's own home
     * directory. This is the concrete enforcement of the "current user
     * only" operator requirement: even if a caller passes a crafted
     * {@code --dbeaver-config} override, this tool will not touch a file
     * living in someone else's profile or a machine-wide location.
     */
    static boolean isWithinHome(Path resolved, Path home) {
        Path normalizedTarget = resolved.toAbsolutePath().normalize();
        Path normalizedHome = home.toAbsolutePath().normalize();
        return normalizedTarget.startsWith(normalizedHome);
    }

    /**
     * Given a candidate {@code drivers.xml} path, returns the DBeaver
     * workspace root that would contain it (four levels up:
     * {@code drivers.xml -> .config -> .metadata -> workspace6}).
     *
     * WHY this matters: a brand-new DBeaver install has a populated
     * {@code workspace6} directory but NO {@code .metadata/.config}
     * subtree at all, because no custom driver has ever been added
     * (verified live on a fresh macOS install). Distinguishing "workspace
     * exists, config file doesn't" from "no workspace at all" is what lets
     * the tool create a fresh, valid drivers.xml in the first case while
     * still refusing to fabricate an entire workspace in the second.
     */
    static Path workspaceRootFor(Path driversXmlCandidate) {
        Path config = driversXmlCandidate.getParent();       // .config
        Path metadata = (config != null) ? config.getParent() : null;  // .metadata
        return (metadata != null) ? metadata.getParent() : null;        // workspace6
    }
}
