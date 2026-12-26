#include <cstddef>
#include <functional>
#include <memory>

// The network behind the stem separation, worked out here step by step.
//
// It is SCNet, by Weinan Tong and the other authors of "SCNet: Sparse
// Compression Network for Music Source Separation". Core ML ran it before. On an
// iPhone that took 1.4 GB and more and never gave it back, on the CPU as well as
// on the GPU, and iOS stopped YouTube for it. All it needs at any moment is what
// is kept below: 130 MB, taken once, plus the weights, which are read from the
// file as they are needed.
class YTKACEStemNetwork {
public:
    // One chunk of a song, as the spectrum of both its sides.
    static constexpr int Bins = 2049;
    static constexpr int Planes = 4;    // left real, left imaginary, right real, right imaginary
    static constexpr int Frames = 476;
    // In the order of the weights: drums, bass, other, vocals.
    static constexpr int Parts = 4;
    // How often `stopped` is asked in one run.
    static constexpr int Steps = 21;

    YTKACEStemNetwork();
    ~YTKACEStemNetwork();
    YTKACEStemNetwork(const YTKACEStemNetwork &) = delete;
    YTKACEStemNetwork &operator=(const YTKACEStemNetwork &) = delete;

    // The weights have to stay where they are while this is used. False when
    // they aren't this network's, or there is no memory to work in.
    bool open(const void *weights, size_t length);

    // Turns the spectrum in `values`, laid out [bin][plane][frame], into that of
    // the parts asked for, added up. False once `stopped` says so, which is
    // asked after every step; `values` is then good for nothing.
    bool run(float *values, const bool (&parts)[Parts], const std::function<bool()> &stopped);

private:
    struct Body;
    std::unique_ptr<Body> body;
};
