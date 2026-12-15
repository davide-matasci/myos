//! Packages: one gzip tar per port with the files it would have in the
//! image (`bin/custom/vim`, `lib/vim/vimrc`, ...), and an index per
//! architecture, under `target/packages/`:
//!
//! ```text
//! <arch>-index.txt          `# myos release=... commit=... abi=...`, then one line
//!                           per package: name version size sha256 file deps
//! <arch>-packages.txt       the names of the ports the image does not carry (packages/)
//! <arch>-<name>.tar.gz      the package: its files, and `app`, its manifest
//! ```
//!
//! `get-myos` unpacks a package into a directory of its own, an app, which
//! `run-myos` runs (docs/packages.md). The manifest says what:
//!
//! ```text
//! run /bin/custom/vim        the app's command: bin/custom/<name>, else
//!                            bin/<dir>/<name> (bin/tcc/tcc), else its first
//!                            program in bin/custom; no line when it has none
//! needs x11-xft@39e48858a655 x11-fonts@1399fe7cc6d8
//!                            PORT_RDEPS, the apps whose files it uses, each
//!                            at the version of this build
//! kernel 0                   the native ABI generation it was packed for
//!                            (`kernel` in toolchain/package-abi.env);
//!                            run-myos refuses an app of another one
//! ```
//!
//! `deps` are the package's runtime dependencies (`PORT_RDEPS`), comma
//! separated and each at its version (`x11-libs@9c34152496e6`), `-` for
//! none; the header is the build's release
//! (`src/release.rs`), which `get-myos` compares with the system's
//! `/lib/myos-release`.
//!
//! `get-myos` (user/get-myos) installs them on a running system from a
//! mirror with this layout: the project's rolling GitHub release, or the
//! build's own `target/packages/` that the full boot test serves to the
//! guest over slirp (`serve_mirror`). The entries come from the same
//! descriptor code the initramfs is packed with (`install_port`), so a
//! port moving between `ports/` and `packages/` changes nothing in what
//! it ships. See docs/packages.md.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;

use crate::initramfs::{Entry, install_port};
use crate::ports;
use crate::release::Release;

/// The mirror's host port. The guest reaches the host's loopback as
/// 10.0.2.2 on QEMU's user network, so no forward is needed (a `guestfwd`
/// chardev would serve one connection only).
pub const MIRROR_PORT: u16 = 8765;

/// Build every package for `arch` into `target/packages/` and return that
/// directory. Every port with files is packaged, whichever its role: the
/// packages of the image's ports are how the mechanism is tested while
/// they are in the image.
pub fn build(manifest_dir: &Path, arch: &str) -> PathBuf {
    report_stale(manifest_dir, arch);
    pack_arch(manifest_dir, arch)
}

// A test boot serves the packages there are, for its one arch: it names
// the ones whose stamp is no longer the tree's (a binary of an earlier
// ABI generation among them) and leaves their builds, hours for some and
// of every arch, to `cargo run -- packages` or their scripts. One that is
// missing is still built (`ensure_built`).
fn report_stale(manifest_dir: &Path, arch: &str) {
    let script = r#". scripts/myos-c-userspace-lib.sh
myos_ports_lib
for name in $(myos_port_names package); do
  myos_port_load "$name"
  [ -n "$PORT_BUILD" ] || continue
  piece="$name"
  [ "$PORT_ARCH_JOBS" = 1 ] && piece="$name:$1"
  myos_piece_is_current "$piece" 2>/dev/null || echo "$name"
done"#;
    let list = Command::new("sh")
        .args(["-c", script, "stale", arch])
        .env("ROOT", manifest_dir)
        .current_dir(manifest_dir)
        .output()
        .expect("list stale packages");
    assert!(list.status.success(), "{}", String::from_utf8_lossy(&list.stderr));
    let stale: Vec<&str> = std::str::from_utf8(&list.stdout).expect("stale package list").lines().collect();
    if !stale.is_empty() {
        eprintln!(
            "==> packages: served as built, though not current (their build scripts, or `cargo run -- packages`): {}",
            stale.join(" ")
        );
    }
}

