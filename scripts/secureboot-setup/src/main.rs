use serde::Deserialize;
use std::collections::HashSet;
use std::env;
use std::ffi::{CString, OsString};
use std::fmt::Write as _;
use std::fs::{self, File, OpenOptions};
use std::io::{self, IsTerminal, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const EFI: &str = "/sys/firmware/efi/efivars";
const STATE: &str = "/var/lib/sbctl";
const BACKUP: &str = "/var/lib/sbctl/before-enrollment";
const IMAGE: &str = "/boot/EFI/systemd/systemd-bootx64.efi";
const FALLBACK_IMAGE: &str = "/boot/EFI/BOOT/BOOTX64.EFI";
const CONFIG: &str = "/boot/loader/loader.conf";
const CERT_WARN_SECS: &str = "7776000";
const X509: [u8; 16] = [0xa1, 0x59, 0xc0, 0xa5, 0xe4, 0x94, 0xa7, 0x4a, 0x87, 0xb5, 0xab, 0x15, 0x5c, 0x2b, 0xf0, 0x72];
const SHA256: [u8; 16] = [0x26, 0x16, 0xc4, 0xc1, 0x4c, 0x50, 0x92, 0x40, 0xac, 0xa9, 0x41, 0xf9, 0x36, 0x93, 0x43, 0x28];
type Result<T, E = Box<dyn std::error::Error>> = std::result::Result<T, E>;

#[derive(Debug)]
struct Stopped;
impl std::fmt::Display for Stopped {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("Stopped") }
}
impl std::error::Error for Stopped {}

enum Mode {
    Setup(PathBuf),
    Status,
    VerifyBackup(PathBuf),
}

struct Session { signal: Arc<AtomicUsize> }
impl Session {
    fn interrupted(&self) -> Result<()> {
        let signal = self.signal.load(Ordering::SeqCst);
        if signal != 0 { return Err(format!("Interrupted by signal {signal}").into()); }
        Ok(())
    }

    fn run(&self, command: &mut Command, capture: bool) -> Result<Vec<u8>> {
        self.command(command, capture, false)
    }

    fn command(&self, command: &mut Command, capture: bool, cleanup: bool) -> Result<Vec<u8>> {
        if !cleanup { self.interrupted()?; }
        let mut output = if capture { Some(tempfile::tempfile()?) } else { None };
        if let Some(file) = &output { command.stdout(Stdio::from(file.try_clone()?)); }
        if cleanup {
            unsafe {
                command.pre_exec(|| {
                    let mut mask = std::mem::zeroed();
                    libc::sigemptyset(&mut mask);
                    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] { libc::sigaddset(&mut mask, signal); }
                    if libc::sigprocmask(libc::SIG_BLOCK, &mask, std::ptr::null_mut()) != 0 { return Err(io::Error::last_os_error()); }
                    Ok(())
                });
            }
        }
        let mut child = command.spawn()?;
        let mut forwarded = false;
        let status = loop {
            if let Some(status) = child.try_wait()? { break status; }
            let signal = self.signal.load(Ordering::SeqCst);
            if !cleanup && signal != 0 && !forwarded {
                unsafe { libc::kill(child.id() as libc::pid_t, signal as libc::c_int); }
                forwarded = true;
            }
            thread::sleep(Duration::from_millis(50));
        };
        if !cleanup { self.interrupted()?; }
        if !status.success() { return Err(format!("{} failed: {status}", command.get_program().to_string_lossy()).into()); }
        let mut bytes = Vec::new();
        if let Some(file) = &mut output {
            use std::io::{Seek, SeekFrom};
            file.seek(SeekFrom::Start(0))?;
            file.read_to_end(&mut bytes)?;
        }
        Ok(bytes)
    }

    fn confirm(&self, message: &str) -> Result<()> {
        self.interrupted()?;
        print!("{message} [y/N]: ");
        io::stdout().flush()?;
        let mut answer = Vec::new();
        loop {
            self.interrupted()?;
            let mut descriptor = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
            let ready = unsafe { libc::poll(&mut descriptor, 1, 100) };
            if ready < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted { continue; }
                return Err(error.into());
            }
            if ready == 0 { continue; }
            let mut byte = 0u8;
            let count = unsafe { libc::read(libc::STDIN_FILENO, (&mut byte as *mut u8).cast(), 1) };
            if count < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted { continue; }
                return Err(error.into());
            }
            if count == 0 { return Err("End of input while waiting for approval".into()); }
            if byte == b'\n' { break; }
            answer.push(byte);
        }
        self.interrupted()?;
        if !matches!(String::from_utf8(answer)?.trim().to_ascii_lowercase().as_str(), "y" | "yes") {
            println!("Stopped. Rerun the same command to resume; nothing is reset.");
            return Err(Stopped.into());
        }
        Ok(())
    }
}

fn variable(name: &str, directory: &Path) -> Result<Option<PathBuf>> {
    let prefix = format!("{name}-");
    let mut found = None;
    for item in fs::read_dir(directory)? {
        let path = item?.path();
        let filename = path.file_name().unwrap().to_string_lossy();
        if filename.starts_with(&prefix) && !filename.ends_with(".esl") {
            if found.is_some() { return Err(format!("Ambiguous EFI variable: {name}").into()); }
            found = Some(path);
        }
    }
    Ok(found)
}

