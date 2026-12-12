//! (#1054, contract 4.1 and 9.5) The trust check of a session file on
//! Windows: the owner and the DACL of the open file and of its folder.
//!
//! `C:\ProgramData` lets a standard user create files, so a machine file
//! and its folder must be owned by SYSTEM, Administrators or
//! TrustedInstaller, and no other account may hold a write-type right on
//! either. A user file may also be owned by the current user, and that
//! user may write it.
//!
//! [`acl_verdict`] is the pure decision. It is the port of
//! `windows_acl_verdict` of the Python reference driver, and the tests run
//! on every system. The `sys` part reads the security descriptor through
//! advapi32 (no dependency) and compiles only on Windows.

/// SYSTEM, Administrators, TrustedInstaller.
pub(crate) const TRUSTED_SIDS: [&str; 3] = [
    "S-1-5-18",
    "S-1-5-32-544",
    "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
];
/// write data or add file, append or add subfolder, write EA, delete
/// child, DELETE, WRITE_DAC, WRITE_OWNER, MAXIMUM_ALLOWED, GENERIC_ALL,
/// GENERIC_WRITE.
pub(crate) const WRITE_MASK: u32 = 0x2 | 0x4 | 0x10 | 0x40 | 0x10000 | 0x40000 | 0x80000
    | 0x0200_0000 | 0x1000_0000 | 0x4000_0000;
const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
const ACCESS_DENIED_ACE_TYPE: u8 = 1;
const INHERIT_ONLY_ACE: u8 = 0x08;

/// One entry of a DACL: type, flags, the SID as text (`None` for an entry
/// type whose layout the driver does not know) and the access mask.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Ace {
    pub ace_type: u8,
    pub flags: u8,
    pub sid: Option<String>,
    pub mask: u32,
}

/// The decision over a Windows security descriptor. `trust` is "machine"
/// (also the site catalog) or "user". `aces` is `None` for a NULL DACL
/// (every user has full access). Gives `None` when the object is
/// acceptable, else the reason of the refusal.
pub(crate) fn acl_verdict(trust: &str, owner_sid: &str, aces: Option<&[Ace]>, user_sid: Option<&str>) -> Option<String> {
    let user = if trust == "user" { user_sid } else { None };
    let trusted = |sid: &str| TRUSTED_SIDS.contains(&sid) || user == Some(sid);
    if !trusted(owner_sid) {
        return Some(format!("it is owned by {owner_sid}, not {}SYSTEM, Administrators or TrustedInstaller",
                            if trust == "user" { "the current user, " } else { "" }));
    }
    let Some(aces) = aces else { return Some("it has no DACL, so every user can write it".into()); };
    for a in aces {
        // An inherit-only entry applies to children, not to this object.
        if a.flags & INHERIT_ONLY_ACE != 0 { continue; }
        if a.ace_type == ACCESS_DENIED_ACE_TYPE { continue; }
        if a.ace_type != ACCESS_ALLOWED_ACE_TYPE {
            // An allow entry of another type (object, callback): the driver
            // cannot read its SID, so a write right in it is refused.
            if a.mask & WRITE_MASK != 0 {
                return Some(format!("it has an allow entry of type {} that the driver cannot check", a.ace_type));
            }
            continue;
        }
        if a.mask & WRITE_MASK != 0 && !a.sid.as_deref().is_some_and(trusted) {
            return Some(format!("{} may write or change it (mask 0x{:08x})",
                                a.sid.as_deref().unwrap_or("an unknown account"), a.mask));
        }
    }
    None
}

#[cfg(windows)]
pub(crate) mod sys {
    use super::Ace;
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;

    type Handle = *mut c_void;
    const SE_FILE_OBJECT: u32 = 1;
    const OWNER_SECURITY_INFORMATION: u32 = 0x1;
    const DACL_SECURITY_INFORMATION: u32 = 0x4;
    const TOKEN_QUERY: u32 = 0x8;
    const TOKEN_USER: u32 = 1;

    #[link(name = "advapi32")]
    extern "system" {
        fn GetSecurityInfo(handle: Handle, object_type: u32, info: u32, owner: *mut *mut c_void,
                           group: *mut *mut c_void, dacl: *mut *mut c_void, sacl: *mut *mut c_void,
                           descriptor: *mut *mut c_void) -> u32;
        fn GetNamedSecurityInfoW(name: *const u16, object_type: u32, info: u32, owner: *mut *mut c_void,
                                 group: *mut *mut c_void, dacl: *mut *mut c_void, sacl: *mut *mut c_void,
                                 descriptor: *mut *mut c_void) -> u32;
        fn ConvertSidToStringSidW(sid: *mut c_void, out: *mut *mut u16) -> i32;
        fn GetAce(acl: *mut c_void, index: u32, ace: *mut *mut c_void) -> i32;
        fn OpenProcessToken(process: Handle, access: u32, token: *mut Handle) -> i32;
        fn GetTokenInformation(token: Handle, class: u32, info: *mut c_void, len: u32, ret: *mut u32) -> i32;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn LocalFree(mem: *mut c_void) -> *mut c_void;
        fn GetCurrentProcess() -> Handle;
        fn CloseHandle(h: Handle) -> i32;
    }

