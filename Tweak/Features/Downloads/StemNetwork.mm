#include "StemNetwork.h"

#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

// Everything between the layers is kept as [bin][channel][frame]: the frames of
// a channel lie side by side, and the channels of neighbouring bins one after
// another. So nearly all of the network comes down to matrix products over runs
// of rows, which Accelerate does on the processor's own matrix unit, and the
// steps along the frames are the same products a frame further on.

namespace {

constexpr int Frames = YTKACEStemNetwork::Frames;
constexpr int Turns = Frames / 2 + 1;       // of the transform along the frames
constexpr int Planes = YTKACEStemNetwork::Planes;
constexpr int Parts = YTKACEStemNetwork::Parts;
constexpr int Levels = 3;
constexpr int Bands = 3;
constexpr int Blocks = 6;
// How many frames the pass along them looks up at a time.
constexpr int Stretch = 8;

// The low, the middle and the high part of the bins, each thinned out by its
// own stride on the way in and spread again on the way out.
struct Band {
    int start;      // among the bins that go in
    int length;
    int kernel;
    int stride;
    int before;     // zeros put in front of it
    int rows;       // bins that come out
    int trim;       // bins cut off again in front, on the way back
};

struct Level {
    int bins;
    int channelsIn;
    int channels;
    int rows;       // of its three bands together
    Band bands[Bands];
};

constexpr Level Shape[Levels] = {
    { 2049, 4, 32, 616, { { 0, 359, 3, 1, 1, 359, 1 }, { 359, 803, 4, 4, 0, 201, 0 },
                          { 1162, 887, 16, 16, 4, 56, 4 } } },
    { 616, 32, 64, 186, { { 0, 108, 3, 1, 1, 108, 1 }, { 108, 242, 4, 4, 1, 61, 1 },
                          { 350, 266, 16, 16, 3, 17, 3 } } },
    { 186, 64, 128, 57, { { 0, 33, 3, 1, 1, 33, 1 }, { 33, 73, 4, 4, 1, 19, 1 },
                          { 106, 80, 16, 16, 0, 5, 0 } } },
};
constexpr int Depths[Bands] = { 3, 2, 1 };
constexpr int CoreRows = Shape[Levels - 1].rows;
constexpr int CoreChannels = Shape[Levels - 1].channels;

constexpr size_t RowsOf(int level) {
    return (size_t)Shape[level].rows * (size_t)Shape[level].channels * Frames;
}
// The middle part, before the transform along the frames or after it.
constexpr size_t CoreSize = (size_t)CoreRows * 2 * CoreChannels * Turns;
static_assert(CoreSize >= RowsOf(Levels - 1), "both shapes of the middle part have to fit");
static_assert(3 * CoreSize >= RowsOf(0), "the first level's bins are put there as well");
static_assert((size_t)YTKACEStemNetwork::Bins * Planes * Frames >= CoreSize,
              "the spectrum's own place is used once it has been read");

#pragma mark - Numbers, four at a time

#define YTKACE_INLINE inline __attribute__((always_inline))

typedef float Four __attribute__((ext_vector_type(4)));
typedef int32_t FourInts __attribute__((ext_vector_type(4)));

YTKACE_INLINE Four Load(const float *from) {
    Four value;
    memcpy(&value, from, sizeof(value));
    return value;
}

YTKACE_INLINE void Store(float *to, Four value) {
    memcpy(to, &value, sizeof(value));
}

// Calls work(index) with room for four numbers there; a rest that is shorter is
// worked on in a copy.
template <typename Work>
YTKACE_INLINE void ByFour(float *data, int count, Work work) {
    int index = 0;
    for (; index + 4 <= count; index += 4) Store(data + index, work(Load(data + index)));
    if (index == count) return;
    float rest[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    memcpy(rest, data + index, (size_t)(count - index) * sizeof(float));
    Store(rest, work(Load(rest)));
    memcpy(data + index, rest, (size_t)(count - index) * sizeof(float));
}

YTKACE_INLINE Four Pick(FourInts mask, Four yes, Four no) {
    return (Four)((mask & (FourInts)yes) | (~mask & (FourInts)no));
}

// Right to a unit or two in the last place.
YTKACE_INLINE Four Exp(Four x) {
    const Four low = (Four)(-87.0f);
    const Four high = (Four)(88.0f);
    x = Pick(x < low, low, x);
    x = Pick(x > high, high, x);
    // The nearest whole number of doublings: so far up, only those are left.
    const Four far = (Four)(12582912.0f);
    const Four doublings = (x * 1.44269504f + far) - far;
    const Four rest = (x - doublings * 0.693359375f) + doublings * 2.12194440e-4f;
    Four sum = rest * 1.9875691500e-4f + 1.3981999507e-3f;
    sum = sum * rest + 8.3334519073e-3f;
    sum = sum * rest + 4.1665795894e-2f;
    sum = sum * rest + 1.6666665459e-1f;
    sum = sum * rest + 5.0000001201e-1f;
    sum = sum * rest * rest + rest + 1.0f;
    const FourInts power = (__builtin_convertvector(doublings, FourInts) + 127) << 23;
    return sum * (Four)power;
}

YTKACE_INLINE Four Sigmoid(Four x) {
    return 1.0f / (1.0f + Exp(-x));
}

YTKACE_INLINE Four Tanh(Four x) {
    return 1.0f - 2.0f / (1.0f + Exp(x + x));
}

// x times the share of the normal distribution below x; the error function in it
// is Abramowitz and Stegun's 7.1.26.
YTKACE_INLINE Four Gelu(Four x) {
    const Four size = Pick(x < 0.0f, -x, x) * 0.70710678f;
    const Four part = 1.0f / (1.0f + size * 0.3275911f);
    Four sum = part * 1.061405429f - 1.453152027f;
    sum = sum * part + 1.421413741f;
    sum = sum * part - 0.284496736f;
    sum = sum * part + 0.254829592f;
    const Four above = sum * part * Exp(-size * size) * 0.5f;
    return x * Pick(x < 0.0f, above, 1.0f - above);
}

#pragma mark - Rows

inline void Multiply(int rows, int columns, int inner, const float *left, int leftStep,
                     const float *right, int rightStep, float *result, int resultStep, bool add) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, rows, columns, inner, 1.0f, left,
                leftStep, right, rightStep, add ? 1.0f : 0.0f, result, resultStep);
}