fn value(name: &str, directory: &Path) -> Result<Vec<u8>> {
    match variable(name, directory)? {
        None => Ok(Vec::new()),
        Some(path) => {
            let mut data = fs::read(path)?;
            if data.len() < 4 { return Err(format!("Truncated EFI variable: {name}").into()); }
            data.drain(..4);
            Ok(data)
        }
    }
}
fn firmware(name: &str) -> Result<Vec<u8>> { value(name, Path::new(EFI)) }

#[derive(Hash, PartialEq, Eq)]
struct Entry<'a> { kind: &'a [u8], owner: &'a [u8], data: &'a [u8] }

fn entries(data: &[u8]) -> Result<HashSet<Entry<'_>>> {
    let mut result = HashSet::new();
    let mut offset = 0;
    while offset < data.len() {
        let remaining = &data[offset..];
        if remaining.len() < 28 { return Err("Truncated EFI signature list".into()); }
        let size = u32::from_le_bytes(remaining[16..20].try_into()?) as usize;
        let header = u32::from_le_bytes(remaining[20..24].try_into()?) as usize;
        let width = u32::from_le_bytes(remaining[24..28].try_into()?) as usize;
        let start = 28usize.checked_add(header).ok_or("Malformed EFI signature list")?;
        if size < start || width < 16 || size > remaining.len() || (size - start) % width != 0 {
            return Err("Malformed EFI signature list".into());
        }
        for signature in remaining[start..size].chunks_exact(width) {
            result.insert(Entry { kind: &remaining[..16], owner: &signature[..16], data: &signature[16..] });
        }
        offset += size;
    }
    Ok(result)
}

fn root_owned(path: &Path, private: bool) -> Result<()> {
    for item in path.ancestors() {
        let info = match fs::symlink_metadata(item) {
            Ok(info) => info,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        if info.file_type().is_symlink() || info.uid() != 0 || info.mode() & 0o022 != 0 {
            return Err(format!("Unsafe ownership, permissions or symlink: {}", item.display()).into());
        }
    }
    if private && fs::metadata(path)?.mode() & 0o077 != 0 {
        return Err(format!("Private key is accessible to other users: {}", path.display()).into());
    }
    Ok(())
}

fn certificate_at(session: &Session, state_dir: &Path, name: &str) -> Result<Vec<u8>> {
    session.run(
        Command::new("openssl")
            .args(["x509", "-in"])
            .arg(state_dir.join("keys").join(name).join(format!("{name}.pem")))
            .args(["-outform", "DER"]),
        true,
    )
}

fn certificate(session: &Session, name: &str) -> Result<Vec<u8>> {
    certificate_at(session, Path::new(STATE), name)
}

fn cert_present_in_firmware(name: &str, cert_der: &[u8]) -> Result<bool> {
    Ok(entries(&firmware(name)?)?.iter().any(|entry| entry.kind == X509 && entry.data == cert_der))
}

fn local_key_present(session: &Session, name: &str) -> Result<bool> {
    let cert = certificate(session, name)?;
    cert_present_in_firmware(name, &cert)
}

fn cert_enddate(session: &Session, path: &Path) -> Result<String> {
    let output = session.run(
        Command::new("openssl").args(["x509", "-in"]).arg(path).args(["-noout", "-enddate"]),
        true,
    )?;
    let text = std::str::from_utf8(&output)?.trim();
    Ok(text.strip_prefix("notAfter=").unwrap_or(text).to_owned())
}

fn cert_valid_for(session: &Session, path: &Path, seconds: &str) -> bool {
    session
        .run(
            Command::new("openssl")
                .args(["x509", "-in"])
                .arg(path)
                .args(["-checkend", seconds, "-noout"])
                .stderr(Stdio::null()),
            true,
        )
        .is_ok()
}

fn check_keys_in(session: &Session, state_dir: &Path, require_root_ancestors: bool) -> Result<()> {
    for name in ["PK", "KEK", "db"] {
        let key = state_dir.join("keys").join(name).join(format!("{name}.key"));
        let cert = key.with_extension("pem");
        if !key.is_file() || !cert.is_file() {
            return Err("Incomplete key set: restore existing keys; do not regenerate them".into());
        }
        if require_root_ancestors {
            root_owned(&key, true)?;
            root_owned(&cert, false)?;
        } else {
            let key_info = fs::symlink_metadata(&key)?;
            let cert_info = fs::symlink_metadata(&cert)?;
            if key_info.file_type().is_symlink() || cert_info.file_type().is_symlink() {
                return Err(format!("Symlink inside key set: {name}").into());
            }
            if key_info.mode() & 0o077 != 0 {
                return Err(format!("Private key is accessible to other users: {}", key.display()).into());
            }
            if cert_info.mode() & 0o022 != 0 {
                return Err(format!("Certificate is group/world-writable: {}", cert.display()).into());
            }
        }
        let public = session.run(Command::new("openssl").args(["pkey", "-in"]).arg(&key).args(["-passin", "pass:", "-pubout"]), true)?;
        if public != session.run(Command::new("openssl").args(["x509", "-in"]).arg(&cert).args(["-pubkey", "-noout"]), true)? {
            return Err(format!("{name}: private key and certificate do not match").into());
        }
    }
    Ok(())
}

fn check_keys(session: &Session) -> Result<()> {
    check_keys_in(session, Path::new(STATE), true)
}

fn write_backup(path: &Path, data: &[u8]) -> Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    file.write_all(data)?;
    file.sync_all()?;
    Ok(())
}

