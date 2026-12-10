//! Live check for #656: an unload refuses to replace an existing client file,
//! the session survives, and unload_overwrite = true replaces the file.
//! Creates T656G_RS and drops it.
//!
//!   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
//!   SMARTWIRE_TEST_DB=<test db> cargo run --example unload_exclusive_656_e2e
use smartwire_rs::{ConnectOpts, Connection};

fn main() {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let hosts = env("SMARTWIRE_TEST_HOSTS");
    if hosts.is_empty() { eprintln!("set SMARTWIRE_TEST_HOSTS"); std::process::exit(2); }
    let mut fails = 0;
    for (k, host) in hosts.split(',').enumerate() {
        let dir = format!("/tmp/rs656_{}_{k}", std::process::id());
        std::fs::create_dir_all(&dir).unwrap();
        let target = format!("{dir}/t656.txt");
        for (root, overwrite) in [(false, false), (true, false), (false, true)] {
            let mut o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                         &env("SMARTWIRE_TEST_PASSWORD"));
            if root { o.local_data_dir = Some(dir.clone()); }
            o.unload_overwrite = overwrite;
            let mut c = Connection::connect(&o).expect("connect");
            let _ = c.query("DROP TABLE T656G_RS IF EXISTS");
            c.query("CREATE TABLE T656G_RS (i INTEGER)").unwrap();
            c.query("INSERT INTO T656G_RS VALUES (7)").unwrap();
            std::fs::write(&target, b"KEEP-ME\n").unwrap();
            let r = c.query(&format!("CREATE EXTERNAL TABLE '{target}' USING (REMOTESOURCE 'odbc' \
                DELIMITER '|') AS SELECT * FROM T656G_RS"));
            let body = std::fs::read_to_string(&target).unwrap_or_default();
            let ok = if overwrite { r.is_ok() && body == "7\n" }
                     else { matches!(&r, Err(e) if e.message().contains("unload_overwrite")) && body == "KEEP-ME\n" };
            let alive = c.query("SELECT 1").is_ok();
            println!("{} host{} root={root} overwrite={overwrite} session_alive={alive}",
                     if ok && alive { "ok  " } else { "FAIL" }, k + 1);
            if !(ok && alive) { fails += 1; if let Err(e) = &r { println!("  {}", e.message()); } }
            let _ = c.query("DROP TABLE T656G_RS IF EXISTS");
        }
        // unload_timestamp: a taken name gives NAME.YYYYMMDD-HHMMSS (local time).
        {
            let mut o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                         &env("SMARTWIRE_TEST_PASSWORD"));
            o.unload_timestamp = true;
            let mut c = Connection::connect(&o).expect("connect");
            let _ = c.query("DROP TABLE T656G_RST IF EXISTS");
            c.query("CREATE TABLE T656G_RST (i INTEGER)").unwrap();
            c.query("INSERT INTO T656G_RST VALUES (5)").unwrap();
            let target = format!("{dir}/t656t.txt");
            std::fs::write(&target, b"KEEP-ME\n").unwrap();
            let r = c.query(&format!("CREATE EXTERNAL TABLE '{target}' USING (REMOTESOURCE 'odbc' \
                DELIMITER '|') AS SELECT * FROM T656G_RST"));
            let notes = c.notices().to_vec();
            let made: Vec<String> = std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| n.starts_with("t656t.txt.") && n.len() == "t656t.txt.".len() + 15).collect();
            let ok = r.is_ok() && made.len() == 1
                && std::fs::read_to_string(format!("{dir}/{}", made[0])).unwrap_or_default() == "5\n"
                && notes.iter().any(|n| n.contains(&made[0]))
                && std::fs::read_to_string(&target).unwrap_or_default() == "KEEP-ME\n";
            println!("{} host{} timestamp: rows in {:?}", if ok { "ok  " } else { "FAIL" }, k + 1, made);
            if !ok { fails += 1; println!("  {:?} {notes:?}", r.err().map(|e| e.message().to_string())); }
            let _ = c.query("DROP TABLE T656G_RST IF EXISTS");
        }
        // Log rule: two loads with the same log name; the second log goes to
        // name.2 and a WARNING notice names it.
        {
            let mut o = ConnectOpts::new(host, &env("SMARTWIRE_TEST_DB"), &env("SMARTWIRE_TEST_USER"),
                                         &env("SMARTWIRE_TEST_PASSWORD"));
            o.local_data_dir = Some(dir.clone());
            let mut c = Connection::connect(&o).expect("connect");
            let data = format!("{dir}/in.txt");
            std::fs::write(&data, b"1\n2\n").unwrap();
            let _ = c.query("DROP TABLE T656G_RSL IF EXISTS");
            c.query("CREATE TABLE T656G_RSL (i INTEGER)").unwrap();
            let load = format!("INSERT INTO T656G_RSL SELECT * FROM EXTERNAL '{data}' (i INTEGER) \
                USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '{dir}')");
            let r1 = c.query(&load).is_ok();
            let r2 = c.query(&load).is_ok();
            let notes = c.notices().to_vec();
            let two = std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok())
                .any(|e| e.file_name().to_string_lossy().ends_with(".nzlog.2"));
            let named = notes.iter().any(|n| n.contains(".nzlog.2"));
            let ok = r1 && r2 && two && named;
            println!("{} host{} log rule: second log in .nzlog.2, notice names it", if ok { "ok  " } else { "FAIL" }, k + 1);
            if !ok { fails += 1; println!("  r1={r1} r2={r2} file={two} notices={notes:?}"); }
            let _ = c.query("DROP TABLE T656G_RSL IF EXISTS");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
    std::process::exit(if fails > 0 { 1 } else { 0 });
}
