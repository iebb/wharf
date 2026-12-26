// Fixed small-6l forward pass for didmar/ja-furigana. The external Q4
// weights are derived from the CC BY-SA 4.0 FP16 initializers. No model
// operators, graph, tensor names or dimensions are read from either file.
// For runtime conventions and MIT attribution see ../JapaneseLattice.swift.
#include "WharfReadings.h"
#include "Reader.hpp"

#ifndef ACCELERATE_NEW_LAPACK
#define ACCELERATE_NEW_LAPACK
#endif
#include <Accelerate/Accelerate.h>
#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <iterator>
#include <memory>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace wharf::readings {

constexpr int maxCharacters = 96;
constexpr int maxSequence = maxCharacters + 2;
constexpr int chunkTokens = 256; // includes whole nodes only, never padding
constexpr int headSize = 64;
constexpr int encoderWidth = 12 * headSize;
constexpr int scorerWidth = 8 * headSize;
static_assert(chunkTokens >= layout::surfacePosition.rows + layout::readingPosition.rows);

enum class Failure : int32_t { cancelled = 1, input = 2, model = 3, resource = 4, numeric = 5 };

static void checkCancelled(WharfReaderCancelled cancelled) {
    if (cancelled && cancelled()) throw Failure::cancelled;
}

// Owning, contiguous row-major storage. All dimensions come from the fixed
// layout, the bounded sequence, or one token chunk. No activation is cached.
struct Matrix {
    int rows, cols;
    std::unique_ptr<float[]> values;

    Matrix(int r, int c) : rows(r), cols(c), values(new float[std::size_t(r) * c]) {}
    float *operator[](int i) { return values.get() + i * cols; }
    const float *operator[](int i) const { return values.get() + i * cols; }
    int size() const { return rows * cols; }
};

// Each tensor stores ALL little-endian half scales first, then two offset
// binary values per byte (low nibble first). The JR01 header is unaligned.
static void unpack(const unsigned char *data, int groups, int first, int count, float *dst) {
    const auto *codes = data + 2 * groups + 16 * first;
    for (int group = 0; group < count; ++group, codes += 16, dst += 32) {
        __fp16 half;
        std::memcpy(&half, data + 2 * (first + group), sizeof(half));
        const float scale = half;
        for (int k = 0; k < 16; ++k) {
            dst[2*k]     = ((codes[k] & 15) - 8) * scale;
            dst[2*k + 1] = ((codes[k] >> 4) - 8) * scale;
        }
    }
}

// Read and verify a private snapshot. A replacement or truncation during open
// cannot leave a live mapping pointing at a different or shorter file.
class Snapshot {
    std::vector<unsigned char> bytes;
    WharfReaderCancelled cancelled;

    const unsigned char *at(layout::Tensor tensor, std::size_t length) const {
        checkCancelled(cancelled);
        if (tensor.offset > bytes.size() || length > bytes.size() - tensor.offset) throw Failure::model;
        return bytes.data() + tensor.offset;
    }

public:
    Snapshot(const char *path, const layout::File &file, WharfReaderCancelled poll) : cancelled(poll) {
        checkCancelled(cancelled);
        struct Descriptor {
            int fd;
            ~Descriptor() { if (fd >= 0) close(fd); }
        } handle{open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)};
        struct stat info{};
        if (handle.fd < 0 || fstat(handle.fd, &info) || !S_ISREG(info.st_mode) ||
            info.st_size != static_cast<off_t>(file.bytes)) throw Failure::model;

