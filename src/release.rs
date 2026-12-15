// The release a build belongs to, for the packages (`src/packages.rs`) and
// the image (`lib/myos-release` in the initramfs): what `get-myos` compares
// to know whether a mirror's packages fit the running system.
//
// ```text
// release=202610050258 commit=edad890b abi=61
// ```
//
// - `release`: the committer date of `HEAD` in UTC, `YYYYMMDDHHMM`, so a
//   later build has the greater number (`0` outside a git checkout);
// - `commit`: the short hash, for people;
// - `abi`: high bits are the native ABI generation, low 16 bits are
//   one more than the highest syscall number. Within a generation a
//   kernel can run older binaries. Generation zero preserves the original
//   index format and a break also makes old installers reject the index.

use std::path::Path;
use std::process::Command;

pub struct Release {
    pub id: String,
    pub commit: String,
    pub abi: usize,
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
        Release { id, commit, abi: syscall_abi(manifest_dir) }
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
        Some(Release { id: field("release")?, commit: field("commit")?, abi: field("abi")?.parse().ok()? })
    }

    /// The text of `lib/myos-release` and of the index header's fields.
    pub fn text(&self) -> String {
        format!("release={} commit={} abi={}\n", self.id, self.commit, self.abi)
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
    let policy = std::fs::read_to_string(manifest_dir.join("toolchain/package-abi.env"))
        .expect("read package ABI");
    native_abi(&policy, max.expect("no syscall numbers in kernel/src/user/syscall.rs") + 1)
}

fn native_abi(policy: &str, calls: usize) -> usize {
    let mut values = policy.lines().filter_map(|line| line.strip_prefix("kernel="));
    let generation: usize = values.next().expect("missing kernel ABI").parse().expect("kernel ABI");
    assert!(values.next().is_none(), "duplicate kernel ABI");
    // Keep the result in the range of old get-myos's signed int.
    assert!(generation < 32768 && calls < 65536, "native ABI out of range");
    (generation << 16) | calls
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_abi_generations() {
        assert_eq!(native_abi("kernel=0\nmlibc=2", 96), 96);
        assert_eq!(native_abi("kernel=1", 97), 65536 + 97);
        assert!(native_abi("kernel=1", 1) > native_abi("kernel=0", 65535));
    }

    #[test]
    #[should_panic]
    fn no_implicit_break_on_overflow() {
        native_abi("kernel=0", 65536);
    }

    #[test]
    fn release_round_trip() {
        let abi = native_abi("kernel=2", 97);
        let r = Release { id: "42".into(), commit: "abc".into(), abi };
        assert_eq!(Release::parse(&r.text()).unwrap().abi, abi);
    }
}