fn valid_guid(guid: &str) -> bool {
    let groups: Vec<&str> = guid.split('-').collect();
    groups.len() == 5
        && groups.iter().zip([8, 4, 4, 4, 12]).all(|(group, len)| group.len() == len && group.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn publish_backup(source: &Path, destination: &Path) -> Result<()> {
    let source = CString::new(source.as_os_str().as_bytes())?;
    let destination = CString::new(destination.as_os_str().as_bytes())?;
    if unsafe { libc::renameat2(libc::AT_FDCWD, source.as_ptr(), libc::AT_FDCWD, destination.as_ptr(), libc::RENAME_NOREPLACE) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

fn validate_snapshot_dir(backup: &Path) -> Result<()> {
    for name in ["KEK", "db"] {
        let data = value(name, backup)?;
        if data.is_empty() {
            return Err(format!("Missing or empty {name} snapshot in {}", backup.display()).into());
        }
        entries(&data)?;
    }
    let has_systemd_boot = backup.join("systemd-bootx64.efi").is_file() && backup.join("loader.conf").is_file();
    let has_limine = backup.join("BOOTX64.EFI").is_file() && backup.join("limine.conf").is_file();
    if !has_systemd_boot && !has_limine {
        return Err("Incomplete existing backup; inspect it instead of replacing it".into());
    }
    Ok(())
}

fn backup(session: &Session) -> Result<()> {
    let backup = Path::new(BACKUP);
    root_owned(backup, false)?;
    let directory = if backup.exists() { backup } else { Path::new(EFI) };
    for name in ["KEK", "db"] {
        if variable(name, directory)?.is_none() { return Err("Missing original KEK/db snapshot; review vendor trust before setup".into()); }
    }
    if backup.exists() {
        validate_snapshot_dir(backup)?;
        println!("Preserving existing backup: {BACKUP}");
        return Ok(());
    }
    let temporary = tempfile::Builder::new().prefix(".secureboot-backup-").tempdir_in(STATE)?;
    let databases = ["PK", "KEK", "db", "dbx", "dbt", "dbr", "PKDefault", "KEKDefault", "dbDefault", "dbxDefault"];
    for name in databases.iter().copied().chain(["SecureBoot", "SetupMode"]) {
        session.interrupted()?;
        if let Some(source) = variable(name, Path::new(EFI))? {
            let raw = fs::read(&source)?;
            if raw.len() < 4 { return Err(format!("Truncated EFI variable: {name}").into()); }
            write_backup(&temporary.path().join(source.file_name().unwrap()), &raw)?;
            if databases.contains(&name) {
                entries(&raw[4..])?;
                let mut filename = source.file_name().unwrap().to_os_string();
                filename.push(".esl");
                write_backup(&temporary.path().join(filename), &raw[4..])?;
            }
        }
    }
    for source in [Path::new(IMAGE), Path::new(CONFIG)] {
        write_backup(&temporary.path().join(source.file_name().unwrap()), &fs::read(source)?)?;
    }
    File::open(temporary.path())?.sync_all()?;
    session.interrupted()?;
    publish_backup(temporary.path(), backup)?;
    File::open(STATE)?.sync_all()?;
    println!("Saved public firmware databases and boot files: {BACKUP}");
    Ok(())
}

fn check_preserved(original: &[(&str, Vec<u8>)]) -> Result<()> {
    for (name, data) in original {
        if !entries(data)?.is_subset(&entries(&firmware(name)?)?) {
            return Err(format!("{name}: original trust entries were lost; stop and inspect").into());
        }
    }
    Ok(())
}

#[derive(Deserialize)]
struct EventLog { events: Vec<Event> }
#[derive(Deserialize)]
struct Event {
    #[serde(rename = "EventType")]
    event_type: Option<String>,
    #[serde(rename = "Digests")]
    digests: Option<Vec<Digest>>,
}
#[derive(Deserialize)]
struct Digest {
    #[serde(rename = "AlgorithmId")]
    algorithm: String,
    #[serde(rename = "Digest")]
    digest: String,
}
fn sha256(text: &str) -> Result<[u8; 32]> {
    if text.len() != 64 || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) { return Err("Malformed SHA-256 digest".into()); }
    let mut bytes = [0; 32];
    for (index, byte) in bytes.iter_mut().enumerate() { *byte = u8::from_str_radix(&text[index * 2..index * 2 + 2], 16)?; }
    Ok(bytes)
}
fn check_eventlog(yaml: &[u8], revoked: &HashSet<&[u8]>) -> Result<()> {
    let log: EventLog = serde_saphyr::from_slice(yaml)?;
    let mut checked = 0;
    for event in log.events {
        if !matches!(event.event_type.as_deref(), Some("EV_EFI_BOOT_SERVICES_APPLICATION" | "EV_EFI_BOOT_SERVICES_DRIVER" | "EV_EFI_RUNTIME_SERVICES_DRIVER")) { continue; }
        for digest in event.digests.ok_or("Measured EFI image has no digest list")? {
            if digest.algorithm == "sha256" {
                let hash = sha256(&digest.digest)?;
                checked += 1;
                if revoked.contains(hash.as_slice()) { return Err("A measured EFI image is revoked by the factory dbx".into()); }
            }
        }
    }
    if checked == 0 { return Err("No measured EFI image hashes available; review dbx manually".into()); }
    Ok(())
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut encoded = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(encoded, "{byte:02x}");
    }
    encoded
}

fn check_pcr7_eac_authority(yaml_text: &str, eac_der: Option<&[u8]>) -> usize {
    let eac_hex = eac_der.map(hex_lower);
    let cn_hex = hex_lower(b"CachyOS EAC CA");
    let mut matches = 0usize;
    for block in yaml_text.split("\n- EventNum:") {
        if !block.contains("PCRIndex: 7") || !block.contains("EV_EFI_VARIABLE_AUTHORITY") {
            continue;
        }
        let lower = block.to_ascii_lowercase();
        let matched = eac_hex.as_ref().is_some_and(|hex| lower.contains(hex))
            || lower.contains("cachyos eac ca")
            || lower.contains(&cn_hex);
        if matched {
            matches += 1;
        }
    }
    matches
}

fn verify_systemd_boot_images(session: &Session, ca_crt: &Path) -> Result<()> {
    for image in [IMAGE, FALLBACK_IMAGE] {
        session.run(
            Command::new("sbverify")
                .args(["--cert"])
                .arg(ca_crt)
                .arg(image)
                .stderr(Stdio::null()),
            true,
        )?;
    }
    Ok(())
}

fn validate_tree_permissions(root: &Path, expected_uid: u32) -> Result<()> {
    let info = fs::symlink_metadata(root)?;
    if info.file_type().is_symlink() || !info.is_dir() {
        return Err(format!("Backup path must be a real directory: {}", root.display()).into());
    }
    if info.uid() != expected_uid || info.mode() & 0o022 != 0 {
        return Err(format!("Unsafe directory ownership or permissions: {}", root.display()).into());
    }
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(&dir)? {
            let path = entry?.path();
            let meta = fs::symlink_metadata(&path)?;
            if meta.file_type().is_symlink() || (!meta.is_file() && !meta.is_dir()) {
                return Err(format!("Unsupported file type in backup: {}", path.display()).into());
            }
            if meta.uid() != expected_uid || meta.mode() & 0o022 != 0 {
                return Err(format!("Unsafe ownership or permissions in backup: {}", path.display()).into());
            }
            if meta.is_dir() {
                stack.push(path);
            }
        }
    }
    Ok(())
}

fn run_verify_backup(session: &Session, backup_dir: &Path) -> Result<()> {
    let euid = unsafe { libc::geteuid() };
    validate_tree_permissions(backup_dir, euid)?;
    let guid_path = backup_dir.join("GUID");
    let guid = fs::read_to_string(&guid_path)?;
    if !valid_guid(guid.trim()) {
        return Err("Backup GUID is invalid".into());
    }
    println!("[OK]   GUID valid ({})", guid.trim());

    check_keys_in(session, backup_dir, false)?;
    println!("[OK]   PK/KEK/db keypairs match and permissions are private");

    let mut failures = 0usize;
    for name in ["PK", "KEK", "db"] {
        let cert_path = backup_dir.join("keys").join(name).join(format!("{name}.pem"));
        let enddate = cert_enddate(session, &cert_path).unwrap_or_else(|_| "unknown".to_owned());
        if !cert_valid_for(session, &cert_path, "0") {
            println!("[FAIL] {name} certificate expired ({enddate})");
            failures += 1;
        } else if !cert_valid_for(session, &cert_path, CERT_WARN_SECS) {
            println!("[WARN] {name} certificate expires within 90 days ({enddate})");
        } else {
            println!("[OK]   {name} certificate valid until {enddate}");
        }
    }

    let snapshot = backup_dir.join("before-enrollment");
    if snapshot.exists() {
        match validate_snapshot_dir(&snapshot) {
            Ok(()) => println!("[OK]   before-enrollment snapshot valid"),
            Err(error) => {
                println!("[FAIL] before-enrollment snapshot invalid: {error}");
                failures += 1;
            }
        }
    } else {
        println!("[INFO] No before-enrollment snapshot inside backup directory");
    }

    if Path::new(EFI).is_dir() {
        if let Ok(pk) = firmware("PK") {
            if !pk.is_empty() {
                let mut matched_all = true;
                for name in ["PK", "KEK", "db"] {
                    let cert = certificate_at(session, backup_dir, name)?;
                    if !cert_present_in_firmware(name, &cert).unwrap_or(false) {
                        println!("[FAIL] Backup {name} does not match enrolled firmware {name}");
                        matched_all = false;
                        failures += 1;
                    }
                }
                if matched_all {
                    println!("[OK]   Backup PK/KEK/db match enrolled firmware keys");
                }
            }
        }
    }

    if failures > 0 {
        return Err(format!("Backup verification failed ({failures} check(s))").into());
    }
    Ok(())
}

fn run_status(session: &Session) -> Result<()> {
    let mut failures = 0usize;
    let mut record = |ok: bool, label: &str, detail: &str| {
        if ok {
            println!("[OK]   {label}: {detail}");
        } else {
            println!("[FAIL] {label}: {detail}");
            failures += 1;
        }
    };

    let sb_enabled = firmware("SecureBoot").map(|v| v == [1]).unwrap_or(false);
    let setup_disabled = firmware("SetupMode").map(|v| v == [0]).unwrap_or(false);
    record(
        sb_enabled && setup_disabled,
        "firmware mode",
        &format!(
            "SecureBoot={}, SetupMode={}",
            if sb_enabled { "enabled" } else { "disabled" },
            if setup_disabled { "disabled" } else { "enabled" }
        ),
    );

    let keys_ok = check_keys(session).is_ok()
        && local_key_present(session, "PK").unwrap_or(false)
        && local_key_present(session, "KEK").unwrap_or(false)
        && local_key_present(session, "db").unwrap_or(false);
    record(
        keys_ok,
        "local keys",
        if keys_ok { "PK/KEK/db valid and enrolled" } else { "missing, mismatched, or not enrolled in firmware" },
    );

    let dbx_count = firmware("dbx")
        .ok()
        .filter(|v| !v.is_empty())
        .and_then(|v| entries(&v).ok().map(|e| e.len()));
    match dbx_count {
        Some(count) => record(true, "firmware dbx", &format!("{count} revocation entries")),
        None => record(false, "firmware dbx", "empty or unparseable"),
    }

    let eac_der_path = env::var_os("NIXCFG_EAC_CA_DER").map(PathBuf::from);
    let eac_der = eac_der_path.as_deref().and_then(|p| fs::read(p).ok());
    match &eac_der {
        Some(der) => {
            let enrolled = cert_present_in_firmware("db", der).unwrap_or(false);
            record(
                enrolled,
                "CachyOS EAC CA",
                if enrolled { "enrolled in firmware db" } else { "NOT enrolled in firmware db" },
            );
        }
        None => record(false, "CachyOS EAC CA", "NIXCFG_EAC_CA_DER unavailable"),
    }

    let mut cert_issues = Vec::new();
    for name in ["PK", "KEK", "db"] {
        let cert_path = Path::new(STATE).join("keys").join(name).join(format!("{name}.pem"));
        if !cert_path.is_file() {
            cert_issues.push(format!("{name} missing"));
        } else if !cert_valid_for(session, &cert_path, CERT_WARN_SECS) {
            let enddate = cert_enddate(session, &cert_path).unwrap_or_else(|_| "unknown".to_owned());
            cert_issues.push(format!("{name} expires {enddate}"));
        }
    }
    let eac_crt_path = env::var_os("NIXCFG_EAC_CA_CRT").map(PathBuf::from);
    if let Some(ca_crt) = &eac_crt_path {
        if !cert_valid_for(session, ca_crt, CERT_WARN_SECS) {
            let enddate = cert_enddate(session, ca_crt).unwrap_or_else(|_| "unknown".to_owned());
            cert_issues.push(format!("CachyOS EAC CA expires {enddate}"));
        }
    } else {
        cert_issues.push("CachyOS EAC CA unavailable".to_owned());
    }
    let cert_detail = if cert_issues.is_empty() {
        "all certificates valid >90 days".to_owned()
    } else {
        cert_issues.join("; ")
    };
    record(cert_issues.is_empty(), "cert expiry (>90d)", &cert_detail);

    match &eac_crt_path {
        Some(ca_crt) => match verify_systemd_boot_images(session, ca_crt) {
            Ok(()) => record(true, "systemd-boot sbverify", "systemd-bootx64.efi and BOOTX64.EFI verified"),
            Err(error) => record(false, "systemd-boot sbverify", &error.to_string()),
        },
        None => record(false, "systemd-boot sbverify", "NIXCFG_EAC_CA_CRT unavailable"),
    }

    let backup_path = Path::new(BACKUP);
    let backup_result = root_owned(backup_path, false).and_then(|()| validate_snapshot_dir(backup_path));
    match backup_result {
        Ok(()) => record(true, "pre-enrollment backup", BACKUP),
        Err(error) => record(false, "pre-enrollment backup", &error.to_string()),
    }

    let osrelease = fs::read_to_string("/proc/sys/kernel/osrelease")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    record(osrelease.contains("-cachyos-eac"), "kernel release", &osrelease);

    let lockdown = fs::read_to_string("/sys/kernel/security/lockdown")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    record(
        lockdown.contains("[integrity]") || lockdown.contains("[confidentiality]"),
        "kernel lockdown",
        &lockdown,
    );

    let lsm = fs::read_to_string("/sys/kernel/security/lsm")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    let lsm_items: Vec<&str> = lsm.split(',').collect();
    record(
        lsm_items.contains(&"lockdown") && lsm_items.contains(&"bpf"),
        "kernel LSM",
        &lsm,
    );

    let kexec = fs::read_to_string("/proc/sys/kernel/kexec_load_disabled")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    record(kexec == "1", "kexec_load_disabled", &kexec);

    let mut iommu_total = 0usize;
    let mut iommu_bad = Vec::new();
    if let Ok(groups) = fs::read_dir("/sys/kernel/iommu_groups") {
        for group in groups.flatten() {
            let type_path = group.path().join("type");
            if let Ok(kind) = fs::read_to_string(&type_path) {
                let kind = kind.trim().to_owned();
                iommu_total += 1;
                if kind != "DMA" && kind != "DMA-FQ" {
                    iommu_bad.push(format!("{}={}", group.file_name().to_string_lossy(), kind));
                }
            }
        }
    }
    record(
        iommu_total > 0 && iommu_bad.is_empty(),
        "IOMMU isolation",
        &if iommu_total == 0 {
            "no IOMMU groups found".to_owned()
        } else if iommu_bad.is_empty() {
            format!("{iommu_total} groups (all DMA/DMA-FQ)")
        } else {
            format!("non-isolated groups: {}", iommu_bad.join(", "))
        },
    );

    match session.run(
        Command::new("tpm2_eventlog")
            .arg("/sys/kernel/security/tpm0/binary_bios_measurements")
            .stderr(Stdio::null()),
        true,
    ) {
        Ok(bytes) => {
            let text = String::from_utf8_lossy(&bytes);
            let count = check_pcr7_eac_authority(&text, eac_der.as_deref());
            record(
                count > 0,
                "TPM PCR 7 authority",
                &if count > 0 {
                    format!("CachyOS EAC CA recorded ({count} authority event(s))")
                } else {
                    "CachyOS EAC CA not found in PCR 7 EV_EFI_VARIABLE_AUTHORITY".to_owned()
                },
            );
        }
        Err(error) => record(false, "TPM PCR 7 authority", &format!("event log unavailable: {error}")),
    }

    if failures > 0 {
        return Err(format!("Secure Boot / EAC status reported {failures} failed check(s)").into());
    }
    Ok(())
}

fn setup_mode(setup: &[u8], pk: &[u8], secure_boot: &[u8]) -> Result<()> {
    if setup != [1] || !pk.is_empty() || secure_boot != [0] {
        return Err("Operation requires Setup Mode, no PK, and Secure Boot disabled".into());
    }
    Ok(())
}
fn restore_dbx(session: &Session) -> Result<()> {
    let dbx = firmware("dbx")?;
    if !dbx.is_empty() { entries(&dbx)?; return Ok(()); }
    setup_mode(&firmware("SetupMode")?, &firmware("PK")?, &firmware("SecureBoot")?)?;
    let factory = firmware("dbxDefault")?;
    let revocations = entries(&factory)?;
    if revocations.is_empty() || revocations.iter().any(|entry| entry.kind != SHA256 || entry.data.len() != 32) {
        return Err("Missing or unsupported factory dbx; review revocations manually".into());
    }
    if factory != value("dbxDefault", Path::new(BACKUP))? { return Err("Factory dbx changed since backup; review before restoring".into()); }
    let revoked: HashSet<&[u8]> = revocations.iter().map(|entry| entry.data).collect();
    let output = session.run(Command::new("pesign").args(["--hash", "--digest-type", "sha256", "--in", IMAGE]), true)?;
    let output = std::str::from_utf8(&output)?;
    let mut digests = output.split(|ch: char| ch.is_whitespace() || (!ch.is_alphanumeric() && ch != '_'))
        .filter(|word| word.len() == 64 && word.bytes().all(|byte| byte.is_ascii_hexdigit()));
    let hash = digests.next().ok_or("systemd-boot Authenticode digest is unavailable or revoked")?;
    if digests.next().is_some() || revoked.contains(sha256(hash)?.as_slice()) { return Err("systemd-boot Authenticode digest is unavailable or revoked".into()); }
    check_eventlog(&session.run(Command::new("tpm2_eventlog").arg("/sys/kernel/security/tpm0/binary_bios_measurements"), true)?, &revoked)?;
    session.confirm(&format!("Restore missing dbx with {} checked factory revocations (not necessarily the latest updates)?", revocations.len()))?;
    let temporary = tempfile::Builder::new().prefix("nixcfg-dbx-").tempdir_in("/run")?;
    let esl = temporary.path().join("dbx.esl");
    write_backup(&esl, &factory)?;
    session.run(Command::new("efi-updatevar").args(["-e", "-f"]).arg(esl).arg("dbx"), false)?;
    if firmware("dbx")? != factory { return Err("dbx write verification failed; do not retry blindly".into()); }
    Ok(())
}

struct ImmutableGuard<'a> { session: &'a Session, paths: Vec<PathBuf> }
impl ImmutableGuard<'_> {
    fn restore(&mut self) -> Result<()> {
        let mut errors = Vec::new();
        while let Some(path) = self.paths.pop() {
            if let Err(error) = self.session.command(Command::new("chattr").arg("+i").arg(&path), false, true) {
                errors.push(format!("{}: {error}", path.display()));
            }
        }
        if !errors.is_empty() { return Err(format!("Failed to restore immutable flags: {}", errors.join("; ")).into()); }
        Ok(())
    }
}
impl Drop for ImmutableGuard<'_> {
    fn drop(&mut self) {
        if let Err(error) = self.restore() { eprintln!("ERROR: {error}. Restore the listed flags before retrying."); }
    }
}
fn immutable(session: &Session, path: &Path) -> Result<bool> {
    let output = session.run(Command::new("lsattr").arg("-d").arg(path), true)?;
    let attributes = std::str::from_utf8(&output)?.split_whitespace().next().ok_or("Empty lsattr output")?;
    Ok(attributes.contains('i'))
}
fn enroll(session: &Session) -> Result<()> {
    setup_mode(&firmware("SetupMode")?, &firmware("PK")?, &firmware("SecureBoot")?)?;
    let original = [ ("KEK", value("KEK", Path::new(BACKUP))?), ("db", value("db", Path::new(BACKUP))?) ];
    check_preserved(&original)?;
    let before = [("KEK", firmware("KEK")?), ("db", firmware("db")?)];
    let dbx = firmware("dbx")?;
    if dbx.is_empty() { return Err("Revocation database is missing".into()); }
    let mut locked = Vec::new();
    for name in ["KEK", "db"] {
        if let Some(path) = variable(name, Path::new(EFI))? {
            if immutable(session, &path)? { locked.push(path); }
        }
    }
    let unlock = if locked.is_empty() { "none".to_owned() } else {
        locked.iter().map(|path| path.file_name().unwrap().to_string_lossy().split('-').next().unwrap().to_owned()).collect::<Vec<_>>().join(", ")
    };
    session.confirm(&format!("Enroll local keys, appending Microsoft/OEM trust; temporarily unlock immutable variables: {unlock}?"))?;
    let mut restore = ImmutableGuard { session, paths: Vec::new() };
    for path in &locked {
        restore.paths.push(path.clone());
        session.run(Command::new("chattr").arg("-i").arg(path), false)?;
    }
    let enrollment = session.run(Command::new("sbctl").args(["enroll-keys", "--append", "--microsoft", "--firmware-builtin=db,KEK"]), false);
    restore.restore()?;
    enrollment?;
    check_preserved(&before)?;
    if firmware("dbx")? != dbx || firmware("SetupMode")? != [0] {
        return Err("Enrollment verification failed; inspect firmware databases before proceeding".into());
    }
    for name in ["PK", "KEK", "db"] {
        if !local_key_present(session, name)? { return Err("Enrollment verification failed; inspect firmware databases before proceeding".into()); }
    }
    for path in &locked {
        if !immutable(session, path)? { return Err(format!("Immutable flag was not restored: {}", path.display()).into()); }
    }
    Ok(())
}

