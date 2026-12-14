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
//! - Folding: the first [`rng::fill`] after [`FOLD_SAMPLES`] new samples
//!   folds the stir pool, the counters and fresh words of the CPU's
//!   generator into the key, so the key a boot starts with is not the key
//!   it keeps.
//! - `/dev/urandom` + `/dev/random` expose the same pool (phase-1: no
//!   blocking distinction; Linux's `random(4)` semantics shrink to that for
//!   a single-user kernel). `/proc/rng` names the sources and counts the
//!   folds.

use core::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use spin::Mutex;

/// ChaCha20 block function: 64-byte keystream block from a 32-byte key,
/// 12-byte counter, 4-byte nonce (RFC 8439 reduced to 12 rounds is NOT used
/// here — full 20 rounds, `chacha20_block`-compatible layout).
const KEY_WORDS: usize = 8;
const BLOCK_BYTES: usize = 64;
const RESEED_INTERVAL: u64 = 1 << 20; // blocks before a fold whatever the samples
/// Timer samples that make the next `fill` fold the stir pool into the key:
/// two thirds of a second of one busy CPU's ticks, up to a minute of an
/// idle machine's (a halted CPU ticks about once a second,
/// `docs/scheduler.md`). Not fewer: whoever learned a key could follow a
/// fold of one or two samples by trying their few unknown bits against the
/// output, fold after fold; 64 samples at once are out of reach.
const FOLD_SAMPLES: u64 = 64;
const STIR_WORDS: usize = 16;

struct Rng {
    key: [u32; KEY_WORDS],
    counter: u64,
    nonce: u32,
    /// Blocks generated since the last fold.
    since_mix: u64,
    /// `STIRS` at the last fold: the samples since are the next one's.
    mixed_at: u64,
    initialized: bool,
}

static RNG: Mutex<Rng> = Mutex::new(Rng::new());

/// The stir pool: the timer's samples since the last fold. Atomics, not
/// under the generator's lock: a tick never waits for a `fill`, and none is
/// lost to one that holds the lock for a long read.
static STIR: [AtomicU32; STIR_WORDS] = [const { AtomicU32::new(0) }; STIR_WORDS];

/// Bytes handed out (also an address-space entropy sample via addr_of!).
static BYTES_OUT: AtomicUsize = AtomicUsize::new(0);
/// Monotonic stir counter (also an entropy input).
static STIRS: AtomicU64 = AtomicU64::new(0);
/// Folds since boot, and which of the optional sources gave something
/// (`/proc/rng`).
static FOLDS: AtomicU64 = AtomicU64::new(0);
static DT_SEEDED: AtomicBool = AtomicBool::new(false);
static HW_SEEDED: AtomicBool = AtomicBool::new(false);

impl Rng {
    const fn new() -> Self {
        Self {
            key: [0; KEY_WORDS],
            counter: 0,
            nonce: 0,
            since_mix: 0,
            mixed_at: 0,
            initialized: false,
        }
    }

    /// One ChaCha20 block (20 rounds). `out` is 64 bytes of keystream.
    fn block(&self, counter: u64, out: &mut [u8; BLOCK_BYTES]) {
        // RFC 8439 state: "expa nd 3- by te k" constants, key, counter lo/hi,
        // nonce.
        let mut st = [
            0x6170_7865u32,
            0x3320_646e,
            0x7962_2d32,
            0x6b20_6574,
            self.key[0],
            self.key[1],
            self.key[2],
            self.key[3],
            self.key[4],
            self.key[5],
            self.key[6],
            self.key[7],
            counter as u32,
            (counter >> 32) as u32,
            self.nonce,
            0x9E37_79B9, // golden-ratio filler nonce word
        ];
        let init = st;
        for _ in 0..10 {
            // column rounds
            quarter(&mut st, 0, 4, 8, 12);
            quarter(&mut st, 1, 5, 9, 13);
            quarter(&mut st, 2, 6, 10, 14);
            quarter(&mut st, 3, 7, 11, 15);
            // diagonal rounds
            quarter(&mut st, 0, 5, 10, 15);
            quarter(&mut st, 1, 6, 11, 12);
            quarter(&mut st, 2, 7, 8, 13);
            quarter(&mut st, 3, 4, 9, 14);
        }
        for (i, w) in out.chunks_exact_mut(4).enumerate() {
            let v = st[i].wrapping_add(init[i]);
            w.copy_from_slice(&v.to_le_bytes());
        }
    }

    /// Fold up to a key's worth of entropy into the key: XOR the words in,
    /// then replace the key and the nonce by keystream of the result (the
    /// ChaCha block as the mixer — a hash function would do; this keeps the
    /// module dependency-free). Every bit of the old key and of the words
    /// reaches the new key, no later input can cancel an earlier one, and
    /// the old key cannot be computed from the new.
    fn absorb(&mut self, words: &[u32]) {
        for (k, w) in self.key.iter_mut().zip(words) {
            *k ^= *w;
        }
        let mut out = [0u8; BLOCK_BYTES];
        self.block(self.counter, &mut out);
        self.counter = self.counter.wrapping_add(1);
        let word = |i: usize| u32::from_le_bytes([out[i * 4], out[i * 4 + 1], out[i * 4 + 2], out[i * 4 + 3]]);
        for (i, k) in self.key.iter_mut().enumerate() {
            *k = word(i);
        }
        self.nonce = word(KEY_WORDS);
    }

