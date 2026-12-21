#import "StemSeparator.h"

#import "DownloadLog.h"
#import "StemModel.h"
#import "../../Runtime/Localization.h"

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreML/CoreML.h>
#import <mach/mach.h>
#import <mach/task_info.h>

#import <atomic>
#import <stdlib.h>
#import <string.h>

// The model (SCNet, converted to Core ML) is only the learned core: the
// spectrogram it eats and the sixteen planes it hands back are made out here.
// Every number below is part of the contract it was traced with, so a change to
// any of them doesn't fail loudly - it quietly ruins the sound or shuffles the
// parts. The FFTs along the time axis inside the network were replaced by
// constant matrices, which is why the segment length cannot be moved at all.
static const size_t YTKACEStemFFT = 4096;
static const size_t YTKACEStemHop = 1024;
// n_fft/2 + 1 bins: this model keeps the Nyquist bin, where the one before it
// dropped it.
static const size_t YTKACEStemBins = YTKACEStemFFT / 2 + 1;
static const size_t YTKACEStemPad = YTKACEStemFFT / 2;
static const size_t YTKACEStemFrames = 476;
static const size_t YTKACEStemPlanes = 4;   // L_re, L_im, R_re, R_im
static const size_t YTKACEStemPartCount = 4;
static const size_t YTKACEStemOutPlanes = YTKACEStemPartCount * YTKACEStemPlanes;
static const double YTKACEStemRate = 44100.0;

// The parts the model gives back, in the order it gives them.
static const size_t YTKACEStemPartDrums = 0;
static const size_t YTKACEStemPartBass = 1;
static const size_t YTKACEStemPartOther = 2;
static const size_t YTKACEStemPartVocals = 3;

// The names the conversion gave the two features. Read off the .mlmodel of
// both packages: spec (1, 4, 2049, 476) in, stems (1, 16, 2049, 476) out.
static NSString *const YTKACEStemInputName = @"spec";
static NSString *const YTKACEStemOutputName = @"stems";

// A chunk is hop * (frames - 1) samples, not hop * frames: with the centred
// padding a run of L samples gives L/hop + 1 frames, so 486400 is what comes to
// the 476 frames the model's shape asks for. 487424 would give 477. That is
// 11.03 seconds, the "eleven second segment" the model was trained on.
static const size_t YTKACEStemChunk = YTKACEStemHop * (YTKACEStemFrames - 1);
// Chunks are laid over each other by a quarter and crossfaded, so each one
// moves on by the other three quarters.
static const size_t YTKACEStemOverlap = YTKACEStemChunk / 4;
static const size_t YTKACEStemStride = YTKACEStemChunk - YTKACEStemOverlap;
// A chunk is held with the centred padding around it, which is also exactly how
// far the last frame reaches: 475 * 1024 + 4096.
static const size_t YTKACEStemSpan = YTKACEStemChunk + 2 * YTKACEStemPad;

static_assert(YTKACEStemFFT == 4096,
              "the scales below are written with sqrt(n_fft) as the exact 64");
static_assert(YTKACEStemFFT % YTKACEStemHop == 0,
              "a rectangular window only sums flat when the hop divides n_fft");
static_assert(YTKACEStemChunk % 4 == 0, "a quarter of a chunk has to be whole samples");
// The crossfade only ever mixes two chunks, and keeps the quarter it shares
// with the next one in a buffer of exactly that size.
static_assert(2 * YTKACEStemOverlap <= YTKACEStemChunk,
              "a sample must not be reached by more than two chunks");
static_assert(YTKACEStemPad < YTKACEStemChunk, "one mirror has to fill the padding");

// torch.stft(normalized=True) multiplies the forward transform by
// frame_length^-0.5, which is 1/sqrt(n_fft) here, and vDSP's forward real DFT
// comes out at twice the mathematical transform. Both go on the bins at once.
// Checked against an unwindowed, centred, normalised reference: exact.
static const float YTKACEStemForwardScale = 0.5f / 64.0f;
// The rebuild undoes that: the model answers in those same normalised units, so
// the bins want sqrt(n_fft) back, and vDSP's inverse leaves the 1/n_fft of the
// mathematical transform to the caller - sqrt(n)/n is 1/sqrt(n). The division
// by the summed window, which is flat at n_fft/hop for a rectangular one, is
// folded in here too; `taper` below is what is left of it at the two ends.
static const float YTKACEStemInverseScale =
    (1.0f / 64.0f) / (float)(YTKACEStemFFT / YTKACEStemHop);

// Apple's simulator handed the fp16 package back as nothing but zeros. No real
// part of a song is this quiet for eleven seconds, so a rebuild this small out
// of a chunk that had sound in it is the model's doing, not the music's.
static const float YTKACEStemSilent = 1.0e-7f;
static const float YTKACEStemAudible = 1.0e-4f;

// Fetching the model, when it has to happen at all, is the first fifth of what
// the caller shows.
static const double YTKACEStemFetchShare = 0.2;
// Frames read from the file and handed to the writer at a time.
static const AVAudioFrameCount YTKACEStemReadChunk = 16384;
static const size_t YTKACEStemWriteChunk = 32768;

// One at a time. The buffers and the model are large and this runs inside
// YouTube's own process, where a second run is what gets the whole app stopped.
static std::atomic<bool> YTKACEStemBusy(false);

#pragma mark - The parts

NSString *YTKACEStemKindName(YTKACEStemKind kind) {
    switch (kind) {
        case YTKACEStemBacking: return YTKACELocalized(@"Backing");
        case YTKACEStemVocals: return YTKACELocalized(@"Vocals");
        case YTKACEStemDrums: return YTKACELocalized(@"Drums");
        // Not the plain "Bass", which this build already shows for the
        // equalizer's low band ("低音" in Japanese); the instrument needs a key
        // of its own.
        case YTKACEStemBass: return YTKACELocalized(@"Bass Line");
        case YTKACEStemOther: return YTKACELocalized(@"Other");
    }
    return YTKACELocalized(@"Backing");
}

