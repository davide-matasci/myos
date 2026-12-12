// Build a newc (cpio) archive of the userspace ELFs for a target arch.
//
// The kernel no longer embeds the big port trees (sbase, coreutils, ripgrep,
// tcc, newlib sysroot). Instead they are packed into a newc archive that
// Limine loads as a module (`boot():/boot/a/initramfs`); the kernel parses it at
// boot and registers each entry into the matching `/bin/<category>/…` or
// `/lib/…` mount. This decouples userspace from the kernel ELF so the kernel
// shrinks and userspace can be swapped without a kernel rebuild.
//
// The archive layout mirrors the VFS tree exactly: `bin/sbase/cat`,
// `bin/coreutils/echo`, `lib/newlib/include/…`, and so on.

use std::path::Path;
use std::process::Command;

/// Per-arch triples for the three flavors of user ELF in `target/`:
/// `(kernel_triple, none_triple, myos_triple)`.
pub(crate) fn triples(arch: &str) -> (&'static str, &'static str, &'static str) {
    match arch {
        "x86_64" => (
            "x86_64-unknown-none",
            "x86_64-unknown-none",
            "x86_64-unknown-myos",
        ),
        "aarch64" => (
            "aarch64-unknown-none-softfloat",
            "aarch64-unknown-none",
            "aarch64-unknown-myos",
        ),
        "riscv64" => (
            "riscv64imac-unknown-none-elf",
            "riscv64-unknown-none",
            "riscv64-unknown-myos",
        ),
        other => panic!("initramfs: unsupported arch {other}"),
    }
}

/// One archive entry. `ino`/`nlink` are used for hardlinked multicall aliases
/// so the shared ELF is stored once in the archive.

/// Active Cargo features. Two contexts call into this file:
///
/// - The build script (`build.rs`, which `include!`s this file) runs while
///   Cargo has `CARGO_CFG_FEATURE` set (comma-joined, including `default` and
///   any expanded members). `MYOS_FEATURES` is not baked into the build script.
/// - The host `myos` binary packs the initramfs at runtime (e.g. the prebuilt
///   CI boot jobs), where `CARGO_CFG_FEATURE` is NOT set — only the
///   compile-time `MYOS_FEATURES` that `build.rs` prints as `cargo:rustc-env=`
///   survives. Reading `std::env::var("CARGO_CFG_FEATURE")` there returns empty
///   and every gate silently turns off (see the 162-vs-311 initramfs gap).
///
/// So prefer the compile-time baked `MYOS_FEATURES` (present in the runtime
/// binary), and fall back to `CARGO_CFG_FEATURE` for the build-script context.
pub fn active_features() -> Vec<String> {
    let raw = option_env!("MYOS_FEATURES")
        .map(str::to_string)
        .or_else(|| std::env::var("CARGO_CFG_FEATURE").ok())
        .unwrap_or_default();
    raw.split(',')
        .map(|p| p.trim().to_string())
        .filter_map(|p| if p.is_empty() { None } else { Some(p) })
        .collect()
}

/// While set, no optional feature counts as active: the initramfs of a
/// default build ([`build_initramfs_default`]), whatever this one has.
static NO_FEATURES: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// True when the given feature (`linux_compat`) is in the active set.
pub fn feature_enabled(feature: &str) -> bool {
    !NO_FEATURES.load(std::sync::atomic::Ordering::Relaxed) && active_features().iter().any(|f| *f == feature)
}

