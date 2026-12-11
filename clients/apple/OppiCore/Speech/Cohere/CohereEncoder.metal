// Cohere Transcribe 2 — FastConformer encoder Metal 4 kernels.
//
// The sequence GEMM kernels (`cohere_enc_gemm_*`, `cohere_enc_gemm_q8_*`) and
// the decoder's fused cross-attention key/value norm and transpose
// (`cohere_dec_cross_kv_prep`) are adapted from cohere-metal
// (https://github.com/BradleyFarquharson/cohere-metal, commits 4b6b50d and
// 03ee5b8c0597c8bd414875944ddacbac96985d58) via Yuwp:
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
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

// Function constants for shape specialization.
constant int FC_K [[function_constant(0)]];
constant int FC_N [[function_constant(1)]];
constant bool FC_BIAS [[function_constant(2)]];
constant bool FC_RES [[function_constant(3)]];
constant int FC_C [[function_constant(4)]];
constant int FC_KS [[function_constant(5)]];
constant int FC_HEADS [[function_constant(6)]];
constant int FC_HEAD_DIM [[function_constant(7)]];
constant float FC_EPS [[function_constant(8)]];
constant float FC_LOG2_BASE [[function_constant(9)]];

inline float cohere_round_bf(float x) {
    return static_cast<float>(static_cast<bfloat>(x));
}

// MLX's `Sigmoid` (mlx/backend/metal/kernels/unary_ops.h), rounded to bfloat.
inline float cohere_sigmoid_bf(float x) {
    const float y = 1.0f / (1.0f + metal::precise::exp(metal::abs(x)));
    return cohere_round_bf(x < 0.0f ? y : 1.0f - y);
}

// MARK: - Float32 -> BFloat16 cast

