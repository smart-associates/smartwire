/* Live Kerberos E2E: connect with NO password using the ambient ticket cache
 * and prove the session really is the Kerberos principal.
 *
 * Host, database and user come from argv (not baked in) so this test carries
 * no site-specific realm/principal/appliance names:
 *     ./build/krb_e2e <appliance-fqdn> [database] [user]
 * The FQDN matters: it is the host component of the SPN netezza/<host>@<REALM>.
 */
#include "smartwire.h"
#include <stdio.h>

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <appliance-fqdn> [database] [user]\n", argv[0]);
        return 2;
    }
    const char *host = argv[1];
    const char *db   = argc > 2 ? argv[2] : "SYSTEM";
    const char *user = argc > 3 ? argv[3] : NULL;

    char err[512];
    smartwire_conn *c = smartwire_connect_kerberos(host, 5480, db, user ? user : "",
                            0, err, sizeof err);
    if (!c) { printf("[KRB5] [FAIL] %s\n", err); return 1; }

    smartwire_result *r = smartwire_query(c, "SELECT CURRENT_USER");
    if (!r || smartwire_nrows(r) != 1) {
        printf("[KRB5] [FAIL] SELECT CURRENT_USER: %s\n", smartwire_error(c));
        if (r) smartwire_result_free(r);
        smartwire_close(c);
        return 1;
    }
    printf("[KRB5] CURRENT_USER = %s\n", smartwire_value(r, 0, 0));
    smartwire_result_free(r);
    smartwire_close(c);
    return 0;
}
