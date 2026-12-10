// Cohere Transcribe 2 — Transformer decoder one-token step Metal 4 kernels.
//
// Port of `CohereDecoderKernels` (Yuwp), 8-bit MLX affine quantized.
// The attention routine and the fused-norm product are adapted from cohere-metal
// (https://github.com/BradleyFarquharson/cohere-metal):
//
//   MIT License
//
//   Copyright (c) 2026 Bradley Farquharson
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

#include <metal_stdlib>
using namespace metal;

// Function constants for decoder kernel specialization.
constant int FC_K [[function_constant(0)]];
constant int FC_N [[function_constant(1)]];
constant int FC_G [[function_constant(3)]];
constant int FC_HQ [[function_constant(4)]];
constant int FC_HKV [[function_constant(5)]];
constant int FC_D [[function_constant(6)]];
constant int FC_L [[function_constant(7)]];
constant float FC_EPS [[function_constant(8)]];
constant float FC_LOG2_BASE [[function_constant(9)]];

constant float COHERE_LOG2E = 1.4426950408889634f;
constant int COHERE_ATTN_NSG = 32;

inline float dec_round_bf(float x) {
    return static_cast<float>(static_cast<bfloat>(x));
}

inline void dec_load8(const device bfloat* p, thread float* out) {
    const device vec<bfloat, 4>* v = (const device vec<bfloat, 4>*)p;
    float4 a = float4(v[0]);
    float4 b = float4(v[1]);
    out[0] = a.x; out[1] = a.y; out[2] = a.z; out[3] = a.w;
    out[4] = b.x; out[5] = b.y; out[6] = b.z; out[7] = b.w;
}

inline float dec_qdot32(
    const device uint32_t* wq,
    const device bfloat* scales,
    const device bfloat* biases,
    int row,
    int col,
    thread const float* x,
    float xsum
) {
    // 8-bit affine quantized, group size 32: 32 bytes = 8 uint32 = 2 uint4 per group.
    const device uint4* p = (const device uint4*)(wq + size_t(row) * (FC_K / 4) + col / 4);
    float d = 0.0f;
    for (int v = 0; v < 2; ++v) {
        const uint4 u = p[v];
        for (int j = 0; j < 4; ++j) {
            thread const float* xs = x + (v * 4 + j) * 4;
            d += dot(float4(as_type<uchar4>(u[j])), float4(xs[0], xs[1], xs[2], xs[3]));
        }
    }
    const size_t g = size_t(row) * (FC_K / FC_G) + col / FC_G;
    return float(scales[g]) * d + float(biases[g]) * xsum;
}

// MARK: - Quantized decoder matvec kernels (R = 1 row per simdgroup, CH = 32, STRIDE = 1024)

