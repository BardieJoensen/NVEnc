// -----------------------------------------------------------------------------------------
// NVEnc by rigaya
// -----------------------------------------------------------------------------------------
//
// The MIT License
//
// Copyright (c) 2026 NVEnc contributors
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
//
// Flat-block scoring, lag-3 AR modeling, strength fitting, and AV1 parameter
// quantization follow the design in libaom aom_dsp/noise_model.c.  That source
// is Copyright (c) 2017 Alliance for Open Media and is licensed under the BSD
// 2-Clause License and Alliance for Open Media Patent License 1.0.  This file
// is an independent CUDA implementation and does not require libaom at runtime.
// ------------------------------------------------------------------------------------------

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <deque>
#include <limits>
#include <numeric>
#include <utility>
#include <vector>

#include "NVEncFilterFilmGrain.h"
#include "NVEncFilmGrainRecovery.h"
#include "NVEncFilmGrainSourceGuard.h"
#include "NVEncFilmGrainTraining.h"
#include "NVEncFilmGrainModel.h"
#include "NVEncFilterDegrain.h"
#include "NVEncFilterDenoiseFFT3D.h"
#include "NVEncUtil.h"

#pragma warning(push)
#pragma warning(disable: 4819)
#include <cuda_runtime.h>
#include <device_launch_parameters.h>
#pragma warning(pop)

using namespace fgsmodel;

namespace {

constexpr float FGS_DETAIL_COHERENCE_LOW = 0.12f;
constexpr float FGS_DETAIL_COHERENCE_HIGH = 0.18f;
constexpr float FGS_AUTO_RETAIN_SCALE = 1.5f;
constexpr float FGS_AUTO_RETAIN_MAX = 0.5f;
constexpr float FGS_AUTO_RETAIN_STEP = 0.05f;
constexpr int FGS_MODEL_CANDIDATE_FRAMES = 3;
constexpr int FGS_MODEL_MIN_UPDATE_FRAMES = 24;
constexpr float FGS_SCENE_MEAN_DELTA_8BIT = 12.0f;
constexpr float FGS_SCENE_BLOCK_DELTA_8BIT = 20.0f;
constexpr float FGS_SCENE_CHANGED_BLOCK_FRACTION = 0.65f;
constexpr int FGS_FLAT_THREADS = 128;
constexpr int FGS_BILATERAL_BLOCK_X = 32;
constexpr int FGS_BILATERAL_BLOCK_Y = 8;
constexpr int FGS_BILATERAL_RADIUS = 2;

// Separate source evidence from the 32x32 statistical model. A quiet 16x16
// island inside a textured model block must not inherit that block's grain.
constexpr int FGS_QUIET_SIZE = FGS_BLOCK_SIZE / 2;
struct FilmGrainQuietSourceMetric {
    float mean;
    float sigma;
    float minCode;
    float maxCode;
    float chromaMean[2];
    float chromaSigma[2];
};

struct FilmGrainBlockMetric {
    float mean;
    float sigma;
    float minCode;
    float maxCode;
    float score;
    float coherence;
    float repeatability;
    float tensorXX;
    float tensorXY;
    float tensorYY;
    float spatialCorrelation;
    float chromaMean[2];
    float chromaSigma[2];
    uint32_t flat;
    FilmGrainQuietSourceMetric sourceRegions[4];
    FilmGrainQuietSourceMetric sourceVarianceRegions[16];
};

// Integer moments keep exactly constant 8/10-bit colour exactly constant.
// Subtracting large floating-point moments would lose weak source variance.
// Each independent warp/subwarp owns one region; no new global pixel reads.
template<int lanes, typename TileType>
__device__ FilmGrainQuietSourceMetric quiet_source_region(const TileType *tile,
    const int pitch, const int x0, const int y0, const int width, const int height,
    const int lane) {
    const int count = max(0, width) * max(0, height);
    uint32_t sum = 0, square = 0;
    int minimum = 65535, maximum = 0;
    for (int i = lane; i < count; i += lanes) {
        const int value = static_cast<int>(tile[(y0 + i / width) * pitch + x0 + i % width]);
        sum += value;
        square += value * value;
        minimum = min(minimum, value);
        maximum = max(maximum, value);
    }
    for (int offset = lanes / 2; offset; offset >>= 1) {
        sum += __shfl_down_sync(0xffffffffu, sum, offset, lanes);
        square += __shfl_down_sync(0xffffffffu, square, offset, lanes);
        minimum = min(minimum, __shfl_down_sync(0xffffffffu, minimum, offset, lanes));
        maximum = max(maximum, __shfl_down_sync(0xffffffffu, maximum, offset, lanes));
    }
    FilmGrainQuietSourceMetric result = {};
    if (lane == 0 && count) {
        const uint64_t numerator = static_cast<uint64_t>(count) * square
            - static_cast<uint64_t>(sum) * sum;
        result.mean = static_cast<float>(sum) / count;
        result.sigma = sqrtf(static_cast<float>(numerator) / (count * count));
        result.minCode = static_cast<float>(minimum);
        result.maxCode = static_cast<float>(maximum);
    }
    return result;
}

__device__ inline void atomic_add_i64(int64_t *address, const int64_t value) {
    atomicAdd(reinterpret_cast<unsigned long long *>(address), static_cast<unsigned long long>(value));
}

__device__ inline void atomic_add_u64(uint64_t *address, const uint64_t value) {
    atomicAdd(reinterpret_cast<unsigned long long *>(address), static_cast<unsigned long long>(value));
}

__device__ inline void atomic_add_f64(double *address, const double value) {
#if !defined(__CUDA_ARCH__) || __CUDA_ARCH__ >= 600
    atomicAdd(address, value);
#else
    auto addr = reinterpret_cast<unsigned long long *>(address);
    auto old = *addr;
    unsigned long long assumed;
    do {
        assumed = old;
        old = atomicCAS(addr, assumed,
            __double_as_longlong(value + __longlong_as_double(assumed)));
    } while (assumed != old);
#endif
}

template<typename Type, int shift>
__device__ inline int load_code(const uint8_t *ptr, const int pitch, const int x, const int y, const int component = 0, const int components = 1) {
    const auto row = reinterpret_cast<const Type *>(ptr + static_cast<size_t>(y) * pitch);
    return static_cast<int>(row[x * components + component]) >> shift;
}

template<typename Type, int shift>
__device__ inline void store_code(uint8_t *ptr, const int pitch, const int x, const int y, const int value,
    const int component = 0, const int components = 1) {
    auto row = reinterpret_cast<Type *>(ptr + static_cast<size_t>(y) * pitch);
    row[x * components + component] = static_cast<Type>(value << shift);
}


// Directional gradients miss balanced crosshatch/weave. Repeated structure in
// adjacent source frames supplies a separate confidence signal. This never
// blends historical pixels: confidence only reduces current-frame smoothing.
// Nine small integer translations cover modest motion without a frame search.
template<typename Type, int shift>
__global__ void kernel_fgs_detail_repeatability(const uint8_t *__restrict__ src, const int pitch,
    const uint8_t *__restrict__ reference, const int referencePitch,
    const int width, const int height, const int blocksX, const int depthScale,
    FilmGrainBlockMetric *__restrict__ metrics, float *__restrict__ previousConfidence) {
    const int index = blockIdx.x;
    const int lane = threadIdx.x;
    const int candidate = threadIdx.y;
    const int x0 = (index % blocksX) * FGS_BLOCK_SIZE;
    const int y0 = (index / blocksX) * FGS_BLOCK_SIZE;
    // Partial edge blocks retain the existing directional protection.
    if (x0 + FGS_BLOCK_SIZE > width || y0 + FGS_BLOCK_SIZE > height) {
        if (lane == 0 && candidate == 0) {
            metrics[index].repeatability = 0.0f;
            previousConfidence[index] = 0.0f;
        }
        return;
    }
    // All nine candidates reuse the same two 32x32 tiles. Stage each
    // source sample once instead of issuing overlapping global loads for
    // every candidate's 2x2 averages. Keep integer samples and sum order.
    __shared__ int currentTile[FGS_BLOCK_SIZE * FGS_BLOCK_SIZE];
    __shared__ int referenceTile[FGS_BLOCK_SIZE * FGS_BLOCK_SIZE];
    for (int pixel = candidate * 32 + lane; pixel < FGS_BLOCK_SIZE * FGS_BLOCK_SIZE; pixel += 32 * 9) {
        const int x = x0 + pixel % FGS_BLOCK_SIZE;
        const int y = y0 + pixel / FGS_BLOCK_SIZE;
        currentTile[pixel] = load_code<Type, shift>(src, pitch, x, y);
        referenceTile[pixel] = load_code<Type, shift>(reference, referencePitch, x, y);
    }
    __syncthreads();
    const int dx = (candidate % 3 - 1) * 2;
    const int dy = (candidate / 3 - 1) * 2;
    // A 14x14 grid of 2x2 averages suppresses independent fine grain. Remove
    // the best-fit plane so a smooth ramp cannot masquerade as fine detail.
    constexpr int samples = 14 * 14;
    constexpr float planeNorm = 3185.0f; // sum(x*x) == sum(y*y) on that grid
    float sums[9] = {};
    for (int sample = lane; sample < samples; sample += 32) {
        const float x = static_cast<float>(sample % 14) - 6.5f;
        const float y = static_cast<float>(sample / 14) - 6.5f;
        const int sx = 2 * (1 + sample % 14);
        const int sy = 2 * (1 + sample / 14);
        float a = 0.0f, b = 0.0f;
#pragma unroll
        for (int py = 0; py < 2; ++py) {
#pragma unroll
            for (int px = 0; px < 2; ++px) {
                a += currentTile[(sy + py) * FGS_BLOCK_SIZE + sx + px];
                b += referenceTile[(sy + dy + py) * FGS_BLOCK_SIZE + sx + dx + px];
            }
        }
        a = a * (0.25f / depthScale) - 128.0f;
        b = b * (0.25f / depthScale) - 128.0f;
        sums[0] += a;       sums[1] += b;
        sums[2] += a * x;   sums[3] += a * y;
        sums[4] += b * x;   sums[5] += b * y;
        sums[6] += a * a;   sums[7] += b * b;
        sums[8] += a * b;
    }
#pragma unroll
    for (int offset = 16; offset > 0; offset >>= 1) {
#pragma unroll
        for (int stat = 0; stat < 9; ++stat) {
            sums[stat] += __shfl_down_sync(0xffffffffu, sums[stat], offset);
        }
    }
    __shared__ float confidence[9];
    if (lane == 0) {
        const float va = (sums[6] - sums[0] * sums[0] / samples
            - (sums[2] * sums[2] + sums[3] * sums[3]) / planeNorm) / samples;
        const float vb = (sums[7] - sums[1] * sums[1] / samples
            - (sums[4] * sums[4] + sums[5] * sums[5]) / planeNorm) / samples;
        const float covariance = (sums[8] - sums[0] * sums[1] / samples
            - (sums[2] * sums[4] + sums[3] * sums[5]) / planeNorm) / samples;
        const bool compatible = va >= 4.0f && vb >= 4.0f && va <= 4.0f * vb && vb <= 4.0f * va
            && fabsf(sums[0] - sums[1]) <= samples * FGS_SCENE_MEAN_DELTA_8BIT;
        const float correlation = compatible ? covariance / sqrtf(va * vb) : 0.0f;
        confidence[candidate] = fminf(1.0f, fmaxf(0.0f, (correlation - 0.4f) / 0.3f));
    }
    __syncthreads();
    if (lane == 0 && candidate == 0) {
        float best = 0.0f;
        for (int i = 0; i < 9; ++i) best = fmaxf(best, confidence[i]);
        // Require two consecutive agreeing frame pairs; drop protection at
        // once when agreement disappears. This limits accidental grain matches.
        metrics[index].repeatability = fminf(best, previousConfidence[index]);
        previousConfidence[index] = best;
    }
}

static RGY_ERR detail_repeatability(const RGYFrameInfo *source, const RGYFrameInfo *reference,
    FilmGrainBlockMetric *metrics, float *confidence, const int blocksX, const int blocksY,
    const int depthScale, cudaStream_t stream) {
    const auto a = getPlane(source, RGY_PLANE_Y);
    const auto b = getPlane(reference, RGY_PLANE_Y);
    const dim3 threads(32, 9);
    const int blocks = blocksX * blocksY;
    switch (source->csp) {
    case RGY_CSP_NV12:
    case RGY_CSP_YV12:
        kernel_fgs_detail_repeatability<uint8_t, 0><<<blocks, threads, 0, stream>>>(
            a.ptr[0], a.pitch[0], b.ptr[0], b.pitch[0], a.width, a.height, blocksX, depthScale, metrics, confidence);
        break;
    case RGY_CSP_YV12_10:
        kernel_fgs_detail_repeatability<uint16_t, 0><<<blocks, threads, 0, stream>>>(
            a.ptr[0], a.pitch[0], b.ptr[0], b.pitch[0], a.width, a.height, blocksX, depthScale, metrics, confidence);
        break;
    case RGY_CSP_P010:
        kernel_fgs_detail_repeatability<uint16_t, 6><<<blocks, threads, 0, stream>>>(
            a.ptr[0], a.pitch[0], b.ptr[0], b.pitch[0], a.width, a.height, blocksX, depthScale, metrics, confidence);
        break;
    default:
        return RGY_ERR_UNSUPPORTED;
    }
    return err_to_rgy(cudaGetLastError());
}

// One shared allocation serves both full and partial block specializations.
struct FilmGrainFlatMetricsShared {
    int tile[FGS_BLOCK_SIZE * FGS_BLOCK_SIZE];
    FilmGrainQuietSourceMetric sourceRegions[4];
    FilmGrainQuietSourceMetric sourceVarianceRegions[16];
    float reduce0[FGS_FLAT_THREADS];
    float reduce1[FGS_FLAT_THREADS];
    float reduce2[FGS_FLAT_THREADS];
    float reduce3[FGS_FLAT_THREADS];
    float reduce4[FGS_FLAT_THREADS];
    float reduce5[FGS_FLAT_THREADS];
    int reduceCount[FGS_FLAT_THREADS];
    float reduceMin[FGS_FLAT_THREADS];
    float reduceMax[FGS_FLAT_THREADS];
    float minimum;
    float maximum;
    float mean;
    float planeX;
    float planeY;
};

template<typename Type, int shift, bool fullBlock>
__device__ inline void fgs_flat_metrics_block(FilmGrainFlatMetricsShared& shared,
    const uint8_t *__restrict__ src, const int pitch, const int x0, const int y0,
    const int bwIn, const int bhIn, const int blockIndex, const int bitDepth,
    FilmGrainBlockMetric *__restrict__ metrics) {
    static_assert(FGS_BLOCK_SIZE == 32, "fullBlock index math assumes 32x32 blocks");
    const int tid = threadIdx.x;
    const int bw = fullBlock ? FGS_BLOCK_SIZE : bwIn;
    const int bh = fullBlock ? FGS_BLOCK_SIZE : bhIn;
    const int count = bw * bh;
    auto pixelX = [bw](const int index) { return fullBlock ? (index & (FGS_BLOCK_SIZE - 1)) : index % bw; };
    auto pixelY = [bw](const int index) { return fullBlock ? (index >> 5) : index / bw; };
    // Both passes below walk the same block, and the gradient pass adds four
    // neighbour taps per pixel -- about six global loads per pixel in total.
    // Those taps are guarded to stay strictly inside the block, so the whole
    // working set is bw*bh with no halo.  Stage it in shared memory once and
    // read every later tap from there, preserving the sample values and the
    // arithmetic order used below.
    auto& tile = shared.tile;
    for (int index = tid; index < count; index += FGS_FLAT_THREADS) {
        tile[index] = load_code<Type, shift>(src, pitch, x0 + pixelX(index), y0 + pixelY(index));
    }
    __syncthreads();

    auto& sourceRegions = shared.sourceRegions;
    const int region = tid / 32;
    const int regionX = (region % 2) * FGS_QUIET_SIZE;
    const int regionY = (region / 2) * FGS_QUIET_SIZE;
    const auto sourceRegion = quiet_source_region<32>(tile, bw, regionX, regionY,
        min(FGS_QUIET_SIZE, bw - regionX), min(FGS_QUIET_SIZE, bh - regionY), tid % 32);
    if (tid % 32 == 0) sourceRegions[region] = sourceRegion;
    // Reuse the staged source for 8x8 luma evidence. Each eight-lane group
    // owns one region; no new global source read, kernel or synchronization.
    auto& sourceVarianceRegions = shared.sourceVarianceRegions;
    const int varianceRegion = tid / 8;
    const int varianceX = (varianceRegion % 4) * 8;
    const int varianceY = (varianceRegion / 4) * 8;
    const auto sourceVarianceRegion = quiet_source_region<8>(tile, bw, varianceX, varianceY,
        min(8, bw - varianceX), min(8, bh - varianceY), tid % 8);
    if (tid % 8 == 0) sourceVarianceRegions[varianceRegion] = sourceVarianceRegion;
    __syncthreads();

    // Consumer NVIDIA GPUs have very low FP64 throughput. None of these
    // per-32x32-block values needs double precision: variance is accumulated
    // from the fitted residual directly, so there is no large mean-square
    // cancellation even with 10-bit input.
    float localSum = 0.0f;
    float localSumX = 0.0f;
    float localSumY = 0.0f;
    float localNormX = 0.0f;
    float localNormY = 0.0f;
    float localMin = 65535.0f;
    float localMax = 0.0f;
    for (int index = tid; index < count; index += FGS_FLAT_THREADS) {
        const int x = pixelX(index);
        const int y = pixelY(index);
        const float yn = (2.0f * y - (bh - 1)) / bh;
        const float xn = (2.0f * x - (bw - 1)) / bw;
        const float value = static_cast<float>(tile[index]);
        localSum += value;
        localMin = fminf(localMin, value);
        localMax = fmaxf(localMax, value);
        localSumX += value * xn;
        localSumY += value * yn;
        localNormX += xn * xn;
        localNormY += yn * yn;
    }
    auto& reduce0 = shared.reduce0;
    auto& reduce1 = shared.reduce1;
    auto& reduce2 = shared.reduce2;
    auto& reduce3 = shared.reduce3;
    auto& reduce4 = shared.reduce4;
    auto& reduce5 = shared.reduce5;
    auto& reduceCount = shared.reduceCount;
    auto& reduceMin = shared.reduceMin;
    auto& reduceMax = shared.reduceMax;
    auto& minimum = shared.minimum;
    auto& maximum = shared.maximum;
    auto& mean = shared.mean;
    auto& planeX = shared.planeX;
    auto& planeY = shared.planeY;
    reduce0[tid] = localSum;
    reduce1[tid] = localSumX;
    reduce2[tid] = localSumY;
    reduce3[tid] = localNormX;
    reduce4[tid] = localNormY;
    reduceMin[tid] = localMin;
    reduceMax[tid] = localMax;
    __syncthreads();
    for (int stride = FGS_FLAT_THREADS / 2; stride > 0; stride >>= 1) {
        if (tid < stride) {
            reduce0[tid] += reduce0[tid + stride];
            reduce1[tid] += reduce1[tid + stride];
            reduce2[tid] += reduce2[tid + stride];
            reduce3[tid] += reduce3[tid + stride];
            reduce4[tid] += reduce4[tid + stride];
            reduceMin[tid] = fminf(reduceMin[tid], reduceMin[tid + stride]);
            reduceMax[tid] = fmaxf(reduceMax[tid], reduceMax[tid + stride]);
        }
        __syncthreads();
    }
    if (tid == 0) {
        mean = reduce0[0] / count;
        minimum = reduceMin[0];
        maximum = reduceMax[0];
        planeX = reduce1[0] / fmaxf(reduce3[0], 1e-12f);
        planeY = reduce2[0] / fmaxf(reduce4[0], 1e-12f);
    }
    __syncthreads();

    float localVariance = 0.0f;
    float localGxx = 0.0f;
    float localGxy = 0.0f;
    float localGyy = 0.0f;
    float localCorrelationProduct = 0.0f;
    float localCorrelationEnergy = 0.0f;
    int localGradientCount = 0;
    for (int index = tid; index < count; index += FGS_FLAT_THREADS) {
        const int x = pixelX(index);
        const int y = pixelY(index);
        const float yn = (2.0f * y - (bh - 1)) / bh;
        const float xn = (2.0f * x - (bw - 1)) / bw;
        const float value = static_cast<float>(tile[index]);
        const float residual = value - (mean + planeX * xn + planeY * yn);
        localVariance += residual * residual;
        if (x > 0 && x + 1 < bw && y > 0 && y + 1 < bh) {
            const float left = static_cast<float>(tile[index - 1]);
            const float right = static_cast<float>(tile[index + 1]);
            const float up = static_cast<float>(tile[index - bw]);
            const float down = static_cast<float>(tile[index + bw]);
            const float gx = (right - left) * 0.5f - planeX * (2.0f / bw);
            const float gy = (down - up) * 0.5f - planeY * (2.0f / bh);
            localGxx += gx * gx;
            localGxy += gx * gy;
            localGyy += gy * gy;
            const float rightXn = (2.0f * (x + 1) - (bw - 1)) / bw;
            const float downYn = (2.0f * (y + 1) - (bh - 1)) / bh;
            const float rightResidual = right - (mean + planeX * rightXn + planeY * yn);
            const float downResidual = down - (mean + planeX * xn + planeY * downYn);
            localCorrelationProduct += residual * (rightResidual + downResidual);
            localCorrelationEnergy += 0.5f * (
                2.0f * residual * residual
                + rightResidual * rightResidual
                + downResidual * downResidual);
            ++localGradientCount;
        }
    }
    reduce0[tid] = localVariance;
    reduce1[tid] = localGxx;
    reduce2[tid] = localGxy;
    reduce3[tid] = localGyy;
    reduce4[tid] = localCorrelationProduct;
    reduce5[tid] = localCorrelationEnergy;
    reduceCount[tid] = localGradientCount;
    __syncthreads();
    for (int stride = FGS_FLAT_THREADS / 2; stride > 0; stride >>= 1) {
        if (tid < stride) {
            reduce0[tid] += reduce0[tid + stride];
            reduce1[tid] += reduce1[tid + stride];
            reduce2[tid] += reduce2[tid + stride];
            reduce3[tid] += reduce3[tid + stride];
            reduce4[tid] += reduce4[tid + stride];
            reduce5[tid] += reduce5[tid + stride];
            reduceCount[tid] += reduceCount[tid + stride];
        }
        __syncthreads();
    }
    if (tid != 0) return;
    const float variance = reduce0[0] / count;
    float gxx = reduce1[0] / max(reduceCount[0], 1);
    float gxy = reduce2[0] / max(reduceCount[0], 1);
    float gyy = reduce3[0] / max(reduceCount[0], 1);

    const float maxValue = static_cast<float>((1 << bitDepth) - 1);
    const float scale2 = maxValue * maxValue;
    const float varNorm = variance / scale2;
    gxx /= scale2;
    gxy /= scale2;
    gyy /= scale2;
    const float trace = gxx + gyy;
    const float determinant = gxx * gyy - gxy * gxy;
    const float discriminant = fmaxf(0.0f, trace * trace - 4.0f * determinant);
    const float e1 = (trace + sqrtf(discriminant)) * 0.5f;
    const float e2 = (trace - sqrtf(discriminant)) * 0.5f;
    const float ratio = e1 / fmaxf(e2, 1e-6f);

    const float traceThreshold = 0.15f / (FGS_BLOCK_SIZE * FGS_BLOCK_SIZE);
    const float normThreshold = 0.08f / (FGS_BLOCK_SIZE * FGS_BLOCK_SIZE);
    const float varThreshold = 0.005f / count;
    const bool isFlat = trace < traceThreshold && ratio < 1.25 && e1 < normThreshold && varNorm > varThreshold;
    float scoreArg = -6682.0f * varNorm - 0.2056f * ratio + 13087.0f * trace - 12434.0f * e1 + 2.5694f;
    scoreArg = fminf(100.0f, fmaxf(-25.0f, scoreArg));

    FilmGrainBlockMetric out = {};
    out.mean = mean;
    out.minCode = minimum;
    out.maxCode = maximum;
    out.sigma = sqrtf(fmaxf(variance, 0.0f));
    out.score = varNorm > varThreshold ? 1.0f / (1.0f + expf(-scoreArg)) : 0.0f;
    // Random grain has similar gradient energy in every direction, while
    // edges and line-like texture concentrate it along one eigenvector.  Keep
    // this continuous confidence so the refinement mask can be interpolated
    // without introducing visible 32x32 block boundaries.
    out.coherence = (e1 - e2) / fmaxf(trace, 1e-12f);
    out.tensorXX = gxx / fmaxf(trace, 1e-12f);
    out.tensorXY = gxy / fmaxf(trace, 1e-12f);
    out.tensorYY = gyy / fmaxf(trace, 1e-12f);
    // Lag-one correlation distinguishes fine, nearly white grain from coarse
    // grain whose spatial scale the compact AV1 AR model may not reproduce.
    // The symmetric energy denominator keeps the diagnostic bounded.
    out.spatialCorrelation = fminf(1.0f, fmaxf(-1.0f,
        reduce4[0] / fmaxf(reduce5[0], 1e-12f)));
    out.flat = isFlat ? 1u : 0u;
    for (int region = 0; region < 4; ++region) out.sourceRegions[region] = sourceRegions[region];
    for (int region = 0; region < 16; ++region) out.sourceVarianceRegions[region] = sourceVarianceRegions[region];
    metrics[blockIndex] = out;
}

template<typename Type, int shift>
__global__ void kernel_fgs_flat_metrics(const uint8_t *__restrict__ src, const int pitch,
    const int width, const int height, const int blocksX, const int bitDepth,
    FilmGrainBlockMetric *__restrict__ metrics) {
    const int blockIndex = blockIdx.x;
    const int tid = threadIdx.x;
    const int bx = blockIndex % blocksX;
    const int by = blockIndex / blocksX;
    const int x0 = bx * FGS_BLOCK_SIZE;
    const int y0 = by * FGS_BLOCK_SIZE;
    const int bw = min(FGS_BLOCK_SIZE, width - x0);
    const int bh = min(FGS_BLOCK_SIZE, height - y0);
    if (bw < 8 || bh < 8) {
        if (tid == 0) metrics[blockIndex] = {};
        return;
    }

    // The choice is uniform across the block, including every barrier below.
    __shared__ FilmGrainFlatMetricsShared shared;
    if (bw == FGS_BLOCK_SIZE && bh == FGS_BLOCK_SIZE) {
        fgs_flat_metrics_block<Type, shift, true>(shared, src, pitch, x0, y0, bw, bh, blockIndex, bitDepth, metrics);
    } else {
        fgs_flat_metrics_block<Type, shift, false>(shared, src, pitch, x0, y0, bw, bh, blockIndex, bitDepth, metrics);
    }
}

// Source-only chroma evidence, including blocks excluded from AR training.
// Keep this before the existing metrics readback: no new host synchronization.
template<typename Type, int shift, int components>
__global__ void kernel_fgs_chroma_source_metrics(const uint8_t *__restrict__ src, const int pitch,
    const int width, const int height, const int blocksX, const int component, const int channel,
    FilmGrainBlockMetric *__restrict__ metrics) {
    constexpr int blockSize = FGS_BLOCK_SIZE / 2;
    constexpr int threads = 64;
    const int index = blockIdx.x;
    const int tid = threadIdx.x;
    const int x0 = (index % blocksX) * blockSize;
    const int y0 = (index / blocksX) * blockSize;
    const int bw = min(blockSize, width - x0);
    const int bh = min(blockSize, height - y0);
    if (bw < 8 || bh < 8) return;
    const int count = bw * bh;
    __shared__ float tile[blockSize * blockSize];
    __shared__ float reduce[threads];
    __shared__ float mean;
    float sum = 0.0f;
    for (int i = tid; i < count; i += threads) {
        const float value = static_cast<float>(load_code<Type, shift>(
            src, pitch, x0 + i % bw, y0 + i / bw, component, components));
        tile[i] = value;
        sum += value;
    }
    reduce[tid] = sum;
    __syncthreads();
    for (int stride = threads / 2; stride > 0; stride >>= 1) {
        if (tid < stride) reduce[tid] += reduce[tid + stride];
        __syncthreads();
    }
    if (tid == 0) mean = reduce[0] / count;
    __syncthreads();
    // Four 8x8 chroma regions coincide with the finer luma source evidence.
    constexpr int regionSize = FGS_QUIET_SIZE / 2;
    const int region = tid / 16;
    const int regionX = (region % 2) * regionSize;
    const int regionY = (region / 2) * regionSize;
    const auto sourceRegion = quiet_source_region<16>(tile, bw, regionX, regionY,
        min(regionSize, bw - regionX), min(regionSize, bh - regionY), tid % 16);
    if (tid % 16 == 0) {
        metrics[index].sourceRegions[region].chromaMean[channel] = sourceRegion.mean;
        metrics[index].sourceRegions[region].chromaSigma[channel] = sourceRegion.sigma;
    }
    float variance = 0.0f;
    for (int i = tid; i < count; i += threads) {
        const float residual = tile[i] - mean;
        variance += residual * residual;
    }
    reduce[tid] = variance;
    __syncthreads();
    for (int stride = threads / 2; stride > 0; stride >>= 1) {
        if (tid < stride) reduce[tid] += reduce[tid + stride];
        __syncthreads();
    }
    if (tid == 0) {
        metrics[index].chromaMean[channel] = mean;
        metrics[index].chromaSigma[channel] = sqrtf(fmaxf(0.0f, reduce[0] / count));
    }
}

__global__ void kernel_fgs_motion_confidence(uint8_t *__restrict__ flatMask,
    const int fgsBlocksX, const int fgsBlocksY,
    const RGYDegrainSAD *__restrict__ sad,
    const int mvBlocksX, const int mvBlocksY, const int mvStep, const int temporalDirections,
    const uint32_t enabledReferenceMask, const uint32_t sadThreshold) {
    const int blockIndex = blockIdx.x * blockDim.x + threadIdx.x;
    if (blockIndex >= fgsBlocksX * fgsBlocksY || !flatMask[blockIndex]) return;

    const int bx = blockIndex % fgsBlocksX;
    const int by = blockIndex / fgsBlocksX;
    const int centerX = bx * FGS_BLOCK_SIZE + FGS_BLOCK_SIZE / 2;
    const int centerY = by * FGS_BLOCK_SIZE + FGS_BLOCK_SIZE / 2;
    const int mvX = min(mvBlocksX - 1, max(0, centerX / max(1, mvStep)));
    const int mvY = min(mvBlocksY - 1, max(0, centerY / max(1, mvStep)));
    const size_t mvBlockIndex = static_cast<size_t>(mvY) * mvBlocksX + mvX;

    uint32_t bestSad = 0xffffffffu;
    bool hasReference = false;
    // Odd slots are the already-seen reference frames in the causal motion
    // layout (d1f, d2f, ...).  Ignore unavailable scene-boundary slots.
    for (int direction = 1; direction < temporalDirections; direction += 2) {
        if ((enabledReferenceMask & (1u << direction)) == 0) continue;
        bestSad = min(bestSad, sad[mvBlockIndex * temporalDirections + direction].sad);
        hasReference = true;
    }
    // With no temporal reference (first frame or a cut), retain the spatial
    // flat-block decision as the safe fallback.  Reject only a reference that
    // exists but does not match the current block.
    if (hasReference && bestSad > sadThreshold) {
        flatMask[blockIndex] = 0;
    }
}

template<typename Type, int shift, int components>
__global__ void kernel_fgs_bilateral(uint8_t *__restrict__ dst, const int dstPitch,
    const uint8_t *__restrict__ src, const int srcPitch, const int width, const int height,
    const int maxValue, const float sigma, const float *__restrict__ sigmaMap,
    const FilmGrainBlockMetric *__restrict__ detailMetrics,
    const int blocksX, const int blocksY, const int planeBlockSize, const float detailProtectionScale, const bool directionalDenoise) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    constexpr int tileWidth = FGS_BILATERAL_BLOCK_X + FGS_BILATERAL_RADIUS * 2;
    constexpr int tileHeight = FGS_BILATERAL_BLOCK_Y + FGS_BILATERAL_RADIUS * 2;
    constexpr int tilePixels = tileWidth * tileHeight;
    constexpr int blockThreads = FGS_BILATERAL_BLOCK_X * FGS_BILATERAL_BLOCK_Y;
    // Integer code values convert exactly; cache the float used by every tap.
    __shared__ float tile[tilePixels * components];

