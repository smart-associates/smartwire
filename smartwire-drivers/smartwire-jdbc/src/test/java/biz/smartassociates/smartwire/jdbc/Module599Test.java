package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

/**
 * #599: getParentLogger returns the driver logger (it threw), and the
 * jdk.net WARNING names the real cause: on the module path the runtime has
 * jdk.net but does not resolve it. Live proof: the module-path run in the PR.
 */
public class Module599Test {
    public static void main(String[] args) throws Exception {
        java.util.logging.Logger l = new SmartWireDriver().getParentLogger();
        if (!"biz.smartassociates.smartwire.jdbc".equals(l.getName())) throw new AssertionError(l.getName());
        if (!SmartWireConnection.LOG.getName().startsWith(l.getName())) throw new AssertionError("connection logger is not a child");
        java.lang.reflect.Method m = WireConnection.class.getDeclaredMethod("jdkNetMessage", boolean.class);
        m.setAccessible(true);
        String onPath = (String) m.invoke(null, true), trimmed = (String) m.invoke(null, false);
        if (!onPath.contains("--add-modules jdk.net") || onPath.contains("has no jdk.net")) throw new AssertionError(onPath);
        if (!trimmed.contains("has no jdk.net")) throw new AssertionError(trimmed);
        System.out.println("[OK] Module599Test");
    }
}
