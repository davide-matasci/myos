//! Per-process namespaces (docs/security.md): what a process can name.
//!
//! Without one a process sees the whole tree. With one it sees only its
//! bindings: each puts a real directory or file (`source`) at a path of the
//! process's own tree (`target`), with the rights that can be used through
//! it. A path under no binding does not exist; a directory above bindings
//! (`/` when only `/bin` is bound) is made up and only lists them. A
//! namespace is inherited on fork, kept across exec, and only ever narrowed
//! (`SYS_NS`, `chroot`): a binding's source is named in the caller's own
//! namespace, with at most the caller's rights there, and shows what the
//! caller sees there, the caller's bindings below it included
//! ([`Namespace::from_view`]).

use alloc::string::String;
use alloc::vec::Vec;

use crate::sec::Rights;

pub struct Binding {
    /// The path in the process's tree (canonical, absolute).
    pub target: String,
    /// The real path behind it (canonical, absolute).
    pub source: String,
    pub rights: Rights,
}

pub struct Namespace {
    pub binds: Vec<Binding>,
    /// The made-up directories that lie under a binding: nothing of that
    /// binding shows at or below one, only the bindings below it. They are
    /// the directories above a binding that the binding they lie under
    /// lacks (`/lib/fonts` over a font bound there, when `/` is the
    /// system's and it has no `/lib/fonts`), and the targets whose source
    /// was itself made up in the maker's namespace.
    made_up: Vec<String>,
}

/// One line of a new namespace's description (`SYS_NS`): at `target`, what
/// the caller sees at `source`, a path of its own tree (canonical,
/// absolute, no symbolic link on the way), with at most `rights`.
pub struct Line {
    pub target: String,
    pub source: String,
    pub rights: Rights,
}

/// The most bindings a namespace holds, the ones carried over from its
/// maker's included, and the most made-up directories under them
/// (docs/security.md): a namespace of namespaces would multiply them at
/// each level otherwise.
pub const MAX_BINDS: usize = 1024;

/// Where a path of the process's tree leads.
pub enum Mapped {
    /// A real path.
    Real(String),
    /// A directory above bindings: listable, nothing else.
    Synthetic,
}

/// `path` relative to `prefix` (`""`, or starting with `/`), if it lies at
/// or below it component-wise.
fn below<'a>(path: &'a str, prefix: &str) -> Option<&'a str> {
    if prefix == "/" {
        return Some(if path == "/" { "" } else { path });
    }
    let rest = path.strip_prefix(prefix)?;
    (rest.is_empty() || rest.starts_with('/')).then_some(rest)
}

fn join(base: &str, rest: &str) -> String {
    if rest.is_empty() {
        return String::from(base);
    }
    if base == "/" {
        return String::from(rest);
    }
    let mut s = String::from(base);
    s.push_str(rest);
    s
}

impl Clone for Namespace {
    fn clone(&self) -> Namespace {
        Namespace {
            binds: self
                .binds
                .iter()
                .map(|b| Binding { target: b.target.clone(), source: b.source.clone(), rights: b.rights })
                .collect(),
            made_up: self.made_up.clone(),
        }
    }
}

/// The line whose view `path` of the new tree is in: the one with the
/// longest target above it (the last of two with the same one, as
/// [`Namespace::map`] takes the last such binding).
fn covering(lines: &[Line], path: &str) -> Option<usize> {
    let at = |i: usize| lines[i].target.len();
    (0..lines.len()).filter(|&i| below(path, &lines[i].target).is_some()).max_by_key(|&i| at(i))
}

/// The directory holding `path` (`None` for `/`).
fn parent(path: &str) -> Option<&str> {
    match path.rfind('/')? {
        0 if path.len() == 1 => None,
        0 => Some("/"),
        i => Some(&path[..i]),
    }
}

impl Namespace {
    /// The namespace `lines` describe to a caller in `from` (`None`: the
    /// whole tree): at each target what the caller sees at the source. That
    /// is the binding leading there and, carried over to the same place
    /// below the target, each of the caller's bindings below the source
    /// (the apps of the session `run-myos` is started in: without them the
    /// source's own directory showed through, where they are not) and
    /// each of its made-up directories there, all with at most the
    /// caller's rights. A source the caller's namespace makes up is made
    /// up at the target too: only the bindings below it come, and what
    /// another line has there does not show through. A line with a deeper
    /// target covers what another shows there, carried bindings too, as a
    /// deeper binding does. `None` when a source is not there, or when the
    /// bindings or the made-up directories are more than [`MAX_BINDS`].
    pub fn from_view(from: Option<&Namespace>, lines: &[Line]) -> Option<Namespace> {
        let caller = |real: &str| from.map_or(Rights::ALL, |n| n.rights(real));
        let mut binds = Vec::new();
        let mut made_up = Vec::new();
        for (i, line) in lines.iter().enumerate() {
            let source = match from {
                Some(n) => n.map(&line.source)?,
                None => Mapped::Real(line.source.clone()),
            };
            let covers = |path: &str| covering(lines, path) == Some(i);
            match source {
                Mapped::Real(real) => {
                    crate::fs::stat(&real)?;
                    if covers(&line.target) {
                        let rights = line.rights & caller(&real);
                        binds.push(Binding { target: line.target.clone(), source: real, rights });
                    }
                }
                Mapped::Synthetic if covers(&line.target) => made_up.push(line.target.clone()),
                Mapped::Synthetic => {}
            }
            // What the caller has below the source, at the same place
            // below the target.
            let carried = |path: &str| {
                let rest = below(path, &line.source).filter(|rest| !rest.is_empty())?;
                Some(join(&line.target, rest)).filter(|target| covers(target))
            };
            for b in from.map_or(&[][..], |n| &n.binds) {
                if let Some(target) = carried(&b.target) {
                    binds.push(Binding { target, source: b.source.clone(), rights: line.rights & caller(&b.source) });
                }
            }
            for dir in from.map_or(&[][..], |n| &n.made_up) {
                made_up.extend(carried(dir));
            }
            if binds.len() > MAX_BINDS || made_up.len() > MAX_BINDS {
                return None;
            }
        }
        let mut ns = Namespace { binds, made_up };
        // The limit holds for the directories found missing too: a
        // namespace made in this one carries them all.
        let missing = ns.missing_dirs(MAX_BINDS - ns.made_up.len())?;
        ns.made_up.extend(missing);
        Some(ns)
    }