    // Neighbourhoods overlap heavily: the original implementation issued 25
    // global source loads per output component.  Cooperatively cache this
    // block's 5x5 halo once, preserving the exact sample values and arithmetic
    // order used by the filter below.
    const int tid = threadIdx.y * FGS_BILATERAL_BLOCK_X + threadIdx.x;
    for (int index = tid; index < tilePixels * components; index += blockThreads) {
        const int component = index % components;
        const int pixel = index / components;
        const int tx = pixel % tileWidth;
        const int ty = pixel / tileWidth;
        const int sx = min(width - 1, max(0,
            static_cast<int>(blockIdx.x) * FGS_BILATERAL_BLOCK_X + tx - FGS_BILATERAL_RADIUS));
        const int sy = min(height - 1, max(0,
            static_cast<int>(blockIdx.y) * FGS_BILATERAL_BLOCK_Y + ty - FGS_BILATERAL_RADIUS));
        tile[index] = static_cast<float>(load_code<Type, shift>(src, srcPitch, sx, sy, component, components));
    }
    __syncthreads();
    if (x >= width || y >= height) return;

    constexpr float spatial[5] = { 1.0f, 4.0f, 6.0f, 4.0f, 1.0f };
    int ix = 0;
    int iy = 0;
    int ix1 = 0;
    int iy1 = 0;
    float wx = 0.0f;
    float wy = 0.0f;
    if (sigmaMap != nullptr || detailMetrics != nullptr) {
        const float fx = (x + 0.5f) / planeBlockSize - 0.5f;
        const float fy = (y + 0.5f) / planeBlockSize - 0.5f;
        ix = max(0, min(blocksX - 1, static_cast<int>(floorf(fx))));
        iy = max(0, min(blocksY - 1, static_cast<int>(floorf(fy))));
        ix1 = min(blocksX - 1, ix + 1);
        iy1 = min(blocksY - 1, iy + 1);
        wx = fminf(1.0f, fmaxf(0.0f, fx - ix));
        wy = fminf(1.0f, fmaxf(0.0f, fy - iy));
    }
    float blockSigma = sigma;
    if (sigmaMap != nullptr) {
        // Grain strength varies across the frame (typically with intensity);
        // a range sigma from the global median under-removes strong grain.
        // Interpolate the per-block noise estimate between block centers.
        const float top = sigmaMap[iy * blocksX + ix] * (1.0f - wx) + sigmaMap[iy * blocksX + ix1] * wx;
        const float bottom = sigmaMap[iy1 * blocksX + ix] * (1.0f - wx) + sigmaMap[iy1 * blocksX + ix1] * wx;
        blockSigma = top * (1.0f - wy) + bottom * wy;
    }
    const float rangeSigma = fmaxf(1.0f, blockSigma * 2.35f);
    const float invRange2 = 1.0f / (rangeSigma * rangeSigma);
    float refinementWeight = 1.0f;
    float normalXX = 0.0f, normalXY = 0.0f, normalYY = 0.0f, normalPrecision = 0.0f;
    if (detailMetrics != nullptr) {
        const float top = detailMetrics[iy * blocksX + ix].coherence * (1.0f - wx)
            + detailMetrics[iy * blocksX + ix1].coherence * wx;
        const float bottom = detailMetrics[iy1 * blocksX + ix].coherence * (1.0f - wx)
            + detailMetrics[iy1 * blocksX + ix1].coherence * wx;
        const float coherence = top * (1.0f - wy) + bottom * wy;
        // Below the low threshold is normally isotropic grain; above the high
        // threshold is strongly directional picture detail.  Fade the local
        // correction between the two instead of making the block classifier
        // a hard render boundary.
        const float directional = fminf(1.0f, fmaxf(0.0f,
            (coherence - FGS_DETAIL_COHERENCE_LOW)
            / (FGS_DETAIL_COHERENCE_HIGH - FGS_DETAIL_COHERENCE_LOW)));
        const float repeatedTop = detailMetrics[iy * blocksX + ix].repeatability * (1.0f - wx)
            + detailMetrics[iy * blocksX + ix1].repeatability * wx;
        const float repeatedBottom = detailMetrics[iy1 * blocksX + ix].repeatability * (1.0f - wx)
            + detailMetrics[iy1 * blocksX + ix1].repeatability * wx;
        const float repeated = repeatedTop * (1.0f - wy) + repeatedBottom * wy;
        // Full source retention also retains independent grain and is costly
        // to compress. Keep repeatability a modest correction to the existing
        // spatial filter; directionally unambiguous detail keeps its guard.
        if (directionalDenoise) {
            // Protect coherent structure by averaging along it, instead of
            // blending the entire noisy source back into the clean picture.
            // A frame-global synthesis model cannot compensate a local patch
            // which retained much more random grain than the modeled flats.
            refinementWeight = 1.0f - detailProtectionScale * 0.2f * repeated;
            const float w00 = (1.0f-wx)*(1.0f-wy), w10 = wx*(1.0f-wy);
            const float w01 = (1.0f-wx)*wy, w11 = wx*wy;
            const auto& m00 = detailMetrics[iy*blocksX+ix];
            const auto& m10 = detailMetrics[iy*blocksX+ix1];
            const auto& m01 = detailMetrics[iy1*blocksX+ix];
            const auto& m11 = detailMetrics[iy1*blocksX+ix1];
            const float xx = w00*m00.tensorXX + w10*m10.tensorXX + w01*m01.tensorXX + w11*m11.tensorXX;
            const float xy = w00*m00.tensorXY + w10*m10.tensorXY + w01*m01.tensorXY + w11*m11.tensorXY;
            const float yy = w00*m00.tensorYY + w10*m10.tensorYY + w01*m01.tensorYY + w11*m11.tensorYY;
            const float gap = sqrtf(fmaxf(0.0f, (xx-yy)*(xx-yy)+4.0f*xy*xy));
            if (gap > FGS_DETAIL_COHERENCE_LOW) {
                const float minor = (xx+yy-gap)*0.5f;
                normalXX = (xx-minor)/gap;
                normalXY = xy/gap;
                normalYY = (yy-minor)/gap;
                normalPrecision = 4.0f * detailProtectionScale * directional;
            }
        } else {
            refinementWeight = 1.0f - detailProtectionScale * fmaxf(directional, 0.2f * repeated);
        }
    }
    for (int component = 0; component < components; ++component) {
        const int centerIndex = (
            (threadIdx.y + FGS_BILATERAL_RADIUS) * tileWidth
            + threadIdx.x + FGS_BILATERAL_RADIUS) * components + component;
        const float center = tile[centerIndex];
        float weighted = 0.0f;
        float weightSum = 0.0f;
        // Keep the dy-major accumulation order while specializing each tap.
#pragma unroll
        for (int dy = -2; dy <= 2; ++dy) {
#pragma unroll
            for (int dx = -2; dx <= 2; ++dx) {
                const int sampleIndex = (
                    (threadIdx.y + FGS_BILATERAL_RADIUS + dy) * tileWidth
                    + threadIdx.x + FGS_BILATERAL_RADIUS + dx) * components + component;
                const float sample = tile[sampleIndex];
                if (dx == 0 && dy == 0) {
                    constexpr float centerWeight = spatial[2] * spatial[2];
                    weighted += centerWeight * center;
                    weightSum += centerWeight;
                    continue;
                }
                const float difference = sample - center;
                const float rangeWeight = 1.0f / (1.0f + difference * difference * invRange2);
                float weight = spatial[dx + 2] * spatial[dy + 2] * rangeWeight;
                if (normalPrecision > 0.0f) {
                    const float cross = fmaxf(0.0f, dx*dx*normalXX + 2.0f*dx*dy*normalXY + dy*dy*normalYY);
                    weight /= 1.0f + normalPrecision * cross;
                }
                weighted += weight * sample;
                weightSum += weight;
            }
        }
        const float filteredValue = weighted / fmaxf(weightSum, 1e-6f);
        const int filtered = min(maxValue, max(0, __float2int_rn(
            center + refinementWeight * (filteredValue - center))));
        store_code<Type, shift>(dst, dstPitch, x, y, filtered, component, components);
    }
}

template<typename Type, int shift, int components>
__device__ inline int residual_at(const uint8_t *src, const int srcPitch,
    const uint8_t *denoised, const int denoisedPitch, const int x, const int y, const int component) {
    return load_code<Type, shift>(src, srcPitch, x, y, component, components)
        - load_code<Type, shift>(denoised, denoisedPitch, x, y, component, components);
}

template<typename Type, int shift, int components, bool chroma>
__global__ void kernel_fgs_model_stats(const uint8_t *__restrict__ src, const int srcPitch,
    const uint8_t *__restrict__ denoised, const int denoisedPitch, const int width, const int height,
    const int component, const uint8_t *__restrict__ lumaSrc, const int lumaSrcPitch,
    const uint8_t *__restrict__ lumaDenoised, const int lumaDenoisedPitch,
    const int lumaWidth, const int lumaHeight, const int blocksX, const int bitDepth,
    const uint8_t *__restrict__ flatMask, const FilmGrainBlockMetric *__restrict__ metrics,
    FilmGrainGpuPlaneStats *__restrict__ output) {
    const int bx = blockIdx.x;
    const int by = blockIdx.y;
    const int blockIndex = by * blocksX + bx;
    if (flatMask[blockIndex] == 0) return;

    constexpr int coeffCount = chroma ? FGS_AR_COEFFS_CHROMA : FGS_AR_COEFFS;
    constexpr int triCount = chroma ? FGS_TRI_C : FGS_TRI_Y;
    const int tid = threadIdx.y * blockDim.x + threadIdx.x;
    const int threads = blockDim.x * blockDim.y;
    __shared__ int predictors[64][coeffCount];
    __shared__ int values[64];
    __shared__ uint8_t valid[64];

    const int modelBlock = chroma ? FGS_BLOCK_SIZE / 2 : FGS_BLOCK_SIZE;
    const int x0 = bx * modelBlock;
    const int y0 = by * modelBlock;
    const int xEnd = min(width, x0 + modelBlock);
    const int yEnd = min(height, y0 + modelBlock);
    const int blockW = xEnd - x0;
    const int blockH = yEnd - y0;
    const uint32_t sampleHash = fgs_sample_hash(static_cast<uint32_t>(blockIndex * 64 + tid));
    // The AR template reaches three pixels left/right and three rows upward.
    // Stagger one observation within each 8x8 stratum instead of sampling the
    // same 4-pixel lattice in every block.  The fixed lattice aliases coarse
    // film grain and can nearly double the fitted AR gain, which halves the
    // signalled grain strength.
    const int x = x0 + fgs_stratified_sample_offset(
        blockW, FGS_AR_LAG, FGS_AR_LAG, threadIdx.x, sampleHash);
    const int y = y0 + fgs_stratified_sample_offset(
        blockH, FGS_AR_LAG, 0, threadIdx.y, sampleHash >> 8);
    valid[tid] = blockW > FGS_AR_LAG * 2 && blockH > FGS_AR_LAG
        && x >= FGS_AR_LAG && x + FGS_AR_LAG < width
        && y >= FGS_AR_LAG && y < height;
    if (valid[tid]) {
        int index = 0;
        for (int dy = -FGS_AR_LAG; dy < 0; ++dy) {
            for (int dx = -FGS_AR_LAG; dx <= FGS_AR_LAG; ++dx) {
                predictors[tid][index++] = residual_at<Type, shift, components>(
                    src, srcPitch, denoised, denoisedPitch, x + dx, y + dy, component);
            }
        }
        for (int dx = -FGS_AR_LAG; dx < 0; ++dx) {
            predictors[tid][index++] = residual_at<Type, shift, components>(
                src, srcPitch, denoised, denoisedPitch, x + dx, y, component);
        }
        if (chroma) {
            const int lx = min(lumaWidth - 2, max(0, x * 2));
            const int ly = min(lumaHeight - 2, max(0, y * 2));
            int lumaResidual = 0;
            for (int dy = 0; dy < 2; ++dy) {
                for (int dx = 0; dx < 2; ++dx) {
                    lumaResidual += residual_at<Type, shift, 1>(lumaSrc, lumaSrcPitch,
                        lumaDenoised, lumaDenoisedPitch, lx + dx, ly + dy, 0);
                }
            }
            predictors[tid][index++] = (lumaResidual + (lumaResidual >= 0 ? 2 : -2)) / 4;
        }
        values[tid] = residual_at<Type, shift, components>(
            src, srcPitch, denoised, denoisedPitch, x, y, component);
    } else {
        // Zero an unusable sample instead of testing valid[] inside the
        // accumulation loops below.  A zero predictor contributes exactly
        // zero to every normal-equation product, so the statistics are
        // unchanged while the inner loops lose a per-sample branch.
        for (int i = 0; i < coeffCount; ++i) {
            predictors[tid][i] = 0;
        }
        values[tid] = 0;
    }
    __syncthreads();

    // The old implementation issued one shared-memory 64-bit atomic for
    // every sample/coefficient product (more than 22,000 per chroma block).
    // Give each normal-equation element to one thread instead. It sums all
    // samples locally and performs the same single global accumulation.
    // Inputs and sums stay integer, so this produces identical statistics.
    //
    // The block-local sums are accumulated in 32 bits.  Residuals are
    // differences of two same-plane samples, so |residual| <= 1023 at the
    // deepest supported bit depth; a product is at most 1023*1023 and the
    // sum spans exactly `threads` (64) samples, so the magnitude cannot
    // exceed 66,977,856 -- about 32x inside int32.  The global accumulators
    // stay 64-bit because they sum every block in the frame.  A 64-bit
    // block-local sum costs widening multiplies plus carry fix-up on every
    // one of the 300+ elements, which dominated this kernel.
    // predictors[]/values[] are sized for 64 samples, so `threads` is 64.
    static_assert(64LL * 1023 * 1023 <= 2147483647LL,
        "block-local int32 accumulation must not overflow at 10-bit residuals");
    for (int packed = tid; packed < triCount; packed += threads) {
        int i = 0;
        int j = packed;
        for (int rowLength = coeffCount; j >= rowLength; --rowLength) {
            j -= rowLength;
            ++i;
        }
        j += i;
        int32_t sum = 0;
        for (int sample = 0; sample < threads; ++sample) {
            sum += predictors[sample][i] * predictors[sample][j];
        }
        atomic_add_i64(output->ata + packed, static_cast<int64_t>(sum));
    }
    for (int i = tid; i < coeffCount; i += threads) {
        int32_t sum = 0;
        for (int sample = 0; sample < threads; ++sample) {
            sum += predictors[sample][i] * values[sample];
        }
        atomic_add_i64(output->atb + i, static_cast<int64_t>(sum));
    }
    if (tid == 0) {
        int64_t residualSum = 0;
        uint64_t residualSumSq = 0;
        int64_t predSum = 0;
        uint64_t predSumSq = 0;
        unsigned int sampleCount = 0;
        for (int sample = 0; sample < threads; ++sample) {
            if (!valid[sample]) continue;
            const int value = values[sample];
            residualSum += value;
            residualSumSq += static_cast<uint64_t>(static_cast<int64_t>(value) * value);
            if (chroma) {
                const int pred = predictors[sample][coeffCount - 1];
                predSum += pred;
                predSumSq += static_cast<uint64_t>(static_cast<int64_t>(pred) * pred);
            }
            ++sampleCount;
        }
        if (sampleCount == 0) return;
        // One strength observation per flat block: the block's residual
        // variance keyed by the block's mean luma, as in libaom
        // add_noise_std_observations.  Binning single pixels by their own
        // noisy value biases the strength curve.
        const double samples = static_cast<double>(sampleCount);
        const double meanResidual = static_cast<double>(residualSum) / samples;
        const double variance = fmax(0.0,
            static_cast<double>(residualSumSq) / samples - meanResidual * meanResidual);
        const int maxValue = (1 << bitDepth) - 1;
        const int bin = min(FGS_STRENGTH_BINS - 1, max(0,
            static_cast<int>(metrics[blockIndex].mean * FGS_STRENGTH_BINS / (maxValue + 1))));
        atomic_add_f64(output->binVarSum + bin, variance);
        atomic_add_u64(output->binBlockCount + bin, 1ULL);
        if (chroma) {
            const double meanPred = static_cast<double>(predSum) / samples;
            const double predVariance = fmax(0.0,
                static_cast<double>(predSumSq) / samples - meanPred * meanPred);
            atomic_add_f64(&output->lumaPredVarSum, predVariance);
            atomic_add_u64(&output->lumaPredBlocks, 1ULL);
        }
        atomic_add_u64(&output->observations, sampleCount);
    }
}

} // namespace

