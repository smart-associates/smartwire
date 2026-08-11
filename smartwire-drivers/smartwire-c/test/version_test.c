/*
 * Proves the SHARED LIBRARY carries its own version at runtime. This matters
 * for package verification: a compile-time macro from the header cannot tell
 * us which .so the installer actually put on disk, so smartwire_libversion() must be
 * a real exported symbol compiled into the library.
 */
#include <stdio.h>
#include <string.h>
#include "smartwire.h"

int main(void) {
    const char *v = smartwire_libversion();
    if (!v || strcmp(v, SMARTWIRE_VERSION) != 0) {
        fprintf(stderr, "FAIL: smartwire_libversion()=%s expected %s\n",
                v ? v : "(null)", SMARTWIRE_VERSION);
        return 1;
    }
    printf("ok smartwire_libversion=%s\n", v);
    return 0;
}