kernel void cohere_f32_to_bf16(
    const device float* x [[buffer(0)]],
    device bfloat* y [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    uint idx [[thread_position_in_grid]]
) {
    if (idx < count) {
        y[idx] = static_cast<bfloat>(x[idx]);
    }
}

// MARK: - Subsampler convolutions, SiLU, and flatten

struct CohereConv2dParams {
    int h_in;
    int w_in;
    int h_out;
    int w_out;
    int c_out;
};

/// Stage 0 subsampler: 3x3 stride-2 padding-1 Conv2d (C_in = 1) + optional bias + SiLU.
kernel void cohere_conv2d_s2_silu(
    const device bfloat* x [[buffer(0)]],
    const device bfloat* w [[buffer(1)]],
    const device bfloat* bias [[buffer(2)]],
    device bfloat* y [[buffer(3)]],
    constant CohereConv2dParams& p [[buffer(4)]],
    uint3 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    const int wo = int(gid.y);
    const int ho = int(gid.z);
    if (c >= p.c_out || wo >= p.w_out || ho >= p.h_out) return;

    float acc = 0.0f;
    const device bfloat* wc = w + size_t(c) * 9;
    for (int kh = 0; kh < 3; ++kh) {
        const int ih = ho * 2 + kh - 1;
        if (ih < 0 || ih >= p.h_in) continue;
        for (int kw = 0; kw < 3; ++kw) {
            const int iw = wo * 2 + kw - 1;
            if (iw < 0 || iw >= p.w_in) continue;
            acc += float(x[size_t(ih) * p.w_in + iw]) * float(wc[kh * 3 + kw]);
        }
    }
    float v = cohere_round_bf(acc);
    if (FC_BIAS) {
        v = cohere_round_bf(v + float(bias[c]));
    }
    y[(size_t(ho) * p.w_out + wo) * p.c_out + c] = static_cast<bfloat>(v * cohere_sigmoid_bf(v));
}

/// Stages 1..2 subsampler: depthwise 3x3 stride-2 padding-1 Conv2d + optional bias.
kernel void cohere_dw_conv2d_s2(
    const device bfloat* x [[buffer(0)]],
    const device bfloat* w [[buffer(1)]],
    const device bfloat* bias [[buffer(2)]],
    device bfloat* y [[buffer(3)]],
    constant CohereConv2dParams& p [[buffer(4)]],
    uint3 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    const int wo = int(gid.y);
    const int ho = int(gid.z);
    if (c >= p.c_out || wo >= p.w_out || ho >= p.h_out) return;

    float acc = 0.0f;
    const device bfloat* wc = w + size_t(c) * 9;
    for (int kh = 0; kh < 3; ++kh) {
        const int ih = ho * 2 + kh - 1;
        if (ih < 0 || ih >= p.h_in) continue;
        for (int kw = 0; kw < 3; ++kw) {
            const int iw = wo * 2 + kw - 1;
            if (iw < 0 || iw >= p.w_in) continue;
            acc += float(x[(size_t(ih) * p.w_in + iw) * p.c_out + c]) * float(wc[kh * 3 + kw]);
        }
    }
    float v = cohere_round_bf(acc);
    if (FC_BIAS) {
        v = cohere_round_bf(v + float(bias[c]));
    }
    y[(size_t(ho) * p.w_out + wo) * p.c_out + c] = static_cast<bfloat>(v);
}

kernel void cohere_silu_inplace(
    device bfloat* x [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    uint idx [[thread_position_in_grid]]
) {
    if (idx >= count) return;
    const float v = float(x[idx]);
    x[idx] = static_cast<bfloat>(v * cohere_sigmoid_bf(v));
}

struct CohereFlattenParams {
    int h;
    int w;
    int c;
};

/// Transposes `(H, W, C)` -> `(H, C, W)` flattened to `(H, C * W)`.
kernel void cohere_subsampler_flatten(
    const device bfloat* x [[buffer(0)]],
    device bfloat* y [[buffer(1)]],
    constant CohereFlattenParams& p [[buffer(2)]],
    uint3 gid [[thread_position_in_grid]]
) {
    const int ci = int(gid.x);
    const int wi = int(gid.y);
    const int hi = int(gid.z);
    if (ci >= p.c || wi >= p.w || hi >= p.h) return;
    y[(size_t(hi) * p.c + ci) * p.w + wi] = x[(size_t(hi) * p.w + wi) * p.c + ci];
}

// MARK: - Encoder GEMM (Metal 4 MPP matmul2d, adapted from cohere-metal)

template <int TM, int TN, int NSG>
inline void cohere_enc_gemm_impl(
    const device bfloat* x,
    const device bfloat* w,
    const device bfloat* bias,
    const device bfloat* res,
    device bfloat* y,
    int M,
    uint2 tgid
) {
    const int m0 = int(tgid.y) * TM;
    const int n0 = int(tgid.x) * TN;
    auto tX = tensor<device bfloat, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device bfloat*>(x), dextents<int32_t, 2>(FC_K, M)
    );
    auto tW = tensor<device bfloat, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device bfloat*>(w), dextents<int32_t, 2>(FC_K, FC_N)
    );
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        const int n = n0 + idx[0];
        const int m = m0 + idx[1];
        if (n >= FC_N || m >= M) continue;
        bfloat value = static_cast<bfloat>(acc[i]);
        if (FC_BIAS) {
            value = static_cast<bfloat>(static_cast<float>(value) + static_cast<float>(bias[n]));
        }
        if (FC_RES) {
            value = static_cast<bfloat>(static_cast<float>(value) + static_cast<float>(res[size_t(m) * FC_N + n]));
        }
        y[size_t(m) * FC_N + n] = value;
    }
}