inline void AddToRows(float *data, int rows, const float *amounts) {
    for (int row = 0; row < rows; row++) {
        const float amount = amounts[row];
        ByFour(data + row * Frames, Frames, [amount](Four x) { return x + amount; });
    }
}

struct Spread {
    float mean;
    float scale;    // one over the deviation
};

struct Sums {
    double sum = 0.0;
    double squares = 0.0;
};

// Of values around `middle`, which keeps the squares from drowning the rest.
Sums SumUp(const float *data, size_t count, float middle) {
    Sums sums;
    // A row at a time, so single precision has little to add up at once.
    for (size_t start = 0; start < count; start += 512) {
        const size_t length = std::min((size_t)512, count - start);
        Four sum = (Four)(0.0f);
        Four squares = (Four)(0.0f);
        size_t index = 0;
        for (; index + 4 <= length; index += 4) {
            const Four x = Load(data + start + index) - middle;
            sum += x;
            squares += x * x;
        }
        sums.sum += (double)sum.x + sum.y + sum.z + sum.w;
        sums.squares += (double)squares.x + squares.y + squares.z + squares.w;
        for (; index < length; index++) {
            const double x = (double)data[start + index] - middle;
            sums.sum += x;
            sums.squares += x * x;
        }
    }
    return sums;
}

Spread SpreadOf(const Sums &sums, size_t count, float middle) {
    const double mean = sums.sum / (double)count;
    const double variance = std::max(sums.squares / (double)count - mean * mean, 0.0);
    return { (float)(middle + mean), (float)(1.0 / std::sqrt(variance + 1.0e-5)) };
}

// result = (data - mean) / deviation * gamma + beta, the last two by channel.
inline void Normalise(const float *data, int channels, int length, Spread spread,
                      const float *gamma, const float *beta, float *result) {
    for (int channel = 0; channel < channels; channel++) {
        const float scale = spread.scale * gamma[channel];
        const float shift = beta[channel] - spread.mean * scale;
        const float *from = data + (size_t)channel * (size_t)length;
        float *to = result + (size_t)channel * (size_t)length;
        int index = 0;
        for (; index + 4 <= length; index += 4) {
            Store(to + index, Load(from + index) * scale + shift);
        }
        for (; index < length; index++) to[index] = from[index] * scale + shift;
    }
}

// Three frames wide: `weights` holds the frame before, the same one and the one
// after next to each other, `step` numbers apart in a row of `stride`.
void AlongFrames(const float *weights, int step, int stride, int rows, int inner,
                 const float *data, float *result) {
    Multiply(rows, Frames, inner, weights + step, stride, data, Frames, result, Frames, false);
    Multiply(rows, Frames - 1, inner, weights, stride, data, Frames, result + 1, Frames, true);
    Multiply(rows, Frames - 1, inner, weights + 2 * step, stride, data + 1, Frames, result, Frames,
             true);
}

// The first half of the rows, each let through as far as its other half says.
void Gate(float *data, int rows, const float *bias) {
    for (int row = 0; row < rows; row++) {
        float *kept = data + row * Frames;
        const float *gate = data + (rows + row) * Frames;
        const float keptBias = bias[row];
        const float gateBias = bias[rows + row];
        for (int index = 0; index < Frames; index += 4) {
            Store(kept + index, (Load(kept + index) + keptBias) *
                                    Sigmoid(Load(gate + index) + gateBias));
        }
    }
}
static_assert(Frames % 4 == 0, "rows of frames are gone through four at a time");

#pragma mark - Working side by side

int WorkerCount(void) {
    // One is left for YouTube, which goes on playing.
    return std::min(std::max((int)std::thread::hardware_concurrency() - 1, 1), 6);
}

