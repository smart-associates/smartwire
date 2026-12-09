# Installing SmartWire Rust Library (package: `smartwire-rust`)

## 1. What you get

`libsmartwire_rs.so`/`.dylib` (Linux/macOS) or `smartwire_rs.dll` (Windows),
built from the pure-Rust driver for IBM® Netezza® (NPS): zero dependencies
(no ODBC, no C client libraries). The library name is deliberately
`smartwire_rs`, not `smartwire`, because the C driver package already uses
that name in the same `/usr/local/lib` directory.

**Limit of the packaged library.** The shared library exports no C symbols
(`nm -D --defined-only libsmartwire_rs.so` prints nothing). A C program or
another language cannot call it, and `rustc -l smartwire_rs` cannot use it,
because a cdylib carries no Rust metadata. To call SmartWire from C, install
the `smartwire` (C driver) package. To use SmartWire from Rust, add the crate
as a source dependency (step 5). Tracked in issue #784.

## 2. Prerequisites

- Linux/macOS: `sudo` access to install the package.
- Windows: administrator rights to run the MSI.
- Network access to your Netezza appliance's SQL port (default 5480).

## 3. Install

The file names in the `installers/` folder of the repository start with the
platform: `redhat_fedora-` for rpm, `ubuntu_debian-` for deb, `macos-` for pkg
and `windows-` for msi. In the commands below, `<version>` is the version in
the name of the file that you have. Run `ls installers/` to see it.

### RPM

```bash
sudo rpm -i redhat_fedora-smartwire-rust-<version>.rpm
```

Expected: exit code 0. Verify: `rpm -ql smartwire-rust` lists `/usr/local/lib/libsmartwire_rs.so`, the two
setup scripts in `/usr/local/share/smartwire/setup/` and the licence files.

### DEB

```bash
sudo dpkg -i ubuntu_debian-smartwire-rust-<version>.deb
```

Expected: `Setting up smartwire-rust (<version>) ...`. Verify with
`dpkg -L smartwire-rust`.

### macOS (.pkg)

```bash
sudo installer -pkg macos-smartwire-rust-<version>.pkg -target /
```

### MSI (Windows)

```powershell
msiexec /i windows-smartwire-rust-<version>.msi /qn /norestart /l*v install.log
```

Expected exit code `0` (or `3010` — reboot required; see the JDBC driver's
INSTALL.md step 3 for what that means and how to confirm the new file
actually landed).

## 4. Verify it worked

**Linux:**

```bash
ls -la /usr/local/lib/libsmartwire_rs.so
ldconfig -p | grep smartwire_rs
```

**Windows:**

```powershell
Get-Item "C:\Program Files\Smart Associates\SmartWire\bin\smartwire_rs.dll"
[Environment]::GetEnvironmentVariable("PATH", "Machine") -split ';' | Select-String "SmartWire"
```

Expected: the library file exists, and on Windows, the install's `bin`
directory appears in the machine `PATH` (open a NEW terminal to see it — an
already-open shell won't pick up the change).

## 5. First query

```rust
use smartwire_rs::{Connection, ConnectOpts, Value};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut conn = Connection::connect(&ConnectOpts::new(
        "your-appliance-host", "DEVELOPMENT", "admin", "yourpassword"))?;

    let rows = conn.query("SELECT CURRENT_CATALOG, CURRENT_USER")?.unwrap();
    for row in &rows.rows {
        println!("{:?} / {:?}", row[0], row[1]);
    }
    Ok(())
}
```

Use the crate as a source dependency. Do not link the installed library: it
exports no symbols. In your `Cargo.toml` (the package name is `smartwire`, the
library name is `smartwire_rs`):

```toml
[dependencies]
smartwire = { path = "/path/to/smartwire-drivers/smartwire-rust" }
# for securityLevel 2/3, add: features = ["tls"]
```

Then run `cargo run`.

Expected output: your database name and username, no connection error.

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| linker error: `cannot find -lsmartwire_rs`, or `unresolved import smartwire_rs` | the shared library exports no symbols and has no Rust metadata | Do not link it. Use the crate as a source dependency (step 5). |
| Connection refused/timeout | wrong host/port, firewall | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480`. |
| Windows: works in one terminal, not another opened before install | PATH changes only apply to NEW processes | Open a new terminal. |
| MSI exit code `3010` | file replacement deferred to reboot (something had the DLL open) | Reboot, then re-verify the file's timestamp/hash against release notes. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