        bytes.resize(file.bytes);
        for (std::size_t pos = 0; pos < bytes.size();) {
            checkCancelled(cancelled);
            const auto n = std::min<std::size_t>(1 << 20, bytes.size() - pos);
            const auto got = read(handle.fd, bytes.data() + pos, n);
            if (got < 0 && errno == EINTR) continue;
            if (got <= 0) throw Failure::model;
            pos += got;
        }
        std::uint32_t manifestBytes;
        std::memcpy(&manifestBytes, bytes.data() + 4, sizeof(manifestBytes));
        if (std::memcmp(bytes.data(), "JR01", 4) || manifestBytes != file.manifestBytes) throw Failure::model;
        std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
        CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest.data());
        if (digest != file.sha256) throw Failure::model;
    }

    Matrix load(layout::Tensor t) const {
        Matrix result(t.rows, t.cols);
        if (t.quantized) {
            const int groups = result.size() / 32;
            unpack(at(t, groups * 18), groups, 0, groups, result[0]);
        } else {
            const auto length = result.size() * sizeof(float);
            std::memcpy(result[0], at(t, length), length);
        }
        return result;
    }

    // Keep the 22,012-row character table packed; only gather the active rows.
    std::vector<unsigned char> words() const {
        constexpr auto t = layout::words;
        constexpr auto length = t.rows * t.cols / 32 * 18;
        const auto *p = at(t, length);
        return std::vector<unsigned char>(p, p + length);
    }
};

struct Linear {
    Matrix weight, bias;
    Linear(const Snapshot &raw, layout::Linear layer)
        : weight(raw.load(layer.weight)), bias(raw.load(layer.bias)) {}

    Matrix operator()(const float *input, int rows) const {
        Matrix y(rows, weight.rows);
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, rows, y.cols, weight.cols,
                    1, input, weight.cols, weight[0], weight.cols, 0, y[0], y.cols);
        for (int i = 0; i < rows; ++i) vDSP_vadd(y[i], 1, bias[0], 1, y[i], 1, y.cols);
        return y;
    }

    Matrix operator()(const Matrix &x) const {
        if (x.cols != weight.cols) throw Failure::model;
        return (*this)(x[0], x.rows);
    }
};

struct Norm {
    Matrix gain, bias;
    Norm(const Snapshot &raw, layout::Norm layer)
        : gain(raw.load(layer.weight)), bias(raw.load(layer.bias)) {}

    void apply(Matrix &x) const {
        const float eps = x.cols == encoderWidth ? 1e-7f : 1e-5f;
        for (int i = 0; i < x.rows; ++i) {
            auto *row = x[i];
            float mean, squares;
            vDSP_meanv(row, 1, &mean, x.cols);
            const float shift = -mean;
            vDSP_vsadd(row, 1, &shift, row, 1, x.cols);
            vDSP_svesq(row, 1, &squares, x.cols);
            const float scale = 1 / std::sqrt(squares / x.cols + eps);
            vDSP_vsmul(row, 1, &scale, row, 1, x.cols);
            vDSP_vma(row, 1, gain[0], 1, bias[0], 1, row, 1, x.cols);
        }
    }

    void residual(Matrix &x, const Matrix &delta) const {
        vDSP_vadd(x[0], 1, delta[0], 1, x[0], 1, x.size());
        apply(x);
    }
};

// erf GELU, using the reference's Abramowitz-Stegun approximation (7.1.26)
// and evaluating all exponentials together rather than one libm call per lane.
static void gelu(Matrix &x) {
    const int n = x.size();
    auto *v = x[0];
    Matrix expTerm(x.rows, x.cols);
    auto *e = expTerm[0];
    const float negativeHalf = -0.5f;
    vDSP_vsq(v, 1, e, 1, n);
    vDSP_vsmul(e, 1, &negativeHalf, e, 1, n);
    vvexpf(e, e, &n);
    for (int i = 0; i < n; ++i) {
        const float t = 1 / (1 + 0.3275911f * (std::abs(v[i]) * 0.7071067811865475f));
        const float p = ((((1.061405429f*t - 1.453152027f)*t + 1.421413741f)*t - 0.284496736f)*t + 0.254829592f)*t;
        const float erf = std::copysign(1 - p * e[i], v[i]);
        v[i] *= 0.5f * (1 + erf);
    }
}