// Calls work(worker, index) for every index below `count`, a few at once. A
// worker takes the next one when it is done, so a slow core holds up no other.
template <typename Work>
void Share(int workers, int count, const Work &work) {
    struct Job {
        const Work &work;
        const int count;
        std::atomic<int> next;
    } job { work, count, { 0 } };
    dispatch_apply_f((size_t)std::min(workers, count),
                     dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &job,
                     [](void *context, size_t worker) {
        Job &shared = *(Job *)context;
        for (int index = shared.next++; index < shared.count; index = shared.next++) {
            shared.work((int)worker, index);
        }
    });
}

#pragma mark - Weights

// One table of the file: plain numbers, or whole ones to be multiplied by their
// row's scale.
struct Table {
    const float *plain = nullptr;
    const int8_t *small = nullptr;
    const float *scales = nullptr;
    int rows = 0;
    int columns = 0;
};

// Where the ones that are in use are put, one after another.
struct Bench {
    float *place;
    const float *put(const Table &table) {
        float *start = place;
        const size_t count = (size_t)table.rows * (size_t)table.columns;
        if (table.plain != nullptr) {
            memcpy(start, table.plain, count * sizeof(float));
        } else {
            for (int row = 0; row < table.rows; row++) {
                const int8_t *from = table.small + (size_t)row * (size_t)table.columns;
                float *to = start + (size_t)row * (size_t)table.columns;
                const float scale = table.scales[row];
                for (int column = 0; column < table.columns; column++) {
                    to[column] = (float)from[column] * scale;
                }
            }
        }
        place += count;
        return start;
    }
};

// The shape of every table, in the order the network comes to them, which is
// the file's.
std::vector<std::pair<int, int>> ExpectedTables(void) {
    std::vector<std::pair<int, int>> list;
    const auto add = [&list](int rows, int columns) { list.emplace_back(rows, columns); };
    for (const Level &level : Shape) {
        const int channels = level.channels;
        const int hidden = channels / 4;
        for (const Band &band : level.bands) {
            add(channels, band.kernel * level.channelsIn);
            add(1, channels);
        }
        for (const int depth : Depths) {
            for (int layer = 0; layer < depth; layer++) {
                add(1, channels);
                add(1, channels);
                add(2 * hidden, 3 * channels);
                add(1, 2 * hidden);
                add(hidden, 3);
                add(1, hidden);
                add(1, hidden);
                add(1, hidden);
                add(channels, hidden);
                add(1, channels);
            }
        }
        add(channels, 9 * channels);
        add(1, channels);
    }
    for (int block = 0; block < Blocks; block++) {
        const int size = block % 2 == 0 ? CoreChannels : 2 * CoreChannels;
        for (int way = 0; way < 2; way++) {
            add(1, size);
            add(1, size);
            for (int direction = 0; direction < 2; direction++) {
                add(4 * size, size);
                add(4 * size, size);
                add(1, 4 * size);
            }
            add(size, 2 * size);
            add(1, size);
        }
    }
    for (int index = Levels - 1; index >= 0; index--) {
        const int channels = Shape[index].channels;
        const int next = index > 0 ? Shape[index].channelsIn : Parts * Planes;
        add(2 * channels, 9 * 2 * channels);
        add(1, 2 * channels);
        for (const Band &band : Shape[index].bands) {
            if (band.stride == 1) add(next, band.kernel * channels);
            else add(band.kernel * next, channels);
            add(1, next);
        }
    }
    return list;
}

// The most that is on the bench at once: both directions of the larger LSTM and
// what joins them.
constexpr size_t BenchSize = (size_t)4 * 1024 * 256 + 2 * 1024 + 256 * 512 + 4 * 256;
// A worker's own: a row of the widest layer on the way out.
constexpr size_t WorkerSize = (size_t)2 * CoreChannels * Frames;
// A direction's own: its gates, what it remembers and what it says.
constexpr size_t LanesWide = std::max((size_t)Frames, (size_t)Stretch * CoreRows);
constexpr size_t DirectionSize = (size_t)(4 + 1 + 1 + 1) * 2 * CoreChannels * LanesWide;

} // namespace

#pragma mark - The network

struct YTKACEStemNetwork::Body {
    std::vector<Table> tables;
    size_t next = 0;
    int workers = WorkerCount();
    float *memory = nullptr;
    float *skips[Levels] = {};
    float *room = nullptr;              // three times the middle part
    float *bench = nullptr;
    float *own = nullptr;               // WorkerSize for each worker
    float *directions = nullptr;        // DirectionSize for each of two
    float *cosines = nullptr;           // [frame][turn]
    float *sines = nullptr;

    ~Body() { free(memory); }