fn activate(session: &Session, repository: &Path) -> Result<()> {
    session.confirm("Install boot files from the reviewed checkout with nh os boot?")?;
    let mut flake = OsString::from("path:");
    flake.push(repository);
    session.run(Command::new("nh").args(["os", "boot", "--bypass-root-check", "--hostname", "nix-denay"]).arg(flake), false)?;
    Ok(())
}
fn firmware_step(enrolled: bool) {
    if enrolled {
        println!("Keys are enrolled. In BIOS: keep Custom mode, enable Secure Boot, and select Maximum Security / Deny Execute. Do not restore factory keys.");
    } else {
        println!("In BIOS: remove ONLY PK to enter Setup Mode, retaining KEK/db/dbx. Keep Secure Boot disabled.");
        println!("MSI: Reset To Setup Mode deletes ALL keys. If no explicit PK-only action exists, stop rather than using it.");
        println!("Keep a working recovery ISO/console and a protected offline backup of /var/lib/sbctl before changing firmware.");
    }
    println!("No reboot was performed. Rerun this command after the BIOS step. Recovery: disable enforcement without deleting keys.");
}

fn workflow(session: &Session, mode: &Mode) -> Result<()> {
    if let Mode::VerifyBackup(backup_dir) = mode {
        return run_verify_backup(session, backup_dir);
    }
    if unsafe { libc::geteuid() } != 0 || !Path::new("/etc/NIXOS").exists() || !Path::new(EFI).is_dir() {
        return Err("Run on the installed NixOS desktop in UEFI mode with sudo".into());
    }
    session.run(&mut Command::new("sbctl").arg("status"), false)?;
    if matches!(mode, Mode::Status) {
        return run_status(session);
    }
    let Mode::Setup(repository) = mode else { unreachable!() };
    let mut hostname = [0u8; 256];
    if unsafe { libc::gethostname(hostname.as_mut_ptr().cast(), hostname.len()) } != 0 { return Err(io::Error::last_os_error().into()); }
    if hostname.split(|byte| *byte == 0).next() != Some(b"nix-denay".as_slice()) {
        return Err("This helper activates the repository desktop host nix-denay, not other hosts".into());
    }
    if Path::new("/etc/sbctl/sbctl.conf").exists() { return Err("Custom sbctl configuration requires separate review; this helper uses the standard key paths".into()); }
    if !io::stdin().is_terminal() { return Err("Interactive terminal required; use --status for read-only checks".into()); }
    if !Path::new(IMAGE).is_file() || !Path::new(CONFIG).is_file() { return Err("Expected the installed x86_64 systemd-boot files under /boot".into()); }
    let repository = fs::canonicalize(repository)?;
    root_owned(Path::new(STATE), false)?;
    if repository.starts_with(STATE) || Path::new(STATE).starts_with(&repository) { return Err("The checkout must not contain or reside in the private signing directory".into()); }
    if !repository.join(".git").exists() || !repository.join("flake.nix").is_file() || !repository.join("hosts/nix-denay/boot.nix").is_file() {
        return Err("Expected a reviewed Git checkout of this repository, not an arbitrary directory".into());
    }
    let mut attribute = OsString::from("path:");
    attribute.push(&repository);
    attribute.push("#nixosConfigurations.nix-denay.config.cachyos-eac.enable");
    let enabled = session.run(Command::new("nix").args(["eval", "--no-update-lock-file", "--json"]).arg(attribute), true)?;
    if std::str::from_utf8(&enabled)?.trim() != "true" { return Err("This checkout must enable cachyos-eac for host nix-denay".into()); }
    if !Path::new(STATE).join("keys").exists() {
        if Path::new(STATE).exists() && fs::read_dir(STATE)?.next().transpose()?.is_some() {
            return Err("sbctl state exists without keys; restore it instead of creating a new identity".into());
        }
        session.confirm("Create local PK/KEK/db signing keys under root-only /var/lib/sbctl?")?;
        match fs::create_dir(STATE) {
            Ok(()) => (),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
            Err(error) => return Err(error.into()),
        }
        session.run(Command::new("sbctl").arg("create-keys"), false)?;
        fs::set_permissions(STATE, fs::Permissions::from_mode(0o700))?;
    }
    check_keys(session)?;
    if !valid_guid(fs::read_to_string(Path::new(STATE).join("GUID"))?.trim()) {
        return Err("Signing GUID is invalid".into());
    }
    backup(session)?;
    if local_key_present(session, "PK")? {
        if !local_key_present(session, "KEK")? || !local_key_present(session, "db")? || firmware("dbx")?.is_empty() {
            return Err("Local PK is enrolled but trust/revocations are incomplete; inspect before further writes".into());
        }
        activate(session, &repository)?;
        if let Some(ca_crt) = env::var_os("NIXCFG_EAC_CA_CRT").map(PathBuf::from) {
            verify_systemd_boot_images(session, &ca_crt)?;
        }
        if firmware("SecureBoot")? == [1] {
            println!("Secure Boot is enabled; local keys are enrolled and systemd-boot signatures verified. Still confirm BIOS Secure Boot security policy (e.g. Maximum Security / Deny Execute on MSI).");
        } else { firmware_step(true); }
        return Ok(());
    }
    if firmware("SetupMode")? != [1] { firmware_step(false); return Ok(()); }
    session.confirm("Confirm a working recovery ISO/console and a protected offline backup of /var/lib/sbctl before firmware writes?")?;
    restore_dbx(session)?;
    enroll(session)?;
    activate(session, &repository)?;
    firmware_step(true);
    Ok(())
}

