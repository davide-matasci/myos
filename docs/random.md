# Random numbers

Everything random on the system comes from one generator in the kernel
(`kernel/src/rng.rs`, its key and pool in the `rngpool` crate,
`kernel/rngpool`, which `cargo test -p rngpool` tests on the host): `/dev/urandom` and `/dev/random` (the same bytes,
neither blocks), the `getrandom` call behind libc's `getentropy` and
`arc4random`, the Linux layer's `getrandom`, and what a module asks for
(`KernelApi::rng_fill`). dropbear's host key and every TLS session draw
from it (`docs/ssh.md`, `docs/https.md`).

## The generator

The output is a ChaCha20 keystream: a 256-bit key, a block counter that
never repeats under one key. Entropy enters by a **fold**: up to 256 bits
are XORed into the key, and the key is then replaced by a block of its own
keystream. Every input reaches the whole key, no later input can cancel an
earlier one, and the key before a fold cannot be computed from the one
after it.

## Sources

No source is trusted alone: each is folded on top of the others.

| Source | `/proc/rng` | What | Where |
|--------|-------------|------|-------|
| the boot counters | `counters` | the cycle counter, the tick count, the RTC's seconds, an address, the CPU's number | every arch |
| the timer | `timer` | the cycle counter's low bits at each timer tick, on every CPU | every arch |
| the device tree's seed | `dt-seed` | `rng-seed` and `kaslr-seed` of `/chosen`, when the firmware or the boot loader left one that is not all zero | aarch64, riscv64 |
| the CPU's generator | `rdseed`, `rdrand` | RDSEED where CPUID has it, RDRAND without it or when RDSEED has nothing to give; 256 bits per fold | x86_64 |
| | `rndrrs`, `rndr` | RNDRRS, RNDR when it has nothing to give (FEAT_RNG); 256 bits per fold | aarch64 |

The counters are a few bits each on a machine that boots the same way
every time, and a local user sees values close to most of them: they are
an input, never the seed. A CPU generator that fails a read (ten tries on
x86_64, four on aarch64) or answers all ones or zero (x86_64) gives
nothing to that fold. `/proc/rng` names an instruction once a word of
its own was folded into the key: a CPU whose RDSEED never answered shows
`rdrand` alone.

## When the key changes

- **At boot** (`rng::init`): the device tree's seed, then the timer
  samples since the interrupts came on, and the counters and the CPU's
  generator twice over.
- **On a time basis**: the timer's samples collect in a pool outside the
  generator's lock, and the first read that finds 64 samples there folds
  the pool, the counters and fresh words of the CPU's generator into the
  key. A sample's bits and its count enter the pool in one atomic step,
  and a fold takes both in one: the 64 are samples that are in the pool,
  none still on its way from a timer interrupt, and none is lost when two
  CPUs tick at once.
  A busy CPU ticks 100 times a second, so that is under a second
  there; an idle machine's CPUs tick about once a second each
  (`docs/scheduler.md`, "Tickless idle"), so up to a minute. Samples are
  folded 64 at a time and not as they come, so that whoever learned a key
  cannot follow it by guessing one sample's few bits at each fold.
- **By volume**: after 2^20 blocks (64 MiB) of output without a fold, the
  counters and the CPU's generator are folded in. The timer's pool and
  its count are left as they are: the samples there still reach the key
  64 at a time, however much is read.

`/proc/rng` shows what reached the key and how often:

```
sources counters timer rdseed
folds 12
```

The console says the same once at boot (`[ INFO ] rng: counters timer
rdseed`).

## Limits

- **QEMU's aarch64 and riscv64 boots have no source made for the boot.**
  Their CPUs have no generator the kernel can use (`cortex-a72` has no
  RNDR; RISC-V's `seed` CSR needs M-mode's permission, which nothing tells
  the kernel), and their device tree is a dump the launcher packs into the
  image (`docs/platform.md`): its `rng-seed` is fresh for each image, and
  the same at every boot of one disk. `virtio-rng` would give them the
  host's entropy: issue #880.
- A Raspberry Pi has the seed its firmware or U-Boot leaves in the tree,
  if any; its own generator (`bcm2835-rng`) has no driver (issue #880).
- The timer's samples carry little each where the counter is coarse (a
  Raspberry Pi 3's runs at 19.2 MHz). Device interrupts are not sampled.
- `/dev/random` never blocks, and nothing estimates the entropy folded so
  far.
