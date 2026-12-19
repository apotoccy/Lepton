import "std/nn/matmul.lp";
import "std/gguf/kv.lp";
import "std/gguf/tensor.lp";
import "std/gguf/dequant.lp";
import "std/gguf/config.lp";

extern fn lp_plat_serial_init() -> void;
extern fn lp_plat_console_init() -> void;
extern fn lp_plat_interrupts_init() -> void;
extern fn lp_plat_halt() -> void;
extern fn lp_plat_ticks() -> u32;
extern fn lp_plat_input_read() -> u32;
extern fn lp_plat_input_poll() -> void;
extern fn lp_plat_input_cancel_pending() -> u32;
extern fn lp_plat_cursor_left() -> void;
extern fn lp_plat_cursor_right() -> void;
extern fn lp_plat_clear_screen() -> void;
extern fn lp_heap_used() -> i64;
extern fn lp_heap_max() -> i64;
extern fn lp_plat_set_color(c: u8) -> void;
extern fn lp_plat_page_up() -> void;
extern fn lp_plat_page_down() -> void;
extern fn lp_plat_module_count() -> u32;
extern fn lp_plat_module_start(idx: u32) -> u64;
extern fn lp_plat_module_size(idx: u32) -> u64;
extern fn lp_argmax(logits: ptr[f32], n: i32) -> u32;
extern fn lp_sample(logits: ptr[f32], n: i32, temperature: f32, top_k: i32) -> u32;
extern fn lp_rand_seed(s: u32) -> void;
extern fn lp_plat_module_end(idx: u32) -> u64;
extern fn lp_plat_memory_end() -> u64;
extern fn lp_plat_heap_start() -> u64;
extern fn lp_plat_heap_size() -> u64;
extern fn lp_plat_kv_start() -> u64;
extern fn lp_plat_kv_size() -> u64;
extern fn lp_alloc_init(start: ptr[u8], size: u64) -> void;
extern fn lp_alloc_bytes(n: i64) -> ptr[u8];
extern fn lp_plat_reboot() -> void;
extern fn lp_plat_poweroff() -> void;
extern fn lp_matvec_q4_0_sse2(base: ptr[u8], x: ptr[f32], y: ptr[f32],
                              rows: i32, cols: i32) -> void;


/* Return true when the string starts with the given prefix. */
fn starts_with(s: str, prefix: str) -> bool {
    var i = 0;
    while (prefix[i] != '\0') {
        if (s[i] != prefix[i]) {
            return false;
        }
        i = i + 1;
    }
    return true;
}

/* Parse a signed decimal integer starting at or after the offset. */
fn parse_int_at(text: str, start: i64) -> i64 {
    var i = start;
    while (text[i] == ' ') { i = i + 1; }
    var sign: i64 = 1;
    if (text[i] == '-') { sign = -1; i = i + 1; }
    var v: i64 = 0;
    while (text[i] != '\0') {
        let c = text[i] as i64;
        if (c < 48 || c > 57) { break; }
        v = v * 10 + (c - 48);
        i = i + 1;
    }
    return v * sign;
}

/* Return the offset just past a decimal integer. */
fn parse_int_end(text: str, start: i64) -> i64 {
    var i = start;
    while (text[i] == ' ') { i = i + 1; }
    if (text[i] == '-') { i = i + 1; }
    while (text[i] != '\0') {
        let c = text[i] as i64;
        if (c < 48 || c > 57) { break; }
        i = i + 1;
    }
    return i;
}

/* Fill the token table with GGUF token offsets; return the token count. */
fn build_tok_offsets(model: ptr[u8], tok_table: ptr[u32],
                     max_count: i64) -> i64 {
    let kc = read_u64(model, 16);
    let vo = find_kv(model, 24, kc, "tokenizer.ggml.tokens");
    if (vo < 0) { return -1; }
    let elem_type = read_u32(model, vo);
    if (elem_type != 8 as u32) { return -2; }
    let count = read_u64(model, vo + 4);
    if (count as i64 > max_count) { return -3; }
    var off = vo + 12;
    var i: i64 = 0;
    while (i < (count as i64)) {
        let len = read_u64(model, off);
        tok_table[i] = off as u32;
        off = off + 8 + (len as i64);
        i = i + 1;
    }
    return count as i64;
}

/* Find the vocabulary ID whose token text exactly matches a string. */
fn token_id_exact(model: ptr[u8], tok_table: ptr[u32],
                  tok_count: i64, name: str) -> i64 {
    var n: i64 = 0;
    while (name[n] != '\0') { n = n + 1; }
    var tok: i64 = 0;
    while (tok < tok_count) {
        let toff = tok_table[tok] as i64;
        let tlen = read_u64(model, toff) as i64;
        if (tlen == n) {
            var i: i64 = 0;
            var same: bool = true;
            while (i < n) {
                if (read_u8(model, toff + 8 + i) != name[i] as u8) {
                    same = false;
                    break;
                }
                i = i + 1;
            }
            if (same) { return tok; }
        }
        tok = tok + 1;
    }
    return -1;
}

/* Decode a token ID to text, returning empty on an out-of-range ID. */
fn decode_tok(model: ptr[u8], tok_table: ptr[u32], tok_count: i64,
              tok_id: u32) -> str {
    if (tok_id as i64 >= tok_count) {
        return "";
    }
    let off = tok_table[tok_id as i64] as i64;
    let len = read_u64(model, off) as i64;
    return read_str(model, off + 8, len);
}

/* Convert an ASCII hexadecimal digit to 0..15, or -1. */
fn hex_digit(c: u8) -> i32 {
    if (c >= 48 as u8 && c <= 57 as u8) { return (c as i32) - 48; }
    if (c >= 65 as u8 && c <= 70 as u8) { return (c as i32) - 55; }
    if (c >= 97 as u8 && c <= 102 as u8) { return (c as i32) - 87; }
    return -1;
}

/* Print token text, translating space markers and byte tokens. */
fn print_token(s: str) -> void {
    var len: i64 = 0;
    while (s[len] != '\0') { len = len + 1; }
    if (len == 6 && s[0] == '<' && s[1] == '0' && s[2] == 'x'
            && s[5] == '>') {
        let hi = hex_digit(s[3] as u8);
        let lo = hex_digit(s[4] as u8);
        if (hi >= 0 && lo >= 0) {
            let b = hi * 16 + lo;
            if (b == 10 || b == 13) {
                print("\n");
            } else if (b >= 32 && b < 127) {
                let c = b as char;
                print("{c}");
            } else {
                print("<0x");
                let c3 = s[3]; print("{c3}");
                let c4 = s[4]; print("{c4}");
                print(">");
            }
            return;
        }
    }
    var i: i64 = 0;
    while (i < len) {
        if (i + 2 < len
                && (s[i] as u8) == 0xE2 as u8
                && (s[i+1] as u8) == 0x96 as u8
                && (s[i+2] as u8) == 0x81 as u8) {
            print(" ");
            i = i + 3;
        } else if (i + 1 < len
                && (s[i] as u8) == 0xC4 as u8
                && (s[i+1] as u8) == 0xA0 as u8) {
            print(" ");
            i = i + 2;
        } else if (i + 1 < len
                && (s[i] as u8) == 0xC4 as u8
                && (s[i+1] as u8) == 0x8A as u8) {
            print("\n");
            i = i + 2;
        } else {
            let c = s[i];
            print("{c}");
            i = i + 1;
        }
    }
}

/* Return the aligned file offset where GGUF tensor data begins. */
fn model_data_start(model: ptr[u8]) -> i64 {
    let tc = read_u64(model, 8);
    let kc = read_u64(model, 16);
    let walk_end = skip_kv_block(model, 24, kc);
    var mds: i64 = walk_end;
    for i in 0..(tc as i64) {
        mds = mds + tensor_info_size(model, mds);
    }
    let rem = mds % 32;
    if (rem != 0) {
        mds = mds + (32 - rem);
    }
    return mds;
}

/* Read the model architecture parameters from GGUF metadata. */
fn model_config(model: ptr[u8]) -> ModelConfig {
    let kv_count = read_u64(model, 16);
    let tensor_table = skip_kv_block(model, 24, kv_count);
    return load_model_config(model, tensor_table);
}

/* Return the TinyStories fallback configuration. */
fn default_model_config() -> ModelConfig {
    return ModelConfig(
        architecture: "llama",
        n_embd: 288, n_ff: 768, n_layer: 6, n_head: 6,
        n_head_kv: 6, head_dim: 48, max_seq: 128,
        vocab_size: 32000, rms_eps: 1e-5f, rope_base: 10000.0f,
    );
}

/* Read the model BOS token ID, falling back to token 1. */
fn model_bos(model: ptr[u8]) -> i64 {
    let kv_count = read_u64(model, 16);
    let off = find_kv(model, 24, kv_count, "tokenizer.ggml.bos_token_id");
    if (off < 0) { return 1; }
    return read_u32(model, off) as i64;
}

/* Read the model EOS token ID, falling back to token 2. */
fn model_eos(model: ptr[u8]) -> i64 {
    let kv_count = read_u64(model, 16);
    let off = find_kv(model, 24, kv_count, "tokenizer.ggml.eos_token_id");
    if (off < 0) { return 2; }
    return read_u32(model, off) as i64;
}

/* Shape and attention requirements of the current compiled path. GQA is
   parsed but not implemented yet. Returns an empty string when supported. */
/* Return a human-readable unsupported-config reason, or an empty string. */
fn config_issue(cfg: ModelConfig) -> str {
    if (cfg.architecture != "llama" && cfg.architecture != "qwen2") {
        return "architecture is not supported (expected llama or qwen2)";
    }
    if (cfg.n_embd <= 0) { return "invalid n_embd"; }
    if (cfg.n_embd % 32 != 0) { return "n_embd is not a multiple of 32"; }
    if (cfg.n_ff <= 0) { return "invalid n_ff"; }
    if (cfg.n_layer <= 0) { return "invalid n_layer"; }
    if (cfg.n_head <= 0) { return "invalid n_head"; }
    if (cfg.n_head_kv <= 0) { return "invalid n_head_kv"; }
    if (cfg.n_head % cfg.n_head_kv != 0) {
        return "n_head is not divisible by n_head_kv";
    }
    if (cfg.head_dim <= 0) { return "invalid head_dim"; }
    if (cfg.n_head * cfg.head_dim != cfg.n_embd) {
        return "n_head * head_dim != n_embd";
    }
    if (cfg.max_seq <= 0) { return "invalid context length"; }
    if (cfg.max_seq > 4096) {
        return "context length exceeds the 4096-position cap";
    }
    if (cfg.vocab_size <= 0) { return "invalid vocabulary size"; }
    if (cfg.rms_eps <= 0.0f) { return "invalid RMS epsilon"; }
    if (cfg.rope_base <= 0.0f) { return "invalid RoPE base"; }
    return "";
}

/* Return a reason when a model uses a tensor type the kernel cannot run.
   Q4_0/Q5_0/Q5_1/Q8_0 and Q4_K/Q5_K/Q6_K are supported. */
fn model_quant_issue(model: ptr[u8]) -> str {
    let tc = read_u64(model, 8);
    let kc = read_u64(model, 16);
    var p = skip_kv_block(model, 24, kc);
    for i in 0..(tc as i64) {
        let ti = parse_tensor_info(model, p);
        let ty = ti.ggml_type;
        if (ty != 0 as u32 && ty != 1 as u32 && ty != 2 as u32
                && ty != 6 as u32 && ty != 7 as u32 && ty != 8 as u32
                && ty != 12 as u32 && ty != 13 as u32 && ty != 14 as u32) {
            return "unsupported quantized tensor type; use Q4_0, Q5_0/Q5_1, Q8_0, or K-quants";
        }
        p = p + tensor_info_size(model, p);
    }
    return "";
}

/* Estimate the workspace bytes required by a model configuration. */
fn config_memory_bytes(cfg: ModelConfig) -> i64 {
    var wide = cfg.n_embd;
    if (cfg.n_ff > wide) { wide = cfg.n_ff; }
    let scratch = cfg.n_embd * wide * 4;
    let activation = (10 * cfg.n_embd + 3 * cfg.n_ff
                      + cfg.max_seq) * 4;
    let token_table = cfg.vocab_size * 4;
    let logits = cfg.vocab_size * 4;
    let merge_table = 65536 * 4;
    let line_buf = 128;
    let rope = (cfg.head_dim / 2) * 8;
    return scratch + activation + token_table + logits
         + merge_table + line_buf + rope;
}

/* Estimate the KV-cache bytes required by a model configuration. */
fn config_kv_bytes(cfg: ModelConfig) -> i64 {
    return 2 * cfg.n_layer * cfg.max_seq
         * (cfg.n_head_kv * cfg.head_dim) * 4;
}

/* Workspace budget: platform heap when available, else the legacy 60 MB. */
fn config_budget() -> i64 {
    let hs = lp_plat_heap_size();
    if (hs > 0 as u64) { return hs as i64; }
    return 60 * 1024 * 1024;
}

/* Return true when workspace and KV fit their budgets. */
fn config_fits(cfg: ModelConfig) -> bool {
    let ws = config_memory_bytes(cfg);
    let kv = config_kv_bytes(cfg);
    let region = lp_plat_kv_size();
    if (region > 0 as u64) {
        return ws <= config_budget() && kv <= region as i64;
    }
    return ws + kv <= config_budget();
}

/* Return true when the configuration shape and memory are usable. */
fn config_allocatable(cfg: ModelConfig) -> bool {
    return cfg.n_embd > 0 && cfg.n_ff > 0 && cfg.n_layer > 0
        && cfg.n_head > 0 && cfg.n_head_kv > 0
        && cfg.n_head % cfg.n_head_kv == 0
        && cfg.head_dim > 0
        && cfg.n_head * cfg.head_dim == cfg.n_embd
        && cfg.max_seq > 0 && cfg.max_seq <= 4096
        && cfg.vocab_size > 0 && config_fits(cfg);
}

/* Allocate bytes or panic with an out-of-memory message. */
fn alloc_or_panic(n: i64) -> ptr[u8] {
    let p = lp_alloc_bytes(n);
    if (p == 0 as ptr[u8]) {
        panic("out of memory: model workspace does not fit the heap");
    }
    return p;
}

/* Print the parsed model hyperparameters. */
fn print_model_config(cfg: ModelConfig) -> void {
    println("  arch      = {cfg.architecture}");
    println("  n_embd    = {cfg.n_embd}");
    println("  n_ff      = {cfg.n_ff}");
    println("  n_layer   = {cfg.n_layer}");
    println("  n_head    = {cfg.n_head}");
    println("  n_head_kv = {cfg.n_head_kv}");
    println("  head_dim  = {cfg.head_dim}");
    println("  max_seq   = {cfg.max_seq}");
    println("  vocab     = {cfg.vocab_size}");
    println("  rms_eps   = {cfg.rms_eps}");
    println("  rope_base = {cfg.rope_base}");
}

/* Dequantize one Q4_0 tensor row. */
fn dequant_row_q4_0(model: ptr[u8], data_start: i64,
                     t: GGUFTensorInfo, row: i64, out: ptr[f32]) -> void {
    let dim = t.dim0 as i64;
    let blocks = dim / 32;
    let row_bytes = blocks * 18;
    let src = (model + data_start + (t.data_offset as i64) + row * row_bytes) as ptr[u8];
    dequant_q4_0_tensor(src, out, blocks);
}

/* Dequantize a complete Q4_0 tensor into f32. */
fn dequant_tensor_q4_0(model: ptr[u8], data_start: i64,
                        t: GGUFTensorInfo, out: ptr[f32]) -> void {
    let n_total = (t.dim0 * t.dim1) as i64;
    let blocks = n_total / 32;
    let src = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    dequant_q4_0_tensor(src, out, blocks);
}

/* Copy an F32 tensor into the scratch buffer. */
fn copy_f32_tensor(model: ptr[u8], data_start: i64,
                    t: GGUFTensorInfo, out: ptr[f32]) -> void {
    let n_total = (t.dim0 * t.dim1) as i64;
    let src = (model + data_start + (t.data_offset as i64)) as ptr[f32];
    for i in 0..n_total {
        out[i] = src[i];
    }
}


/* Multiply a Q4_0 matrix by an f32 vector. */
/* Multiply a Q4_0 matrix by an f32 vector using the SSE2 kernel. */
fn matvec_q4_0(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    lp_matvec_q4_0_sse2(base, x, y, rows as i32, cols as i32);
}

fn matvec_q8_0(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 32;
    let row_bytes = blocks * 34;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 34;
            let d = read_f16(block, 0);
            let qs = (block + 2) as ptr[i8];
            for j in 0..32 {
                acc = acc + x[b * 32 + j] * d * (qs[j] as f32);
            }
        }
        y[r] = acc;
    }
}


/* Extract one 6-bit Q4_K scale value. */
fn q4k_scale(scales: ptr[u8], j: i64) -> i32 {
    let q = scales[j] as i32;
    if (j < 4) { return q & 63; }
    let q4 = scales[j + 4] as i32;
    let qm = scales[j - 4] as i32;
    return (q4 & 0x0F) | ((qm >> 6) << 4);
}

/* Extract one 6-bit Q4_K minimum value. */
fn q4k_min(scales: ptr[u8], j: i64) -> i32 {
    if (j < 4) { return (scales[j + 4] as i32) & 63; }
    let q4 = scales[j + 4] as i32;
    let qm = scales[j - 4] as i32;
    return (q4 >> 4) | (((qm >> 4) & 0x03) << 4);
}

/* Dequantize one 256-value Q4_K block. */
fn dequant_q4_k_block(src: ptr[u8], dst: ptr[f32]) -> void {
    let d = read_f16(src, 0);
    let dmin = read_f16(src, 2);
    let scales = src + 4;
    let qs = src + 16;
    for j4 in 0..4 {
        let is = j4 * 2;
        let sc0 = q4k_scale(scales, is);
        let m0 = q4k_min(scales, is);
        let sc1 = q4k_scale(scales, is + 1);
        let m1 = q4k_min(scales, is + 1);
        let d0 = d * (sc0 as f32);
        let mn0 = dmin * (m0 as f32);
        let d1 = d * (sc1 as f32);
        let mn1 = dmin * (m1 as f32);
        let qbase = qs + j4 * 32;
        let obase = j4 * 64;
        for l in 0..32 {
            let byte = qbase[l];
            let lo = (byte & 0x0F as u8) as i32;
            let hi = ((byte >> 4 as u8) & 0x0F as u8) as i32;
            dst[obase + l] = d0 * (lo as f32) - mn0;
            dst[obase + l + 32] = d1 * (hi as f32) - mn1;
        }
    }
}

