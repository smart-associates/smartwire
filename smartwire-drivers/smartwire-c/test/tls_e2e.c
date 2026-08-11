/* Live TLS: security_level 2 (prefer) and 3 (require) on both generations. */
#include "smartwire.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void)
{
    /* Hosts come from the environment so no lab address is committed.
     *   SMARTWIRE_TEST_HOSTS="hostA,hostB" ./tls_e2e */
    const char *hosts_env = getenv("SMARTWIRE_TEST_HOSTS");
    if (!hosts_env || !*hosts_env) {
        fprintf(stderr, "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n");
        return 2;
    }
    char buf[1024];
    snprintf(buf, sizeof buf, "%s", hosts_env);
    const char *hosts[16];
    int nhosts = 0;
    char *tok = strtok(buf, ",");
    while (tok && nhosts < 16) {
        hosts[nhosts++] = tok;
        tok = strtok(NULL, ",");
    }
    int rc = 0;
    for (int h = 0; h < nhosts; h++)
        for (int lvl = 2; lvl <= 3; lvl++) {
            char err[256];
            smartwire_conn *c = smartwire_connect(hosts[h], 5480, "DEVELOPMENT", "admin",
                                    "password", lvl, err, sizeof err);
            if (!c) {
                printf("[%s] security_level=%d -> [FAIL] %s\n", hosts[h], lvl, err);
                rc = 1;
                continue;
            }
            smartwire_result *r = smartwire_query(c, "SELECT 1");
            if (r && smartwire_nrows(r) == 1 && strcmp(smartwire_value(r, 0, 0), "1") == 0)
                printf("[%s] security_level=%d -> SELECT 1 = 1\n", hosts[h], lvl);
            else {
                printf("[%s] security_level=%d -> [FAIL] %s\n", hosts[h], lvl, smartwire_error(c));
                rc = 1;
            }
            if (r) smartwire_result_free(r);
            smartwire_close(c);
        }
    return rc;
}