kernel void cohere_enc_gemm_m8(
    const device bfloat* x [[buffer(0)]],
    const device bfloat* w [[buffer(1)]],
    const device bfloat* bias [[buffer(2)]],
    const device bfloat* res [[buffer(3)]],
    device bfloat* y [[buffer(4)]],
    constant int& M [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    cohere_enc_gemm_impl<8, 32, 2>(x, w, bias, res, y, M, tgid);
}

kernel void cohere_enc_gemm_m16(
    const device bfloat* x [[buffer(0)]],
    const device bfloat* w [[buffer(1)]],
    const device bfloat* bias [[buffer(2)]],
    const device bfloat* res [[buffer(3)]],
    device bfloat* y [[buffer(4)]],
    constant int& M [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    cohere_enc_gemm_impl<16, 32, 2>(x, w, bias, res, y, M, tgid);
}

// Native Metal 4 int8 sequence GEMM (adapted from cohere-metal `gemm_q8`):
// Y[M, N] = (X_bf16[M, K] · W_i8[N, K]^T) * rowScale[n] (+ bias[n]) (+ res[m, n]).
template <int TM, int TN, int NSG>
inline void cohere_enc_gemm_q8_impl(
    const device bfloat* x,
    const device int8_t* w,
    const device float* rowScale,
    const device bfloat* bias,
    const device bfloat* res,
    device bfloat* y,
    int M,
    uint2 tgid
) {
    const int m0 = int(tgid.y) * TM;
    const int n0 = int(tgid.x) * TN;
    auto tX = tensor<device bfloat, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device bfloat*>(x), dextents<int32_t, 2>(FC_K, M)
    );
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device int8_t*>(w), dextents<int32_t, 2>(FC_K, FC_N)
    );
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        const int n = n0 + idx[0];
        const int m = m0 + idx[1];
        if (n >= FC_N || m >= M) continue;
        float value = acc[i] * rowScale[n];
        if (FC_BIAS) {
            value += static_cast<float>(bias[n]);
        }
        if (FC_RES) {
            value += static_cast<float>(res[size_t(m) * FC_N + n]);
        }
        y[size_t(m) * FC_N + n] = static_cast<bfloat>(value);
    }
}