    /// The first fold, with what only a boot has: the firmware's seed.
    fn seed(&mut self) {
        for name in ["rng-seed", "kaslr-seed"] {
            let Some(seed) = crate::dt::chosen_seed(name) else {
                continue;
            };
            for chunk in seed.chunks(KEY_WORDS * 4) {
                let mut words = [0u32; KEY_WORDS];
                for (i, b) in chunk.iter().enumerate() {
                    words[i / 4] |= u32::from(*b) << (i % 4 * 8);
                }
                self.absorb(&words);
            }
            DT_SEEDED.store(true, Ordering::Relaxed);
        }
        self.mix();
    }

    /// A fold: the stir pool, the counters and, where the CPU has a random
    /// number generator, 256 bits of it go into the key.
    fn mix(&mut self) {
        let mut stir = [0u32; STIR_WORDS];
        for (w, slot) in stir.iter_mut().zip(&STIR) {
            *w = slot.swap(0, Ordering::Relaxed);
        }
        self.mixed_at = STIRS.load(Ordering::Relaxed);
        for words in stir.chunks_exact(KEY_WORDS) {
            self.absorb(words);
        }
        self.absorb(&arch_entropy_words());
        if let Some(words) = hw_words() {
            self.absorb(&words);
            HW_SEEDED.store(true, Ordering::Relaxed);
        }
        self.since_mix = 0;
        self.initialized = true;
        FOLDS.fetch_add(1, Ordering::Relaxed);
    }

    /// A fold is due: enough new samples (the time basis), or enough output.
    fn fold_due(&self) -> bool {
        STIRS.load(Ordering::Relaxed).wrapping_sub(self.mixed_at) >= FOLD_SAMPLES || self.since_mix >= RESEED_INTERVAL
    }
}

fn quarter(s: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize) {
    s[a] = s[a].wrapping_add(s[b]);
    s[d] = (s[d] ^ s[a]).rotate_left(16);
    s[c] = s[c].wrapping_add(s[d]);
    s[b] = (s[b] ^ s[c]).rotate_left(12);
    s[a] = s[a].wrapping_add(s[b]);
    s[d] = (s[d] ^ s[a]).rotate_left(8);
    s[c] = s[c].wrapping_add(s[d]);
    s[b] = (s[b] ^ s[c]).rotate_left(7);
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

/// 256 bits of the CPU's random number generator (`arch::hw_random`), or
/// nothing: a CPU without one, or one that has nothing to give just now.
fn hw_words() -> Option<[u32; KEY_WORDS]> {
    let mut w = [0u32; KEY_WORDS];
    for pair in w.chunks_exact_mut(2) {
        let v = crate::arch::hw_random()?;
        pair[0] = v as u32;
        pair[1] = (v >> 32) as u32;
    }
    Some(w)
}

/// Initialize + seed the pool. Called once from kernel init (BSP).
pub fn init() {
    let mut rng = RNG.lock();
    if rng.initialized {
        return;
    }
    rng.seed();
    // One extra mix over freshly sampled post-init state (timer tick drift).
    rng.mix();
}

/// Stir the pool with fresh timer/cycle jitter. Cheap enough to call from
/// the timer tick path (a couple of cycles + adds, no mixing).
pub fn stir_tick() {
    // IRQ context: no lock. Rotate/accumulate, so every sample changes its
    // word; the load and the store are two steps, and two CPUs on one word
    // at once lose one of their two samples, nothing else.
    let n = STIRS.fetch_add(1, Ordering::Relaxed);
    let slot = &STIR[n as usize % STIR_WORDS];
    let jit = crate::arch::cycle_counter() as u32;
    slot.store(slot.load(Ordering::Relaxed).rotate_left(7).wrapping_add(jit ^ n as u32), Ordering::Relaxed);
}

/// Fill `out` with cryptographically-stirred random bytes.
///
/// Never fails once [`init`] has run; before init it self-seeds (safe for
/// early callers). The keystream counter guarantees no block reuse; when a
/// fold is due ([`FOLD_SAMPLES`] new timer samples, or `RESEED_INTERVAL`
/// blocks) the key is folded with fresh entropy before the next block, so
/// future output stays forward-secure against a snapshot of the key.
pub fn fill(out: &mut [u8]) {
    let mut rng = RNG.lock();
    if !rng.initialized {
        rng.seed();
    }
    let mut idx = 0usize;
    while idx < out.len() {
        if rng.fold_due() {
            rng.mix();
        }
        let mut block = [0u8; BLOCK_BYTES];
        rng.block(rng.counter, &mut block);
        rng.counter = rng.counter.wrapping_add(1);
        rng.since_mix += 1;
        let n = (out.len() - idx).min(BLOCK_BYTES);
        out[idx..idx + n].copy_from_slice(&block[..n]);
        idx += n;
    }
    BYTES_OUT.fetch_add(out.len(), Ordering::Relaxed);
}

/// The sources that reached the key, in words: the counters and the timer
/// always, the device tree's seed and the CPU's generator when they gave
/// something.
pub fn sources() -> alloc::string::String {
    let mut out = alloc::string::String::from("counters timer");
    if DT_SEEDED.load(Ordering::Relaxed) {
        out.push_str(" dt-seed");
    }
    if let Some(name) = crate::arch::hw_random_name().filter(|_| HW_SEEDED.load(Ordering::Relaxed)) {
        out.push(' ');
        out.push_str(name);
    }
    out
}

/// `/proc/rng`: the sources and the folds since boot (`docs/random.md`).
pub fn text() -> alloc::string::String {
    alloc::format!("sources {}\nfolds {}\n", sources(), FOLDS.load(Ordering::Relaxed))
}
