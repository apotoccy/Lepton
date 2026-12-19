# Qwen Correctness Investigation

Date: 2026-12-19

This document records the Qwen2/Qwen2.5 correctness fixes and verification
performed during the Stage 1 large-model work.

## Model files used

```text
models/Qwen2.5-Coder-0.5B-Instruct-Q4_K_M.gguf
models/Qwen2.5-Coder-1.5B-Instruct-Q4_K_M.gguf
```

Both models use the Qwen2 architecture metadata and `rope.freq_base = 1000000`.

## Fixes landed

### 1. RoPE base logarithm

Commit `5cb8fd8` — `Fix Qwen RoPE base handling`

`build_rope_freqs` previously chose only between `ln(10000)` and `ln(100000)`.
Qwen uses a 1,000,000 RoPE base, so its frequencies were wrong. The kernel now
computes `ln(base)` with a binary-search logarithm. This also fixes Llama 3.1's
500,000 base.

### 2. Qwen2 NeoX RoPE convention

Commit `1322845` — `Use NeoX RoPE for Qwen2`

Qwen2/Qwen2.5 use half-split (NeoX) rotary embeddings, while the kernel used
interleaved adjacent pairs. The kernel now selects the NeoX path for
`qwen2`; Llama keeps the interleaved path.

### 3. Verification helper

Commit `8c74d49` — `Make the embed debug command use the generic dequantizer`

The `embed` REPL command now uses the generic row dequantizer, allowing
Q4_0/Q8_0/Q4_K/Q5_K/Q6_K token embeddings to be inspected. This was used to
compare the Qwen 1.5B Q6_K token row against Python.

## Verified correct

The following matched independent Python references exactly:

- Qwen 1.5B Q4_K `attn_q` row matvec:
  - kernel `-1.366435`
  - Python `-1.366436`
- Qwen 1.5B Q6_K `ffn_down` row matvec:
  - kernel `0.556749`
  - Python `0.556746`
- Qwen 1.5B Q6_K token embedding row 1:
  - `-0.024082, 0.014820, 0.016672, 0.024082`
- Qwen 1.5B first layer:
  - token embedding;
  - RMSNorm;
  - Q/K/V after projection and bias;
  - attention output;
  - FFN down output.
- Qwen 1.5B layer 1:
  - RMSNorm;
  - Q/K/V;
  - attention output;
  - FFN output.
- Qwen 1.5B layer 27 + final RMSNorm:
  - kernel `-1.560897 -4.269046 -1.513531 -6.281493`
  - Python `-1.560891 -4.269045 -1.513514 -6.281521`
- Two-token prefill versus sequential forward:
  - both `argmax = 64073`, `logit0 = -1.389498`

## Qwen 0.5B result

After the NeoX fix:

```text
ask "what is 2+2?" 8
  prefill: 324700 ms
  2+2 equals 4.
  answer: 83220 ms for 7 token(s)
```

Qwen 0.5B is the working control model.

## Remaining Qwen 1.5B issue

Qwen 1.5B still repeats token `64073` (`bbe`) on `ask`, while the full
single-token forward through layer 27 matches the Python reference and
two-token prefill equals sequential forward.

The remaining suspect is therefore one of:

- the 37-token `ask` prompt path;
- multi-token attention after position 0 / KV behavior;
- the final output projection or generation step.

`fwdpos 0 1 -> bbe` at position 0 is not by itself a failure: the RoPE angle
is zero at position 0, and the prediction can be a real single-token model
prediction.

`rms_eps` still displays as `0` for both Qwen models while Qwen 0.5B works;
this should be treated as a separate display/config issue.

## Current test commands

Qwen 0.5B QEMU test:

```bash
make uefi64-native
make raw-model-disk RAW_MODEL=models/Qwen2.5-Coder-0.5B-Instruct-Q4_K_M.gguf
make run-raw-model RAW_MEMORY=8192
```

Qwen 1.5B QEMU test:

```bash
make uefi64-native
make raw-model-disk RAW_MODEL=models/Qwen2.5-Coder-1.5B-Instruct-Q4_K_M.gguf
make run-raw-model RAW_MEMORY=8192
```

Use Ryzen for Qwen 1.5B `ask`; QEMU takes about 20 minutes.

## Next debugging step

Compare the `ask` prompt token IDs and the prefill logits against a Python
reference for the same 37-token prompt. If prompt logits match but the first
generated token is wrong, inspect the generation loop and output projection.