    fn last_error() -> String { std::io::Error::last_os_error().to_string() }

    /// The text form of a SID (`S-1-5-18`).
    unsafe fn sid_text(sid: *mut c_void) -> Result<String, String> {
        let mut out: *mut u16 = std::ptr::null_mut();
        if ConvertSidToStringSidW(sid, &mut out) == 0 { return Err(last_error()); }
        let mut len = 0;
        while *out.add(len) != 0 { len += 1; }
        let text = String::from_utf16_lossy(std::slice::from_raw_parts(out, len));
        LocalFree(out as *mut c_void);
        Ok(text)
    }

    /// What to read the security of: the open file, or a folder by path.
    pub(crate) enum Target<'a> { Handle(Handle), Path(&'a std::path::Path) }

    /// The owner SID and the DACL entries; `None` for a NULL DACL.
    pub(crate) fn security(target: &Target<'_>) -> Result<(String, Option<Vec<Ace>>), String> {
        let (mut owner, mut dacl, mut sd) = (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
        let info = OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION;
        // SAFETY: the out pointers are valid; the descriptor is freed below.
        let rc = unsafe {
            match target {
                Target::Handle(h) => GetSecurityInfo(*h, SE_FILE_OBJECT, info, &mut owner, std::ptr::null_mut(),
                                                     &mut dacl, std::ptr::null_mut(), &mut sd),
                Target::Path(p) => {
                    let w: Vec<u16> = p.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
                    GetNamedSecurityInfoW(w.as_ptr(), SE_FILE_OBJECT, info, &mut owner, std::ptr::null_mut(),
                                          &mut dacl, std::ptr::null_mut(), &mut sd)
                }
            }
        };
        if rc != 0 { return Err(std::io::Error::from_raw_os_error(rc as i32).to_string()); }
        // SAFETY: owner and dacl point into sd, which lives until LocalFree.
        let r = unsafe { read(owner, dacl) };
        unsafe { LocalFree(sd); }
        r
    }

    unsafe fn read(owner: *mut c_void, dacl: *mut c_void) -> Result<(String, Option<Vec<Ace>>), String> {
        if owner.is_null() { return Err("the object has no owner".into()); }
        let owner_sid = sid_text(owner)?;
        if dacl.is_null() { return Ok((owner_sid, None)); }
        // ACL header: revision u8, pad u8, size u16, AceCount u16, pad u16.
        let count = std::ptr::read_unaligned((dacl as *const u8).add(4) as *const u16);
        let mut aces = Vec::with_capacity(count as usize);
        for i in 0..count as u32 {
            let mut ace: *mut c_void = std::ptr::null_mut();
            if GetAce(dacl, i, &mut ace) == 0 { return Err(last_error()); }
            // ACE header: type u8, flags u8, size u16; then the mask u32.
            let b = ace as *const u8;
            let (ace_type, flags) = (*b, *b.add(1));
            let mask = std::ptr::read_unaligned(b.add(4) as *const u32);
            // Only the plain allow and deny entries have the SID at offset 8.
            let sid = if ace_type <= 1 { Some(sid_text(b.add(8) as *mut c_void)?) } else { None };
            aces.push(Ace { ace_type, flags, sid, mask });
        }
        Ok((owner_sid, Some(aces)))
    }

    /// The SID of the user of this process.
    pub(crate) fn user_sid() -> Result<String, String> {
        // SAFETY: plain Win32 calls with valid out pointers; the token is closed.
        unsafe {
            let mut token: Handle = std::ptr::null_mut();
            if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 { return Err(last_error()); }
            let mut size = 0u32;
            GetTokenInformation(token, TOKEN_USER, std::ptr::null_mut(), 0, &mut size);
            // u64 elements: the buffer is aligned for the pointer at its start.
            let mut buf = vec![0u64; (size as usize).div_ceil(8).max(1)];
            let ok = GetTokenInformation(token, TOKEN_USER, buf.as_mut_ptr() as *mut c_void, size, &mut size);
            let r = if ok == 0 { Err(last_error()) } else {
                // TOKEN_USER starts with SID_AND_ATTRIBUTES: the SID pointer first.
                sid_text(*(buf.as_ptr() as *const *mut c_void))
            };
            CloseHandle(token);
            r
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const USER: &str = "S-1-5-21-1-2-3-1001";
    const OTHER: &str = "S-1-5-21-1-2-3-1002";
    const USERS: &str = "S-1-5-32-545";
    fn allow(sid: &str, mask: u32) -> Ace { Ace { ace_type: 0, flags: 0, sid: Some(sid.into()), mask } }

    /// The owner rule: a machine file needs a system owner; a user file
    /// may also be owned by the current user.
    #[test]
    fn owner_must_be_trusted_1054() {
        let aces = [allow(TRUSTED_SIDS[0], 0x1f01ff)];
        for sid in TRUSTED_SIDS {
            assert_eq!(acl_verdict("machine", sid, Some(&aces), None), None);
            assert_eq!(acl_verdict("user", sid, Some(&aces), Some(USER)), None);
        }
        assert!(acl_verdict("machine", USER, Some(&aces), Some(USER)).unwrap().contains("owned by"));
        assert_eq!(acl_verdict("user", USER, Some(&aces), Some(USER)), None);
        assert!(acl_verdict("user", OTHER, Some(&aces), Some(USER)).unwrap().contains("the current user"));
        assert!(acl_verdict("user", USER, Some(&aces), None).is_some(), "no known user: only the system owners");
    }

    /// A NULL DACL gives every user full access: refused.
    #[test]
    fn null_dacl_is_refused_1054() {
        assert!(acl_verdict("machine", TRUSTED_SIDS[1], None, None).unwrap().contains("no DACL"));
        assert_eq!(acl_verdict("machine", TRUSTED_SIDS[1], Some(&[]), None), None, "an empty DACL gives no access");
    }

    /// Each write-type right of another account is refused; read rights
    /// are not. The measured ProgramData entry (Users: add file, add
    /// subfolder) is refused.
    #[test]
    fn write_right_of_another_account_is_refused_1054() {
        let owner = TRUSTED_SIDS[1];
        for bit in [0x2u32, 0x4, 0x10, 0x40, 0x10000, 0x40000, 0x80000, 0x0200_0000, 0x1000_0000, 0x4000_0000] {
            let why = acl_verdict("machine", owner, Some(&[allow(USERS, bit)]), None);
            assert!(why.as_deref().is_some_and(|w| w.contains(USERS) && w.contains("may write")), "bit {bit:#x}: {why:?}");
            assert_eq!(acl_verdict("machine", owner, Some(&[allow(TRUSTED_SIDS[0], bit)]), None), None);
        }
        // read, execute, read attributes, READ_CONTROL, SYNCHRONIZE, GENERIC_READ, GENERIC_EXECUTE
        assert_eq!(acl_verdict("machine", owner, Some(&[allow(USERS, 0x1200a9 | 0x8000_0000 | 0x2000_0000)]), None), None);
        assert!(acl_verdict("machine", owner, Some(&[allow(USERS, 0x2 | 0x4)]), None).is_some());
        // The current user may write a user file, never a machine file.
        assert_eq!(acl_verdict("user", USER, Some(&[allow(USER, 0x1f01ff)]), Some(USER)), None);
        assert!(acl_verdict("machine", owner, Some(&[allow(USER, 0x1f01ff)]), Some(USER)).is_some());
        assert!(acl_verdict("user", USER, Some(&[allow(OTHER, 0x2)]), Some(USER)).is_some());
    }

    /// Inherit-only and deny entries give no right on the object. An allow
    /// entry of a type the driver cannot read is refused when it can write.
    #[test]
    fn entry_types_and_flags_1054() {
        let owner = TRUSTED_SIDS[1];
        let inherit_only = Ace { ace_type: 0, flags: 0x08 | 0x01, sid: Some(USERS.into()), mask: 0x1f01ff };
        assert_eq!(acl_verdict("machine", owner, Some(&[inherit_only]), None), None);
        let deny = Ace { ace_type: 1, flags: 0, sid: Some(USERS.into()), mask: 0x1f01ff };
        assert_eq!(acl_verdict("machine", owner, Some(&[deny]), None), None);
        let object_allow = Ace { ace_type: 5, flags: 0, sid: None, mask: 0x2 };
        assert!(acl_verdict("machine", owner, Some(&[object_allow]), None).unwrap().contains("cannot check"));
        let object_read = Ace { ace_type: 5, flags: 0, sid: None, mask: 0x1 };
        assert_eq!(acl_verdict("machine", owner, Some(&[object_read]), None), None);
        let no_sid = Ace { ace_type: 0, flags: 0, sid: None, mask: 0x2 };
        assert!(acl_verdict("machine", owner, Some(&[no_sid]), None).is_some());
    }
}