namespace {

struct FilmGrainHostStats {
    FilmGrainGpuStats gpu;
    float measuredNoise;
    float detailRisk;
    float grainCorrelation;
};

static float auto_retain_from_detail_risk(const float detailRisk) {
    const float unquantized = clamp(detailRisk * FGS_AUTO_RETAIN_SCALE, 0.0f, FGS_AUTO_RETAIN_MAX);
    return std::round(unquantized / FGS_AUTO_RETAIN_STEP) * FGS_AUTO_RETAIN_STEP;
}

template<typename Type, int shift>
static RGY_ERR launch_flat_metrics(const RGYFrameInfo *source, const bool analyzeChroma,
    FilmGrainBlockMetric *metrics, const int blocksX, const int blocksY, const int bitDepth,
    cudaStream_t stream) {
    const auto luma = getPlane(source, RGY_PLANE_Y);
    kernel_fgs_flat_metrics<Type, shift><<<blocksX * blocksY, FGS_FLAT_THREADS, 0, stream>>>(
        luma.ptr[0], luma.pitch[0], luma.width, luma.height, blocksX, bitDepth, metrics);
    auto sts = err_to_rgy(cudaGetLastError());
    if (sts != RGY_ERR_NONE || !analyzeChroma) return sts;
    const bool semiPlanar = source->csp == RGY_CSP_NV12 || source->csp == RGY_CSP_P010;
    for (int c = 0; c < 2; ++c) {
        const auto chroma = getPlane(source, static_cast<RGY_PLANE>(RGY_PLANE_U + (semiPlanar ? 0 : c)));
        if (semiPlanar) {
            kernel_fgs_chroma_source_metrics<Type, shift, 2><<<blocksX * blocksY, 64, 0, stream>>>(
                chroma.ptr[0], chroma.pitch[0], source->width / 2, source->height / 2,
                blocksX, c, c, metrics);
        } else {
            kernel_fgs_chroma_source_metrics<Type, shift, 1><<<blocksX * blocksY, 64, 0, stream>>>(
                chroma.ptr[0], chroma.pitch[0], chroma.width, chroma.height, blocksX, 0, c, metrics);
        }
        if ((sts = err_to_rgy(cudaGetLastError())) != RGY_ERR_NONE) return sts;
    }
    return RGY_ERR_NONE;
}

static RGY_ERR launch_motion_confidence(uint8_t *flatMask, const int fgsBlocksX, const int fgsBlocksY,
    const RGYDegrainAnalyzeResult& analysis, const uint32_t enabledReferenceMask,
    const uint32_t sadThreshold, cudaStream_t stream) {
    constexpr int threads = 128;
    kernel_fgs_motion_confidence<<<divCeil(fgsBlocksX * fgsBlocksY, threads), threads, 0, stream>>>(
        flatMask, fgsBlocksX, fgsBlocksY,
        reinterpret_cast<const RGYDegrainSAD *>(analysis.sad->ptr),
        analysis.layout.blocksX, analysis.layout.blocksY, analysis.layout.step,
        analysis.layout.temporalDirections, enabledReferenceMask, sadThreshold);
    return err_to_rgy(cudaGetLastError());
}

// Per-direction count of motion blocks whose SAD exceeds the scene-change
// threshold, on the full mv grid.  The host compares against the thscd2 block
// fraction to detect hard cuts synchronously with this frame, so the model
// history can be cleared at the cut (the degrainer's own scene readback is
// pipelined and not exposed).
__global__ void kernel_fgs_scene_sad_count(uint32_t *__restrict__ counts,
    const RGYDegrainSAD *__restrict__ sad, const int mvBlockCount, const int temporalDirections,
    const uint32_t enabledReferenceMask, const uint32_t sceneSadThreshold) {
    const int index = blockIdx.x * blockDim.x + threadIdx.x;
    if (index >= mvBlockCount) return;
    for (int direction = 1; direction < temporalDirections; direction += 2) {
        if ((enabledReferenceMask & (1u << direction)) == 0) continue;
        if (sad[static_cast<size_t>(index) * temporalDirections + direction].sad > sceneSadThreshold) {
            atomicAdd(counts + direction, 1u);
        }
    }
}

static RGY_ERR launch_scene_sad_count(uint32_t *counts, const RGYDegrainAnalyzeResult& analysis,
    const uint32_t enabledReferenceMask, const uint32_t sceneSadThreshold, cudaStream_t stream) {
    const int mvBlockCount = analysis.layout.blocksX * analysis.layout.blocksY;
    constexpr int threads = 128;
    kernel_fgs_scene_sad_count<<<divCeil(mvBlockCount, threads), threads, 0, stream>>>(
        counts, reinterpret_cast<const RGYDegrainSAD *>(analysis.sad->ptr),
        mvBlockCount, analysis.layout.temporalDirections, enabledReferenceMask, sceneSadThreshold);
    return err_to_rgy(cudaGetLastError());
}

// The decoder adds synthesized grain to the base and clips to the legal
// range; near the floor/ceiling that clip shifts the mean (censored-normal
// lift), brightening deep shadows that the grainy source only reached through
// its own, already-present clip lift.  Darken the base by the lift the decoder
// will add back so the played-out mean matches the source (measured on the
// dark_luma fixture: +4.0/+2.2/+0.8 code values in the three darkest bands
// before compensation).  Solved as v' = v - lift(v') by two fixed-point steps.
template<typename Type, int shift>
__global__ void kernel_fgs_level_compensate(uint8_t *__restrict__ ptr, const int pitch,
    const int width, const int height, const int rangeMin, const int rangeMax,
    const int bitDepth, const float *__restrict__ strengthLut) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    const int value = load_code<Type, shift>(ptr, pitch, x, y);
    if (value <= rangeMin || value >= rangeMax) return; // leave out-of-range/boundary pixels alone
    const int lutIndex = min(FGS_STRENGTH_LUT_SIZE - 1, max(0, value >> (bitDepth - 8)));
    const float sigma = strengthLut[lutIndex];
    if (sigma <= 0.01f) return;
    auto clipLift = [](const float d) {
        // E[clip(N(0,1), -d, inf)] = phi(d) - d * PHI(-d)
        return (d > 3.5f) ? 0.0f : 0.39894228f * __expf(-0.5f * d * d) - d * 0.5f * erfcf(d * 0.70710678f);
    };
    float compensated = static_cast<float>(value);
    for (int iter = 0; iter < 2; ++iter) {
        const float dLo = (compensated - rangeMin) / sigma;
        const float dHi = (rangeMax - compensated) / sigma;
        if (dLo > 3.5f && dHi > 3.5f) return;
        compensated = static_cast<float>(value) - sigma * (clipLift(dLo) - clipLift(dHi));
    }
    const int out = min(rangeMax, max(rangeMin, __float2int_rn(compensated)));
    store_code<Type, shift>(ptr, pitch, x, y, out);
}

template<typename Type, int shift>
static RGY_ERR launch_level_compensate(const RGYFrameInfo& luma, const int rangeMin, const int rangeMax,
    const int bitDepth, const float *strengthLut, cudaStream_t stream) {
    const dim3 block(32, 8);
    const dim3 grid(divCeil(luma.width, static_cast<int>(block.x)), divCeil(luma.height, static_cast<int>(block.y)));
    kernel_fgs_level_compensate<Type, shift><<<grid, block, 0, stream>>>(
        luma.ptr[0], luma.pitch[0], luma.width, luma.height, rangeMin, rangeMax, bitDepth, strengthLut);
    return err_to_rgy(cudaGetLastError());
}

struct FilmGrainChromaScale {
    int mult;
    int lumaMult;
    int offset;
};

template<typename Type, int shift, int components>
__global__ void kernel_fgs_chroma_level_compensate(uint8_t *__restrict__ chroma, const int pitch,
    const uint8_t *__restrict__ luma, const int lumaPitch, const int lumaWidth,
    const int width, const int height, const int rangeMin, const int rangeMax, const int bitDepth,
    const FilmGrainChromaScale scale0, const FilmGrainChromaScale scale1,
    const float *__restrict__ strengthLut) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    const int depthShift = bitDepth - 8;
    // AV1's 4:2:0 chroma scaling index averages the horizontal pair on the
    // upper luma row, before luma synthesis (specification 7.18.3.5).
    const int averageLuma = (load_code<Type, shift>(luma, lumaPitch, x * 2, y * 2)
        + load_code<Type, shift>(luma, lumaPitch, min(x * 2 + 1, lumaWidth - 1), y * 2) + 1) >> 1;
    for (int component = 0; component < components; ++component) {
        const int value = load_code<Type, shift>(chroma, pitch, x, y, component, components);
        if (value <= rangeMin || value >= rangeMax) continue;
        const auto scale = component == 0 ? scale0 : scale1;
        const int merged = min((1 << bitDepth) - 1, max(0,
            ((averageLuma * scale.lumaMult + value * scale.mult) >> 6) + scale.offset));
        const int index = merged >> depthShift;
        const auto lut = strengthLut + component * FGS_STRENGTH_LUT_SIZE;
        const float fraction = static_cast<float>(merged & ((1 << depthShift) - 1)) / (1 << depthShift);
        const float sigma = lut[index] + (lut[min(index + 1, 255)] - lut[index]) * fraction;
        if (sigma <= 0.01f) continue;
        auto clipLift = [](const float d) {
            return d > 3.5f ? 0.0f
                : 0.39894228f * __expf(-0.5f * d * d) - d * 0.5f * erfcf(d * 0.70710678f);
        };
        float compensated = static_cast<float>(value);
        for (int iter = 0; iter < 2; ++iter) {
            const float lo = (compensated - rangeMin) / sigma;
            const float hi = (rangeMax - compensated) / sigma;
            compensated = static_cast<float>(value) - sigma * (clipLift(lo) - clipLift(hi));
        }
        store_code<Type, shift>(chroma, pitch, x, y,
            min(rangeMax, max(rangeMin, __float2int_rn(compensated))), component, components);
    }
}

template<typename Type, int shift>
static RGY_ERR launch_chroma_level_compensate(RGYFrameInfo *output,
    const NV_ENC_FILM_GRAIN_PARAMS_AV1& params, const int bitDepth, const float *lut, cudaStream_t stream) {
    if (!params.numCbPoints && !params.numCrPoints && !params.chromaScalingFromLuma) return RGY_ERR_NONE;
    const int rangeMin = params.clipToRestrictedRange ? (16 << (bitDepth - 8)) : 0;
    const int rangeMax = params.clipToRestrictedRange ? (240 << (bitDepth - 8)) : ((1 << bitDepth) - 1);
    const FilmGrainChromaScale scale[2] = {
        {params.chromaScalingFromLuma ? 0 : static_cast<int>(params.cbMult) - 128,
         params.chromaScalingFromLuma ? 64 : static_cast<int>(params.cbLumaMult) - 128,
         params.chromaScalingFromLuma ? 0 : (static_cast<int>(params.cbOffset) - 256) * (1 << (bitDepth - 8))},
        {params.chromaScalingFromLuma ? 0 : static_cast<int>(params.crMult) - 128,
         params.chromaScalingFromLuma ? 64 : static_cast<int>(params.crLumaMult) - 128,
         params.chromaScalingFromLuma ? 0 : (static_cast<int>(params.crOffset) - 256) * (1 << (bitDepth - 8))}
    };
    const auto luma = getPlane(output, RGY_PLANE_Y);
    const dim3 block(32, 8);
    const dim3 grid(divCeil(output->width / 2, 32), divCeil(output->height / 2, 8));
    if (output->csp == RGY_CSP_NV12 || output->csp == RGY_CSP_P010) {
        const auto chroma = getPlane(output, RGY_PLANE_U);
        kernel_fgs_chroma_level_compensate<Type, shift, 2><<<grid, block, 0, stream>>>(
            chroma.ptr[0], chroma.pitch[0], luma.ptr[0], luma.pitch[0], luma.width,
            output->width / 2, output->height / 2, rangeMin, rangeMax, bitDepth, scale[0], scale[1], lut);
    } else {
        for (int c = 0; c < 2; ++c) {
            const auto chroma = getPlane(output, static_cast<RGY_PLANE>(RGY_PLANE_U + c));
            kernel_fgs_chroma_level_compensate<Type, shift, 1><<<grid, block, 0, stream>>>(
                chroma.ptr[0], chroma.pitch[0], luma.ptr[0], luma.pitch[0], luma.width,
                chroma.width, chroma.height, rangeMin, rangeMax, bitDepth, scale[c], scale[c],
                lut + c * FGS_STRENGTH_LUT_SIZE);
            const auto sts = err_to_rgy(cudaGetLastError());
            if (sts != RGY_ERR_NONE) return sts;
        }
    }
    return err_to_rgy(cudaGetLastError());
}

// Blend a fraction of the measured residual (source - clean base) back into
// the base layer's luma.  The retained residual and the decoder's synthesis
// are statistically independent, so the caller scales the signalled luma
// curve by sqrt(1 - retain^2) to keep the played-out grain variance equal to
// the measured one.
template<typename Type, int shift>
__global__ void kernel_fgs_residual_retain(uint8_t *__restrict__ dst, const int dstPitch,
    const uint8_t *__restrict__ src, const int srcPitch, const int width, const int height,
    const int maxVal, const float retain) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    const float clean = static_cast<float>(load_code<Type, shift>(dst, dstPitch, x, y));
    const float orig = static_cast<float>(load_code<Type, shift>(src, srcPitch, x, y));
    const int out = min(maxVal, max(0, __float2int_rn(clean + retain * (orig - clean))));
    store_code<Type, shift>(dst, dstPitch, x, y, out);
}

template<typename Type, int shift>
static RGY_ERR launch_residual_retain(const RGYFrameInfo& lumaDst, const RGYFrameInfo& lumaSrc,
    const int bitDepth, const float retain, cudaStream_t stream) {
    const dim3 block(32, 8);
    const dim3 grid(divCeil(lumaDst.width, static_cast<int>(block.x)), divCeil(lumaDst.height, static_cast<int>(block.y)));
    kernel_fgs_residual_retain<Type, shift><<<grid, block, 0, stream>>>(
        lumaDst.ptr[0], lumaDst.pitch[0], lumaSrc.ptr[0], lumaSrc.pitch[0],
        lumaDst.width, lumaDst.height, (1 << bitDepth) - 1, retain);
    return err_to_rgy(cudaGetLastError());
}

// retain-lp: Gaussian-lowpassed residual retention, separable, clamp-to-edge.
// Pass 1 writes tmp = horizontal blur of (orig - clean); dst is only read.
template<typename Type, int shift>
__global__ void kernel_fgs_retain_lp_h(float *__restrict__ tmp, const uint8_t *__restrict__ dst, const int dstPitch,
    const uint8_t *__restrict__ src, const int srcPitch, const int width, const int height,
    const int radius, const float invTwoSigma2) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    float sum = 0.0f, wsum = 0.0f;
    for (int k = -radius; k <= radius; ++k) {
        const int xx = min(width - 1, max(0, x + k));
        const float w = __expf(-static_cast<float>(k * k) * invTwoSigma2);
        sum += w * static_cast<float>(load_code<Type, shift>(src, srcPitch, xx, y) - load_code<Type, shift>(dst, dstPitch, xx, y));
        wsum += w;
    }
    tmp[static_cast<size_t>(y) * width + x] = sum / wsum;
}

// Pass 2 blurs vertically and writes clean + retain * blur. dst is read only at
// the thread's own pixel, which the thread then overwrites.
template<typename Type, int shift>
__global__ void kernel_fgs_retain_lp_v(uint8_t *__restrict__ dst, const int dstPitch, const float *__restrict__ tmp,
    const int width, const int height, const int maxVal, const float retain,
    const int radius, const float invTwoSigma2) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    float sum = 0.0f, wsum = 0.0f;
    for (int k = -radius; k <= radius; ++k) {
        const int yy = min(height - 1, max(0, y + k));
        const float w = __expf(-static_cast<float>(k * k) * invTwoSigma2);
        sum += w * tmp[static_cast<size_t>(yy) * width + x];
        wsum += w;
    }
    const float clean = static_cast<float>(load_code<Type, shift>(dst, dstPitch, x, y));
    const int out = min(maxVal, max(0, __float2int_rn(clean + retain * (sum / wsum))));
    store_code<Type, shift>(dst, dstPitch, x, y, out);
}

template<typename Type, int shift>
static RGY_ERR launch_residual_retain_lp(const RGYFrameInfo& lumaDst, const RGYFrameInfo& lumaSrc,
    float *scratch, const int bitDepth, const float retain, const float sigma, cudaStream_t stream) {
    const dim3 block(32, 8);
    const dim3 grid(divCeil(lumaDst.width, static_cast<int>(block.x)), divCeil(lumaDst.height, static_cast<int>(block.y)));
    const int radius = static_cast<int>(std::ceil(3.0f * sigma));
    const float invTwoSigma2 = 1.0f / (2.0f * sigma * sigma);
    kernel_fgs_retain_lp_h<Type, shift><<<grid, block, 0, stream>>>(scratch,
        lumaDst.ptr[0], lumaDst.pitch[0], lumaSrc.ptr[0], lumaSrc.pitch[0],
        lumaDst.width, lumaDst.height, radius, invTwoSigma2);
    auto err = cudaGetLastError();
    if (err != cudaSuccess) return err_to_rgy(err);
    kernel_fgs_retain_lp_v<Type, shift><<<grid, block, 0, stream>>>(
        lumaDst.ptr[0], lumaDst.pitch[0], scratch, lumaDst.width, lumaDst.height,
        (1 << bitDepth) - 1, retain, radius, invTwoSigma2);
    return err_to_rgy(cudaGetLastError());
}

// Couple post-recovery synthesis strength to the retained source residual on
// every plane, including both interleaved chroma components of NV12/P010.
template<typename Type, int shift>
static RGY_ERR launch_recovery_blend(RGYFrameInfo *output, const RGYFrameInfo *source,
    const int bitDepth, const double gain, const double lumaRetained, cudaStream_t stream) {
    for (int plane = 0; plane < RGY_CSP_PLANES[output->csp]; ++plane) {
        const float blend = static_cast<float>(fgsmodel::film_grain_recovery_source_blend(
            gain, plane == 0 ? lumaRetained : 0.0));
        if (blend <= 0.0f) continue;
        const auto dst = getPlane(output, static_cast<RGY_PLANE>(plane));
        const auto src = getPlane(source, static_cast<RGY_PLANE>(plane));
        const auto sts = launch_residual_retain<Type, shift>(dst, src, bitDepth, blend, stream);
        if (sts != RGY_ERR_NONE) return sts;
    }
    return RGY_ERR_NONE;
}

// Return the removed source residual where its brightness-indexed synthesis
// was limited. Use the same horizontal luma pair as AV1 chroma scaling.
template<typename Type, int shift, int components, bool chroma>
__global__ void kernel_fgs_source_curve_blend(uint8_t *dst, const int dstPitch,
    const uint8_t *src, const int srcPitch, const uint8_t *luma, const int lumaPitch,
    const int lumaWidth, const int width, const int height, const int bitDepth,
    const float *blendLut) {
    const int x = blockIdx.x * blockDim.x + threadIdx.x;
    const int y = blockIdx.y * blockDim.y + threadIdx.y;
    if (x >= width || y >= height) return;
    const int guide = chroma ? ((load_code<Type, shift>(luma, lumaPitch, 2*x, 2*y)
        + load_code<Type, shift>(luma, lumaPitch, min(2*x+1, lumaWidth-1), 2*y) + 1) >> 1)
        : load_code<Type, shift>(dst, dstPitch, x, y);
    const int depthShift = bitDepth - 8;
    const int index = min(255, guide >> depthShift);
    const float fraction = static_cast<float>(guide & ((1 << depthShift) - 1)) / (1 << depthShift);
    for (int c = 0; c < components; ++c) {
        const float *lut = blendLut + c * FGS_STRENGTH_LUT_SIZE;
        const float retain = lut[index] + (lut[min(index+1,255)] - lut[index]) * fraction;
        if (retain <= 0.0f) continue;
        const int clean = load_code<Type, shift>(dst, dstPitch, x, y, c, components);
        const int original = load_code<Type, shift>(src, srcPitch, x, y, c, components);
        const int value = min((1 << bitDepth)-1, max(0, __float2int_rn(clean + retain * (original-clean))));
        store_code<Type, shift>(dst, dstPitch, x, y, value, c, components);
    }
}

