# Installing SmartWire C Library (package: `smartwire`)

## 1. What you get

A shared library (`libsmartwire.so`/`.dylib`) plus static archive
(`libsmartwire.a`) and header (`smartwire.h`): a client library for IBM®
Netezza® that speaks the NPS wire protocol directly, with no ODBC layer and
no IBM client binaries. This is also the FFI foundation the PHP driver binds
against — install this first if you plan to use SmartWire for PHP.

No Windows package exists for this driver (see issue #7: the socket layer is
POSIX-only). Linux and macOS only.

## 2. Prerequisites

- Linux: `sudo` access to install the package.
- macOS: admin rights (`sudo`) for `installer`, or drag-and-drop through the
  GUI installer.
- OpenSSL runtime present for TLS (`openssl-libs` on rpm-based distros,
  `libssl3` on Debian/Ubuntu — both are declared package dependencies and
  will be pulled in automatically). **On macOS, TLS is currently disabled at
  build time** (no OpenSSL dev headers on the packaging host) — connections
  are unencrypted; tunnel over SSH/stunnel if your network isn't trusted.

## 3. Install

### RPM

```bash
sudo rpm -i smartwire-0.1.0.rpm
```

Expected: no error output, exit code 0. Verify:

```bash
rpm -ql smartwire
```

Expected: exactly three lines — `/usr/local/lib/libsmartwire.so`,
`/usr/local/lib/libsmartwire.a`, `/usr/local/include/smartwire.h`.

### DEB

```bash
sudo dpkg -i smartwire-0.1.0.deb
```

Expected: `Setting up smartwire (0.1.0) ...`, no `Errors were encountered`
line. Verify: `dpkg -L smartwire` lists the same three files as above.

### macOS (.pkg)

```bash
sudo installer -pkg smartwire-0.1.0.pkg -target /
```

Expected: `installer: The install was successful.` printed to stdout.

## 4. Verify it worked

```bash
ls -la /usr/local/lib/libsmartwire.* /usr/local/include/smartwire.h
ldconfig -p | grep smartwire   # Linux only — confirms the dynamic linker sees it
```

Expected: all three files present with today's (or the release's) date, and
on Linux, `libsmartwire.so` listed by `ldconfig -p`. If `ldconfig -p` shows
nothing, run `sudo ldconfig` once (the rpm/deb post-install script normally
does this for you).

## 5. First query

```c
#include "smartwire.h"
#include <stdio.h>

int main(void) {
    char err[256];
    smartwire_conn *c = smartwire_connect("your-appliance-host", 5480,
                            "DEVELOPMENT", "admin", "yourpassword", 0,
                            err, sizeof err);
    if (!c) { fprintf(stderr, "connect failed: %s\n", err); return 1; }

    smartwire_result *r = smartwire_query(c, "SELECT CURRENT_DB, CURRENT_USER");
    if (!r) { fprintf(stderr, "query failed: %s\n", smartwire_error(c)); return 1; }
    for (int i = 0; i < smartwire_nrows(r); i++)
        printf("%s / %s\n", smartwire_value(r, i, 0), smartwire_value(r, i, 1));
    smartwire_result_free(r);
    return 0;
}
```

Build and run:

```bash
cc -O2 -o test_conn test_conn.c -lsmartwire
./test_conn
```

Expected output: your database name and username, e.g. `DEVELOPMENT / admin`,
with no `connect failed` or `query failed` line.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `cc: cannot find -lsmartwire` | linker doesn't see `/usr/local/lib` | Add `-L/usr/local/lib` to the compile line, or run `sudo ldconfig` once after install. |
| `connect failed: ...timed out...` | firewall or wrong host/port | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480` confirms basic TCP reachability before debugging further. |
| `connect failed: ...TLS...` on macOS | TLS is compiled OFF on this platform (no OpenSSL headers at build time) | Tunnel the connection (SSH/stunnel) instead of requesting TLS from the driver, or use `smartwire_connect` with the TLS flag off. |
| Header not found at compile time | `smartwire.h` not on the include path | Add `-I/usr/local/include`, or confirm step 4's file listing actually found it. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
