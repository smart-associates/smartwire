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