template<typename Type, int shift>
static RGY_ERR launch_source_curve_blend(RGYFrameInfo *output, const RGYFrameInfo *source,
    const int bitDepth, const float *lut, cudaStream_t stream) {
    const auto dstY = getPlane(output, RGY_PLANE_Y);
    const auto srcY = getPlane(source, RGY_PLANE_Y);
    const dim3 block(32,8);
    const dim3 gridY(divCeil(dstY.width,32),divCeil(dstY.height,8));
    kernel_fgs_source_curve_blend<Type,shift,1,false><<<gridY,block,0,stream>>>(
        dstY.ptr[0],dstY.pitch[0],srcY.ptr[0],srcY.pitch[0],dstY.ptr[0],dstY.pitch[0],
        dstY.width,dstY.width,dstY.height,bitDepth,lut);
    auto sts=err_to_rgy(cudaGetLastError());
    if (sts != RGY_ERR_NONE) return sts;
    const bool semiPlanar=output->csp==RGY_CSP_NV12 || output->csp==RGY_CSP_P010;
    const dim3 gridC(divCeil(output->width/2,32),divCeil(output->height/2,8));
    for (int c=0;c<(semiPlanar?1:2);++c) {
        const auto dst=getPlane(output,static_cast<RGY_PLANE>(RGY_PLANE_U+c));
        const auto src=getPlane(source,static_cast<RGY_PLANE>(RGY_PLANE_U+c));
        if (semiPlanar) {
            kernel_fgs_source_curve_blend<Type,shift,2,true><<<gridC,block,0,stream>>>(
                dst.ptr[0],dst.pitch[0],src.ptr[0],src.pitch[0],dstY.ptr[0],dstY.pitch[0],
                dstY.width,output->width/2,output->height/2,bitDepth,lut+FGS_STRENGTH_LUT_SIZE);
        } else {
            kernel_fgs_source_curve_blend<Type,shift,1,true><<<gridC,block,0,stream>>>(
                dst.ptr[0],dst.pitch[0],src.ptr[0],src.pitch[0],dstY.ptr[0],dstY.pitch[0],
                dstY.width,dst.width,dst.height,bitDepth,lut+(c+1)*FGS_STRENGTH_LUT_SIZE);
        }
        if ((sts=err_to_rgy(cudaGetLastError())) != RGY_ERR_NONE) return sts;
    }
    return RGY_ERR_NONE;
}

template<typename Type, int shift, int components>
static RGY_ERR launch_bilateral(const RGYFrameInfo& dst, const RGYFrameInfo& src,
    const int width, const int height, const int bitDepth, const float sigma,
    const float *sigmaMap, const FilmGrainBlockMetric *detailMetrics,
    const int blocksX, const int blocksY, const int planeBlockSize, cudaStream_t stream,
    const float detailProtectionScale = 1.0f, const bool directionalDenoise = false) {
    const dim3 block(FGS_BILATERAL_BLOCK_X, FGS_BILATERAL_BLOCK_Y);
    const dim3 grid(divCeil(width, static_cast<int>(block.x)), divCeil(height, static_cast<int>(block.y)));
    kernel_fgs_bilateral<Type, shift, components><<<grid, block, 0, stream>>>(
        dst.ptr[0], dst.pitch[0], src.ptr[0], src.pitch[0], width, height, (1 << bitDepth) - 1, sigma,
        sigmaMap, detailMetrics, blocksX, blocksY, planeBlockSize, detailProtectionScale, directionalDenoise);
    return err_to_rgy(cudaGetLastError());
}

template<typename Type, int shift, int components, bool chroma>
static RGY_ERR launch_model_stats(const RGYFrameInfo& src, const RGYFrameInfo& denoised,
    const int width, const int height, const int component, const RGYFrameInfo& lumaSrc,
    const RGYFrameInfo& lumaDenoised, const int blocksX, const int blocksY, const int bitDepth,
    const uint8_t *flatMask, const FilmGrainBlockMetric *metrics,
    FilmGrainGpuPlaneStats *stats, cudaStream_t stream) {
    const dim3 block(8, 8);
    const dim3 grid(blocksX, blocksY);
    kernel_fgs_model_stats<Type, shift, components, chroma><<<grid, block, 0, stream>>>(
        src.ptr[0], src.pitch[0], denoised.ptr[0], denoised.pitch[0], width, height, component,
        lumaSrc.ptr[0], lumaSrc.pitch[0], lumaDenoised.ptr[0], lumaDenoised.pitch[0],
        lumaSrc.width, lumaSrc.height, blocksX, bitDepth, flatMask, metrics, stats);
    return err_to_rgy(cudaGetLastError());
}

} // namespace

struct NVEncFilterFilmGrain::AnalyzerState {
    std::deque<FilmGrainHostStats> history;
    std::vector<float> previousBlockMeans;
    float stableNoise;
    float autoRetain;
    int64_t lastTimestamp;
    NV_ENC_FILM_GRAIN_PARAMS_AV1 lastParams;
    NV_ENC_FILM_GRAIN_PARAMS_AV1 pendingParams;
    std::array<float, 3> lastTemplateGain;
    std::array<float, 3> pendingTemplateGain;
    bool lastParamsValid;
    bool pendingParamsValid;
    bool modelWindowSettled;
    int pendingStreak;
    int framesSinceModelUpdate;
    int heldStreak;
    fgsmodel::FilmGrainSynthesisRecovery synthesisRecovery;
    fgsmodel::FilmGrainSourceCaps sourceCaps;
    fgsmodel::FilmGrainSourceCaps cleanCaps;
    // dark-area only: replica of sourceCaps' luma gate. The rule can skip luma
    // caps, which must not change when the quiet-chroma guard runs, so this
    // receives every luma preserveRange production would make.
    fgsmodel::FilmGrainSourceCaps lumaGate;
    // dark-area=2 only: the caps dark-area=1 would hold. They keep driving the
    // source blend, so the base picture stays exactly the dark-area=1 base
    // while the relaxed caps above shape only the signalled grain curve.
    fgsmodel::FilmGrainSourceCaps blendSourceCaps;
    fgsmodel::FilmGrainSourceCaps blendCleanCaps;
    // dark-area=3 only: luma evidence for the signalled curve, as absolute ceilings.
    fgsmodel::FilmGrainStrengthCeiling lumaCeiling;
    bool sourceFallbackActive;
    int fidelityRecoveryFrames;

    AnalyzerState() : history(), previousBlockMeans(), stableNoise(0.0f), autoRetain(0.0f),
        lastTimestamp(std::numeric_limits<int64_t>::min()), lastParams(), pendingParams(),
        lastTemplateGain{1.0f, 1.0f, 1.0f}, pendingTemplateGain{1.0f, 1.0f, 1.0f},
        lastParamsValid(false), pendingParamsValid(false), modelWindowSettled(false),
        pendingStreak(0), framesSinceModelUpdate(0), heldStreak(0),
        sourceFallbackActive(false), fidelityRecoveryFrames(0) {}
    void advanceModelAge() {
        if (framesSinceModelUpdate < std::numeric_limits<int>::max()) ++framesSinceModelUpdate;
    }
    void clear(const bool resetRecovery = false) {
        if (resetRecovery) { synthesisRecovery.reset(); sourceCaps.reset(); cleanCaps.reset(); lumaGate.reset(); blendSourceCaps.reset(); blendCleanCaps.reset(); lumaCeiling.reset(); }
        history.clear();
        previousBlockMeans.clear();
        stableNoise = 0.0f;
        autoRetain = 0.0f;
        lastTimestamp = std::numeric_limits<int64_t>::min();
        std::memset(&lastParams, 0, sizeof(lastParams));
        std::memset(&pendingParams, 0, sizeof(pendingParams));
        lastTemplateGain.fill(1.0f);
        pendingTemplateGain.fill(1.0f);
        lastParamsValid = false;
        pendingParamsValid = false;
        modelWindowSettled = false;
        pendingStreak = 0;
        framesSinceModelUpdate = 0;
        heldStreak = 0;
        sourceFallbackActive = false;
        fidelityRecoveryFrames = 0;
    }
};

NVEncFilmGrainAnalyzerConfig::NVEncFilmGrainAnalyzerConfig() :
    enable(true), analyzeChroma(true), clipToRestrictedRange(true), restrictedBlackFloor(false),
    denoiser(FGS_DENOISE_FFT3D), fft3dTemporal(1), motionRefs(2), residualRetain(0.0f), autoRetainMax(0.5f), retainLowpassSigma(0.0f), darkAreaCeiling(40), darkAreaRule(false), denoiseLevel(0.0f),
    denoisePasses(2), modelWindow(8), minModelFrames(1), minFlatBlocks(8),
    minFlatFraction(0.02f), minNoiseLevel(0.5f), maxNoiseLevel(50.0f) {
}

bool NVEncFilmGrainAnalyzerConfig::operator==(const NVEncFilmGrainAnalyzerConfig& other) const {
    return enable == other.enable
        && analyzeChroma == other.analyzeChroma
        && clipToRestrictedRange == other.clipToRestrictedRange
        && restrictedBlackFloor == other.restrictedBlackFloor
        && denoiser == other.denoiser
        && fft3dTemporal == other.fft3dTemporal
        && motionRefs == other.motionRefs
        && residualRetain == other.residualRetain
        && autoRetainMax == other.autoRetainMax
        && retainLowpassSigma == other.retainLowpassSigma
        && darkAreaRule == other.darkAreaRule
        && darkAreaCeiling == other.darkAreaCeiling
        && denoiseLevel == other.denoiseLevel
        && denoisePasses == other.denoisePasses
        && modelWindow == other.modelWindow
        && minModelFrames == other.minModelFrames
        && minFlatBlocks == other.minFlatBlocks
        && minFlatFraction == other.minFlatFraction
        && minNoiseLevel == other.minNoiseLevel
        && maxNoiseLevel == other.maxNoiseLevel;
}

tstring NVEncFilmGrainAnalyzerConfig::print() const {
    return strsprintf(_T("film-grain: denoise=%s%s, denoiser=%s, chroma=%s, window=%d%s%s%s%s%s"),
        denoiseLevel <= 0.0f ? _T("auto") : _T(""),
        denoiseLevel <= 0.0f ? _T("") : strsprintf(_T("%.2f"), denoiseLevel).c_str(),
        denoiser == FGS_DENOISE_FFT3D
            ? (fft3dTemporal >= 2 ? _T("fft3d(bt2)") : _T("fft3d"))
            : (denoiser == FGS_DENOISE_MOTION ? _T("motion") : _T("bilateral")),
        analyzeChroma ? _T("on") : _T("off"), modelWindow,
        denoiser == FGS_DENOISE_MOTION ? strsprintf(_T(", motion-refs=%d"), motionRefs).c_str() : _T(""),
        residualRetain < 0.0f ? strsprintf(_T(", retain=auto, retain-max=%.2f"), autoRetainMax).c_str()
            : (residualRetain > 0.0f ? strsprintf(_T(", retain=%.2f"), residualRetain).c_str() : _T("")),
        retainLowpassSigma > 0.0f ? strsprintf(_T(", retain-lp=%.2f"), retainLowpassSigma).c_str() : _T(""),
        darkAreaRule ? (darkAreaCeiling >= 255 ? strsprintf(_T(", dark-area=%d"), darkAreaCeiling - 253).c_str() : _T(", dark-area=1")) : _T(""),
        restrictedBlackFloor ? _T(", range-clip=0") : _T(""));
}

RGYFrameDataFilmGrain::RGYFrameDataFilmGrain() :
    RGYFrameData(), m_params(), m_diagnostics(), m_timestamp(-1), m_inputFrameId(-1) {
    std::memset(&m_params, 0, sizeof(m_params));
}

RGYFrameDataFilmGrain::RGYFrameDataFilmGrain(const NV_ENC_FILM_GRAIN_PARAMS_AV1& params,
    const NVEncFilmGrainDiagnostics& diagnostics, const int64_t timestamp, const int inputFrameId) :
    RGYFrameData(), m_params(params), m_diagnostics(diagnostics), m_timestamp(timestamp), m_inputFrameId(inputFrameId) {
}

RGYFrameDataFilmGrain::~RGYFrameDataFilmGrain() {
}

std::shared_ptr<RGYFrameDataFilmGrain> nvenc_film_grain_get_frame_data(const RGYFrameInfo *frame) {
    if (!frame) return nullptr;
    const auto found = std::find_if(frame->dataList.begin(), frame->dataList.end(),
        [](const std::shared_ptr<RGYFrameData>& data) {
            return std::dynamic_pointer_cast<RGYFrameDataFilmGrain>(data) != nullptr;
        });
    return found == frame->dataList.end() ? nullptr : std::dynamic_pointer_cast<RGYFrameDataFilmGrain>(*found);
}

void nvenc_film_grain_erase_frame_data(std::vector<std::shared_ptr<RGYFrameData>>& dataList) {
    dataList.erase(std::remove_if(dataList.begin(), dataList.end(),
        [](const std::shared_ptr<RGYFrameData>& data) {
            return std::dynamic_pointer_cast<RGYFrameDataFilmGrain>(data) != nullptr;
        }), dataList.end());
}

NVEncFilterParamFilmGrain::NVEncFilterParamFilmGrain() : filmGrain() {
}

NVEncFilterParamFilmGrain::~NVEncFilterParamFilmGrain() {
}

tstring NVEncFilterParamFilmGrain::print() const {
    return filmGrain.print();
}

NVEncFilterFilmGrain::NVEncFilterFilmGrain() :
    m_denoiseWork(), m_detailReference(), m_detailConfidence(), m_detailReferenceValid(false), m_trainingHistory(std::make_unique<FilmGrainTrainingHistory>()), m_fft3d(), m_fft3dParam(), m_fft3dSigma(-1.0f),
    m_motionDegrain(), m_motionDegrainParam(),
    m_blockMetrics(), m_blockMask(), m_sigmaMap(), m_strengthLut(), m_sourceBlendLut(), m_retainLpScratch(), m_sceneCounts(), m_modelStats(),
    m_tableOutPath(), m_tableTimebase(), m_tableFrameDuration10MHz(0), m_tableEntries(), m_tableWriter(),
    m_state(std::make_unique<AnalyzerState>()), m_blocksX(0), m_blocksY(0) {
    m_name = _T("film-grain");
    m_pathThrough = FILTER_PATHTHROUGH_NONE;
}

NVEncFilterFilmGrain::~NVEncFilterFilmGrain() {
    close();
}

void NVEncFilterFilmGrain::resetTemporalState() {
    m_detailReferenceValid = false;
    m_trainingHead = m_trainingCount = 0;
    m_trainingHistory->reset();
    if (m_state) m_state->clear(true);
    if (m_fft3d) m_fft3d->resetTemporalState();
    if (m_motionDegrain) m_motionDegrain->resetTemporalState();
}

namespace {

// includeLuma selects between an all-plane pass and a chroma-only pass.
// detailMetrics optionally fades luma refinement around structured detail;
// chroma is always filtered because the metrics describe luma blocks.
template<typename Type, int shift>
static RGY_ERR denoise_frame_typed(RGYFrameInfo *dst, RGYFrameInfo *work, const RGYFrameInfo *src,
    const bool chroma, const bool includeLuma, const int passes, const int bitDepth, const float sigma,
    const float *sigmaMap, const FilmGrainBlockMetric *detailMetrics,
    const int blocksX, const int blocksY, cudaStream_t stream, const float detailProtectionScale, const bool directionalDenoise) {
    for (int pass = 0; pass < passes; ++pass) {
        const RGYFrameInfo *passSrc = pass == 0 ? src : work;
        RGYFrameInfo *passDst = pass + 1 == passes ? dst : work;
        if (includeLuma) {
            auto srcY = getPlane(passSrc, RGY_PLANE_Y);
            auto dstY = getPlane(passDst, RGY_PLANE_Y);
            auto sts = launch_bilateral<Type, shift, 1>(dstY, srcY, srcY.width, srcY.height, bitDepth, sigma,
                sigmaMap, detailMetrics, blocksX, blocksY, FGS_BLOCK_SIZE, stream, detailProtectionScale, directionalDenoise);
            if (sts != RGY_ERR_NONE) return sts;
        }
        if (!chroma) continue;
        const bool semiPlanar = src->csp == RGY_CSP_NV12 || src->csp == RGY_CSP_P010;
        if (semiPlanar) {
            auto srcUV = getPlane(passSrc, RGY_PLANE_U);
            auto dstUV = getPlane(passDst, RGY_PLANE_U);
            auto sts = launch_bilateral<Type, shift, 2>(dstUV, srcUV, src->width / 2, src->height / 2, bitDepth, sigma,
                sigmaMap, nullptr, blocksX, blocksY, FGS_BLOCK_SIZE / 2, stream);
            if (sts != RGY_ERR_NONE) return sts;
        } else {
            for (int plane = RGY_PLANE_U; plane <= RGY_PLANE_V; ++plane) {
                auto srcC = getPlane(passSrc, static_cast<RGY_PLANE>(plane));
                auto dstC = getPlane(passDst, static_cast<RGY_PLANE>(plane));
                auto sts = launch_bilateral<Type, shift, 1>(dstC, srcC, srcC.width, srcC.height, bitDepth, sigma,
                    sigmaMap, nullptr, blocksX, blocksY, FGS_BLOCK_SIZE / 2, stream);
                if (sts != RGY_ERR_NONE) return sts;
            }
        }
    }
    return RGY_ERR_NONE;
}

static RGY_ERR denoise_frame(RGYFrameInfo *dst, RGYFrameInfo *work, const RGYFrameInfo *src,
    const bool chroma, const bool includeLuma, const int passes, const int bitDepth, const float sigma,
    const float *sigmaMap, const FilmGrainBlockMetric *detailMetrics,
    const int blocksX, const int blocksY, cudaStream_t stream, const float detailProtectionScale = 1.0f, const bool directionalDenoise = false) {
    switch (src->csp) {
    case RGY_CSP_NV12:
    case RGY_CSP_YV12:
        return denoise_frame_typed<uint8_t, 0>(dst, work, src, chroma, includeLuma, passes, bitDepth, sigma, sigmaMap, detailMetrics, blocksX, blocksY, stream, detailProtectionScale, directionalDenoise);
    case RGY_CSP_YV12_10:
        return denoise_frame_typed<uint16_t, 0>(dst, work, src, chroma, includeLuma, passes, bitDepth, sigma, sigmaMap, detailMetrics, blocksX, blocksY, stream, detailProtectionScale, directionalDenoise);
    case RGY_CSP_P010:
        return denoise_frame_typed<uint16_t, 6>(dst, work, src, chroma, includeLuma, passes, bitDepth, sigma, sigmaMap, detailMetrics, blocksX, blocksY, stream, detailProtectionScale, directionalDenoise);
    default:
        return RGY_ERR_UNSUPPORTED;
    }
}

template<typename Type, int shift>
static RGY_ERR collect_model_stats_typed(const RGYFrameInfo *src, const RGYFrameInfo *denoised,
    const bool chroma, const int blocksX, const int blocksY, const int bitDepth, const uint8_t *mask,
    const FilmGrainBlockMetric *metrics, FilmGrainGpuStats *stats, cudaStream_t stream) {
    const auto srcY = getPlane(src, RGY_PLANE_Y);
    const auto dstY = getPlane(denoised, RGY_PLANE_Y);
    auto sts = launch_model_stats<Type, shift, 1, false>(srcY, dstY, srcY.width, srcY.height, 0,
        srcY, dstY, blocksX, blocksY, bitDepth, mask, metrics, &stats->plane[0], stream);
    if (sts != RGY_ERR_NONE || !chroma) return sts;
    const bool semiPlanar = src->csp == RGY_CSP_NV12 || src->csp == RGY_CSP_P010;
    if (semiPlanar) {
        const auto srcUV = getPlane(src, RGY_PLANE_U);
        const auto dstUV = getPlane(denoised, RGY_PLANE_U);
        for (int component = 0; component < 2; ++component) {
            sts = launch_model_stats<Type, shift, 2, true>(srcUV, dstUV, src->width / 2, src->height / 2,
                component, srcY, dstY, blocksX, blocksY, bitDepth, mask, metrics, &stats->plane[component + 1], stream);
            if (sts != RGY_ERR_NONE) return sts;
        }
    } else {
        for (int plane = RGY_PLANE_U; plane <= RGY_PLANE_V; ++plane) {
            const auto srcC = getPlane(src, static_cast<RGY_PLANE>(plane));
            const auto dstC = getPlane(denoised, static_cast<RGY_PLANE>(plane));
            sts = launch_model_stats<Type, shift, 1, true>(srcC, dstC, srcC.width, srcC.height, 0,
                srcY, dstY, blocksX, blocksY, bitDepth, mask, metrics, &stats->plane[plane], stream);
            if (sts != RGY_ERR_NONE) return sts;
        }
    }
    return RGY_ERR_NONE;
}

static RGY_ERR collect_model_stats(const RGYFrameInfo *src, const RGYFrameInfo *denoised,
    const bool chroma, const int blocksX, const int blocksY, const int bitDepth, const uint8_t *mask,
    const FilmGrainBlockMetric *metrics, FilmGrainGpuStats *stats, cudaStream_t stream) {
    switch (src->csp) {
    case RGY_CSP_NV12:
    case RGY_CSP_YV12:
        return collect_model_stats_typed<uint8_t, 0>(src, denoised, chroma, blocksX, blocksY, bitDepth, mask, metrics, stats, stream);
    case RGY_CSP_YV12_10:
        return collect_model_stats_typed<uint16_t, 0>(src, denoised, chroma, blocksX, blocksY, bitDepth, mask, metrics, stats, stream);
    case RGY_CSP_P010:
        return collect_model_stats_typed<uint16_t, 6>(src, denoised, chroma, blocksX, blocksY, bitDepth, mask, metrics, stats, stream);
    default:
        return RGY_ERR_UNSUPPORTED;
    }
}

static int select_spatial_training(const FilmGrainBlockMetric *metrics, const int blockCount,
    const float minSigma, const float maxSigma, const int requiredBlocks, uint8_t *mask) {
    std::memset(mask, 0, blockCount);
    std::vector<int> candidates;
    candidates.reserve(blockCount);
    for (int i = 0; i < blockCount; ++i) {
        if (metrics[i].sigma >= minSigma && metrics[i].sigma <= maxSigma && metrics[i].score > 0.0f) {
            if (metrics[i].flat) mask[i] = 1;
            if (metrics[i].score >= 0.5f) candidates.push_back(i);
        }
    }
    std::sort(candidates.begin(), candidates.end(), [metrics](const int a, const int b) {
        return metrics[a].score > metrics[b].score;
    });
    int selected = static_cast<int>(std::count(mask, mask + blockCount, static_cast<uint8_t>(1)));
    // Always take the top decile of scored blocks in addition to the blocks
    // passing the strict gradient thresholds (libaom flat_block_finder_run
    // marks the 90th score percentile as flat).  Strong grain inflates the
    // gradient metrics, so strict-threshold selection alone samples only the
    // weakest-grain regions and biases the strength curve.
    const int topDecile = blockCount / 10;
    int examined = 0;
    for (const auto index : candidates) {
        if (examined >= topDecile && selected >= requiredBlocks) break;
        if (!mask[index]) { mask[index] = 1; ++selected; }
        ++examined;
    }
    return selected;
}

static float selected_noise(const FilmGrainBlockMetric *metrics, const int blockCount, const uint8_t *mask) {
    std::vector<float> noise;
    for (int i = 0; i < blockCount; ++i) if (mask[i]) noise.push_back(metrics[i].sigma);
    if (noise.empty()) return 0.0f;
    const auto middle = noise.begin() + noise.size() / 2;
    std::nth_element(noise.begin(), middle, noise.end());
    return *middle;
}

} // namespace

