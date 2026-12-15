//! The state of the kernel's random number generator, without its sources
//! (`kernel/src/rng.rs` has those; `docs/random.md`): the ChaCha20 key and
//! its keystream, the fold that takes entropy into the key, the stir pool
//! the timer's samples collect in, and the rule for when a fold is due.
//! `no_std` and apart from the kernel so that the host tests it
//! (`cargo test -p rngpool`).
#![no_std]

use core::sync::atomic::{AtomicU64, Ordering};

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
///
/// A word holds 32 bits of accumulated samples in its low half and, in its
/// high half, how many samples are in them. A sample changes both in one
/// atomic step, and a fold takes both in one: the pool's count is of
/// samples whose bits are in the pool, never of one still on its way, and
/// a sample is in the batch a fold takes, counted there, or in the next
/// one, counted there.
pub struct Stir {
    words: [AtomicU64; STIR_WORDS],
    /// Samples begun since boot: the word the next one goes to (also an
    /// entropy input). Not the pool's count: a sample is begun before its
    /// bits are in a word.
    begun: AtomicU64,
}

impl Stir {
    pub const fn new() -> Self {
        Self { words: [const { AtomicU64::new(0) }; STIR_WORDS], begun: AtomicU64::new(0) }
    }

    /// Take one sample. IRQ context: no lock, a compare-and-swap that
    /// another CPU's sample or a fold on the same word sends round again.
    pub fn sample(&self, w: u32) {
        let (word, w) = self.begin(w);
        let mut seen = word.load(Ordering::Relaxed);
        while let Err(now) = Self::publish(word, seen, w) {
            seen = now;
        }
    }

    /// A sample's first step: its word, and its bits with its number
    /// among the samples in them. Nothing of it is in the pool yet.
    fn begin(&self, w: u32) -> (&AtomicU64, u32) {
        let n = self.begun.fetch_add(1, Ordering::Relaxed);
        (&self.words[n as usize % STIR_WORDS], w ^ n as u32)
    }

    /// A sample's second step, one try: `word`, last seen as `seen`, takes
    /// the sample and counts it, or has changed meanwhile and is returned
    /// as it is now. Rotate/accumulate, so every sample changes its word.
    fn publish(word: &AtomicU64, seen: u64, w: u32) -> Result<(), u64> {
        let count = ((seen >> 32) as u32).saturating_add(1);
        let bits = (seen as u32).rotate_left(7).wrapping_add(w);
        let next = u64::from(count) << 32 | u64::from(bits);
        word.compare_exchange(seen, next, Ordering::Relaxed, Ordering::Relaxed).map(|_| ())
    }

    /// Samples in the pool: each one's bits are in its word. One that
    /// lands while the words are read may be missed, none is counted
    /// before it is there.
    pub fn pending(&self) -> u64 {
        self.words.iter().map(|word| word.load(Ordering::Relaxed) >> 32).sum()
    }

