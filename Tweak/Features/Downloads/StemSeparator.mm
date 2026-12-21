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

// The model (UVR-MDX-NET-Inst_HQ_3, converted to CoreML) is only the learned
// core: the spectrogram it eats and the one it gives back are made out here.
// Every number below is part of the contract it was traced with, so a change to
// any of them doesn't fail loudly - it quietly ruins the sound or swaps the two
// stems. n_fft is 6144 = 3 * 2^11.
static const size_t YTKACEStemFFT = 6144;
static const size_t YTKACEStemHop = 1024;
// n_fft/2 bins: the Nyquist bin is dropped, and the same number happens to be
// the padding each end of a frame needs.
static const size_t YTKACEStemBins = YTKACEStemFFT / 2;
static const size_t YTKACEStemPad = YTKACEStemFFT / 2;
static const size_t YTKACEStemFrames = 256;             // dim_t
static const size_t YTKACEStemPlanes = 4;               // L_re, L_im, R_re, R_im
static const double YTKACEStemRate = 44100.0;

// A chunk is hop * (dim_t - 1) samples, not hop * dim_t: with the centred
// padding a run of L samples gives L/hop + 1 frames, so 261120 is what comes to
// the 256 frames the model's shape asks for. 262144 would give 257.
static const size_t YTKACEStemChunk = YTKACEStemHop * (YTKACEStemFrames - 1);
// The first and last n_fft/2 samples a chunk rebuilds sit against its own edge,
// where neither the window sum nor the model's view of the sound is whole, so
// each chunk keeps its middle and the chunks overlap by twice the padding.
static const size_t YTKACEStemKeep = YTKACEStemChunk - 2 * YTKACEStemPad;
// A chunk is held with the centred padding around it, which is also exactly how
// far the last frame reaches: 255 * 1024 + 6144.
static const size_t YTKACEStemSpan = YTKACEStemChunk + 2 * YTKACEStemPad;
// Where this chunk's own first kept sample sits in that buffer: once for the
// centred padding, once for the half chunk that belongs to the chunk before.
static const size_t YTKACEStemHead = 2 * YTKACEStemPad;

// A periodic Hann window squared and summed every hop is flat, at 3/8 of the
// window count: 6144/1024 = 6 windows, 6 * 0.375 = 2.25. Dividing the
// overlap-add by it is what makes the rebuild exact.
static const float YTKACEStemCola = (float)(YTKACEStemFFT / YTKACEStemHop) * 0.375f;

// Fetching the model, when it has to happen at all, is the first fifth of what
// the caller shows.
static const double YTKACEStemFetchShare = 0.2;
// Frames read from the file and handed to the writer at a time.
static const AVAudioFrameCount YTKACEStemReadChunk = 16384;
static const size_t YTKACEStemWriteChunk = 32768;

// One at a time. The buffers and the model are large and this runs inside
// YouTube's own process, where a second run is what gets the whole app stopped.
static std::atomic<bool> YTKACEStemBusy(false);

#pragma mark - Half precision