struct FeedForward {
    Linear expand, reduce;
    Norm after;
    template <typename Block>
    FeedForward(const Snapshot &raw, const Block &block)
        : expand(raw, block.expand), reduce(raw, block.reduce), after(raw, block.afterFF) {}

    void apply(Matrix &x) const {
        auto hidden = expand(x);
        gelu(hidden);
        after.residual(x, reduce(hidden));
    }
};

// Head views are strided slices of the original projections. No transpose,
// split or concat copies; each head writes directly to the output columns.
static void similarities(const float *q, int qStride, const float *k, int kStride,
                         int rows, int cols, float scale, float *scores) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, rows, cols, headSize,
                scale, q, qStride, k, kStride, 0, scores, cols);
}

static void mix(const float *scores, const float *v, int vStride, int rows, int cols,
                float *out, int outStride) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, rows, headSize, cols,
                1, scores, cols, v, vStride, 0, out, outStride);
}

static void softmax(float *scores, int rows, int cols) {
    for (int i = 0; i < rows; ++i) {
        float *p = scores + i * cols;
        const float peak = *std::max_element(p, p + cols);
        for (int j = 0; j < cols; ++j) p[j] -= peak;
    }
    const int count = rows * cols;
    vvexpf(scores, scores, &count);
    for (int i = 0; i < rows; ++i) {
        float *p = scores + i * cols;
        float sum = 0;
        for (int j = 0; j < cols; ++j) sum += p[j];
        const float inverse = 1 / sum;
        for (int j = 0; j < cols; ++j) p[j] *= inverse;
    }
}

struct EncoderBlock {
    Linear query, key, value, attention;
    Norm afterAttention;
    FeedForward feedForward;
    Matrix positionQ, positionK;

    // Relative rows depend only on distance, not on the input. Project the
    // supported [−97,97] interval once per session with the same Q/K weights.
    EncoderBlock(const Snapshot &raw, const layout::EncoderBlock &block, const Matrix &positions)
        : query(raw, block.query), key(raw, block.key), value(raw, block.value),
          attention(raw, block.attention), afterAttention(raw, block.afterAttention),
          feedForward(raw, block), positionQ(query(positions)), positionK(key(positions)) {}

    Matrix attend(const Matrix &q, const Matrix &k, const Matrix &v) const {
        constexpr int d = encoderWidth;
        const int n = q.rows, span = 2*n - 1, start = maxSequence - n;
        const float scale = std::sqrt(3.f * headSize);
        Matrix result(n, d), cc(n, n), cp(n, span), pc(n, span);
        for (int h = 0; h < d; h += headSize) {
            similarities(q[0]+h, d, k[0]+h, d, n, n, 1, cc[0]);
            similarities(q[0]+h, d, positionK[start]+h, d, n, span, 1, cp[0]);
            similarities(k[0]+h, d, positionQ[start]+h, d, n, span, 1, pc[0]);
            for (int i = 0; i < n; ++i) {
                for (int j = 0; j < n; ++j) {
                    // After transposing position-to-content, both gathers use
                    // i-j, but the latter takes its content from key row j.
                    const int index = n - 1 + i - j;
                    cc[i][j] = (cc[i][j] + cp[i][index] + pc[j][index]) / scale;
                }
            }
            softmax(cc[0], n, n);
            mix(cc[0], v[0]+h, d, n, n, result[0]+h, d);
        }
        return result;
    }

    void apply(Matrix &x) const {
        const auto context = attend(query(x), key(x), value(x));
        afterAttention.residual(x, attention(context));
        feedForward.apply(x);
    }
};

struct Encoder {
    std::vector<unsigned char> words;
    Norm wordNorm;
    Linear convolution;
    Norm convNorm;
    Linear projection;
    std::vector<EncoderBlock> blocks;

