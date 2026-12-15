//! The state of the kernel's random number generator, without its sources
//! (`kernel/src/rng.rs` has those; `docs/random.md`): the ChaCha20 key and
//! its keystream, the fold that takes entropy into the key, the stir pool
//! the timer's samples collect in, and the rule for when a fold is due.
//! `no_std` and apart from the kernel so that the host tests it
//! (`cargo test -p rngpool`).
#![no_std]

use core::sync::atomic::{AtomicU32, AtomicU64, Ordering};

/// ChaCha20 block function: 64-byte keystream block from a 32-byte key,
/// 12-byte counter, 4-byte nonce (RFC 8439 reduced to 12 rounds is NOT used
/// here — full 20 rounds, `chacha20_block`-compatible layout).
pub const KEY_WORDS: usize = 8;
pub const BLOCK_BYTES: usize = 64;
/// Blocks before a fold whatever the samples.
pub const RESEED_INTERVAL: u64 = 1 << 20;
/// Timer samples that make the next read fold the stir pool into the key:
/// two thirds of a second of one busy CPU's ticks, up to a minute of an
/// idle machine's (a halted CPU ticks about once a second,
/// `docs/scheduler.md`). Not fewer: whoever learned a key could follow a
/// fold of one or two samples by trying their few unknown bits against the
/// output, fold after fold; 64 samples at once are out of reach.
pub const FOLD_SAMPLES: u64 = 64;
const STIR_WORDS: usize = 16;

/// The stir pool: the timer's samples since the last timer fold. Atomics,
/// not under the generator's lock: a tick never waits for a read, and none
/// is lost to one that holds the lock for a long time.
pub struct Stir {
    words: [AtomicU32; STIR_WORDS],
    /// Samples since boot (also an entropy input).
    samples: AtomicU64,
}

impl Stir {
    pub const fn new() -> Self {
        Self { words: [const { AtomicU32::new(0) }; STIR_WORDS], samples: AtomicU64::new(0) }
    }

    /// Take one sample. IRQ context: no lock. Rotate/accumulate, so every
    /// sample changes its word; the load and the store are two steps, and
    /// two CPUs on one word at once lose one of their two samples, nothing
    /// else.
    pub fn sample(&self, w: u32) {
        let n = self.samples.fetch_add(1, Ordering::Relaxed);
        let word = &self.words[n as usize % STIR_WORDS];
        word.store(word.load(Ordering::Relaxed).rotate_left(7).wrapping_add(w ^ n as u32), Ordering::Relaxed);
    }

    /// Samples taken since boot.
    pub fn samples(&self) -> u64 {
        self.samples.load(Ordering::Relaxed)
    }
}

impl Default for Stir {
    fn default() -> Self {
        Self::new()
    }
}

/// Why a fold is due, which says what it takes.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Fold {
    /// [`FOLD_SAMPLES`] new timer samples: the fold takes the stir pool.
    Timer,
    /// [`RESEED_INTERVAL`] blocks of output and no batch of samples yet:
    /// the fold leaves the pool and its count alone, so the samples there
    /// still reach the key [`FOLD_SAMPLES`] at a time. Taking them now
    /// would start the count again, and a machine that reads much could
    /// then fold its samples a few at a time, or never a whole batch.
    Volume,
}

pub struct Rng {
    key: [u32; KEY_WORDS],
    counter: u64,
    nonce: u32,
    /// Blocks generated since the last fold.
    since_fold: u64,
    /// The pool's samples at the last timer fold: those since are the
    /// next one's.
    folded_at: u64,
}

impl Rng {
    pub const fn new() -> Self {
        Self { key: [0; KEY_WORDS], counter: 0, nonce: 0, since_fold: 0, folded_at: 0 }
    }

    /// The ChaCha20 state of block `counter`: RFC 8439's "expa nd 3- by te k"
    /// constants, the key, the counter lo/hi, the nonce.
    fn state(&self, counter: u64) -> [u32; 16] {
        [
            0x6170_7865,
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
        ]
    }