// The model's input and output are real fp16, and whether the C _Float16 type
// is usable here isn't something this build can check, so halves are carried as
// uint16_t and converted by hand. Both directions are IEEE 754 binary16 with
// round-to-nearest-even, checked against a reference over every one of the
// 65536 half patterns and a spread of floats.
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
    float *analysis = nullptr;                // n_fft: the window, halved
    float *synthesis = nullptr;               // n_fft: the window, scaled down
    float *frame = nullptr;                   // n_fft: one frame at a time
    float *dft[4] = { nullptr, nullptr, nullptr, nullptr };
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
        const size_t floats = 4 * YTKACEStemSpan + 7 * YTKACEStemFFT;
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
        analysis = cursor;
        cursor += YTKACEStemFFT;
        synthesis = cursor;
        cursor += YTKACEStemFFT;
        frame = cursor;
        cursor += YTKACEStemFFT;
        // The four DFT vectors only carry n_fft/2 values each, but the guide
        // says all four must be at least as long as the setup's length, so
        // they are: 24 KB apiece against a chance of writing past the end.
        for (size_t index = 0; index < 4; index++) {
            dft[index] = cursor;
            cursor += YTKACEStemFFT;
        }

        // vDSP_hann_window with vDSP_HANN_DENORM is documented as
        // C[n] = 0.5 * (1 - cos(2*pi*n/N)), with N in the denominator, which is
        // the periodic window the model was traced with (the symmetric one
        // divides by N-1).
        vDSP_hann_window(analysis, (vDSP_Length)YTKACEStemFFT, vDSP_HANN_DENORM);
        // The rebuild divides by n_fft, for vDSP's reverse scale, and by the
        // flat sum of squared windows. Folding both into the synthesis window
        // costs nothing, since the frames are windowed anyway.
        float scale = 1.0f / ((float)YTKACEStemFFT * YTKACEStemCola);
        vDSP_vsmul(analysis, 1, &scale, synthesis, 1, (vDSP_Length)YTKACEStemFFT);
        // vDSP's forward real DFT comes out twice the mathematical transform
        // ("In the forward direction, the scale is 2"), and the model was traced
        // on an unnormalized torch.stft, which scales by nothing. Halving the
        // analysis window undoes it before the transform instead of after,
        // which is 6144 multiplies a frame rather than 6144 on the bins.
        scale = 0.5f;
        vDSP_vsmul(analysis, 1, &scale, analysis, 1, (vDSP_Length)YTKACEStemFFT);

        // 6144 is 3 * 2^11, so it is one of the f * 2^n lengths (f of 1, 3, 5 or
        // 15) this setup takes. vDSP_create_fftsetup would not have it: that one
        // is powers of two only.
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

// Writes the chunk's spectra into the model's input. The halving of vDSP's
// forward scale is already in the analysis window.
static void YTKACEStemAnalyse(YTKACEStemWork *work, uint16_t *values,
                              size_t planeStride, size_t binStride,
                              size_t frameStride) {
    DSPSplitComplex packed = { work->dft[0], work->dft[1] };
    DSPSplitComplex spectrum = { work->dft[2], work->dft[3] };
    for (size_t frame = 0; frame < YTKACEStemFrames; frame++) {
        for (size_t channel = 0; channel < 2; channel++) {
            const float *samples = work->chunk[channel] + frame * YTKACEStemHop;
            vDSP_vmul(samples, 1, work->analysis, 1, work->frame, 1,
                      (vDSP_Length)YTKACEStemFFT);
            // Even samples to the real side, odd to the imaginary: the packing
            // the real-to-complex DFT reads its input in.
            vDSP_ctoz((const DSPComplex *)work->frame, 2, &packed, 1,
                      (vDSP_Length)(YTKACEStemFFT / 2));
            vDSP_DFT_Execute(work->forward, packed.realp, packed.imagp,
                             spectrum.realp, spectrum.imagp);
            uint16_t *re = values + (2 * channel) * planeStride + frame * frameStride;
            uint16_t *im = values + (2 * channel + 1) * planeStride + frame * frameStride;
            // The output's first slot holds the two real bins together: DC in
            // the real part, Nyquist in the imaginary one. The model has no
            // Nyquist bin, and DC has no imaginary part to give.
            re[0] = YTKACEStemHalfFromFloat(spectrum.realp[0]);
            im[0] = 0;
            for (size_t bin = 1; bin < YTKACEStemBins; bin++) {
                re[bin * binStride] = YTKACEStemHalfFromFloat(spectrum.realp[bin]);
                im[bin * binStride] = YTKACEStemHalfFromFloat(spectrum.imagp[bin]);
            }
        }
    }
}