    explicit Encoder(const Snapshot &raw)
        : words(raw.words()), wordNorm(raw, layout::wordNorm), convolution(raw, layout::convolution),
          convNorm(raw, layout::convNorm), projection(raw, layout::projection) {
        auto table = raw.load(layout::relative);
        Matrix positions(2*maxSequence - 1, encoderWidth);
        std::copy_n(table[256 - (maxSequence - 1)], positions.size(), positions[0]);
        Norm(raw, layout::relativeNorm).apply(positions);
        blocks.reserve(std::size(layout::encoderBlocks));
        for (const auto &block : layout::encoderBlocks) blocks.emplace_back(raw, block, positions);
    }

    Matrix convolve(const Matrix &initial) const {
        // Flatten [out, in, 3] only after unpacking, preserving Q4 groups
        // that cross kernel boundaries. Zero padding is local to this conv.
        Matrix windows(initial.rows, 3 * encoderWidth);
        for (int row = 0; row < initial.rows; ++row) {
            for (int t = 0; t < 3; ++t) {
                const int r = row + t - 1;
                const float *source = r >= 0 && r < initial.rows ? initial[r] : nullptr;
                for (int j = 0; j < encoderWidth; ++j) windows[row][3*j+t] = source ? source[j] : 0;
            }
        }
        auto y = convolution(windows);
        gelu(y);
        return y;
    }

    Matrix encode(const int32_t *ids, int n, WharfReaderCancelled cancelled) const {
        constexpr int groups = encoderWidth / 32;
        Matrix x(n, encoderWidth);
        for (int i = 0; i < n; ++i) {
            unpack(words.data(), layout::words.rows * groups, ids[i] * groups, groups, x[i]);
        }
        wordNorm.apply(x);
        const auto local = convolve(x);
        for (std::size_t i = 0; i < blocks.size(); ++i) {
            checkCancelled(cancelled);
            blocks[i].apply(x);
            if (i == 0) convNorm.residual(x, local);
        }
        checkCancelled(cancelled);
        return projection(x[1], n - 2); // omit CLS/SEP only after encoding
    }
};

// Q and KV can be views into a single self-QKV projection, or independent
// query and full character memory projections. The latter is shared by all
// chunks. Softmax always operates on exactly the valid keys in this view.
static void attend(const float *q, int qStride, int rows, const float *kv, int kvStride,
                   int cols, float *out, float *scores) {
    for (int head = 0; head < 8; ++head) {
        const int h = head * headSize;
        similarities(q+h, qStride, kv+h, kvStride, rows, cols, 0.125f, scores + head*rows*cols);
    }
    softmax(scores, 8*rows, cols);
    for (int head = 0; head < 8; ++head) {
        const int h = head * headSize;
        mix(scores + head*rows*cols, kv+scorerWidth+h, kvStride, rows, cols, out+h, scorerWidth);
    }
}

struct ScorerBlock {
    Linear qkv, attention;
    Norm afterAttention;
    FeedForward feedForward;

    ScorerBlock(const Snapshot &raw, const layout::ScorerBlock &block)
        : qkv(raw, block.qkv), attention(raw, block.attention),
          afterAttention(raw, block.afterAttention), feedForward(raw, block) {}

    void selfAttention(Matrix &x, const WharfReaderNode *nodes, int count, float *scratch) const {
        auto y = qkv(x);
        Matrix z(x.rows, scorerWidth);
        int start = 0;
        for (int i = 0; i < count; ++i) {
            const int n = nodes[i].length + nodes[i].readingCount;
            attend(y[start], y.cols, n, y[start]+scorerWidth, y.cols, n, z[start], scratch);
            start += n;
        }
        afterAttention.residual(x, attention(z));
    }
};

struct CrossBlock {
    Linear query, kv, attention;
    Norm afterAttention;

    CrossBlock(const Snapshot &raw, const layout::CrossBlock &block)
        : query(raw, block.query), kv(raw, block.kv), attention(raw, block.attention),
          afterAttention(raw, block.afterAttention) {}

