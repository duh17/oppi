// Cohere Transcribe 2 — word timestamp & word boundary alignment head Metal 4 kernels.
//
// fp32 throughout, as the reference keeps these heads (`_keep_in_fp32_modules_strict`):
// float weights and activations, float accumulation. Every projection and convolution
// of both heads is one kernel, `cohere_head_conv`: a stride-1 dilated 1-D convolution
// over row-major `(frames, channels)` activations as a sum over taps of Metal 4 MPP
// `matmul2d` products (a linear map is the one-tap case).

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

constant bool FC_HEAD_GELU [[function_constant(0)]];
constant bool FC_HEAD_ACCUM [[function_constant(1)]];

// Output tile of `cohere_head_conv`; `CohereAlignmentHeads` dispatches by the same sizes.
constant constexpr int COHERE_HEAD_TM = 32;
constant constexpr int COHERE_HEAD_TN = 64;
constant constexpr int COHERE_HEAD_NSG = 4;

struct CohereHeadConvParams {
    int rows;        // output frames M
    int cols;        // output channels N
    int in_channels; // input channels per tap
    int input_rows;  // rows readable from input row 0 (real rows plus zero trailing padding)
    int taps;
    int dilation;
    int padding;
    int valid_rows;  // output rows at and past this one store zero
};

// Float32 erf from MLX's `erf.h` (MIT, Copyright © 2023 Apple Inc.), itself based on njuffa's
// `erff` (https://stackoverflow.com/a/35148199), with `-expm1f(r)` replaced by `1 - exp(r)`.
inline float cohere_head_erf(float a) {
    const float t = metal::abs(a);
    const float s = a * a;
    float r;
    if (t > 0.927734375f) {
        r = metal::fma(-1.72853470e-5f, t, 3.83197126e-4f);
        const float u = metal::fma(-3.88396438e-3f, t, 2.42546219e-2f);
        r = metal::fma(r, s, u);
        r = metal::fma(r, t, -1.06777877e-1f);
        r = metal::fma(r, t, -6.34846687e-1f);
        r = metal::fma(r, t, -1.28717512e-1f);
        r = metal::fma(r, t, -t);
        r = 1.0f - metal::precise::exp(r);
        r = metal::copysign(r, a);
    } else {
        r = -5.96761703e-4f;
        r = metal::fma(r, s, 4.99119423e-3f);
        r = metal::fma(r, s, -2.67681349e-2f);
        r = metal::fma(r, s, 1.12819925e-1f);
        r = metal::fma(r, s, -3.76125336e-1f);
        r = metal::fma(r, s, 1.28379166e-1f);
        r = metal::fma(r, a, a);
    }
    return r;
}

/// `y[m, n] (+)= Σ_tap Σ_c x[m + tap * dilation - padding, c] · w[tap, n, c] + bias[n]`, then exact
/// GELU with `FC_HEAD_GELU`, added into `y` with `FC_HEAD_ACCUM`. `x` row 0 is the first real
/// frame; a convolution's input keeps `padding` zero rows before it and `input_rows - rows` after.
kernel void cohere_head_conv(
    const device float* x [[buffer(0)]],
    const device float* w [[buffer(1)]],
    const device float* bias [[buffer(2)]],
    device float* y [[buffer(3)]],
    constant CohereHeadConvParams& p [[buffer(4)]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    const int m0 = int(tgid.y) * COHERE_HEAD_TM;
    const int n0 = int(tgid.x) * COHERE_HEAD_TN;
    const int cin = p.in_channels;
    constexpr auto desc = matmul2d_descriptor(
        COHERE_HEAD_TM, COHERE_HEAD_TN, static_cast<int>(dynamic_extent), false, true, false,
        matmul2d_descriptor::mode::multiply_accumulate
    );
    matmul2d<desc, execution_simdgroups<COHERE_HEAD_NSG>> op;

    auto tX0 = tensor<device float, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device float*>(x), dextents<int32_t, 2>(cin, p.input_rows)
    );
    auto tW0 = tensor<device float, dextents<int32_t, 2>, tensor_inline>(
        const_cast<device float*>(w), dextents<int32_t, 2>(cin, p.cols)
    );
    auto mX0 = tX0.slice(0, m0);
    auto mW0 = tW0.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX0), decltype(mW0), float>();
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (acc.is_valid_element(i)) acc[i] = 0.0f;
    }

    for (int tap = 0; tap < p.taps; ++tap) {
        const int shift = tap * p.dilation - p.padding;
        auto tX = tensor<device float, dextents<int32_t, 2>, tensor_inline>(
            const_cast<device float*>(x + shift * cin), dextents<int32_t, 2>(cin, p.input_rows - shift)
        );
        auto tW = tensor<device float, dextents<int32_t, 2>, tensor_inline>(
            const_cast<device float*>(w + size_t(tap) * size_t(p.cols) * size_t(cin)), dextents<int32_t, 2>(cin, p.cols)
        );
        auto mX = tX.slice(0, m0);
        auto mW = tW.slice(0, n0);
        op.run(mX, mW, acc);
    }

    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        const int n = n0 + idx[0];
        const int m = m0 + idx[1];
        if (n >= p.cols || m >= p.rows) continue;
        float value = acc[i] + bias[n];
        if (FC_HEAD_GELU) {
            value = value * 0.5f * (1.0f + cohere_head_erf(value * 0.70710678118654752f));
        }
        if (m >= p.valid_rows) value = 0.0f;
        device float* out = y + size_t(m) * size_t(p.cols) + n;
        if (FC_HEAD_ACCUM) {
            *out += value;
        } else {
            *out = value;
        }
    }
}