/// The initramfs of a default build (no optional feature: no Linux layer),
/// as the release's boot files carry it (`src/packages.rs`).
#[allow(dead_code)]
pub fn build_initramfs_default(manifest_dir: &Path, arch: &str, esp: &[crate::limine_image::DiskFile]) -> Vec<u8> {
    NO_FEATURES.store(true, std::sync::atomic::Ordering::Relaxed);
    let image = build_initramfs(manifest_dir, arch, esp);
    NO_FEATURES.store(false, std::sync::atomic::Ordering::Relaxed);
    image
}
pub(crate) struct Entry {
    pub(crate) name: String,
    pub(crate) data: Vec<u8>,
    pub(crate) ino: u64,
    pub(crate) nlink: u32,
    // Full st_mode (S_IFREG | perm). Defaults to 0644 for callers that don't
    // set it; prebuilt smoke ELFs must be 0755 or the guest shell refuses to
    // exec them ("Permission denied") and every smoke test falls back to a
    // minutes-long guest tcc compile.
    pub(crate) mode: u32,
}

/// A file the image needs: a missing one is a build error, never a silently
/// smaller image (the guest then fails with "not found" much later, or an
/// ISO ships without curl). `build.rs` builds every port of the image from
/// its descriptor, so this names what to run when it did not.
fn read(path: &Path) -> Option<Vec<u8>> {
    read_any(&[path])
}

/// Like `read`, but accepts the first of several paths (canonical name or
/// the `coreutils-*` pack alias of ci-build.tar).
fn read_any(paths: &[&Path]) -> Option<Vec<u8>> {
    match read_optional(paths) {
        Some(v) => Some(v),
        None => {
            let tried: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
            panic!(
                "initramfs: required file missing: {} (run `cargo build`, which builds the enabled \
                 ports and programs; or the port's build.sh under ports/, see README)",
                tried.join(" or ")
            );
        }
    }
}

/// The first readable of `paths`, or `None` with a note per miss: only for
/// files a build may legitimately lack.
///
/// Under the build script, every path tried becomes a `rerun-if-changed`
/// input, so a port rebuilt (or removed) under `target/` re-packs the images
/// on the next `cargo build` without any source change.
fn read_optional(paths: &[&Path]) -> Option<Vec<u8>> {
    let in_build_script = std::env::var_os("OUT_DIR").is_some()
        && std::env::var_os("CARGO_CFG_FEATURE").is_some();
    let mut errors: Vec<(String, String)> = Vec::new();
    for path in paths {
        if in_build_script {
            println!("cargo:rerun-if-changed={}", path.display());
        }
        match std::fs::read(path) {
            Ok(v) => return Some(v),
            Err(e) => errors.push((path.display().to_string(), e.to_string())),
        }
    }
    for (path, e) in errors {
        eprintln!("initramfs: skip {path} ({e})");
    }
    None
}


fn add(entries: &mut Vec<Entry>, rel: &str, data: Option<Vec<u8>>) {
    if let Some(d) = data {
        entries.push(Entry {
            name: rel.to_string(),
            data: d,
            ino: entries.len() as u64 + 1,
            nlink: 1,
            mode: 0o100755,
        });
    }
}

/// Limine's files of the boot disk's ESP (`esp`, as the boot images and the
/// release have them) under `lib/myos-boot/`, and `lib/myos-boot/boot.txt`
/// listing them as the release's `<arch>-boot.txt` does (`esp PATH SIZE
/// SHA256 FILE`, FILE the path here): what `get-myos --install --local`
/// writes beside the running kernel and initramfs (`/proc/boot/`), with no
/// mirror (docs/install.md).
fn add_boot_files(entries: &mut Vec<Entry>, esp: &[crate::limine_image::DiskFile]) {
    let mut list = String::new();
    for f in esp {
        let rel = format!("lib/myos-boot/{}", f.path.replace('/', "-"));
        list.push_str(&format!("esp {} {} {} /{rel}\n", f.path, f.data.len(), sha256_hex(&f.data)));
        add_mode(entries, &rel, f.data.clone(), 0o100644);
    }
    add_mode(entries, "lib/myos-boot/boot.txt", list.into_bytes(), 0o100644);
}

