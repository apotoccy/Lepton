# Lepton Stage 1 Benchmark Report

Status: **awaiting Ryzen hardware results**

Date: 2026-12-19
Kernel commit at start: `b02d585` (plus this benchmark-support session)

## Goal

Measure whether Stage 1 x86-64 native Lepton can run Qwen2.5-Coder-1.5B and
Llama 3.1 8B Q4_K_M at a useful speed before adding AVX2 and SMP.

## Reference host used during development

```text
CPU:  AMD Ryzen 7 5800HS, 8 cores / 16 threads
RAM:  15 GiB
QEMU: TCG, no KVM
```

## Stage 1 configuration under test

```text
Model region:     file size, up to 15 GB
Workspace heap:   512 MB
KV region:        2 GB
Context cap:      4096 positions
Max context in KV: 4K for Qwen 1.5B and Llama 8B
```

## QEMU baseline already measured

```text
Qwen2.5-Coder-1.5B-Instruct-Q4_K_M
  config:        arch=qwen2, max_seq=4096, inference=supported
  fwdpos 0 1:    64073 ('bbe')
  bench 1:       37680 ms/token
  ask:           not completed under QEMU

SmolLM2-135M-Instruct Q4_0
  native bench 1: 2140 ms/token
  native ask:     59.03 s prefill / 14.94 s answer

Q4_K/Q5_K/Q6_K fixtures
  Q4_K:  sum=928   dot=-20.5
  Q5_K:  sum=128   dot=-3
  Q6_K:  sum=-3968 dot=93
```

QEMU TCG is not representative of native Ryzen throughput.

## Hardware test commands

### Qwen 1.5B Q4_K_M

Build the raw disk:

```bash
cd /home/alex/Lepton
make uefi64-native
make raw-model-disk RAW_MODEL=models/Qwen2.5-Coder-1.5B-Instruct-Q4_K_M.gguf
```

Write `build/uefi64/raw-disk.img` to a USB drive and boot UEFI, or use QEMU:

```bash
make run-raw-model RAW_MEMORY=8192
```

Wait for:

```text
Loading raw model...........
lepton>
```

Run:

```text
config
fwdpos 0 1
bench 1
ask "what is 2+2?" 8
chat
```

In chat, test a coding prompt:

```text
Write a C function that adds two integers.
```

Exit chat with:

```text
/exit
```

### Llama 3.1 8B Q4_K_M

```bash
make raw-model-disk RAW_MODEL=models/Meta-Llama-3.1-8B-Instruct-Q4_K_M.gguf
make run-raw-model RAW_MEMORY=12288
```

The Llama file is about 4.9 GB; a 16 GB machine can hold the model plus the
512 MB heap and 2 GB KV region, but 8K context is not supported by the current
2 GB KV region.

Run the same commands.

## Results to record

Copy these tables into the report after the hardware run.

### Qwen 1.5B Q4_K_M — bare-metal CPU

| Metric | Value |
|---|---:|
| Host CPU / RAM | |
| USB / load path | |
| Model load time | |
| `config` max_seq | |
| `fwdpos 0 1` token | |
| `bench 1` ms/token | |
| `ask` prefill | |
| `ask` answer | |
| `ask` output | |
| `chat` `ctx` | |
| `mem` heap use | |
| USB boot result | |

### Llama 3.1 8B Q4_K_M — bare-metal CPU

| Metric | Value |
|---|---:|
| Host CPU / RAM | |
| USB / load path | |
| Model load time | |
| `config` max_seq | |
| `fwdpos 0 1` token | |
| `bench 1` ms/token | |
| `ask` prefill | |
| `ask` answer | |
| `ask` output | |
| `chat` `ctx` | |
| `mem` heap use | |
| USB boot result | |

### Linux + llama.cpp comparison

Use the same models and 4K context:

| Metric | Lepton native | llama.cpp CPU | llama.cpp CUDA |
|---|---:|---:|---:|
| Qwen bench 1 | | | |
| Qwen ask prefill | | | |
| Qwen ask answer | | | |
| Llama bench 1 | | | |
| Llama ask prefill | | | |
| Llama ask answer | | | |

For the GTX 1050 Ti 4 GB, Qwen 1.5B Q4_K_M should fit; Llama 8B Q4_K_M will
not fit fully in VRAM.

## Stage 1 exit criteria

Stage 1 is complete when:

1. a 5 GB Llama 3.1 8B Q4_K_M model loads on x86-64 native;
2. model addresses above 4 GB work;
3. Q4_K_M works;
4. 4K context works;
5. `ask` gives a coherent answer;
6. S9/TinyStories/SmolLM2 regression still passes;
7. benchmark numbers are recorded before optimization.

## Decision after measurements

- If Qwen/Llama per-token time is acceptable, move to AVX2 + multi-core and
  benchmark again.
- If single-core is too slow, prioritize AVX2 and SMP before 8K or larger
  models.
- Keep GPU work separate: Lepton bare-metal has no NVIDIA/CUDA support today.
  Compare GPU speed through Linux + llama.cpp.

## Pending known issues

- `rms_eps` prints as `0` for Qwen in the config command; expected about
  `1e-6`. Verify this if Qwen answers are poor.
- PS/2 input is unreliable; serial input is the native test path.
- APIC/SMP is not implemented; the timer uses PIC/PIT.
- QEMU model loading is slow; use USB 3 on real hardware.