/* Dequantize one embedding or output row for a supported tensor type. */
fn dequant_row_tensor(model: ptr[u8], data_start: i64,
                      t: GGUFTensorInfo, row: i64,
                      out: ptr[f32]) -> bool {
    let dim = t.dim0 as i64;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    if (t.ggml_type == 2 as u32) {
        let blocks = dim / 32;
        dequant_q4_0_tensor(base + row * blocks * 18, out, blocks);
        return true;
    }
    if (t.ggml_type == 6 as u32) {
        let blocks = dim / 32;
        for b in 0..blocks {
            dequant_q5_0_block(base + row * blocks * 22 + b * 22,
                               out + b * 32);
        }
        return true;
    }
    if (t.ggml_type == 7 as u32) {
        let blocks = dim / 32;
        for b in 0..blocks {
            dequant_q5_1_block(base + row * blocks * 24 + b * 24,
                               out + b * 32);
        }
        return true;
    }
    if (t.ggml_type == 8 as u32) {
        let blocks = dim / 32;
        dequant_q8_0_tensor(base + row * blocks * 34, out, blocks);
        return true;
    }
    if (t.ggml_type == 12 as u32 || t.ggml_type == 13 as u32
            || t.ggml_type == 14 as u32) {
        if (dim % 256 != 0) {
            println("  inference error: K-quant row width is not a multiple of 256");
            return false;
        }
        let blocks = dim / 256;
        for b in 0..blocks {
            if (t.ggml_type == 12 as u32) {
                dequant_q4_k_block(base + row * blocks * 144 + b * 144,
                                   out + b * 256);
            } else if (t.ggml_type == 13 as u32) {
                dequant_q5_k_block(base + row * blocks * 176 + b * 176,
                                   out + b * 256);
            } else {
                dequant_q6_k_block(base + row * blocks * 210 + b * 210,
                                   out + b * 256);
            }
        }
        return true;
    }
    if (t.ggml_type == 0 as u32) {
        let src = (base + row * dim * 4) as ptr[f32];
        for i in 0..dim { out[i] = src[i]; }
        return true;
    }
    if (t.ggml_type == 1 as u32) {
        for i in 0..dim { out[i] = read_f16(base + row * dim * 2 + i * 2, 0); }
        return true;
    }
    println("  inference error: unsupported embedding/output type {t.ggml_type}");
    return false;
}


/* Dequantize one 32-value Q5_0 block. */
fn dequant_q5_0_block(src: ptr[u8], dst: ptr[f32]) -> void {
    let d = read_f16(src, 0);
    let qh = read_u32(src, 2);
    let qs = src + 6;
    for j in 0..16 {
        let byte = qs[j];
        let xh0 = (((qh >> (j as u32)) << 4) & 0x10) as i32;
        let xh1 = ((qh >> ((j + 12) as u32)) & 0x10) as i32;
        let q0 = ((byte & 0x0F as u8) as i32 | xh0) - 16;
        let q1 = (((byte >> 4 as u8) & 0x0F as u8) as i32 | xh1) - 16;
        dst[j] = d * (q0 as f32);
        dst[j + 16] = d * (q1 as f32);
    }
}

/* Dequantize one 32-value Q5_1 block. */
fn dequant_q5_1_block(src: ptr[u8], dst: ptr[f32]) -> void {
    let d = read_f16(src, 0);
    let m = read_f16(src, 2);
    let qh = read_u32(src, 4);
    let qs = src + 8;
    for j in 0..16 {
        let byte = qs[j];
        let xh0 = (((qh >> (j as u32)) << 4) & 0x10) as i32;
        let xh1 = ((qh >> ((j + 12) as u32)) & 0x10) as i32;
        let q0 = (byte & 0x0F as u8) as i32 | xh0;
        let q1 = ((byte >> 4 as u8) & 0x0F as u8) as i32 | xh1;
        dst[j] = d * (q0 as f32) + m;
        dst[j + 16] = d * (q1 as f32) + m;
    }
}

/* Multiply a Q5_0 matrix by an f32 vector. */
fn matvec_q5_0(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 32;
    let row_bytes = blocks * 22;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 22;
            let d = read_f16(block, 0);
            let qh = read_u32(block, 2);
            let qs = block + 6;
            for j in 0..16 {
                let byte = qs[j];
                let xh0 = (((qh >> (j as u32)) << 4) & 0x10) as i32;
                let xh1 = ((qh >> ((j + 12) as u32)) & 0x10) as i32;
                let q0 = ((byte & 0x0F as u8) as i32 | xh0) - 16;
                let q1 = (((byte >> 4 as u8) & 0x0F as u8) as i32 | xh1) - 16;
                acc = acc + x[b * 32 + j] * d * (q0 as f32);
                acc = acc + x[b * 32 + j + 16] * d * (q1 as f32);
            }
        }
        y[r] = acc;
    }
}

/* Multiply a Q5_1 matrix by an f32 vector. */
fn matvec_q5_1(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 32;
    let row_bytes = blocks * 24;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 24;
            let d = read_f16(block, 0);
            let m = read_f16(block, 2);
            let qh = read_u32(block, 4);
            let qs = block + 8;
            for j in 0..16 {
                let byte = qs[j];
                let xh0 = (((qh >> (j as u32)) << 4) & 0x10) as i32;
                let xh1 = ((qh >> ((j + 12) as u32)) & 0x10) as i32;
                let q0 = (byte & 0x0F as u8) as i32 | xh0;
                let q1 = ((byte >> 4 as u8) & 0x0F as u8) as i32 | xh1;
                acc = acc + x[b * 32 + j] * (d * (q0 as f32) + m);
                acc = acc + x[b * 32 + j + 16] * (d * (q1 as f32) + m);
            }
        }
        y[r] = acc;
    }
}

/* Multiply a Q4_K matrix by an f32 vector. */
fn matvec_q4_k(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 256;
    let row_bytes = blocks * 144;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 144;
            let d = read_f16(block, 0);
            let dmin = read_f16(block, 2);
            let scales = block + 4;
            let qs = block + 16;
            for j4 in 0..4 {
                let is = j4 * 2;
                let sc0 = q4k_scale(scales, is);
                let m0 = q4k_min(scales, is);
                let sc1 = q4k_scale(scales, is + 1);
                let m1 = q4k_min(scales, is + 1);
                let d0 = d * (sc0 as f32);
                let mn0 = dmin * (m0 as f32);
                let d1 = d * (sc1 as f32);
                let mn1 = dmin * (m1 as f32);
                let qbase = qs + j4 * 32;
                let xbase = b * 256 + j4 * 64;
                for l in 0..32 {
                    let byte = qbase[l];
                    let lo = (byte & 0x0F as u8) as i32;
                    let hi = ((byte >> 4 as u8) & 0x0F as u8) as i32;
                    acc = acc + x[xbase + l] * (d0 * (lo as f32) - mn0);
                    acc = acc + x[xbase + l + 32] * (d1 * (hi as f32) - mn1);
                }
            }
        }
        y[r] = acc;
    }
}

/* Multiply an F32 matrix by an f32 vector. */
fn matvec_f32(model: ptr[u8], data_start: i64,
              t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
              rows: i64, cols: i64) -> void {
    let base = (model + data_start + (t.data_offset as i64)) as ptr[f32];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = r * cols;
        for j in 0..cols {
            acc = acc + base[row + j] * x[j];
        }
        y[r] = acc;
    }
}

/* Multiply an F16 matrix by an f32 vector. */
fn matvec_f16(model: ptr[u8], data_start: i64,
              t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
              rows: i64, cols: i64) -> void {
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = r * cols * 2;
        for j in 0..cols {
            acc = acc + read_f16(base + row + j * 2, 0) * x[j];
        }
        y[r] = acc;
    }
}


/* Dequantize one 256-value Q5_K block. */
fn dequant_q5_k_block(src: ptr[u8], dst: ptr[f32]) -> void {
    let d = read_f16(src, 0);
    let dmin = read_f16(src, 2);
    let scales = src + 4;
    let qh = src + 16;
    let ql = src + 48;
    var u1: u8 = 1;
    var u2: u8 = 2;
    for j4 in 0..4 {
        let is = j4 * 2;
        let sc0 = q4k_scale(scales, is);
        let m0 = q4k_min(scales, is);
        let sc1 = q4k_scale(scales, is + 1);
        let m1 = q4k_min(scales, is + 1);
        let d0 = d * (sc0 as f32);
        let mn0 = dmin * (m0 as f32);
        let d1 = d * (sc1 as f32);
        let mn1 = dmin * (m1 as f32);
        let qbase = ql + j4 * 32;
        let obase = j4 * 64;
        for l in 0..32 {
            let byte = qbase[l];
            var lo = ((byte & 0x0F as u8) as i32);
            var hi = (((byte >> 4 as u8) & 0x0F as u8) as i32);
            if ((qh[l] & u1) != 0) { lo = lo + 16; }
            if ((qh[l] & u2) != 0) { hi = hi + 16; }
            dst[obase + l] = d0 * (lo as f32) - mn0;
            dst[obase + l + 32] = d1 * (hi as f32) - mn1;
        }
        u1 = u1 << 2 as u8;
        u2 = u2 << 2 as u8;
    }
}

/* Dequantize one 256-value Q6_K block. */
fn dequant_q6_k_block(src: ptr[u8], dst: ptr[f32]) -> void {
    let d = read_f16(src, 208);
    for chunk in 0..2 {
        let ql = src + chunk * 64;
        let qh = src + 128 + chunk * 32;
        let sc = src + 192 + chunk * 8;
        let obase = chunk * 128;
        for l in 0..32 {
            let is = l / 16;
            let q1 = (ql[l] & 0x0F as u8) as i32
                   | ((((qh[l] >> 0 as u8) & 3 as u8) as i32) << 4);
            let q2 = (ql[l + 32] & 0x0F as u8) as i32
                   | ((((qh[l] >> 2 as u8) & 3 as u8) as i32) << 4);
            let q3 = ((ql[l] >> 4 as u8) & 0x0F as u8) as i32
                   | ((((qh[l] >> 4 as u8) & 3 as u8) as i32) << 4);
            let q4 = ((ql[l + 32] >> 4 as u8) & 0x0F as u8) as i32
                   | ((((qh[l] >> 6 as u8) & 3 as u8) as i32) << 4);
            let s0 = (sc[is] as i8) as i32;
            let s1 = (sc[is + 2] as i8) as i32;
            let s2 = (sc[is + 4] as i8) as i32;
            let s3 = (sc[is + 6] as i8) as i32;
            dst[obase + l] = d * (s0 as f32) * ((q1 - 32) as f32);
            dst[obase + l + 32] = d * (s1 as f32) * ((q2 - 32) as f32);
            dst[obase + l + 64] = d * (s2 as f32) * ((q3 - 32) as f32);
            dst[obase + l + 96] = d * (s3 as f32) * ((q4 - 32) as f32);
        }
    }
}

/* Multiply a Q5_K matrix by an f32 vector. */
fn matvec_q5_k(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 256;
    let row_bytes = blocks * 176;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 176;
            let d = read_f16(block, 0);
            let dmin = read_f16(block, 2);
            let scales = block + 4;
            let qh = block + 16;
            let ql = block + 48;
            var u1: u8 = 1;
            var u2: u8 = 2;
            for j4 in 0..4 {
                let is = j4 * 2;
                let sc0 = q4k_scale(scales, is);
                let m0 = q4k_min(scales, is);
                let sc1 = q4k_scale(scales, is + 1);
                let m1 = q4k_min(scales, is + 1);
                let d0 = d * (sc0 as f32);
                let mn0 = dmin * (m0 as f32);
                let d1 = d * (sc1 as f32);
                let mn1 = dmin * (m1 as f32);
                let qbase = ql + j4 * 32;
                let xbase = b * 256 + j4 * 64;
                for l in 0..32 {
                    let byte = qbase[l];
                    var lo = ((byte & 0x0F as u8) as i32);
                    var hi = (((byte >> 4 as u8) & 0x0F as u8) as i32);
                    if ((qh[l] & u1) != 0) { lo = lo + 16; }
                    if ((qh[l] & u2) != 0) { hi = hi + 16; }
                    acc = acc + x[xbase + l] * (d0 * (lo as f32) - mn0);
                    acc = acc + x[xbase + l + 32] * (d1 * (hi as f32) - mn1);
                }
                u1 = u1 << 2 as u8;
                u2 = u2 << 2 as u8;
            }
        }
        y[r] = acc;
    }
}

/* Multiply a Q6_K matrix by an f32 vector. */
fn matvec_q6_k(model: ptr[u8], data_start: i64,
               t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
               rows: i64, cols: i64) -> void {
    let blocks = cols / 256;
    let row_bytes = blocks * 210;
    let base = (model + data_start + (t.data_offset as i64)) as ptr[u8];
    for r in 0..rows {
        var acc: f32 = 0.0f;
        let row = base + r * row_bytes;
        for b in 0..blocks {
            let block = row + b * 210;
            let d = read_f16(block, 208);
            for chunk in 0..2 {
                let ql = block + chunk * 64;
                let qh = block + 128 + chunk * 32;
                let sc = block + 192 + chunk * 8;
                let xbase = b * 256 + chunk * 128;
                for l in 0..32 {
                    let is = l / 16;
                    let q1 = (ql[l] & 0x0F as u8) as i32
                           | ((((qh[l] >> 0 as u8) & 3 as u8) as i32) << 4);
                    let q2 = (ql[l + 32] & 0x0F as u8) as i32
                           | ((((qh[l] >> 2 as u8) & 3 as u8) as i32) << 4);
                    let q3 = ((ql[l] >> 4 as u8) & 0x0F as u8) as i32
                           | ((((qh[l] >> 4 as u8) & 3 as u8) as i32) << 4);
                    let q4 = ((ql[l + 32] >> 4 as u8) & 0x0F as u8) as i32
                           | ((((qh[l] >> 6 as u8) & 3 as u8) as i32) << 4);
                    let s0 = (sc[is] as i8) as i32;
                    let s1 = (sc[is + 2] as i8) as i32;
                    let s2 = (sc[is + 4] as i8) as i32;
                    let s3 = (sc[is + 6] as i8) as i32;
                    acc = acc + x[xbase + l] * d * (s0 as f32) * ((q1 - 32) as f32);
                    acc = acc + x[xbase + l + 32] * d * (s1 as f32) * ((q2 - 32) as f32);
                    acc = acc + x[xbase + l + 64] * d * (s2 as f32) * ((q3 - 32) as f32);
                    acc = acc + x[xbase + l + 96] * d * (s3 as f32) * ((q4 - 32) as f32);
                }
            }
        }
        y[r] = acc;
    }
}

