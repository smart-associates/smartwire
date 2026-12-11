# Using the SmartWire Rust driver

SmartWire for Rust is a crate. It has no rpm, deb, pkg or msi installer
package. The shared library that the crate builds (`libsmartwire_rs.so`)
exports no C symbols, so no other language can call it and `rustc` cannot link
it. For that reason the installer packages were dropped (issue #784).

- To call SmartWire from C, or from a language that loads C libraries, install
  the `smartwire` (C driver) package.
- To use SmartWire from Rust, add the crate as a Cargo dependency (below).

## 1. Prerequisites

- A Rust toolchain (`cargo`).
- Network access to your Netezza appliance's SQL port (default 5480).

## 2. Add the dependency

The package name is `smartwire`. The library name, which you import, is
`smartwire_rs`.

```bash
cargo add smartwire
# for securityLevel 2/3: cargo add smartwire --features tls
```

A checkout of the repository works as a path dependency:

```toml
[dependencies]
smartwire = { path = "/path/to/smartwire-drivers/smartwire-rust" }
```

A git dependency works the same way:
`smartwire = { git = "<repository url>" }`.

## 3. First query

```rust
use smartwire_rs::{Connection, ConnectOpts};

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

Run `cargo run`. Expected output: your database name and username, no
connection error.

## 4. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `unresolved import smartwire_rs` | the dependency is missing from `Cargo.toml` | Add it as in step 2. Do not link the shared library. |
| Connection refused/timeout | wrong host/port, firewall | `python3 packaging/smartwire-diagnose.py --probe your-appliance-host:5480`. |

---

IBM®, Netezza®, and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.