    bool prepare(void);
    const Table &take(void) { return tables[next++]; }
    void goIn(int level, const float *from, float *to);
    void refine(float *row, int channels, const float *const *weights, float *place);
    void mix(const float *from, float *to, int rows, int channels, const float *weights,
             const float *bias);
    void alongBins(float *data, int size, int length, float *forward, float *backward);
    void alongFrames(float *data, int size, int length, float *turned, float *forward,
                     float *backward);
    void turn(const float *from, float *to);
    void turnBack(float *from, float *to);
    void comeOut(int level, const float *from, float *to, const bool *parts, float deviation,
                 float mean);
};

bool YTKACEStemNetwork::Body::prepare(void) {
    const size_t table = (size_t)Frames * Turns;
    const size_t total = RowsOf(0) + RowsOf(1) + RowsOf(2) + 3 * CoreSize + BenchSize +
        (size_t)workers * WorkerSize + 2 * DirectionSize + 2 * table;
    memory = (float *)malloc(total * sizeof(float));
    if (memory == nullptr) return false;
    // Every page is used once, so that all of it counts against the app from
    // here on and not little by little in the first run. A compiler may turn
    // plain zeros into an allocation that puts this off again.
    volatile float *const used = memory;
    for (size_t index = 0; index < total; index += 1024) used[index] = 0.0f;
    float *place = memory;
    const auto cut = [&place](size_t count) {
        float *start = place;
        place += count;
        return start;
    };
    for (int level = 0; level < Levels; level++) skips[level] = cut(RowsOf(level));
    room = cut(3 * CoreSize);
    bench = cut(BenchSize);
    own = cut((size_t)workers * WorkerSize);
    directions = cut(2 * DirectionSize);
    cosines = cut(table);
    sines = cut(table);
    const double size = 1.0 / std::sqrt((double)Frames);
    for (int frame = 0; frame < Frames; frame++) {
        for (int turns = 0; turns < Turns; turns++) {
            // Whole turns are left out first, which keeps the angle exact.
            const double angle = 2.0 * M_PI * (double)((frame * turns) % Frames) / (double)Frames;
            cosines[frame * Turns + turns] = (float)(std::cos(angle) * size);
            sines[frame * Turns + turns] = (float)(-std::sin(angle) * size);
        }
    }
    return true;
}

// One layer inside a row, which adds to it what it finds along the frames.
// `weights` are its ten tables, unpacked.
void YTKACEStemNetwork::Body::refine(float *row, int channels, const float *const *weights,
                                     float *place) {
    const int hidden = channels / 4;
    const size_t whole = (size_t)channels * Frames;
    float *narrow = place + whole;
    float *deep = narrow + whole / 2;
    Normalise(row, channels, Frames, SpreadOf(SumUp(row, whole, 0.0f), whole, 0.0f), weights[0],
              weights[1], place);
    AlongFrames(weights[2], channels, 3 * channels, 2 * hidden, channels, place, narrow);
    Gate(narrow, hidden, weights[3]);
    for (int channel = 0; channel < hidden; channel++) {
        const float *from = narrow + channel * Frames;
        float *to = deep + channel * Frames;
        const float *three = weights[4] + channel * 3;
        const float bias = weights[5][channel];
        to[0] = from[0] * three[1] + from[1] * three[2] + bias;
        int frame = 1;
        for (; frame + 4 < Frames; frame += 4) {
            Store(to + frame, Load(from + frame - 1) * three[0] + Load(from + frame) * three[1] +
                                  Load(from + frame + 1) * three[2] + bias);
        }
        for (; frame < Frames; frame++) {
            const float after = frame + 1 < Frames ? from[frame + 1] : 0.0f;
            to[frame] = from[frame - 1] * three[0] + from[frame] * three[1] + after * three[2] + bias;
        }
    }
    const size_t part = (size_t)hidden * Frames;
    Normalise(deep, hidden, Frames, SpreadOf(SumUp(deep, part, 0.0f), part, 0.0f), weights[6],
              weights[7], deep);
    ByFour(deep, (int)part, [](Four x) { return x * Sigmoid(x); });
    Multiply(channels, Frames, hidden, weights[8], hidden, deep, Frames, row, Frames, true);
    AddToRows(row, channels, weights[9]);
}

// A level on the way in: each band thinned out, refined, and put with the others.
void YTKACEStemNetwork::Body::goIn(int index, const float *from, float *to) {
    const Level &level = Shape[index];
    Bench on { bench };
    const float *thin[Bands][2];
    for (auto &pair : thin) {
        pair[0] = on.put(take());
        pair[1] = on.put(take());
    }
    const float *layers[Bands][3][10];
    for (int band = 0; band < Bands; band++) {
        for (int layer = 0; layer < Depths[band]; layer++) {
            for (const float *&weights : layers[band][layer]) weights = on.put(take());
        }
    }
    Share(workers, level.rows, [&](int worker, int row) {
        float *result = to + (size_t)row * (size_t)level.channels * Frames;
        int number = 0;
        while (row >= level.bands[number].rows) row -= level.bands[number++].rows;
        const Band &band = level.bands[number];
        const int first = row * band.stride - band.before;
        const int start = std::max(0, -first);
        const int end = std::min(band.kernel, band.length - first);
        Multiply(level.channels, Frames, (end - start) * level.channelsIn,
                 thin[number][0] + start * level.channelsIn, band.kernel * level.channelsIn,
                 from + (size_t)(band.start + first + start) * (size_t)level.channelsIn * Frames,
                 Frames, result, Frames, false);
        AddToRows(result, level.channels, thin[number][1]);
        for (int layer = 0; layer < Depths[number]; layer++) {
            refine(result, level.channels, layers[number][layer], own + (size_t)worker * WorkerSize);
        }
        ByFour(result, level.channels * Frames, [](Four x) { return Gelu(x); });
    });
}

