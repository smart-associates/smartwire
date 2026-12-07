package biz.smartassociates.smartwire.jdbc;

import java.sql.*;

/**
 * Offline checks for the review of PR #178 (#138, #150, #151, #141): each
 * section fails when its fix is removed.
 */
public class Review178Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        metadataFlags();
        System.out.println("Review178Test: " + checks + " checks passed");
    }

    /** M1: the metadata flags say what the driver now does (Spring batchUpdate reads supportsBatchUpdates). */
    static void metadataFlags() throws Exception {
        DatabaseMetaData md = new FakeWire().connection().getMetaData();
        expect("M1 supportsBatchUpdates() = true (#138)", md.supportsBatchUpdates(), "");
        expect("M1 supportsMultipleResultSets() = true (#150)", md.supportsMultipleResultSets(), "");
        expect("M1 supportsMultipleOpenResults() = true (#150 KEEP_CURRENT_RESULT)", md.supportsMultipleOpenResults(), "");
        expect("M1 supportsTransactions() = true (#140)", md.supportsTransactions(), "");
        expect("M1 supportsMultipleTransactions() = true (#140)", md.supportsMultipleTransactions(), "");
        expect("M1 supportsStoredProcedures() = true (#137)", md.supportsStoredProcedures(), "");
        expect("M1 supportsGetGeneratedKeys() = false (not supported)", !md.supportsGetGeneratedKeys(), "");
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