/// The SHA-256 of `data` in hex (`sha256sum`, as the release's lists).
fn sha256_hex(data: &[u8]) -> String {
    use std::io::Write;
    let mut child = Command::new("sha256sum")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .expect("run sha256sum");
    child.stdin.take().expect("sha256sum stdin").write_all(data).expect("write to sha256sum");
    let out = child.wait_with_output().expect("wait for sha256sum");
    assert!(out.status.success(), "sha256sum failed");
    String::from_utf8_lossy(&out.stdout).split_whitespace().next().expect("sha256sum output").to_string()
}

/// A generated file with its mode.
fn add_mode(entries: &mut Vec<Entry>, rel: &str, data: Vec<u8>, mode: u32) {
    entries.push(Entry { name: rel.to_string(), data, ino: entries.len() as u64 + 1, nlink: 1, mode });
}

/// Add a hardlink group: every `name` shares `data` under one inode (nlink =
/// count). Only the first name carries the bytes; the rest are zero-length
/// links, so the archive stores the ELF once instead of once per alias.
fn add_hardlink_group(entries: &mut Vec<Entry>, names: &[String], data: Option<Vec<u8>>) {
    let Some(data) = data else { return };
    let ino = entries.len() as u64 + 1;
    let nlink = names.len().max(1) as u32;
    for (i, name) in names.iter().enumerate() {
        entries.push(Entry {
            name: name.clone(),
            data: if i == 0 { data.clone() } else { Vec::new() },
            ino,
            nlink,
            mode: 0o100755,
        });
    }
}

/// One more name (`alias`) for the file packed as `name`, sharing its inode.
fn add_alias(entries: &mut Vec<Entry>, name: &str, alias: &str) {
    let Some(ino) = entries.iter().find(|e| e.name == name).map(|e| e.ino) else {
        panic!("initramfs: {alias}: {name} is not in the image");
    };
    let mut nlink = 0;
    for e in entries.iter_mut().filter(|e| e.ino == ino) {
        e.nlink += 1;
        nlink = e.nlink;
    }
    entries.push(Entry { name: alias.to_string(), data: Vec::new(), ino, nlink, mode: 0o100755 });
}

/// Pack what one port of the image ships (`PORT_FILES`, see docs/ports.md).
pub(crate) fn install_port(entries: &mut Vec<Entry>, port: &crate::ports::Port, manifest_dir: &Path, arch: &str) {
    install_files(entries, port, &port.files, manifest_dir, arch);
}

/// Pack `files`, of `port`'s descriptor (`PORT_FILES` or `PORT_TEST_FILES`).
fn install_files(
    entries: &mut Vec<Entry>,
    port: &crate::ports::Port,
    files: &[crate::ports::FileSpec],
    manifest_dir: &Path,
    arch: &str,
) {
    use crate::ports::{FileSpec, expand};
    let target = manifest_dir.join("target");
    let take = |path: &Path| -> Option<Vec<u8>> { read(path) };
    for f in files {
        match f {
            FileSpec::Bin { src, paths } => {
                let data = take(&target.join(expand(src, arch)));
                if paths.len() == 1 {
                    add(entries, &paths[0], data);
                } else {
                    add_hardlink_group(entries, paths, data);
                }
            }
            FileSpec::Data { src, path } => {
                add(entries, path, take(&target.join(expand(src, arch))));
            }
            FileSpec::File { src, path } => {
                add(entries, path, read(&manifest_dir.join(&port.dir).join(src)));
            }
            FileSpec::Manifest { src, dir } => {
                // `name:/path/to/elf` per line.
                let Some(text) = read(&target.join(expand(src, arch))) else {
                    continue;
                };
                for line in String::from_utf8_lossy(&text).lines() {
                    let line = line.trim();
                    if let Some((name, path)) = line.split_once(':') {
                        add(entries, &format!("{dir}/{name}"), read(Path::new(path)));
                    }
                }
            }
            FileSpec::Multicall { elf, manifest, dir } => {
                // One ELF stored once, aliased under every name of the manifest.
                let Some(text) = read(&target.join(expand(manifest, arch))) else {
                    continue;
                };
                let names: Vec<String> = String::from_utf8_lossy(&text)
                    .lines()
                    .map(str::trim)
                    .filter(|n| !n.is_empty() && !n.starts_with('#'))
                    .map(|n| format!("{dir}/{n}"))
                    .collect();
                add_hardlink_group(entries, &names, read(&target.join(expand(elf, arch))));
            }
            FileSpec::Tree { src, dir, all } => {
                let root = target.join(expand(src, arch));
                if !root.is_dir() {
                    panic!(
                        "initramfs: required directory missing: {} (port {}; run its build script)",
                        root.display(),
                        port.name
                    );
                }
                collect_tree(&root, dir, *all, entries);
            }
        }
    }
}

