package biz.smartassociates.smartwire.jdbc;

import java.util.Map;

/**
 * #510: the escape translation runs before the bound values are placed, so
 * the '?' markers keep their text order. A form that reorders its arguments
 * sends parameter 1 to the place of argument 2. Every form must therefore
 * use $1, $2, ... in ascending order, and LOCATE must keep its order.
 */
public class Locate510Test {
    public static void main(String[] args) throws Exception {
        String t = Escapes.translate("SELECT {fn LOCATE(?, ?)}");
        if (!t.equals("SELECT POSITION(? IN ?)")) throw new AssertionError("LOCATE: " + t);
        int n = 0;
        for (Map<String, String[]> m : java.util.Arrays.asList(Escapes.NUMERIC, Escapes.STRING, Escapes.TIMEDATE, Escapes.SYSTEM))
            for (Map.Entry<String, String[]> e : m.entrySet())
                for (String f : e.getValue()) {
                    if (f == null) continue;
                    int last = 0;
                    for (int i = 0; i + 1 < f.length(); i++)
                        if (f.charAt(i) == '$' && Character.isDigit(f.charAt(i + 1))) {
                            int d = f.charAt(i + 1) - '0';
                            // #689: a repeat of the same argument is allowed; Escapes
                            // refuses a '?' marker in a repeated argument.
                            if (d != last + 1 && d != last) throw new AssertionError(e.getKey() + " reorders its arguments: " + f);
                            last = d;
                        }
                    n++;
                }
        System.out.println("Locate510Test OK (" + n + " forms)");
    }
}