// Checking for files alone can silently republish a binary from a previous
// ABI generation. Ask the scripts once, in dependency order, so that the
// same stamps govern a local `cargo run -- packages` and a CI build. CI
// already did this.
fn prepare_packages(manifest_dir: &Path) {
    let list = Command::new("sh")
        .args(["scripts/ports.sh", "--build-list", "package"])
        .current_dir(manifest_dir)
        .output()
        .expect("list package builds");
    assert!(list.status.success(), "{}", String::from_utf8_lossy(&list.stderr));
    for line in std::str::from_utf8(&list.stdout).expect("package build list").lines() {
        let (_, script) = line.split_once(' ').expect("package build script");
        run_build(manifest_dir, script);
    }
}

fn pack_arch(manifest_dir: &Path, arch: &str) -> PathBuf {
    let out = manifest_dir.join("target/packages");
    std::fs::create_dir_all(&out).expect("create target/packages");
    let all = ports::load_all(manifest_dir);
    check_rdeps(&all);
    let mut index = format!("# myos {}", Release::of_build(manifest_dir).text());
    // The ports the image lacks: what `get-myos` is for, and what the full
    // boot test installs.
    let mut packages = String::new();
    // Each package's index line and version, by name: a package names its
    // dependencies' versions, so they are packed first.
    let mut built: HashMap<String, (String, String)> = HashMap::new();
    for port in &all {
        if port.files.is_empty() {
            continue;
        }
        if port.role == ports::Role::Package {
            packages.push_str(&port.name);
            packages.push('\n');
        }
        pack(manifest_dir, &out, arch, &all, port, &mut built);
        if let Some((line, _)) = built.get(&port.name) {
            index.push_str(line);
        }
    }
    std::fs::write(out.join(format!("{arch}-index.txt")), index).expect("write package index");
    write_boot(manifest_dir, &out, arch);
    std::fs::write(out.join(format!("{arch}-packages.txt")), packages).expect("write package list");
    out
}