// Three bins and three frames wide.
void YTKACEStemNetwork::Body::mix(const float *from, float *to, int rows, int channels,
                                  const float *weights, const float *bias) {
    Share(workers, rows, [&](int, int row) {
        const int first = row == 0 ? 1 : 0;
        const int last = row == rows - 1 ? 1 : 2;
        float *result = to + (size_t)row * (size_t)channels * Frames;
        AlongFrames(weights + first * channels, 3 * channels, 9 * channels, channels,
                    (last - first + 1) * channels,
                    from + (size_t)(row - 1 + first) * (size_t)channels * Frames, result);
        AddToRows(result, channels, bias);
    });
}

namespace {

// One step of an LSTM for `count` lanes: from its gates to what it remembers and
// says. The gates come in rows, in the order input, forget, output, candidate.
inline void Remember(const float *gates, int gateStep, const float *bias, int size, int count,
                     bool first, float *memory, float *said, int saidStep) {
    for (int unit = 0; unit < size; unit++) {
        const float *input = gates + (size_t)unit * (size_t)gateStep;
        const float *forget = gates + (size_t)(size + unit) * (size_t)gateStep;
        const float *output = gates + (size_t)(2 * size + unit) * (size_t)gateStep;
        const float *candidate = gates + (size_t)(3 * size + unit) * (size_t)gateStep;
        const float inputBias = bias[unit];
        const float forgetBias = bias[size + unit];
        const float outputBias = bias[2 * size + unit];
        const float candidateBias = bias[3 * size + unit];
        float *kept = memory + (size_t)unit * (size_t)count;
        float *says = said + (size_t)unit * (size_t)saidStep;
        const auto step = [&](Four i, Four f, Four o, Four c, Four before, Four *now) {
            *now = Sigmoid(i + inputBias) * Tanh(c + candidateBias);
            if (!first) *now += Sigmoid(f + forgetBias) * before;
            return Sigmoid(o + outputBias) * Tanh(*now);
        };
        int lane = 0;
        Four now;
        for (; lane + 4 <= count; lane += 4) {
            Store(says + lane, step(Load(input + lane), Load(forget + lane), Load(output + lane),
                                    Load(candidate + lane), Load(kept + lane), &now));
            Store(kept + lane, now);
        }
        if (lane == count) continue;
        float rest[5][4] = {};
        const size_t bytes = (size_t)(count - lane) * sizeof(float);
        memcpy(rest[0], input + lane, bytes);
        memcpy(rest[1], forget + lane, bytes);
        memcpy(rest[2], output + lane, bytes);
        memcpy(rest[3], candidate + lane, bytes);
        memcpy(rest[4], kept + lane, bytes);
        Store(rest[0], step(Load(rest[0]), Load(rest[1]), Load(rest[2]), Load(rest[3]),
                            Load(rest[4]), &now));
        Store(rest[1], now);
        memcpy(says + lane, rest[0], bytes);
        memcpy(kept + lane, rest[1], bytes);
    }
}

} // namespace

// An LSTM each way over the bins, every frame a lane of its own.
void YTKACEStemNetwork::Body::alongBins(float *data, int size, int length, float *forward,
                                        float *backward) {
    Bench on { bench };
    const float *gamma = on.put(take());
    const float *beta = on.put(take());
    const float *weights[2][3];
    for (auto &direction : weights) {
        for (const float *&table : direction) table = on.put(take());
    }
    const float *join = on.put(take());
    const float *bias = on.put(take());
    const size_t row = (size_t)size * (size_t)length;
    std::vector<Sums> sums(CoreRows);
    Share(workers, CoreRows, [&](int, int bin) { sums[bin] = SumUp(data + (size_t)bin * row, row, 0.0f); });
    Sums all;
    for (const Sums &one : sums) {
        all.sum += one.sum;
        all.squares += one.squares;
    }
    const Spread spread = SpreadOf(all, row * CoreRows, 0.0f);
    Share(2, 2, [&](int, int direction) {
        float *place = directions + (size_t)direction * DirectionSize;
        float *even = place;
        float *gates = even + row;
        float *memory = gates + 4 * row;
        float *said = memory + row;
        float *result = direction == 0 ? forward : backward;
        for (int step = 0; step < CoreRows; step++) {
            const size_t bin = (size_t)(direction == 0 ? step : CoreRows - 1 - step);
            Normalise(data + bin * row, size, length, spread, gamma, beta, even);
            Multiply(4 * size, length, size, weights[direction][0], size, even, length, gates, length,
                     false);
            if (step > 0) {
                Multiply(4 * size, length, size, weights[direction][1], size, said, length, gates,
                         length, true);
            }
            Remember(gates, length, weights[direction][2], size, length, step == 0, memory, said,
                     length);
            Multiply(size, length, size, join + direction * size, 2 * size, said, length,
                     result + bin * row, length, false);
        }
    });
    Share(workers, CoreRows, [&](int, int bin) {
        for (int channel = 0; channel < size; channel++) {
            const size_t start = (size_t)bin * row + (size_t)channel * (size_t)length;
            float *to = data + start;
            const float *one = forward + start;
            const float *two = backward + start;
            const float amount = bias[channel];
            int index = 0;
            for (; index + 4 <= length; index += 4) {
                Store(to + index, Load(to + index) + Load(one + index) + Load(two + index) + amount);
            }
            for (; index < length; index++) to[index] += one[index] + two[index] + amount;
        }
    });
}