NSString *YTKACEStemKindSuffix(YTKACEStemKind kind) {
    // " [Vocals]", the shape the library has written since this feature
    // started. The name is localized, so the two characters a file name cannot
    // hold are taken out of it rather than trusted not to turn up.
    NSString *name = YTKACEStemKindName(kind);
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    name = [name stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    return [NSString stringWithFormat:@" [%@]", name];
}

// Which of the model's four parts make up `kind`, and how many. Backing is
// added up out of the other three rather than taken off the mix: see
// YTKACEStemSynthesise.
static size_t YTKACEStemPartsForKind(YTKACEStemKind kind, size_t *parts) {
    switch (kind) {
        case YTKACEStemDrums:
            parts[0] = YTKACEStemPartDrums;
            return 1;
        case YTKACEStemBass:
            parts[0] = YTKACEStemPartBass;
            return 1;
        case YTKACEStemOther:
            parts[0] = YTKACEStemPartOther;
            return 1;
        case YTKACEStemVocals:
            parts[0] = YTKACEStemPartVocals;
            return 1;
        case YTKACEStemBacking:
            parts[0] = YTKACEStemPartDrums;
            parts[1] = YTKACEStemPartBass;
            parts[2] = YTKACEStemPartOther;
            return 3;
    }
    return 0;
}

#pragma mark - Half precision

// The fp16 package's features are real fp16, and whether the C _Float16 type is
// usable here isn't something this build can check, so halves are carried as
// uint16_t and converted by hand. Both directions are IEEE 754 binary16 with
// round-to-nearest-even, checked against a reference over every one of the
// 65536 half patterns and a spread of floats. The fp32 package's features are
// plain floats and skip all of this.
static uint16_t YTKACEStemHalfFromFloat(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    const uint32_t sign = (bits >> 16) & 0x8000u;
    const int32_t exponent = (int32_t)((bits >> 23) & 0xFFu) - 127;
    uint32_t mantissa = bits & 0x7FFFFFu;
    if (exponent == 128) {
        // Infinity or NaN. A NaN has to keep a mantissa bit, or it would come
        // out the other side as an infinity.
        return (uint16_t)(sign | 0x7C00u | (mantissa != 0 ? 0x200u : 0u));
    }
    if (exponent > 15) return (uint16_t)(sign | 0x7C00u);  // too big: infinity
    if (exponent >= -14) {
        // Normal. Rounding up carries into the exponent on its own, and from
        // the largest exponent it carries into infinity, which is correct.
        uint32_t half = ((uint32_t)(exponent + 15) << 10) | (mantissa >> 13);
        const uint32_t dropped = mantissa & 0x1FFFu;
        if (dropped > 0x1000u || (dropped == 0x1000u && (half & 1u) != 0u)) half++;
        return (uint16_t)(sign | half);
    }
    if (exponent >= -25) {
        // Subnormal: the implied one comes back and the whole thing shifts down
        // to the fixed exponent. At -25 the value is at most half of the
        // smallest subnormal, which ties to even, so nothing below that matters.
        mantissa |= 0x800000u;
        const uint32_t shift = (uint32_t)(-14 - exponent) + 13u;
        uint32_t half = mantissa >> shift;
        const uint32_t dropped = mantissa & ((1u << shift) - 1u);
        const uint32_t tie = 1u << (shift - 1u);
        if (dropped > tie || (dropped == tie && (half & 1u) != 0u)) half++;
        return (uint16_t)(sign | half);
    }
    return (uint16_t)sign;  // too small: a signed zero
}

static float YTKACEStemFloatFromHalf(uint16_t half) {
    const uint32_t sign = (uint32_t)(half & 0x8000u) << 16;
    const uint32_t exponent = ((uint32_t)half >> 10) & 0x1Fu;
    const uint32_t mantissa = (uint32_t)(half & 0x3FFu);
    uint32_t bits = 0;
    if (exponent == 0u) {
        if (mantissa == 0u) {
            bits = sign;
        } else {
            // Subnormal: shift until the implied one shows up, and pay for each
            // shift with one off the exponent. 113 is 127 - 14.
            uint32_t shifted = mantissa;
            uint32_t shift = 0;
            while ((shifted & 0x400u) == 0u) {
                shifted <<= 1;
                shift++;
            }
            bits = sign | ((113u - shift) << 23) | ((shifted & 0x3FFu) << 13);
        }
    } else if (exponent == 0x1Fu) {
        bits = sign | 0x7F800000u | (mantissa << 13);
    } else {
        bits = sign | ((exponent + 127u - 15u) << 23) | (mantissa << 13);
    }
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

// The two packages differ in the type of their features as well as their
// weights: fp16 in the 23 MB one, fp32 in the 45 MB one. Both are read and
// written through these, by element index, because an MLMultiArray's strides
// count elements whatever the type is.
static inline void YTKACEStemStore(void *values, size_t index, float value, BOOL half) {
    if (half) {
        ((uint16_t *)values)[index] = YTKACEStemHalfFromFloat(value);
    } else {
        ((float *)values)[index] = value;
    }
}

static inline float YTKACEStemLoad(const void *values, size_t index, BOOL half) {
    if (half) return YTKACEStemFloatFromHalf(((const uint16_t *)values)[index]);
    return ((const float *)values)[index];
}

#pragma mark - Diagnostics

// What iOS counts this process as using. It is the number jetsam watches, and
// the one worth knowing after a separation, because this is YouTube's process.
static unsigned long long YTKACEStemFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    const kern_return_t result =
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    if (result != KERN_SUCCESS) return 0;
    return (unsigned long long)info.phys_footprint;
}

#pragma mark - Working buffers

// Everything the separation needs of its own, in one block: one allocation to
// check, one free, and the pieces end up next to each other in memory. calloc,
// so the overlap-add and the padding start out silent.
struct YTKACEStemWork {
    float *block = nullptr;
    float *chunk[2] = { nullptr, nullptr };   // span each: pad | chunk | pad
    float *sum[2] = { nullptr, nullptr };     // span each: the overlap-add
    // The quarter a chunk shares with the next one, already weighted, waiting
    // for the next chunk to be crossfaded into it.
    float *carry[2] = { nullptr, nullptr };   // overlap each
    float *frame = nullptr;                   // n_fft: one frame at a time
    float *dft[4] = { nullptr, nullptr, nullptr, nullptr };
    float *taper = nullptr;                   // n_fft - hop: the short ends
    vDSP_DFT_Setup forward = nullptr;
    vDSP_DFT_Setup inverse = nullptr;

    YTKACEStemWork() {}
    ~YTKACEStemWork() {
        if (inverse != nullptr) vDSP_DFT_DestroySetup(inverse);
        if (forward != nullptr) vDSP_DFT_DestroySetup(forward);
        free(block);
    }
    YTKACEStemWork(const YTKACEStemWork &) = delete;
    YTKACEStemWork &operator=(const YTKACEStemWork &) = delete;

    BOOL prepare(void) {
        const size_t floats = 4 * YTKACEStemSpan + 2 * YTKACEStemOverlap +
                              5 * YTKACEStemFFT + (YTKACEStemFFT - YTKACEStemHop);
        // calloc rather than a C++ container: a refused allocation inside
        // YouTube has to turn into a message, not a throw that takes the app
        // down with it.
        block = (float *)calloc(floats, sizeof(float));
        if (block == nullptr) return NO;
        float *cursor = block;
        for (size_t channel = 0; channel < 2; channel++) {
            chunk[channel] = cursor;
            cursor += YTKACEStemSpan;
        }
        for (size_t channel = 0; channel < 2; channel++) {
            sum[channel] = cursor;
            cursor += YTKACEStemSpan;
        }
        for (size_t channel = 0; channel < 2; channel++) {
            carry[channel] = cursor;
            cursor += YTKACEStemOverlap;
        }
        frame = cursor;
        cursor += YTKACEStemFFT;
        // The four DFT vectors only carry n_fft/2 values each, but the guide
        // says all four must be at least as long as the setup's length, so
        // they are: 16 KB apiece against a chance of writing past the end.
        for (size_t index = 0; index < 4; index++) {
            dft[index] = cursor;
            cursor += YTKACEStemFFT;
        }
        taper = cursor;

        // torch.istft divides the overlap-add by the window summed over the
        // frames that reach each sample. The window is rectangular, so that sum
        // is simply how many frames reach it: n_fft/hop everywhere except
        // within n_fft - hop of either end, where there are fewer. The flat
        // count is already in YTKACEStemInverseScale, and this is the rest.
        for (size_t index = 0; index < YTKACEStemFFT - YTKACEStemHop; index++) {
            const size_t reaching = index / YTKACEStemHop + 1;
            taper[index] = (float)(YTKACEStemFFT / YTKACEStemHop) / (float)reaching;
        }

        // 4096 is 2^12, so it is one of the f * 2^n lengths (f of 1, 3, 5 or 15)
        // this setup takes, and a multiple of 8 as zrop asks.
        forward = vDSP_DFT_zrop_CreateSetup(NULL, (vDSP_Length)YTKACEStemFFT,
                                            vDSP_DFT_FORWARD);
        inverse = vDSP_DFT_zrop_CreateSetup(NULL, (vDSP_Length)YTKACEStemFFT,
                                            vDSP_DFT_INVERSE);
        return forward != nullptr && inverse != nullptr;
    }
};

#pragma mark - Reading the input

// The model only knows 44.1 kHz stereo, and YouTube's audio is usually 48 kHz,
// so everything goes through a converter on the way in. It is pulled a buffer
// at a time rather than read whole: a five minute song as floats is over a
// hundred megabytes, which is not something to hold inside YouTube.
struct YTKACEStemSource {
    AVAudioFile *file = nil;
    AVAudioConverter *converter = nil;
    AVAudioPCMBuffer *read = nil;             // the file's own format
    AVAudioPCMBuffer *ready = nil;            // 44.1 kHz float, 1 or 2 planes
    AVAudioConverterInputBlock feed = nil;
    AVAudioFrameCount held = 0;               // frames sitting in `ready`
    AVAudioFrameCount taken = 0;              // of those, already handed out
    BOOL mono = NO;
    BOOL spent = NO;
    NSError *failure = nil;
};

static BOOL YTKACEStemRefill(YTKACEStemSource *source) {
    if (source->spent) return NO;
    source->held = 0;
    source->taken = 0;
    source->ready.frameLength = 0;
    NSError *error = nil;
    const AVAudioConverterOutputStatus status =
        [source->converter convertToBuffer:source->ready
                                     error:&error
                        withInputFromBlock:source->feed];
    source->held = source->ready.frameLength;
    if (status == AVAudioConverterOutputStatus_Error) {
        if (source->failure == nil) source->failure = error;
        source->spent = YES;
    } else if (source->held == 0) {
        // Nothing came back. The end of the stream is reported that way, and
        // anything else that gives nothing would give nothing again: either
        // way, stopping here is what keeps the pull below from asking for
        // ever. Whatever did come back is kept and asked about again, so a
        // last buffer handed over with the end isn't dropped.
        source->spent = YES;
    }
    return source->held != 0;
}

// Fills `count` frames of both sides, padding with silence once the file runs
// out, and answers how many of them were real sound.
static size_t YTKACEStemPull(YTKACEStemSource *source, float *left, float *right,
                             size_t count) {
    size_t filled = 0;
    while (filled < count) {
        if (source->taken >= source->held && !YTKACEStemRefill(source)) break;
        float *const *planes = source->ready.floatChannelData;
        if (planes == NULL) {
            source->spent = YES;
            break;
        }
        const size_t have = (size_t)(source->held - source->taken);
        const size_t take = MIN(have, count - filled);
        const float *first = planes[0] + source->taken;
        // A one channel file is converted as one channel and copied to both
        // sides here, because what a converter makes of one channel becoming
        // two isn't written down anywhere; everything else is taken to stereo,
        // where its downmix is.
        const float *second = source->mono ? first : planes[1] + source->taken;
        memcpy(left + filled, first, take * sizeof(float));
        memcpy(right + filled, second, take * sizeof(float));
        source->taken += (AVAudioFrameCount)take;
        filled += take;
    }
    if (filled < count) {
        const size_t rest = (count - filled) * sizeof(float);
        memset(left + filled, 0, rest);
        memset(right + filled, 0, rest);
    }
    return filled;
}

#pragma mark - Writing the output

// AAC in an m4a at the rate the model works at. 256 kbps for the pair is about
// twice what YouTube sends, so this second encoding costs little; the encoder's
// own rate when it won't take that one.
static AVAudioFile *YTKACEStemWriter(NSURL *output, NSError **error) {
    NSDictionary<NSString *, id> *settings = @{
        AVFormatIDKey: @((UInt32)kAudioFormatMPEG4AAC),
        AVSampleRateKey: @(YTKACEStemRate),
        AVNumberOfChannelsKey: @2
    };
    NSMutableDictionary<NSString *, id> *preferred = [settings mutableCopy];
    preferred[AVEncoderBitRateKey] = @256000;
    NSError *preferredError = nil;
    AVAudioFile *writer = [[AVAudioFile alloc] initForWriting:output
        settings:preferred commonFormat:AVAudioPCMFormatFloat32 interleaved:NO
        error:&preferredError];
    if (writer != nil) return writer;
    YTKACEDebugLog(@"stem", @"writer at 256 kbps failed: %@, using the default rate",
        preferredError.localizedDescription ?: @"unknown");
    [NSFileManager.defaultManager removeItemAtURL:output error:nil];
    return [[AVAudioFile alloc] initForWriting:output settings:settings
        commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:error];
}

#pragma mark - The transform

// Mirrors the ends of the chunk into the padding around it. torch.stft with
// center=True reflects by default, which puts the first frame's middle on the
// first sample; the chunk is far longer than the padding, so one mirror is
// always enough.
static void YTKACEStemReflect(float *buffer) {
    const size_t last = YTKACEStemPad + YTKACEStemChunk - 1;
    for (size_t step = 1; step <= YTKACEStemPad; step++) {
        buffer[YTKACEStemPad - step] = buffer[YTKACEStemPad + step];
        buffer[last + step] = buffer[last - step];
    }
}

// The largest element index the given strides reach, plus one: enough to turn
// an unexpected layout away instead of reading or writing past the buffer.
static size_t YTKACEStemReach(size_t planes, size_t planeStride,
                              size_t binStride, size_t frameStride) {
    return (planes - 1) * planeStride + (YTKACEStemBins - 1) * binStride +
           (YTKACEStemFrames - 1) * frameStride + 1;
}

// Writes the chunk's spectra into the model's input.
static void YTKACEStemAnalyse(YTKACEStemWork *work, void *values, BOOL half,
                              size_t planeStride, size_t binStride,
                              size_t frameStride) {
    DSPSplitComplex packed = { work->dft[0], work->dft[1] };
    DSPSplitComplex spectrum = { work->dft[2], work->dft[3] };
    const size_t nyquist = (YTKACEStemBins - 1) * binStride;
    for (size_t frame = 0; frame < YTKACEStemFrames; frame++) {
        for (size_t channel = 0; channel < 2; channel++) {
            // There is no window to multiply by - the model was traced on a
            // rectangular one - so the samples go in untouched and the scale
            // goes on the bins afterwards, which is 2048 multiplies apiece
            // rather than 4096.
            const float *samples = work->chunk[channel] + frame * YTKACEStemHop;
            // Even samples to the real side, odd to the imaginary: the packing
            // the real-to-complex DFT reads its input in.
            vDSP_ctoz((const DSPComplex *)samples, 2, &packed, 1,
                      (vDSP_Length)(YTKACEStemFFT / 2));
            vDSP_DFT_Execute(work->forward, packed.realp, packed.imagp,
                             spectrum.realp, spectrum.imagp);
            vDSP_vsmul(spectrum.realp, 1, &YTKACEStemForwardScale, spectrum.realp, 1,
                       (vDSP_Length)(YTKACEStemFFT / 2));
            vDSP_vsmul(spectrum.imagp, 1, &YTKACEStemForwardScale, spectrum.imagp, 1,
                       (vDSP_Length)(YTKACEStemFFT / 2));
            // The planes run [channel][real/imag], so the two of a channel sit
            // next to each other: L_re, L_im, R_re, R_im.
            const size_t re = (2 * channel) * planeStride + frame * frameStride;
            const size_t im = (2 * channel + 1) * planeStride + frame * frameStride;
            // vDSP keeps the two real bins in one slot: DC in the real part,
            // Nyquist in the imaginary one. This model wants a bin for each,
            // and neither of them has an imaginary part to give.
            YTKACEStemStore(values, re, spectrum.realp[0], half);
            YTKACEStemStore(values, im, 0.0f, half);
            YTKACEStemStore(values, re + nyquist, spectrum.imagp[0], half);
            YTKACEStemStore(values, im + nyquist, 0.0f, half);
            for (size_t bin = 1; bin < YTKACEStemFFT / 2; bin++) {
                YTKACEStemStore(values, re + bin * binStride, spectrum.realp[bin], half);
                YTKACEStemStore(values, im + bin * binStride, spectrum.imagp[bin], half);
            }
        }
    }
}

// Turns the parts named in `parts` back into sound, overlap-added into `sum`.
static void YTKACEStemSynthesise(YTKACEStemWork *work, const void *values, BOOL half,
                                 size_t planeStride, size_t binStride,
                                 size_t frameStride, const size_t *parts,
                                 size_t partCount) {
    memset(work->sum[0], 0, YTKACEStemSpan * sizeof(float));
    memset(work->sum[1], 0, YTKACEStemSpan * sizeof(float));
    // The same two pairs as the analysis, in the same places: the even and odd
    // samples in the first, the bins in the second.
    DSPSplitComplex packed = { work->dft[0], work->dft[1] };
    DSPSplitComplex spectrum = { work->dft[2], work->dft[3] };
    const size_t nyquist = (YTKACEStemBins - 1) * binStride;
    for (size_t frame = 0; frame < YTKACEStemFrames; frame++) {
        for (size_t channel = 0; channel < 2; channel++) {
            // More than one part is the backing track, and the three are added
            // up here, as bins, rather than rebuilt one at a time and added as
            // sound: the transform is linear, so the answer is the same, and
            // this pays for one inverse instead of three.
            //
            // Adding what the model found also beats taking the voice off the
            // mix. The four parts don't add back up to the mix exactly, so a
            // subtraction leaves that difference in the backing track as a
            // ghost of the voice; adding drums, bass and other leaves out
            // whatever none of them caught, which is only ever quiet.
            for (size_t part = 0; part < partCount; part++) {
                // [part][channel][real/imag]: four planes a part.
                const size_t base = parts[part] * YTKACEStemPlanes;
                const size_t re = (base + 2 * channel) * planeStride +
                                  frame * frameStride;
                const size_t im = (base + 2 * channel + 1) * planeStride +
                                  frame * frameStride;
                // Back into the one slot vDSP keeps the two real bins in. The
                // imaginary part a real bin was given is dropped, which is what
                // an inverse real transform does with it anyway.
                const float dc = YTKACEStemLoad(values, re, half);
                const float top = YTKACEStemLoad(values, re + nyquist, half);
                if (part == 0) {
                    spectrum.realp[0] = dc;
                    spectrum.imagp[0] = top;
                } else {
                    spectrum.realp[0] += dc;
                    spectrum.imagp[0] += top;
                }
                for (size_t bin = 1; bin < YTKACEStemFFT / 2; bin++) {
                    const float real = YTKACEStemLoad(values, re + bin * binStride, half);
                    const float imaginary =
                        YTKACEStemLoad(values, im + bin * binStride, half);
                    if (part == 0) {
                        spectrum.realp[bin] = real;
                        spectrum.imagp[bin] = imaginary;
                    } else {
                        spectrum.realp[bin] += real;
                        spectrum.imagp[bin] += imaginary;
                    }
                }
            }
            vDSP_DFT_Execute(work->inverse, spectrum.realp, spectrum.imagp,
                             packed.realp, packed.imagp);
            vDSP_ztoc(&packed, 1, (DSPComplex *)work->frame, 2,
                      (vDSP_Length)(YTKACEStemFFT / 2));
            // D = A * B + C with C and D the same run of samples: the
            // synthesis window is rectangular, so there is nothing to multiply
            // by but the one scale, and the overlap-add comes with it.
            float *out = work->sum[channel] + frame * YTKACEStemHop;
            vDSP_vsma(work->frame, 1, &YTKACEStemInverseScale, out, 1, out, 1,
                      (vDSP_Length)YTKACEStemFFT);
        }
    }
    // The ends, where fewer frames reached than the flat count already divided
    // out. Without this the first and last 1024 samples of every chunk come
    // back a quarter too quiet, which only shows at the start and end of the
    // song: everywhere else the crossfade has the other chunk's full-strength
    // copy of those samples.
    for (size_t channel = 0; channel < 2; channel++) {
        float *out = work->sum[channel];
        for (size_t index = 0; index < YTKACEStemFFT - YTKACEStemHop; index++) {
            out[index] *= work->taper[index];
            out[YTKACEStemSpan - 1 - index] *= work->taper[index];
        }
    }
}

// The triangular crossfade weight a chunk gives its own sample `index`: one
// sample's worth at either edge, the whole half chunk in the middle. The scale
// cancels in the crossfade, so only the shape matters and this stays in whole
// numbers. Over the quarter two chunks share, the rising weight of one and the
// falling weight of the other add to a constant, which is what makes this a
// crossfade and not a dip.
static float YTKACEStemWeight(size_t index) {
    const size_t rising = index + 1;
    const size_t falling = YTKACEStemChunk - index;
    return (float)(rising < falling ? rising : falling);
}

#pragma mark - The separation

// Runs the whole thing on the calling thread and answers nil, or a line to show
// the person. `stopped` is set when the caller asked for it to stop.
API_AVAILABLE(ios(16.0))
static NSString *YTKACEStemRun(NSURL *input, NSURL *output, YTKACEStemKind kind,
                               double base, void (^progress)(double fraction),
                               BOOL (^cancelled)(void), BOOL *stopped) {
    size_t partList[YTKACEStemPartCount];
    const size_t partCount = YTKACEStemPartsForKind(kind, partList);
    if (partCount == 0) {
        YTKACEDebugLog(@"stem", @"no parts make up kind %ld", (long)kind);
        return YTKACELocalized(@"The audio could not be separated.");
    }
    // A block cannot take a C array along, and the rebuild below runs inside
    // one. The pointer is to this frame, which outlives every block here.
    const size_t *const parts = partList;

    YTKACEStemWork work;
    if (!work.prepare()) {
        YTKACEDebugLog(@"stem", @"no room for the working buffers");
        return YTKACELocalized(@"There wasn't enough memory to separate this audio.");
    }

    YTKACEStemSource source;
    NSError *error = nil;
    source.file = [[AVAudioFile alloc] initForReading:input error:&error];
    if (source.file == nil) {
        YTKACEDebugLog(@"stem", @"open failed: %@", error.localizedDescription ?: @"unknown");
        return YTKACELocalized(@"This audio could not be read.");
    }
    AVAudioFormat *reading = source.file.processingFormat;
    if (source.file.length <= 0 || reading.channelCount == 0 ||
        !(reading.sampleRate > 0.0)) {
        YTKACEDebugLog(@"stem", @"nothing to separate: %lld frames %u channels %.0f Hz",
            (long long)source.file.length, (unsigned)reading.channelCount,
            reading.sampleRate);
        return YTKACELocalized(@"This audio could not be read.");
    }
    source.mono = reading.channelCount == 1;
    AVAudioFormat *pulled = [[AVAudioFormat alloc]
        initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:YTKACEStemRate
                    channels:(source.mono ? 1 : 2) interleaved:NO];
    source.converter = pulled != nil
        ? [[AVAudioConverter alloc] initFromFormat:reading toFormat:pulled] : nil;
    source.read = [[AVAudioPCMBuffer alloc] initWithPCMFormat:reading
                                                frameCapacity:YTKACEStemReadChunk];
    source.ready = pulled != nil
        ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:pulled
                                        frameCapacity:YTKACEStemReadChunk] : nil;
    if (source.converter == nil || source.read == nil || source.ready == nil) {
        YTKACEDebugLog(@"stem", @"no converter from %.0f Hz %u channels",
            reading.sampleRate, (unsigned)reading.channelCount);
        return YTKACELocalized(@"This audio could not be read.");
    }
    YTKACEStemSource *state = &source;
    source.feed = ^AVAudioBuffer *(AVAudioPacketCount packets,
                                   AVAudioConverterInputStatus *status) {
        (void)packets;
        NSError *readError = nil;
        if (![state->file readIntoBuffer:state->read error:&readError]) {
            if (state->failure == nil) state->failure = readError;
            *status = AVAudioConverterInputStatus_EndOfStream;
            return nil;
        }
        if (state->read.frameLength == 0) {
            *status = AVAudioConverterInputStatus_EndOfStream;
            return nil;
        }
        *status = AVAudioConverterInputStatus_HaveData;
        return state->read;
    };

    [NSFileManager.defaultManager removeItemAtURL:output error:nil];
    AVAudioFile *writer = YTKACEStemWriter(output, &error);
    if (writer == nil) {
        YTKACEDebugLog(@"stem", @"create failed: %@", error.localizedDescription ?: @"unknown");
        return YTKACELocalized(@"The separated audio could not be saved.");
    }
    AVAudioPCMBuffer *piece =
        [[AVAudioPCMBuffer alloc] initWithPCMFormat:writer.processingFormat
                                      frameCapacity:(AVAudioFrameCount)YTKACEStemWriteChunk];
    // Both sides are written by index below, and the settings above asked for
    // two, so a writer that came back with one would be read past its end.
    if (piece == nil || piece.floatChannelData == NULL ||
        writer.processingFormat.channelCount < 2u) {
        return YTKACELocalized(@"The separated audio could not be saved.");
    }

    NSURL *modelURL = YTKACEStemModelURL();
    if (modelURL == nil) {
        YTKACEDebugLog(@"stem", @"the model isn't there");
        return YTKACELocalized(@"The audio tools could not be loaded.");
    }
    const unsigned long long beforeModel = YTKACEStemFootprint();
    const CFAbsoluteTime loadStarted = CFAbsoluteTimeGetCurrent();
    MLModelConfiguration *configuration = [MLModelConfiguration new];
    // The Neural Engine first, then the GPU, then the CPU. Which one it really
    // lands on is worth reading off the log on a device: a separation model on
    // CPU only is many times slower.
    configuration.computeUnits = MLComputeUnitsAll;
    MLModel *model = [MLModel modelWithContentsOfURL:modelURL
                                       configuration:configuration error:&error];
    if (model == nil) {
        YTKACEDebugLog(@"stem", @"model load failed: %@",
            error.localizedDescription ?: @"unknown");
        return YTKACELocalized(@"The audio tools could not be loaded.");
    }
    YTKACEDebugLog(@"stem", @"model loaded in %.2fs footprint %lluMB -> %lluMB",
        CFAbsoluteTimeGetCurrent() - loadStarted, beforeModel >> 20,
        YTKACEStemFootprint() >> 20);

    // What the package says about itself, rather than what this file hopes: the
    // two packages agree on the shape and the names but not on the type of the
    // features, fp16 in the lighter one and fp32 in the exact one.
    MLModelDescription *described = model.modelDescription;
    MLMultiArrayConstraint *constraint =
        described.inputDescriptionsByName[YTKACEStemInputName].multiArrayConstraint;
    MLFeatureDescription *answered = described.outputDescriptionsByName[YTKACEStemOutputName];
    if (constraint == nil || answered.multiArrayConstraint == nil ||
        constraint.shape.count != 4 ||
        constraint.shape[1].unsignedLongValue != YTKACEStemPlanes ||
        constraint.shape[2].unsignedLongValue != YTKACEStemBins ||
        constraint.shape[3].unsignedLongValue != YTKACEStemFrames) {
        YTKACEDebugLog(@"stem", @"this model takes %@ shaped %@ and gives %@, "
            @"not a %zu x %zu x %zu spectrogram",
            described.inputDescriptionsByName.allKeys, constraint.shape,
            described.outputDescriptionsByName.allKeys, YTKACEStemPlanes,
            YTKACEStemBins, YTKACEStemFrames);
        return YTKACELocalized(@"The audio tools could not be loaded.");
    }
    const MLMultiArrayDataType featureType = constraint.dataType;
    const BOOL inputHalf = featureType == MLMultiArrayDataTypeFloat16;
    if (!inputHalf && featureType != MLMultiArrayDataTypeFloat32) {
        YTKACEDebugLog(@"stem", @"the model's input is of type %ld", (long)featureType);
        return YTKACELocalized(@"The audio tools could not be loaded.");
    }

    MLMultiArray *feature = [[MLMultiArray alloc]
        initWithShape:@[ @1, @(YTKACEStemPlanes), @(YTKACEStemBins), @(YTKACEStemFrames) ]
             dataType:featureType error:&error];
    if (feature == nil || feature.strides.count != 4) {
        YTKACEDebugLog(@"stem", @"no room for the model's input: %@",
            error.localizedDescription ?: @"unknown");
        return YTKACELocalized(@"There wasn't enough memory to separate this audio.");
    }
    // The packing is [plane][bin][frame], which is what the strides say for a
    // fresh array; they are read rather than assumed, so a change in how CoreML
    // lays one out can't quietly scramble the sound.
    const NSInteger inPlane = feature.strides[1].integerValue;
    const NSInteger inBin = feature.strides[2].integerValue;
    const NSInteger inFrame = feature.strides[3].integerValue;
    if (inPlane <= 0 || inBin <= 0 || inFrame <= 0) {
        YTKACEDebugLog(@"stem", @"the model's input is laid out as %@", feature.strides);
        return YTKACELocalized(@"The audio could not be separated.");
    }
    const size_t inUnit = inputHalf ? sizeof(uint16_t) : sizeof(float);

    const double ratio = YTKACEStemRate / reading.sampleRate;
    const long long scaled = llround((double)source.file.length * ratio);
    const size_t expected = scaled > 0 ? (size_t)scaled : 1;
    const size_t chunkLimit = expected / YTKACEStemStride + 8;

    NSString *failure = nil;
    size_t written = 0;
    size_t gathered = 0;
    size_t chunk = 0;
    double reported = -1.0;
    double inference = 0.0;
    unsigned long long peak = beforeModel;
    const CFAbsoluteTime runStarted = CFAbsoluteTimeGetCurrent();

    // A pool a chunk: each one makes a fresh provider and a fresh output array,
    // and thirty megabytes of those left lying about is how this kills YouTube.
    while (failure == nil) @autoreleasepool {
        if (cancelled != nil && cancelled()) {
            *stopped = YES;
            break;
        }
        if (chunk >= chunkLimit) {
            // The input should have run out long before this. Stopping beats
            // writing a file that grows until the disk is full.
            YTKACEDebugLog(@"stem", @"gave up after %zu chunks for %zu frames",
                chunk, expected);
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        // Chunk n holds the song from n * stride to n * stride + chunk. The
        // first one starts on the first sample, and each one after it keeps the
        // quarter it shares with the one before and reads the rest.
        if (chunk == 0) {
            gathered += YTKACEStemPull(&source, work.chunk[0] + YTKACEStemPad,
                work.chunk[1] + YTKACEStemPad, YTKACEStemChunk);
        } else {
            for (size_t channel = 0; channel < 2; channel++) {
                memmove(work.chunk[channel] + YTKACEStemPad,
                        work.chunk[channel] + YTKACEStemPad + YTKACEStemStride,
                        YTKACEStemOverlap * sizeof(float));
            }
            gathered += YTKACEStemPull(&source,
                work.chunk[0] + YTKACEStemPad + YTKACEStemOverlap,
                work.chunk[1] + YTKACEStemPad + YTKACEStemOverlap, YTKACEStemStride);
        }
        if (source.failure != nil) {
            YTKACEDebugLog(@"stem", @"read failed: %@",
                source.failure.localizedDescription ?: @"unknown");
            failure = YTKACELocalized(@"This audio could not be read.");
            break;
        }
        YTKACEStemReflect(work.chunk[0]);
        YTKACEStemReflect(work.chunk[1]);
        // How loud this chunk of the mix is, for the all-zeros check below: a
        // model that answers silence is only worth noticing where the song
        // wasn't silent already.
        float mixPeak = 0.0f;
        for (size_t channel = 0; channel < 2; channel++) {
            float side = 0.0f;
            vDSP_maxmgv(work.chunk[channel] + YTKACEStemPad, 1, &side,
                        (vDSP_Length)YTKACEStemChunk);
            if (side > mixPeak) mixPeak = side;
        }

        YTKACEStemWork *working = &work;
        __block BOOL fits = YES;
        [feature getMutableBytesWithHandler:^(void *bytes, NSInteger size,
                                              NSArray<NSNumber *> *strides) {
            (void)strides;
            const size_t need = YTKACEStemReach(YTKACEStemPlanes, (size_t)inPlane,
                                                (size_t)inBin, (size_t)inFrame) * inUnit;
            if (size < 0 || (size_t)size < need) {
                fits = NO;
                return;
            }
            YTKACEStemAnalyse(working, bytes, inputHalf, (size_t)inPlane,
                              (size_t)inBin, (size_t)inFrame);
        }];
        if (!fits) {
            YTKACEDebugLog(@"stem", @"the model's input is smaller than its own strides");
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }

        const CFAbsoluteTime predictStarted = CFAbsoluteTimeGetCurrent();
        MLDictionaryFeatureProvider *provider = [[MLDictionaryFeatureProvider alloc]
            initWithDictionary:@{ YTKACEStemInputName: feature } error:&error];
        id<MLFeatureProvider> result = provider != nil
            ? [model predictionFromFeatures:provider error:&error] : nil;
        MLMultiArray *predicted =
            [result featureValueForName:YTKACEStemOutputName].multiArrayValue;
        if (predicted == nil) {
            YTKACEDebugLog(@"stem", @"the model gave nothing back: %@",
                error.localizedDescription ?: @"unknown");
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        const CFAbsoluteTime predictEnded = CFAbsoluteTimeGetCurrent();
        inference += predictEnded - predictStarted;
        const BOOL outputHalf = predicted.dataType == MLMultiArrayDataTypeFloat16;
        if ((!outputHalf && predicted.dataType != MLMultiArrayDataTypeFloat32) ||
            predicted.strides.count != 4 ||
            predicted.count !=
                (NSInteger)(YTKACEStemOutPlanes * YTKACEStemBins * YTKACEStemFrames)) {
            YTKACEDebugLog(@"stem", @"the model's output is shaped %@ of type %ld",
                predicted.shape, (long)predicted.dataType);
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        const NSInteger outPlane = predicted.strides[1].integerValue;
        const NSInteger outBin = predicted.strides[2].integerValue;
        const NSInteger outFrame = predicted.strides[3].integerValue;
        if (outPlane <= 0 || outBin <= 0 || outFrame <= 0) {
            YTKACEDebugLog(@"stem", @"the model's output is laid out as %@",
                predicted.strides);
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        const size_t outUnit = outputHalf ? sizeof(uint16_t) : sizeof(float);
        [predicted getBytesWithHandler:^(const void *bytes, NSInteger size) {
            const size_t need = YTKACEStemReach(YTKACEStemOutPlanes, (size_t)outPlane,
                                                (size_t)outBin, (size_t)outFrame) * outUnit;
            if (size < 0 || (size_t)size < need) {
                fits = NO;
                return;
            }
            YTKACEStemSynthesise(working, bytes, outputHalf, (size_t)outPlane,
                                 (size_t)outBin, (size_t)outFrame, parts, partCount);
        }];
        if (!fits) {
            YTKACEDebugLog(@"stem", @"the model's output is smaller than its own strides");
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        float rebuiltPeak = 0.0f;
        for (size_t channel = 0; channel < 2; channel++) {
            float side = 0.0f;
            vDSP_maxmgv(work.sum[channel] + YTKACEStemPad, 1, &side,
                        (vDSP_Length)YTKACEStemChunk);
            if (side > rebuiltPeak) rebuiltPeak = side;
        }
        if (mixPeak > YTKACEStemAudible && rebuiltPeak < YTKACEStemSilent) {
            // The fp16 package does this in Apple's simulator, and nobody has
            // said whether a device joins in. Writing eleven minutes of silence
            // and calling it a stem would be worse than stopping here.
            YTKACEDebugLog(@"stem", @"chunk %zu came back silent: mix %.6f rebuilt %.9f, "
                @"%@ model, %@ features", chunk + 1, (double)mixPeak, (double)rebuiltPeak,
                YTKACEStemModelUsesExact() ? @"exact" : @"light",
                outputHalf ? @"fp16" : @"fp32");
            // Named the way the switch itself is, so the person is not left
            // hunting for it: Downloads > Accurate Model (2x Size).
            failure = YTKACEStemModelUsesExact()
                ? YTKACELocalized(@"The audio could not be separated.")
                : YTKACELocalized(@"The audio tools gave back only silence on this "
                                  @"iPhone. Turn on Accurate Model in settings and "
                                  @"try again.");
            break;
        }
        const unsigned long long footprint = YTKACEStemFootprint();
        if (footprint > peak) peak = footprint;
        YTKACEDebugLog(@"stem", @"chunk %zu model %.2fs transforms %.2fs footprint %lluMB",
            chunk + 1, predictEnded - predictStarted,
            CFAbsoluteTimeGetCurrent() - predictEnded, footprint >> 20);

        if (cancelled != nil && cancelled()) {
            *stopped = YES;
            break;
        }
        // This chunk settles the song from its own start up to where the next
        // one begins - a stride of it - and the last chunk settles all of
        // itself, because nothing else is coming. Past the end of the file the
        // chunk is silence the mix never had, and none of that is written.
        const size_t settling = source.spent ? YTKACEStemChunk : YTKACEStemStride;
        const size_t waiting = gathered > written ? gathered - written : 0;
        const size_t emit = MIN(settling, waiting);
        const BOOL blending = chunk > 0;
        size_t done = 0;
        const float low = -1.0f;
        const float high = 1.0f;
        while (done < emit) {
            const size_t take = MIN(emit - done, YTKACEStemWriteChunk);
            piece.frameLength = (AVAudioFrameCount)take;
            float *const *planes = piece.floatChannelData;
            for (size_t channel = 0; channel < 2; channel++) {
                const float *rebuilt = work.sum[channel] + YTKACEStemPad + done;
                const float *held = work.carry[channel];
                float *destination = planes[channel];
                for (size_t index = 0; index < take; index++) {
                    const size_t at = done + index;
                    if (!blending || at >= YTKACEStemOverlap) {
                        // Only this chunk reaches here, so dividing the
                        // crossfade by its own weight gives the sample back.
                        destination[index] = rebuilt[index];
                        continue;
                    }
                    // The quarter two chunks share: each one's triangle over
                    // the sum of both, which is the same as a straight fade
                    // from the chunk before into this one.
                    const float mine = YTKACEStemWeight(at);
                    const float theirs = YTKACEStemWeight(at + YTKACEStemStride);
                    destination[index] = (mine * rebuilt[index] + held[at]) / (mine + theirs);
                }
                // The rebuild can land a hair outside the range, and an encoder
                // handed that is better given a clean edge.
                vDSP_vclip(destination, 1, &low, &high, destination, 1,
                           (vDSP_Length)take);
            }
            NSError *writeError = nil;
            if (![writer writeFromBuffer:piece error:&writeError]) {
                YTKACEDebugLog(@"stem", @"write failed: %@",
                    writeError.localizedDescription ?: @"unknown");
                failure = YTKACELocalized(@"The separated audio could not be saved.");
                break;
            }
            done += take;
        }
        if (failure != nil) break;
        written += done;
        if (!source.spent) {
            // The quarter this chunk shares with the next one, weighted and put
            // aside for it. It has to be taken before the next rebuild writes
            // over `sum`, and after the write above has read the quarter the
            // chunk before left here.
            for (size_t channel = 0; channel < 2; channel++) {
                const float *tail =
                    work.sum[channel] + YTKACEStemPad + YTKACEStemStride;
                float *held = work.carry[channel];
                for (size_t index = 0; index < YTKACEStemOverlap; index++) {
                    held[index] = YTKACEStemWeight(index + YTKACEStemStride) * tail[index];
                }
            }
        }
        chunk++;

        if (progress != nil) {
            const double share = MIN(1.0, (double)written / (double)expected);
            const double fraction = base + (1.0 - base) * share;
            if (fraction - reported >= 0.01 || fraction >= 1.0) {
                reported = fraction;
                dispatch_async(dispatch_get_main_queue(), ^{ progress(fraction); });
            }
        }
        if (source.spent && written >= gathered) break;
    }

    // Let the model go before the file is finished: it is the largest thing
    // here by far, and nothing below needs it.
    model = nil;
    feature = nil;
    YTKACEDebugLog(@"stem",
        @"kind %ld: %zu frames of %zu in %zu chunks, %.1fs of model in %.1fs, peak %lluMB",
        (long)kind, written, expected, chunk, inference,
        CFAbsoluteTimeGetCurrent() - runStarted, peak >> 20);
    // AVAudioFile has no -close before iOS 18; letting the last reference go is
    // what finishes the file, and the caller moves it as soon as this returns.
    writer = nil;
    piece = nil;
    if (failure == nil && !*stopped && written == 0) {
        failure = YTKACELocalized(@"This audio could not be read.");
    }
    return failure;
}

#pragma mark - The way in

BOOL YTKACEStemSeparationAvailable(void) {
    // The lighter package's features are real fp16, which MLMultiArray only
    // speaks from iOS 16, and both packages are spec version 8, which is the
    // same line.
    if (@available(iOS 16.0, *)) return YES;
    return NO;
}

void YTKACESeparateStem(NSURL *input, NSURL *output, YTKACEStemKind kind,
                        void (^progress)(double fraction),
                        BOOL (^cancelled)(void),
                        void (^completion)(BOOL saved, NSString *error)) {
    // Always a turn later, never inside the caller's own frame.
    void (^answer)(BOOL, NSString *) = ^(BOOL saved, NSString *message) {
        if (completion == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(saved, message); });
    };
    if (!YTKACEStemSeparationAvailable()) {
        answer(NO, YTKACELocalized(@"Separating audio needs iOS 16 or later."));
        return;
    }
    if (input == nil || output == nil) {
        answer(NO, YTKACELocalized(@"This audio could not be read."));
        return;
    }
    bool idle = false;
    if (!YTKACEStemBusy.compare_exchange_strong(idle, true)) {
        answer(NO, YTKACELocalized(@"One song at a time. Wait for the first one to finish."));
        return;
    }
    void (^settle)(BOOL, NSString *) = ^(BOOL saved, NSString *message) {
        YTKACEStemBusy.store(false);
        answer(saved, message);
    };

    void (^separate)(double) = ^(double base) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
            NSString *failure = nil;
            BOOL stopped = NO;
            if (@available(iOS 16.0, *)) {
                // Everything is let go of inside the pool, which finishes the
                // new file before the caller is told about it.
                @autoreleasepool {
                    failure = YTKACEStemRun(input, output, kind, base, progress,
                                            cancelled, &stopped);
                }
            } else {
                failure = YTKACELocalized(@"Separating audio needs iOS 16 or later.");
            }
            if (failure != nil || stopped) {
                [NSFileManager.defaultManager removeItemAtURL:output error:nil];
            }
            YTKACEDebugLog(@"stem", @"separated kind=%ld elapsed=%.1fs stopped=%d error=%@",
                (long)kind, CFAbsoluteTimeGetCurrent() - started, stopped ? 1 : 0,
                failure ?: @"none");
            // A stop the caller asked for isn't something to show it as a
            // failure.
            settle(failure == nil && !stopped, stopped ? nil : failure);
        });
    };

    // The model isn't shipped with the tweak. Asking for it and fetching it are
    // done on the main queue, which is where the fetch reports from.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (YTKACEStemModelReady()) {
            separate(0.0);
            return;
        }
        YTKACEFetchStemModel(^(double fraction) {
            if (progress == nil) return;
            const double clamped = isfinite(fraction) ? MIN(MAX(fraction, 0.0), 1.0) : 0.0;
            progress(clamped * YTKACEStemFetchShare);
        }, ^(BOOL ready, NSString *error) {
            if (!ready) {
                settle(NO, error.length != 0 ? error
                    : YTKACELocalized(@"The audio tools could not be loaded."));
                return;
            }
            // Cancelling doesn't stop the fetch, which has no way to be
            // stopped, but it does stop the separation from starting.
            if (cancelled != nil && cancelled()) {
                settle(NO, nil);
                return;
            }
            separate(YTKACEStemFetchShare);
        });
    });
}