/// Pack `port` (its dependencies first) into `<arch>-<name>.tar.gz` under
/// `out`, and record its index line and version in `built`; a port with no
/// files for `arch` gets neither.
fn pack(
    manifest_dir: &Path,
    out: &Path,
    arch: &str,
    all: &[ports::Port],
    port: &ports::Port,
    built: &mut HashMap<String, (String, String)>,
) {
    if built.contains_key(&port.name) {
        return;
    }
    let mut deps = Vec::new();
    for dep in &port.rdeps {
        let d = all.iter().find(|p| &p.name == dep).expect("check_rdeps: a known port");
        pack(manifest_dir, out, arch, all, d, built);
        let (_, version) = built.get(dep).unwrap_or_else(|| panic!("{}: dependency {dep} has no package", port.name));
        deps.push(format!("{dep}@{version}"));
    }
    ensure_built(manifest_dir, port, arch);
    let mut entries: Vec<Entry> = Vec::new();
    install_port(&mut entries, port, manifest_dir, arch);
    if entries.is_empty() {
        return;
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    entries.push(Entry {
        name: "app".into(),
        data: app_manifest(&entries, &port.name, &deps, Release::of_build(manifest_dir).abi >> 16).into_bytes(),
        ino: entries.len() as u64 + 1,
        nlink: 1,
        mode: 0o100644,
    });
    let tar_path = out.join(format!("{arch}-{}.tar", port.name));
    std::fs::write(&tar_path, ustar(&entries)).expect("write package tar");
    // A compatible cached binary can ship with new files (the SDK) or
    // a different "needs" line: the version is of exactly what get-myos
    // unpacks, the tar. Not of the gzip's bytes, which are also the host
    // gzip's: another one would give every package a new version, and
    // every app an upgrade to the files it has.
    let version = sha256_file(&tar_path)[..12].to_string();
    // -n: no name or timestamp in the gzip header, so the same files
    // give the same bytes (the release is re-uploaded only when they
    // change).
    let status = Command::new("gzip")
        .args(["-n", "-f", "-6"])
        .arg(&tar_path)
        .status()
        .expect("run gzip");
    assert!(status.success(), "gzip {} failed", tar_path.display());
    let file = format!("{arch}-{}.tar.gz", port.name);
    let gz = out.join(&file);
    let size = std::fs::metadata(&gz).expect("package size").len();
    let sha = sha256_file(&gz);
    let deps = if deps.is_empty() { "-".to_string() } else { deps.join(",") };
    let line = format!("{} {version} {size} {sha} {file} {deps}\n", port.name);
    built.insert(port.name.clone(), (line, version));
}

/// The release's boot files for `arch`, what `get-myos --upgrade` writes
/// into a boot slot (`docs/install.md`): `<arch>-kernel` (as the boot disk
/// has it) and `<arch>-initramfs` of a default build (no Linux layer,
/// whatever this one has), and Limine's files for the ESP `get-myos
/// --install` makes (`<arch>-esp-<path>`), listed with their sizes and
/// SHA-256 in `<arch>-boot.txt` under the index's header.
pub(crate) fn write_boot(manifest_dir: &Path, out: &Path, arch: &str) {
    let target = manifest_dir.join("target");
    let kernel = match arch {
        "x86_64" => std::fs::read(target.join("boot-kernel-x86_64")).expect("read target/boot-kernel-x86_64 (cargo build)"),
        _ => {
            let (triple, _, _) = crate::initramfs::triples(arch);
            let elf = target.join(triple).join("debug/kernel");
            let elf = std::fs::read(&elf).unwrap_or_else(|e| panic!("read {}: {e}", elf.display()));
            crate::limine_image::boot_kernel(&elf)
        }
    };
    let esp = crate::esp_limine_files(arch);
    let initramfs = crate::initramfs::build_initramfs_default(manifest_dir, arch, &esp);
    let mut list = format!("# myos {}", Release::of_build(manifest_dir).text());
    let put = |file: String, data: &[u8]| -> String {
        let path = out.join(&file);
        std::fs::write(&path, data).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
        format!("{} {} {file}\n", data.len(), sha256_file(&path))
    };
    for (name, data) in [("kernel", kernel), ("initramfs", initramfs)] {
        let line = put(format!("{arch}-{name}"), &data);
        list.push_str(&format!("{name} {line}"));
    }
    // Limine's files for the ESP `get-myos --install` makes, as the boot
    // images have them: `esp <path on the ESP> <size> <sha256> <file>`.
    for f in esp {
        let line = put(format!("{arch}-esp-{}", f.path.replace('/', "-")), &f.data);
        list.push_str(&format!("esp {} {line}", f.path));
    }
    std::fs::write(out.join(format!("{arch}-boot.txt")), list).expect("write the boot file list");
}

/// The app manifest of port `name`, whose files are `entries` (sorted):
/// `run`, its command (`bin/custom/<name>`, else its first program there),
/// `needs`, its runtime dependencies at their versions (`deps`:
/// `name@version`; `run-myos`, user/get-myos/run-myos), and `kernel`, the
/// native ABI generation of the release it is packed for (the high bits of
/// the release's `abi`, src/release.rs): an upgrade of the system across a
/// generation leaves the installed apps behind, and `run-myos` says so
/// instead of running one.
fn app_manifest(entries: &[Entry], name: &str, deps: &[String], generation: usize) -> String {
    let own = format!("bin/custom/{name}");
    let in_bin = format!("/{name}");
    let run = entries
        .iter()
        .find(|e| e.name == own)
        .or_else(|| entries.iter().find(|e| e.name.starts_with("bin/") && e.name.ends_with(&in_bin)))
        .or_else(|| entries.iter().find(|e| e.name.starts_with("bin/custom/")));
    let mut text = String::new();
    if let Some(e) = run {
        text.push_str(&format!("run /{}\n", e.name));
    }
    text.push_str(&format!("needs {}\n", deps.join(" ")));
    text.push_str(&format!("kernel {generation}\n"));
    text
}

/// Every runtime dependency (`PORT_RDEPS`) names a package with files, and
/// no chain of them loops: `get-myos` installs them depth first.
fn check_rdeps(all: &[ports::Port]) {
    let find = |name: &str| all.iter().find(|p| p.name == name);
    for port in all {
        for dep in &port.rdeps {
            let Some(d) = find(dep) else {
                panic!("port {}: PORT_RDEPS names an unknown port {dep:?}", port.name);
            };
            assert!(
                d.role == ports::Role::Package && !d.files.is_empty(),
                "port {}: PORT_RDEPS entry {dep:?} is not a package with files (an image port is always there)",
                port.name
            );
        }
        let mut chain = vec![port.name.as_str()];
        let mut stack: Vec<(&str, usize)> = port.rdeps.iter().map(|d| (d.as_str(), 1)).collect();
        while let Some((name, depth)) = stack.pop() {
            chain.truncate(depth);
            assert!(!chain.contains(&name), "PORT_RDEPS loop: {} -> {name}", chain.join(" -> "));
            chain.push(name);
            if let Some(d) = find(name) {
                stack.extend(d.rdeps.iter().map(|x| (x.as_str(), depth + 1)));
            }
        }
    }
}

/// Catch missing inputs, including those supplied by image ports.
fn ensure_built(manifest_dir: &Path, port: &ports::Port, arch: &str) {
    let Some(script) = &port.build else {
        return;
    };
    if port.kind == ports::Kind::User {
        return;
    }
    let Some(ready) =
        port.ready_files(arch).into_iter().find(|f| !manifest_dir.join("target").join(f).exists())
    else {
        return;
    };
    assert!(std::env::var_os("MYOS_CI_MIRRORS").is_none(), "missing prebuilt package input {ready}");
    eprintln!("==> packages: {ready} missing; running {script}");
    run_build(manifest_dir, script);
}

fn run_build(manifest_dir: &Path, script: &str) {
    let status = Command::new("sh")
        .arg(manifest_dir.join(script))
        .current_dir(manifest_dir)
        .status()
        .unwrap_or_else(|e| panic!("run {script}: {e}"));
    assert!(status.success(), "{script} failed");
}

/// Build the packages of every architecture (`cargo run -- packages`).
pub fn build_all(manifest_dir: &Path) -> PathBuf {
    // CI has built every port. Each architecture writes disjoint files
    // and can run its gzip processes beside the others. A local build
    // may still run a port's build script for all arches, so stays serial.
    if let Ok(arches) = std::env::var("MYOS_CI_MIRRORS") {
        std::thread::scope(|scope| {
            for arch in arches.split_whitespace() {
                scope.spawn(move || pack_arch(manifest_dir, arch));
            }
        });
        return manifest_dir.join("target/packages");
    }
    prepare_packages(manifest_dir);
    let mut out = PathBuf::new();
    for arch in ["x86_64", "aarch64", "riscv64"] {
        out = pack_arch(manifest_dir, arch);
    }
    out
}

fn sha256_file(path: &Path) -> String {
    let output = Command::new("sha256sum").arg(path).output().expect("run sha256sum");
    assert!(output.status.success(), "sha256sum {} failed", path.display());
    String::from_utf8_lossy(&output.stdout)
        .split_whitespace()
        .next()
        .expect("sha256sum output")
        .to_string()
}

/// A ustar archive of regular files, mtime 0 and uid/gid 0 so the archive
/// is reproducible. The aliases of a program (a hard-link group, which only
/// one entry has the data of) are symlinks to that entry: the guest's tmpfs
/// has no hard links to make, and a copy each would multiply the program
/// (uutils' 32 names).
fn ustar(entries: &[Entry]) -> Vec<u8> {
    let stored: HashMap<u64, &str> = entries
        .iter()
        .filter(|e| e.nlink > 1 && !e.data.is_empty())
        .map(|e| (e.ino, e.name.as_str()))
        .collect();
    let mut out = Vec::new();
    for e in entries {
        let link = stored.get(&e.ino).filter(|n| **n != e.name).map(|n| link_target(&e.name, n));
        let (prefix, name) = split_name(&e.name);
        let mut h = [0u8; 512];
        put(&mut h[0..100], name.as_bytes());
        put(&mut h[100..108], format!("{:07o}", e.mode & 0o7777).as_bytes());
        put(&mut h[108..116], b"0000000");
        put(&mut h[116..124], b"0000000");
        put(&mut h[124..136], format!("{:011o}", e.data.len()).as_bytes());
        put(&mut h[136..148], b"00000000000");
        h[148..156].copy_from_slice(b"        ");
        if let Some(link) = &link {
            h[156] = b'2';
            put(&mut h[157..257], link.as_bytes());
        } else {
            h[156] = b'0';
        }
        put(&mut h[257..263], b"ustar\0");
        put(&mut h[263..265], b"00");
        put(&mut h[265..297], b"root");
        put(&mut h[297..329], b"root");
        put(&mut h[329..337], b"0000000");
        put(&mut h[337..345], b"0000000");
        put(&mut h[345..500], prefix.as_bytes());
        let sum: u32 = h.iter().map(|b| u32::from(*b)).sum();
        put(&mut h[148..156], format!("{sum:06o}\0 ").as_bytes());
        out.extend_from_slice(&h);
        out.extend_from_slice(&e.data);
        let pad = (512 - e.data.len() % 512) % 512;
        out.extend(std::iter::repeat_n(0u8, pad));
    }
    out.extend(std::iter::repeat_n(0u8, 1024));
    out
}

/// `target` as a symlink at `link` names it: relative to the link's
/// directory (both are archive paths), so it resolves wherever the package
/// is unpacked.
fn link_target(link: &str, target: &str) -> String {
    let dir: Vec<&str> = link.split('/').collect();
    let dir = &dir[..dir.len() - 1];
    let target: Vec<&str> = target.split('/').collect();
    let common = dir.iter().zip(&target).take_while(|(a, b)| a == b).count();
    let mut parts = vec![".."; dir.len() - common];
    parts.extend(&target[common..]);
    parts.join("/")
}

/// A path longer than the 100-byte name field goes into prefix/name.
fn split_name(path: &str) -> (&str, &str) {
    if path.len() <= 100 {
        return ("", path);
    }
    let cut = path[..=path.len().min(156) - 1]
        .rfind('/')
        .filter(|i| path.len() - i - 1 <= 100)
        .unwrap_or_else(|| panic!("package path too long for ustar: {path}"));
    (&path[..cut], &path[cut + 1..])
}

fn put(field: &mut [u8], bytes: &[u8]) {
    assert!(bytes.len() <= field.len(), "ustar field overflow");
    field[..bytes.len()].copy_from_slice(bytes);
}

/// Serve `dir` over HTTP on 127.0.0.1:MIRROR_PORT in a background thread
/// (GET only: `/` lists the files, `index.txt` and `packages.txt` are the
/// files of `arch`, anything else is a file of `dir`).
/// False when the port is taken: the launcher then skips the forward and
/// the guest's install stage fails visibly instead of hitting a stranger.
pub fn serve_mirror(dir: PathBuf, arch: &str) -> bool {
    let Ok(listener) = TcpListener::bind(("127.0.0.1", MIRROR_PORT)) else {
        return false;
    };
    let arch = arch.to_string();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let dir = dir.clone();
            let arch = arch.clone();
            std::thread::spawn(move || serve_one(stream, &dir, &arch));
        }
    });
    true
}