/* Dispatch a matvec after validating tensor shape and type. */
fn matvec_tensor(model: ptr[u8], data_start: i64,
                 t: GGUFTensorInfo, x: ptr[f32], y: ptr[f32],
                 rows: i64, cols: i64) -> bool {
    if (t.dim0 as i64 != cols || t.dim1 as i64 != rows) {
        println("  inference error: tensor shape mismatch for matvec");
        return false;
    }
    if ((t.ggml_type == 2 as u32 || t.ggml_type == 6 as u32
         || t.ggml_type == 7 as u32 || t.ggml_type == 8 as u32)
            && cols % 32 != 0) {
        println("  inference error: quantized row width is not a multiple of 32");
        return false;
    }
    if ((t.ggml_type == 12 as u32 || t.ggml_type == 13 as u32
         || t.ggml_type == 14 as u32) && cols % 256 != 0) {
        println("  inference error: K-quant row width is not a multiple of 256");
        return false;
    }
    if (t.ggml_type == 2 as u32) {
        matvec_q4_0(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 6 as u32) {
        matvec_q5_0(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 7 as u32) {
        matvec_q5_1(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 8 as u32) {
        matvec_q8_0(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 12 as u32) {
        matvec_q4_k(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 13 as u32) {
        matvec_q5_k(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 14 as u32) {
        matvec_q6_k(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 0 as u32) {
        matvec_f32(model, data_start, t, x, y, rows, cols);
    } else if (t.ggml_type == 1 as u32) {
        matvec_f16(model, data_start, t, x, y, rows, cols);
    } else {
        println("  inference error: unsupported weight type {t.ggml_type}");
        return false;
    }
    return true;
}

/* Apply RMSNorm with per-element weights. */
fn rmsnorm_n(x: ptr[f32], w: ptr[f32], out: ptr[f32], n: i64,
              eps: f32) -> void {
    var ss: f32 = 0.0f;
    for i in 0..n {
        ss = ss + x[i] * x[i];
    }
    let ms = ss / (n as f32);
    let inv = rsqrt(ms + eps);
    for i in 0..n {
        out[i] = x[i] * inv * w[i];
    }
}

/* Multiply a dense f32 matrix by a vector. */
fn matvec_rows(W: ptr[f32], x: ptr[f32], y: ptr[f32],
                rows: i64, cols: i64) -> void {
    for i in 0..rows {
        var mv_acc: f32 = 0.0f;
        for j in 0..cols {
            mv_acc = mv_acc + W[i * cols + j] * x[j];
        }
        y[i] = mv_acc;
    }
}

/* Evaluate the SiLU activation function. */
fn silu_f32(x: f32) -> f32 {
    return x / (1.0f + exp(0.0f - x));
}

/* Build the RoPE inverse-frequency table for a head dimension and base. */
/* Natural logarithm by binary search over exp(); accurate enough for RoPE. */
fn ln_f64(x: f64) -> f64 {
    if (x <= 1.0) { return 0.0; }
    var lo: f64 = 0.0;
    var hi: f64 = 20.0;
    for i in 0..60 {
        let mid = (lo + hi) / 2.0;
        if (exp(mid) < x) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return (lo + hi) / 2.0;
}

fn build_rope_freqs(freqs: ptr[f64], head_dim: i64,
                    base: f32) -> void {
    /* freqs[i] = base^(-2i/head_dim). */
    let ln_base: f64 = ln_f64(base as f64);
    let half = head_dim / 2;
    for i in 0..half {
        let exponent: f64 = (0.0 - 2.0) * (i as f64) / (head_dim as f64) * ln_base;
        freqs[i] = exp(exponent);
    }
}

/* Rotate Q or K vectors by position using interleaved RoPE. */
fn rope_apply(x: ptr[f32], pos: i64, freqs: ptr[f64],
              n_head: i64, head_dim: i64) -> void {
    /* Interleaved convention: pairs (2i, 2i+1) within each head, rotated by pos*freqs[i]. */
    let half = head_dim / 2;
    for h in 0..n_head {
        for i in 0..half {
            let angle: f64 = (pos as f64) * freqs[i];
            let c = cos(angle);
            let s = sin(angle);
            let base = h * head_dim + i * 2;
            let a = x[base] as f64;
            let b = x[base + 1] as f64;
            x[base]     = (a * c - b * s) as f32;
            x[base + 1] = (a * s + b * c) as f32;
        }
    }
}

/* Qwen2 uses half-split (NeoX) rotary embeddings. */
fn rope_apply_neox(x: ptr[f32], pos: i64, freqs: ptr[f64],
                   n_head: i64, head_dim: i64) -> void {
    let half = head_dim / 2;
    for h in 0..n_head {
        let base = h * head_dim;
        for i in 0..half {
            let angle: f64 = (pos as f64) * freqs[i];
            let c = cos(angle);
            let s = sin(angle);
            let a = x[base + i] as f64;
            let b = x[base + half + i] as f64;
            x[base + i]        = (a * c - b * s) as f32;
            x[base + half + i] = (b * c + a * s) as f32;
        }
    }
}

fn rope_apply_arch(x: ptr[f32], pos: i64, freqs: ptr[f64],
                   n_head: i64, head_dim: i64, arch: str) -> void {
    if (arch == "qwen2") {
        rope_apply_neox(x, pos, freqs, n_head, head_dim);
    } else {
        rope_apply(x, pos, freqs, n_head, head_dim);
    }
}

/* Normalize a score vector to probabilities in place. */
fn softmax_inplace(x: ptr[f32], n: i64) -> void {
    var maxv: f32 = x[0];
    for i in 1..n {
        if (x[i] > maxv) { maxv = x[i]; }
    }
    var total: f32 = 0.0f;
    for i in 0..n {
        let e = exp(x[i] - maxv);
        x[i] = e;
        total = total + e;
    }
    let inv = 1.0f / total;
    for i in 0..n {
        x[i] = x[i] * inv;
    }
}

/* Run one LLaMA forward pass and produce logits for a token at a position. */
/* Add a 1-D bias tensor if present. Qwen2 uses Q/K/V attention biases. */
fn add_bias_tensor(model: ptr[u8], data_start: i64, name: str,
                   vec: ptr[f32], n: i64, wbuf: ptr[f32]) -> bool {
    let tc = read_u64(model, 8);
    let kc = read_u64(model, 16);
    let tstart = skip_kv_block(model, 24, kc);
    let t = tensor_by_name(model, tstart, tc, name);
    if (t.name_len == 0 as u64) { return true; }
    if (t.dim0 as i64 != n) {
        println("  inference error: bias shape mismatch for {name}");
        return false;
    }
    if (!dequant_row_tensor(model, data_start, t, 0, wbuf)) { return false; }
    for i in 0..n { vec[i] = vec[i] + wbuf[i]; }
    return true;
}

fn forward_token_at_pos(model: ptr[u8], cfg: ModelConfig,
                        token: i64, pos: i64,
                        wbuf: ptr[f32], act: ptr[f32],
                        kv_k: ptr[f32], kv_v: ptr[f32],
                        freqs: ptr[f64],
                        logits: ptr[f32]) -> bool {
    let qissue = model_quant_issue(model);
    if (qissue != "") {
        println("  inference error: {qissue}");
        return false;
    }
    let issue = config_issue(cfg);
    if (issue != "") {
        println("  inference error: {issue}");
        return false;
    }
    if (!config_fits(cfg)) {
        println("  inference error: workspace needs {config_memory_bytes(cfg)} bytes; budget is {config_budget()}");
        return false;
    }
    if (pos < 0 || pos >= cfg.max_seq) {
        println("  inference error: context position {pos} is outside 0..{cfg.max_seq - 1}");
        return false;
    }
    let data_start = model_data_start(model);
    let tc = read_u64(model, 8);
    let kc = read_u64(model, 16);
    let tstart = skip_kv_block(model, 24, kc);

    let n_embd: i64 = cfg.n_embd;
    let n_ff:   i64 = cfg.n_ff;
    let max_seq: i64 = cfg.max_seq;
    let n_layer: i64 = cfg.n_layer;
    let n_head: i64 = cfg.n_head;
    let n_head_kv: i64 = cfg.n_head_kv;
    let head_dim: i64 = cfg.head_dim;
    let kv_dim: i64 = n_head_kv * head_dim;

    let hidden    = act;
    let normed    = act + n_embd;
    let q_buf     = act + 2 * n_embd;
    let k_buf     = act + 3 * n_embd;
    let v_buf     = act + 4 * n_embd;
    let attended  = act + 5 * n_embd;
    let attn_out  = act + 6 * n_embd;
    let gate      = act + 7 * n_embd;
    let up        = act + 7 * n_embd + n_ff;
    let silu_gate = act + 7 * n_embd + 2 * n_ff;
    let down      = act + 7 * n_embd + 3 * n_ff;
    let final_n   = act + 8 * n_embd + 3 * n_ff;
    let logit_r   = act + 9 * n_embd + 3 * n_ff;
    let scores    = act + 10 * n_embd + 3 * n_ff;

    /* 1. Embedding */
    let emb_t = tensor_by_name(model, tstart, tc, "token_embd.weight");
    if (emb_t.dim0 as i64 != n_embd || token < 0
            || token >= (emb_t.dim1 as i64)) {
        println("  inference error: token embedding shape mismatch");
        return false;
    }
    if (!dequant_row_tensor(model, data_start, emb_t, token, hidden)) {
        return false;
    }

    /* 2. Layers */
    for layer in 0..n_layer {
        /* RMSNorm 1 */
        let an_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_norm.weight");
        copy_f32_tensor(model, data_start, an_t, wbuf);
        rmsnorm_n(hidden, wbuf, normed, n_embd, cfg.rms_eps);

        /* Q, K, V */
        let aq_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_q.weight");
        if (!matvec_tensor(model, data_start, aq_t, normed, q_buf,
                           n_embd, n_embd)) { return false; }

        let ak_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_k.weight");
        if (!matvec_tensor(model, data_start, ak_t, normed, k_buf,
                           kv_dim, n_embd)) { return false; }

        let av_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_v.weight");
        if (!matvec_tensor(model, data_start, av_t, normed, v_buf,
                           kv_dim, n_embd)) { return false; }
        if (!add_bias_tensor(model, data_start,
                             "blk.{layer}.attn_q.bias", q_buf, n_embd, wbuf)) { return false; }
        if (!add_bias_tensor(model, data_start,
                             "blk.{layer}.attn_k.bias", k_buf, kv_dim, wbuf)) { return false; }
        if (!add_bias_tensor(model, data_start,
                             "blk.{layer}.attn_v.bias", v_buf, kv_dim, wbuf)) { return false; }

        /* RoPE (identity at pos=0) */
        rope_apply_arch(q_buf, pos, freqs, n_head, head_dim, cfg.architecture);
        rope_apply_arch(k_buf, pos, freqs, n_head_kv, head_dim, cfg.architecture);

        /* Cache K, V at [layer][pos] */
        let cache_base = (layer * max_seq + pos) * kv_dim;
        for i in 0..kv_dim {
            kv_k[cache_base + i] = k_buf[i];
            kv_v[cache_base + i] = v_buf[i];
        }

        /* Attention over positions 0..pos. Query heads are grouped onto
           n_head_kv KV heads. */
        let scale: f32 = 1.0f / sqrt(head_dim as f32);
        let group = n_head / n_head_kv;
        for h in 0..n_head {
            let q_off = h * head_dim;
            let kv_h = h / group;
            let kv_off = kv_h * head_dim;
            for p in 0..(pos + 1) {
                let kbase = (layer * max_seq + p) * kv_dim + kv_off;
                var acc_s: f32 = 0.0f;
                for d in 0..head_dim {
                    acc_s = acc_s + q_buf[q_off + d] * kv_k[kbase + d];
                }
                scores[p] = acc_s * scale;
            }
            softmax_inplace(scores, pos + 1);
            for d in 0..head_dim {
                var acc_v: f32 = 0.0f;
                for p in 0..(pos + 1) {
                    let vbase = (layer * max_seq + p) * kv_dim + kv_off;
                    acc_v = acc_v + scores[p] * kv_v[vbase + d];
                }
                attended[q_off + d] = acc_v;
            }
        }

        /* attn_out = Wo @ attended */
        let ao_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_output.weight");
        if (!matvec_tensor(model, data_start, ao_t, attended, attn_out,
                           n_embd, n_embd)) { return false; }

        for i in 0..n_embd {
            hidden[i] = hidden[i] + attn_out[i];
        }

        /* RMSNorm 2 */
        let fn_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_norm.weight");
        copy_f32_tensor(model, data_start, fn_t, wbuf);
        rmsnorm_n(hidden, wbuf, normed, n_embd, cfg.rms_eps);

        /* FFN */
        let fg_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_gate.weight");
        if (!matvec_tensor(model, data_start, fg_t, normed, gate,
                           n_ff, n_embd)) { return false; }

        let fu_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_up.weight");
        if (!matvec_tensor(model, data_start, fu_t, normed, up,
                           n_ff, n_embd)) { return false; }

        for i in 0..n_ff {
            silu_gate[i] = silu_f32(gate[i]) * up[i];
        }

        let fd_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_down.weight");
        if (!matvec_tensor(model, data_start, fd_t, silu_gate, down,
                           n_embd, n_ff)) { return false; }

        for i in 0..n_embd {
            hidden[i] = hidden[i] + down[i];
        }
    }

    /* Final RMSNorm */
    let onf_t = tensor_by_name(model, tstart, tc, "output_norm.weight");
    copy_f32_tensor(model, data_start, onf_t, wbuf);
    rmsnorm_n(hidden, wbuf, final_n, n_embd, cfg.rms_eps);

    /* Output projection: fill logits[vocab] with raw scores */
    var ow_t = tensor_by_name(model, tstart, tc, "output.weight");
    if (ow_t.name_len == 0 as u64) {
        ow_t = emb_t;   /* tied token embedding/output */
    }
    let v_size = ow_t.dim1 as i64;
    if (ow_t.dim0 as i64 != n_embd) {
        println("  inference error: output projection width mismatch");
        return false;
    }
    if (v_size > cfg.vocab_size) {
        println("  inference error: output vocabulary {v_size} exceeds configured {cfg.vocab_size}");
        return false;
    }
    for vv in 0..v_size {
        if (!dequant_row_tensor(model, data_start, ow_t, vv, logit_r)) {
            return false;
        }
        var lp_dot: f32 = 0.0f;
        for j in 0..n_embd {
            lp_dot = lp_dot + logit_r[j] * final_n[j];
        }
        logits[vv] = lp_dot;
    }
    return true;
}


/* Prefill a batch of prompt tokens layer-by-layer, reusing weights. */
fn prefill_tokens(model: ptr[u8], cfg: ModelConfig,
                  tokens: ptr[u32], start_pos: i64, count: i64,
                  wbuf: ptr[f32], kv_k: ptr[f32], kv_v: ptr[f32],
                  freqs: ptr[f64], logits: ptr[f32]) -> bool {
    if (count <= 0) { return true; }
    let qissue = model_quant_issue(model);
    if (qissue != "") {
        println("  inference error: {qissue}");
        return false;
    }
    if (start_pos < 0 || start_pos + count > cfg.max_seq) {
        println("  inference error: prompt exceeds the context");
        return false;
    }
    let n_embd: i64 = cfg.n_embd;
    let n_ff: i64 = cfg.n_ff;
    let n_layer: i64 = cfg.n_layer;
    let n_head: i64 = cfg.n_head;
    let n_head_kv: i64 = cfg.n_head_kv;
    let head_dim: i64 = cfg.head_dim;
    let kv_dim: i64 = n_head_kv * head_dim;
    let max_seq: i64 = cfg.max_seq;
    let stride: i64 = 8 * n_embd + 3 * n_ff;
    let data_start = model_data_start(model);
    let tc = read_u64(model, 8);
    let kc = read_u64(model, 16);
    let tstart = skip_kv_block(model, 24, kc);

    let act = alloc_or_panic(count * stride * 4) as ptr[f32];
    let emb_t = tensor_by_name(model, tstart, tc, "token_embd.weight");
    if (emb_t.dim0 as i64 != n_embd) {
        println("  inference error: token embedding shape mismatch");
        return false;
    }
    for t in 0..count {
        let h = act + t * stride;
        let tok = tokens[start_pos + t] as i64;
        if (tok < 0 || tok >= (emb_t.dim1 as i64)) {
            println("  inference error: prompt token out of range");
            return false;
        }
        if (!dequant_row_tensor(model, data_start, emb_t, tok, h)) {
            return false;
        }
    }

    for layer in 0..n_layer {
        if (generation_cancelled()) { return false; }
        let an_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_norm.weight");
        let aq_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_q.weight");
        let ak_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_k.weight");
        let av_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_v.weight");
        let ao_t = tensor_by_name(model, tstart, tc, "blk.{layer}.attn_output.weight");
        let fn_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_norm.weight");
        let fg_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_gate.weight");
        let fu_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_up.weight");
        let fd_t = tensor_by_name(model, tstart, tc, "blk.{layer}.ffn_down.weight");

        /* Normalise and project Q/K/V for every prompt token. */
        for t in 0..count {
            let h = act + t * stride;
            let normed = h + n_embd;
            let q = h + 2 * n_embd;
            let k = h + 3 * n_embd;
            let v = h + 4 * n_embd;
            copy_f32_tensor(model, data_start, an_t, wbuf);
            rmsnorm_n(h, wbuf, normed, n_embd, cfg.rms_eps);
            if (!matvec_tensor(model, data_start, aq_t, normed, q,
                               n_embd, n_embd)) { return false; }
            if (!matvec_tensor(model, data_start, ak_t, normed, k,
                               kv_dim, n_embd)) { return false; }
            if (!matvec_tensor(model, data_start, av_t, normed, v,
                               kv_dim, n_embd)) { return false; }
            if (!add_bias_tensor(model, data_start,
                                 "blk.{layer}.attn_q.bias", q, n_embd, wbuf)) { return false; }
            if (!add_bias_tensor(model, data_start,
                                 "blk.{layer}.attn_k.bias", k, kv_dim, wbuf)) { return false; }
            if (!add_bias_tensor(model, data_start,
                                 "blk.{layer}.attn_v.bias", v, kv_dim, wbuf)) { return false; }
            let pos = start_pos + t;
            rope_apply_arch(q, pos, freqs, n_head, head_dim, cfg.architecture);
            rope_apply_arch(k, pos, freqs, n_head_kv, head_dim, cfg.architecture);
            let cache_base = (layer * max_seq + pos) * kv_dim;
            for i in 0..kv_dim {
                kv_k[cache_base + i] = k[i];
                kv_v[cache_base + i] = v[i];
            }
        }

        /* Causal attention and output projection for every prompt token. */
        let scale: f32 = 1.0f / sqrt(head_dim as f32);
        let group = n_head / n_head_kv;
        for t in 0..count {
            let h = act + t * stride;
            let q = h + 2 * n_embd;
            let attended = h + 5 * n_embd;
            let attn_out = h + 6 * n_embd;
            let pos = start_pos + t;
            for hd in 0..n_head {
                let q_off = hd * head_dim;
                let kv_h = hd / group;
                let kv_off = kv_h * head_dim;
                for p in 0..(pos + 1) {
                    let kbase = (layer * max_seq + p) * kv_dim + kv_off;
                    var acc_s: f32 = 0.0f;
                    for d in 0..head_dim {
                        acc_s = acc_s + q[q_off + d] * kv_k[kbase + d];
                    }
                    logits[p] = acc_s * scale;
                }
                softmax_inplace(logits, pos + 1);
                for d in 0..head_dim {
                    var acc_v: f32 = 0.0f;
                    for p in 0..(pos + 1) {
                        let vbase = (layer * max_seq + p) * kv_dim + kv_off;
                        acc_v = acc_v + logits[p] * kv_v[vbase + d];
                    }
                    attended[q_off + d] = acc_v;
                }
            }
            if (!matvec_tensor(model, data_start, ao_t, attended, attn_out,
                               n_embd, n_embd)) { return false; }
            for i in 0..n_embd { h[i] = h[i] + attn_out[i]; }
        }

        /* Normalise and run the FFN for every prompt token. */
        for t in 0..count {
            let h = act + t * stride;
            let normed = h + n_embd;
            let gate = h + 7 * n_embd;
            let up = h + 7 * n_embd + n_ff;
            let silu_gate = h + 7 * n_embd + 2 * n_ff;
            let down = h + 7 * n_embd + 3 * n_ff;
            copy_f32_tensor(model, data_start, fn_t, wbuf);
            rmsnorm_n(h, wbuf, normed, n_embd, cfg.rms_eps);
            if (!matvec_tensor(model, data_start, fg_t, normed, gate,
                               n_ff, n_embd)) { return false; }
            if (!matvec_tensor(model, data_start, fu_t, normed, up,
                               n_ff, n_embd)) { return false; }
            for i in 0..n_ff { silu_gate[i] = silu_f32(gate[i]) * up[i]; }
            if (!matvec_tensor(model, data_start, fd_t, silu_gate, down,
                               n_embd, n_ff)) { return false; }
            for i in 0..n_embd { h[i] = h[i] + down[i]; }
        }
    }

    let last = act + (count - 1) * stride;
    let onf_t = tensor_by_name(model, tstart, tc, "output_norm.weight");
    copy_f32_tensor(model, data_start, onf_t, wbuf);
    rmsnorm_n(last, wbuf, last + n_embd, n_embd, cfg.rms_eps);
    var ow_t = tensor_by_name(model, tstart, tc, "output.weight");
    if (ow_t.name_len == 0 as u64) { ow_t = emb_t; }
    if (ow_t.dim0 as i64 != n_embd) {
        println("  inference error: output projection width mismatch");
        return false;
    }
    let v_size = ow_t.dim1 as i64;
    if (v_size > cfg.vocab_size) {
        println("  inference error: output vocabulary exceeds configured size");
        return false;
    }
    for vv in 0..v_size {
        if (!dequant_row_tensor(model, data_start, ow_t, vv, wbuf)) {
            return false;
        }
        var lp_dot: f32 = 0.0f;
        for j in 0..n_embd { lp_dot = lp_dot + wbuf[j] * (last + n_embd)[j]; }
        logits[vv] = lp_dot;
    }
    return true;
}

/* Parse a decimal floating-point number starting at or after the offset. */
fn parse_float_at(text: str, start: i64) -> f32 {
    var i = start;
    while (text[i] == ' ') { i = i + 1; }
    var sign: f32 = 1.0f;
    if (text[i] == '-') { sign = -1.0f; i = i + 1; }
    var ip: f32 = 0.0f;
    while (text[i] != '\0') {
        let c = text[i] as i64;
        if (c < 48 || c > 57) { break; }
        ip = ip * 10.0f + ((c - 48) as f32);
        i = i + 1;
    }
    var fp: f32 = 0.0f;
    var div: f32 = 1.0f;
    if (text[i] == '.') {
        i = i + 1;
        while (text[i] != '\0') {
            let c = text[i] as i64;
            if (c < 48 || c > 57) { break; }
            fp = fp * 10.0f + ((c - 48) as f32);
            div = div * 10.0f;
            i = i + 1;
        }
    }
    return sign * (ip + fp / div);
}

/* Return the offset just past a decimal floating-point number. */
fn parse_float_end(text: str, start: i64) -> i64 {
    var i = start;
    while (text[i] == ' ') { i = i + 1; }
    if (text[i] == '-') { i = i + 1; }
    while (text[i] != '\0') {
        let c = text[i] as i64;
        if ((c >= 48 && c <= 57) || c == 46) {
            i = i + 1;
        } else {
            break;
        }
    }
    return i;
}

/* Fill the merge table with GGUF merge offsets; return the merge count. */
fn build_merge_offsets(model: ptr[u8], merge_table: ptr[u32]) -> i64 {
    let kc = read_u64(model, 16);
    let vo = find_kv(model, 24, kc, "tokenizer.ggml.merges");
    if (vo < 0) { return -1; }
    let et = read_u32(model, vo);
    if (et != 8 as u32) { return -2; }
    let count = read_u64(model, vo + 4);
    if (count as i64 > 65536) { return -3; }
    var off = vo + 12;
    var i: i64 = 0;
    while (i < (count as i64)) {
        let len = read_u64(model, off);
        merge_table[i] = off as u32;
        off = off + 8 + (len as i64);
        i = i + 1;
    }
    return count as i64;
}

/* Compare a GGUF byte string with a slice of the piece buffer. */
fn piece_eq(model: ptr[u8], a_off: i64, a_len: i64,
            b_buf: ptr[u8], b_off: i64, b_len: i64) -> bool {
    if (a_len != b_len) { return false; }
    var i: i64 = 0;
    while (i < a_len) {
        if (read_u8(model, a_off + i) != b_buf[b_off + i]) {
            return false;
        }
        i = i + 1;
    }
    return true;
}

/* Zero the K/V cache for every layer and position. */
fn clear_kv_cache(kv_k: ptr[f32], kv_v: ptr[f32],
                  n_layer: i64, max_seq: i64, n_kv: i64) -> void {
    for i in 0..(n_layer * max_seq * n_kv) {
        kv_k[i] = 0.0f;
        kv_v[i] = 0.0f;
    }
}

/* Find the <0xNN> token for a byte, or return -1. */
fn byte_token_id(model: ptr[u8], tok_table: ptr[u32],
                  tok_count: i64, b: u8) -> i64 {
    var name: [u8; 7] = {60, 48, 120, 0, 0, 62, 0};
    var hi = (b >> 4) as i64;
    var lo = (b & 15) as i64;
    if (hi < 10) { name[3] = (48 + hi) as u8; }
    else { name[3] = (55 + hi) as u8; }
    if (lo < 10) { name[4] = (48 + lo) as u8; }
    else { name[4] = (55 + lo) as u8; }

    var tok: i64 = 0;
    while (tok < tok_count) {
        let toff = tok_table[tok] as i64;
        let tlen = read_u64(model, toff) as i64;
        if (tlen == 6) {
            var k: i64 = 0;
            var match: bool = true;
            while (k < 6) {
                if (read_u8(model, toff + 8 + k) != name[k]) {
                    match = false;
                    break;
                }
                k = k + 1;
            }
            if (match) { return tok; }
        }
        tok = tok + 1;
    }
    return -1;
}

/* BPE-encode one word or piece run into token IDs. */
fn bpe_encode_word(model: ptr[u8],
                   tok_table: ptr[u32], tok_count: i64,
                   merge_table: ptr[u32], merge_count: i64,
                   word_buf: ptr[u8], word_len: i64,
                   pieces_buf: ptr[u8],
                   pieces_len: ptr[u32],
                   out_ids: ptr[u32]) -> i64 {
    /* If merges are absent (this model has no tokenizer.ggml.merges),
       fall back to greedy longest-match against the vocab. For BPE-
       trained vocabularies this produces the same tokenisation as
       applying all merges in rank order, because a piece only exists
       in the vocab if it appeared as a merge result. */
    if (merge_count <= 0) {
        var n: i64 = 0;
        var pos: i64 = 0;
        while (pos < word_len) {
            var best_len: i64 = 0;
            var best_id: i64 = -1;

            var cand_len: i64 = word_len - pos;
            if (cand_len > 32) { cand_len = 32; }
            while (cand_len > 0) {
                var tok: i64 = 0;
                var found: bool = false;
                while (tok < tok_count) {
                    let toff = tok_table[tok] as i64;
                    let tlen = read_u64(model, toff) as i64;
                    if (tlen == cand_len) {
                        var k: i64 = 0;
                        var match: bool = true;
                        while (k < cand_len) {
                            if (read_u8(model, toff + 8 + k) != word_buf[pos + k]) {
                                match = false;
                                break;
                            }
                            k = k + 1;
                        }
                        if (match) {
                            best_len = cand_len;
                            best_id = tok;
                            found = true;
                            break;
                        }
                    }
                    tok = tok + 1;
                }
                if (found) { break; }
                cand_len = cand_len - 1;
            }

            if (best_id < 0) {
                let byte_id = byte_token_id(model, tok_table,
                                            tok_count,
                                            word_buf[pos]);
                if (byte_id >= 0) {
                    out_ids[n] = byte_id as u32;
                } else {
                    out_ids[n] = 0 as u32;
                }
                n = n + 1;
                pos = pos + 1;
            } else {
                out_ids[n] = best_id as u32;
                n = n + 1;
                pos = pos + best_len;
            }
        }
        return n;
    }

    /* Merge-based BPE path. Only reached if a merges list is loaded. */
    if (word_len > 256) { return 0; }
    var m_n: i64 = 0;
    var m_i: i64 = 0;
    while (m_i < word_len) {
        let lead = word_buf[m_i] as i64;
        var clen: i64 = 1;
        if (lead >= 0xF0) { clen = 4; }
        else if (lead >= 0xE0) { clen = 3; }
        else if (lead >= 0xC0) { clen = 2; }
        if (m_i + clen > word_len) { clen = 1; }
        var q: i64 = 0;
        while (q < clen) {
            pieces_buf[m_n * 256 + q] = word_buf[m_i + q];
            q = q + 1;
        }
        pieces_len[m_n] = clen as u32;
        m_n = m_n + 1;
        m_i = m_i + clen;
    }

    var progress: bool = true;
    while (progress) {
        progress = false;
        var m: i64 = 0;
        while (m < merge_count) {
            let moff = merge_table[m] as i64;
            let mlen = read_u64(model, moff) as i64;
            let mstr = moff + 8;

            var space_at: i64 = -1;
            var kk: i64 = 0;
            while (kk < mlen) {
                if (read_u8(model, mstr + kk) == 32) {
                    space_at = kk;
                    break;
                }
                kk = kk + 1;
            }
            if (space_at < 0) { m = m + 1; continue; }

            let x_off = mstr;
            let x_len = space_at;
            let y_off = mstr + space_at + 1;
            let y_len = mlen - space_at - 1;

            var p: i64 = 0;
            var found_p: i64 = -1;
            while (p < m_n - 1) {
                let p1_len = pieces_len[p] as i64;
                let p2_len = pieces_len[p+1] as i64;
                if (piece_eq(model, x_off, x_len, pieces_buf, p * 256, p1_len)
                        && piece_eq(model, y_off, y_len, pieces_buf,
                                    (p+1) * 256, p2_len)) {
                    found_p = p;
                    break;
                }
                p = p + 1;
            }
            if (found_p < 0) { m = m + 1; continue; }

            let dst_base = found_p * 256;
            let src_base = (found_p + 1) * 256;
            let dst_off = pieces_len[found_p] as i64;
            let src_len = pieces_len[found_p + 1] as i64;
            if (dst_off + src_len > 256) { m = m + 1; continue; }
            var q: i64 = 0;
            while (q < src_len) {
                pieces_buf[dst_base + dst_off + q] = pieces_buf[src_base + q];
                q = q + 1;
            }
            pieces_len[found_p] = (dst_off + src_len) as u32;

            var r: i64 = found_p + 1;
            while (r < m_n - 1) {
                var q2: i64 = 0;
                while (q2 < 256) {
                    pieces_buf[r * 256 + q2] = pieces_buf[(r+1) * 256 + q2];
                    q2 = q2 + 1;
                }
                pieces_len[r] = pieces_len[r + 1];
                r = r + 1;
            }
            m_n = m_n - 1;
            progress = true;
            break;
        }
    }

    var t: i64 = 0;
    while (t < m_n) {
        let piece_len = pieces_len[t] as i64;
        var id: i64 = -1;
        var tok: i64 = 0;
        while (tok < tok_count) {
            let toff = tok_table[tok] as i64;
            let tlen = read_u64(model, toff) as i64;
            if (tlen == piece_len) {
                let tstr = toff + 8;
                if (piece_eq(model, tstr, tlen, pieces_buf,
                             t * 256, piece_len)) {
                    id = tok;
                    break;
                }
            }
            tok = tok + 1;
        }
        if (id < 0) {
            id = 0;
        }
        out_ids[t] = id as u32;
        t = t + 1;
    }
    return m_n;
}

/* Return true when the GGUF tokenizer model is gpt2. */
fn model_is_gpt2(model: ptr[u8]) -> bool {
    let kc = read_u64(model, 16);
    let off = find_kv(model, 24, kc, "tokenizer.ggml.model");
    if (off < 0) { return false; }
    let len = read_u64(model, off) as i64;
    if (len != 4) { return false; }
    return read_u8(model, off + 8) == 103 as u8
        && read_u8(model, off + 9) == 112 as u8
        && read_u8(model, off + 10) == 116 as u8
        && read_u8(model, off + 11) == 50 as u8;
}

/* Return true when a byte is printable in the GPT-2 byte map. */
fn gpt2_printable(b: i64) -> bool {
    return (b >= 33 && b <= 126) || (b >= 161 && b <= 172)
        || (b >= 174 && b <= 255);
}

/* Map a byte to its GPT-2 byte-level Unicode codepoint. */
fn gpt2_codepoint(b: i64) -> i64 {
    if (gpt2_printable(b)) { return b; }
    var n: i64 = 0;
    var x: i64 = 0;
    while (x < b) {
        if (!gpt2_printable(x)) { n = n + 1; }
        x = x + 1;
    }
    return 256 + n;
}

/* Append a Unicode codepoint encoded as UTF-8. */
fn append_utf8(cp: i64, buf: ptr[u8], pos: i64) -> i64 {
    if (cp < 0x80) {
        buf[pos] = cp as u8;
        return pos + 1;
    }
    if (cp < 0x800) {
        buf[pos] = (0xC0 | (cp >> 6)) as u8;
        buf[pos + 1] = (0x80 | (cp & 0x3F)) as u8;
        return pos + 2;
    }
    buf[pos] = (0xE0 | (cp >> 12)) as u8;
    buf[pos + 1] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
    buf[pos + 2] = (0x80 | (cp & 0x3F)) as u8;
    return pos + 3;
}

/* Encode text with the GPT-2 byte-level BPE tokenizer. */
fn encode_prompt_gpt2(model: ptr[u8],
                      tok_table: ptr[u32], tok_count: i64,
                      merge_table: ptr[u32], merge_count: i64,
                      text_buf: ptr[u8], text_start: i64, text_end: i64,
                      out_ids: ptr[u32]) -> i64 {
    let mapped = alloc([u8; 512]) as ptr[u8];
    let pieces_buf = alloc([u8; 65536]) as ptr[u8];
    let pieces_len = alloc([u32; 256]) as ptr[u32];
    let temp_ids = alloc([u32; 256]) as ptr[u32];
    var n: i64 = 0;
    var i: i64 = text_start;
    while (i < text_end) {
        let b = read_u8(text_buf, i) as i64;
        n = append_utf8(gpt2_codepoint(b), mapped, n);
        i = i + 1;
    }
    let np = bpe_encode_word(model, tok_table, tok_count,
                             merge_table, merge_count,
                             mapped, n, pieces_buf, pieces_len, temp_ids);
    var j: i64 = 0;
    while (j < np) {
        out_ids[j] = temp_ids[j];
        j = j + 1;
    }
    return np;
}

/* Choose GPT-2 or SentencePiece prompt encoding. */
fn encode_prompt_dispatch(model: ptr[u8],
                          tok_table: ptr[u32], tok_count: i64,
                          merge_table: ptr[u32], merge_count: i64,
                          text_buf: ptr[u8], text_start: i64, text_end: i64,
                          out_ids: ptr[u32]) -> i64 {
    if (model_is_gpt2(model)) {
        return encode_prompt_gpt2(model, tok_table, tok_count,
                                  merge_table, merge_count,
                                  text_buf, text_start, text_end, out_ids);
    }
    return encode_prompt(model, tok_table, tok_count,
                         merge_table, merge_count,
                         text_buf, text_start, text_end, out_ids);
}

/* Encode SentencePiece-style words with BPE or greedy fallback. */
fn encode_prompt(model: ptr[u8],
                 tok_table: ptr[u32], tok_count: i64,
                 merge_table: ptr[u32], merge_count: i64,
                 text_buf: ptr[u8], text_start: i64, text_end: i64,
                 out_ids: ptr[u32]) -> i64 {
    let word_buf = alloc([u8; 512]) as ptr[u8];
    let pieces_buf = alloc([u8; 65536]) as ptr[u8];
    let pieces_len = alloc([u32; 256]) as ptr[u32];
    let temp_ids = alloc([u32; 256]) as ptr[u32];

    var total: i64 = 0;
    var word_len: i64 = 0;
    var i: i64 = text_start;

    while (i <= text_end) {
        let c = read_u8(text_buf, i);
        if (i == text_end || c == 32 || c == 10 || c == 13) {
            if (word_len > 0) {
                /* Prepend ▁ = E2 96 81 */
                let full_buf = alloc([u8; 516]) as ptr[u8];
                full_buf[0] = 0xE2 as u8;
                full_buf[1] = 0x96 as u8;
                full_buf[2] = 0x81 as u8;
                var w: i64 = 0;
                while (w < word_len) {
                    full_buf[3 + w] = word_buf[w];
                    w = w + 1;
                }
                let np = bpe_encode_word(model, tok_table, tok_count,
                                          merge_table, merge_count,
                                          full_buf, word_len + 3,
                                          pieces_buf, pieces_len, temp_ids);
                var j: i64 = 0;
                while (j < np) {
                    out_ids[total + j] = temp_ids[j];
                    j = j + 1;
                }
                total = total + np;
                word_len = 0;
            }
            i = i + 1;
        } else {
            word_buf[word_len] = c;
            word_len = word_len + 1;
            i = i + 1;
        }
    }
    return total;
}

/* Parse a quoted argument into a bounded byte buffer. */
fn parse_quoted(text: str, start: i64, out_buf: ptr[u8],
                max_len: i64) -> i64 {
    var i = start;
    while (text[i] == ' ') { i = i + 1; }
    if (text[i] != '"') { return -1; }
    i = i + 1;
    var n: i64 = 0;
    while (text[i] != '"' && text[i] != '\0') {
        if (n >= max_len - 1) { return -1; }
        out_buf[n] = text[i] as u8;
        n = n + 1;
        i = i + 1;
    }
    if (text[i] == '"') {
        out_buf[n] = 0 as u8;
        return i + 1;
    }
    return -1;
}

/* Copy n bytes between line or history buffers. */
fn line_copy(dst: ptr[u8], src: ptr[u8], n: i64) -> void {
    var i: i64 = 0;
    while (i < n) {
        dst[i] = src[i];
        i = i + 1;
    }
}

/* Compare two byte buffers of the given lengths. */
fn line_same(a: ptr[u8], a_len: i64, b: ptr[u8], b_len: i64) -> bool {
    if (a_len != b_len) { return false; }
    var i: i64 = 0;
    while (i < a_len) {
        if (a[i] != b[i]) { return false; }
        i = i + 1;
    }
    return true;
}

/* Print the normal REPL or chat prompt with context usage. */
fn print_prompt(chat: i32, used: i64, limit: i64) -> void {
    if (chat == 1) {
        print("you [{used}/{limit}]> ");
    } else {
        print("lepton> ");
    }
}

/* Redraw the prompt and line, then restore the cursor position. */
fn line_redraw(buf: ptr[u8], len: i64, cursor: i64,
               old_len: i64, chat: i32, used: i64, limit: i64) -> void {
    print("\r");
    lp_plat_set_color(0x0A as u8);
    print_prompt(chat, used, limit);
    lp_plat_set_color(0x0F as u8);
    var i: i64 = 0;
    while (i < len) {
        let c = buf[i] as char;
        print("{c}");
        i = i + 1;
    }
    var pad = old_len - len;
    while (pad > 0) {
        print(" ");
        pad = pad - 1;
    }
    var back = len - cursor;
    if (old_len > len) { back = back + (old_len - len); }
    while (back > 0) {
        lp_plat_cursor_left();
        back = back - 1;
    }
}

/* Add a line to the eight-entry history, suppressing duplicates. */
fn history_add(hist: ptr[u8], hist_len: ptr[u8], hist_n: i64,
               line: ptr[u8], len: i64) -> i64 {
    if (len <= 0) { return hist_n; }
    if (hist_n > 0) {
        let last = hist_n - 1;
        let last_off = last * 128;
        let last_len = hist_len[last] as i64;
        if (last_len == len) {
            var same: bool = true;
            var i: i64 = 0;
            while (i < len) {
                if (hist[last_off + i] != line[i]) {
                    same = false;
                    break;
                }
                i = i + 1;
            }
            if (same) { return hist_n; }
        }
    }

    if (hist_n >= 8) {
        var i: i64 = 0;
        while (i < 7) {
            line_copy(hist + i * 128, hist + (i + 1) * 128, 128);
            hist_len[i] = hist_len[i + 1];
            i = i + 1;
        }
        line_copy(hist + 7 * 128, line, len);
        hist_len[7] = len as u8;
        return 8;
    }

    line_copy(hist + hist_n * 128, line, len);
    hist_len[hist_n] = len as u8;
    return hist_n + 1;
}

/* Copy a history entry into the line buffer and return its length. */
fn history_load(hist: ptr[u8], hist_len: ptr[u8], idx: i64,
                line: ptr[u8]) -> i64 {
    let n = hist_len[idx] as i64;
    line_copy(line, hist + idx * 128, n);
    return n;
}

/* Return true when a string starts with the supplied buffer bytes. */
fn buf_prefix(s: str, buf: ptr[u8], n: i64) -> bool {
    var i: i64 = 0;
    while (i < n) {
        if (s[i] == '\0') { return false; }
        if (s[i] as u8 != buf[i]) { return false; }
        i = i + 1;
    }
    return true;
}

/* Complete a unique command prefix at the end of the line. */
fn complete_line(buf: ptr[u8], len: i64, cursor: i64) -> i64 {
    if (cursor != len || len <= 0) { return len; }
    var i: i64 = 0;
    while (i < len) {
        if (buf[i] == 32 as u8) { return len; }
        i = i + 1;
    }
    let cmds: [str; 20] = {
        "modules", "info", "config", "tensors", "embed", "forward",
        "fwdpos", "bench", "gqapair", "generate", "encode", "genprompt",
        "tensor", "matvec", "decodetok", "vocab", "reset", "reboot",
        "poweroff", "help"
    };
    var found: i64 = -1;
    var count: i64 = 0;
    for c in 0..20 {
        if (buf_prefix(cmds[c], buf, len)) {
            count = count + 1;
            found = c;
        }
    }
    if (count == 1) {
        var j = len;
        var k: i64 = len;
        while (cmds[found][k] != '\0') {
            if (j < 127) {
                buf[j] = cmds[found][k] as u8;
                j = j + 1;
            }
            k = k + 1;
        }
        return j;
    }
    return len;
}

/* Append decoded text to the stop tail, normalizing space markers. */
fn tail_append(tail: ptr[u8], tail_len: i64, text: str,
               max_len: i64) -> i64 {
    /* Normalize the sentencepiece marker U+2581 to a plain space so
       user-facing stop strings match decoded text. */
    var n: i64 = 0;
    var i: i64 = 0;
    while (text[i] != '\0') {
        if (text[i] as u8 == 0xE2 as u8
                && text[i + 1] as u8 == 0x96 as u8
                && text[i + 2] as u8 == 0x81 as u8) {
            i = i + 3;
        } else if (text[i] as u8 == 0xC4 as u8
                && text[i + 1] as u8 == 0xA0 as u8) {
            i = i + 2;
        } else {
            i = i + 1;
        }
        n = n + 1;
    }
    if (n >= max_len) { n = max_len; }
    var len = tail_len;
    if (len + n > max_len) {
        let drop = len + n - max_len;
        var d: i64 = 0;
        while (d < len - drop) {
            tail[d] = tail[d + drop];
            d = d + 1;
        }
        len = len - drop;
    }
    var j: i64 = 0;
    var outn: i64 = 0;
    while (outn < n && text[j] != '\0') {
        if (text[j] as u8 == 0xE2 as u8
                && text[j + 1] as u8 == 0x96 as u8
                && text[j + 2] as u8 == 0x81 as u8) {
            tail[len + outn] = 32 as u8;
            j = j + 3;
        } else if (text[j] as u8 == 0xC4 as u8
                && text[j + 1] as u8 == 0xA0 as u8) {
            tail[len + outn] = 32 as u8;
            j = j + 2;
        } else {
            tail[len + outn] = text[j] as u8;
            j = j + 1;
        }
        outn = outn + 1;
    }
    return len + outn;
}

/* Return true when the tail ends with the configured stop sequence. */
fn stop_match(tail: ptr[u8], tail_len: i64,
              stop: ptr[u8], stop_len: i64) -> bool {
    if (stop_len <= 0 || tail_len < stop_len) { return false; }
    var i: i64 = 0;
    while (i < stop_len) {
        if (tail[tail_len - stop_len + i] != stop[i]) { return false; }
        i = i + 1;
    }
    return true;
}

/* Poll the keyboard and report Ctrl+C without consuming normal input. */
fn generation_cancelled() -> bool {
    lp_plat_input_poll();
    return lp_plat_input_cancel_pending() != 0 as u32;
}

/* Encode a text slice and append its token IDs to the output. */
fn append_encoded(model: ptr[u8], tok_table: ptr[u32], tok_count: i64,
                  merge_table: ptr[u32], merge_count: i64,
                  text_buf: ptr[u8], start: i64, end: i64,
                  out: ptr[u32], pos: i64, max_pos: i64) -> i64 {
    let tmp = alloc([u32; 256]) as ptr[u32];
    let n = encode_prompt_dispatch(model, tok_table, tok_count,
                                   merge_table, merge_count,
                                   text_buf, start, end, tmp);
    var i: i64 = 0;
    var p = pos;
    while (i < n && p < max_pos) {
        out[p] = tmp[i];
        p = p + 1;
        i = i + 1;
    }
    return p;
}

/* Copy a string into a segment buffer, optionally adding a newline. */
fn ask_text(seg: ptr[u8], text: str, extra_nl: bool) -> i64 {
    var n: i64 = 0;
    while (text[n] != '\0') {
        seg[n] = text[n] as u8;
        n = n + 1;
    }
    if (extra_nl) {
        seg[n] = 10 as u8;
        n = n + 1;
    }
    return n;
}

/* Boot the kernel, run self-checks, and start the interactive REPL. */
fn main() {
    lp_plat_serial_init();
    lp_plat_console_init();

    /* Place the heap 1 MB after the loaded model and bound it by the
       Multiboot memory map. Cap at 64 MB; require at least 8 MB. */
    var heap_addr: u64 = lp_plat_heap_start();
    var heap_size: u64 = lp_plat_heap_size();
    var platform_heap: i32 = 0;
    if (heap_addr != 0 as u64 && heap_size >= 8388608 as u64) {
        platform_heap = 1;
    } else {
        heap_addr = 16777216 as u64;
        if (lp_plat_module_count() > 0 as u32) {
            heap_addr = lp_plat_module_end(0 as u32) + 1048576 as u64;
        }
        heap_addr = (heap_addr + 4095 as u64) & 0xFFFFF000 as u64;
        let ram_end = lp_plat_memory_end();
        var heap_end = ram_end - 1048576 as u64;
        if (ram_end == 0 as u64) { heap_end = 134217728 as u64 - 1048576 as u64; }
        if (heap_end <= heap_addr || heap_end - heap_addr < 8388608 as u64) {
            println("FATAL: not enough RAM for the kernel heap");
            while (true) { lp_plat_halt(); }
        }
        heap_size = heap_end - heap_addr;
        if (heap_size > 67108864 as u64) { heap_size = 67108864 as u64; }
    }
    lp_alloc_init(heap_addr as ptr[u8], heap_size);
    println("[0] Heap: {heap_size} bytes at {heap_addr} (platform {platform_heap})");
    if (lp_plat_module_count() > 0 as u32) {
        println("    model at {lp_plat_module_start(0 as u32)} bytes {lp_plat_module_size(0 as u32)}");
    }
    if (lp_plat_kv_start() != 0 as u64) {
        println("    kv at {lp_plat_kv_start()} bytes {lp_plat_kv_size()}");
    }

    println("Lepton OS kernel");
    println("");

    /* ---- 1. FPU / SSE verification ---- */
    println("[1] FPU / SSE");
    let s = sqrt(2.0);
    println("    sqrt(2) = {s}");
    let e = exp(1.0);
    println("    exp(1)  = {e}");
    let t = tanh(1.0);
    println("    tanh(1) = {t}");
    println("");

    /* ---- 2. Fixed-point arithmetic ---- */
    println("[2] Fixed-point (q15)");
    let a = 0.5 as q15;
    let b = 0.25 as q15;
    let c = a + b;
    println("    0.5 + 0.25 = {c}");
    let d = a * b;
    println("    0.5 * 0.25 = {d}");
    println("");

    /* ---- 3. Heap allocation + matvec ---- */
    println("[3] Heap + matvec");
    let m = alloc([f32; 16]);
    for i in 0..16 {
        m[i] = 0.0f;
    }
    m[0]  = 2.0f;
    m[5]  = 3.0f;
    m[10] = 4.0f;
    m[15] = 5.0f;
    let v = [1.0f, 1.0f, 1.0f, 1.0f];
    let r = matvec4(m, v);
    println("    diag[2,3,4,5] * ones = {r[0]} {r[1]} {r[2]} {r[3]}");
    println("");

    /* ---- 4. Compute pi via Leibniz series ---- */
    println("[4] Computing pi (Leibniz, 10000 terms)");
    var pi = 0.0;
    for k in 0..10000 {
        let kf = k as f64;
        let term = 1.0 / (2.0 * kf + 1.0);
        if (k % 2 == 0) {
            pi = pi + term;
        } else {
            pi = pi - term;
        }
    }
    pi = pi * 4.0;
    println("    pi = {pi}");
    println("");

    /* ---- 5. ASCII circle drawn with real FPU comparisons ---- */
    println("[5] ASCII circle (FPU distance checks)");
    for row in 0..15 {
        for col in 0..40 {
            let x = (col as f64 - 20.0) / 10.0;
            let y = (row as f64 - 7.5) / 6.0;
            let dist = sqrt(x * x + y * y);
            if (dist < 1.0) {
                print("#");
            } else if (dist < 1.1) {
                print(".");
            } else {
                print(" ");
            }
        }
        println("");
    }
    println("");
    println("done.");

    println("[5a] FPU check: sqrt(2) = {sqrt(2.0)}");

    /* ---- 6. Boot banner "LEPTON OS" from a 5x7 bitmap font ---- */
    println("[6] Boot banner");
    let font = alloc([u8; 63]);

    /* L */
    font[0]  = 0x10 as u8;  font[1]  = 0x10 as u8;  font[2]  = 0x10 as u8;
    font[3]  = 0x10 as u8;  font[4]  = 0x10 as u8;  font[5]  = 0x10 as u8;
    font[6]  = 0x1F as u8;

    /* E */
    font[7]  = 0x1F as u8;  font[8]  = 0x10 as u8;  font[9]  = 0x10 as u8;
    font[10] = 0x1E as u8;  font[11] = 0x10 as u8;  font[12] = 0x10 as u8;
    font[13] = 0x1F as u8;

    /* P */
    font[14] = 0x1E as u8;  font[15] = 0x11 as u8;  font[16] = 0x11 as u8;
    font[17] = 0x1E as u8;  font[18] = 0x10 as u8;  font[19] = 0x10 as u8;
    font[20] = 0x10 as u8;

    /* T */
    font[21] = 0x1F as u8;  font[22] = 0x04 as u8;  font[23] = 0x04 as u8;
    font[24] = 0x04 as u8;  font[25] = 0x04 as u8;  font[26] = 0x04 as u8;
    font[27] = 0x04 as u8;

    /* O */
    font[28] = 0x0E as u8;  font[29] = 0x11 as u8;  font[30] = 0x11 as u8;
    font[31] = 0x11 as u8;  font[32] = 0x11 as u8;  font[33] = 0x11 as u8;
    font[34] = 0x0E as u8;

    /* N */
    font[35] = 0x11 as u8;  font[36] = 0x19 as u8;  font[37] = 0x15 as u8;
    font[38] = 0x13 as u8;  font[39] = 0x11 as u8;  font[40] = 0x11 as u8;
    font[41] = 0x11 as u8;

    /* space (all zeros) */
    for i in 42..49 { font[i] = 0 as u8; }

    /* O */
    font[49] = 0x0E as u8;  font[50] = 0x11 as u8;  font[51] = 0x11 as u8;
    font[52] = 0x11 as u8;  font[53] = 0x11 as u8;  font[54] = 0x11 as u8;
    font[55] = 0x0E as u8;

    /* S */
    font[56] = 0x0F as u8;  font[57] = 0x10 as u8;  font[58] = 0x10 as u8;
    font[59] = 0x0E as u8;  font[60] = 0x01 as u8;  font[61] = 0x01 as u8;
    font[62] = 0x1E as u8;

    /* Render: for each row, for each of the 9 glyphs, for each of 5 columns. */
    for row in 0..7 {
        for letter in 0..9 {
            let bits = font[letter * 7 + row] as i64;
            var mask: i64 = 16;
            for col in 0..5 {
                if ((bits & mask) != 0) {
                    print("#");
                } else {
                    print(" ");
                }
                mask = mask >> 1;
            }
            print(" ");
        }
        println("");
    }
    println("");

    println("");

    /* ---- 7. Interrupts + interactive shell ---- */
    var active_cfg = default_model_config();
    if (lp_plat_module_count() > 0 as u32) {
        let boot_cfg = model_config(lp_plat_module_start(0 as u32) as ptr[u8]);
        if (config_allocatable(boot_cfg)) {
            active_cfg = boot_cfg;
        } else {
            println("  warning: model config does not fit; using default buffers");
        }
    }

    var wide = active_cfg.n_embd;
    if (active_cfg.n_ff > wide) { wide = active_cfg.n_ff; }
    let scratch_bytes = alloc_or_panic(active_cfg.n_embd * wide * 4);
    let tok_table = alloc_or_panic(active_cfg.vocab_size * 4) as ptr[u32];
    var tok_count: i64 = -1;
    let act_floats = 10 * active_cfg.n_embd + 3 * active_cfg.n_ff
                   + active_cfg.max_seq;
    let activation_buf = alloc_or_panic(act_floats * 4) as ptr[f32];
    let kv_floats = active_cfg.n_layer * active_cfg.max_seq
                  * (active_cfg.n_head_kv * active_cfg.head_dim);
    let kv_bytes = kv_floats * 4;
    let kv_region = lp_plat_kv_start();
    let kv_region_size = lp_plat_kv_size();
    var kv_k_buf: ptr[f32] = 0 as ptr[f32];
    var kv_v_buf: ptr[f32] = 0 as ptr[f32];
    if (kv_region != 0 as u64 && kv_region_size >= (kv_bytes * 2) as u64) {
        kv_k_buf = kv_region as ptr[f32];
        kv_v_buf = (kv_region + kv_bytes as u64) as ptr[f32];
    } else {
        kv_k_buf = alloc_or_panic(kv_bytes) as ptr[f32];
        kv_v_buf = alloc_or_panic(kv_bytes) as ptr[f32];
    }
    let rope_len = active_cfg.head_dim / 2;
    let rope_freqs = alloc_or_panic(rope_len * 8) as ptr[f64];
    let logits_buf = alloc_or_panic(active_cfg.vocab_size * 4) as ptr[f32];
    let merge_table = alloc_or_panic(65536 * 4) as ptr[u32];
    var merge_count: i64 = -1;
    build_rope_freqs(rope_freqs, active_cfg.head_dim, active_cfg.rope_base);
    println("[7] Enabling interrupts");
    lp_plat_interrupts_init();
    println("    timer at 100 Hz, keyboard ready");
    println("    commands: modules, info, config, tensors, embed, forward, fwdpos, q4ktest, bench [N], gqapair, generate [T] [K] [N], encode, genprompt, ask [n], chat, keytest, stop, mem, selftest, tensor, matvec, decodetok, vocab, reset, reboot, poweroff, clear, filetest, help");
    println("");

    var line_buf = alloc([u8; 128]) as ptr[u8];
    var line_len: i64 = 0;
    var cursor: i64 = 0;
    let history_buf = alloc([u8; 1024]) as ptr[u8];
    let history_len = alloc([u8; 8]) as ptr[u8];
    var history_n: i64 = 0;
    var history_pos: i64 = 0;
    let stop_buf = alloc([u8; 64]) as ptr[u8];
    var stop_len: i64 = 0;
    var ask_prefix_valid: i32 = 0;
    var ask_prefix_len: i64 = 0;
    var chat_mode: i32 = 0;
    let chat_ids = alloc([u32; 512]) as ptr[u32];
    var chat_len: i64 = 0;
    var chat_kv_len: i64 = 0;
    var chat_prefix_len: i64 = 0;
    var chat_turn_count: i64 = 0;
    let chat_turn_start = alloc([i64; 64]) as ptr[i64];
    var chat_ims: i64 = -1;
    var chat_ime: i64 = -1;

    lp_plat_set_color(0x0A as u8);
    print_prompt(0 as i32, 0 as i64, 0 as i64);
    lp_plat_set_color(0x0F as u8);
    while (true) {
        lp_plat_input_poll();
        lp_plat_halt();
        lp_plat_input_poll();
        let ev = lp_plat_input_read();
        if (ev == 0) { continue; }

        if (ev == 0x10A) {          /* PageUp */
            lp_plat_page_up();
            continue;
        }
        if (ev == 0x10B) {          /* PageDown */
            lp_plat_page_down();
            continue;
        }
        if (ev == 0x100) {          /* Up */
            if (history_n > 0 && history_pos > 0) {
                let old_len = line_len;
                history_pos = history_pos - 1;
                line_len = history_load(history_buf, history_len,
                                        history_pos, line_buf);
                cursor = line_len;
                line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
            }
            continue;
        }
        if (ev == 0x101) {          /* Down */
            if (history_pos < history_n) {
                let old_len = line_len;
                history_pos = history_pos + 1;
                if (history_pos == history_n) {
                    line_len = 0;
                    cursor = 0;
                } else {
                    line_len = history_load(history_buf, history_len,
                                            history_pos, line_buf);
                    cursor = line_len;
                }
                line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
            }
            continue;
        }
        if (ev == 0x102) {          /* Left */
            if (cursor > 0) {
                cursor = cursor - 1;
                lp_plat_cursor_left();
            }
            continue;
        }
        if (ev == 0x103) {          /* Right */
            if (cursor < line_len) {
                cursor = cursor + 1;
                lp_plat_cursor_right();
            }
            continue;
        }
        if (ev == 0x104) {          /* Home */
            while (cursor > 0) {
                cursor = cursor - 1;
                lp_plat_cursor_left();
            }
            continue;
        }
        if (ev == 0x105) {          /* End */
            while (cursor < line_len) {
                cursor = cursor + 1;
                lp_plat_cursor_right();
            }
            continue;
        }
        if (ev == 0x106) {          /* Delete */
            if (cursor < line_len) {
                let old_len = line_len;
                var i = cursor;
                while (i < line_len - 1) {
                    line_buf[i] = line_buf[i + 1];
                    i = i + 1;
                }
                line_len = line_len - 1;
                line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
                history_pos = history_n;
            }
            continue;
        }
        if (ev == 0x107) {          /* Tab */
            let old_len = line_len;
            let nl = complete_line(line_buf, line_len, cursor);
            if (nl > line_len) {
                line_len = nl;
                cursor = nl;
                line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
            }
            continue;
        }
        if (ev == 0x108) {          /* Ctrl+C */
            print("^C");
            println("");
            line_len = 0;
            cursor = 0;
            history_pos = history_n;
            lp_plat_set_color(0x0A as u8);
            print_prompt(chat_mode, chat_len, active_cfg.max_seq);
            lp_plat_set_color(0x0F as u8);
            continue;
        }
        if (ev == 0x109) {          /* Ctrl+L */
            lp_plat_clear_screen();
            line_redraw(line_buf, line_len, cursor, line_len, chat_mode, chat_len, active_cfg.max_seq);
            continue;
        }

        if (ev < 0x100) {
            let ch = ev as u8;
            if (ch == 8 as u8 || ch == 127 as u8) {
                if (cursor == line_len && line_len > 0) {
                    let bs = 8 as char;
                    print("{bs} {bs}");
                    line_len = line_len - 1;
                    cursor = cursor - 1;
                    history_pos = history_n;
                } else if (cursor > 0) {
                    let old_len = line_len;
                    var i = cursor - 1;
                    while (i < line_len - 1) {
                        line_buf[i] = line_buf[i + 1];
                        i = i + 1;
                    }
                    line_len = line_len - 1;
                    cursor = cursor - 1;
                    line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
                    history_pos = history_n;
                }
            } else if (ch == 10 as u8 || ch == 13 as u8) {
                println("");
                history_n = history_add(history_buf, history_len,
                                        history_n, line_buf, line_len);
                history_pos = history_n;
                let cmd_mark = alloc_mark();
                let text = read_str(line_buf, 0, line_len);
                if (chat_mode == 1) {
                    if (starts_with(text, "/exit")) {
                        chat_mode = 0;
                        chat_kv_len = 0;
                        ask_prefix_valid = 0;
                        println("  left chat mode");
                    } else if (starts_with(text, "/new")) {
                        let cm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let cc = model_config(cm);
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                       cc.n_layer, cc.max_seq,
                                       cc.n_head_kv * cc.head_dim);
                        chat_len = chat_prefix_len;
                        chat_kv_len = 0;
                        chat_turn_count = 0;
                        if (prefill_tokens(cm, cc, chat_ids, 0 as i64,
                                           chat_len, scratch_bytes as ptr[f32],
                                           kv_k_buf, kv_v_buf,
                                           rope_freqs, logits_buf)) {
                            chat_kv_len = chat_len;
                            println("  new conversation; ctx {chat_len}/{cc.max_seq}");
                        } else {
                            println("  could not rebuild the system prefix");
                        }
                    } else if (starts_with(text, "/ctx")) {
                        println("  ctx {chat_len}/{active_cfg.max_seq} | turns {chat_turn_count} | cached {chat_kv_len}");
                    } else if (starts_with(text, "/help")) {
                        println("  /new  clear the conversation");
                        println("  /ctx  show context and turn usage");
                        println("  /exit leave chat mode; Ctrl+C cancels generation");
                    } else {
                        let cm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let cc = model_config(cm);
                        let budget = cc.max_seq - 64;

                        /* Drop whole oldest turns until the new question fits. */
                        var dropped: i32 = 0;
                        while (chat_turn_count > 0
                               && chat_len + line_len + 48 > budget) {
                            var drop_to = chat_len;
                            if (chat_turn_count > 1) {
                                drop_to = chat_turn_start[1];
                            }
                            let first = chat_turn_start[0];
                            let delta = drop_to - first;
                            var si = drop_to;
                            while (si < chat_len) {
                                chat_ids[si - delta] = chat_ids[si];
                                si = si + 1;
                            }
                            chat_len = chat_len - delta;
                            var ti: i64 = 1;
                            while (ti < chat_turn_count) {
                                chat_turn_start[ti - 1] = chat_turn_start[ti] - delta;
                                ti = ti + 1;
                            }
                            chat_turn_count = chat_turn_count - 1;
                            dropped = 1;
                        }

                        if (dropped == 1) {
                            println("  context full; dropped oldest turn; rebuilding...");
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           cc.n_layer, cc.max_seq,
                                           cc.n_head_kv * cc.head_dim);
                            let rb0 = lp_plat_ticks();
                            if (prefill_tokens(cm, cc, chat_ids, 0 as i64,
                                               chat_len, scratch_bytes as ptr[f32],
                                               kv_k_buf, kv_v_buf,
                                               rope_freqs, logits_buf)) {
                                chat_kv_len = chat_len;
                                let rb1 = lp_plat_ticks();
                                println("  rebuild: {(rb1 - rb0) as i64 * 10} ms");
                            } else {
                                println("  context rebuild failed");
                            }
                        }

                        if (chat_len + line_len + 48 > cc.max_seq) {
                            println("  question is too long for the remaining context");
                        } else {
                            let old_len = chat_len;
                            let turn_index = chat_turn_count;
                            chat_turn_start[turn_index] = old_len;
                            chat_ids[chat_len] = chat_ims as u32;
                            chat_len = chat_len + 1;
                            let seg = alloc([u8; 256]) as ptr[u8];
                            let ur = ask_text(seg, "user", true);
                            chat_len = append_encoded(cm, tok_table, tok_count,
                                                      merge_table, merge_count,
                                                      seg, 0 as i64, ur,
                                                      chat_ids, chat_len, 512);
                            chat_len = append_encoded(cm, tok_table, tok_count,
                                                      merge_table, merge_count,
                                                      line_buf, 0 as i64, line_len,
                                                      chat_ids, chat_len, 512);
                            chat_ids[chat_len] = chat_ime as u32;
                            chat_len = chat_len + 1;
                            let nl = ask_text(seg, "", true);
                            chat_len = append_encoded(cm, tok_table, tok_count,
                                                      merge_table, merge_count,
                                                      seg, 0 as i64, nl,
                                                      chat_ids, chat_len, 512);
                            chat_ids[chat_len] = chat_ims as u32;
                            chat_len = chat_len + 1;
                            let ar = ask_text(seg, "assistant", true);
                            chat_len = append_encoded(cm, tok_table, tok_count,
                                                      merge_table, merge_count,
                                                      seg, 0 as i64, ar,
                                                      chat_ids, chat_len, 512);
                            println("  prefilling {chat_len - chat_kv_len} tokens...");
                            let pf0 = lp_plat_ticks();
                            if (!prefill_tokens(cm, cc, chat_ids, chat_kv_len,
                                                chat_len - chat_kv_len,
                                                scratch_bytes as ptr[f32],
                                                kv_k_buf, kv_v_buf,
                                                rope_freqs, logits_buf)) {
                                chat_len = old_len;
                                println("  chat prefill failed");
                            } else {
                                let pf1 = lp_plat_ticks();
                                chat_kv_len = chat_len;
                                chat_turn_count = chat_turn_count + 1;
                                println("  prefill: {(pf1 - pf0) as i64 * 10} ms");
                                print("lepton: ");
                                let at0 = lp_plat_ticks();
                                var ended: i32 = 0;
                                var ai: i64 = 0;
                                let answer_max: i64 = 48;
                                while (ai < answer_max && chat_len < cc.max_seq) {
                                    if (generation_cancelled()) { break; }
                                    let next = lp_sample(logits_buf,
                                                         cc.vocab_size as i32,
                                                         0.0f, 1);
                                    if (next as i64 == model_eos(cm) as i64
                                            || next as i64 == chat_ime) {
                                        let pos = chat_len;
                                        chat_ids[chat_len] = chat_ime as u32;
                                        chat_len = chat_len + 1;
                                        if (forward_token_at_pos(cm, cc,
                                                                 chat_ime, pos,
                                                                 scratch_bytes as ptr[f32],
                                                                 activation_buf,
                                                                 kv_k_buf, kv_v_buf,
                                                                 rope_freqs, logits_buf)) {
                                            chat_kv_len = chat_len;
                                        }
                                        ended = 1;
                                        break;
                                    }
                                    let st = decode_tok(cm, tok_table, tok_count, next);
                                    print_token(st);
                                    let pos = chat_len;
                                    chat_ids[chat_len] = next as u32;
                                    chat_len = chat_len + 1;
                                    ai = ai + 1;
                                    if (!forward_token_at_pos(cm, cc, next as i64,
                                                              pos,
                                                              scratch_bytes as ptr[f32],
                                                              activation_buf,
                                                              kv_k_buf, kv_v_buf,
                                                              rope_freqs, logits_buf)) {
                                        ended = 1;
                                        break;
                                    }
                                    chat_kv_len = chat_len;
                                }
                                if (ended == 0 && chat_len < cc.max_seq) {
                                    let pos = chat_len;
                                    chat_ids[chat_len] = chat_ime as u32;
                                    chat_len = chat_len + 1;
                                    if (forward_token_at_pos(cm, cc, chat_ime, pos,
                                                             scratch_bytes as ptr[f32],
                                                             activation_buf,
                                                             kv_k_buf, kv_v_buf,
                                                             rope_freqs, logits_buf)) {
                                        chat_kv_len = chat_len;
                                    }
                                }
                                /* Newline after the assistant turn, as required by ChatML. */
                                if (chat_len + 4 < cc.max_seq) {
                                    let oldn = chat_len;
                                    let nls = ask_text(seg, "", true);
                                    chat_len = append_encoded(cm, tok_table, tok_count,
                                                              merge_table, merge_count,
                                                              seg, 0 as i64, nls,
                                                              chat_ids, chat_len, 512);
                                    var np = oldn;
                                    while (np < chat_len) {
                                        if (!forward_token_at_pos(cm, cc,
                                                                  chat_ids[np] as i64,
                                                                  np,
                                                                  scratch_bytes as ptr[f32],
                                                                  activation_buf,
                                                                  kv_k_buf, kv_v_buf,
                                                                  rope_freqs, logits_buf)) {
                                            break;
                                        }
                                        np = np + 1;
                                    }
                                    chat_kv_len = chat_len;
                                }
                                let at1 = lp_plat_ticks();
                                println("");
                                println("  ctx {chat_len}/{cc.max_seq} | turns {chat_turn_count} | {ai} tok / {(at1 - at0) as i64 * 10} ms | heap {lp_heap_used() / 1048576}/{lp_heap_max() / 1048576} MB");
                            }
                        }
                    }
                } else if (starts_with(text, "modules")) {
                    let n = lp_plat_module_count();
                    println("  {n} module(s)");
                    for i in 0..(n as i64) {
                        let mbst = lp_plat_module_start(i as u32);
                        let mbsz = lp_plat_module_size(i as u32);
                        println("  [{i}] start={mbst} size={mbsz}");
                    }
                } else if (starts_with(text, "info")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let model = lp_plat_module_start(0 as u32) as ptr[u8];
                        let magic = read_u32(model, 0);
                        if (magic != 0x46554747 as u32) {
                            println("  not a GGUF file");
                        } else {
                            let ver = read_u32(model, 4);
                            let tc = read_u64(model, 8);
                            let kc = read_u64(model, 16);
                            println("  version = {ver}");
                            println("  tensors = {tc}");
                            println("  kv      = {kc}");
                        }
                    }
                } else if (starts_with(text, "tensor") && (text[6] == '\0' || text[6] == ' ')) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let model = lp_plat_module_start(0 as u32) as ptr[u8];
                        let kc = read_u64(model, 16);
                        let kv_end = skip_kv_block(model, 24, kc);
                        let ti = parse_tensor_info(model, kv_end);
                        println("  name_len = {ti.name_len}");
                        println("  n_dims   = {ti.n_dims}");
                        println("  dims     = {ti.dim0} x {ti.dim1}");
                        println("  type     = {ti.ggml_type}");
                        println("  elements = {tensor_element_count(ti)}");
                        println("  bytes    = {tensor_byte_size(ti)}");
                    }
                } else if (starts_with(text, "matvec")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let model = lp_plat_module_start(0 as u32) as ptr[u8];
                        let tc = read_u64(model, 8);
                        let kc = read_u64(model, 16);
                        let kv_end = skip_kv_block(model, 24, kc);
                        var info_end = kv_end;
                        for i in 0..(tc as i64) {
                            info_end = info_end + tensor_info_size(model, info_end);
                        }
                        let rem = info_end % 32;
                        var data_off = info_end;
                        if (rem != 0) {
                            data_off = info_end + (32 - rem);
                        }

                        let ti = parse_tensor_info(model, kv_end);
                        let ty = ti.ggml_type;
                        let dim0 = ti.dim0;
                        let cols = ti.dim1;
                        let total = tensor_element_count(ti);
                        let src = (model + (data_off + (ti.data_offset as i64))) as ptr[u8];
                        let dst = scratch_bytes as ptr[f32];

                        if (ty == 2 as u32) {
                            let nc = cols as i64;
                            /* Only dequantize the first 8 rows. */
                            var rows_to_do: i64 = 8;
                            if (dim0 < 8 as u64) {
                                rows_to_do = dim0 as i64;
                            }
                            let nb = (rows_to_do * nc) / 32;
                            dequant_q4_0_tensor(src, dst, nb);
                            println("  Q4_0, {dim0}x{cols}, {total} elements, {nb} blocks of first {rows_to_do} rows");
                            for row in 0..rows_to_do {
                                var acc = 0.0f;
                                for col in 0..nc {
                                    acc = acc + dst[(row as i64) * nc + col];
                                }
                                println("  row {row} = {acc}");
                            }
                        } else if (ty == 8 as u32) {
                            let nc = cols as i64;
                            var rows_to_do: i64 = 8;
                            if (dim0 < 8 as u64) {
                                rows_to_do = dim0 as i64;
                            }
                            let nb = (rows_to_do * nc) / 32;
                            dequant_q8_0_tensor(src, dst, nb);
                            println("  Q8_0, {dim0}x{cols}, {total} elements, {nb} blocks of first {rows_to_do} rows");
                            for row in 0..rows_to_do {
                                var acc = 0.0f;
                                for col in 0..nc {
                                    acc = acc + dst[(row as i64) * nc + col];
                                }
                                println("  row {row} = {acc}");
                            }
                        } else {
                            println("  type={ty} not supported");
                        }
                    }
                } else if (starts_with(text, "decodetok")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let tok_id = parse_int_at(text, 9);
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                            if (tok_count < 0) {
                                println("  no tokenizer.ggml.tokens in model");
                            } else {
                                println("  vocab size = {tok_count}");
                            }
                        }
                        if (tok_count > 0) {
                            if (tok_id < 0 || tok_id >= tok_count) {
                                println("  token id out of range");
                            } else {
                                let model = lp_plat_module_start(0 as u32) as ptr[u8];
                                let tokstr = decode_tok(model, tok_table, tok_count, tok_id as u32);
                                print("  [{tok_id}] '");
                                print_token(tokstr);
                                println("'");
                            }
                        }
                    }
                } else if (starts_with(text, "vocab")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        var a = parse_int_at(text, 5);
                        let a_end = parse_int_end(text, 5);
                        var b = parse_int_at(text, a_end);
                        if (b < a) { b = a; }
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                            if (tok_count < 0) {
                                println("  no tokenizer.ggml.tokens in model");
                            } else {
                                println("  vocab size = {tok_count}");
                            }
                        }
                        if (tok_count > 0) {
                            if (b >= tok_count) { b = tok_count - 1; }
                            if (a < 0) { a = 0; }
                            let model = lp_plat_module_start(0 as u32) as ptr[u8];
                            for n in a..(b + 1) {
                                let tokstr = decode_tok(model, tok_table, tok_count, n as u32);
                                print("  [{n}] '");
                                print_token(tokstr);
                                println("'");
                            }
                        }
                    }
                } else if (starts_with(text, "config")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let cm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let cfg = model_config(cm);
                        print_model_config(cfg);
                        let issue = config_issue(cfg);
                        if (issue != "") {
                            println("  inference = unsupported: {issue}");
                        } else if (!config_fits(cfg)) {
                            println("  inference = unsupported: workspace needs {config_memory_bytes(cfg)} bytes; budget is 62914560");
                        } else {
                            let qissue = model_quant_issue(cm);
                            if (qissue != "") {
                                println("  inference = unsupported: {qissue}");
                            } else {
                                println("  inference = supported");
                            }
                        }
                    }
                } else if (starts_with(text, "tensors") && (text[7] == '\0' || text[7] == ' ')) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let tm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let ttc = read_u64(tm, 8);
                        let tkc = read_u64(tm, 16);
                        let tstart = skip_kv_block(tm, 24, tkc);
                        var twalk: i64 = tstart;
                        var tidx: i64 = 0;
                        while (tidx < (ttc as i64)) {
                            let ti2 = parse_tensor_info(tm, twalk);
                            let nm = read_str(tm, ti2.name_offset, ti2.name_len as i64);
                            println("  [{tidx}] '{nm}' {ti2.dim0}x{ti2.dim1} type={ti2.ggml_type}");
                            twalk = twalk + tensor_info_size(tm, twalk);
                            tidx = tidx + 1;
                        }
                    }
                } else if (starts_with(text, "embed")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        let etok = parse_int_at(text, 5);
                        let em = lp_plat_module_start(0 as u32) as ptr[u8];
                        let etc = read_u64(em, 8);
                        let ekc = read_u64(em, 16);
                        let estart = skip_kv_block(em, 24, ekc);
                        var ewalk: i64 = estart;
                        var eidx: i64 = 0;
                        while (eidx < (etc as i64)) {
                            ewalk = ewalk + tensor_info_size(em, ewalk);
                            eidx = eidx + 1;
                        }
                        let erem = ewalk % 32;
                        var edata: i64 = ewalk;
                        if (erem != 0) {
                            edata = ewalk + (32 - erem);
                        }
                        let emb = tensor_by_name(em, estart, etc, "token_embd.weight");
                        if (emb.name_len == 0 as u64) {
                            println("  token_embd.weight not found");
                        } else {
                            let erow = scratch_bytes as ptr[f32];
                            if (!dequant_row_tensor(em, edata, emb, etok, erow)) {
                                println("  embed: unsupported token_embd type {emb.ggml_type}");
                            } else {
                                println("  token {etok}: '{decode_tok(em, tok_table, tok_count, etok as u32)}'");
                                println("  d[0]={erow[0]} d[1]={erow[1]} d[2]={erow[2]} d[3]={erow[3]}");
                            }
                        }
                    }
                } else if (starts_with(text, "forward")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        let fwd_model = lp_plat_module_start(0 as u32) as ptr[u8];
                        let fwd_cfg = model_config(fwd_model);
                        let fwd_buf = scratch_bytes as ptr[f32];
                        println("  running forward for token <s> (id 1)...");
                        ask_prefix_valid = 0;
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                       active_cfg.n_layer,
                                       active_cfg.max_seq,
                                       active_cfg.n_head_kv * active_cfg.head_dim);
                        if (forward_token_at_pos(fwd_model, fwd_cfg, 1, 0,
                                                 fwd_buf, activation_buf,
                                                 kv_k_buf, kv_v_buf,
                                                 rope_freqs, logits_buf)) {
                            let fwd_best = lp_argmax(logits_buf,
                                                     fwd_cfg.vocab_size as i32);
                            println("  predicted token = {fwd_best}");
                            let fwd_str = decode_tok(fwd_model, tok_table, tok_count,
                                                     fwd_best);
                            print("  '");
                            print_token(fwd_str);
                            println("'");
                        }
                    }
                } else if (starts_with(text, "qktest")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let km = lp_plat_module_start(0 as u32) as ptr[u8];
                        let kdata = model_data_start(km);
                        let ktc = read_u64(km, 8);
                        let kkc = read_u64(km, 16);
                        let kts = skip_kv_block(km, 24, kkc);
                        let kt = tensor_by_name(km, kts, ktc, "test.weight");
                        let kbuf = scratch_bytes as ptr[f32];
                        if (kt.ggml_type == 6 as u32) {
                            dequant_q5_0_block(km + kdata + (kt.data_offset as i64), kbuf);
                        } else if (kt.ggml_type == 7 as u32) {
                            dequant_q5_1_block(km + kdata + (kt.data_offset as i64), kbuf);
                        } else if (kt.ggml_type == 12 as u32) {
                            dequant_q4_k_block(km + kdata + (kt.data_offset as i64), kbuf);
                        } else if (kt.ggml_type == 13 as u32) {
                            dequant_q5_k_block(km + kdata + (kt.data_offset as i64), kbuf);
                        } else if (kt.ggml_type == 14 as u32) {
                            dequant_q6_k_block(km + kdata + (kt.data_offset as i64), kbuf);
                        } else {
                            println("  qktest: unsupported type {kt.ggml_type}");
                        }
                        var k_n: i64 = 256;
                        if (kt.ggml_type == 6 as u32 || kt.ggml_type == 7 as u32) {
                            k_n = 32;
                        }
                        var ksum: f32 = 0.0f;
                        for ki in 0..k_n { ksum = ksum + kbuf[ki]; }
                        let kx = (scratch_bytes + 1024) as ptr[f32];
                        let ky = (scratch_bytes + 2048) as ptr[f32];
                        for ki in 0..k_n { kx[ki] = ((ki % 7) - 3) as f32; }
                        if (!matvec_tensor(km, kdata, kt, kx, ky, 1, k_n)) {
                            println("  qktest: matvec failed");
                        } else {
                            println("  qk type={kt.ggml_type} sum={ksum} dot={ky[0]}");
                        }
                    }
                } else if (starts_with(text, "q4ktest")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let qm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let qdata = model_data_start(qm);
                        let qtc = read_u64(qm, 8);
                        let qkc = read_u64(qm, 16);
                        let qts = skip_kv_block(qm, 24, qkc);
                        let qt = tensor_by_name(qm, qts, qtc, "test.weight");
                        let qbuf = scratch_bytes as ptr[f32];
                        dequant_q4_k_block(qm + qdata + (qt.data_offset as i64), qbuf);
                        var qsum: f32 = 0.0f;
                        for qi in 0..256 { qsum = qsum + qbuf[qi]; }
                        let qx = (scratch_bytes + 1024) as ptr[f32];
                        let qy = (scratch_bytes + 2048) as ptr[f32];
                        for qi in 0..256 {
                            qx[qi] = ((qi % 7) - 3) as f32;
                        }
                        matvec_q4_k(qm, qdata, qt, qx, qy, 1, 256);
                        println("  q4k sum={qsum} dot={qy[0]}");
                    }
                } else if (starts_with(text, "bench")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let bn_m = lp_plat_module_start(0 as u32) as ptr[u8];
                        let bn_cfg = model_config(bn_m);
                        let bn_n_arg = parse_int_at(text, 5);
                        var bn_n: i64 = 8;
                        if (bn_n_arg > 0) { bn_n = bn_n_arg; }
                        if (bn_n > bn_cfg.max_seq) { bn_n = bn_cfg.max_seq; }
                        ask_prefix_valid = 0;
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                       active_cfg.n_layer,
                                       active_cfg.max_seq,
                                       active_cfg.n_head_kv * active_cfg.head_dim);
                        let bn_t0 = lp_plat_ticks();
                        var bn_ok: i32 = 1;
                        var bn_i: i64 = 0;
                        while (bn_i < bn_n) {
                            if (!forward_token_at_pos(bn_m, bn_cfg, 1,
                                                      bn_i,
                                                      scratch_bytes as ptr[f32],
                                                      activation_buf,
                                                      kv_k_buf, kv_v_buf,
                                                      rope_freqs, logits_buf)) {
                                bn_ok = 0;
                                break;
                            }
                            bn_i = bn_i + 1;
                            if ((bn_i & 3) == 0) { print("."); }
                        }
                        let bn_t1 = lp_plat_ticks();
                        println("");
                        if (bn_ok == 1) {
                            let bn_ms = (bn_t1 - bn_t0) as i64 * 10;
                            let bn_per = bn_ms as f64 / bn_n as f64;
                            println("  bench: {bn_n} tokens in {bn_ms} ms ({bn_per} ms/token)");
                        }
                    }
                } else if (starts_with(text, "gqapair")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let gp_m = lp_plat_module_start(0 as u32) as ptr[u8];
                        let gp_cfg = model_config(gp_m);
                        ask_prefix_valid = 0;
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                       active_cfg.n_layer,
                                       active_cfg.max_seq,
                                       active_cfg.n_head_kv * active_cfg.head_dim);
                        if (forward_token_at_pos(gp_m, gp_cfg, 1, 0,
                                                 scratch_bytes as ptr[f32],
                                                 activation_buf,
                                                 kv_k_buf, kv_v_buf,
                                                 rope_freqs, logits_buf)) {
                            if (forward_token_at_pos(gp_m, gp_cfg, 2, 1,
                                                     scratch_bytes as ptr[f32],
                                                     activation_buf,
                                                     kv_k_buf, kv_v_buf,
                                                     rope_freqs, logits_buf)) {
                                let gp_best = lp_argmax(logits_buf,
                                                        gp_cfg.vocab_size as i32);
                                println("  pos1 token = {gp_best}");
                            }
                        }
                    }
                } else if (starts_with(text, "fwdpos")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        let fp_pos = parse_int_at(text, 6);
                        let fp_end = parse_int_end(text, 6);
                        let fp_tok = parse_int_at(text, fp_end);
                        let fp_m = lp_plat_module_start(0 as u32) as ptr[u8];
                        let fp_cfg = model_config(fp_m);
                        let fp_w = scratch_bytes as ptr[f32];
                        let fp_a = activation_buf as ptr[f32];
                        ask_prefix_valid = 0;
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                       active_cfg.n_layer,
                                       active_cfg.max_seq,
                                       active_cfg.n_head_kv * active_cfg.head_dim);
                        if (forward_token_at_pos(fp_m, fp_cfg, fp_tok, fp_pos,
                                                 fp_w, fp_a,
                                                 kv_k_buf, kv_v_buf,
                                                 rope_freqs, logits_buf)) {
                            let fp_best = lp_argmax(logits_buf,
                                                     fp_cfg.vocab_size as i32);
                            println("  pos={fp_pos} token={fp_tok} -> {fp_best}");
                            let fp_s = decode_tok(fp_m, tok_table, tok_count, fp_best);
                            print("  '");
                            print_token(fp_s);
                            println("'");
                        }
                    }
                } else if (starts_with(text, "generate") && (text[8] == '\0' || text[8] == ' ')) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        var gen_temp: f32 = 1.0f;
                        var gen_k: i64 = 40;
                        var gen_n: i64 = 30;
                        if (text[8] == ' ') {
                            gen_temp = parse_float_at(text, 9);
                            let tend = parse_float_end(text, 9);
                            let k_arg = parse_int_at(text, tend);
                            if (k_arg > 0) { gen_k = k_arg; }
                            let k_end = parse_int_end(text, tend);
                            let n_arg = parse_int_at(text, k_end);
                            if (n_arg > 0) { gen_n = n_arg; }
                        }
                        lp_rand_seed(lp_plat_ticks() + 1 as u32);
                        let gen_m = lp_plat_module_start(0 as u32) as ptr[u8];
                        let gen_cfg = model_config(gen_m);
                        if (gen_n > gen_cfg.max_seq) {
                            println("  note: generation capped to the {gen_cfg.max_seq}-token context");
                            gen_n = gen_cfg.max_seq;
                        }
                        let gen_eos = model_eos(gen_m);
                        let gen_tail = alloc([u8; 128]) as ptr[u8];
                        var gen_tail_len: i64 = 0;

                        println("  Model starts at RAM address: {lp_plat_module_start(0 as u32)}");

                        let gen_w = scratch_bytes as ptr[f32];
                        let gen_a = activation_buf as ptr[f32];
                        ask_prefix_valid = 0;
                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                   active_cfg.n_layer, active_cfg.max_seq,
                                   active_cfg.n_head_kv * active_cfg.head_dim);

                        println("  generating {gen_n} tokens (temp={gen_temp}, top_k={gen_k})...");
                        print("  ");

                        var cur: u32 = model_bos(gen_m) as u32;
                        var gen_step: i64 = 0;
                        while (gen_step < gen_n && gen_step < gen_cfg.max_seq) {
                            if (generation_cancelled()) { break; }
                            if (!forward_token_at_pos(gen_m, gen_cfg,
                                                      cur as i64, gen_step,
                                                      gen_w, gen_a,
                                                      kv_k_buf, kv_v_buf,
                                                      rope_freqs, logits_buf)) {
                                break;
                            }
                            cur = lp_sample(logits_buf, gen_cfg.vocab_size as i32,
                                            gen_temp, gen_k as i32);
                            if (cur as i64 == gen_eos) { break; }
                            let gs = decode_tok(gen_m, tok_table, tok_count, cur);
                            gen_tail_len = tail_append(gen_tail, gen_tail_len,
                                                       gs, 128);
                            if (stop_match(gen_tail, gen_tail_len,
                                           stop_buf, stop_len)) { break; }
                            print_token(gs);
                            gen_step = gen_step + 1;
                        }
                        println("");
                    }
                } else if (starts_with(text, "encode") && (text[6] == '\0' || text[6] == ' ')) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        if (merge_count < 0) {
                            merge_count = build_merge_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                merge_table);
                        }
                        if (merge_count < 0) {
                            merge_count = 0;   /* use greedy fallback */
                        }
                        {
                            let em = lp_plat_module_start(0 as u32) as ptr[u8];
                            /* Line is at line_buf[0..line_len]. Text starts at 7. */
                            let enc_ids = alloc([u32; 256]) as ptr[u32];
                            let n_enc = encode_prompt_dispatch(em, tok_table, tok_count,
                                                              merge_table, merge_count,
                                                              line_buf, 7 as i64,
                                                              line_len,
                                                              enc_ids);
                            println("  {n_enc} tokens:");
                            var ti: i64 = 0;
                            while (ti < n_enc) {
                                let tid = enc_ids[ti];
                                let dec = decode_tok(em, tok_table, tok_count, tid);
                                print("  [{ti}] {tid} = '");
                                print_token(dec);
                                println("'");
                                ti = ti + 1;
                            }
                        }
                    }
                } else if (starts_with(text, "genprompt") && (text[9] == '\0' || text[9] == ' ')) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                tok_table, active_cfg.vocab_size);
                        }
                        if (merge_count < 0) {
                            merge_count = build_merge_offsets(
                                lp_plat_module_start(0 as u32) as ptr[u8],
                                merge_table);
                        }
                        if (merge_count < 0) {
                            merge_count = 0;   /* use greedy fallback */
                        }
                        {
                            let gp_buf = alloc([u8; 512]) as ptr[u8];
                            let gp_end = parse_quoted(text, 9, gp_buf, 253);
                            if (gp_end < 0) {
                                println("  usage: genprompt \"text\" [temp] [top_k] [n]");
                            } else {
                                var gp_t: f64 = 1.0;
                                var gp_k: i64 = 40;
                                var gp_n: i64 = 30;
                                gp_t = parse_float_at(text, gp_end) as f64;
                                let gp_tend = parse_float_end(text, gp_end);
                                let gp_kval = parse_int_at(text, gp_tend);
                                if (gp_kval > 0) { gp_k = gp_kval; }
                                let gp_kend = parse_int_end(text, gp_tend);
                                let gp_nval = parse_int_at(text, gp_kend);
                                if (gp_nval > 0) { gp_n = gp_nval; }
                                let gp_m = lp_plat_module_start(0 as u32) as ptr[u8];
                                let gp_cfg = model_config(gp_m);
                                let gp_w = scratch_bytes as ptr[f32];
                                let gp_a = activation_buf as ptr[f32];
                                let gp_ids = alloc([u32; 256]) as ptr[u32];

                                /* Encode prompt */
                                var gp_len: i64 = 0;
                                var gp_i: i64 = 0;
                                while (gp_buf[gp_i] != 0 as u8) { gp_i = gp_i + 1; }
                                gp_len = encode_prompt_dispatch(gp_m, tok_table, tok_count,
                                                               merge_table, merge_count,
                                                               gp_buf, 0 as i64, gp_i,
                                                               gp_ids);
                                if (model_is_gpt2(gp_m)) {
                                    var bs_i = gp_len;
                                    while (bs_i > 0) {
                                        gp_ids[bs_i] = gp_ids[bs_i - 1];
                                        bs_i = bs_i - 1;
                                    }
                                    gp_ids[0] = model_bos(gp_m) as u32;
                                    gp_len = gp_len + 1;
                                }
                                if (gp_len > gp_cfg.max_seq) {
                                    println("  inference error: prompt has {gp_len} tokens; context is {gp_cfg.max_seq}");
                                } else {
                                let gp_remaining = gp_cfg.max_seq - gp_len;
                                if (gp_n > gp_remaining) {
                                    println("  note: generation capped to the remaining context");
                                    gp_n = gp_remaining;
                                }
                                if (gp_n <= 0) {
                                    println("  inference error: prompt fills the context");
                                } else {
                                println("  prompt = {gp_len} tokens");
                                /* Echo back what we decoded, to check roundtrip */
                                print("  enc: ");
                                var ei: i64 = 0;
                                while (ei < gp_len) {
                                    print("{gp_ids[ei]} ");
                                    ei = ei + 1;
                                }
                                println("");

                                /* Clear KV */
                                ask_prefix_valid = 0;
                                clear_kv_cache(kv_k_buf, kv_v_buf,
                                   active_cfg.n_layer, active_cfg.max_seq,
                                   active_cfg.n_head_kv * active_cfg.head_dim);
                                lp_rand_seed(lp_plat_ticks() + 1 as u32);

                                /* Run batched prompt prefill */
                                var gp_ok: i32 = 1;
                                var gp_pos: i64 = 0;
                                if (!prefill_tokens(gp_m, gp_cfg, gp_ids,
                                                    0 as i64, gp_len,
                                                    gp_w, kv_k_buf, kv_v_buf,
                                                    rope_freqs, logits_buf)) {
                                    gp_ok = 0;
                                } else {
                                    gp_pos = gp_len;
                                }

                                /* Generate */
                                if (gp_ok == 1) {
                                    let gp_eos = model_eos(gp_m);
                                    println("  generating {gp_n} tokens (temp={gp_t}, top_k={gp_k})...");
                                    print("  ");
                                    let gp_tail = alloc([u8; 128]) as ptr[u8];
                                    var gp_tail_len: i64 = 0;
                                    var gp_g: i64 = 0;
                                    while (gp_g < gp_n && gp_pos < gp_cfg.max_seq) {
                                        if (generation_cancelled()) { break; }
                                        let gp_next = lp_sample(
                                            logits_buf,
                                            gp_cfg.vocab_size as i32,
                                            gp_t as f32, gp_k as i32);
                                        if (gp_next as i64 == gp_eos) { break; }
                                        let gp_s = decode_tok(gp_m, tok_table,
                                                              tok_count, gp_next);
                                        gp_tail_len = tail_append(gp_tail, gp_tail_len,
                                                                  gp_s, 128);
                                        if (stop_match(gp_tail, gp_tail_len,
                                                       stop_buf, stop_len)) { break; }
                                        print_token(gp_s);
                                        gp_g = gp_g + 1;
                                        if (gp_g >= gp_n) { break; }
                                        if (!forward_token_at_pos(gp_m, gp_cfg,
                                                                  gp_next as i64,
                                                                  gp_pos,
                                                                  gp_w, gp_a,
                                                                  kv_k_buf, kv_v_buf,
                                                                  rope_freqs,
                                                                  logits_buf)) {
                                            break;
                                        }
                                        gp_pos = gp_pos + 1;
                                    }
                                    println("");
                                }
                                }
                                }
                                }
                            }
                        }
                } else if (starts_with(text, "chat")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let cm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let cc = model_config(cm);
                        if (tok_count < 0) {
                            tok_count = build_tok_offsets(cm, tok_table, cc.vocab_size);
                        }
                        if (merge_count < 0) {
                            merge_count = build_merge_offsets(cm, merge_table);
                            if (merge_count < 0) { merge_count = 0; }
                        }
                        chat_ims = token_id_exact(cm, tok_table, tok_count, "<|im_start|>");
                        chat_ime = token_id_exact(cm, tok_table, tok_count, "<|im_end|>");
                        if (chat_ims < 0 || chat_ime < 0) {
                            println("  this model has no ChatML tokens");
                        } else {
                            let seg = alloc([u8; 256]) as ptr[u8];
                            var cp: i64 = 0;
                            chat_ids[cp] = chat_ims as u32; cp = cp + 1;
                            let sr = ask_text(seg, "system", true);
                            cp = append_encoded(cm, tok_table, tok_count,
                                                merge_table, merge_count,
                                                seg, 0 as i64, sr,
                                                chat_ids, cp, 512);
                            let sys = "You are a helpful AI assistant named SmolLM, trained by Hugging Face";
                            var sy: i64 = 0;
                            while (sys[sy] != '\0') { seg[sy] = sys[sy] as u8; sy = sy + 1; }
                            cp = append_encoded(cm, tok_table, tok_count,
                                                merge_table, merge_count,
                                                seg, 0 as i64, sy,
                                                chat_ids, cp, 512);
                            chat_ids[cp] = chat_ime as u32; cp = cp + 1;
                            let nl = ask_text(seg, "", true);
                            cp = append_encoded(cm, tok_table, tok_count,
                                                merge_table, merge_count,
                                                seg, 0 as i64, nl,
                                                chat_ids, cp, 512);
                            chat_prefix_len = cp;
                            chat_len = cp;
                            chat_kv_len = 0;
                            chat_turn_count = 0;
                            ask_prefix_valid = 0;
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           active_cfg.n_layer, active_cfg.max_seq,
                                           active_cfg.n_head_kv * active_cfg.head_dim);
                            println("  prefilling {chat_len} system tokens...");
                            let cp0 = lp_plat_ticks();
                            if (prefill_tokens(cm, cc, chat_ids, 0 as i64,
                                               chat_len, scratch_bytes as ptr[f32],
                                               kv_k_buf, kv_v_buf,
                                               rope_freqs, logits_buf)) {
                                chat_kv_len = chat_len;
                                chat_mode = 1;
                                let cp1 = lp_plat_ticks();
                                println("  system prefill: {(cp1 - cp0) as i64 * 10} ms");
                                println("  chat mode; /help commands, /exit leaves, Ctrl+C cancels");
                            } else {
                                println("  chat prefill failed");
                            }
                        }
                    }
                } else if (starts_with(text, "keytest")) {
                    println("  press keys for 5 seconds...");
                    let kt0 = lp_plat_ticks();
                    var kcount: i64 = 0;
                    while ((lp_plat_ticks() - kt0) < 500 as u32) {
                        lp_plat_input_poll();
                        let kev = lp_plat_input_read();
                        if (kev != 0) {
                            println("  event {kev}");
                            kcount = kcount + 1;
                        }
                        lp_plat_halt();
                    }
                    println("  keytest: {kcount} event(s)");
                } else if (starts_with(text, "ask")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let q_buf = alloc([u8; 256]) as ptr[u8];
                        let q_end = parse_quoted(text, 3, q_buf, 256);
                        if (q_end < 0) {
                            println("  usage: ask \"question\" [n]");
                        } else {
                            let q_m = lp_plat_module_start(0 as u32) as ptr[u8];
                            let q_cfg = model_config(q_m);
                            if (tok_count < 0) {
                                tok_count = build_tok_offsets(q_m, tok_table,
                                                              q_cfg.vocab_size);
                            }
                            if (merge_count < 0) {
                                merge_count = build_merge_offsets(q_m, merge_table);
                                if (merge_count < 0) { merge_count = 0; }
                            }
                            let im_start = token_id_exact(q_m, tok_table, tok_count,
                                                          "<|im_start|>");
                            let im_end = token_id_exact(q_m, tok_table, tok_count,
                                                        "<|im_end|>");
                            if (im_start < 0 || im_end < 0) {
                                println("  this model has no ChatML tokens");
                            } else {
                                let q_n_arg = parse_int_at(text, q_end);
                                var q_n: i64 = 8;
                                if (q_n_arg > 0) { q_n = q_n_arg; }
                                let q_ids = alloc([u32; 512]) as ptr[u32];
                                let q_seg = alloc([u8; 256]) as ptr[u8];
                                var qp: i64 = 0;
                                q_ids[qp] = im_start as u32; qp = qp + 1;
                                let srole = ask_text(q_seg, "system", true);
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, srole,
                                                    q_ids, qp, 512);
                                let sys = "You are a helpful AI assistant named SmolLM, trained by Hugging Face";
                                var sy: i64 = 0;
                                while (sys[sy] != '\0') {
                                    q_seg[sy] = sys[sy] as u8;
                                    sy = sy + 1;
                                }
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, sy,
                                                    q_ids, qp, 512);
                                q_ids[qp] = im_end as u32; qp = qp + 1;
                                let snl = ask_text(q_seg, "", true);
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, snl,
                                                    q_ids, qp, 512);
                                q_ids[qp] = im_start as u32; qp = qp + 1;
                                let ul = ask_text(q_seg, "user", true);
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, ul,
                                                    q_ids, qp, 512);
                                let q_prefix_len = qp;
                                var qi: i64 = 0;
                                while (q_buf[qi] != 0 as u8) { qi = qi + 1; }
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_buf, 0 as i64, qi,
                                                    q_ids, qp, 512);
                                q_ids[qp] = im_end as u32; qp = qp + 1;
                                let nl = ask_text(q_seg, "", true);
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, nl,
                                                    q_ids, qp, 512);
                                q_ids[qp] = im_start as u32; qp = qp + 1;
                                let al = ask_text(q_seg, "assistant", true);
                                qp = append_encoded(q_m, tok_table, tok_count,
                                                    merge_table, merge_count,
                                                    q_seg, 0 as i64, al,
                                                    q_ids, qp, 512);

                                let remaining = q_cfg.max_seq - qp;
                                if (remaining <= 0) {
                                    println("  inference error: ChatML prompt fills the context");
                                } else {
                                    if (q_n > remaining) { q_n = remaining; }
                                    var q_reuse = ask_prefix_valid == 1
                                               && ask_prefix_len == q_prefix_len;
                                    if (!q_reuse) {
                                        clear_kv_cache(kv_k_buf, kv_v_buf,
                                                       active_cfg.n_layer,
                                                       active_cfg.max_seq,
                                                       active_cfg.n_head_kv * active_cfg.head_dim);
                                        ask_prefix_valid = 0;
                                    }
                                    var q_start: i64 = 0;
                                    if (q_reuse) { q_start = ask_prefix_len; }
                                    if (q_reuse) { print("  prefix cached; "); }
                                    else { print("  prefix built; "); }
                                    println("prefilling {qp - q_start} tokens (Ctrl+C cancels)...");
                                    print("  ");
                                    let qt0 = lp_plat_ticks();
                                    var q_ok: i32 = 1;
                                    var q_pos: i64 = q_start;
                                    if (!prefill_tokens(q_m, q_cfg, q_ids,
                                                        q_start, qp - q_start,
                                                        scratch_bytes as ptr[f32],
                                                        kv_k_buf, kv_v_buf,
                                                        rope_freqs, logits_buf)) {
                                        q_ok = 0;
                                    } else {
                                        q_pos = qp;
                                    }
                                    print(".");
                                    let qt1 = lp_plat_ticks();
                                    println("");
                                    println("  prefill: {(qt1 - qt0) as i64 * 10} ms");
                                    if (q_ok == 1 && !q_reuse) {
                                        ask_prefix_valid = 1;
                                        ask_prefix_len = q_prefix_len;
                                    }
                                    if (q_ok == 1) {
                                        let q_eos = model_eos(q_m);
                                        let qt2 = lp_plat_ticks();
                                        print("  ");
                                        var q_g: i64 = 0;
                                        while (q_g < q_n && q_pos < q_cfg.max_seq) {
                                            if (generation_cancelled()) { break; }
                                            let q_next = lp_sample(logits_buf,
                                                                   q_cfg.vocab_size as i32,
                                                                   0.0f, 1);
                                            if (q_next as i64 == q_eos
                                                    || q_next as i64 == im_end) { break; }
                                            let q_s = decode_tok(q_m, tok_table,
                                                                 tok_count, q_next);
                                            print_token(q_s);
                                            q_g = q_g + 1;
                                            if (q_g >= q_n) { break; }
                                            if (!forward_token_at_pos(q_m, q_cfg,
                                                                      q_next as i64,
                                                                      q_pos,
                                                                      scratch_bytes as ptr[f32],
                                                                      activation_buf,
                                                                      kv_k_buf, kv_v_buf,
                                                                      rope_freqs, logits_buf)) {
                                                break;
                                            }
                                            q_pos = q_pos + 1;
                                        }
                                        let qt3 = lp_plat_ticks();
                                        println("");
                                        println("  answer: {(qt3 - qt2) as i64 * 10} ms for {q_g} token(s)");
                                    } else {
                                        println("  ask cancelled");
                                    }
                                }
                            }
                        }
                    }
                } else if (starts_with(text, "stop")) {
                    let se = parse_quoted(text, 4, stop_buf, 64);
                    if (se < 0) {
                        stop_len = 0;
                        println("  stop sequence cleared");
                    } else {
                        stop_len = 0;
                        while (stop_buf[stop_len] != 0 as u8) {
                            stop_len = stop_len + 1;
                        }
                        println("  stop sequence set ({stop_len} bytes)");
                    }
                } else if (starts_with(text, "mem")) {
                    println("  heap: {lp_heap_used()} / {lp_heap_max()} bytes");
                } else if (starts_with(text, "selftest")) {
                    if (lp_plat_module_count() == 0 as u32) {
                        println("  no module loaded");
                    } else {
                        let tm = lp_plat_module_start(0 as u32) as ptr[u8];
                        let tc2 = model_config(tm);
                        ask_prefix_valid = 0;
                        let tw = scratch_bytes as ptr[f32];
                        let ta = activation_buf as ptr[f32];
                        if (tc2.n_embd == 288 as i64 && tc2.n_layer == 6 as i64) {
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           active_cfg.n_layer, active_cfg.max_seq,
                                           active_cfg.n_head_kv * active_cfg.head_dim);
                            var tok_ok: i32 = 0;
                            if (forward_token_at_pos(tm, tc2, 1, 0,
                                                     tw, ta, kv_k_buf, kv_v_buf,
                                                     rope_freqs, logits_buf)) {
                                if (lp_argmax(logits_buf, tc2.vocab_size as i32) == 9038 as u32) {
                                    tok_ok = 1;
                                }
                            }
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           active_cfg.n_layer, active_cfg.max_seq,
                                           active_cfg.n_head_kv * active_cfg.head_dim);
                            let ptoks: [i64; 4] = {9038, 2501, 263, 931};
                            var prompt_ok: i32 = 1;
                            for pi in 0..4 {
                                if (!forward_token_at_pos(tm, tc2, ptoks[pi], pi,
                                                          tw, ta, kv_k_buf, kv_v_buf,
                                                          rope_freqs, logits_buf)) {
                                    prompt_ok = 0;
                                    break;
                                }
                            }
                            var prompt_best: u32 = 0;
                            if (prompt_ok == 1) {
                                prompt_best = lp_argmax(logits_buf,
                                                        tc2.vocab_size as i32);
                            }
                            if (tok_ok == 1 && prompt_ok == 1
                                    && prompt_best == 29892 as u32) {
                                println("  selftest PASS (TinyStories BOS 9038, prompt 29892)");
                            } else {
                                println("  selftest FAIL (TinyStories BOS {tok_ok}, prompt {prompt_best})");
                            }
                        } else if (tc2.n_embd == 576 as i64
                                   && tc2.n_layer == 30 as i64
                                   && model_bos(tm) == 0 as i64) {
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           active_cfg.n_layer, active_cfg.max_seq,
                                           active_cfg.n_head_kv * active_cfg.head_dim);
                            var bos_ok: i32 = 0;
                            if (forward_token_at_pos(tm, tc2, 0, 0,
                                                     tw, ta, kv_k_buf, kv_v_buf,
                                                     rope_freqs, logits_buf)) {
                                if (lp_argmax(logits_buf, tc2.vocab_size as i32) == 29 as u32) {
                                    bos_ok = 1;
                                }
                            }
                            clear_kv_cache(kv_k_buf, kv_v_buf,
                                           active_cfg.n_layer, active_cfg.max_seq,
                                           active_cfg.n_head_kv * active_cfg.head_dim);
                            let stoks: [i64; 5] = {0, 6403, 1980, 253, 655};
                            var s_ok: i32 = 1;
                            for si in 0..5 {
                                if (!forward_token_at_pos(tm, tc2, stoks[si], si,
                                                          tw, ta, kv_k_buf, kv_v_buf,
                                                          rope_freqs, logits_buf)) {
                                    s_ok = 0;
                                    break;
                                }
                            }
                            var s_best: u32 = 0;
                            if (s_ok == 1) {
                                s_best = lp_argmax(logits_buf, tc2.vocab_size as i32);
                            }
                            if (bos_ok == 1 && s_ok == 1 && s_best == 28 as u32) {
                                println("  selftest PASS (SmolLM BOS 29, prompt 28)");
                            } else {
                                println("  selftest FAIL (SmolLM BOS {bos_ok}, prompt {s_best})");
                            }
                        } else {
                            println("  selftest skipped (unrecognized model profile)");
                        }
                    }
                } else if (starts_with(text, "reset") && (text[5] == '\0' || text[5] == ' ')) {
                    ask_prefix_valid = 0;
                    clear_kv_cache(kv_k_buf, kv_v_buf,
                                   active_cfg.n_layer, active_cfg.max_seq,
                                   active_cfg.n_head_kv * active_cfg.head_dim);
                    println("  kv cache reset");
                } else if (starts_with(text, "reboot")) {
                    lp_plat_reboot();
                } else if (starts_with(text, "poweroff")) {
                    lp_plat_poweroff();
                } else if (starts_with(text, "filetest")) {
                    let fs = file_size("test.bin");
                    let fbuf = alloc([u8; 4]);
                    let rd = read_file_at("test.bin", 0, fbuf, 4);
                    let wr = write_file("test.bin", fbuf, 4);
                    println("  file_size={fs} read={rd} write={wr}");
                } else if (starts_with(text, "clear")) {
                    lp_plat_clear_screen();
                } else if (starts_with(text, "help ")) {
                    let topic = read_str(line_buf, 5, line_len - 5);
                    if (starts_with(topic, "generate")) {
                        println("    generate [temp] [top_k] [n] - sample from BOS");
                    } else if (starts_with(topic, "genprompt")) {
                        println("    genprompt \"text\" [temp] [top_k] [n] - prefill and continue");
                    } else if (starts_with(topic, "bench")) {
                        println("    bench [n] - sequential forward timing");
                    } else if (starts_with(topic, "keytest")) {
                        println("    keytest - print keyboard events for five seconds");
                    } else if (starts_with(topic, "ask")) {
                        println("    ask \"question\" [n] - one-shot ChatML question");
                    } else if (starts_with(topic, "chat")) {
                        println("    chat - multi-turn ChatML mode; /help, /new, /ctx, /exit; Ctrl+C cancels");
                    } else if (starts_with(topic, "stop")) {
                        println("    stop \"text\" - set a generation stop sequence; stop with no text clears");
                    } else if (starts_with(topic, "mem")) {
                        println("    mem - show bump-heap usage and limit");
                    } else if (starts_with(topic, "selftest")) {
                        println("    selftest - TinyStories deterministic forward regression");
                    } else if (starts_with(topic, "encode")) {
                        println("    encode <text> - tokenize text");
                    } else if (starts_with(topic, "config")) {
                        println("    config - show the loaded GGUF model configuration");
                    } else {
                        println("    no help for that topic");
                    }
                } else if (starts_with(text, "help")) {
                    println("    commands: modules, info, config, tensors, embed, forward, fwdpos, q4ktest, bench [N], gqapair, generate [T] [K] [N], encode, genprompt, ask [n], chat, keytest, stop, mem, selftest, tensor, matvec, decodetok, vocab, reset, reboot, poweroff, clear, filetest, help");
                } else if (line_len > 0) {
                    println("  {text}");
                }
                alloc_release(cmd_mark);
                line_len = 0;
                cursor = 0;
                history_pos = history_n;
                print_prompt(chat_mode, chat_len, active_cfg.max_seq);
            } else if (ch == 3 as u8) {       /* serial Ctrl+C */
                print("^C");
                println("");
                line_len = 0;
                cursor = 0;
                history_pos = history_n;
                lp_plat_set_color(0x0A as u8);
                print_prompt(chat_mode, chat_len, active_cfg.max_seq);
                lp_plat_set_color(0x0F as u8);
            } else if (ch == 16 as u8) {      /* serial Ctrl+P: page up */
                lp_plat_page_up();
            } else if (ch == 14 as u8) {      /* serial Ctrl+N: page down */
                lp_plat_page_down();
            } else if (ch == 12 as u8) {      /* serial Ctrl+L */
                lp_plat_clear_screen();
                line_redraw(line_buf, line_len, cursor, line_len, chat_mode, chat_len, active_cfg.max_seq);
            } else if (ch == 9 as u8) {       /* serial Tab */
                let old_len = line_len;
                let nl = complete_line(line_buf, line_len, cursor);
                if (nl > line_len) {
                    line_len = nl;
                    cursor = nl;
                    line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
                }
            } else if (ch >= 32 as u8 && ch < 127 as u8) {
                if (line_len < 127) {
                    if (cursor == line_len) {
                        line_buf[line_len] = ch;
                        line_len = line_len + 1;
                        cursor = cursor + 1;
                        let c = ch as char;
                        print("{c}");
                        history_pos = history_n;
                    } else {
                    let old_len = line_len;
                    var i = line_len;
                    while (i > cursor) {
                        line_buf[i] = line_buf[i - 1];
                        i = i - 1;
                    }
                        line_buf[cursor] = ch;
                        line_len = line_len + 1;
                        cursor = cursor + 1;
                        line_redraw(line_buf, line_len, cursor, old_len, chat_mode, chat_len, active_cfg.max_seq);
                        history_pos = history_n;
                    }
                }
            }
        }
    }

}
