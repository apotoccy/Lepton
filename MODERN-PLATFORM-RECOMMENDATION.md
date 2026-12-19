# Lepton: Modern Platform and Large-Model Recommendation

## Recommendation

Make **x86-64 native** the primary platform, freeze the S9 as the legacy/low-resource target, and attack the two real bottlenecks in this order:

1. **64-bit memory and model loading**
2. **quantization and model architecture support**
3. **AVX2/AVX-512 and multi-core execution**
4. **benchmark against Linux + llama.cpp before claiming bare-metal wins**

Do not start with the GUI or with GPU drivers. Neither is the bottleneck yet.

---

## The hardware target

For 10–15 GB of weights, plan around:

| Resource | Recommendation |
|---|---|
| RAM | **32 GB** preferred; 16 GB is tight |
| CPU | modern Ryzen with AVX2; Zen 4/5 gives AVX-512 |
| Storage | NVMe for the GGUF and page cache |
| Context | start with 4K, then 8K |
| Cores | use all physical cores; later SMT |

A 15 GB model plus KV cache plus runtime will not fit comfortably in 16 GB.

Start smaller:

1. **Llama 3.1 8B Q4_K_M** (~5 GB) — first realistic target.
2. **14B Q4_K_M** (~8–9 GB).
3. **10–15 GB models** — only after the 8B path is fast and correct.

---

## What must change in Lepton

### 1. Remove the 4 GB / low-memory architecture

Current native UEFI mode deliberately places the model and heap below 4 GB because the shared core still has 32-bit assumptions:

```text
lp_plat_module_start() -> u32
heap_addr: u32
low 160 MB model/heap region
```

That must be replaced with:

- 64-bit pointers and physical addresses throughout;
- `u64` or pointer-based model addresses;
- page allocator, not a low fixed region;
- 2 MB huge pages for model and KV cache;
- no hard 60 MB workspace ceiling for modern hardware.

This is foundational. A 15 GB model cannot be loaded until it is done.

### 2. Model loading

Use UEFI `SimpleFileSystem` to load the model before `ExitBootServices` for the first version:

```text
UEFI FS → allocate 15 GB pages → read GGUF → ExitBootServices → native kernel
```

Later, add NVMe and read the model directly after exit.

Also add:

- a model catalog;
- model size/config validation;
- unload/reload without rebooting;
- memory reservation for KV cache.

### 3. Quantization

The current kernel refuses mixed K-quant models. That must be fixed for large models, because most 8B–32B GGUFs use:

- Q4_K_M
- Q5_K_M
- Q6_K
- Q8_0

Q4_K_M is the first target. A 10–15 GB model will very likely be Q4_K_M/Q5_K_M/Q6_K, not Q4_0.

### 4. Model architectures

The current forward pass is specialized to a Llama-style model. Large modern models also need:

- Llama 3.x;
- Qwen2.5/Qwen3;
- Mistral;
- GQA;
- RoPE base variants;
- SwiGLU/GeGLU;
- attention bias in Qwen;
- larger vocabularies;
- 4K/8K context.

Start with **Llama 3.1 8B Q4_K_M**. It is the cleanest first large-model target.

### 5. AVX2/AVX-512

Current SIMD is 128-bit SSE2. For Ryzen:

- add AVX2 kernels;
- add FMA;
- optionally AVX-512 on Zen 4/5;
- add 256-bit/512-bit Lepton vector types or write the hot kernels in C intrinsics;
- use runtime CPU feature detection.

The language currently has `v4f32`; large-model matvec needs `v8f32`/`v16f32` or C AVX2 kernels.

### 6. Multi-core execution

Single-core inference will be the next bottleneck after SIMD.

Needed:

- SMP startup;
- local APIC/IOAPIC;
- per-core stacks;
- worker threads;
- barriers;
- partition matrix rows across cores;
- CPU affinity;
- cache-aware blocking.

The kernel will need a cooperative or preemptive worker pool. The hard part is not the math; it is starting and synchronizing APs reliably.

### 7. Context and KV cache

The 256-position cap must go for useful large-model work.