/// Recursively collect a directory tree into `entries` under `rel/…`,
/// mirroring `kernel/build.rs::collect_dir` (skip dotfiles, `.la`, `.txt`);
/// `all`: every file, as a source tree needs them (its `.cargo`, a
/// vendored crate's `.cargo-checksum.json` and its `.txt` files, which
/// that checksum names).
fn collect_tree(dir: &Path, rel: &str, all: bool, entries: &mut Vec<Entry>) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        eprintln!("initramfs: no sysroot tree at {}", dir.display());
        return;
    };
    let mut names: Vec<_> = rd.filter_map(|e| e.ok()).collect();
    names.sort_by_key(|e| e.file_name());
    for ent in names {
        let name = ent.file_name();
        let name = name.to_string_lossy();
        if name.starts_with('.') && !all {
            continue;
        }
        let path = ent.path();
        let child_rel = format!("{rel}/{name}");
        if path.is_dir() {
            collect_tree(&path, &child_rel, all, entries);
            continue;
        }
        if !path.is_file() {
            continue;
        }
        if !all && (name.ends_with(".la") || name.ends_with(".txt")) {
            continue;
        }
        if entries.iter().any(|e| e.name == child_rel) {
            continue;
        }
        if let Some(bytes) = read(&path) {
            // Preserve the host exec bit: /lib/os-test/prebuilt ELFs must be
            // 0755 in the guest or the shell refuses to exec them.
            let exec = {
                use std::os::unix::fs::PermissionsExt;
                std::fs::metadata(&path)
                    .map(|m| m.permissions().mode() & 0o111 != 0)
                    .unwrap_or(false)
            };
            entries.push(Entry {
                name: child_rel,
                data: bytes,
                ino: entries.len() as u64 + 1,
                nlink: 1,
                mode: if exec { 0o100755 } else { 0o100644 },
            });
        }
    }
}

/// Build the newc initramfs archive for `arch` from the ELFs under `target/`,
/// with `esp`, Limine's files of the boot disk's ESP, under `lib/myos-boot/`
/// ([`build_boot_archives`]'s first).
pub fn build_initramfs(manifest_dir: &Path, arch: &str, esp: &[crate::limine_image::DiskFile]) -> Vec<u8> {
    build_boot_archives(manifest_dir, arch, esp).0
}