    /// Take the pool: every word's bits and, in the same step, its count.
    /// Returns the words and how many samples were in them.
    fn take(&self) -> ([u32; STIR_WORDS], u64) {
        let mut pool = [0u32; STIR_WORDS];
        let mut samples = 0;
        for (w, word) in pool.iter_mut().zip(&self.words) {
            let taken = word.swap(0, Ordering::Relaxed);
            *w = taken as u32;
            samples += taken >> 32;
        }
        (pool, samples)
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
    /// [`FOLD_SAMPLES`] timer samples in the stir pool: the fold takes it.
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
}

impl Rng {
    pub const fn new() -> Self {
        Self { key: [0; KEY_WORDS], counter: 0, nonce: 0, since_fold: 0 }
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
        if stir.pending() >= FOLD_SAMPLES {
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
            let (pool, _) = stir.take();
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

    extern crate std;

    fn pool(stir: &Stir) -> [u64; STIR_WORDS] {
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
        assert_eq!(stir.pending(), 20);
        assert_eq!(rng.due(&stir), None);
        let before = pool(&stir);
        assert_ne!(before, [0; STIR_WORDS]);

        rng.since_fold = RESEED_INTERVAL;
        assert_eq!(rng.due(&stir), Some(Fold::Volume));
        let key = rng.key;
        rng.fold(Fold::Volume, &stir, &[[7; KEY_WORDS]]);
        assert_ne!(rng.key, key, "a volume fold replaces the key");
        assert_eq!(pool(&stir), before, "and leaves the pool");
        assert_eq!(stir.pending(), 20, "with its count");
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

    /// A sample counts toward the batch once its bits are in the pool,
    /// not before. The 64th producer stops between its two steps: 63
    /// samples are there, no fold is due, and a reader that looks now
    /// takes nothing. Its second step makes the batch, and the fold that
    /// follows takes all 64: the key is the one 64 undisturbed samples
    /// give. (The count used to go up in the first step: the reader
    /// folded 63 samples as a batch, and the 64th went to the next.)
    #[test]
    fn a_sample_counts_once_it_is_in_the_pool() {
        let stir = Stir::new();
        let mut rng = Rng::new();
        for i in 0..FOLD_SAMPLES as u32 - 1 {
            stir.sample(0x1000 + i);
        }
        let (word, w) = stir.begin(0x1000 + FOLD_SAMPLES as u32 - 1);
        let seen = word.load(Ordering::Relaxed);
        assert_eq!(stir.pending(), FOLD_SAMPLES - 1);
        assert_eq!(rng.due(&stir), None, "the 64th is begun, not there");

        assert_eq!(Stir::publish(word, seen, w), Ok(()));
        assert_eq!(stir.pending(), FOLD_SAMPLES);
        assert_eq!(rng.due(&stir), Some(Fold::Timer));
        rng.fold(Fold::Timer, &stir, &[]);
        assert_eq!(stir.pending(), 0);

        let plain = Stir::new();
        let mut want = Rng::new();
        for i in 0..FOLD_SAMPLES as u32 {
            plain.sample(0x1000 + i);
        }
        want.fold(Fold::Timer, &plain, &[]);
        assert_eq!(rng.key, want.key, "the fold took the 64th sample too");
    }

    /// A fold that cuts in between a sample's two steps leaves it whole
    /// for the next batch. The 65th producer has read its word when a
    /// fold takes the pool: its try fails on the word it no longer knows,
    /// and its next one puts the sample, with its count, into the empty
    /// word. Nothing of it was in the batch the fold took.
    #[test]
    fn a_sample_a_fold_cuts_off_is_in_the_next_batch() {
        let stir = Stir::new();
        let mut rng = Rng::new();
        for i in 0..FOLD_SAMPLES as u32 {
            stir.sample(0x1000 + i);
        }
        let (word, w) = stir.begin(0x2000);
        let seen = word.load(Ordering::Relaxed);
        assert_ne!(seen, 0);

        assert_eq!(rng.due(&stir), Some(Fold::Timer));
        let (_, taken) = stir.take();
        assert_eq!(taken, FOLD_SAMPLES, "the fold's batch is the 64 that were there");

        assert_eq!(Stir::publish(word, seen, w), Err(0), "the word was taken meanwhile");
        assert_eq!(stir.pending(), 0);
        assert_eq!(Stir::publish(word, 0, w), Ok(()));
        assert_eq!(stir.pending(), 1);
        assert_eq!(word.load(Ordering::Relaxed), 1 << 32 | u64::from(w));
        rng.fold(Fold::Volume, &stir, &[]);
        assert_eq!(rng.due(&stir), None);
    }

    /// Two producers on one word: the one that stores second sees the
    /// word changed and goes round again, so both samples are in the word
    /// and both are counted. (One of the two used to be lost, and still
    /// counted.)
    #[test]
    fn two_samples_on_one_word_both_count() {
        let stir = Stir::new();
        let word = &stir.words[0];
        let seen = word.load(Ordering::Relaxed);
        assert_eq!(Stir::publish(word, seen, 0xaaaa), Ok(()));
        let now = Stir::publish(word, seen, 0x5555).unwrap_err();
        assert_eq!(now, 1 << 32 | 0xaaaa);
        assert_eq!(Stir::publish(word, now, 0x5555), Ok(()));
        assert_eq!(word.load(Ordering::Relaxed), 2 << 32 | u64::from(0xaaaa_u32.rotate_left(7) + 0x5555));
        assert_eq!(stir.pending(), 2);
    }

    /// The same with real threads: four producers and a reader that takes
    /// the pool whenever a batch is due. Every sample is counted once, in
    /// a batch or in what is left, and every batch the reader took had
    /// its 64 samples in it.
    #[test]
    fn concurrent_samples_are_each_counted_once() {
        const PRODUCERS: u64 = 4;
        const EACH: u64 = 200_000;
        let stir = Stir::new();
        let taken = std::thread::scope(|s| {
            let producers: std::vec::Vec<_> = (0..PRODUCERS)
                .map(|p| {
                    let stir = &stir;
                    s.spawn(move || {
                        for i in 0..EACH {
                            stir.sample((p << 24 | i) as u32);
                        }
                    })
                })
                .collect();
            let mut taken = 0;
            while producers.iter().any(|p| !p.is_finished()) {
                if stir.pending() >= FOLD_SAMPLES {
                    let (_, samples) = stir.take();
                    assert!(samples >= FOLD_SAMPLES, "a batch of {samples}");
                    taken += samples;
                }
            }
            taken
        });
        assert_eq!(taken + stir.pending(), PRODUCERS * EACH);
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