Start with:

- 4K context;
- 8K context;
- quantized KV cache if memory is tight;
- efficient attention/prefill.

For 8B-class GQA models, 8K KV is roughly around 1 GB depending on architecture and KV precision. Reserve it explicitly.

---

## What “bare-metal advantage” really means

Be careful with the hypothesis.

### CPU-only inference

On CPU, the main costs are:

- SIMD throughput;
- memory bandwidth;
- cache locality;
- thread scheduling;
- quantization kernels.

A tuned Linux + llama.cpp can do all of these very well. Bare-metal may gain:

- no syscall overhead;
- direct huge pages;
- no page faults during inference;
- better affinity/cache control;
- deterministic latency;
- simpler memory layout.

That is likely a **small-to-moderate percentage**, not a 2–5× win. The benefit must be measured, not assumed.

### GPU

“Full hardware power” for modern AI really means GPU or accelerator.

Bare-metal GPU support is a separate, very large project:

- PCIe enumeration;
- GPU firmware and command submission;
- VRAM management;
- driver protocol;
- no standard CUDA/ROCm in a bare-metal OS.

Do not make GPU bare-metal the first goal. First build the CPU path and compare it to Linux + llama.cpp on the same machine.

If the goal is maximum practical inference speed, the likely answer will be:

- **Lepton bare-metal** for control, determinism, small devices, research;
- **Linux/standard OS + GPU stack** for maximum large-model throughput.

That is still a valid and interesting result.

---

## Recommended staged plan

### Phase 1 — 64-bit foundation

- remove all `u32` pointer/address assumptions;
- page allocator and >4 GB memory;
- load a >4 GB GGUF via UEFI;
- keep native ExitBootServices mode;
- verify `fwdpos` and `ask` with a large low-memory model.

### Phase 2 — First large model

- fix Q4_K_M;
- add Llama 3.1 8B support;
- 4K context;
- load from ESP/NVMe;
- single-thread benchmark.

### Phase 3 — AVX2 and threads

- AVX2/FMA Q4_K/Q6_K kernels;
- worker pool;
- row-parallel matvec;
- measure scaling from 1 to 8/16 cores.

### Phase 4 — Rebuild memory around large models

- 8K context;
- KV cache reservation;
- quantized KV if needed;
- 14B/15 GB model;
- model unload/reload.

### Phase 5 — Benchmark honestly

Compare on the same hardware and model:

| Metric | Lepton native | Linux + llama.cpp |
|---|---|---|
| Prompt prefill | | |
| Tokens/s | | |
| Memory used | | |
| CPU utilization | | |
| Load time | | |
| Context 8K | | |

If Lepton is not close, fix kernels and threading before expanding the OS.

### Phase 6 — GPU research

Only after CPU is competitive. Treat GPU as a separate architecture project, not part of the current Lepton kernel.

---

## What not to do

- Do not try to fit 15 GB into the existing low-memory UEFI region.
- Do not keep the 256-context cap for large models.
- Do not add a GUI before model loading and memory are solved.
- Do not port the S9 BIOS kernel into the large-model path.
- Do not start with GPU drivers.
- Do not claim bare-metal saves significant CPU time without a same-machine baseline.
- Do not generalize the model compiler before getting Llama 3.1 8B running well.

---

## Final recommendation

The realistic path is:

```text
S9 BIOS32            = legacy / fast tiny test
Ryzen UEFI64 native  = primary platform

Phase 1: 64-bit addresses + page allocator + >4GB model loading
Phase 2: Q4_K_M + Llama 3.1 8B + 4K context
Phase 3: AVX2/AVX-512 + multi-core worker pool
Phase 4: 14B / 15GB model + 8K context
Phase 5: benchmark against llama.cpp on Linux
```

The scientific question is not “does bare-metal work?” It already does. The question is:

> **Does Lepton’s bare-metal execution beat a tuned Linux + llama.cpp stack on the same CPU, or at least provide better latency/control/determinism at comparable throughput?**

Answer that with measurements before committing to a GPU or a much larger OS project.