    void apply(Matrix &x, const Matrix &memoryKV, float *scratch) const {
        const auto q = query(x);
        Matrix z(x.rows, scorerWidth);
        attend(q[0], q.cols, q.rows, memoryKV[0], memoryKV.cols, memoryKV.rows, z[0], scratch);
        afterAttention.residual(x, attention(z));
    }
};

struct Scorer {
    Matrix readings, surfacePosition, readingPosition;
    Linear lexicalHidden, lexicalOutput, scoreHead;
    std::vector<ScorerBlock> blocks;
    std::vector<CrossBlock> cross;

    explicit Scorer(const Snapshot &raw)
        : readings(Linear(raw, layout::readingProjection)(raw.load(layout::readings))),
          surfacePosition(raw.load(layout::surfacePosition)), readingPosition(raw.load(layout::readingPosition)),
          lexicalHidden(raw, layout::lexicalHidden), lexicalOutput(raw, layout::lexicalOutput),
          scoreHead(raw, layout::scoreHead) {
        blocks.reserve(std::size(layout::scorerBlocks));
        for (const auto &block : layout::scorerBlocks) blocks.emplace_back(raw, block);
        cross.reserve(std::size(layout::crossBlocks));
        for (const auto &block : layout::crossBlocks) cross.emplace_back(raw, block);
    }

    Matrix pool(const Matrix &x, const WharfReaderNode *nodes, int count, const float *features) const {
        Matrix pooled(count, scorerWidth);
        int row = 0;
        for (int i = 0; i < count; ++i) {
            auto *p = pooled[i];
            const int n = nodes[i].length + nodes[i].readingCount;
            std::copy_n(x[row++], scorerWidth, p);
            for (int j = 1; j < n; ++j) vDSP_vadd(x[row++], 1, p, 1, p, 1, scorerWidth);
            const float scale = 1.f / n;
            vDSP_vsmul(p, 1, &scale, p, 1, scorerWidth);
        }
        auto hidden = lexicalHidden(features, count);
        gelu(hidden);
        const auto prior = lexicalOutput(hidden);
        vDSP_vadd(pooled[0], 1, prior[0], 1, pooled[0], 1, pooled.size());
        return scoreHead(pooled);
    }

    void score(const Matrix &memory, const WharfReaderNode *nodes, int count, const int32_t *ids,
               const float *features, float *output, WharfReaderCancelled cancelled) const {
        const Matrix memoryKV[] = {cross[0].kv(memory), cross[1].kv(memory)};
        int first = 0;
        while (first < count) {
            checkCancelled(cancelled);
            int end = first, tokens = 0, longest = 0;
            while (end < count) {
                const int n = nodes[end].length + nodes[end].readingCount;
                if (tokens + n > chunkTokens) break;
                tokens += n;
                longest = std::max(longest, n);
                ++end;
            }
            // Surface and reading positions each restart at zero per node.
            Matrix x(tokens, scorerWidth);
            int row = 0;
            for (int i = first; i < end; ++i) {
                for (int j = 0; j < nodes[i].length; ++j) {
                    vDSP_vadd(memory[nodes[i].start+j], 1, surfacePosition[j], 1, x[row++], 1, scorerWidth);
                }
                for (int j = 0; j < nodes[i].readingCount; ++j) {
                    vDSP_vadd(readings[*ids++], 1, readingPosition[j], 1, x[row++], 1, scorerWidth);
                }
            }

            Matrix scratch(8, std::max(longest * longest, tokens * memory.rows));
            for (int i = 0; i < 4; ++i) {
                checkCancelled(cancelled);
                blocks[i].selfAttention(x, nodes + first, end - first, scratch[0]);
                if (i >= 2) cross[i-2].apply(x, memoryKV[i-2], scratch[0]);
                checkCancelled(cancelled);
                blocks[i].feedForward.apply(x);
            }
            const auto logits = pool(x, nodes + first, end - first, features + 8*first);
            std::copy_n(logits[0], logits.rows, output + first);
            first = end;
        }
    }
};