// Turns the model's spectra back into sound, overlap-added into `sum`.
static void YTKACEStemSynthesise(YTKACEStemWork *work, const uint16_t *values,
                                 size_t planeStride, size_t binStride,
                                 size_t frameStride) {
    memset(work->sum[0], 0, YTKACEStemSpan * sizeof(float));
    memset(work->sum[1], 0, YTKACEStemSpan * sizeof(float));
    // The same two pairs as the analysis, in the same places: the even and odd
    // samples in the first, the bins in the second.
    DSPSplitComplex packed = { work->dft[0], work->dft[1] };
    DSPSplitComplex spectrum = { work->dft[2], work->dft[3] };
    for (size_t frame = 0; frame < YTKACEStemFrames; frame++) {
        for (size_t channel = 0; channel < 2; channel++) {
            const uint16_t *re =
                values + (2 * channel) * planeStride + frame * frameStride;
            const uint16_t *im =
                values + (2 * channel + 1) * planeStride + frame * frameStride;
            spectrum.realp[0] = YTKACEStemFloatFromHalf(re[0]);
            // The slot the forward transform put Nyquist in. The model doesn't
            // predict that bin, and the reference loop fills it with zero.
            spectrum.imagp[0] = 0.0f;
            for (size_t bin = 1; bin < YTKACEStemBins; bin++) {
                spectrum.realp[bin] = YTKACEStemFloatFromHalf(re[bin * binStride]);
                spectrum.imagp[bin] = YTKACEStemFloatFromHalf(im[bin * binStride]);
            }
            vDSP_DFT_Execute(work->inverse, spectrum.realp, spectrum.imagp,
                             packed.realp, packed.imagp);
            vDSP_ztoc(&packed, 1, (DSPComplex *)work->frame, 2,
                      (vDSP_Length)(YTKACEStemFFT / 2));
            // D = A * B + C with C and D the same run of samples: window the
            // frame and add it where it belongs. The 1/n_fft the reverse
            // transform needs and the window sum are both in `synthesis`.
            float *out = work->sum[channel] + frame * YTKACEStemHop;
            vDSP_vma(work->frame, 1, work->synthesis, 1, out, 1, out, 1,
                     (vDSP_Length)YTKACEStemFFT);
        }
    }
}

#pragma mark - The separation

