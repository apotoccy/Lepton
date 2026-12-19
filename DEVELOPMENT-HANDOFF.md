# Lepton Development Handoff

This document is the working handoff for another agent continuing the
modern-platform upgrade. Keep it current after every development session.

## Current state

- Branch: `main`
- Last tag: `v0.5.0` at `e17d79d`
- Latest completed session: **56 — 4K context**
- In progress: **57 — Stage 1 benchmark (hardware results pending)**
- Latest commit at handoff: `5cb8fd8`
- `main` is ahead of `origin/main`; run `git status` for the current delta.

The S9 BIOS32 path is frozen as the legacy target. Modern development targets
the Ryzen/x86-64 UEFI native path. Raw-partition loading and Q4_K_M K-quant
support are in place; Qwen2.5-Coder-1.5B Q4_K_M is the quick test model.

## Modern-platform goal

Load and run an 8B-class GGUF model (Llama 3.1 8B Q4_K_M, about 5 GB) on
x86-64 native Lepton, then measure whether bare-metal execution can outperform
or complement a tuned Linux + llama.cpp stack.

See [MODERN-PLATFORM-RECOMMENDATION.md](MODERN-PLATFORM-RECOMMENDATION.md) for
the full strategy and [QWEN-CORRECTNESS.md](QWEN-CORRECTNESS.md) for the Qwen
correctness investigation.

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
- Current UEFI model path: raw `LPRAWMOD` partition first, then ESP fallback.
  Qwen2.5-Coder-1.5B Q4_K_M (~941 MB) loads and returns a `fwdpos` token.
  Llama 3.1 8B Q4_K_M is present and complete, but its full 4.9 GB load was
  not completed under slow QEMU; test it on the Ryzen.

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
heap:  512 MB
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

- Added a 4 KiB `LPRAWMOD` header: magic, model size, data offset, version.
- Scanned UEFI Block I/O handles for the header and read the model in 64 MB
  chunks.
- Added `tools/make_raw_model.py`, `raw-model-disk`, and `run-raw-model`.
- Kept the ESP path as fallback.
- Verified with SmolLM2 from a raw partition (the ESP contained no model).
- **Not yet verified with a real >4 GB GGUF**, or with a 5 GB Llama model.
- Commit: `8bae7d3`.

### Session 55 — Q4_K_M and Qwen2 support

- Unlocked Q4_K/Q5_K/Q6_K and Q5_0/Q5_1 quantized tensor types.
- Added Qwen2 architecture and QKV attention biases.
- Raised the UEFI workspace heap to 512 MB and made the config budget
  platform-aware.
- Qwen2.5-Coder-1.5B Q4_K_M config reports `supported`; `fwdpos 0 1` returns
  token 64073 (`bbe`).
- K-quant fixtures still pass: Q4_K sum=928/dot=-20.5, Q5_K sum=128/dot=-3,
  Q6_K sum=-3968/dot=93.
- Llama 3.1 8B config path is supported, but full 4.9 GB loading and inference
  remain to be measured on the Ryzen.
- Commit: `36ada9a`.

### Session 56 — 4K context

- Raised the context cap from 256 to 4096 positions.
- Split workspace and KV budgets: UEFI uses a 512 MB workspace and a 2 GB
  KV region; BIOS32 keeps the combined 60 MB fallback.
- `config_fits` checks KV against the platform KV region capacity.
- Qwen2.5-Coder-1.5B Q4_K_M reports `max_seq = 4096` and
  `inference = supported`; `fwdpos 0 1` still returns token 64073.
- The 2 GB KV region fits Qwen and Llama 8B at 4K, but not Llama 8B at 8K.
- Qwen `ask`/chat at 4K and full Llama 8B QA were not completed under QEMU.
- Commit: `b87a145`.

### Correctness fix — Qwen RoPE base

- `build_rope_freqs` now computes `ln(base)` instead of choosing only
  `ln(10000)` or `ln(100000)`.
