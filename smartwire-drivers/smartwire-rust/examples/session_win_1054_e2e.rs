//! Live check for #1054 on Windows: the driver reads the owner and the
//! DACL of a session file (contract 4.1 and 9.5). It makes a file in the
//! temporary folder, changes its ACL with icacls, and connects to a closed
//! local port: a trusted file gives a connect error, a file that another
//! account can write gives the refusal. No NPS system is needed.
//!
//!   cargo run --example session_win_1054_e2e          (on Windows)
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    if !cfg!(windows) { println!("skip: this check runs on Windows only"); return; }
    let dir = std::env::temp_dir().join(format!("i1054_{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("session.conf");
    std::fs::write(&file, "[default]\nquery_timeout = 600\n").unwrap();
    let path = file.to_string_lossy().into_owned();
    let icacls = |args: &[&str]| {
        let out = std::process::Command::new("icacls").arg(&path).args(args).output().expect("icacls runs");
        assert!(out.status.success(), "icacls {args:?}: {}", String::from_utf8_lossy(&out.stdout));
    };
    // A closed port: the connect fails after the session files were read.
    let try_connect = || {
        let mut o = ConnectOpts::new("127.0.0.1", "d", "u", "p");
        o.port = 1;
        Connection::connect(&o).err().map(|e| e.message().to_string()).unwrap_or_else(|| "connected".into())
    };
    let mut fails = 0;
    let mut check = |name: &str, ok: bool, detail: &str| {
        if !ok { fails += 1; }
        println!("{} {name}: {detail}", if ok { "ok  " } else { "FAIL" });
    };
    std::env::set_var("SMARTWIRE_SESSION_MACHINE_FILE", "");
    std::env::set_var("SMARTWIRE_SESSION_USER_FILE", &path);
    let e = try_connect();
    check("a user file with the default ACL is accepted", !e.contains("refused: ") && !e.contains("session file"), &e);
    icacls(&["/grant", "*S-1-5-32-545:(W)"]);
    let e = try_connect();
    check("a user file that Users can write is refused", e.contains("is refused") && e.contains("S-1-5-32-545")
          && e.contains("may write"), &e);
    icacls(&["/remove:g", "*S-1-5-32-545"]);
    let e = try_connect();
    check("the file is accepted again after the right is removed", !e.contains("refused: ") && !e.contains("session file"), &e);
    icacls(&["/grant", "*S-1-5-32-545:(R)"]);
    let e = try_connect();
    check("a read right of Users is accepted", !e.contains("refused: ") && !e.contains("session file"), &e);
    // The same file as the machine file: the current user can write it (or
    // owns it), and a machine file must be writable by the system only.
    std::env::set_var("SMARTWIRE_SESSION_USER_FILE", "");
    std::env::set_var("SMARTWIRE_SESSION_MACHINE_FILE", &path);
    let e = try_connect();
    check("a machine file in a user folder is refused", e.contains("is refused"), &e);
    let _ = std::fs::remove_dir_all(&dir);
    if fails > 0 { eprintln!("{fails} check(s) failed"); std::process::exit(1); }
    println!("all checks passed");
}