// Runs the whole thing on the calling thread and answers nil, or a line to show
// the person. `stopped` is set when the caller asked for it to stop.
API_AVAILABLE(ios(16.0))
static NSString *YTKACEStemRun(NSURL *input, NSURL *output, YTKACEStemKind kind,
                               double base, void (^progress)(double fraction),
                               BOOL (^cancelled)(void), BOOL *stopped) {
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
    if (piece == nil || piece.floatChannelData == NULL) {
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

    MLMultiArray *feature = [[MLMultiArray alloc]
        initWithShape:@[ @1, @(YTKACEStemPlanes), @(YTKACEStemBins), @(YTKACEStemFrames) ]
             dataType:MLMultiArrayDataTypeFloat16 error:&error];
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

    const double ratio = YTKACEStemRate / reading.sampleRate;
    const long long scaled = llround((double)source.file.length * ratio);
    const size_t expected = scaled > 0 ? (size_t)scaled : 1;
    const size_t rounds = expected / YTKACEStemKeep + 8;

    NSString *failure = nil;
    size_t written = 0;
    size_t gathered = 0;
    size_t round = 0;
    double reported = -1.0;
    double inference = 0.0;
    unsigned long long peak = beforeModel;
    const CFAbsoluteTime runStarted = CFAbsoluteTimeGetCurrent();

    // A pool a chunk: each one makes a fresh provider and a fresh output array,
    // and six megabytes of those left lying about is how this kills YouTube.
    while (failure == nil) @autoreleasepool {
        if (cancelled != nil && cancelled()) {
            *stopped = YES;
            break;
        }
        if (round == 0) {
            // The mix starts half a frame in, so the model's first frame is
            // centred on its first sample. The buffer was calloc'd, so the
            // silence in front of it is already there.
            gathered += YTKACEStemPull(&source, work.chunk[0] + YTKACEStemHead,
                work.chunk[1] + YTKACEStemHead, YTKACEStemChunk - YTKACEStemPad);
        } else {
            // Slide on by what was kept: the tail the last chunk couldn't use
            // comes round again as this one's head.
            const size_t carried = YTKACEStemChunk - YTKACEStemKeep;
            for (size_t channel = 0; channel < 2; channel++) {
                memmove(work.chunk[channel] + YTKACEStemPad,
                        work.chunk[channel] + YTKACEStemPad + YTKACEStemKeep,
                        carried * sizeof(float));
            }
            gathered += YTKACEStemPull(&source,
                work.chunk[0] + YTKACEStemPad + carried,
                work.chunk[1] + YTKACEStemPad + carried, YTKACEStemKeep);
        }
        if (source.failure != nil) {
            YTKACEDebugLog(@"stem", @"read failed: %@",
                source.failure.localizedDescription ?: @"unknown");
            failure = YTKACELocalized(@"This audio could not be read.");
            break;
        }
        if (++round > rounds) {
            // The input should have run out long before this. Stopping beats
            // writing a file that grows until the disk is full.
            YTKACEDebugLog(@"stem", @"gave up after %zu chunks for %zu frames",
                round, expected);
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        YTKACEStemReflect(work.chunk[0]);
        YTKACEStemReflect(work.chunk[1]);

        YTKACEStemWork *working = &work;
        [feature getMutableBytesWithHandler:^(void *bytes, NSInteger size,
                                              NSArray<NSNumber *> *strides) {
            (void)size;
            (void)strides;
            YTKACEStemAnalyse(working, (uint16_t *)bytes, (size_t)inPlane,
                              (size_t)inBin, (size_t)inFrame);
        }];

        const CFAbsoluteTime predictStarted = CFAbsoluteTimeGetCurrent();
        MLDictionaryFeatureProvider *provider = [[MLDictionaryFeatureProvider alloc]
            initWithDictionary:@{ @"input": feature } error:&error];
        id<MLFeatureProvider> result = provider != nil
            ? [model predictionFromFeatures:provider error:&error] : nil;
        MLMultiArray *predicted = [result featureValueForName:@"output"].multiArrayValue;
        if (predicted == nil) {
            YTKACEDebugLog(@"stem", @"the model gave nothing back: %@",
                error.localizedDescription ?: @"unknown");
            failure = YTKACELocalized(@"The audio could not be separated.");
            break;
        }
        const CFAbsoluteTime predictEnded = CFAbsoluteTimeGetCurrent();
        inference += predictEnded - predictStarted;
        if (predicted.dataType != MLMultiArrayDataTypeFloat16 ||
            predicted.strides.count != 4 ||
            predicted.count != (NSInteger)(YTKACEStemPlanes * YTKACEStemBins * YTKACEStemFrames)) {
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
        [predicted getBytesWithHandler:^(const void *bytes, NSInteger size) {
            (void)size;
            YTKACEStemSynthesise(working, (const uint16_t *)bytes, (size_t)outPlane,
                                 (size_t)outBin, (size_t)outFrame);
        }];
        const unsigned long long footprint = YTKACEStemFootprint();
        if (footprint > peak) peak = footprint;
        YTKACEDebugLog(@"stem", @"chunk %zu model %.2fs transforms %.2fs footprint %lluMB",
            round, predictEnded - predictStarted,
            CFAbsoluteTimeGetCurrent() - predictEnded, footprint >> 20);

        if (cancelled != nil && cancelled()) {
            *stopped = YES;
            break;
        }
        // What is left of the file that hasn't been written yet. Past the end
        // the chunk is silence the mix never had, and none of it is written.
        const size_t waiting = gathered > written ? gathered - written : 0;
        size_t left = MIN(YTKACEStemKeep, waiting);
        size_t done = 0;
        const float low = -1.0f;
        const float high = 1.0f;
        while (left > 0) {
            const size_t take = MIN(left, YTKACEStemWriteChunk);
            piece.frameLength = (AVAudioFrameCount)take;
            float *const *planes = piece.floatChannelData;
            for (size_t channel = 0; channel < 2; channel++) {
                const float *backing =
                    work.sum[channel] + YTKACEStemHead + done;
                float *destination = planes[channel];
                if (kind == YTKACEStemVocals) {
                    // The model predicts the backing, and it comes back in step
                    // with the mix, so the voice is simply what the mix has
                    // over it. vDSP_vsub takes the vector away from the one
                    // after it: this is mix - backing, not the other way about.
                    vDSP_vsub(backing, 1, work.chunk[channel] + YTKACEStemHead + done,
                              1, destination, 1, (vDSP_Length)take);
                } else {
                    memcpy(destination, backing, take * sizeof(float));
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
            left -= take;
        }
        if (failure != nil) break;
        written += done;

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
        @"%@ %zu frames of %zu in %zu chunks, %.1fs of model in %.1fs, peak %lluMB",
        kind == YTKACEStemVocals ? @"voice" : @"backing", written, expected, round,
        inference, CFAbsoluteTimeGetCurrent() - runStarted, peak >> 20);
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
    // The model's input and output are real fp16, and MLMultiArray only speaks
    // that from iOS 16.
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
