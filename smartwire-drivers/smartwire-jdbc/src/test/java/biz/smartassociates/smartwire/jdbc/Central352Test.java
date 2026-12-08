package biz.smartassociates.smartwire.jdbc;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/**
 * #352: Maven Central refuses a deployment whose pom lacks licenses, developers
 * and scm. A module-path user needs a stable Automatic-Module-Name, and the jar
 * needs META-INF/LICENSE. The test runs in the pom directory (ant fork).
 */
public class Central352Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        String pom = new String(Files.readAllBytes(new File("pom.xml").toPath()), StandardCharsets.UTF_8);
        expect("pom has a license", pom.contains("<licenses>") && pom.contains("<name>MIT License</name>"), "");
        expect("pom has developers", pom.contains("<developers>"), "");
        expect("pom has scm", pom.contains("<scm>") && pom.contains("<connection>"), "");
        expect("manifest sets Automatic-Module-Name",
            pom.contains("<Automatic-Module-Name>biz.smartassociates.smartwire.jdbc</Automatic-Module-Name>"), "");
        // Sources, javadoc and signing live in a profile that CI and the offline
        // build do not run: those plugins are not in the offline cache.
        int prof = pom.indexOf("<id>release</id>");
        expect("pom has a release profile", prof > 0, "");
        String rel = prof > 0 ? pom.substring(prof) : "";
        expect("release profile builds the sources jar", rel.contains("maven-source-plugin"), "");
        expect("release profile builds the javadoc jar", rel.contains("maven-javadoc-plugin"), "");
        expect("release profile signs with gpg", rel.contains("maven-gpg-plugin"), "");
        String base = prof > 0 ? pom.substring(0, prof) : pom;
        expect("the default build does not use the source, javadoc or gpg plugin",
            !base.contains("maven-source-plugin") && !base.contains("maven-javadoc-plugin") && !base.contains("maven-gpg-plugin"), "");
        File lic = new File("target/classes/META-INF/LICENSE");
        expect("the build puts META-INF/LICENSE in the jar", lic.isFile(), lic.getPath());
        String text = new String(Files.readAllBytes(lic.toPath()), StandardCharsets.UTF_8);
        expect("META-INF/LICENSE is the repository MIT licence", text.startsWith("MIT License"), "");
        System.out.println("[OK] Central352Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
