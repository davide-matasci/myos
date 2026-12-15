//! Kernel CSPRNG: ChaCha20 stream cipher as a DRBG, `/dev/urandom` + `/dev/random`.
//!
//! Modular design (Linux-shaped, simplified for phase-1; `docs/random.md`):
//! - [`rng::fill`]: pull `n` bytes from the ChaCha20 keystream; blocks are
//!   never reused (counter advances), and the key is replaced by keystream
//!   of its own (backwards secrecy) at every fold.
//! - Seeding: no single source is trusted alone. [`rng::init`] folds in the
//!   boot counters (cycle counter, RTC via [`crate::time`], addresses), the
//!   seed the firmware left in the device tree (`/chosen`'s `rng-seed`) and
//!   the CPU's random number generator where it has one (RDSEED or RDRAND,
//!   RNDR: [`crate::arch::hw_random`]). Timer ticks keep sampling the cycle
//!   counter's jitter into the stir pool ([`rng::stir_tick`]).
//! - Folding: the first [`rng::fill`] that finds [`rngpool::FOLD_SAMPLES`]
//!   samples there folds the stir pool, the counters and fresh words of
//!   the CPU's generator into the key, so the key a boot starts with is
//!   not the key it keeps. The key, the pool and that rule are the
//!   `rngpool` crate (`kernel/rngpool`), which the host tests; the sources
//!   are here.
//! - `/dev/urandom` + `/dev/random` expose the same pool (phase-1: no
//!   blocking distinction; Linux's `random(4)` semantics shrink to that for
//!   a single-user kernel). `/proc/rng` names the sources and counts the
//!   folds.

use core::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use rngpool::{BLOCK_BYTES, Fold, KEY_WORDS, Rng, Stir};
use spin::Mutex;

static RNG: Mutex<Rng> = Mutex::new(Rng::new());

/// The stir pool: the timer's samples since the last timer fold, outside
/// the generator's lock.
static STIR: Stir = Stir::new();

/// Bytes handed out (also an address-space entropy sample via addr_of!).
static BYTES_OUT: AtomicUsize = AtomicUsize::new(0);
/// Folds since boot (none: not seeded yet; written under `RNG`'s lock), and
/// which of the optional sources gave something (`/proc/rng`):
/// `HW_SEEDED` has a bit per name of `arch::HW_RANDOM_NAMES`.
static FOLDS: AtomicU64 = AtomicU64::new(0);
static DT_SEEDED: AtomicBool = AtomicBool::new(false);
static HW_SEEDED: AtomicU32 = AtomicU32::new(0);

/// The first fold, with what only a boot has: the firmware's seed.
fn seed(rng: &mut Rng) {
    for name in ["rng-seed", "kaslr-seed"] {
        let Some(seed) = crate::dt::chosen_seed(name) else {
            continue;
        };
        for chunk in seed.chunks(KEY_WORDS * 4) {
            let mut words = [0u32; KEY_WORDS];
            for (i, b) in chunk.iter().enumerate() {
                words[i / 4] |= u32::from(*b) << (i % 4 * 8);
            }
            rng.absorb(&words);
        }
        DT_SEEDED.store(true, Ordering::Relaxed);
    }
    fold(rng, Fold::Timer);
}

/// A fold: the stir pool when its batch of samples is why (`kind`), the
/// counters and, where the CPU has a random number generator, 256 bits of
/// it go into the key.
fn fold(rng: &mut Rng, kind: Fold) {
    let mut inputs = [arch_entropy_words(), [0; KEY_WORDS]];
    let hw = hw_words();
    let mut n = 1;
    if let Some((words, _)) = hw {
        inputs[1] = words;
        n = 2;
    }
    rng.fold(kind, &STIR, &inputs[..n]);
    // In the key now: the instructions that gave the words are sources.
    if let Some((_, sources)) = hw {
        HW_SEEDED.fetch_or(sources, Ordering::Relaxed);
    }
    FOLDS.fetch_add(1, Ordering::Relaxed);
}

