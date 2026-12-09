package biz.smartassociates.smartwire.jdbc;

import java.sql.SQLException;
import java.util.Properties;

/**
 * #509: a malformed URL must never put a secret into the SQLException
 * message or into its cause chain. Pools and tools log both.
 */
public class Url509Test {
    static final String SECRET = "Pw509Canary";
    static int checks;

    public static void main(String[] args) throws Exception {
        String[] urls = {
            "jdbc:smartwire:h509?user=U&password=" + SECRET,              // missing //
            "jdbc:smartwire://U:" + SECRET + "@h509:5480/DB",             // user-info form
            "jdbc:smartwire://U@h509:" + SECRET + "/DB",                  // port not a number
            "jdbc:smartwire://h509:" + SECRET + "/DB?password=" + SECRET, // port not a number
        };
        for (String u : urls) {
            try {
                new SmartWireDriver().connect(u, new Properties());
                throw new AssertionError("must be refused: form " + checks);
            } catch (SQLException e) {
                for (Throwable t = e; t != null; t = t.getCause()) {
                    String m = String.valueOf(t.getMessage());
                    if (m.contains(SECRET)) throw new AssertionError("secret in error text: " + m);
                }
                if (e.getMessage() == null || e.getMessage().isEmpty()) throw new AssertionError("empty message");
                checks++;
            }
        }
        // A good URL still parses.
        SmartWireDriver.Params p = SmartWireDriver.parse("jdbc:smartwire://h:5481/DB", new Properties());
        if (!"h".equals(p.host) || p.port != 5481) throw new AssertionError("good URL");
        System.out.println("Url509Test OK (" + (checks + 1) + " checks)");
    }
}