static void validate(const int32_t *ids, int n, const WharfReaderNode *nodes, int count,
                     const int32_t *readings, int readingCount, const float *features) {
    if (!ids || !nodes || !readings || !features || n < 3 || n > maxSequence ||
        ids[0] != 1 || ids[n-1] != 2 || count < 1 || count > 65536 ||
        readingCount < count || readingCount > count * layout::readingPosition.rows) throw Failure::input;
    for (int i = 0; i < n; ++i) {
        if (ids[i] < 1 || ids[i] >= layout::words.rows) throw Failure::input;
    }
    int expected = 0;
    for (int i = 0; i < count; ++i) {
        const auto &node = nodes[i];
        if (node.length < 1 || node.length > layout::surfacePosition.rows ||
            node.start < 0 || node.start > n - 2 - node.length ||
            node.readingCount < 1 || node.readingCount > layout::readingPosition.rows) throw Failure::input;
        expected += node.readingCount;
    }
    if (expected != readingCount) throw Failure::input;
    for (int i = 0; i < readingCount; ++i) {
        if (readings[i] < 1 || readings[i] >= layout::readings.rows) throw Failure::input;
    }
    for (int i = 0; i < 8*count; ++i) {
        if (!std::isfinite(features[i]) || std::abs(features[i]) > 1) throw Failure::input;
    }
}

} // namespace wharf::readings

struct WharfReader {
    wharf::readings::Encoder encoder;
    wharf::readings::Scorer scorer;

    WharfReader(const char *encoderPath, const char *scorerPath, WharfReaderCancelled cancelled)
        : encoder(wharf::readings::Snapshot(encoderPath, wharf::readings::layout::encoder, cancelled)),
          scorer(wharf::readings::Snapshot(scorerPath, wharf::readings::layout::scorer, cancelled)) {}
};

extern "C" WharfReader *WharfReaderOpen(const char *encoderPath, const char *scorerPath,
                                        WharfReaderCancelled cancelled, int32_t *status) {
    using namespace wharf::readings;
    try {
        if (!encoderPath || !scorerPath) throw Failure::input;
        auto reader = std::make_unique<WharfReader>(encoderPath, scorerPath, cancelled);
        checkCancelled(cancelled);
        if (status) *status = 0;
        return reader.release();
    } catch (Failure error) {
        if (status) *status = static_cast<int32_t>(error);
    } catch (...) {
        if (status) *status = static_cast<int32_t>(Failure::resource);
    }
    return nullptr;
}

extern "C" void WharfReaderClose(WharfReader *reader) { delete reader; }

extern "C" int32_t WharfReaderScore(WharfReader *reader, const int32_t *ids, int32_t idCount,
                                    const WharfReaderNode *nodes, int32_t nodeCount,
                                    const int32_t *readings, int32_t readingCount,
                                    const float *features, float *scores,
                                    WharfReaderCancelled cancelled) {
    using namespace wharf::readings;
    try {
        checkCancelled(cancelled);
        if (!reader || !scores) throw Failure::input;
        validate(ids, idCount, nodes, nodeCount, readings, readingCount, features);
        checkCancelled(cancelled);
        const auto memory = reader->encoder.encode(ids, idCount, cancelled);
        std::vector<float> result(nodeCount);
        reader->scorer.score(memory, nodes, nodeCount, readings, features, result.data(), cancelled);
        for (float score : result) if (!std::isfinite(score)) throw Failure::numeric;
        checkCancelled(cancelled);
        std::copy(result.begin(), result.end(), scores);
        return 0;
    } catch (Failure error) {
        return static_cast<int32_t>(error);
    } catch (...) {
        return static_cast<int32_t>(Failure::resource);
    }
}