    /// Fold up to a key's worth of entropy into the key: XOR the words in,
    /// then replace the key and the nonce by keystream of the result (the
    /// ChaCha block as the mixer — a hash function would do; this keeps the
    /// crate dependency-free). Every bit of the old key and of the words
    /// reaches the new key, no later input can cancel an earlier one, and
    /// the old key cannot be computed from the new.
    pub fn absorb(&mut self, words: &[u32]) {
        for (k, w) in self.key.iter_mut().zip(words) {
            *k ^= *w;
        }
        let mut out = [0u8; BLOCK_BYTES];
        chacha20_block(&self.state(self.counter), &mut out);
        self.counter = self.counter.wrapping_add(1);
        let word = |i: usize| u32::from_le_bytes([out[i * 4], out[i * 4 + 1], out[i * 4 + 2], out[i * 4 + 3]]);
        for (i, k) in self.key.iter_mut().enumerate() {
            *k = word(i);
        }
        self.nonce = word(KEY_WORDS);
    }

    /// The fold that is due, if one is: a batch of timer samples (the time
    /// basis) before the output's volume, which a timer fold answers too.
    pub fn due(&self, stir: &Stir) -> Option<Fold> {
        if stir.samples().wrapping_sub(self.folded_at) >= FOLD_SAMPLES {
            Some(Fold::Timer)
        } else if self.since_fold >= RESEED_INTERVAL {
            Some(Fold::Volume)
        } else {
            None
        }
    }

    /// A fold: the stir pool when the timer's batch is why (`kind`), then
    /// `inputs`, a key's worth each (the caller's other sources).
    pub fn fold(&mut self, kind: Fold, stir: &Stir, inputs: &[[u32; KEY_WORDS]]) {
        if kind == Fold::Timer {
            let mut pool = [0u32; STIR_WORDS];
            for (w, word) in pool.iter_mut().zip(&stir.words) {
                *w = word.swap(0, Ordering::Relaxed);
            }
            self.folded_at = stir.samples();
            for words in pool.chunks_exact(KEY_WORDS) {
                self.absorb(words);
            }
        }
        for words in inputs {
            self.absorb(words);
        }
        self.since_fold = 0;
    }

    /// The next 64 bytes of keystream. The counter guarantees that no
    /// block is used twice under one key.
    pub fn next_block(&mut self, out: &mut [u8; BLOCK_BYTES]) {
        chacha20_block(&self.state(self.counter), out);
        self.counter = self.counter.wrapping_add(1);
        self.since_fold += 1;
    }
}

impl Default for Rng {
    fn default() -> Self {
        Self::new()
    }
}