const HELP: &str = "usage: nixcfg-secureboot-setup [-h] [--status | --verify-backup DIR] [repository]\n\nGuided setup for this repository's installed NixOS desktop.\n\npositional arguments:\n  repository           reviewed checkout (default: /etc/nixos)\n\noptions:\n  -h, --help           show this help message and exit\n  --status             read-only Secure Boot and EAC acceptance check\n  --verify-backup DIR  read-only verification of an offline /var/lib/sbctl backup\n\nUses native sbctl. No key rotation, automatic PK deletion, firmware enforcement\ntoggle or reboot. Rerun after each BIOS step.";
fn arguments() -> Result<Option<Mode>> {
    let mut repository = None;
    let mut status = false;
    let mut verify_backup: Option<PathBuf> = None;
    let mut positional = false;
    let mut iter = std::env::args_os().skip(1);
    while let Some(argument) = iter.next() {
        if !positional {
            if argument == "--help" || argument == "-h" { println!("{HELP}"); return Ok(None); }
            if argument == "--status" { status = true; continue; }
            if argument == "--verify-backup" {
                let dir = iter.next().ok_or("--verify-backup requires a directory path")?;
                if verify_backup.replace(PathBuf::from(dir)).is_some() {
                    return Err("only one --verify-backup directory is accepted".into());
                }
                continue;
            }
            if let Some(rest) = argument.to_str().and_then(|s| s.strip_prefix("--verify-backup=")) {
                if rest.is_empty() { return Err("--verify-backup requires a directory path".into()); }
                if verify_backup.replace(PathBuf::from(rest)).is_some() {
                    return Err("only one --verify-backup directory is accepted".into());
                }
                continue;
            }
            if argument == "--" { positional = true; continue; }
            if argument.as_bytes().starts_with(b"-") && argument != "-" {
                return Err(format!("unrecognized argument: {}", argument.to_string_lossy()).into());
            }
        }
        if repository.replace(PathBuf::from(argument)).is_some() {
            return Err("only one repository argument is accepted".into());
        }
    }
    if status && verify_backup.is_some() {
        return Err("--status and --verify-backup cannot be combined".into());
    }
    if (status || verify_backup.is_some()) && repository.is_some() {
        return Err("repository argument is only used in setup mode".into());
    }
    if status {
        return Ok(Some(Mode::Status));
    }
    if let Some(dir) = verify_backup {
        return Ok(Some(Mode::VerifyBackup(dir)));
    }
    Ok(Some(Mode::Setup(repository.unwrap_or_else(|| PathBuf::from("/etc/nixos")))))
}
fn lock_session() -> Result<File> {
    let path = Path::new("/run/nixcfg-secureboot.lock");
    root_owned(path, false)?;
    let file = OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(path)?;
    let info = file.metadata()?;
    if !info.is_file() || info.uid() != 0 || info.mode() & 0o022 != 0 { return Err("Unsafe enrollment lock file".into()); }
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 { return Err(io::Error::last_os_error().into()); }
    Ok(file)
}
fn main() {
    let mode = match arguments() {
        Ok(Some(mode)) => mode,
        Ok(None) => return,
        Err(error) => { eprintln!("nixcfg-secureboot-setup: {error}\n{HELP}"); std::process::exit(2); }
    };
    unsafe { libc::umask(0o077); }
    let session = Session { signal: Arc::new(AtomicUsize::new(0)) };
    let result = (|| -> Result<()> {
        for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
            signal_hook::flag::register_usize(signal, Arc::clone(&session.signal), signal as usize)?;
        }
        let _lock = if matches!(mode, Mode::Setup(_)) { Some(lock_session()?) } else { None };
        workflow(&session, &mode)
    })();
    if let Err(error) = result {
        if error.downcast_ref::<Stopped>().is_some() { return; }
        if matches!(mode, Mode::Setup(_)) {
            eprintln!("ERROR: {error}\nStopped. Inspect any completed writes before retrying; keys were not reset or rotated.");
        } else {
            eprintln!("ERROR: {error}");
        }
        let signal = session.signal.load(Ordering::SeqCst);
        std::process::exit(if signal == 0 || signal == libc::SIGINT as usize { 1 } else { 128 + signal as i32 });
    }
}