    /// The directories above the bindings that the binding they lie under
    /// lacks, beside those already made up. Without them a bound file
    /// opened while the directory holding it did not exist (`lstat`:
    /// `ENOENT`), which fontconfig, for one, takes for a directory to
    /// skip. `None` once they are more than `room`.
    fn missing_dirs(&self, room: usize) -> Option<Vec<String>> {
        let mut seen: Vec<&str> = Vec::new();
        let mut missing = Vec::new();
        for b in &self.binds {
            let mut dir = b.target.as_str();
            while let Some(up) = parent(dir) {
                dir = up;
                if seen.contains(&dir) {
                    break;
                }
                seen.push(dir);
                if self.made_up.iter().any(|d| d == dir) {
                    continue;
                }
                if let Some(Mapped::Real(real)) = self.map(dir) {
                    if crate::fs::stat(&real).is_none() {
                        if missing.len() == room {
                            return None;
                        }
                        missing.push(String::from(dir));
                    }
                }
            }
        }
        Some(missing)
    }

    /// Where `virt` (canonical, absolute) leads: the binding it is seen
    /// through, else a made-up directory above bindings.
    pub fn map(&self, virt: &str) -> Option<Mapped> {
        if let Some((b, rest)) = self.binding(virt) {
            return Some(Mapped::Real(join(&b.source, rest)));
        }
        self.binds.iter().any(|b| below(&b.target, virt).is_some()).then_some(Mapped::Synthetic)
    }

    /// The binding `virt` (canonical, absolute) is seen through, and the
    /// path below its target: the one with the longest target above it,
    /// unless a made-up directory lies between the two.
    fn binding<'a>(&self, virt: &'a str) -> Option<(&Binding, &'a str)> {
        let (b, rest) = self
            .binds
            .iter()
            .filter_map(|b| below(virt, &b.target).map(|rest| (b, rest)))
            .max_by_key(|(b, _)| b.target.len())?;
        let hidden = self.made_up.iter().any(|d| d.len() >= b.target.len() && below(virt, d).is_some());
        (!hidden).then_some((b, rest))
    }

    /// The rights through the bindings that lead to `real`: what any name
    /// of the file in this tree allows.
    pub fn rights(&self, real: &str) -> Rights {
        self.binds
            .iter()
            .filter(|b| below(real, &b.source).is_some())
            .fold(Rights::NONE, |r, b| r | b.rights)
    }

    /// The names a made-up directory `virt` lists: the next component of
    /// each binding target below it.
    pub fn children(&self, virt: &str) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for b in &self.binds {
            let Some(rest) = below(&b.target, virt) else {
                continue;
            };
            let Some(name) = rest.trim_start_matches('/').split('/').next().filter(|n| !n.is_empty()) else {
                continue;
            };
            if !out.iter().any(|n| n == name) {
                out.push(String::from(name));
            }
        }
        out
    }

    /// The process's name for `real`, if a binding leads to it (the longest
    /// source wins). Both sides are compared with their bind mounts
    /// resolved: a source is kept as the caller named it (`/mnt/a`), while
    /// a path made from a node is where the file is stored (`/tmp/mnt/a`,
    /// `vfs::node_path`).
    pub fn to_virtual(&self, real: &str) -> Option<String> {
        let real = crate::fs::vfs::canonical(real)?;
        // Under no binding, the file may still be in view through a bind
        // mount (a root's /dev, bound from the system's): name it there.
        self.through_bindings(&real).or_else(|| {
            crate::fs::vfs::bound_names(&real).iter().find_map(|name| self.through_bindings(name))
        })
    }

    /// `virt` (canonical, absolute) is a name of the file stored at `real`,
    /// with no symbolic link on the way.
    pub fn names(&self, virt: &str, real: &str) -> bool {
        let Some(Mapped::Real(path)) = self.map(virt) else {
            return false;
        };
        let stored = crate::fs::vfs::canonical(&path);
        stored.is_some() && stored == crate::fs::vfs::canonical(real)
    }

    /// `real` as the binding holding it names it, the longest one first,
    /// when that name is seen through the binding: not one a deeper binding
    /// or a made-up directory hides.
    fn through_bindings(&self, real: &str) -> Option<String> {
        self.binds
            .iter()
            .filter_map(|b| {
                let source = crate::fs::vfs::canonical(&b.source)?;
                let name = join(&b.target, below(real, &source)?);
                let seen = self.binding(&name).is_some_and(|(through, _)| core::ptr::eq(through, b));
                seen.then_some((source.len(), name))
            })
            .max_by_key(|&(len, _)| len)
            .map(|(_, name)| name)
    }
}