/// Per row of `logits` `(rows, vocab)`: `out[row, i] = logits[row, classes[i]] - logSumExp(logits[row, :])`.
/// One 256-thread threadgroup per row.
kernel void cohere_head_log_softmax_select(
    const device float* logits [[buffer(0)]],
    const device int* classes [[buffer(1)]],
    device float* out [[buffer(2)]],
    constant int& vocab [[buffer(3)]],
    constant int& classCount [[buffer(4)]],
    uint row [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    const device float* r = logits + size_t(row) * size_t(vocab);
    threadgroup float partial[8];

    float localMax = -INFINITY;
    for (int v = int(tid); v < vocab; v += 256) localMax = metal::max(localMax, r[v]);
    localMax = simd_max(localMax);
    if (lane == 0) partial[sg] = localMax;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float rowMax = simd_max(partial[lane & 7]);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float localSum = 0.0f;
    for (int v = int(tid); v < vocab; v += 256) localSum += metal::precise::exp(r[v] - rowMax);
    localSum = simd_sum(localSum);
    if (lane == 0) partial[sg] = localSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float total = simd_sum(lane < 8 ? partial[lane] : 0.0f);
    const float lse = rowMax + metal::precise::log(total);

    device float* o = out + size_t(row) * size_t(classCount);
    for (int i = int(tid); i < classCount; i += 256) o[i] = r[classes[i]] - lse;
}

struct CohereHeadExpandParams {
    int frames;    // spectrogram frames that get an encoder frame
    int channels;
    int subframes;
};

/// `x[f, c] += encoder[f / subframes, c] + subframeEmbeddings[f % subframes, c]`.
kernel void cohere_head_expand_add(
    device float* x [[buffer(0)]],
    const device float* encoder [[buffer(1)]],
    const device float* subframeEmbeddings [[buffer(2)]],
    constant CohereHeadExpandParams& p [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    const int f = int(gid.y);
    if (c >= p.channels || f >= p.frames) return;
    const float add = encoder[(f / p.subframes) * p.channels + c] + subframeEmbeddings[(f % p.subframes) * p.channels + c];
    x[size_t(f) * size_t(p.channels) + c] += add;
}

struct CohereHeadNormParams {
    int count;   // valid elements: valid frames × channels
    int groups;  // threadgroups of the partial-sum passes
    int channels;
    int rows;    // rows written: the valid frames, then zeros
};

// Σ of the first `groups` floats of `partials`, broadcast to the threadgroup.
inline float cohere_head_partials_total(
    const device float* partials,
    int groups,
    threadgroup float* scratch,
    uint tid,
    uint lane,
    uint sg
) {
    float v = 0.0f;
    for (int i = int(tid); i < groups; i += 256) v += partials[i];
    v = simd_sum(v);
    if (lane == 0) scratch[sg] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float total = simd_sum(lane < 8 ? scratch[lane] : 0.0f);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return total;
}

/// Single-group GroupNorm statistics over the first `count` elements of `x`, in two passes of
/// `groups` 256-thread threadgroups: `stage` 0 writes partial sums to `partials[0 ..< groups]`,
/// `stage` 1 partial squared deviations from their mean to `partials[groups ..< 2 * groups]`.
kernel void cohere_head_norm_partials(
    const device float* x [[buffer(0)]],
    device float* partials [[buffer(1)]],
    constant CohereHeadNormParams& p [[buffer(2)]],
    constant int& stage [[buffer(3)]],
    uint group [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    threadgroup float scratch[8];
    const float mean = stage == 0
        ? 0.0f
        : cohere_head_partials_total(partials, p.groups, scratch, tid, lane, sg) / float(p.count);
    const int stride = p.groups * 256;
    float v = 0.0f;
    for (int i = int(group) * 256 + int(tid); i < p.count; i += stride) {
        const float d = x[i] - mean;
        v += stage == 0 ? x[i] : d * d;
    }
    v = simd_sum(v);
    if (lane == 0) scratch[sg] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        const float total = simd_sum(lane < 8 ? scratch[lane] : 0.0f);
        if (lane == 0) partials[(stage == 0 ? 0 : p.groups) + int(group)] = total;
    }
}

/// `y = (x - mean) / sqrt(var + 1e-5) * weight[c] + bias[c]` over the first `count` elements
/// (the valid frames) and zero for the rest of `rows × channels`. 256 threads per threadgroup.
kernel void cohere_head_group_norm(
    const device float* x [[buffer(0)]],
    const device float* partials [[buffer(1)]],
    const device float* weight [[buffer(2)]],
    const device float* bias [[buffer(3)]],
    device float* y [[buffer(4)]],
    constant CohereHeadNormParams& p [[buffer(5)]],
    uint gid [[thread_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]]
) {
    threadgroup float scratch[8];
    const float sum = cohere_head_partials_total(partials, p.groups, scratch, tid, lane, sg);
    const float squares = cohere_head_partials_total(partials + p.groups, p.groups, scratch, tid, lane, sg);
    const int i = int(gid);
    if (i >= p.rows * p.channels) return;
    if (i >= p.count) {
        y[i] = 0.0f;
        return;
    }
    const float mean = sum / float(p.count);
    const float invStd = 1.0f / metal::precise::sqrt(squares / float(p.count) + 1e-5f);
    const int c = i % p.channels;
    y[i] = (x[i] - mean) * (weight[c] * invStd) + bias[c];
}