/// One ChaCha20 block (20 rounds) of the state `init`. `out` is 64 bytes
/// of keystream.
fn chacha20_block(init: &[u32; 16], out: &mut [u8; BLOCK_BYTES]) {
    let mut st = *init;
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

#[cfg(test)]
mod tests {
    use super::*;

    fn pool(stir: &Stir) -> [u32; STIR_WORDS] {
        core::array::from_fn(|i| stir.words[i].load(Ordering::Relaxed))
    }

    /// The block function is ChaCha20: RFC 8439, 2.3.2 (key 00..1f, block
    /// count 1, nonce 00 00 00 09 00 00 00 4a 00 00 00 00).
    #[test]
    fn chacha20_rfc8439_block() {
        let mut state = [0u32; 16];
        state[..4].copy_from_slice(&[0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574]);
        for (i, w) in state[4..12].iter_mut().enumerate() {
            let b = i as u8 * 4;
            *w = u32::from_le_bytes([b, b + 1, b + 2, b + 3]);
        }
        state[12..].copy_from_slice(&[1, 0x0900_0000, 0x4a00_0000, 0]);
        let mut out = [0u8; BLOCK_BYTES];
        chacha20_block(&state, &mut out);
        let want: [u32; 16] = [
            0xe4e7_f110, 0x1559_3bd1, 0x1fdd_0f50, 0xc471_20a3, 0xc7f4_d1c7, 0x0368_c033, 0x9aaa_2204, 0x4e6c_d4c3,
            0x4664_82d2, 0x09aa_9f07, 0x05d7_c214, 0xa202_8bd9, 0xd19c_12b5, 0xb94e_16de, 0xe883_d0cb, 0x4e3c_50a2,
        ];
        for (i, w) in want.iter().enumerate() {
            assert_eq!(out[i * 4..i * 4 + 4], w.to_le_bytes(), "word {i}");
        }
    }

    /// A fold for the output's volume, 20 samples into a batch, leaves the
    /// pool and its count: 44 more samples and the timer's fold is due,
    /// with all 64 in the pool. (It used to take the 20 and start the
    /// count again.)
    #[test]
    fn volume_fold_keeps_the_timer_batch() {
        let stir = Stir::new();
        let mut rng = Rng::new();
        rng.fold(Fold::Timer, &stir, &[]);
        for i in 0..20 {
            stir.sample(0x1000 + i);
        }
        assert_eq!(rng.due(&stir), None);
        let before = pool(&stir);
        assert_ne!(before, [0; STIR_WORDS]);

        rng.since_fold = RESEED_INTERVAL;
        assert_eq!(rng.due(&stir), Some(Fold::Volume));
        let key = rng.key;
        rng.fold(Fold::Volume, &stir, &[[7; KEY_WORDS]]);
        assert_ne!(rng.key, key, "a volume fold replaces the key");
        assert_eq!(pool(&stir), before, "and leaves the pool");
        assert_eq!(rng.due(&stir), None);

        for i in 0..43 {
            stir.sample(0x2000 + i);
        }
        assert_eq!(rng.due(&stir), None, "63 samples are not a batch");
        stir.sample(0x3000);
        assert_eq!(rng.due(&stir), Some(Fold::Timer));
        rng.fold(Fold::Timer, &stir, &[]);
        assert_eq!(pool(&stir), [0; STIR_WORDS], "the timer's fold takes the pool");
        assert_eq!(rng.due(&stir), None);
    }

    /// A batch of samples is due before the output's volume, and its fold
    /// answers both.
    #[test]
    fn timer_fold_answers_the_volume_too() {
        let stir = Stir::new();
        let mut rng = Rng::new();
        for i in 0..FOLD_SAMPLES as u32 {
            stir.sample(i);
        }
        rng.since_fold = RESEED_INTERVAL;
        assert_eq!(rng.due(&stir), Some(Fold::Timer));
        rng.fold(Fold::Timer, &stir, &[]);
        assert_eq!(rng.due(&stir), None);
    }

    /// The output's volume makes a fold due, counted in blocks from the
    /// last fold.
    #[test]
    fn volume_counts_blocks_since_the_fold() {
        let stir = Stir::new();
        let mut rng = Rng::new();
        let mut out = [0u8; BLOCK_BYTES];
        rng.since_fold = RESEED_INTERVAL - 1;
        assert_eq!(rng.due(&stir), None);
        rng.next_block(&mut out);
        assert_eq!(rng.due(&stir), Some(Fold::Volume));
        rng.fold(Fold::Volume, &stir, &[]);
        assert_eq!(rng.since_fold, 0);
    }

    /// Every word of the pool reaches the key: one sample that differs, in
    /// any of the 16 words, gives another key. (Words 8 to 15 used to be
    /// dropped.)
    #[test]
    fn every_pool_word_reaches_the_key() {
        let key_after = |odd: usize| {
            let stir = Stir::new();
            let mut rng = Rng::new();
            for i in 0..STIR_WORDS {
                stir.sample(if i == odd { 0xdead_beef } else { 1 });
            }
            rng.fold(Fold::Timer, &stir, &[]);
            rng.key
        };
        let plain = key_after(STIR_WORDS);
        for odd in 0..STIR_WORDS {
            assert_ne!(key_after(odd), plain, "word {odd}");
        }
    }

    /// A fold changes the keystream that follows, no block repeats, and the
    /// same inputs give the same stream.
    #[test]
    fn keystream_follows_the_key() {
        let stream = |input: u32| {
            let stir = Stir::new();
            let mut rng = Rng::new();
            rng.fold(Fold::Timer, &stir, &[[input; KEY_WORDS]]);
            let (mut a, mut b) = ([0u8; BLOCK_BYTES], [0u8; BLOCK_BYTES]);
            rng.next_block(&mut a);
            rng.next_block(&mut b);
            (a, b)
        };
        let (a, b) = stream(1);
        assert_ne!(a, b);
        assert_eq!(stream(1), (a, b));
        assert_ne!(stream(2).0, a);
    }
}