/// The initramfs and the tests module for `arch` (docs/testing.md): the
/// tests' runner and scripts (`/lib/myos-tests`), the programs the ports
/// name in `PORT_TEST_FILES` and the Linux layer's test programs go into
/// the second, which only the build's disks carry (`boot/tests`, beside
/// the slots): the ISO and the release's boot files are the first alone.
/// Every file a port of the image ships must exist (`read` panics
/// otherwise): `build.rs` runs the missing ports' build scripts before this.
pub fn build_boot_archives(
    manifest_dir: &Path,
    arch: &str,
    esp: &[crate::limine_image::DiskFile],
) -> (Vec<u8>, Vec<u8>) {
    let target = manifest_dir.join("target");
    let (kernel_triple, _none_triple, _myos_triple) = triples(arch);
    let mut entries: Vec<Entry> = Vec::new();
    let mut tests: Vec<Entry> = Vec::new();

    // Everything the ports ship: one descriptor per port (`port.env`, see
    // docs/ports.md), the same files `get-myos` would install from a package.
    let all_ports = crate::ports::load_all(manifest_dir);
    let image_ports: Vec<&crate::ports::Port> =
        all_ports.iter().filter(|p| p.role == crate::ports::Role::Image).collect();
    for port in &image_ports {
        install_port(&mut entries, port, manifest_dir, arch);
        install_files(&mut tests, port, &port.test_files, manifest_dir, arch);
    }
    // The packages' boot tests too (`lib/myos-tests/ports/2-<name>.sh`,
    // docs/testing.md): the runner reads every test's tags before it runs
    // any, and installs the packages only when a selected test needs them.
    for port in all_ports.iter().filter(|p| p.role == crate::ports::Role::Package) {
        for f in &port.files {
            if let crate::ports::FileSpec::File { src, path } = f {
                if path.starts_with("lib/myos-tests/") {
                    add(&mut tests, path, read(&manifest_dir.join(&port.dir).join(src)));
                }
            }
        }
    }

    // /usr skeleton (/usr, /usr/bin, /usr/bin/env, /usr/lib; the directory
    // prefix logic of the filesystems exposes the parents as directories).
    // /usr/bin/env is sbase's env, one more name of its multicall program:
    // a script that starts `#!/usr/bin/env python3` runs, which a script in
    // its place would not allow (a `#!` interpreter has to be a program).
    add_alias(&mut entries, "bin/sbase/env", "usr/bin/env");
    add(&mut entries, "usr/lib/.keep", Some(b"\n".to_vec()));
    // Mount points (mount(2) wants an existing directory, and the root is
    // read-only): /mnt, which `mount -a` binds /tmp/mnt over so a mount
    // point can be made below it; /boot, the boot disk's ESP, and /data, its
    // data partition (docs/install.md).
    add(&mut entries, "mnt/.keep", Some(b"\n".to_vec()));
    add(&mut entries, "boot/.keep", Some(b"\n".to_vec()));
    add(&mut entries, "data/.keep", Some(b"\n".to_vec()));
    // Root's home (`etc/policy`): /etc/rc binds a writable /home over the
    // image's; a login before that finds this one, empty and read-only.
    add(&mut entries, "home/root/.keep", Some(b"\n".to_vec()));
    // The security policy (docs/security.md); the kernel carries the same
    // file as its fallback.
    add(&mut entries, "etc/policy", read(&manifest_dir.join("etc/policy")));
    // The boot script init runs and the default of the administrator's part
    // (docs/install.md); /etc/dropbear, which /etc/rc binds a writable
    // directory over, for dropbear's host keys and authorized_keys.
    add(&mut entries, "etc/rc", read(&manifest_dir.join("etc/rc")));
    add(&mut entries, "etc/rc.local", read(&manifest_dir.join("etc/rc.local")));
    // How many ttys init starts a login on (docs/tty.md).
    add(&mut entries, "etc/ttys", read(&manifest_dir.join("etc/ttys")));
    // The names resolved without a lookup and the services known by name
    // (mlibc's resolver reads them; libgloss knows localhost and the DNS
    // port itself, docs/net.md).
    add(&mut entries, "etc/hosts", read(&manifest_dir.join("etc/hosts")));
    add(&mut entries, "etc/services", read(&manifest_dir.join("etc/services")));
    add(&mut entries, "etc/dropbear/.keep", Some(b"\n".to_vec()));

    // The `linux` launcher of the Linux compatibility layer (native, always
    // shipped: with the module loaded, `linux PROGRAM` works in any build).
    add(
        &mut entries,
        "bin/etc/linux",
        read(&target.join(format!("linux-launcher-{arch}-unknown-none"))),
    );
    // Optional Linux compatibility layer: its test programs (the tests
    // module's), kept out of $PATH under bin/linux, and the self-hosting
    // script.
    if feature_enabled("linux_compat") {
        add(
            &mut tests,
            "bin/linux/linux-smoke",
            read(&target.join(format!("linux-smoke-{arch}-linux-musl"))),
        );
        // A dynamically linked test: musl's libc.so as the dynamic linker
        // (its PT_INTERP path) and two shared objects in the default path.
        let dyn_dir = target.join("linux-compat").join(arch);
        add(
            &mut tests,
            &format!("lib/ld-musl-{arch}.so.1"),
            read(&dyn_dir.join(format!("ld-musl-{arch}.so.1"))),
        );
        for lib in ["libsmoke.so", "libsmoke2.so"] {
            add(&mut tests, &format!("lib/{lib}"), read(&dyn_dir.join(lib)));
        }
        add(&mut tests, "bin/linux/linux-dyn", read(&dyn_dir.join("linux-dyn")));
        // The two as non-PIE programs, loaded at their link address.
        for exe in ["linux-nopie", "linux-dyn-nopie"] {
            add(&mut tests, &format!("bin/linux/{exe}"), read(&dyn_dir.join(exe)));
        }
        // Building myos inside myos with Alpine's Rust (`sh /lib/self-host.sh DIR`).
        add(&mut entries, "lib/self-host.sh", read(&manifest_dir.join("linux-compat/self-host.sh")));
    }

    // Kernel modules -> lib/modules/<name>. The kernel loads the ones
    // boot.list names at boot, in its order; `insmod /lib/modules/<name>`
    // loads one that was not, e.g. the optional `linux` module in a build
    // without its feature.
    for m in crate::limine_image::all_modules() {
        add(
            &mut entries,
            &format!("lib/modules/{m}"),
            read(&target.join(format!("{m}-{kernel_triple}"))),
        );
    }
    add_mode(
        &mut entries,
        "lib/modules/boot.list",
        crate::limine_image::boot_list().into_bytes(),
        0o100644,
    );

    // The build's release (src/release.rs): what get-myos compares a
    // mirror's index with before installing from it.
    add_mode(
        &mut entries,
        "lib/myos-release",
        crate::release::Release::of_build(manifest_dir).text().into_bytes(),
        0o100644,
    );
    add_boot_files(&mut entries, esp);

    // Loadable keyboard maps (Swiss German default; US alternate).
    // Served at /lib/kbd/*.map via libfs (cpio lib/ → libfs nested tree).
    // Do NOT pack under etc/ — bootfs is flat (MAX_FILES=32) and register
    // failures are ignored, so /etc/kbd/*.map never appears on the guest.
    add(
        &mut entries,
        "lib/kbd/ch.map",
        read(&manifest_dir.join("modules/console/keymaps/ch.map")),
    );
    add(
        &mut entries,
        "lib/kbd/us.map",
        read(&manifest_dir.join("modules/console/keymaps/us.map")),
    );

    // The tests' runner and scripts (`PORT_TEST`, the `tests` port) are the
    // tests module's too.
    let (test_scripts, image): (Vec<Entry>, Vec<Entry>) =
        entries.into_iter().partition(|e| e.name.starts_with("lib/myos-tests/"));
    tests.extend(test_scripts);
    (archive(image), archive(tests))
}