kernel void cohere_enc_gemm_q8_m8(
    const device bfloat* x [[buffer(0)]],
    const device int8_t* w [[buffer(1)]],
    const device float* rowScale [[buffer(2)]],
    const device bfloat* bias [[buffer(3)]],
    const device bfloat* res [[buffer(4)]],
    device bfloat* y [[buffer(5)]],
    constant int& M [[buffer(6)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    cohere_enc_gemm_q8_impl<8, 32, 2>(x, w, rowScale, bias, res, y, M, tgid);
}

kernel void cohere_enc_gemm_q8_m16(
    const device bfloat* x [[buffer(0)]],
    const device int8_t* w [[buffer(1)]],
    const device float* rowScale [[buffer(2)]],
    const device bfloat* bias [[buffer(3)]],
    const device bfloat* res [[buffer(4)]],
    device bfloat* y [[buffer(5)]],
    constant int& M [[buffer(6)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    cohere_enc_gemm_q8_impl<16, 32, 2>(x, w, rowScale, bias, res, y, M, tgid);
}

// MARK: - RMSNorm

/// Row-wise RMSNorm over `(M, FC_C)` with 256 threads (8 simdgroups) per row.
kernel void cohere_enc_rmsnorm(
    const device bfloat* x [[buffer(0)]],
    const device bfloat* w [[buffer(1)]],
    device bfloat* y [[buffer(2)]],
    constant int& M [[buffer(3)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    const int m = int(tgid);
    if (m >= M) return;

    const device bfloat* rowX = x + size_t(m) * FC_C;
    device bfloat* rowY = y + size_t(m) * FC_C;

    float ss = 0.0f;
    for (int d = int(tid); d < FC_C; d += 256) {
        const float v = float(rowX[d]);
        ss += v * v;
    }
    ss = simd_sum(ss);
    threadgroup float partial[8];
    if (lane == 0) partial[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float total = 0.0f;
    if (sg == 0) {
        const float val = lane < 8 ? partial[lane] : 0.0f;
        total = simd_sum(val);
        if (lane == 0) partial[0] = metal::precise::rsqrt(total / float(FC_C) + FC_EPS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const float inv = partial[0];
    for (int d = int(tid); d < FC_C; d += 256) {
        const float normed = cohere_round_bf(float(rowX[d]) * inv);
        rowY[d] = static_cast<bfloat>(float(w[d]) * normed);
    }
}

// MARK: - Bias-SwiGLU

/// `silu(gate + gateBias) * (up + upBias)` on stacked `[gate; up]` `(M, 2 * FC_C)`.
kernel void cohere_enc_bias_swiglu(
    const device bfloat* p [[buffer(0)]],
    const device bfloat* bias [[buffer(1)]],
    device bfloat* y [[buffer(2)]],
    constant int& M [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    const int m = int(gid.y);
    if (c >= FC_C || m >= M) return;

    const size_t base = size_t(m) * (2 * FC_C);
    float g = float(p[base + c]);
    float u = float(p[base + FC_C + c]);
    if (FC_BIAS) {
        g = cohere_round_bf(g + float(bias[c]));
        u = cohere_round_bf(u + float(bias[FC_C + c]));
    }
    const float s = cohere_sigmoid_bf(g);
    y[size_t(m) * FC_C + c] = static_cast<bfloat>(cohere_round_bf(g * s) * u);
}

// MARK: - Encoder QK RMSNorm + RoPE + transpose

/// Splits stacked `qkv (L, 3 * H * D)` into `Q, K, V (H, L, D)` with per-head
/// QK RMSNorm and rotate-half RoPE applied to Q and K.
/// Dispatched with `threadgroups = (L, H, 1)`, `threadsPerThreadgroup = (96, 1, 1)`.
kernel void cohere_enc_qkv_prep(
    const device bfloat* qkv [[buffer(0)]],
    const device bfloat* q_w [[buffer(1)]],
    const device bfloat* k_w [[buffer(2)]],
    device bfloat* q_out [[buffer(3)]],
    device bfloat* k_out [[buffer(4)]],
    device bfloat* v_out [[buffer(5)]],
    constant int& L [[buffer(6)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    const int t = int(tgid.x);
    const int h = int(tgid.y);
    if (t >= L || h >= FC_HEADS) return;

    const int D = FC_HEAD_DIM;
    const int PER = D / 32;
    const int HALF = D / 2;
    const int width = FC_HEADS * D;
    const size_t inRow = size_t(t) * (3 * width);
    const size_t outBase = (size_t(h) * L + t) * D + int(lane) * PER;

    if (sg == 2) {
        const device bfloat* vp = qkv + inRow + 2 * width + h * D + int(lane) * PER;
        for (int i = 0; i < PER; ++i) {
            v_out[outBase + i] = vp[i];
        }
        return;
    }

    const device bfloat* src = qkv + inRow + (sg == 0 ? 0 : width) + h * D;
    const device bfloat* nw = (sg == 0) ? q_w : k_w;

    float x[8];
    float ss = 0.0f;
    for (int i = 0; i < PER; ++i) {
        x[i] = float(src[int(lane) * PER + i]);
        ss += x[i] * x[i];
    }
    const float inv = metal::precise::rsqrt(simd_sum(ss) / float(D) + FC_EPS);
    for (int i = 0; i < PER; ++i) {
        x[i] = cohere_round_bf(float(nw[int(lane) * PER + i]) * cohere_round_bf(x[i] * inv));
    }

    // Rotate-half RoPE: dimension j pairs with j + D/2 on lane ^ 16.
    const bool upper = lane >= 16;
    for (int i = 0; i < PER; ++i) {
        const int j = int(lane % 16) * PER + i;
        const float inv_freq = metal::exp2(-(float(j) * (FC_LOG2_BASE / float(HALF))));
        const float theta = float(t) * inv_freq;
        const float c = metal::cos(theta);
        const float s = metal::sin(theta);
        const float other = simd_shuffle_xor(x[i], 16);
        x[i] = upper ? metal::fma(x[i], c, other * s) : metal::fma(x[i], c, -(other * s));
    }

    device bfloat* dst = (sg == 0) ? q_out : k_out;
    for (int i = 0; i < PER; ++i) {
        dst[outBase + i] = static_cast<bfloat>(x[i]);
    }
}

// MARK: - Encoder Bidirectional Attention

/// Bidirectional self-attention: float32 Q·K^T scores, float32 softmax,
/// probabilities rounded to `bfloat` before multiplying by V, transposed back to `(L, H * D)`.
/// Dispatched with `threadgroups = ((L + 3) / 4, H, 1)`, `threadsPerThreadgroup = (128, 1, 1)`.
kernel void cohere_enc_attention(
    const device bfloat* Q [[buffer(0)]],
    const device bfloat* K [[buffer(1)]],
    const device bfloat* V [[buffer(2)]],
    device bfloat* O [[buffer(3)]],
    constant int& L [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    const int t = int(tgid.x) * 4 + int(sg);
    const int h = int(tgid.y);
    if (t >= L || h >= FC_HEADS) return;

    const int D = FC_HEAD_DIM;
    const int PER = D / 32;
    const float scale = metal::rsqrt(float(D));
    const size_t headBase = size_t(h) * L * D;

    float q_reg[8];
    const device bfloat* qp = Q + headBase + size_t(t) * D + int(lane) * PER;
    for (int i = 0; i < PER; ++i) {
        q_reg[i] = float(qp[i]) * scale;
    }

    float acc[8];
    for (int i = 0; i < PER; ++i) acc[i] = 0.0f;

    threadgroup float scores_tg[4][512];

    if (L <= 512) {
        threadgroup float* scores = scores_tg[sg];
        float row_max = -1e30f;
        for (int s = 0; s < L; ++s) {
            const device bfloat* kp = K + headBase + size_t(s) * D + int(lane) * PER;
            float dotv = 0.0f;
            for (int i = 0; i < PER; ++i) {
                dotv += q_reg[i] * float(kp[i]);
            }
            const float score = simd_sum(dotv);
            if (lane == 0) scores[s] = score;
            row_max = max(row_max, score);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        float sum_exp = 0.0f;
        for (int s = int(lane); s < L; s += 32) {
            const float e = metal::precise::exp(scores[s] - row_max);
            scores[s] = e;
            sum_exp += e;
        }
        const float inv_sum = 1.0f / simd_sum(sum_exp);
        simdgroup_barrier(mem_flags::mem_threadgroup);

        for (int s = 0; s < L; ++s) {
            const float p = cohere_round_bf(scores[s] * inv_sum);
            const device bfloat* vp = V + headBase + size_t(s) * D + int(lane) * PER;
            for (int i = 0; i < PER; ++i) {
                acc[i] += p * float(vp[i]);
            }
        }
    } else {
        // Fallback for sequences longer than 512 encoded frames: 2-pass exact softmax.
        float row_max = -1e30f;
        float sum_exp = 0.0f;
        for (int s = 0; s < L; ++s) {
            const device bfloat* kp = K + headBase + size_t(s) * D + int(lane) * PER;
            float dotv = 0.0f;
            for (int i = 0; i < PER; ++i) dotv += q_reg[i] * float(kp[i]);
            const float score = simd_sum(dotv);
            const float m_new = max(row_max, score);
            sum_exp = sum_exp * metal::precise::exp(row_max - m_new) + metal::precise::exp(score - m_new);
            row_max = m_new;
        }
        const float inv_sum = 1.0f / sum_exp;
        for (int s = 0; s < L; ++s) {
            const device bfloat* kp = K + headBase + size_t(s) * D + int(lane) * PER;
            float dotv = 0.0f;
            for (int i = 0; i < PER; ++i) dotv += q_reg[i] * float(kp[i]);
            const float score = simd_sum(dotv);
            const float p = cohere_round_bf(metal::precise::exp(score - row_max) * inv_sum);
            const device bfloat* vp = V + headBase + size_t(s) * D + int(lane) * PER;
            for (int i = 0; i < PER; ++i) {
                acc[i] += p * float(vp[i]);
            }
        }
    }

    device bfloat* op = O + (size_t(t) * FC_HEADS + h) * D + int(lane) * PER;
    for (int i = 0; i < PER; ++i) {
        op[i] = static_cast<bfloat>(acc[i]);
    }
}

// MARK: - Encoder Convolution Module (GLU + Depthwise Conv + BatchNorm + SiLU)

/// Exact port of Yuwp's `cohere_enc_glu_depthwise`.
kernel void cohere_enc_glu_depthwise(
    const device bfloat* p [[buffer(0)]],
    const device bfloat* glu_b [[buffer(1)]],
    const device bfloat* w [[buffer(2)]],
    const device bfloat* b [[buffer(3)]],
    const device float* scale [[buffer(4)]],
    const device float* shift [[buffer(5)]],
    device bfloat* y [[buffer(6)]],
    constant int& L [[buffer(7)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    const int t = int(gid.y);
    if (c >= FC_C || t >= L) return;

    const float aBias = float(glu_b[c]);
    const float bBias = float(glu_b[FC_C + c]);
    float acc = 0.0f;
    for (int k = 0; k < FC_KS; ++k) {
        const int s = t + k - (FC_KS - 1) / 2;
        if (s < 0 || s >= L) continue;
        const float a = cohere_round_bf(float(p[size_t(s) * 2 * FC_C + c]) + aBias);
        const float bv = cohere_round_bf(float(p[size_t(s) * 2 * FC_C + FC_C + c]) + bBias);
        acc += cohere_round_bf(a * cohere_sigmoid_bf(bv)) * float(w[c * FC_KS + k]);
    }
    const float convolved = cohere_round_bf(cohere_round_bf(acc) + float(b[c]));
    const float normalized = cohere_round_bf(convolved * scale[c] + shift[c]);
    y[size_t(t) * FC_C + c] = static_cast<bfloat>(normalized * cohere_sigmoid_bf(normalized));
}

// MARK: - Decoder Cross-Attention KV Preparation

struct CohereCrossKVPrepParams {
    int frames;
    int totalHeadsPerFrame; // 2 * decLayers * decHeads
};

/// Extracts every decoder layer's cross-attention K (with per-head RMSNorm) and V
/// from the stacked projection `(frames, totalHeadsPerFrame, D)` into contiguous
/// `(layers, H, frames, D)` buffers, in one dispatch (the fused norm/transpose of
/// cohere-metal's `cross_kv_norm_transpose`). `k_norm_w` is `(layers, D)`.
/// Dispatched with `threadgroups = (frames, H, layers)`, `threadsPerThreadgroup = (64, 1, 1)`.
kernel void cohere_dec_cross_kv_prep(
    const device bfloat* stacked [[buffer(0)]],
    const device bfloat* k_norm_w [[buffer(1)]],
    device bfloat* keys_out [[buffer(2)]],
    device bfloat* values_out [[buffer(3)]],
    constant CohereCrossKVPrepParams& p [[buffer(4)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    const int t = int(tgid.x);
    const int h = int(tgid.y);
    const int layer = int(tgid.z);
    if (t >= p.frames || h >= FC_HEADS) return;

    const int D = FC_HEAD_DIM;
    const int PER = D / 32;
    const int layerBaseHead = 2 * layer * FC_HEADS;
    const size_t frameBase = size_t(t) * p.totalHeadsPerFrame * D;
    const size_t outBase = ((size_t(layer) * FC_HEADS + h) * p.frames + t) * D + int(lane) * PER;
    k_norm_w += layer * D;

    if (sg == 0) {
        const device bfloat* src = stacked + frameBase + size_t(layerBaseHead + h) * D;
        float x[8];
        float ss = 0.0f;
        for (int i = 0; i < PER; ++i) {
            x[i] = float(src[int(lane) * PER + i]);
            ss += x[i] * x[i];
        }
        const float inv = metal::precise::rsqrt(simd_sum(ss) / float(D) + FC_EPS);
        for (int i = 0; i < PER; ++i) {
            const float normed = cohere_round_bf(x[i] * inv);
            keys_out[outBase + i] = static_cast<bfloat>(float(k_norm_w[int(lane) * PER + i]) * normed);
        }
    } else {
        const device bfloat* src = stacked + frameBase + size_t(layerBaseHead + FC_HEADS + h) * D + int(lane) * PER;
        for (int i = 0; i < PER; ++i) {
            values_out[outBase + i] = src[i];
        }
    }
}