RGY_ERR NVEncFilterFilmGrain::init(std::shared_ptr<NVEncFilterParam> pParam, std::shared_ptr<RGYLog> pPrintMes) {
    m_pLog = pPrintMes;
    auto prm = std::dynamic_pointer_cast<NVEncFilterParamFilmGrain>(pParam);
    if (!prm) {
        AddMessage(RGY_LOG_ERROR, _T("Invalid parameter type.\n"));
        return RGY_ERR_INVALID_PARAM;
    }
    if (prm->frameIn.width <= 0 || prm->frameIn.height <= 0
        || cmpFrameInfoCspResolution(&prm->frameIn, &prm->frameOut)) {
        AddMessage(RGY_LOG_ERROR, _T("Input and output format must match.\n"));
        return RGY_ERR_INVALID_PARAM;
    }
    switch (prm->frameIn.csp) {
    case RGY_CSP_NV12:
    case RGY_CSP_YV12:
    case RGY_CSP_YV12_10:
    case RGY_CSP_P010:
        break;
    default:
        AddMessage(RGY_LOG_ERROR, _T("Unsupported colorspace: %s.\n"), RGY_CSP_NAMES[prm->frameIn.csp]);
        return RGY_ERR_UNSUPPORTED;
    }
    auto& config = prm->filmGrain;
    config.denoisePasses = clamp(config.denoisePasses, 1, 2);
    config.modelWindow = clamp(config.modelWindow, 1, 32);
    config.minModelFrames = clamp(config.minModelFrames, 1, config.modelWindow);
    config.minFlatBlocks = std::max(2, config.minFlatBlocks);
    config.minFlatFraction = clamp(config.minFlatFraction, 0.0f, 1.0f);
    config.minNoiseLevel = std::max(0.05f, config.minNoiseLevel);
    config.maxNoiseLevel = std::max(config.minNoiseLevel, config.maxNoiseLevel);
    config.denoiseLevel = clamp(config.denoiseLevel, 0.0f, 50.0f);
    config.motionRefs = clamp(config.motionRefs, 1, 2);
    if (!(config.autoRetainMax >= 0.0f && config.autoRetainMax <= FGS_AUTO_RETAIN_MAX)) {
        AddMessage(RGY_LOG_ERROR, _T("Automatic film-grain retain-max must be finite and in 0.0 - 0.5.\n"));
        return RGY_ERR_INVALID_PARAM;
    }
    config.residualRetain = config.residualRetain < 0.0f
        ? -1.0f : clamp(config.residualRetain, 0.0f, 0.9f);
    if (!(config.retainLowpassSigma == 0.0f || (config.retainLowpassSigma >= 0.5f && config.retainLowpassSigma <= 8.0f))) {
        AddMessage(RGY_LOG_ERROR, _T("Film-grain retain-lp must be 0 or in 0.5 - 8.\n"));
        return RGY_ERR_INVALID_PARAM;
    }

    auto sts = AllocFrameBuf(prm->frameOut, 2);
    if (sts != RGY_ERR_NONE) return sts;
    for (int plane = 0; plane < RGY_CSP_PLANES[prm->frameOut.csp]; ++plane) {
        prm->frameOut.pitch[plane] = m_frameBuf[0]->frame.pitch[plane];
    }
    m_denoiseWork = std::make_unique<CUFrameBuf>(prm->frameOut);
    m_denoiseWork->releasePtr();
    if ((sts = m_denoiseWork->alloc()) != RGY_ERR_NONE) return sts;

    m_blocksX = divCeil(prm->frameIn.width, FGS_BLOCK_SIZE);
    m_blocksY = divCeil(prm->frameIn.height, FGS_BLOCK_SIZE);
    m_detailReference.reset();
    m_detailConfidence.reset();
    m_detailReferenceValid = false;
    m_trainingHistory->reset();
    m_trainingHead = m_trainingCount = 0;
    for (auto& frame : m_trainingSources) frame.reset();
    m_futureMetrics.reset();
    m_futureConfidence.reset();
    if (config.denoiser == FGS_DENOISE_BILATERAL) {
        for (auto& frame : m_trainingSources) {
            frame = std::make_unique<CUFrameBuf>(prm->frameIn);
            frame->releasePtr();
            if ((sts = frame->alloc()) != RGY_ERR_NONE) return sts;
        }
        m_futureMetrics = std::make_unique<CUMemBufPair>(
            static_cast<size_t>(m_blocksX) * m_blocksY * sizeof(FilmGrainBlockMetric));
        m_futureConfidence = std::make_unique<CUMemBuf>(static_cast<size_t>(m_blocksX) * m_blocksY * sizeof(float));
        if ((sts = m_futureMetrics->alloc()) != RGY_ERR_NONE
            || (sts = m_futureConfidence->alloc()) != RGY_ERR_NONE) return sts;
        m_detailReference = std::make_unique<CUFrameBuf>(prm->frameIn);
        m_detailReference->releasePtr();
        m_detailConfidence = std::make_unique<CUMemBuf>(static_cast<size_t>(m_blocksX) * m_blocksY * sizeof(float));
        if ((sts = m_detailReference->alloc()) != RGY_ERR_NONE
            || (sts = m_detailConfidence->alloc()) != RGY_ERR_NONE) return sts;
    }
    m_blockMetrics = std::make_unique<CUMemBufPair>(
        static_cast<size_t>(m_blocksX) * m_blocksY * sizeof(FilmGrainBlockMetric));
    m_blockMask = std::make_unique<CUMemBufPair>(static_cast<size_t>(m_blocksX) * m_blocksY);
    m_sigmaMap = std::make_unique<CUMemBufPair>(static_cast<size_t>(m_blocksX) * m_blocksY * sizeof(float));
    m_strengthLut = std::make_unique<CUMemBufPair>(3 * FGS_STRENGTH_LUT_SIZE * sizeof(float));
    m_sourceBlendLut = std::make_unique<CUMemBufPair>(3 * FGS_STRENGTH_LUT_SIZE * sizeof(float));
    m_sceneCounts = std::make_unique<CUMemBufPair>(8 * sizeof(uint32_t));
    m_retainLpScratch.reset();
    if (config.retainLowpassSigma > 0.0f) {
        m_retainLpScratch = std::make_unique<CUMemBuf>(static_cast<size_t>(prm->frameIn.width) * prm->frameIn.height * sizeof(float));
        if ((sts = m_retainLpScratch->alloc()) != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to allocate film-grain retain-lp scratch: %s.\n"), get_err_mes(sts));
            return sts;
        }
    }
    m_modelStats = std::make_unique<CUMemBufPair>(sizeof(FilmGrainGpuStats));
    if ((sts = m_blockMetrics->alloc()) != RGY_ERR_NONE
        || (sts = m_blockMask->alloc()) != RGY_ERR_NONE
        || (sts = m_sigmaMap->alloc()) != RGY_ERR_NONE
        || (sts = m_strengthLut->alloc()) != RGY_ERR_NONE
        || (sts = m_sourceBlendLut->alloc()) != RGY_ERR_NONE
        || (sts = m_sceneCounts->alloc()) != RGY_ERR_NONE
        || (sts = m_modelStats->alloc()) != RGY_ERR_NONE) {
        AddMessage(RGY_LOG_ERROR, _T("Failed to allocate film-grain analysis buffers: %s.\n"), get_err_mes(sts));
        return sts;
    }
    config.fft3dTemporal = clamp(config.fft3dTemporal, 1, 2);
    if (config.denoiser == FGS_DENOISE_FFT3D) {
        m_motionDegrain.reset();
        m_motionDegrainParam.reset();
        m_fft3dParam = std::make_shared<NVEncFilterParamDenoiseFFT3D>();
        m_fft3dParam->frameIn = prm->frameIn;
        m_fft3dParam->frameOut = prm->frameOut;
        m_fft3dParam->baseFps = prm->baseFps;
        m_fft3dParam->bOutOverwrite = false;
        m_fft3dParam->compute_capability = prm->compute_capability;
        // This filter runs with the encoder csp (NV12/P010); the FFT3D chroma
        // path needs planar U/V, so the child denoises luma only and chroma is
        // handled by the bilateral pass.
        m_fft3dParam->processChroma = false;
        auto& fft3d = m_fft3dParam->fft3d;
        fft3d.enable = true;
        fft3d.sigma = std::max(1.0f, config.denoiseLevel); // reprogrammed from the measured noise per frame
        fft3d.amount = 1.0f;
        fft3d.method = 0;
        fft3d.temporal = 0;
        fft3d.bt = config.fft3dTemporal;
        fft3d.degrid = 0.0f;
        fft3d.signorm = true; // sigma in real 8-bit noise-std units
        m_fft3d = std::make_unique<NVEncFilterDenoiseFFT3D>();
        if ((sts = m_fft3d->init(m_fft3dParam, pPrintMes)) != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to init FFT3D denoiser for film-grain: %s.\n"), get_err_mes(sts));
            return sts;
        }
        m_fft3dSigma = fft3d.sigma;
    } else if (config.denoiser == FGS_DENOISE_MOTION) {
        m_fft3d.reset();
        m_fft3dParam.reset();
        m_fft3dSigma = -1.0f;
        m_motionDegrainParam = std::make_shared<NVEncFilterParamDegrain>();
        m_motionDegrainParam->frameIn = prm->frameIn;
        m_motionDegrainParam->frameOut = prm->frameOut;
        m_motionDegrainParam->baseFps = prm->baseFps;
        m_motionDegrainParam->bOutOverwrite = false;
        m_motionDegrainParam->attachAnalysisData = false;
        m_motionDegrainParam->causal = true;
        auto& degrain = m_motionDegrainParam->degrain;
        degrain.enable = true;
        degrain.mode = VppDegrainMode::Degrain;
        degrain.stage = VppDegrainStage::TR1;
        degrain.delta = config.motionRefs;
        degrain.levels = 2;
        degrain.blksize = 32;
        degrain.overlap = 16;
        // General-purpose degrain defaults are intentionally conservative
        // (thsad=640).  Grain extraction needs the temporally random component
        // to participate in the blend, so the render threshold is raised.
        degrain.thsad = 4000;
        // The scene-change threshold must stay SEPARATE and far lower: reusing
        // the render value here disabled scene gating entirely and blended
        // straight across hard cuts (the clip T f388 ghost).  It cannot
        // be a constant either -- grain-only SAD is ~1.6*sigma*blockArea, so a
        // fixed low value scene-disables every frame on heavy grain.  Start at
        // the library default; run_filter retunes it each frame from the
        // measured noise level (the degrainer re-reads the shared param).
        degrain.thscd1 = FILTER_DEFAULT_DEGRAIN_THSCD1;
        // Keep the final encoder-surface filter one-in/one-out.  Direction 2
        // retains only already available reference frames; a later pipeline
        // stage can enable bidirectional lookahead without changing O/B/R.
        degrain.useFlag = 2;
        // Encoder surfaces are semi-planar.  The motion filter handles luma;
        // chroma remains in the retained source and receives the existing
        // edge-aware local denoise below before residual modelling.
        degrain.chroma = false;
        m_motionDegrain = std::make_unique<NVEncFilterDegrain>();
        if ((sts = m_motionDegrain->init(m_motionDegrainParam, pPrintMes)) != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to init motion degrain for film-grain: %s.\n"), get_err_mes(sts));
            return sts;
        }
    } else {
        m_fft3d.reset();
        m_fft3dParam.reset();
        m_fft3dSigma = -1.0f;
        m_motionDegrain.reset();
        m_motionDegrainParam.reset();
    }
    m_tableOutPath = prm->tableOutPath;
    m_tableTimebase = prm->timebase.is_valid() ? prm->timebase
        : rgy_rational<int>(prm->baseFps.d(), prm->baseFps.n());
    m_tableFrameDuration10MHz = std::max<int64_t>(1,
        rational_rescale(1, rgy_rational<int>(prm->baseFps.d(), prm->baseFps.n()), rgy_rational<int>(1, 10000000)));
    m_tableEntries.clear();
    m_tableWriter.reset();
    if (!m_tableOutPath.empty()) {
        tstring error;
        m_tableWriter = NVEncFilmGrainTableWriter::create(m_tableOutPath, error);
        if (!m_tableWriter) {
            AddMessage(RGY_LOG_ERROR, _T("film-grain: %s\n"), error.c_str());
            return RGY_ERR_FILE_OPEN;
        }
    }
    if (!m_state) m_state = std::make_unique<AnalyzerState>();
    m_state->clear(true);
    setFilterInfo(prm->print());
    m_param = prm;
    return RGY_ERR_NONE;
}

void NVEncFilterFilmGrain::recordTableEntry(const int64_t timestamp, const int64_t duration,
    const NV_ENC_FILM_GRAIN_PARAMS_AV1& params) {
    const auto to10MHz = rgy_rational<int>(1, 10000000);
    const int64_t start = rational_rescale(timestamp, m_tableTimebase, to10MHz);
    int64_t end = (duration > 0)
        ? rational_rescale(timestamp + duration, m_tableTimebase, to10MHz)
        : start + m_tableFrameDuration10MHz;
    if (end <= start) end = start + 1;
    if (!m_tableEntries.empty()) {
        auto& last = m_tableEntries.back();
        if (start <= last.startTime) return; // out-of-order timestamp; keep the table monotonic
        if (start <= last.endTime && std::memcmp(&last.params, &params, sizeof(params)) == 0) {
            last.endTime = std::max(last.endTime, end);
            return;
        }
        last.endTime = std::min(last.endTime, start); // guard rounding overlap between entries
    }
    NVEncFilmGrainTableEntry entry = {};
    entry.startTime = start;
    entry.endTime = end;
    entry.randomSeed = static_cast<uint16_t>((m_tableEntries.size() * 7919u + 12345u) & 0xffffu);
    entry.sourceUpdateParameters = true;
    entry.params = params;
    m_tableEntries.push_back(entry);
}

RGY_ERR NVEncFilterFilmGrain::finishTable() {
    if (!m_tableWriter) return RGY_ERR_NONE;
    tstring error;
    const bool written = m_tableWriter->write(m_tableEntries, error);
    m_tableWriter.reset();
    if (!written) {
        AddMessage(RGY_LOG_ERROR, _T("film-grain: %s\n"), error.c_str());
        return RGY_ERR_UNKNOWN;
    }
    AddMessage(RGY_LOG_INFO, _T("film-grain: wrote grain table (%d active entries): %s\n"),
        static_cast<int>(m_tableEntries.size()), m_tableOutPath.c_str());
    return RGY_ERR_NONE;
}

bool NVEncFilterFilmGrain::mayEmitOnDrain() const {
    // Bilateral retains two future sources for startup training. Motion
    // degrain owns its own delayed sources. Both must receive drain calls.
    return m_trainingSources[0] != nullptr || m_motionDegrain != nullptr;
}