// The same over the frames, every bin a lane. The frames come first for that:
// `turned`, `forward` and `backward` are [channel][frame][bin].
void YTKACEStemNetwork::Body::alongFrames(float *data, int size, int length, float *turned,
                                          float *forward, float *backward) {
    Bench on { bench };
    const float *gamma = on.put(take());
    const float *beta = on.put(take());
    const float *weights[2][3];
    for (auto &direction : weights) {
        for (const float *&table : direction) table = on.put(take());
    }
    const float *join = on.put(take());
    const float *bias = on.put(take());
    const size_t row = (size_t)size * (size_t)length;
    std::vector<Sums> sums(CoreRows);
    Share(workers, CoreRows, [&](int, int bin) { sums[bin] = SumUp(data + (size_t)bin * row, row, 0.0f); });
    Sums all;
    for (const Sums &one : sums) {
        all.sum += one.sum;
        all.squares += one.squares;
    }
    const Spread spread = SpreadOf(all, row * CoreRows, 0.0f);
    const int across = length * CoreRows;
    Share(workers, size, [&](int, int channel) {
        const float scale = spread.scale * gamma[channel];
        const float shift = beta[channel] - spread.mean * scale;
        float *to = turned + (size_t)channel * (size_t)across;
        for (int bin = 0; bin < CoreRows; bin++) {
            const float *from = data + (size_t)bin * row + (size_t)channel * (size_t)length;
            for (int frame = 0; frame < length; frame++) {
                to[frame * CoreRows + bin] = from[frame] * scale + shift;
            }
        }
    });
    Share(2, 2, [&](int, int direction) {
        const int wide = Stretch * CoreRows;
        float *gates = directions + (size_t)direction * DirectionSize;
        float *said = gates + (size_t)4 * (size_t)size * (size_t)wide;
        float *memory = said + (size_t)size * (size_t)wide;
        // What was said last, out of the way of the next stretch.
        float *last = memory + (size_t)size * CoreRows;
        float *result = direction == 0 ? forward : backward;
        for (int done = 0; done < length; done += Stretch) {
            const int count = std::min(Stretch, length - done);
            const int start = direction == 0 ? done : length - done - count;
            Multiply(4 * size, count * CoreRows, size, weights[direction][0], size,
                     turned + start * CoreRows, across, gates, wide, false);
            for (int step = 0; step < count; step++) {
                const int frame = direction == 0 ? step : count - 1 - step;
                float *now = gates + frame * CoreRows;
                if (step > 0) {
                    const int before = direction == 0 ? frame - 1 : frame + 1;
                    Multiply(4 * size, CoreRows, size, weights[direction][1], size,
                             said + before * CoreRows, wide, now, wide, true);
                } else if (done > 0) {
                    Multiply(4 * size, CoreRows, size, weights[direction][1], size, last, CoreRows, now,
                             wide, true);
                }
                Remember(now, wide, weights[direction][2], size, CoreRows, done + step == 0, memory,
                         said + frame * CoreRows, wide);
            }
            const int final = direction == 0 ? count - 1 : 0;
            for (int unit = 0; unit < size; unit++) {
                memcpy(last + unit * CoreRows, said + (size_t)unit * (size_t)wide + final * CoreRows,
                       CoreRows * sizeof(float));
            }
            Multiply(size, count * CoreRows, size, join + direction * size, 2 * size, said, wide,
                     result + start * CoreRows, across, false);
        }
    });
    Share(workers, CoreRows, [&](int, int bin) {
        for (int channel = 0; channel < size; channel++) {
            float *to = data + (size_t)bin * row + (size_t)channel * (size_t)length;
            const float *one = forward + (size_t)channel * (size_t)across + bin;
            const float *two = backward + (size_t)channel * (size_t)across + bin;
            const float amount = bias[channel];
            for (int frame = 0; frame < length; frame++) {
                to[frame] += one[frame * CoreRows] + two[frame * CoreRows] + amount;
            }
        }
    });
}