/// The ports of the image a build on myos makes, by their own build
/// scripts (`scripts/self-host.sh` has the same names): C against newlib,
/// ripgrep, a `std` program with C in it (PCRE2), and mlibc, whose shared
/// objects are the image's (`/lib/ld.so`, `/lib/libc.so`).
#[allow(dead_code)]
const BUILT_ON_MYOS: [&str; 9] =
    ["oksh", "sbase", "ubase", "dropbear", "curl", "limine", "get-myos", "ripgrep", "mlibc"];

/// What a build on myos makes of the tree (`scripts/self-host.sh`): every
/// module (`lib/modules/<name>`), every `no_std` program of the image
/// (the `user` ports' files), the `std` ones, the C ones (`user/c`:
/// sec, play, battery) and the files of the ports in [`BUILT_ON_MYOS`],
/// from `target/` as [`build_boot_archives`] takes them. A missing one is
/// an error, as there.
#[allow(dead_code)]
pub(crate) fn built_on_myos(manifest_dir: &Path, arch: &str) -> Vec<Entry> {
    let target = manifest_dir.join("target");
    let (kernel_triple, _, _) = triples(arch);
    let mut entries: Vec<Entry> = Vec::new();
    for port in crate::ports::load_all(manifest_dir) {
        if port.role == crate::ports::Role::Image
            && (matches!(port.kind, crate::ports::Kind::User | crate::ports::Kind::Std | crate::ports::Kind::C)
                || BUILT_ON_MYOS.contains(&port.name.as_str()))
        {
            install_port(&mut entries, &port, manifest_dir, arch);
        }
    }
    for m in crate::limine_image::all_modules() {
        add(&mut entries, &format!("lib/modules/{m}"), read(&target.join(format!("{m}-{kernel_triple}"))));
    }
    // The tests' scripts are the tests module's, not the initramfs's.
    entries.retain(|e| !e.name.starts_with("lib/myos-tests/"));
    entries
}