RGY_ERR NVEncFilterFilmGrain::run_filter(const RGYFrameInfo *pInputFrame, RGYFrameInfo **ppOutputFrames,
    int *pOutputFrameNum, cudaStream_t stream) {
    if (!pOutputFrameNum || !ppOutputFrames) return RGY_ERR_INVALID_PARAM;
    auto prm = std::dynamic_pointer_cast<NVEncFilterParamFilmGrain>(m_param);
    if (!prm) return RGY_ERR_INVALID_PARAM;

    auto *requestedOutput = ppOutputFrames[0];
    *pOutputFrameNum = 0;
    ppOutputFrames[0] = nullptr;
    const RGYFrameInfo *source = pInputFrame;
    const RGYFrameInfo *cleanBase = pInputFrame;
    RGYFrameInfo *motionOutput[1] = { nullptr };
    int motionOutputCount = 0;
    auto sts = RGY_ERR_NONE;
    const RGYFrameInfo *futureSource[2] = { nullptr, nullptr };
    if (m_trainingSources[0]) {
        const bool haveInput = pInputFrame && pInputFrame->ptr[0];
        if (haveInput) {
            if (m_trainingCount >= static_cast<int>(m_trainingSources.size())) return RGY_ERR_INVALID_CALL;
            auto& queued = m_trainingSources[(m_trainingHead + m_trainingCount) % m_trainingSources.size()]->frame;
            if ((sts = copyFrameAsync(&queued, pInputFrame, stream)) != RGY_ERR_NONE) return sts;
            copyFramePropWithoutRes(&queued, pInputFrame);
            ++m_trainingCount;
            if (m_trainingCount < 3) {
                // No output means there is no downstream completion event yet.
                // Do not let an upstream pool reuse a source before its copy.
                return err_to_rgy(cudaStreamSynchronize(stream));
            }
        }
        if (m_trainingCount == 0) return RGY_ERR_NONE;
        source = cleanBase = &m_trainingSources[m_trainingHead]->frame;
        for (int i = 1; i < m_trainingCount; ++i) {
            futureSource[i - 1] = &m_trainingSources[(m_trainingHead + i) % m_trainingSources.size()]->frame;
        }
        m_trainingHead = (m_trainingHead + 1) % m_trainingSources.size();
        --m_trainingCount;
    }
    if (prm->filmGrain.denoiser == FGS_DENOISE_MOTION) {
        if (!m_motionDegrain) return RGY_ERR_INVALID_CALL;
        if (m_state->stableNoise > 0.0f) {
            // Grain-only SAD is ~1.6*sigma*blockArea, so a useful scene-change
            // threshold must scale with the measured noise: high enough that
            // same-scene grain never trips it, low enough that a hard cut
            // does.  ~2.2x the expected grain SAD -> thscd1 ~ 225*sigma8.
            // The degrainer re-reads the shared param every frame.
            const int bitDepthIn = (pInputFrame->csp == RGY_CSP_NV12 || pInputFrame->csp == RGY_CSP_YV12) ? 8 : 10;
            const float sigma8 = m_state->stableNoise / static_cast<float>(1 << (bitDepthIn - 8));
            m_motionDegrainParam->degrain.thscd1 = clamp(static_cast<int>(225.0f * sigma8),
                FILTER_DEFAULT_DEGRAIN_THSCD1, 2000);
        }
        sts = m_motionDegrain->filter(const_cast<RGYFrameInfo *>(pInputFrame), motionOutput, &motionOutputCount, stream);
        if (sts != RGY_ERR_NONE) return sts;
        if (motionOutputCount == 0) return RGY_ERR_NONE;
        if (motionOutputCount != 1 || !motionOutput[0] || !motionOutput[0]->ptr[0]) {
            AddMessage(RGY_LOG_ERROR, _T("Motion degrain returned an invalid film-grain base frame.\n"));
            return RGY_ERR_INVALID_CALL;
        }
        cleanBase = motionOutput[0];
        source = m_motionDegrain->cachedSourceFrame(cleanBase->inputFrameId, cleanBase->timestamp);
        if (!source) {
            AddMessage(RGY_LOG_ERROR, _T("Could not pair motion-degrained frame id=%d pts=%lld with its retained source.\n"),
                cleanBase->inputFrameId, static_cast<long long>(cleanBase->timestamp));
            return RGY_ERR_INVALID_CALL;
        }
    } else if (!source || !source->ptr[0]) {
        return RGY_ERR_NONE;
    }

    *pOutputFrameNum = 1;
    ppOutputFrames[0] = requestedOutput;
    if (!ppOutputFrames[0]) {
        ppOutputFrames[0] = &m_frameBuf[m_nFrameIdx]->frame;
        m_nFrameIdx = (m_nFrameIdx + 1) % m_frameBuf.size();
    }
    auto *output = ppOutputFrames[0];
    sts = copyFrameAsync(output, cleanBase, stream);
    if (sts != RGY_ERR_NONE) return sts;
    copyFramePropWithoutRes(output, source);
    nvenc_film_grain_erase_frame_data(output->dataList);

    bool adjacentTrainingSource = false;
    NVEncFilmGrainDiagnostics diagnostics;
    diagnostics.totalBlocks = m_blocksX * m_blocksY;
    NV_ENC_FILM_GRAIN_PARAMS_AV1 params = {};
    auto attachResult = [&]() {
        output->dataList.push_back(std::make_shared<RGYFrameDataFilmGrain>(
            params, diagnostics, source->timestamp, source->inputFrameId));
    };
    if (!prm->filmGrain.enable || interlaced(*source)
        || getCudaMemcpyKind(source->mem_type, output->mem_type) != cudaMemcpyDeviceToDevice) {
        m_detailReferenceValid = false;
        m_trainingHistory->reset();
        m_state->synthesisRecovery.preserveSource();
        if (cleanBase != source && (sts = copyFrameAsync(output, source, stream)) != RGY_ERR_NONE) return sts;
        attachResult();
        return RGY_ERR_NONE;
    }

    const int bitDepth = (source->csp == RGY_CSP_NV12 || source->csp == RGY_CSP_YV12) ? 8 : 10;
    const int depthScale = 1 << (bitDepth - 8);
    const auto luma = getPlane(source, RGY_PLANE_Y);
    switch (source->csp) {
    case RGY_CSP_NV12:
    case RGY_CSP_YV12:
        sts = launch_flat_metrics<uint8_t, 0>(source, prm->filmGrain.analyzeChroma,
            static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
        break;
    case RGY_CSP_YV12_10:
        sts = launch_flat_metrics<uint16_t, 0>(source, prm->filmGrain.analyzeChroma,
            static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
        break;
    case RGY_CSP_P010:
        sts = launch_flat_metrics<uint16_t, 6>(source, prm->filmGrain.analyzeChroma,
            static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
        break;
    default:
        return RGY_ERR_UNSUPPORTED;
    }
    if (sts != RGY_ERR_NONE) return sts;
    if (m_detailReference) {
        const auto& reference = m_detailReference->frame;
        adjacentTrainingSource = m_detailReferenceValid && reference.inputFrameId >= 0
            && static_cast<int64_t>(source->inputFrameId) == static_cast<int64_t>(reference.inputFrameId) + 1
            && source->timestamp > reference.timestamp;
        if (adjacentTrainingSource) {
            sts = detail_repeatability(source, &reference,
                static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice),
                static_cast<float *>(m_detailConfidence->ptr), m_blocksX, m_blocksY, depthScale, stream);
            if (sts != RGY_ERR_NONE) return sts;
        } else {
            const auto error = cudaMemsetAsync(m_detailConfidence->ptr, 0, m_detailConfidence->nSize, stream);
            if (error != cudaSuccess) return err_to_rgy(error);
        }
        // Preserve source history even when this frame has no usable grain
        // model. The existing metrics barrier covers this copy as well.
        auto referenceLuma = getPlane(&m_detailReference->frame, RGY_PLANE_Y);
        if ((sts = copyPlaneAsync(&referenceLuma, &luma, stream)) != RGY_ERR_NONE) return sts;
        m_detailReference->frame.inputFrameId = source->inputFrameId;
        m_detailReference->frame.timestamp = source->timestamp;
        m_detailReferenceValid = true;
    }
    if ((sts = m_blockMetrics->copyDtoHAsync(stream)) != RGY_ERR_NONE) return sts;
    auto cudaerr = cudaStreamSynchronize(stream);
    if (cudaerr != cudaSuccess) return err_to_rgy(cudaerr);

    const int blockCount = m_blocksX * m_blocksY;
    const auto metrics = static_cast<const FilmGrainBlockMetric *>(m_blockMetrics->ptrHost);
    auto mask = static_cast<uint8_t *>(m_blockMask->ptrHost);
    const float minSigma = prm->filmGrain.minNoiseLevel * depthScale;
    const float maxSigma = prm->filmGrain.maxNoiseLevel * depthScale;
    const int requiredBlocks = std::max(prm->filmGrain.minFlatBlocks,
        static_cast<int>(std::ceil(blockCount * prm->filmGrain.minFlatFraction)));
    int selected = select_spatial_training(metrics, blockCount, minSigma, maxSigma, requiredBlocks, mask);
    const int trainingCandidates = selected;
    int repeatedTraining = 0;
    bool trainingReady = true;
    if (m_detailReference) {
        std::vector<float> rawNoise;
        rawNoise.reserve(selected);
        for (int i = 0; i < blockCount; ++i) if (mask[i]) rawNoise.push_back(metrics[i].sigma);
        double rawSigma = 0;
        if (!rawNoise.empty()) {
            const auto mid = rawNoise.begin() + rawNoise.size() / 2;
            std::nth_element(rawNoise.begin(), mid, rawNoise.end());
            rawSigma = *mid / depthScale;
        }
        trainingReady = m_trainingHistory->observe(adjacentTrainingSource, blockCount,
            [&](int i) { return metrics[i].mean / depthScale; }, rawSigma);
        const int missingPairs = m_trainingHistory->missingPairs();
        if (!trainingReady && missingPairs >= 1 && missingPairs <= 2 && futureSource[missingPairs - 1]) {
            // Inspect future source evidence without advancing causal history
            // or publishing future model statistics. Cuts, timestamp gaps and
            // changes in noise level cannot qualify the current picture.
            auto futureHistory = *m_trainingHistory;
            const auto *previous = source;
            bool futureReady = false;
            std::vector<uint8_t> futureMask(blockCount);
            for (int n = 0; n < missingPairs; ++n) {
                const auto *future = futureSource[n];
                if (interlaced(*future) || future->inputFrameId < 0
                    || static_cast<int64_t>(future->inputFrameId) != static_cast<int64_t>(previous->inputFrameId) + 1
                    || future->timestamp <= previous->timestamp) break;
                switch (future->csp) {
                case RGY_CSP_NV12:
                case RGY_CSP_YV12:
                    sts = launch_flat_metrics<uint8_t, 0>(future, false,
                        static_cast<FilmGrainBlockMetric *>(m_futureMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
                    break;
                case RGY_CSP_YV12_10:
                    sts = launch_flat_metrics<uint16_t, 0>(future, false,
                        static_cast<FilmGrainBlockMetric *>(m_futureMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
                    break;
                case RGY_CSP_P010:
                    sts = launch_flat_metrics<uint16_t, 6>(future, false,
                        static_cast<FilmGrainBlockMetric *>(m_futureMetrics->ptrDevice), m_blocksX, m_blocksY, bitDepth, stream);
                    break;
                default: return RGY_ERR_UNSUPPORTED;
                }
                if (sts != RGY_ERR_NONE || (sts = m_futureMetrics->copyDtoHAsync(stream)) != RGY_ERR_NONE) return sts;
                const auto error = cudaStreamSynchronize(stream);
                if (error != cudaSuccess) return err_to_rgy(error);
                const auto futureMetrics = static_cast<const FilmGrainBlockMetric *>(m_futureMetrics->ptrHost);
                select_spatial_training(futureMetrics, blockCount, minSigma, maxSigma, requiredBlocks, futureMask.data());
                const double futureSigma = selected_noise(futureMetrics, blockCount, futureMask.data()) / depthScale;
                futureReady = futureHistory.observe(true, blockCount,
                    [&](int i) { return futureMetrics[i].mean / depthScale; }, futureSigma);
                previous = future;
            }
            if (futureReady) {
                auto confidence = static_cast<float *>(m_futureConfidence->ptr);
                // One future pair joins the existing past pair. At the very
                // first frame, use both independent adjacent future pairs.
                auto error = missingPairs == 1
                    ? cudaMemcpyAsync(confidence, m_detailConfidence->ptr, m_futureConfidence->nSize, cudaMemcpyDeviceToDevice, stream)
                    : cudaMemsetAsync(confidence, 0, m_futureConfidence->nSize, stream);
                if (error != cudaSuccess) return err_to_rgy(error);
                if (missingPairs == 2) {
                    sts = detail_repeatability(futureSource[0], futureSource[1],
                        static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice), confidence,
                        m_blocksX, m_blocksY, depthScale, stream);
                    if (sts != RGY_ERR_NONE) return sts;
                }
                sts = detail_repeatability(source, futureSource[0],
                    static_cast<FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice), confidence,
                    m_blocksX, m_blocksY, depthScale, stream);
                if (sts != RGY_ERR_NONE || (sts = m_blockMetrics->copyDtoHAsync(stream)) != RGY_ERR_NONE) return sts;
                error = cudaStreamSynchronize(stream);
                if (error != cudaSuccess) return err_to_rgy(error);
                trainingReady = true;
            }
        }
        for (int i = 0; i < blockCount; ++i) {
            if (mask[i] && !FilmGrainTrainingHistory::supported(trainingReady, metrics[i].repeatability)) {
                mask[i] = 0;
                ++repeatedTraining;
            }
        }
        selected -= repeatedTraining;
    }
    AddMessage(RGY_LOG_DEBUG, _T("fgs-training frame=%d ready=%d excluded=%d selected=%d\n"),
        source->inputFrameId, trainingReady ? 1 : 0, repeatedTraining, selected);
    diagnostics.flatBlocks = selected;
    if (selected < requiredBlocks) {
        // Do not allow a model from before a low-confidence gap to reappear on
        // later frames.  The next reliable region must build a fresh window.
        diagnostics.sceneReset = !m_state->history.empty();
        m_state->clear();
        // Two missing source pairs are not a rejected grain estimate. Keep
        // the source during warmup, then let corroborated independent grain
        // start normally. Actual low-confidence/repeated-source rejection
        // still owns the existing hold and gradual synthesis recovery.
        const bool trainingWarmup = !trainingReady && trainingCandidates >= requiredBlocks;
        // dark-area=4 (experimental): a picture without adjacent training
        // history (a cut, or a flash of light) is not a rejected estimate
        // either, however few flat blocks it has. Arming the 24-fit hold on it
        // keeps synthesis off for a whole strobing scene (The Odyssey, smoke
        // at 6,743 s: no grain parameters on 220 of 336 frames).
        const bool historyGap = !trainingReady && prm->filmGrain.darkAreaRule && prm->filmGrain.darkAreaCeiling >= 257;
        if (!trainingWarmup && !historyGap) m_state->synthesisRecovery.preserveSource();
        AddMessage(RGY_LOG_DEBUG, _T("fgs-model frame=%d pts=%lld reliable=0 reset=%d flat=%d/%d window=0 trainingReady=%d excludedTraining=%d\n"),
            source->inputFrameId, static_cast<long long>(source->timestamp),
            diagnostics.sceneReset ? 1 : 0, diagnostics.flatBlocks, diagnostics.totalBlocks,
            trainingReady ? 1 : 0, repeatedTraining);
        if (cleanBase != source && (sts = copyFrameAsync(output, source, stream)) != RGY_ERR_NONE) return sts;
        attachResult();
        return RGY_ERR_NONE;
    }
    std::vector<float> noiseSamples;
    noiseSamples.reserve(selected);
    for (int i = 0; i < blockCount; ++i) if (mask[i]) noiseSamples.push_back(metrics[i].sigma);
    const auto middle = noiseSamples.begin() + noiseSamples.size() / 2;
    std::nth_element(noiseSamples.begin(), middle, noiseSamples.end());
    const float measuredNoise = *middle;
    std::vector<float> grainCorrelationSamples;
    grainCorrelationSamples.reserve(selected);
    for (int i = 0; i < blockCount; ++i) {
        if (mask[i]) grainCorrelationSamples.push_back(metrics[i].spatialCorrelation);
    }
    const auto correlationMiddle = grainCorrelationSamples.begin() + grainCorrelationSamples.size() / 2;
    std::nth_element(grainCorrelationSamples.begin(), correlationMiddle, grainCorrelationSamples.end());
    const float measuredGrainCorrelation = *correlationMiddle;
    const bool adaptiveSigma = prm->filmGrain.denoiseLevel <= 0.0f;
    const float denoiseSigma = adaptiveSigma
        ? measuredNoise : prm->filmGrain.denoiseLevel * depthScale;
    if (adaptiveSigma) {
        // Only corroborated grain is a denoising-strength observation. A
        // repeated pattern excluded from model training must also lose its
        // local noise estimate, otherwise its picture variance still drives
        // the bilateral filter and erases detail without modelling it.
        // Unselected blocks use the median of the corroborated observations.
        auto sigmaMap = static_cast<float *>(m_sigmaMap->ptrHost);
        for (int i = 0; i < blockCount; ++i) {
            sigmaMap[i] = mask[i] ? clamp(metrics[i].sigma, minSigma, maxSigma) : measuredNoise;
        }
        if ((sts = m_sigmaMap->copyHtoDAsync(stream)) != RGY_ERR_NONE) return sts;
    }
    if ((sts = m_blockMask->copyHtoDAsync(stream)) != RGY_ERR_NONE) return sts;
    uint64_t sceneCutBlockThreshold = 0;
    uint32_t sceneCutNearestDirection = 0;
    if (prm->filmGrain.denoiser == FGS_DENOISE_MOTION) {
        const auto analysis = m_motionDegrain->analyzeResult();
        if (analysis.valid() && analysis.inputFrameId == source->inputFrameId) {
            uint32_t enabledReferenceMask = 0;
            for (int direction = 1; direction < analysis.layout.temporalDirections; direction += 2) {
                if (!analysis.availabilityDisableRefs[direction]) {
                    enabledReferenceMask |= 1u << direction;
                }
            }
            // This is a modelling confidence threshold, not the much looser
            // render threshold.  Exclude residuals from mismatched motion or
            // occlusions so they cannot be learned as synthetic grain.
            const uint32_t confidenceSad = rgy_degrain_scale_sad_threshold(
                m_motionDegrainParam->degrain, *source, 1600, false);
            sts = launch_motion_confidence(static_cast<uint8_t *>(m_blockMask->ptrDevice),
                m_blocksX, m_blocksY, analysis, enabledReferenceMask, confidenceSad, stream);
            if (sts != RGY_ERR_NONE) return sts;
            // Synchronous scene-cut detection for the model: the nearest
            // enabled reference's over-threshold block count is compared
            // against the thscd2 fraction after the stats sync, and a cut
            // clears the model history (the degrainer's own scene gating only
            // protects the rendered base, not the rolling model window).
            sceneCutNearestDirection = enabledReferenceMask & 2u; // direction 1 = t-1
            if (sceneCutNearestDirection) {
                const uint32_t sceneSad = rgy_degrain_scale_sad_threshold(
                    m_motionDegrainParam->degrain, *source, m_motionDegrainParam->degrain.thscd1, false);
                auto cudaerrScene = cudaMemsetAsync(m_sceneCounts->ptrDevice, 0, m_sceneCounts->nSize, stream);
                if (cudaerrScene != cudaSuccess) return err_to_rgy(cudaerrScene);
                sts = launch_scene_sad_count(static_cast<uint32_t *>(m_sceneCounts->ptrDevice),
                    analysis, enabledReferenceMask, sceneSad, stream);
                if (sts != RGY_ERR_NONE) return sts;
                if ((sts = m_sceneCounts->copyDtoHAsync(stream)) != RGY_ERR_NONE) return sts;
                sceneCutBlockThreshold = rgy_degrain_scale_scene_change_block_threshold(
                    static_cast<size_t>(analysis.layout.blocksX) * analysis.layout.blocksY,
                    m_motionDegrainParam->degrain.thscd2);
            }
        }
    }
    if (prm->filmGrain.denoiser == FGS_DENOISE_FFT3D && m_fft3d) {
        const float sigma8 = denoiseSigma / depthScale;
        if (m_fft3dSigma < 0.0f || std::abs(sigma8 - m_fft3dSigma) > std::max(0.3f, m_fft3dSigma * 0.10f)) {
            // A single-frame block Wiener filter with sigma matched 1:1 to the
            // actual noise std only removes ~65-70% of a flat region's noise
            // power (per-bin power is a high-variance estimate of a matched
            // threshold, so gain rarely reaches zero); measured directly by
            // probing denoise-fft3d on synthetic flat noise at multiple sigma.
            // FGS wants the base layer clean, so the programmed sigma is
            // calibrated above the measured noise level to drive removal
            // toward complete.
            constexpr float FFT3D_SIGMA_CALIBRATION = 2.0f;
            m_fft3dParam->fft3d.sigma = clamp(sigma8 * FFT3D_SIGMA_CALIBRATION, 1.0f, 100.0f);
            if ((sts = m_fft3d->init(m_fft3dParam, m_pLog)) != RGY_ERR_NONE) {
                AddMessage(RGY_LOG_ERROR, _T("Failed to update FFT3D sigma for film-grain: %s.\n"), get_err_mes(sts));
                return sts;
            }
            m_fft3dSigma = sigma8;
        }
        RGYFrameInfo *fft3dOut[1] = { output };
        int fft3dOutNum = 0;
        sts = m_fft3d->filter(const_cast<RGYFrameInfo *>(source), fft3dOut, &fft3dOutNum, stream);
        if (sts != RGY_ERR_NONE) return sts;
        if (fft3dOutNum != 1 || fft3dOut[0] != output) {
            AddMessage(RGY_LOG_ERROR, _T("FFT3D denoiser did not produce the expected 1-in-1-out frame.\n"));
            return RGY_ERR_UNKNOWN;
        }
        // FFT3D supplies the global luma clean base; the local pass corrects
        // brightness-dependent grain strength and handles the semi-planar
        // chroma that FFT3D cannot process here.  Its luma correction is faded
        // out in directionally coherent blocks so it does not erase structured
        // texture which the Wiener filter preserved.
        sts = copyFrameAsync(&m_denoiseWork->frame, output, stream);
        if (sts != RGY_ERR_NONE) return sts;
        sts = denoise_frame(output, &m_denoiseWork->frame, &m_denoiseWork->frame, prm->filmGrain.analyzeChroma, true,
            1, bitDepth, denoiseSigma,
            adaptiveSigma ? static_cast<const float *>(m_sigmaMap->ptrDevice) : nullptr,
            static_cast<const FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice),
            m_blocksX, m_blocksY, stream);
        if (sts != RGY_ERR_NONE) return sts;
    } else if (prm->filmGrain.denoiser == FGS_DENOISE_MOTION) {
        // Temporal averaging deliberately leaves some grain in a causal
        // three-frame window.  Finish the base with one local edge-aware pass:
        // it operates on the motion-cleaned luma instead of the original, and
        // also handles semi-planar chroma which the motion child leaves raw.
        sts = copyFrameAsync(&m_denoiseWork->frame, output, stream);
        if (sts != RGY_ERR_NONE) return sts;
        sts = denoise_frame(output, &m_denoiseWork->frame, &m_denoiseWork->frame,
            prm->filmGrain.analyzeChroma, true,
            1, bitDepth, denoiseSigma,
            adaptiveSigma ? static_cast<const float *>(m_sigmaMap->ptrDevice) : nullptr,
            nullptr,
            m_blocksX, m_blocksY, stream);
        if (sts != RGY_ERR_NONE) return sts;
    } else {
        // Weak grain already needs little smoothing; preserving its remaining
        // random residual can spend many bits for negligible detail benefit.
        // Ramp protection with the observed 8-bit-equivalent noise level.
        const float autoDetailProtection = prm->filmGrain.residualRetain < 0.0f
            ? clamp((denoiseSigma / depthScale - 2.5f) / 3.5f, 0.0f, 1.0f) : 0.0f;
        sts = denoise_frame(output, &m_denoiseWork->frame, source, prm->filmGrain.analyzeChroma, true,
            prm->filmGrain.denoisePasses, bitDepth, denoiseSigma,
            adaptiveSigma ? static_cast<const float *>(m_sigmaMap->ptrDevice) : nullptr,
            // Auto retention is the opt-in source-fidelity mode. Protect
            // structured luma before fitting its removed residual, rather
            // than relying only on the later whole-frame residual blend.
            autoDetailProtection > 0.0f
                ? static_cast<const FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice) : nullptr,
            m_blocksX, m_blocksY, stream, autoDetailProtection, true);
        if (sts != RGY_ERR_NONE) return sts;
    }

    cudaerr = cudaMemsetAsync(m_modelStats->ptrDevice, 0, m_modelStats->nSize, stream);
    if (cudaerr != cudaSuccess) return err_to_rgy(cudaerr);
    sts = collect_model_stats(source, output, prm->filmGrain.analyzeChroma, m_blocksX, m_blocksY,
        bitDepth, static_cast<const uint8_t *>(m_blockMask->ptrDevice),
        static_cast<const FilmGrainBlockMetric *>(m_blockMetrics->ptrDevice),
        static_cast<FilmGrainGpuStats *>(m_modelStats->ptrDevice), stream);
    if (sts != RGY_ERR_NONE) return sts;
    if ((sts = m_modelStats->copyDtoHAsync(stream)) != RGY_ERR_NONE) return sts;
    cudaerr = cudaStreamSynchronize(stream);
    if (cudaerr != cudaSuccess) return err_to_rgy(cudaerr);

    bool sceneReset = false;
    bool motionSceneCut = false;
    if (sceneCutNearestDirection && sceneCutBlockThreshold > 0) {
        const auto counts = static_cast<const uint32_t *>(m_sceneCounts->ptrHost);
        motionSceneCut = counts[1] > sceneCutBlockThreshold;
    }
    bool spatialSceneCut = false;
    if (m_state->previousBlockMeans.size() == static_cast<size_t>(blockCount)) {
        double meanDelta8 = 0.0;
        int changedBlocks = 0;
        for (int i = 0; i < blockCount; ++i) {
            const float delta8 = std::abs(metrics[i].mean - m_state->previousBlockMeans[i]) / depthScale;
            meanDelta8 += delta8;
            changedBlocks += delta8 >= FGS_SCENE_BLOCK_DELTA_8BIT;
        }
        meanDelta8 /= std::max(1, blockCount);
        spatialSceneCut = meanDelta8 >= FGS_SCENE_MEAN_DELTA_8BIT
            && changedBlocks >= static_cast<int>(std::ceil(blockCount * FGS_SCENE_CHANGED_BLOCK_FRACTION));
    }
    if (!m_state->history.empty()) {
        const float ratio = measuredNoise / std::max(0.01f, m_state->stableNoise);
        if (motionSceneCut || spatialSceneCut || ratio < 0.55f || ratio > 1.80f
            || source->timestamp <= m_state->lastTimestamp) {
            m_state->clear();
            sceneReset = true;
            // dark-area=2: source evidence from the previous shot says nothing
            // about this one. Without this, a clean range of the old shot holds
            // grain off for the first ~40 frames of the new shot. The new
            // shot's own evidence attacks again on its first frame.
            if (prm->filmGrain.darkAreaRule && prm->filmGrain.darkAreaCeiling >= 255
                && (motionSceneCut || spatialSceneCut)) {
                // Luma only: chroma caps and the chroma gate stay as dark-area=1.
                m_state->sourceCaps.resetPlane(0);
                m_state->cleanCaps.resetPlane(0);
                m_state->lumaCeiling.reset();
            }
        }
    }
    m_state->previousBlockMeans.resize(blockCount);
    for (int i = 0; i < blockCount; ++i) {
        m_state->previousBlockMeans[i] = metrics[i].mean;
    }
    FilmGrainHostStats current = {};
    std::memcpy(&current.gpu, m_modelStats->ptrHost, sizeof(current.gpu));
    current.measuredNoise = measuredNoise;
    current.grainCorrelation = measuredGrainCorrelation;
    double detailRiskSum = 0.0;
    for (int i = 0; i < blockCount; ++i) {
        detailRiskSum += clamp(
            (metrics[i].coherence - FGS_DETAIL_COHERENCE_LOW)
                / (FGS_DETAIL_COHERENCE_HIGH - FGS_DETAIL_COHERENCE_LOW),
            0.0f, 1.0f);
    }
    current.detailRisk = static_cast<float>(detailRiskSum / std::max(1, blockCount));
    m_state->history.push_back(current);
    while (static_cast<int>(m_state->history.size()) > prm->filmGrain.modelWindow) m_state->history.pop_front();
    m_state->stableNoise = 0.0f;
    diagnostics.detailRisk = 0.0f;
    diagnostics.grainCorrelation = 0.0f;
    for (const auto& frame : m_state->history) {
        m_state->stableNoise += frame.measuredNoise;
        diagnostics.detailRisk += frame.detailRisk;
        diagnostics.grainCorrelation += frame.grainCorrelation;
    }
    m_state->stableNoise /= m_state->history.size();
    diagnostics.detailRisk /= m_state->history.size();
    diagnostics.grainCorrelation /= m_state->history.size();
    if (prm->filmGrain.residualRetain < 0.0f) {
        const float target = std::min(prm->filmGrain.autoRetainMax,
            auto_retain_from_detail_risk(diagnostics.detailRisk));
        // The rolling model window removes frame noise; an additional two-step
        // deadband prevents a single quantization boundary from changing the
        // base/synthesis split on adjacent frames.  A fresh scene adopts its
        // target immediately.
        if (m_state->history.size() == 1
            || std::abs(target - m_state->autoRetain) >= FGS_AUTO_RETAIN_STEP * 2.0f - 1e-6f) {
            m_state->autoRetain = target;
        }
        diagnostics.residualRetain = m_state->autoRetain;
    } else {
        diagnostics.residualRetain = prm->filmGrain.residualRetain;
    }
    m_state->lastTimestamp = source->timestamp;
    diagnostics.modelFrames = static_cast<int>(m_state->history.size());
    diagnostics.sceneReset = sceneReset;

    FilmGrainGpuStats combined = {};
    for (const auto& frame : m_state->history) {
        for (int plane = 0; plane < 3; ++plane) add_plane_stats(combined.plane[plane], frame.gpu.plane[plane]);
    }
    // Strength observations describe intensity intervals in every mode.
    // Endpoint placement shifts dark/bright estimates and must not depend on
    // optional source retention. Recovery fits already use interval centres.
    bool modelValid = diagnostics.modelFrames >= prm->filmGrain.minModelFrames
        && build_film_grain_params(combined, bitDepth, prm->filmGrain.analyzeChroma,
            prm->filmGrain.clipToRestrictedRange, params, diagnostics, true);
    const bool freshFitValid = modelValid;
    if (diagnostics.rejectedModel) {
        // A rejected feedback model must not borrow an unrelated previous
        // scene's grain through the normal transient-fit fallback. Preserve
        // this source frame; the independent recovery gate below requires
        // sustained usable evidence before synthesis can resume.
        m_state->lastParamsValid = false;
        m_state->pendingParamsValid = false;
        m_state->pendingStreak = 0;
        m_state->heldStreak = 0;
    }
    if (modelValid) {
        const double modelTolerance = prm->filmGrain.denoiser == FGS_DENOISE_MOTION ? 0.10 : 0.05;
        if (!m_state->lastParamsValid) {
            m_state->lastParams = params;
            m_state->lastTemplateGain = diagnostics.templateGain;
            m_state->lastParamsValid = true;
            m_state->pendingParamsValid = false;
            m_state->modelWindowSettled = diagnostics.modelFrames >= prm->filmGrain.modelWindow;
            m_state->pendingStreak = 0;
            m_state->framesSinceModelUpdate = 0;
        } else if (!m_state->modelWindowSettled
            && diagnostics.modelFrames >= prm->filmGrain.modelWindow) {
            // The first model is intentionally available after one frame so
            // synthesis never starts late, but it is a noisy estimate.  Once
            // the rolling window fills, adopt that statistically stronger fit
            // immediately instead of pinning the one-frame model for the
            // normal 24-frame anti-twinkle cadence.
            m_state->modelWindowSettled = true;
            m_state->pendingParamsValid = false;
            m_state->pendingStreak = 0;
            if (film_grain_params_close(
                params, m_state->lastParams, modelTolerance, modelTolerance)) {
                params = m_state->lastParams;
                diagnostics.templateGain = m_state->lastTemplateGain;
                diagnostics.modelHeld = true;
                m_state->advanceModelAge();
            } else {
                m_state->lastParams = params;
                m_state->lastTemplateGain = diagnostics.templateGain;
                m_state->framesSinceModelUpdate = 0;
            }
        } else if (film_grain_params_close(
            params, m_state->lastParams, modelTolerance, modelTolerance)) {
            // Hold the previously signalled model while the fresh fit only
            // jitters around it; requantizing every frame makes the grain
            // character twinkle.  NVENC still varies the grain seed per frame.
            params = m_state->lastParams;
            diagnostics.templateGain = m_state->lastTemplateGain;
            diagnostics.modelHeld = true;
            m_state->pendingParamsValid = false;
            m_state->pendingStreak = 0;
            m_state->advanceModelAge();
        } else {
            // A genuinely different fit must remain coherent for several
            // frames and respect a minimum update cadence.  This prevents a
            // noisy rolling fit from generating dozens of table intervals per
            // scene, while resetTemporalState()/scene cuts still accept the
            // first new model immediately.
            constexpr double candidateTolerance = 0.10;
            if (m_state->pendingParamsValid && film_grain_params_close(
                params, m_state->pendingParams, candidateTolerance, candidateTolerance)) {
                m_state->pendingParams = params;
                m_state->pendingTemplateGain = diagnostics.templateGain;
                ++m_state->pendingStreak;
            } else {
                m_state->pendingParams = params;
                m_state->pendingTemplateGain = diagnostics.templateGain;
                m_state->pendingParamsValid = true;
                m_state->pendingStreak = 1;
            }
            if (m_state->pendingStreak >= FGS_MODEL_CANDIDATE_FRAMES
                && m_state->framesSinceModelUpdate >= FGS_MODEL_MIN_UPDATE_FRAMES) {
                params = m_state->pendingParams;
                diagnostics.templateGain = m_state->pendingTemplateGain;
                m_state->lastParams = params;
                m_state->lastTemplateGain = diagnostics.templateGain;
                m_state->pendingParamsValid = false;
                m_state->pendingStreak = 0;
                m_state->framesSinceModelUpdate = 0;
            } else {
                params = m_state->lastParams;
                diagnostics.templateGain = m_state->lastTemplateGain;
                diagnostics.modelHeld = true;
                m_state->advanceModelAge();
            }
        }
        m_state->heldStreak = 0;
    } else if (m_state->lastParamsValid && m_state->heldStreak < prm->filmGrain.modelWindow) {
        // A transiently unsolvable frame keeps the last model rather than
        // dropping grain for a single frame; bounded so a persistent failure
        // cannot pin a stale model.
        params = m_state->lastParams;
        diagnostics.templateGain = m_state->lastTemplateGain;
        diagnostics.modelHeld = true;
        modelValid = true;
        m_state->pendingParamsValid = false;
        m_state->pendingStreak = 0;
        m_state->advanceModelAge();
        ++m_state->heldStreak;
    } else {
        std::memset(&params, 0, sizeof(params));
        sts = copyFrameAsync(output, source, stream);
        if (sts != RGY_ERR_NONE) return sts;
    }
    if (modelValid) {
        // Amplitude support is mandatory even when residual retention is off.
        // This uses existing statistics and does not add a GPU analysis pass.
        // Evaluate the model actually selected by temporal hysteresis against
        // this frame's removed residual. A safe but badly fitting held model
        // must not turn a source-amplitude change into synthetic replacement.
        auto fidelity = film_grain_strength_fidelity(current.gpu, params, bitDepth, diagnostics.templateGain);
        if (fidelity.needsSource() && prm->filmGrain.minModelFrames == 1) {
            // A stale rolling/held estimate is not proof that this frame
            // cannot be synthesized. Try the already-collected current
            // evidence before paying for a whole source frame. This reuses
            // the full feedback/syntax guards and a stricter amplitude fit;
            // no extra GPU pass or weakened source-fallback threshold.
            NV_ENC_FILM_GRAIN_PARAMS_AV1 fresh = {};
            NVEncFilmGrainDiagnostics freshDiagnostics;
            if (build_fidelity_recovery_model(current.gpu, bitDepth, prm->filmGrain.analyzeChroma,
                    prm->filmGrain.clipToRestrictedRange, fresh, freshDiagnostics)) {
                params = fresh;
                diagnostics.templateGain = freshDiagnostics.templateGain;
                diagnostics.noiseStdDev = freshDiagnostics.noiseStdDev;
                diagnostics.observations = freshDiagnostics.observations;
                diagnostics.modelHeld = false;
                diagnostics.freshModel = true;
                m_state->lastParams = params;
                m_state->lastTemplateGain = diagnostics.templateGain;
                m_state->lastParamsValid = true;
                m_state->pendingParamsValid = false;
                m_state->pendingStreak = 0;
                m_state->heldStreak = 0;
                m_state->framesSinceModelUpdate = 0;
                fidelity = film_grain_strength_fidelity(current.gpu, params, bitDepth, diagnostics.templateGain);
            }
        }
        for (int plane = 0; plane < 3; ++plane) {
            diagnostics.strengthFitError[plane] = static_cast<float>(fidelity.relativeRmsError[plane]);
        }
        if (fidelity.needsSource()) {
            m_state->sourceFallbackActive = true;
            m_state->fidelityRecoveryFrames = 0;
        }
        if (m_state->sourceFallbackActive) {
            // Re-entry needs a settled, consistently closer fit. A single
            // threshold otherwise alternates encoded source and synthesis
            // during a strength transition, making the grain pump.
            if (diagnostics.modelFrames >= prm->filmGrain.modelWindow
                && !fidelity.needsSource(0.10, 0.25)) {
                ++m_state->fidelityRecoveryFrames;
            } else {
                m_state->fidelityRecoveryFrames = 0;
            }
            if (m_state->fidelityRecoveryFrames >= 3) {
                m_state->sourceFallbackActive = false;
                m_state->fidelityRecoveryFrames = 0;
            }
        }
        if (m_state->sourceFallbackActive) {
            diagnostics.sourceFidelityFallback = true;
            diagnostics.modelHeld = false;
            modelValid = false;
            m_state->lastParamsValid = false;
            m_state->pendingParamsValid = false;
            m_state->pendingStreak = 0;
            m_state->heldStreak = 0;
            std::memset(&params, 0, sizeof(params));
            if ((sts = copyFrameAsync(output, source, stream)) != RGY_ERR_NONE) return sts;
        }
    } else {
        m_state->fidelityRecoveryFrames = 0;
    }
    FilmGrainQuietSourceGuard quietSource;
    FilmGrainSourceVarianceGuard sourceVariance;
    NV_ENC_FILM_GRAIN_PARAMS_AV1 unlimitedParams = params;
    m_state->sourceCaps.advance(modelValid && (freshFitValid || diagnostics.freshModel));
    m_state->cleanCaps.advance(modelValid && (freshFitValid || diagnostics.freshModel));
    m_state->lumaGate.advance(modelValid && (freshFitValid || diagnostics.freshModel));
    const bool splitCaps = prm->filmGrain.darkAreaRule && prm->filmGrain.darkAreaCeiling >= 255;
    if (splitCaps) {
        m_state->blendSourceCaps.advance(modelValid && (freshFitValid || diagnostics.freshModel));
        m_state->blendCleanCaps.advance(modelValid && (freshFitValid || diagnostics.freshModel));
    }
    // dark-area=3: luma evidence goes to absolute ceilings; sourceCaps and
    // cleanCaps then hold chroma only. The blend caps are untouched.
    const bool absLuma = prm->filmGrain.darkAreaRule && prm->filmGrain.darkAreaCeiling >= 256;
    std::array<double, 256> modeledLuma = {};
    if (modelValid && params.applyGrain) {
        float predicted[3][FGS_STRENGTH_LUT_SIZE];
        const uint8_t *values[3] = { params.pointYValue, params.pointCbValue, params.pointCrValue };
        const uint32_t counts[3] = { params.numYPoints, params.numCbPoints, params.numCrPoints };
        for (int plane = 0; plane < 3; ++plane) {
            build_strength_lut(params, bitDepth, predicted[plane], plane, diagnostics.templateGain[plane]);
        }
        for (int x = 0; x < 256; ++x) modeledLuma[x] = predicted[0][x] / depthScale;
        if (absLuma) {
            m_state->lumaCeiling.advance(freshFitValid || diagnostics.freshModel, [&](int x) { return modeledLuma[x]; });
        }
        // dark-area=3: clean-class luma evidence per code, as an area-weighted
        // histogram of region sigma (bins of 0.01, 8-bit scale; bin 0 = constant).
        constexpr int cleanBins = 52;
        std::vector<double> cleanHistogram(absLuma ? 256 * cleanBins : 0, 0.0);
        // A brightness model fitted to textured areas must not extrapolate
        // strong grain onto a thin smooth highlight or cleaner source detail.
        // Bound only gross conflicts and retain the removed source residual
        // through the existing curve/temporal/source-blend path below.
        for (int i = 0; i < blockCount; ++i) {
            const int blockWidth = std::min(FGS_BLOCK_SIZE, luma.width - (i % m_blocksX) * FGS_BLOCK_SIZE);
            const int blockHeight = std::min(FGS_BLOCK_SIZE, luma.height - (i / m_blocksX) * FGS_BLOCK_SIZE);
            for (int region = 0; region < 16; ++region) {
                const auto& evidence = metrics[i].sourceVarianceRegions[region];
                const double mean = evidence.mean / depthScale;
                const double sigma = evidence.sigma / depthScale;
                const int first = clamp(static_cast<int>(std::floor(evidence.minCode / depthScale)) - 4, 0, 255);
                const int last = clamp(static_cast<int>(std::ceil(evidence.maxCode / depthScale)) + 4, 0, 255);
                const double modeled = film_grain_range_peak(predicted[0], values[0], counts[0], first, last) / depthScale;
                const double gain = sourceVariance.observe(mean, sigma, modeled,
                    std::min(8, blockWidth - (region % 4) * 8),
                    std::min(8, blockHeight - (region / 4) * 8));
                if (gain < 1.0) {
                    if (absLuma) m_state->lumaCeiling.preserveRange(first, last, gain * modeled);
                    else m_state->sourceCaps.preserveRange(0, first, last, gain);
                    if (splitCaps) m_state->blendSourceCaps.preserveRange(0, first, last, gain);
                    m_state->lumaGate.preserveRange(0, first, last, gain);
                }
            }
        }
        // Source-supported restart and mixed artwork are mandatory guards.
        // Persistent chroma-only retention is part of the opt-in fidelity
        // mode: on genuine grain it can change NVENC's luma bit allocation.
        // Process all luma evidence first so a later block protects chroma
        // throughout the same frame, regardless of raster traversal order.
        const bool fullChromaProtection = prm->filmGrain.residualRetain < 0.0f
            || m_state->synthesisRecovery.gain() < 1.0;
        // dark-area: per-frame pixel area per 8-bit luma code, split into clean
        // (constant or quiet) and grainy 16x16 regions. Built before any guard
        // runs so the decision cannot depend on raster order. A region's area
        // is spread evenly over its code span so every pixel counts once.
        // dark-area=2 lifts the ceiling to every luma code: a few constant or
        // quiet regions must not switch grain off for a brightness range that
        // is mostly grainy picture (bare 10-bit contours on smooth walls).
        const int darkCeiling = prm->filmGrain.darkAreaCeiling;
        std::array<double, 256> darkCleanArea = {}, darkGrainyArea = {};
        std::array<double, 256> blendCleanArea = {}, blendGrainyArea = {}; // dark-area=1 vote, for the source blend under dark-area=2
        if (prm->filmGrain.darkAreaRule) {
            for (int i = 0; i < blockCount; ++i) {
                const int blockWidth = std::min(FGS_BLOCK_SIZE, luma.width - (i % m_blocksX) * FGS_BLOCK_SIZE);
                const int blockHeight = std::min(FGS_BLOCK_SIZE, luma.height - (i / m_blocksX) * FGS_BLOCK_SIZE);
                for (int region = 0; region < 4; ++region) {
                    const auto& evidence = metrics[i].sourceRegions[region];
                    const int width = std::min(FGS_QUIET_SIZE, blockWidth - (region % 2) * FGS_QUIET_SIZE);
                    const int height = std::min(FGS_QUIET_SIZE, blockHeight - (region / 2) * FGS_QUIET_SIZE);
                    if (width <= 0 || height <= 0) continue;
                    const int lo = clamp(static_cast<int>(std::floor(evidence.minCode / depthScale)), 0, 255);
                    const int hi = clamp(static_cast<int>(std::ceil(evidence.maxCode / depthScale)), lo, 255);
                    // r2: a smooth gradient has raw 16x16 sigma above 0.3 from its
                    // slope; production protects it through the 32x32 detrended
                    // check (sigma limit 0.5), so it counts as clean here too.
                    // dark-area=2 votes with 0.4: a clean 8-bit ramp detrends to about
                    // 0.29, while fine grain of 0.4-0.5 on a smooth wall is real.
                    const double parentLimit = darkCeiling >= 255 ? 0.4 : 0.5;
                    const bool parentClean = blockWidth >= 8 && blockHeight >= 8 && metrics[i].sigma / depthScale <= parentLimit;
                    const bool clean = evidence.minCode == evidence.maxCode || evidence.sigma / depthScale <= 0.3 || parentClean;
                    if (splitCaps) {
                        const bool blendClean = clean || (blockWidth >= 8 && blockHeight >= 8 && metrics[i].sigma / depthScale <= 0.5);
                        auto& blendArea = blendClean ? blendCleanArea : blendGrainyArea;
                        const double blendShare = static_cast<double>(width) * height / (hi - lo + 1);
                        for (int code = lo; code <= hi; ++code) blendArea[code] += blendShare;
                    }
                    // dark-area=2: detail is not grain. A region far above the
                    // modelled grain level (edges, drawn texture) says nothing
                    // about whether its brightness carries grain, so it abstains;
                    // otherwise cartoon artwork outvotes its own flat areas and
                    // loses base detail to the denoiser (Regular Show, 2026-12-06).
                    if (!clean && darkCeiling >= 255) {
                        const double modeled = film_grain_range_peak(predicted[0], values[0], counts[0], lo, hi) / depthScale;
                        if (evidence.sigma / depthScale > 2.0 * modeled + 0.5) continue;
                    }
                    auto& area = clean ? darkCleanArea : darkGrainyArea;
                    const double share = static_cast<double>(width) * height / (hi - lo + 1);
                    for (int code = lo; code <= hi; ++code) area[code] += share;
                }
            }
        }
        // True when grainy picture outweighs clean areas over the dark range
        // [first, last], so the clean-source caps are skipped for luma.
        auto darkGrainyDominates = [&](const int plane, const int first, const int last) {
            if (!prm->filmGrain.darkAreaRule || plane != 0 || last > darkCeiling) return false;
            double clean = 0.0, grainy = 0.0;
            for (int code = first; code <= last; ++code) {
                clean += darkCleanArea[code];
                grainy += darkGrainyArea[code];
            }
            return grainy > clean;
        };
        auto blendGrainyDominates = [&](const int plane, const int first, const int last) {
            if (plane != 0 || last > 40) return false;
            double clean = 0.0, grainy = 0.0;
            for (int code = first; code <= last; ++code) {
                clean += blendCleanArea[code];
                grainy += blendGrainyArea[code];
            }
            return grainy > clean;
        };
        for (int plane = 0; plane < (prm->filmGrain.analyzeChroma ? 3 : 1); ++plane) {
            auto protectSource = [&](const auto& evidence, const int blockWidth, const int blockHeight, const double sigmaLimit) {
                if (blockWidth < 8 || blockHeight < 8) return;
                // Include actual source levels, not just a block mean. Chroma may
                // be uniform while the luma indexing its grain spans many levels.
                // Grain indexes reconstructed levels. Reserve a small code
                // margin for ordinary lossy prediction/quantization around
                // quiet source values, including small patch boundaries.
                // This is bounded headroom, not a bound on arbitrary QP loss.
                constexpr int reconstructedCodeMargin = 4;
                const int first = clamp(static_cast<int>(std::floor(evidence.minCode / depthScale)) - reconstructedCodeMargin, 0, 255);
                const int last = clamp(static_cast<int>(std::ceil(evidence.maxCode / depthScale)) + reconstructedCodeMargin, 0, 255);
                // The existing kernels already measure partial edge blocks.
                // Require 8x8 observations in the plane actually being checked.
                if (plane && (blockWidth < 16 || blockHeight < 16)) return;
                const double mean = (plane ? evidence.chromaMean[plane - 1] : evidence.mean) / depthScale;
                const double sigma = (plane ? evidence.chromaSigma[plane - 1] : evidence.sigma) / depthScale;
                double modeled = std::max(predicted[plane][first], predicted[plane][last]) / depthScale;
                for (uint32_t j = 0; j < counts[plane]; ++j) {
                    if (values[plane][j] >= first && values[plane][j] <= last) {
                        modeled = std::max(modeled, static_cast<double>(predicted[plane][values[plane][j]]) / depthScale);
                    }
                }
                // Exactly constant luma carries no grain at any level, including
                // black/white bars, fades and clipped highlights, and zero
                // evidence is not a small-excess allowance. Integer moments keep
                // these comparisons exact. Hold this separately: it must not open
                // the merely-quiet chroma policy below.
                // Constant chroma keeps the active luma mean required below: near
                // black/white its luma-indexed curve also carries grainy shadow or
                // highlight chroma (bars, codec-flattened dark chroma), and AV1
                // cannot serve both.
                const double sourceLumaMean = evidence.mean / depthScale;
                const bool activeLuma = sourceLumaMean > 20.0 && sourceLumaMean < 232.0;
                const bool constantSource = plane ? sigma == 0.0 && activeLuma : evidence.minCode == evidence.maxCode;
                const bool darkGrainy = darkGrainyDominates(plane, first, last);
                const bool blendGrainy = splitCaps && blendGrainyDominates(plane, first, last);
                const bool ceilingPlane = absLuma && plane == 0;
                if (ceilingPlane && !darkGrainy && (constantSource || sigma <= sigmaLimit)) {
                    // One codec-flattened region among thousands of faintly
                    // noisy ones must not zero their whole brightness range
                    // (The Odyssey, 9,838 s). Every clean-class region votes
                    // with its own sigma, black levels included.
                    const int bin = constantSource ? 0 : std::min(cleanBins - 1, static_cast<int>(sigma * 100.0));
                    const double share = static_cast<double>(blockWidth) * blockHeight / (last - first + 1);
                    for (int code = first; code <= last; ++code) cleanHistogram[code * cleanBins + bin] += share;
                }
                if (constantSource && modeled > 0.0 && !darkGrainy && !ceilingPlane) {
                    m_state->cleanCaps.preserveRange(plane, first, last, 0.0);
                }
                if (splitCaps && constantSource && modeled > 0.0 && !blendGrainy) {
                    m_state->blendCleanCaps.preserveRange(plane, first, last, 0.0);
                }
                // Merely quiet neutral chroma in clipped black/white regions is
                // not evidence about the active image's colour noise at
                // neighboring levels.
                if (evidence.maxCode / depthScale <= 20.0f
                    || evidence.minCode / depthScale >= 232.0f) return;
                if (sigma > sigmaLimit || mean <= 20.0 || mean >= 232.0) return;
                // An exactly constant colour block is direct evidence, even
                // over textured luma (for example, monochrome title lettering).
                // Require an active luma mean so quantized black bars do not
                // constrain neighbouring picture levels. Less certain, merely
                // quiet chroma retains the recovery/auto policy above.
                const bool constantSourceChroma = plane && sigma == 0.0 && activeLuma;
                if (plane && !constantSourceChroma && !fullChromaProtection
                    && !(prm->filmGrain.darkAreaRule ? m_state->lumaGate.hasProtection(0)
                                                      : m_state->sourceCaps.hasProtection(0))) return;
                quietSource.observe(plane, mean, sigma, modeled);
                if (modeled - sigma > 0.25) {
                    // Retain source-supported variance; a quiet but nonzero
                    // source is not a reason to force its whole range to zero.
                    if (!darkGrainy && !ceilingPlane) m_state->sourceCaps.preserveRange(plane, first, last, sigma / modeled);
                    if (splitCaps && !blendGrainy) m_state->blendSourceCaps.preserveRange(plane, first, last, sigma / modeled);
                    if (!plane) m_state->lumaGate.preserveRange(0, first, last, sigma / modeled);
                }
            };
            for (int i = 0; i < blockCount; ++i) {
                const int blockWidth = std::min(FGS_BLOCK_SIZE, luma.width - (i % m_blocksX) * FGS_BLOCK_SIZE);
                const int blockHeight = std::min(FGS_BLOCK_SIZE, luma.height - (i / m_blocksX) * FGS_BLOCK_SIZE);
                // Keep the existing detrended coarse evidence for gradients,
                // and add raw finer evidence for small quiet source regions.
                protectSource(metrics[i], blockWidth, blockHeight, 0.5);
                // Smaller regions need stronger quiet-source evidence: one
                // low-variance sample from genuine fine grain must not impose
                // a persistent brightness cap across the rest of the frame.
                for (int region = 0; region < 4; ++region) {
                    protectSource(metrics[i].sourceRegions[region],
                        std::min(FGS_QUIET_SIZE, blockWidth - (region % 2) * FGS_QUIET_SIZE),
                        std::min(FGS_QUIET_SIZE, blockHeight - (region / 2) * FGS_QUIET_SIZE), 0.3);
                }
            }
            if (absLuma && plane == 0) {
                // Ceiling = the 25th area percentile of the clean class at this
                // code. A quarter of exactly constant area (bars, flat artwork)
                // still gives zero; the 0.25 excess allowance is production's.
                for (int code = 0; code < 256; ++code) {
                    const double *bins = cleanHistogram.data() + code * cleanBins;
                    double total = 0.0;
                    for (int b = 0; b < cleanBins; ++b) total += bins[b];
                    if (total <= 0.0) continue;
                    double below = 0.0;
                    int b = 0;
                    for (; b < cleanBins - 1; ++b) {
                        below += bins[b];
                        if (below >= 0.25 * total) break;
                    }
                    const double supported = b / 100.0;
                    if (b == 0 ? modeledLuma[code] > 0.0 : modeledLuma[code] - supported > 0.25) {
                        m_state->lumaCeiling.preserveRange(code, code, supported);
                    }
                }
            }
        }
    }
    bool sourceCurveLimited = false;
    // The curve under sourceCaps alone keeps driving the source blend away
    // from clean-source levels, so the extra knots a clean notch takes from
    // the AV1 point budget do not blend source grain in everywhere.
    NV_ENC_FILM_GRAIN_PARAMS_AV1 sourceParams = params;
    // dark-area=2: the curve under the dark-area=1 caps; only the source blend reads it.
    NV_ENC_FILM_GRAIN_PARAMS_AV1 blendParams = params;
    bool blendCurveLimited = false;
    const bool splitBlend = prm->filmGrain.darkAreaRule && prm->filmGrain.darkAreaCeiling >= 255;
    const auto& blendSourceCaps = splitBlend ? m_state->blendSourceCaps : m_state->sourceCaps;
    const auto& blendCleanCaps = splitBlend ? m_state->blendCleanCaps : m_state->cleanCaps;
    if (modelValid && params.applyGrain && splitBlend) {
        auto caps = blendSourceCaps;
        caps.limitTo(blendCleanCaps);
        blendParams.numYPoints = caps.refitCurve(0, blendParams.pointYValue, blendParams.pointYScaling,
            blendParams.numYPoints, 14, blendCurveLimited);
        blendParams.numCbPoints = caps.refitCurve(1, blendParams.pointCbValue, blendParams.pointCbScaling,
            blendParams.numCbPoints, 10, blendCurveLimited);
        blendParams.numCrPoints = caps.refitCurve(2, blendParams.pointCrValue, blendParams.pointCrScaling,
            blendParams.numCrPoints, 10, blendCurveLimited);
    }
    if (modelValid && params.applyGrain) {
        bool sourceOnlyLimited = false;
        sourceParams.numYPoints = blendSourceCaps.refitCurve(0, sourceParams.pointYValue, sourceParams.pointYScaling,
            sourceParams.numYPoints, 14, sourceOnlyLimited);
        sourceParams.numCbPoints = blendSourceCaps.refitCurve(1, sourceParams.pointCbValue, sourceParams.pointCbScaling,
            sourceParams.numCbPoints, 10, sourceOnlyLimited);
        sourceParams.numCrPoints = blendSourceCaps.refitCurve(2, sourceParams.pointCrValue, sourceParams.pointCrScaling,
            sourceParams.numCrPoints, 10, sourceOnlyLimited);
        auto caps = m_state->sourceCaps;
        caps.limitTo(m_state->cleanCaps);
        if (absLuma) {
            for (int x = 0; x < 256; ++x) caps.setGain(0, x, m_state->lumaCeiling.gain(x, modeledLuma[x]));
        }
        params.numYPoints = caps.refitCurve(0, params.pointYValue, params.pointYScaling,
            params.numYPoints, 14, sourceCurveLimited);
        params.numCbPoints = caps.refitCurve(1, params.pointCbValue, params.pointCbScaling,
            params.numCbPoints, 10, sourceCurveLimited);
        params.numCrPoints = caps.refitCurve(2, params.pointCrValue, params.pointCrScaling,
            params.numCrPoints, 10, sourceCurveLimited);
    }
    bool nonzeroCurve = false;
    for (uint32_t i = 0; i < params.numYPoints; ++i) nonzeroCurve |= params.pointYScaling[i] != 0;
    for (uint32_t i = 0; i < params.numCbPoints; ++i) nonzeroCurve |= params.pointCbScaling[i] != 0;
    for (uint32_t i = 0; i < params.numCrPoints; ++i) nonzeroCurve |= params.pointCrScaling[i] != 0;
    const bool quietSourceFallback = quietSource.invalid || sourceVariance.invalid || (sourceCurveLimited && !nonzeroCurve);
    if (quietSourceFallback) {
        diagnostics.sourceFidelityFallback = true;
        diagnostics.modelHeld = false;
        modelValid = false;
        // The temporal model cache still owns the original, unscaled fit.
        // Never publish the limited curve as fresh statistical evidence.
        std::memset(&params, 0, sizeof(params));
        if ((sts = copyFrameAsync(output, source, stream)) != RGY_ERR_NONE) return sts;
    }
    const bool recoveryAllowed = m_state->synthesisRecovery.allow(modelValid,
        freshFitValid || diagnostics.freshModel, diagnostics.modelFrames >= prm->filmGrain.modelWindow);
    const bool recoveryHeld = modelValid && !recoveryAllowed;
    if (recoveryHeld) {
        // A history reset must not turn a one/two-frame acceptable fit into
        // an isolated synthetic overlay. All planes keep the original source;
        // no unsafe fit or stale model is emitted to bridge the gap.
        modelValid = false;
        diagnostics.modelHeld = false;
        std::memset(&params, 0, sizeof(params));
        if ((sts = copyFrameAsync(output, source, stream)) != RGY_ERR_NONE) return sts;
    }
    diagnostics.reliable = modelValid;
    const bool retainLp = prm->filmGrain.retainLowpassSigma > 0.0f && diagnostics.residualRetain > 0.0f;
    // With retain-lp the retained residual counts as detail, not grain, so the
    // recovery and source-limited blends treat it as zero retained fraction.
    const double blendRetained = retainLp ? 0.0 : static_cast<double>(diagnostics.residualRetain);
    if (modelValid && params.applyGrain && diagnostics.residualRetain > 0.0f) {
        // Residual retention: keep retain * (source - clean) in the base luma
        // and shrink the signalled synthesis so total variance is preserved.
        // The scaling is applied to a local copy each frame; the hysteresis
        // state keeps comparing unscaled fits.  Applied before the table
        // recording and the level-compensation LUT so both describe what the
        // decoder actually synthesizes on top of the blended base.
        const float retain = diagnostics.residualRetain;
        // retain-lp: the lowpassed residual is structure, not grain, so synthesis
        // keeps its full strength (the fine grain it replaces is still synthesized).
        const float synthScale = retainLp ? 1.0f : std::sqrt(std::max(0.0f, 1.0f - retain * retain));
        for (uint32_t i = 0; i < params.numYPoints; ++i) {
            params.pointYScaling[i] = static_cast<uint8_t>(clamp(
                static_cast<int>(std::lround(params.pointYScaling[i] * synthScale)), 0, 255));
        }
        const auto lumaOut = getPlane(output, RGY_PLANE_Y);
        const auto lumaSrc = getPlane(source, RGY_PLANE_Y);
        float *const lpScratch = retainLp ? static_cast<float *>(m_retainLpScratch->ptr) : nullptr;
        const float lpSigma = prm->filmGrain.retainLowpassSigma;
        switch (output->csp) {
        case RGY_CSP_NV12:
        case RGY_CSP_YV12:
            sts = retainLp ? launch_residual_retain_lp<uint8_t, 0>(lumaOut, lumaSrc, lpScratch, bitDepth, retain, lpSigma, stream)
                           : launch_residual_retain<uint8_t, 0>(lumaOut, lumaSrc, bitDepth, retain, stream);
            break;
        case RGY_CSP_YV12_10:
            sts = retainLp ? launch_residual_retain_lp<uint16_t, 0>(lumaOut, lumaSrc, lpScratch, bitDepth, retain, lpSigma, stream)
                           : launch_residual_retain<uint16_t, 0>(lumaOut, lumaSrc, bitDepth, retain, stream);
            break;
        case RGY_CSP_P010:
            sts = retainLp ? launch_residual_retain_lp<uint16_t, 6>(lumaOut, lumaSrc, lpScratch, bitDepth, retain, lpSigma, stream)
                           : launch_residual_retain<uint16_t, 6>(lumaOut, lumaSrc, bitDepth, retain, stream);
            break;
        default:
            sts = RGY_ERR_UNSUPPORTED;
            break;
        }
        if (sts != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to apply film-grain residual retention: %s.\n"), get_err_mes(sts));
            return sts;
        }
    }
    const double recoveryGain = m_state->synthesisRecovery.gain();
    if (modelValid && params.applyGrain && recoveryGain < 1.0) {
        // Matching source blending avoids a denoised dip while synthesis is
        // introduced. Model-history decisions keep their unscaled parameters.
        for (uint32_t i = 0; i < params.numYPoints; ++i) {
            params.pointYScaling[i] = static_cast<uint8_t>(std::lround(params.pointYScaling[i] * recoveryGain));
        }
        for (uint32_t i = 0; i < params.numCbPoints; ++i) {
            params.pointCbScaling[i] = static_cast<uint8_t>(std::lround(params.pointCbScaling[i] * recoveryGain));
        }
        for (uint32_t i = 0; i < params.numCrPoints; ++i) {
            params.pointCrScaling[i] = static_cast<uint8_t>(std::lround(params.pointCrScaling[i] * recoveryGain));
        }
        switch (output->csp) {
        case RGY_CSP_NV12:
        case RGY_CSP_YV12:
            sts = launch_recovery_blend<uint8_t, 0>(output, source, bitDepth, recoveryGain, blendRetained, stream);
            break;
        case RGY_CSP_YV12_10:
            sts = launch_recovery_blend<uint16_t, 0>(output, source, bitDepth, recoveryGain, blendRetained, stream);
            break;
        case RGY_CSP_P010:
            sts = launch_recovery_blend<uint16_t, 6>(output, source, bitDepth, recoveryGain, blendRetained, stream);
            break;
        default:
            sts = RGY_ERR_UNSUPPORTED;
            break;
        }
        if (sts != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to blend film-grain recovery: %s.\n"), get_err_mes(sts));
            return sts;
        }
    }
    if (modelValid && params.applyGrain && (splitBlend ? blendCurveLimited : sourceCurveLimited)) {
        // Reproduce the same integer scaling on the original curve, then use
        // the actual signalled ratio. Couple it to any earlier scalar source
        // retention/recovery; reducing synthesis alone would blur the picture.
        auto scaleLikeOutput = [&](NV_ENC_FILM_GRAIN_PARAMS_AV1& curve) {
            if (diagnostics.residualRetain > 0.0f && !retainLp) {
                const float retain = diagnostics.residualRetain;
                const float synthScale = std::sqrt(std::max(0.0f, 1.0f-retain*retain));
                for (uint32_t i=0;i<curve.numYPoints;++i)
                    curve.pointYScaling[i]=static_cast<uint8_t>(std::lround(curve.pointYScaling[i]*synthScale));
            }
            if (recoveryGain < 1.0) {
                for (uint32_t i=0;i<curve.numYPoints;++i)
                    curve.pointYScaling[i]=static_cast<uint8_t>(std::lround(curve.pointYScaling[i]*recoveryGain));
                for (uint32_t i=0;i<curve.numCbPoints;++i)
                    curve.pointCbScaling[i]=static_cast<uint8_t>(std::lround(curve.pointCbScaling[i]*recoveryGain));
                for (uint32_t i=0;i<curve.numCrPoints;++i)
                    curve.pointCrScaling[i]=static_cast<uint8_t>(std::lround(curve.pointCrScaling[i]*recoveryGain));
            }
        };
        scaleLikeOutput(unlimitedParams);
        scaleLikeOutput(sourceParams);
        if (splitBlend) scaleLikeOutput(blendParams);
        auto blendLut=static_cast<float *>(m_sourceBlendLut->ptrHost);
        for (int plane=0;plane<3;++plane) {
            float original[FGS_STRENGTH_LUT_SIZE], limited[FGS_STRENGTH_LUT_SIZE], sourceLimited[FGS_STRENGTH_LUT_SIZE];
            build_strength_lut(unlimitedParams,bitDepth,original,plane,diagnostics.templateGain[plane]);
            build_strength_lut(splitBlend ? blendParams : params,bitDepth,limited,plane,diagnostics.templateGain[plane]);
            build_strength_lut(sourceParams,bitDepth,sourceLimited,plane,diagnostics.templateGain[plane]);
            for (int x=0;x<FGS_STRENGTH_LUT_SIZE;++x) {
                if (blendCleanCaps.gain(plane, x) >= 1.0) limited[x] = sourceLimited[x];
            }
            const double retained=plane==0 ? blendRetained : 0.0;
            const double prior=std::sqrt(std::max(0.0,1.0-recoveryGain*recoveryGain*(1.0-retained*retained)));
            for (int x=0;x<FGS_STRENGTH_LUT_SIZE;++x) {
                const double gain=original[x]>1e-12f ? clamp(static_cast<double>(limited[x])/original[x],0.0,1.0) : 1.0;
                blendLut[plane*FGS_STRENGTH_LUT_SIZE+x]=static_cast<float>(film_grain_recovery_source_blend(gain,prior));
            }
        }
        // Separate pinned storage avoids reusing a still-pending DMA source
        // when the level-compensation LUT is populated immediately below.
        if ((sts=m_sourceBlendLut->copyHtoDAsync(stream)) != RGY_ERR_NONE) return sts;
        const auto lut=static_cast<const float *>(m_sourceBlendLut->ptrDevice);
        switch (output->csp) {
        case RGY_CSP_NV12:
        case RGY_CSP_YV12: sts=launch_source_curve_blend<uint8_t,0>(output,source,bitDepth,lut,stream); break;
        case RGY_CSP_YV12_10: sts=launch_source_curve_blend<uint16_t,0>(output,source,bitDepth,lut,stream); break;
        case RGY_CSP_P010: sts=launch_source_curve_blend<uint16_t,6>(output,source,bitDepth,lut,stream); break;
        default: sts=RGY_ERR_UNSUPPORTED; break;
        }
        if (sts != RGY_ERR_NONE) return sts;
    }
    if (modelValid && params.applyGrain && !m_tableOutPath.empty()) {
        recordTableEntry(source->timestamp, source->duration, params);
    }
    if (modelValid && params.applyGrain) {
        build_strength_lut(params, bitDepth, static_cast<float *>(m_strengthLut->ptrHost));
        for (int plane = 1; plane < 3; ++plane) {
            build_strength_lut(params, bitDepth,
                static_cast<float *>(m_strengthLut->ptrHost) + plane * FGS_STRENGTH_LUT_SIZE,
                plane, diagnostics.templateGain[plane]);
        }
        if ((sts = m_strengthLut->copyHtoDAsync(stream)) != RGY_ERR_NONE) return sts;
        // Floor: where the played-out picture clips at black.  With the decoder clamp that is 16;
        // with range-clip=0 the decoder keeps values below 16 but a limited-range display still
        // shows them as black, so the same floor (and the same base as with the clamp) applies.
        // Ceiling: only the decoder clamp clips at 235; without it values above 235 are kept.
        const int rangeMin = (prm->filmGrain.clipToRestrictedRange || prm->filmGrain.restrictedBlackFloor) ? (16 << (bitDepth - 8)) : 0;
        const int rangeMax = prm->filmGrain.clipToRestrictedRange ? (235 << (bitDepth - 8)) : ((1 << bitDepth) - 1);
        const auto lumaOut = getPlane(output, RGY_PLANE_Y);
        const auto lut = static_cast<const float *>(m_strengthLut->ptrDevice);
        switch (output->csp) {
        case RGY_CSP_NV12:
        case RGY_CSP_YV12:
            sts = launch_level_compensate<uint8_t, 0>(lumaOut, rangeMin, rangeMax, bitDepth, lut, stream);
            if (sts == RGY_ERR_NONE) sts = launch_chroma_level_compensate<uint8_t, 0>(
                output, params, bitDepth, lut + FGS_STRENGTH_LUT_SIZE, stream);
            break;
        case RGY_CSP_YV12_10:
            sts = launch_level_compensate<uint16_t, 0>(lumaOut, rangeMin, rangeMax, bitDepth, lut, stream);
            if (sts == RGY_ERR_NONE) sts = launch_chroma_level_compensate<uint16_t, 0>(
                output, params, bitDepth, lut + FGS_STRENGTH_LUT_SIZE, stream);
            break;
        case RGY_CSP_P010:
            sts = launch_level_compensate<uint16_t, 6>(lumaOut, rangeMin, rangeMax, bitDepth, lut, stream);
            if (sts == RGY_ERR_NONE) sts = launch_chroma_level_compensate<uint16_t, 6>(
                output, params, bitDepth, lut + FGS_STRENGTH_LUT_SIZE, stream);
            break;
        default:
            sts = RGY_ERR_UNSUPPORTED;
            break;
        }
        if (sts != RGY_ERR_NONE) {
            AddMessage(RGY_LOG_ERROR, _T("Failed to apply film-grain level compensation: %s.\n"), get_err_mes(sts));
            return sts;
        }
    }
    if (m_pLog != nullptr && m_pLog->getLogLevel(RGY_LOGT_VPP) <= RGY_LOG_DEBUG) {
        tstring pointsY, pointsCb, pointsCr;
        for (uint32_t i = 0; i < params.numYPoints; ++i) {
            pointsY += strsprintf(_T(" %d:%d"), params.pointYValue[i], params.pointYScaling[i]);
        }
        for (uint32_t i = 0; i < params.numCbPoints; ++i) {
            pointsCb += strsprintf(_T(" %d:%d"), params.pointCbValue[i], params.pointCbScaling[i]);
        }
        for (uint32_t i = 0; i < params.numCrPoints; ++i) {
            pointsCr += strsprintf(_T(" %d:%d"), params.pointCrValue[i], params.pointCrScaling[i]);
        }
        AddMessage(RGY_LOG_DEBUG, _T("fgs-model frame=%d pts=%lld reliable=%d reset=%d held=%d flat=%d/%d window=%d ")
            _T("noise=%.2f/%.2f/%.2f risk=%.3f retain=%.2f grainCorr=%.3f fitError=%.3f/%.3f/%.3f sourceFallback=%d freshModel=%d rejected=%d recoveryHeld=%d recoveryFrames=%d recoveryGain=%.4f quietSource=%d sourceLimited=%d quietConflicts=%llu/%llu/%llu quietExcess=%.3f/%.3f/%.3f varianceConflicts=%llu varianceExcess=%.3f scaleShift=%d arShift=%d corrCb=%d corrCr=%d ")
            _T("y=[%s] cb=[%s] cr=[%s]\n"),
            source->inputFrameId, static_cast<long long>(source->timestamp),
            modelValid ? 1 : 0, diagnostics.sceneReset ? 1 : 0, diagnostics.modelHeld ? 1 : 0,
            diagnostics.flatBlocks, diagnostics.totalBlocks, diagnostics.modelFrames,
            diagnostics.noiseStdDev[0], diagnostics.noiseStdDev[1], diagnostics.noiseStdDev[2],
            diagnostics.detailRisk, diagnostics.residualRetain, diagnostics.grainCorrelation,
            diagnostics.strengthFitError[0], diagnostics.strengthFitError[1], diagnostics.strengthFitError[2],
            diagnostics.sourceFidelityFallback ? 1 : 0, diagnostics.freshModel ? 1 : 0, diagnostics.rejectedModel ? 1 : 0,
            recoveryHeld ? 1 : 0, m_state->synthesisRecovery.frames(), recoveryGain,
            quietSourceFallback ? 1 : 0, sourceCurveLimited ? 1 : 0,
            static_cast<unsigned long long>(quietSource.conflictingBlocks[0]),
            static_cast<unsigned long long>(quietSource.conflictingBlocks[1]),
            static_cast<unsigned long long>(quietSource.conflictingBlocks[2]),
            quietSource.maxExcess[0], quietSource.maxExcess[1], quietSource.maxExcess[2],
            static_cast<unsigned long long>(sourceVariance.conflictingBlocks), sourceVariance.maxExcess,
            params.grainScalingMinus8 + 8, params.arCoeffShiftMinus6 + 6,
            static_cast<int>(params.arCoeffsCbPlus128[FGS_AR_COEFFS]) - 128,
            static_cast<int>(params.arCoeffsCrPlus128[FGS_AR_COEFFS]) - 128,
            pointsY.c_str(), pointsCb.c_str(), pointsCr.c_str());
        if (absLuma) {
            tstring rawY, ceilings;
            for (uint32_t i = 0; i < unlimitedParams.numYPoints; ++i) {
                rawY += strsprintf(_T(" %d:%d"), unlimitedParams.pointYValue[i], unlimitedParams.pointYScaling[i]);
            }
            for (int x = 0; x < 256; x += 4) {
                if (std::isfinite(m_state->lumaCeiling.ceiling(x))) {
                    ceilings += strsprintf(_T(" %d:%.2f/%.2f"), x, m_state->lumaCeiling.ceiling(x), modeledLuma[x]);
                }
            }
            AddMessage(RGY_LOG_DEBUG, _T("fgs-ceiling frame=%d yraw=[%s] ceiling/modeled=[%s]\n"),
                source->inputFrameId, rawY.c_str(), ceilings.c_str());
        }
    }
    attachResult();
    return RGY_ERR_NONE;
}

void NVEncFilterFilmGrain::close() {
    m_tableWriter.reset();
    m_motionDegrain.reset();
    m_motionDegrainParam.reset();
    m_fft3d.reset();
    m_fft3dParam.reset();
    m_fft3dSigma = -1.0f;
    m_frameBuf.clear();
    m_denoiseWork.reset();
    m_detailReference.reset();
    m_detailConfidence.reset();
    m_detailReferenceValid = false;
    m_trainingHistory->reset();
    m_trainingHead = m_trainingCount = 0;
    for (auto& frame : m_trainingSources) frame.reset();
    m_futureMetrics.reset();
    m_futureConfidence.reset();
    m_blockMetrics.reset();
    m_blockMask.reset();
    m_sigmaMap.reset();
    m_strengthLut.reset();
    m_sourceBlendLut.reset();
    m_retainLpScratch.reset();
    m_sceneCounts.reset();
    m_modelStats.reset();
    if (m_state) m_state->clear(true);
    m_blocksX = 0;
    m_blocksY = 0;
    m_nFrameIdx = 0;
    m_param.reset();
}