// From frames to how often things come back in them: twice the channels, the
// real parts and then the imaginary ones.
void YTKACEStemNetwork::Body::turn(const float *from, float *to) {
    Share(workers, CoreRows, [&](int, int bin) {
        const float *row = from + (size_t)bin * CoreChannels * Frames;
        float *result = to + (size_t)bin * 2 * CoreChannels * Turns;
        Multiply(CoreChannels, Turns, Frames, row, Frames, cosines, Turns, result, Turns, false);
        Multiply(CoreChannels, Turns, Frames, row, Frames, sines, Turns, result + CoreChannels * Turns,
                 Turns, false);
    });
}

void YTKACEStemNetwork::Body::turnBack(float *from, float *to) {
    Share(workers, CoreRows, [&](int, int bin) {
        float *row = from + (size_t)bin * 2 * CoreChannels * Turns;
        float *result = to + (size_t)bin * CoreChannels * Frames;
        // All but the first and the last stand for two, one of each sign.
        for (int channel = 0; channel < 2 * CoreChannels; channel++) {
            float *turns = row + channel * Turns;
            for (int index = 1; index < Turns - 1; index++) turns[index] *= 2.0f;
        }
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, CoreChannels, Frames, Turns, 1.0f, row,
                    Turns, cosines, Turns, 0.0f, result, Frames);
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, CoreChannels, Frames, Turns, 1.0f,
                    row + CoreChannels * Turns, Turns, sines, Turns, 1.0f, result, Frames);
    });
}

// A level on the way out. Its bins are mixed with their neighbours, and each band
// is spread again and added to what the level before had put aside. After the
// first level that is the answer: only the parts asked for, added up, back at
// the loudness the chunk came with.
void YTKACEStemNetwork::Body::comeOut(int index, const float *from, float *to, const bool *parts,
                                      float deviation, float mean) {
    const Level &level = Shape[index];
    const int channels = level.channels;
    Bench on { bench };
    // The published layer takes the channels twice over; its halves are added
    // instead, which comes to the same.
    float *wide = (float *)on.put(take());
    const float *mixBias = on.put(take());
    for (int row = 0; row < 2 * channels; row++) {
        const float *twice = wide + (size_t)row * 18 * (size_t)channels;
        float *once = wide + (size_t)row * 9 * (size_t)channels;
        for (int group = 0; group < 9; group++) {
            for (int channel = 0; channel < channels; channel++) {
                once[group * channels + channel] = twice[2 * group * channels + channel] +
                    twice[(2 * group + 1) * channels + channel];
            }
        }
    }
    Share(workers, level.rows, [&](int worker, int row) {
        const int first = row == 0 ? 1 : 0;
        const int last = row == level.rows - 1 ? 1 : 2;
        float *both = own + (size_t)worker * WorkerSize;
        AlongFrames(wide + first * channels, 3 * channels, 9 * channels, 2 * channels,
                    (last - first + 1) * channels,
                    from + (size_t)(row - 1 + first) * (size_t)channels * Frames, both);
        Gate(both, channels, mixBias);
        memcpy(room + (size_t)row * (size_t)channels * Frames, both,
               (size_t)channels * Frames * sizeof(float));
    });

    const bool answer = index == 0;
    const int next = answer ? Planes : level.channelsIn;
    const float *spread[Bands];
    const float *biases[Bands];
    Bench over { bench };
    int count = 0;
    for (int part = 0; answer && part < Parts; part++) count += parts[part] ? 1 : 0;
    for (int number = 0; number < Bands; number++) {
        const Table &weights = take();
        const Table &amounts = take();
        if (!answer) {
            spread[number] = over.put(weights);
            biases[number] = over.put(amounts);
            continue;
        }
        float *all = (float *)over.put(weights);
        float *bias = (float *)over.put(amounts);
        const int groups = weights.rows / (Parts * Planes);
        for (int group = 0; group < groups; group++) {
            for (int plane = 0; plane < Planes; plane++) {
                float *sum = all + (size_t)(group * Planes + plane) * (size_t)weights.columns;
                for (int column = 0; column < weights.columns; column++) {
                    float value = 0.0f;
                    for (int part = 0; part < Parts; part++) {
                        if (!parts[part]) continue;
                        value += all[(size_t)((group * Parts + part) * Planes + plane) *
                                         (size_t)weights.columns + (size_t)column];
                    }
                    sum[column] = value;
                }
            }
        }
        for (int plane = 0; plane < Planes; plane++) {
            float value = 0.0f;
            for (int part = 0; part < Parts; part++) value += parts[part] ? bias[part * Planes + plane] : 0.0f;
            bias[plane] = value;
        }
        spread[number] = all;
        biases[number] = bias;
    }
    Share(workers, level.bins, [&](int, int bin) {
        float *result = to + (size_t)bin * (size_t)next * Frames;
        int number = 0;
        while (number + 1 < Bands && bin >= level.bands[number + 1].start) number++;
        const Band &band = level.bands[number];
        const int place = bin - band.start;
        int row = 0;
        for (int before = 0; before < number; before++) row += level.bands[before].rows;
        const float *weights = spread[number];
        int step = channels;
        int inner = channels;
        if (band.stride == 1) {
            const int start = std::max(0, 1 - place);
            const int end = std::min(band.kernel, band.rows - place + 1);
            weights += start * channels;
            row += place - 1 + start;
            step = band.kernel * channels;
            inner = (end - start) * channels;
        } else {
            row += (place + band.trim) / band.stride;
            weights += (size_t)((place + band.trim) % band.stride) * (size_t)next * (size_t)channels;
        }
        Multiply(next, Frames, inner, weights, step, room + (size_t)row * (size_t)channels * Frames,
                 Frames, result, Frames, !answer);
        AddToRows(result, next, biases[number]);
        if (!answer) return;
        const float amount = mean * (float)count;
        ByFour(result, next * Frames, [=](Four x) { return x * deviation + amount; });
    });
}

