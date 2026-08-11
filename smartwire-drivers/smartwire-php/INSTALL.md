# Installing SmartWire for PHP (package: `smartwire-php`)

## 1. What you get

`SmartWire.php` — a pure-PHP FFI binding over the SmartWire C library
(package `smartwire`) for IBM® Netezza® (NPS). No compiled PHP extension, no
PDO_ODBC bridge. **This driver does nothing on its own** — it loads the C
library at runtime via FFI, so `smartwire` (the C library package) MUST be
installed first, on the same machine.

No Windows package exists yet for this driver (it depends on `smartwire`,
which has no Windows build — see issue #7).

## 2. Prerequisites

- **The `smartwire` (C library) package installed first** — see
  `smartwire-drivers/smartwire-c/INSTALL.md`. This is a hard dependency, not
  optional; rpm/deb declare it and will refuse to install without it, but a
  manually-copied `.php` file will NOT enforce this for you.
- PHP ≥ 8.0 with the FFI extension enabled: `ffi.enable=1` in `php.ini`, or
  run PHP with `-d ffi.enable=1`.
- `sudo`/admin rights to install the package.

## 3. Install

### RPM

```bash
sudo rpm -i smartwire-php-0.1.0.rpm
```

Expected: rpm resolves and requires the `smartwire` package automatically —
if it's missing, the command fails with `Failed dependencies: smartwire`
rather than installing something unusable. Install `smartwire`'s rpm first
if you see that.

Verify: `rpm -ql smartwire-php` should list exactly
`/usr/local/lib/smartwire/SmartWire.php`.

### DEB

```bash
sudo dpkg -i smartwire-php-0.1.0.deb
```

If `smartwire` (the C library) isn't already installed, `dpkg` will report
unmet dependencies; run `sudo apt-get install -f` afterward, or install
`smartwire`'s deb first.

### macOS (.pkg)

```bash
sudo installer -pkg smartwire-php-0.1.0.pkg -target /
```

The `.pkg` format has no dependency mechanism (unlike rpm/deb), so this
package's preinstall script checks for `smartwire` itself and **refuses with
a plain-English message** if it's missing, rather than installing a driver
that will fail at first use. If you see that message, install
`smartwire-<version>.pkg` first.

## 4. Verify it worked

```bash
php -d ffi.enable=1 -r '
require "/usr/local/lib/smartwire/SmartWire.php";
echo class_exists("SmartAssociates\\SmartWire\\SmartWire") ? "loaded OK\n" : "NOT FOUND\n";
'
```

Expected output: `loaded OK`. If you get a fatal error mentioning
`libsmartwire`, the C library dependency (step 2) isn't actually installed
or isn't on the library search path — see the C library's own INSTALL.md
step 4.

## 5. First query

```php
<?php
require '/usr/local/lib/smartwire/SmartWire.php';
use SmartAssociates\SmartWire\SmartWire;

$nz = SmartWire::connect('your-appliance-host', 'DEVELOPMENT', 'admin', 'yourpassword');
foreach ($nz->query('SELECT CURRENT_DB, CURRENT_USER') as $row) {
    echo implode(' / ', $row), "\n";
}
$nz->close();
```

Run with `php -d ffi.enable=1 first_query.php`.

Expected output: your database name and username, e.g. `DEVELOPMENT / admin`.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `FFI\Exception: Failed loading library 'libsmartwire...'` | `smartwire` C library not installed, or not on the default search path | Install `smartwire`'s package for your platform first (step 2); or set the `SMARTWIRE_LIB` environment variable to the library's full path. |
| `Call to undefined function FFI\cdef()` / FFI-related fatal at require time | `ffi.enable` not set | Add `-d ffi.enable=1` to your PHP invocation, or set it in `php.ini` and restart PHP-FPM/your web server. |
| Connection refused/timeout | wrong host/port, firewall | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480`. |
| `rpm`/`dpkg` refuses to install citing `smartwire` | dependency not installed | Install the `smartwire` C library package first — see its own INSTALL.md. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