- This fixes Qwen `rope_base=1000000`; Llama 3.1 uses 500000 and also benefits.
- Qwen2.5-Coder-0.5B Q4_K_M:
  - `fwdpos 0 1` -> token 1820 (`Path`);
  - QEMU `ask` -> prefill 312.83 s, answer 82.23 s;
  - output: `I'm sorry, but I'm not` (coherent, not arithmetic).
- The earlier Qwen 1.5B `bbe` result was produced before this fix and is
  invalid for quality; retest it.
- Commit: `5cb8fd8`.

### Correctness fix — Qwen2 NeoX RoPE

- Qwen2/Qwen2.5 use half-split (NeoX) rotary embeddings; Llama uses the
  interleaved path.
- Qwen2.5-Coder-0.5B Q4_K_M:
  - `fwdpos 0 1` -> token 1820 (`Path`);
  - `ask "what is 2+2?" 8` -> `2+2 equals 4.`;
  - QEMU prefill 324.70 s, answer 83.22 s.
- Qwen 1.5B still needs a retest after this fix; its earlier `bbe` output was
  generated with the wrong RoPE convention.
- Commit: `1322845`.

### Qwen correctness verification

- Q4_K, Q6_K, token embedding, first-layer and layer-1 outputs, layer-27 final
  hidden state, and two-token prefill were verified against Python.
- Qwen 0.5B `ask` now returns `2+2 equals 4.`
- Qwen 1.5B `ask` still repeats `bbe`; the remaining suspect is the 37-token
  prompt/multi-token attention/output/generation path.
- Full record: [QWEN-CORRECTNESS.md](QWEN-CORRECTNESS.md).

### Session 57 — Stage 1 benchmark (in progress)

- Added `STAGE1-BENCHMARK.md` with Qwen/Llama measurement tables and commands.
- Added raw-model loading progress (one dot per 64 MB).
- Qwen and Llama hardware results are still pending.
- Compare with Linux + llama.cpp on the same machine and decide Stage 2
  (AVX2 + SMP + 8K + 14B/15 GB).

## Raw model format and test disk

```text
offset 0      raw_model_header (4 KiB, magic "LPRAWMOD")
offset 4096   GGUF bytes
```

The GPT test disk has a 100 MB ESP and a raw model partition. Build with:

```bash
make raw-model-disk
make run-raw-model
```

For a real 5 GB model:

```bash
make raw-model-disk RAW_MODEL=/path/to/llama-3.1-8b-q4_k_m.gguf
make run-raw-model RAW_MEMORY=12288
```

`RAW_MEMORY` must cover model + 512 MB heap + 2 GB KV + firmware overhead.
`run-raw-model` boots the existing disk without rebuilding it. Re-run
`raw-model-disk RAW_MODEL=...` to switch models.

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
make raw-model-disk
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

- Raw-partition loading is implemented. The complete Llama 3.1 8B file is
  ~4.92 GB; full load has not completed under QEMU, so verify it on Ryzen.
- FAT32 still cannot hold a >4 GB GGUF file; use the raw partition.
- Q4_K_M works; Qwen2 is the quick verified test path.
- Qwen 0.5B now answers `2+2 equals 4.` after the NeoX RoPE fix. Qwen 1.5B
  single-token forward, layer 0/1, layer 27, and two-token prefill match Python,
  but `ask` still repeats `bbe`. See [QWEN-CORRECTNESS.md](QWEN-CORRECTNESS.md).
  Hardware measurements for Llama 8B and benchmark numbers are pending.
- Current verified test models are SmolLM2 Q4_0, SmolLM2 Q4_K_M, and
  Qwen2.5-Coder-0.5B Q4_K_M after the RoPE fix. Qwen 1.5B and Llama 3.1 8B
  need retesting at 4K after the fix; Llama remains the real 8B target.
- `make raw-model-disk` creates a ~190 MB test image with SmolLM2 by default;
  use `RAW_MODEL=` for Qwen or Llama.
- Mixed K-quant models (Q4_K_M etc.) are still refused.
- Context cap is 4096 positions; Llama 8B at 8K needs a larger KV region.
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