YTKACEStemNetwork::YTKACEStemNetwork() {}
YTKACEStemNetwork::~YTKACEStemNetwork() {}

bool YTKACEStemNetwork::open(const void *weights, size_t length) {
    // 'YTKSCN01', how many tables there are, and each of them: whether it holds
    // whole numbers, its rows and columns, the rows' scales if so, the numbers,
    // and zeros up to the next sixteen bytes.
    std::unique_ptr<Body> made(new Body);
    const std::vector<std::pair<int, int>> expected = ExpectedTables();
    const uint8_t *bytes = (const uint8_t *)weights;
    uint32_t head[4];
    if (bytes == nullptr || length < sizeof(head) || memcmp(bytes, "YTKSCN01", 8) != 0) return false;
    memcpy(head, bytes, sizeof(head));
    if (head[2] != expected.size()) return false;
    size_t at = sizeof(head);
    for (const std::pair<int, int> &shape : expected) {
        if (length - at < sizeof(head)) return false;
        memcpy(head, bytes + at, sizeof(head));
        at += sizeof(head);
        if (head[0] > 1 || head[1] != (uint32_t)shape.first || head[2] != (uint32_t)shape.second) {
            return false;
        }
        const size_t count = (size_t)head[1] * head[2];
        const size_t size = head[0] == 1 ? head[1] * sizeof(float) + count : count * sizeof(float);
        if (length - at < size) return false;
        Table table;
        table.rows = shape.first;
        table.columns = shape.second;
        if (head[0] == 1) {
            table.scales = (const float *)(bytes + at);
            table.small = (const int8_t *)(bytes + at + head[1] * sizeof(float));
        } else {
            table.plain = (const float *)(bytes + at);
        }
        made->tables.push_back(table);
        at = std::min(length, (at + size + 15) / 16 * 16);
    }
    if (!made->prepare()) return false;
    body = std::move(made);
    return true;
}

bool YTKACEStemNetwork::run(float *values, const bool (&parts)[Parts],
                            const std::function<bool()> &stopped) {
    Body &with = *body;
    with.next = 0;
    // The chunk is brought to one loudness first.
    const size_t whole = (size_t)Bins * Planes * Frames;
    const float middle = (float)(SumUp(values, whole, 0.0f).sum / (double)whole);
    const Sums sums = SumUp(values, whole, middle);
    const double off = sums.sum / (double)whole;
    const float mean = (float)(middle + off);
    const float deviation = (float)std::sqrt(
        std::max(sums.squares / (double)whole - off * off, 0.0) * (double)whole / (double)(whole - 1));
    const float scale = 1.0f / (deviation + 1.0e-5f);
    ByFour(values, (int)whole, [=](Four x) { return (x - mean) * scale; });

    const float *from = values;
    for (int level = 0; level < Levels; level++) {
        with.goIn(level, from, with.skips[level]);
        if (stopped()) return false;
        Bench on { with.bench };
        const float *weights = on.put(with.take());
        const float *bias = on.put(with.take());
        with.mix(with.skips[level], with.room, Shape[level].rows, Shape[level].channels, weights, bias);
        if (stopped()) return false;
        from = with.room;
    }

    float *data = with.room;
    float *second = data + CoreSize;
    float *const third = second + CoreSize;
    for (int block = 0; block < Blocks; block++) {
        const bool turned = block % 2 != 0;
        const int size = turned ? 2 * CoreChannels : CoreChannels;
        const int length = turned ? Turns : Frames;
        with.alongBins(data, size, length, second, third);
        if (stopped()) return false;
        with.alongFrames(data, size, length, values, second, third);
        if (stopped()) return false;
        if (turned) with.turnBack(data, second);
        else with.turn(data, second);
        std::swap(data, second);
    }

    float *const last = with.skips[Levels - 1];
    for (size_t index = 0; index < RowsOf(Levels - 1); index++) last[index] += data[index];
    for (int level = Levels - 1; level >= 0; level--) {
        with.comeOut(level, with.skips[level], level > 0 ? with.skips[level - 1] : values, parts,
                     deviation, mean);
        if (stopped()) return false;
    }
    return true;
}