/// The archive `base` (newc, as [`write_newc`] leaves one) with `built` in
/// it: each of its entries in place of the base's of that name, the rest of
/// the base as it was. The initramfs of a system that rebuilt part of
/// itself (`user/mkinitramfs`): what it did not build is what it runs.
/// Returns the archive, raw, and how many entries of the base were
/// replaced.
#[allow(dead_code)]
pub(crate) fn overlay(base: &[u8], built: Vec<Entry>) -> (Vec<u8>, usize) {
    let mut entries = read_newc(base);
    // The two number their inodes apart: the base's go after the built's.
    let shift = built.iter().map(|e| e.ino).max().unwrap_or(0) + 1;
    for e in &mut entries {
        e.ino += shift;
    }
    let names: std::collections::HashSet<&str> = built.iter().map(|e| e.name.as_str()).collect();
    let before = entries.len();
    entries.retain(|e| !names.contains(e.name.as_str()));
    let replaced = before - entries.len();
    entries.extend(built);
    // A hard-link group may have lost names: its count is the names left.
    let mut links: std::collections::HashMap<u64, u32> = std::collections::HashMap::new();
    for e in &entries {
        *links.entry(e.ino).or_default() += 1;
    }
    for e in &mut entries {
        e.nlink = links[&e.ino];
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    first_link_carries_data(&mut entries);
    (write_newc(&entries), replaced)
}

/// The entries of a newc archive, each name of a hard-link group with the
/// group's bytes (the archive has them once, [`first_link_carries_data`]):
/// a group stays whole whichever of its names is taken out.
fn read_newc(data: &[u8]) -> Vec<Entry> {
    let field = |hdr: &[u8], i: usize| -> usize {
        let hex = std::str::from_utf8(&hdr[6 + 8 * i..14 + 8 * i]).expect("newc: a header that is not text");
        usize::from_str_radix(hex, 16).expect("newc: a header field that is not hex")
    };
    let pad = |n: usize| (n + 3) & !3;
    let mut entries: Vec<Entry> = Vec::new();
    let mut groups: std::collections::HashMap<u64, Vec<u8>> = std::collections::HashMap::new();
    let mut off = 0;
    // No archive at all: nothing in it.
    while !data.is_empty() {
        let hdr = data.get(off..off + 110).expect("newc: an archive without its trailer");
        assert!(&hdr[..6] == b"070701", "newc: no entry at offset {off}");
        let (ino, mode, nlink) = (field(hdr, 0) as u64, field(hdr, 1) as u32, field(hdr, 4) as u32);
        let (filesize, namesize) = (field(hdr, 6), field(hdr, 11));
        let name_end = off + 110 + namesize;
        let name = std::str::from_utf8(&data[off + 110..name_end - 1]).expect("newc: a name that is not UTF-8");
        if name == "TRAILER!!!" {
            break;
        }
        let start = pad(name_end);
        let mut bytes = data[start..start + filesize].to_vec();
        if nlink > 1 {
            if bytes.is_empty() {
                bytes = groups.get(&ino).cloned().unwrap_or_default();
            } else {
                groups.insert(ino, bytes.clone());
            }
        }
        entries.push(Entry { name: name.to_string(), data: bytes, ino, nlink, mode });
        off = pad(start + filesize);
    }
    entries
}

/// `entries` as a newc archive, sorted and deduplicated by path (later
/// duplicates win for the same path), compressed ([`zstd`]).
fn archive(mut entries: Vec<Entry>) -> Vec<u8> {
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    entries.dedup_by(|a, b| a.name == b.name);
    first_link_carries_data(&mut entries);
    zstd(&write_newc(&entries))
}

/// `raw` as one zstd frame, as the kernel decodes the boot archives
/// (`kernel/src/fs/zstd.rs`, issue #621): its size in the header
/// (`--stream-size`) and a checksum after it (`--check`). Level 9: within
/// a tenth of -19's size at a twentieth of its time.
fn zstd(raw: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut child = Command::new("zstd")
        .args(["-9", "-q", "-c", "--check", &format!("--stream-size={}", raw.len())])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .expect("run zstd (a build prerequisite, README)");
    let mut stdin = child.stdin.take().expect("zstd stdin");
    // Fed from a thread: zstd writes while it reads, and a full stdout pipe
    // would stop it before it took all of stdin.
    let out = std::thread::scope(|s| {
        s.spawn(move || stdin.write_all(raw).expect("write to zstd"));
        child.wait_with_output().expect("wait for zstd")
    });
    assert!(out.status.success(), "zstd failed");
    out.stdout
}

/// A hard-link group's bytes go with its first entry in archive order: the
/// kernel's reader (`kernel/src/fs/cpio.rs`) takes them from there for the
/// names after it, and the sort may have put an alias first (`halt` before
/// `poweroff`).
fn first_link_carries_data(entries: &mut [Entry]) {
    let mut first: std::collections::HashMap<u64, usize> = std::collections::HashMap::new();
    for i in 0..entries.len() {
        if entries[i].nlink <= 1 {
            continue;
        }
        match first.get(&entries[i].ino) {
            None => {
                first.insert(entries[i].ino, i);
            }
            Some(&f) if !entries[i].data.is_empty() => {
                entries[f].data = std::mem::take(&mut entries[i].data);
            }
            Some(_) => {}
        }
    }
}

/// Serialize entries as a newc archive with a `TRAILER!!!` terminator.
fn write_newc(entries: &[Entry]) -> Vec<u8> {
    let mut out = Vec::new();
    for e in entries {
        write_entry(&mut out, e);
    }
    write_entry(&mut out, &Entry {
        name: "TRAILER!!!".to_string(),
        data: Vec::new(),
        ino: 0,
        nlink: 1,
        mode: 0o100644,
    });
    out
}

fn write_entry(out: &mut Vec<u8>, e: &Entry) {
    let namesize = e.name.len() + 1;
    let mut hdr = String::from("070701");
    for field in [
        e.ino,        // ino
        e.mode as u64, // mode (S_IFREG | perm, per entry)
        0,            // uid
        0,            // gid
        e.nlink as u64, // nlink
        0,            // mtime
        e.data.len() as u64, // filesize
        0,            // devmajor
        0,            // devminor
        0,            // rdevmajor
        0,            // rdevminor
        namesize as u64, // namesize
        0,            // check
    ] {
        hdr.push_str(&format!("{field:08x}"));
    }
    out.extend_from_slice(hdr.as_bytes());
    out.extend_from_slice(e.name.as_bytes());
    out.push(0);
    pad4(out);
    out.extend_from_slice(&e.data);
    pad4(out);
}

fn pad4(out: &mut Vec<u8>) {
    while out.len() % 4 != 0 {
        out.push(0);
    }
}