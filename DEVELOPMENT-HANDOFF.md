# Lepton Development Handoff

This document is the working handoff for another agent continuing the
modern-platform upgrade. Keep it current after every development session.

## Current state

- Branch: `main`
- Last tag: `v0.5.0` at `e17d79d`
- Latest completed session: **53 — separate UEFI model/heap/KV page regions**
- Latest commit at handoff: `02489d8`
- `main` is ahead of `origin/main` by three commits at the time of writing.

The S9 BIOS32 path is frozen as the legacy target. Modern development targets
the Ryzen/x86-64 UEFI native path.

## Modern-platform goal

Load and run an 8B-class GGUF model (Llama 3.1 8B Q4_K_M, about 5 GB) on
x86-64 native Lepton, then measure whether bare-metal execution can outperform
or complement a tuned Linux + llama.cpp stack.

See [MODERN-PLATFORM-RECOMMENDATION.md](MODERN-PLATFORM-RECOMMENDATION.md) for
the full strategy.

## Current architecture

- Shared Lepton kernel core in `kernel/src/kernel.lp`.
- Runtime/inference helpers in `kernel/src/runtime.c`.
- Platform contract in `kernel/platform.h`.
- BIOS32 platform in `kernel/arch/bios32/`.
- UEFI64 platform in `kernel/arch/uefi64/`.
- UEFI application entry, GOP console, model loading and input in
  `kernel/arch/uefi64/shell.c`.
- Native UEFI mode: model load, `ExitBootServices`, exception IDT, PIC/PIT
  100 Hz timer, serial input, TSC/native timer, PS/2 polling.
- Current UEFI model path: SmolLM2 Q4_0 from the ESP (despite the larger
  region support now being in place).

The platform address ABI is 64-bit:

```text
lp_plat_module_start/size/end -> u64
lp_plat_memory_end             -> u64
lp_plat_heap_start/size        -> u64
lp_plat_kv_start/size          -> u64
lp_alloc_init(ptr, u64)
```

The UEFI model loader now allocates three page-backed regions:

```text
model: file size, up to 15 GB, allocated with AllocateAnyPages
heap:  256 MB
KV:    2 GB
```

The low 160 MB pool has been removed. The memory regions can be placed above
4 GB when low memory is insufficient. The 2 GB KV region only covers the
current 4K target, not 8K.

The kernel boot heap uses the platform heap region when present. BIOS32 still
uses the boot-derived heap fallback.

## Session log

### Session 52 — 64-bit address ABI

- Widened module, memory, and heap APIs to 64-bit.
- Removed 64-bit pointer-truncation warnings from the shared core.
- Commit: `7a3e32c`.

### Session 53 — separate model/heap/KV regions

- Replaced the low UEFI pool with page-backed model, 256 MB workspace, and
  2 GB KV regions.
- Added platform heap/KV hooks.
- Model file limit raised to 15 GB.
- Verified native `fwdpos`, native `ask`, Boot Services `fwdpos`, BIOS
  `fwdpos`, and the hybrid UEFI boot.
- Commit: `02489d8`.

### Session 54 — raw-partition model loader

Next session. Goal: bypass FAT32's 4 GB file limit with a raw model partition
read through UEFI Block I/O.

## Stage 1 remaining sessions

### Session 54 — raw-partition model loader

- Define a raw model header (magic, model size, data offset).
- Locate a raw partition through UEFI Block I/O.
- Read a >4 GB GGUF without FAT32.
- Keep the ESP path for small models.
- Add a build target for a raw-model test disk.
- Verify with the current small model and, when available, a 5 GB model.

### Session 55 — Q4_K_M and Llama 3.1 8B

- Fix mixed K-quant support: Q4_K_M first, then Q5_K/Q6_K.
- Add Llama 3.1 8B architecture/config/layout support.
- Load and run `fwdpos` and a short greedy completion.

### Session 56 — 4K context and 8B QA

- Replace the 256-position context cap.
- Allocate KV for 4K context.
- Test `ask`/short chat on 8B.
- Record memory use and timing.

### Session 57 — Stage 1 benchmark/decision gate

- Measure load time, RAM, prefill, and tokens/s.
- Compare with Linux + llama.cpp on the same machine.
- Record failures and decide Stage 2 (AVX2 + SMP + 8K + 14B/15 GB).

## Explicit non-goals for Stage 1

- AVX2/AVX-512 optimization.
- SMP/multi-core inference.
- 8K context.
- GPU support.
- Tandy Deskmate UI.
- S9 graphics.
- General process/user-mode application runtime.

Do not start these before the 8B path is working.

## Build and verification commands

```bash
make test
make test-sse
make all
make kernel32
make kernel64-check
make uefi64-kernel
make uefi64-native
make build/uefi64/kernel-disk.img
make build/uefi64/native-disk.img
make iso-hybrid
make iso-s9
```

Native QEMU test with serial input:

```bash
(sleep 25; printf 'fwdpos 0 1\n'; sleep 12) | \
  timeout 45 qemu-system-x86_64 -bios /usr/share/ovmf/OVMF.fd \
  -drive format=raw,file=build/uefi64/native-disk.img \
  -serial stdio -display none -no-reboot -m 8192
```

Use enough RAM for the model plus the 2 GB KV region; the current tests used
`-m 8192`.

BIOS regression:

```bash
(sleep 5; printf 'fwdpos 0 1\n'; sleep 8) | \
  timeout 18 qemu-system-i386 -kernel build/kernel/kernel.elf \
  -initrd models/tinystories.gguf -serial stdio -display none -no-reboot -m 128
```

Expected:

```text
BIOS fwdpos -> 9038
UEFI fwdpos -> 28
```

## Current known limitations

- Raw-partition model loading is the next missing piece; the ESP/FAT32 path
  cannot hold a >4 GB GGUF file.
- Current model is SmolLM2-135M Q4_0, not a large model.
- Mixed K-quant models (Q4_K_M etc.) are still refused.
- Context is still capped at 256 positions.
- KV region is fixed at 2 GB.
- Native PS/2 input is unreliable; serial input is the supported native test
  path.
- Native uses legacy PIC/PIT; APIC/SMP is not implemented.
- Boot Services remains the UEFI release path; native is optional.
- The hybrid ISO's BIOS USB path is incomplete; S9 uses `iso-s9` or CD.
- No GPU, filesystem browser, or graphical desktop.
- `analysis-external.md` is an untracked external review; do not treat it as
  project documentation.

## Documentation update rule

After every development session:

1. Update `CHANGELOG.md` under `Unreleased`.
2. Update `ROADMAP.md` current status/next focus.
3. Update `PLATFORMS.md` if platform behavior, memory, or boot changed.
4. Update `README.md` if build commands or feature status changed.
5. Update `RELEASE.md` only for release preparation or release-facing changes.
6. Update this handoff:
   - current commit/state;
   - session log;
   - remaining Stage 1 sessions;
   - new limitations;
   - verification results.
7. Run `make test` plus the relevant 32-bit/64-bit build checks.
8. Commit code and docs. Do not move `v0.5.0`.

## Handoff conventions

- Keep BIOS32/S9 behavior working.
- Do not silently remove model-compatibility guards; test them.
- Do not claim a large model works until it is actually loaded and queried.
- Use serial input for native QEMU tests.
- Prefer small, reviewable commits.
- Report exact commands and observed results in the session log.