/// Arch boot entropy: cycle counter / address-space layout / RTC.
///
/// Kept per-arch tiny and additive: few bits each on a machine that boots
/// the same way every time, so one input among the others, never the seed.
#[allow(unused_assignments)]
fn arch_entropy_words() -> [u32; KEY_WORDS] {
    let mut w = [0u32; KEY_WORDS];
    let mut i = 0usize;
    let cyc = crate::arch::cycle_counter();
    w[i % KEY_WORDS] ^= cyc as u32;
    i += 1;
    w[i % KEY_WORDS] ^= (cyc >> 32) as u32;
    i += 1;
    // Address-space layout (heap/bss/stack addresses differ per boot and
    // per build;Limine places the kernel at a fixed base but the heap bump
    // pointer lands on used frames).
    w[i % KEY_WORDS] ^= core::ptr::addr_of!(BYTES_OUT) as *const () as u32;
    i += 1;
    let t = crate::time::ticks();
    w[i % KEY_WORDS] ^= t as u32;
    i += 1;
    w[i % KEY_WORDS] ^= (t >> 32) as u32;
    i += 1;
    if let Some(sec) = crate::time::unix_seconds() {
        w[i % KEY_WORDS] ^= sec as u32;
        i += 1;
        w[i % KEY_WORDS] ^= (sec as u64 >> 32) as u32;
        i += 1;
    }
    // cpu id / smp state
    w[i % KEY_WORDS] ^= crate::smp::cpu_id() as u32 | 0x5bd1_e995;
    w
}

/// 256 bits of the CPU's random number generator (`arch::hw_random`) with
/// the instructions they came from (a bit per name of
/// `arch::HW_RANDOM_NAMES`), or nothing: a CPU without one, or one that
/// has nothing to give just now.
fn hw_words() -> Option<([u32; KEY_WORDS], u32)> {
    let mut w = [0u32; KEY_WORDS];
    let mut sources = 0;
    for pair in w.chunks_exact_mut(2) {
        let (v, source) = crate::arch::hw_random()?;
        pair[0] = v as u32;
        pair[1] = (v >> 32) as u32;
        sources |= 1 << source;
    }
    Some((w, sources))
}

/// Initialize + seed the pool. Called once from kernel init (BSP).
pub fn init() {
    let mut rng = RNG.lock();
    if FOLDS.load(Ordering::Relaxed) != 0 {
        return;
    }
    seed(&mut rng);
    // One extra fold over freshly sampled post-init state (the counters,
    // the CPU's generator); the pool keeps what it has for its first batch.
    fold(&mut rng, Fold::Volume);
}

/// Stir the pool with fresh timer/cycle jitter. Cheap enough to call from
/// the timer tick path (a couple of cycles + adds and a compare-and-swap,
/// no mixing, no lock).
pub fn stir_tick() {
    STIR.sample(crate::arch::cycle_counter() as u32);
}

/// Fill `out` with cryptographically-stirred random bytes.
///
/// Never fails once [`init`] has run; before init it self-seeds (safe for
/// early callers). The keystream counter guarantees no block reuse; when a
/// fold is due (`rngpool::FOLD_SAMPLES` timer samples in the pool, or
/// `rngpool::RESEED_INTERVAL` blocks) the key is folded with fresh entropy
/// before the next block, so future output stays forward-secure against a
/// snapshot of the key.
pub fn fill(out: &mut [u8]) {
    let mut rng = RNG.lock();
    if FOLDS.load(Ordering::Relaxed) == 0 {
        seed(&mut rng);
    }
    let mut idx = 0usize;
    while idx < out.len() {
        if let Some(kind) = rng.due(&STIR) {
            fold(&mut rng, kind);
        }
        let mut block = [0u8; BLOCK_BYTES];
        rng.next_block(&mut block);
        let n = (out.len() - idx).min(BLOCK_BYTES);
        out[idx..idx + n].copy_from_slice(&block[..n]);
        idx += n;
    }
    BYTES_OUT.fetch_add(out.len(), Ordering::Relaxed);
}

/// The sources that reached the key, in words: the counters and the timer
/// always, the device tree's seed when there was one, and each instruction
/// of the CPU's generator that gave a word of a fold.
pub fn sources() -> alloc::string::String {
    let mut out = alloc::string::String::from("counters timer");
    if DT_SEEDED.load(Ordering::Relaxed) {
        out.push_str(" dt-seed");
    }
    let hw = HW_SEEDED.load(Ordering::Relaxed);
    for (i, name) in crate::arch::HW_RANDOM_NAMES.iter().enumerate() {
        if hw & (1 << i) != 0 {
            out.push(' ');
            out.push_str(name);
        }
    }
    out
}

/// `/proc/rng`: the sources and the folds since boot (`docs/random.md`).
pub fn text() -> alloc::string::String {
    alloc::format!("sources {}\nfolds {}\n", sources(), FOLDS.load(Ordering::Relaxed))
}
