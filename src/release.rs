// The release a build belongs to, for the packages (`src/packages.rs`) and
// the image (`lib/myos-release` in the initramfs): what `get-myos` compares
// to know whether a mirror's packages fit the running system.
//
// ```text
// release=202610050258 commit=edad890b mlibc=1 modules=74 netfs=2 abi=96
// ```
//
// - `release`: the committer date of `HEAD` in UTC, `YYYYMMDDHHMM`, so a
//   later build has the greater number (`0` outside a git checkout);
// - `commit`: the short hash, for people;
// - `abi`: the native syscall ABI, the count of syscall numbers the kernel
//   knows (`kernel/src/user/syscall.rs`). The numbers only grow
//   (`AGENTS.md`), so a package built against `abi=N` needs a kernel
//   with `abi >= N`, and `get-myos` refuses an index whose `abi` is above
//   the system's: its programs could call syscalls the kernel lacks.

use std::path::Path;
use std::process::Command;

// Bump on incompatible changes to the shared libc or its dynamic loader.
// Static programs do not depend on this interface.
pub const MLIBC_ABI: u32 = 1;

// Exact userspace protocol versions, independent of the syscall count.
// netfs 2 accepts TCP and Unix offers by opening L.SEQ (also socketpair).
pub const NETFS_ABI: u32 = 2;

pub struct Release {
    pub id: String,
    pub commit: String,
    pub abi: usize,
    pub mlibc: u32,
    pub modules: u32,
    pub netfs: Option<u32>,
}

impl Release {
    /// The build's release, from the checkout and the kernel source.
    pub fn current(manifest_dir: &Path) -> Release {
        // safe.directory: in CI the checkout belongs to another user than the
        // container's, and actions/checkout's own exception is in a HOME the
        // later steps do not see.
        let git = |args: &[&str]| {
            Command::new("git")
                .args(["-c", "safe.directory=*", "-C"])
                .arg(manifest_dir)
                .args(args)
                .env("TZ", "UTC")
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty())
        };
        let id = git(&["log", "-1", "--date=format-local:%Y%m%d%H%M", "--format=%cd"])
            .unwrap_or_else(|| "0".to_string());
        // Without git, the commit CI is building, if it says.
        let commit = git(&["rev-parse", "--short=8", "HEAD"])
            .or_else(|| std::env::var("GITHUB_SHA").ok().map(|s| s.chars().take(8).collect()))
            .unwrap_or_else(|| "unknown".to_string());
        let source = std::fs::read_to_string(manifest_dir.join("modules/abi/src/lib.rs"))
            .expect("read the kernel module ABI");
        let modules = source.lines()
            .find_map(|line| line.strip_prefix("pub const ABI_VERSION: u32 = "))
            .expect("module ABI constant")
            .trim_end_matches(';').parse().expect("module ABI number");
        Release { id, commit, abi: syscall_abi(manifest_dir), mlibc: MLIBC_ABI, modules, netfs: Some(NETFS_ABI) }
    }

    /// The release of the images in `target/`: `target/myos-release`,
    /// which the x86_64 image build writes (`build.rs`), so that whoever
    /// packs later (the aarch64 and riscv64 initramfs the launcher makes,
    /// the ESP's slot version, the packages' index and boot list) stamps
    /// the same release as the images; CI's kernels bundle carries it, so
    /// a run that reuses the bundle's images does not stamp its packages
    /// with a newer release than theirs (`get-myos --upgrade` would then
    /// never find them up to date). Without the file, the checkout's.
    pub fn of_build(manifest_dir: &Path) -> Release {
        std::fs::read_to_string(manifest_dir.join("target/myos-release"))
            .ok()
            .and_then(|text| Release::parse(&text))
            .unwrap_or_else(|| Release::current(manifest_dir))
    }

    /// The release of a `lib/myos-release` text, if it is one.
    fn parse(text: &str) -> Option<Release> {
        let field = |name: &str| {
            text.split_whitespace()
                .find_map(|w| w.strip_prefix(name).and_then(|w| w.strip_prefix('=')))
                .map(str::to_string)
        };
        Some(Release {
            id: field("release")?,
            commit: field("commit")?,
            abi: field("abi")?.parse().ok()?,
            mlibc: field("mlibc")?.parse().ok()?,
            modules: field("modules")?.parse().ok()?,
            // Never stamp an older cached image with the checkout's ABI.
            netfs: field("netfs").and_then(|v| v.parse().ok()),
        })
    }

    /// The text of `lib/myos-release` and of the index header's fields.
    pub fn text(&self) -> String {
        let netfs = self.netfs.map(|v| format!(" netfs={v}")).unwrap_or_default();
        format!(
            "release={} commit={} mlibc={} modules={}{netfs} abi={}\n",
            self.id, self.commit, self.mlibc, self.modules, self.abi
        )
    }
}

/// One more than the highest native syscall number the kernel defines.
fn syscall_abi(manifest_dir: &Path) -> usize {
    let src = std::fs::read_to_string(manifest_dir.join("kernel/src/user/syscall.rs"))
        .expect("read kernel/src/user/syscall.rs for the syscall ABI");
    let mut max = None;
    for line in src.lines() {
        let t = line.trim();
        let Some(rest) = t.strip_prefix("const SYS_") else {
            continue;
        };
        let Some((_, value)) = rest.split_once(": usize = ") else {
            continue;
        };
        let n: usize = value.trim_end_matches(';').trim().parse().expect("syscall number");
        max = Some(max.map_or(n, |m: usize| m.max(n)));
    }
    max.expect("no syscall numbers in kernel/src/user/syscall.rs") + 1
}