fn serve_one(mut stream: TcpStream, dir: &Path, arch: &str) {
    let mut req = Vec::new();
    let mut buf = [0u8; 1024];
    while !req.windows(4).any(|w| w == b"\r\n\r\n") && req.len() < 8192 {
        match stream.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => req.extend_from_slice(&buf[..n]),
        }
    }
    let line = String::from_utf8_lossy(&req);
    let mut words = line.split_whitespace();
    let (method, target) = (words.next().unwrap_or(""), words.next().unwrap_or("/"));
    let path = target.split('?').next().unwrap_or("").trim_start_matches('/');
    // The guest test asks for the arch's files without knowing its arch
    // name: `index.txt` and `packages.txt` are this mirror's `<arch>-...`.
    let per_arch = format!("{arch}-{path}");
    let path = if path == "index.txt" || path == "packages.txt" { per_arch.as_str() } else { path };
    let body: Option<Vec<u8>> = if method != "GET" || path.contains("..") || path.contains('/') {
        None
    } else if path.is_empty() {
        let mut names: Vec<String> = std::fs::read_dir(dir)
            .map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().to_string()).collect())
            .unwrap_or_default();
        names.sort();
        Some(names.join("\n").into_bytes())
    } else {
        std::fs::read(dir.join(path)).ok()
    };
    let response = match body {
        Some(b) => {
            let mut r = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", b.len())
                .into_bytes();
            r.extend_from_slice(&b);
            r
        }
        None => b"HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec(),
    };
    let _ = stream.write_all(&response);
    let _ = stream.flush();
}