kernel void cohere_dec_norm_matvec_q(
    const device uint32_t* w [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* x [[buffer(3)]],
    const device bfloat* norm_w [[buffer(4)]],
    device bfloat* y [[buffer(5)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgitg [[simdgroup_index_in_threadgroup]],
    uint sgs [[simdgroups_per_threadgroup]],
    uint tgid [[threadgroup_position_in_grid]]
) {
    constexpr int CH = 32;
    constexpr int STRIDE = 1024;
    const int iters = FC_K / STRIDE;
    const int row = int(tgid * sgs + sgitg);
    if (row >= FC_N) return;

    float xs[4][CH];
    float ss = 0.0f;
    for (int it = 0; it < iters; ++it) {
        for (int c = 0; c < CH; c += 8) dec_load8(x + it * STRIDE + int(lane) * CH + c, xs[it] + c);
        for (int i = 0; i < CH; ++i) ss += xs[it][i] * xs[it][i];
    }
    const float inv = metal::precise::rsqrt(simd_sum(ss) / float(FC_K) + FC_EPS);
    for (int it = 0; it < iters; ++it) {
        float nw[CH];
        for (int c = 0; c < CH; c += 8) dec_load8(norm_w + it * STRIDE + int(lane) * CH + c, nw + c);
        for (int i = 0; i < CH; ++i) xs[it][i] = dec_round_bf(nw[i] * dec_round_bf(xs[it][i] * inv));
    }

    float acc = 0.0f;
    for (int it = 0; it < iters; ++it) {
        thread const float* xv = xs[it];
        const int col = it * STRIDE + int(lane) * CH;
        float xsum = 0.0f;
        for (int i = 0; i < CH; ++i) xsum += xv[i];
        acc += dec_qdot32(w, scales, biases, row, col, xv, xsum);
    }
    acc = simd_sum(acc);
    if (lane == 0) y[row] = static_cast<bfloat>(acc);
}

kernel void cohere_dec_embed_norm_matvec_q(
    const device uint32_t* w [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* table [[buffer(3)]],
    const device uint32_t* token [[buffer(4)]],
    const device bfloat* norm_w [[buffer(5)]],
    device bfloat* y [[buffer(6)]],
    device bfloat* x_out [[buffer(7)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgitg [[simdgroup_index_in_threadgroup]],
    uint sgs [[simdgroups_per_threadgroup]],
    uint tgid [[threadgroup_position_in_grid]]
) {
    constexpr int CH = 32;
    constexpr int STRIDE = 1024;
    const int iters = FC_K / STRIDE;
    const uint sg = tgid * sgs + sgitg;
    const int row = int(sg);
    if (row >= FC_N) return;

    const uint id = 0xFFFFu - (token[0] & 0xFFFFu);
    const device bfloat* src = table + size_t(id) * FC_K;

    float xs[4][CH];
    float ss = 0.0f;
    for (int it = 0; it < iters; ++it) {
        for (int c = 0; c < CH; c += 8) dec_load8(src + it * STRIDE + int(lane) * CH + c, xs[it] + c);
        for (int i = 0; i < CH; ++i) ss += xs[it][i] * xs[it][i];
    }
    if (sg == 0) {
        for (int it = 0; it < iters; ++it) {
            for (int i = 0; i < CH; ++i) {
                x_out[it * STRIDE + int(lane) * CH + i] = static_cast<bfloat>(xs[it][i]);
            }
        }
    }
    const float inv = metal::precise::rsqrt(simd_sum(ss) / float(FC_K) + FC_EPS);
    for (int it = 0; it < iters; ++it) {
        float nw[CH];
        for (int c = 0; c < CH; c += 8) dec_load8(norm_w + it * STRIDE + int(lane) * CH + c, nw + c);
        for (int i = 0; i < CH; ++i) xs[it][i] = dec_round_bf(nw[i] * dec_round_bf(xs[it][i] * inv));
    }

    float acc = 0.0f;
    for (int it = 0; it < iters; ++it) {
        thread const float* xv = xs[it];
        const int col = it * STRIDE + int(lane) * CH;
        float xsum = 0.0f;
        for (int i = 0; i < CH; ++i) xsum += xv[i];
        acc += dec_qdot32(w, scales, biases, row, col, xv, xsum);
    }
    acc = simd_sum(acc);
    if (lane == 0) y[row] = static_cast<bfloat>(acc);
}

kernel void cohere_dec_matvec_residual_q(
    const device uint32_t* w [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* x [[buffer(3)]],
    const device bfloat* res [[buffer(4)]],
    device bfloat* y [[buffer(5)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgitg [[simdgroup_index_in_threadgroup]],
    uint sgs [[simdgroups_per_threadgroup]],
    uint tgid [[threadgroup_position_in_grid]]
) {
    constexpr int CH = 32;
    constexpr int STRIDE = 1024;
    const int iters = FC_K / STRIDE;
    const int row = int(tgid * sgs + sgitg);
    if (row >= FC_N) return;

    float acc = 0.0f;
    for (int it = 0; it < iters; ++it) {
        float xv[CH];
        for (int c = 0; c < CH; c += 8) dec_load8(x + it * STRIDE + int(lane) * CH + c, xv + c);
        const int col = it * STRIDE + int(lane) * CH;
        float xsum = 0.0f;
        for (int i = 0; i < CH; ++i) xsum += xv[i];
        acc += dec_qdot32(w, scales, biases, row, col, xv, xsum);
    }
    acc = simd_sum(acc);
    if (lane == 0) y[row] = static_cast<bfloat>(float(res[row]) + acc);
}

kernel void cohere_dec_norm_matvec_swiglu_q(
    const device uint32_t* w [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* x [[buffer(3)]],
    const device bfloat* norm_w [[buffer(4)]],
    device bfloat* y [[buffer(5)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgitg [[simdgroup_index_in_threadgroup]],
    uint sgs [[simdgroups_per_threadgroup]],
    uint tgid [[threadgroup_position_in_grid]]
) {
    constexpr int CH = 32;
    constexpr int STRIDE = 1024;
    const int iters = FC_K / STRIDE;
    const int row = int(tgid * sgs + sgitg);
    if (row >= FC_N) return;

    float xs[4][CH];
    float ss = 0.0f;
    for (int it = 0; it < iters; ++it) {
        for (int c = 0; c < CH; c += 8) dec_load8(x + it * STRIDE + int(lane) * CH + c, xs[it] + c);
        for (int i = 0; i < CH; ++i) ss += xs[it][i] * xs[it][i];
    }
    const float inv = metal::precise::rsqrt(simd_sum(ss) / float(FC_K) + FC_EPS);
    for (int it = 0; it < iters; ++it) {
        float nw[CH];
        for (int c = 0; c < CH; c += 8) dec_load8(norm_w + it * STRIDE + int(lane) * CH + c, nw + c);
        for (int i = 0; i < CH; ++i) xs[it][i] = dec_round_bf(nw[i] * dec_round_bf(xs[it][i] * inv));
    }

    float acc = 0.0f;
    float acc2 = 0.0f;
    for (int it = 0; it < iters; ++it) {
        thread const float* xv = xs[it];
        const int col = it * STRIDE + int(lane) * CH;
        float xsum = 0.0f;
        for (int i = 0; i < CH; ++i) xsum += xv[i];
        acc += dec_qdot32(w, scales, biases, row, col, xv, xsum);
        acc2 += dec_qdot32(w, scales, biases, FC_N + row, col, xv, xsum);
    }
    acc = simd_sum(acc);
    acc2 = simd_sum(acc2);
    if (lane == 0) {
        const float g = dec_round_bf(acc);
        const float u = dec_round_bf(acc2);
        const float s = dec_round_bf(1.0f / (1.0f + metal::exp(-g)));
        y[row] = static_cast<bfloat>(dec_round_bf(g * s) * u);
    }
}

kernel void cohere_dec_norm_matvec_argmax_q(
    const device uint32_t* w [[buffer(0)]],
    const device bfloat* scales [[buffer(1)]],
    const device bfloat* biases [[buffer(2)]],
    const device bfloat* x [[buffer(3)]],
    const device bfloat* norm_w [[buffer(4)]],
    device atomic_uint* y [[buffer(5)]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgitg [[simdgroup_index_in_threadgroup]],
    uint sgs [[simdgroups_per_threadgroup]],
    uint tgid [[threadgroup_position_in_grid]]
) {
    constexpr int CH = 32;
    constexpr int STRIDE = 1024;
    const int iters = FC_K / STRIDE;
    const int row = int(tgid * sgs + sgitg);

    uint best = 0;
    if (row < FC_N) {
        float xs[4][CH];
        float ss = 0.0f;
        for (int it = 0; it < iters; ++it) {
            for (int c = 0; c < CH; c += 8) dec_load8(x + it * STRIDE + int(lane) * CH + c, xs[it] + c);
            for (int i = 0; i < CH; ++i) ss += xs[it][i] * xs[it][i];
        }
        const float inv = metal::precise::rsqrt(simd_sum(ss) / float(FC_K) + FC_EPS);
        for (int it = 0; it < iters; ++it) {
            float nw[CH];
            for (int c = 0; c < CH; c += 8) dec_load8(norm_w + it * STRIDE + int(lane) * CH + c, nw + c);
            for (int i = 0; i < CH; ++i) xs[it][i] = dec_round_bf(nw[i] * dec_round_bf(xs[it][i] * inv));
        }

        float acc = 0.0f;
        for (int it = 0; it < iters; ++it) {
            thread const float* xv = xs[it];
            const int col = it * STRIDE + int(lane) * CH;
            float xsum = 0.0f;
            for (int i = 0; i < CH; ++i) xsum += xv[i];
            acc += dec_qdot32(w, scales, biases, row, col, xv, xsum);
        }
        acc = simd_sum(acc);
        const uint rounded = as_type<ushort>(static_cast<bfloat>(dec_round_bf(acc)));
        const uint ordered = (rounded & 0x8000u) ? (~rounded & 0xFFFFu) : (rounded | 0x8000u);
        best = (ordered << 16) | (0xFFFFu - uint(row));
    }

    threadgroup uint group_best[32];
    if (lane == 0) group_best[sgitg] = best;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sgitg == 0) {
        uint value = lane < sgs ? group_best[lane] : 0u;
        value = simd_max(value);
        if (lane == 0) atomic_fetch_max_explicit(&y[0], value, memory_order_relaxed);
    }
}

// MARK: - Decoder Self-Attention and Cross-Attention

inline void dec_head_norm(const device bfloat* src, const device bfloat* w, uint lane, thread float* x) {
    const int D = FC_D;
    const int PER = D / 32;
    float ss = 0.0f;
    for (int i = 0; i < PER; ++i) {
        x[i] = float(src[int(lane) * PER + i]);
        ss += x[i] * x[i];
    }
    const float inv = metal::precise::rsqrt(simd_sum(ss) / float(D) + FC_EPS);
    for (int i = 0; i < PER; ++i) {
        x[i] = dec_round_bf(float(w[int(lane) * PER + i]) * dec_round_bf(x[i] * inv));
    }
}

inline float dec_attend(
    threadgroup const float* q,
    const device bfloat* keys,
    const device bfloat* values,
    int count,
    uint tid,
    uint lane,
    uint sg,
    threadgroup float* red
) {
    const int D = FC_D;
    const int PER = D / 32;
    float qv[8];
    for (int i = 0; i < PER; ++i) qv[i] = q[int(lane) * PER + i];

    float m = -1e30f;
    float l = 0.0f;
    float o[8];
    for (int i = 0; i < PER; ++i) o[i] = 0.0f;

    for (int j0 = int(sg) * 4; j0 < count; j0 += COHERE_ATTN_NSG * 4) {
        float s[4];
        float v[4][8];
        for (int u = 0; u < 4; ++u) {
            const int j = min(j0 + u, count - 1);
            const device bfloat* kr = keys + size_t(j) * D + int(lane) * PER;
            const device bfloat* vr = values + size_t(j) * D + int(lane) * PER;
            float dotv = 0.0f;
            for (int i = 0; i < PER; ++i) {
                dotv += float(kr[i]) * qv[i];
                v[u][i] = float(vr[i]);
            }
            s[u] = dotv;
        }
        for (int u = 0; u < 4; ++u) s[u] = (j0 + u < count) ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp2(m - mn);
        l *= corr;
        for (int i = 0; i < PER; ++i) o[i] *= corr;
        for (int u = 0; u < 4; ++u) {
            const float p = exp2(s[u] - mn);
            l += p;
            for (int i = 0; i < PER; ++i) o[i] += p * v[u][i];
        }
        m = mn;
    }

    threadgroup float* rm = red + COHERE_ATTN_NSG * D;
    threadgroup float* rl = rm + COHERE_ATTN_NSG;
    for (int i = 0; i < PER; ++i) red[sg * D + int(lane) * PER + i] = o[i];
    if (lane == 0) {
        rm[sg] = m;
        rl[sg] = l;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        const float my_m = lane < COHERE_ATTN_NSG ? rm[lane] : -1e30f;
        const float my_l = lane < COHERE_ATTN_NSG ? rl[lane] : 0.0f;
        const float mx = simd_max(my_m);
        const float wgt = lane < COHERE_ATTN_NSG ? exp2(my_m - mx) : 0.0f;
        const float total = simd_sum(wgt * my_l);
        if (lane < COHERE_ATTN_NSG) rm[lane] = wgt / total;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= uint(D)) return 0.0f;
    float out = 0.0f;
    for (int g = 0; g < COHERE_ATTN_NSG; ++g) out += rm[g] * red[g * D + tid];
    return out;
}

kernel void cohere_dec_self_attention(
    const device bfloat* qkv [[buffer(0)]],
    const device bfloat* q_w [[buffer(1)]],
    const device bfloat* k_w [[buffer(2)]],
    device bfloat* cache_k [[buffer(3)]],
    device bfloat* cache_v [[buffer(4)]],
    const device int* positions [[buffer(5)]],
    device bfloat* out [[buffer(6)]],
    threadgroup float* tg_mem [[threadgroup(0)]],
    uint h [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const int D = FC_D;
    const int PER = D / 32;
    const int GROUP = FC_HQ / FC_HKV;
    const int HALF = D / 2;
    const uint kvh = h / uint(GROUP);
    const int pos = positions[0];

    threadgroup float* q_tg = tg_mem;
    threadgroup float* red = tg_mem + D;

    device bfloat* ck = cache_k + size_t(kvh) * FC_L * D;
    device bfloat* cv = cache_v + size_t(kvh) * FC_L * D;

    if (sg < 2) {
        float x[8];
        dec_head_norm(qkv + (sg == 0 ? int(h) : FC_HQ + int(kvh)) * D, sg == 0 ? q_w : k_w, lane, x);
        const bool upper = lane >= 16;
        for (int i = 0; i < PER; ++i) {
            const int j = int(lane % 16) * PER + i;
            const float inv_freq = metal::exp2(-(float(j) * (FC_LOG2_BASE / float(HALF))));
            const float theta = float(pos) * inv_freq;
            const float c = metal::fast::cos(theta);
            const float s = metal::fast::sin(theta);
            const float other = simd_shuffle_xor(x[i], 16);
            x[i] = upper ? metal::fma(x[i], c, other * s) : metal::fma(x[i], c, -(other * s));
        }
        if (sg == 0) {
            const float scale = metal::rsqrt(float(D)) * COHERE_LOG2E;
            for (int i = 0; i < PER; ++i) q_tg[int(lane) * PER + i] = dec_round_bf(x[i]) * scale;
        } else {
            for (int i = 0; i < PER; ++i) ck[size_t(pos) * D + int(lane) * PER + i] = static_cast<bfloat>(x[i]);
        }
    } else if (sg == 2) {
        for (int i = 0; i < PER; ++i) {
            cv[size_t(pos) * D + int(lane) * PER + i] = qkv[(FC_HQ + FC_HKV + int(kvh)) * D + int(lane) * PER + i];
        }
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    const float o = dec_attend(q_tg, ck, cv, pos + 1, tid, lane, sg, red);
    if (tid < uint(D)) out[h * uint(D) + tid] = static_cast<bfloat>(o);
}

kernel void cohere_dec_cross_attention(
    const device bfloat* q [[buffer(0)]],
    const device bfloat* q_w [[buffer(1)]],
    const device bfloat* keys [[buffer(2)]],
    const device bfloat* values [[buffer(3)]],
    const device int* positions [[buffer(4)]],
    device bfloat* out [[buffer(5)]],
    threadgroup float* tg_mem [[threadgroup(0)]],
    uint h [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint tid [[thread_index_in_threadgroup]]
) {
    const int D = FC_D;
    const int PER = D / 32;
    const int frames = positions[1];
    const int capacity = positions[2];

    threadgroup float* q_tg = tg_mem;
    threadgroup float* red = tg_mem + D;

    if (sg == 0) {
        float x[8];
        dec_head_norm(q + int(h) * D, q_w, lane, x);
        const float scale = metal::rsqrt(float(D)) * COHERE_LOG2E;
        for (int i = 0; i < PER; ++i) q_tg[int(lane) * PER + i] = x[i] * scale;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const size_t base = size_t(h) * capacity * D;
    const float o = dec_attend(q_tg, keys + base, values + base, frames, tid, lane, sg, red);
    if (tid < uint(D)) out[h * uint(D) + tid] = static_cast<bfloat>(o);
}
