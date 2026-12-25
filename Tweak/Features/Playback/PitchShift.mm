// Pitch: moves the sound up or down in semitones while the speed stays.
//
// YouTube's player (HAM) hands compressed AAC or Opus straight to an
// AVSampleBufferAudioRenderer and lets it decode. To move that sound, each
// buffer is decoded here, run through Apple's AUNewTimePitch, and handed on as
// PCM stamped to stay in sync with the picture. The tweak's own AVPlayer items
// get the same unit through an audio-mix tap. "Pitch follows speed" needs no
// processing at all: the varispeed algorithm makes a faster speed sound higher.
//
// The decoded audio is also where the other effects (AudioEffects.h) run, so
// one decode serves them all: the voice-quieting goes in front of the pitch
// unit, everything from the equalizer on goes behind it. With no pitch to move,
// the pitch unit is skipped entirely and the decoded audio goes out as it is,
// so effects on their own cost nobody the phase vocoder's latency.
//
// Away from 1x the renderer stretches the sound as well, after the pitch unit
// has been over it, and two passes are heard most with both turned down. So
// while the speed moves the pitch the way it was asked to go, it's left to: the
// renderer plays at varispeed and the unit only makes up the difference.
//
// Shorts keep their own pitch. Every renderer is marked as a Short's or not
// when HAM makes it, so the next Shorts, loaded ahead of time, are right too.
#import "PitchShift.h"
#import "AudioEffects.h"
#import "YouTubeVolume.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <MediaToolbox/MediaToolbox.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <utility>
#include <vector>

NSString *const YTKACEPitchButtonKey = @"YTKACE.Preference.Player.PitchButton";
NSString *const YTKACEPitchSemitonesKey = @"YTKACE.Preference.Player.PitchSemitones";
NSString *const YTKACEPitchFollowsSpeedKey = @"YTKACE.Preference.Player.PitchFollowsSpeed";
NSString *const YTKACELibraryPitchKey = @"YTKACE.Preference.Library.PitchSemitones";
NSString *const YTKACEDownloadPitchKey = @"YTKACE.Preference.Downloads.PitchMode";
NSString *const YTKACEPitchDidChangeNotification = @"YTKACEPitchDidChangeNotification";

id YTKACESponsorActiveController(void);
double YTKACECurrentPlaybackRate(void);
BOOL YTKACEHoldSpeedActive(void);
BOOL YTKACEPlayerIsShorts(id player);
void YTKACEDownloadedFileEffects(NSURL *file, BOOL *equalizer, BOOL *reverb);

namespace {

// Frames per AudioUnitRender call; also the unit's MaximumFramesPerSlice.
const UInt32 YTKACEPitchSliceFrames = 4096;
const UInt32 YTKACEPitchMaxChannels = 8;
// Decoded audio YouTube's path keeps back, so the unit's reads never run the
// queue dry in the middle of a stream.
const UInt32 YTKACEPitchHoldBack = 4096;
// A tap must hand back as many frames as it got, so its unit gets this much
// silence as a head start instead of a hold-back.
const UInt32 YTKACEPitchTapCushion = 2048;
const UInt32 YTKACEPitchDecodeChunk = 4096;
// A buffer further than this from where the last one ended is a jump.
const double YTKACEPitchJumpLimit = 0.015;
// The decoder's input callback saying "nothing more in this buffer".
const OSStatus YTKACEPitchInputDrained = 0x79646F6E;

NSString *YTKACEPitchFourCC(UInt32 code) {
    char text[5] = {
        (char)((code >> 24) & 0xFF), (char)((code >> 16) & 0xFF),
        (char)((code >> 8) & 0xFF), (char)(code & 0xFF), 0,
    };
    for (int index = 0; index < 4; index++) {
        if (text[index] < 32 || text[index] > 126) text[index] = '?';
    }
    return [NSString stringWithFormat:@"'%s'", text];
}

AudioStreamBasicDescription YTKACEPitchFloatFormat(double sampleRate, UInt32 channels, bool interleaved) {
    AudioStreamBasicDescription format = {};
    format.mSampleRate = sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    AudioFormatFlags flags = kAudioFormatFlagsNativeFloatPacked;
    if (!interleaved) flags |= kAudioFormatFlagIsNonInterleaved;
    format.mFormatFlags = flags;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = channels;
    format.mBitsPerChannel = 32;
    format.mBytesPerFrame = (UInt32)sizeof(float) * (interleaved ? channels : 1u);
    format.mBytesPerPacket = format.mBytesPerFrame;
    return format;
}

AudioBufferList *YTKACEPitchBufferList(std::vector<uint8_t> &storage, UInt32 buffers) {
    const size_t bytes = offsetof(AudioBufferList, mBuffers) +
        sizeof(AudioBuffer) * std::max<UInt32>(buffers, 1);
    if (storage.size() < bytes) storage.resize(bytes);
    AudioBufferList *list = reinterpret_cast<AudioBufferList *>(storage.data());
    list->mNumberBuffers = buffers;
    return list;
}

void YTKACEPitchEnsurePlanes(std::vector<std::vector<float>> &planes, UInt32 channels, size_t frames) {
    if (planes.size() != channels) planes.resize(channels);
    for (std::vector<float> &plane : planes) {
        if (plane.size() < frames) plane.resize(frames);
    }
}

int32_t YTKACEPitchTimescale(double sampleRate) {
    const long long rounded = std::llround(sampleRate);
    return (int32_t)std::min<long long>(std::max<long long>(rounded, 1), INT32_MAX);
}

class UnfairLockGuard {
public:
    explicit UnfairLockGuard(os_unfair_lock *lock) : lock_(lock) { os_unfair_lock_lock(lock_); }
    ~UnfairLockGuard() { os_unfair_lock_unlock(lock_); }
    UnfairLockGuard(const UnfairLockGuard &) = delete;
    UnfairLockGuard &operator=(const UnfairLockGuard &) = delete;

private:
    os_unfair_lock *lock_;
};

// One queue per channel. Reads move a cursor; the live part slides back to
// the front only when an append needs the room.
class PlanarFifo {
public:
    void configure(UInt32 channels, size_t reserve) {
        planes_.assign(channels, std::vector<float>(reserve, 0.0f));
        read_ = 0;
        write_ = 0;
    }

    size_t count() const { return write_ - read_; }

    void clear() {
        read_ = 0;
        write_ = 0;
    }

    // A null source appends silence.
    void append(const float *const *source, size_t frames) {
        if (frames == 0 || planes_.empty()) return;
        makeRoom(frames);
        for (size_t channel = 0; channel < planes_.size(); channel++) {
            float *destination = planes_[channel].data() + write_;
            if (source != nullptr && source[channel] != nullptr) {
                memcpy(destination, source[channel], frames * sizeof(float));
            } else {
                memset(destination, 0, frames * sizeof(float));
            }
        }
        write_ += frames;
    }

    size_t read(float *const *destination, size_t channels, size_t frames) {
        const size_t available = std::min(frames, count());
        if (available > 0) {
            for (size_t channel = 0; channel < channels && channel < planes_.size(); channel++) {
                if (destination[channel] == nullptr) continue;
                memcpy(destination[channel], planes_[channel].data() + read_, available * sizeof(float));
            }
        }
        read_ += available;
        if (read_ == write_) clear();
        return available;
    }

private:
    void makeRoom(size_t frames) {
        const size_t capacity = planes_[0].size();
        if (write_ + frames <= capacity) return;
        const size_t live = count();
        if (read_ > 0) {
            for (std::vector<float> &plane : planes_) {
                memmove(plane.data(), plane.data() + read_, live * sizeof(float));
            }
            read_ = 0;
            write_ = live;
        }
        if (write_ + frames > capacity) {
            const size_t grown = std::max(capacity * 2, write_ + frames);
            for (std::vector<float> &plane : planes_) plane.resize(grown, 0.0f);
        }
    }

    std::vector<std::vector<float>> planes_;
    size_t read_ = 0;
    size_t write_ = 0;
};

OSStatus YTKACEPitchProvideInput(void *refCon,
                                 AudioUnitRenderActionFlags *actionFlags,
                                 const AudioTimeStamp *timeStamp,
                                 UInt32 bus,
                                 UInt32 frames,
                                 AudioBufferList *data);

// A streaming wrapper around AUNewTimePitch: push planar Float32 frames in,
// render the same stream back out shifted by the requested pitch.
//
// Timing: output frame n is the input frame n - latencyFrames - prerollFrames
// (the unit's latency plus the silence it was primed with), so a caller
// stamps output frame n at segmentStart + (n - latencyFrames - prerollFrames)
// / sampleRate. Frames that land before the segment start are warm-up.
class PitchProcessor {
public:
    PitchProcessor() = default;
    ~PitchProcessor() { tearDown(); }
    PitchProcessor(const PitchProcessor &) = delete;
    PitchProcessor &operator=(const PitchProcessor &) = delete;

    // `cushion` frames of silence go in ahead of every segment's audio.
    OSStatus setUp(double sampleRate, UInt32 channels, UInt32 cushion, size_t reserve) {
        tearDown();
        if (!(sampleRate > 0.0) || channels == 0 || channels > YTKACEPitchMaxChannels) {
            return kAudio_ParamError;
        }
        AudioComponentDescription description = {};
        description.componentType = kAudioUnitType_FormatConverter;
        description.componentSubType = kAudioUnitSubType_NewTimePitch;
        description.componentManufacturer = kAudioUnitManufacturer_Apple;
        AudioComponent component = AudioComponentFindNext(nullptr, &description);
        if (component == nullptr) return kAudioUnitErr_FailedInitialization;
        AudioUnit unit = nullptr;
        OSStatus status = AudioComponentInstanceNew(component, &unit);
        if (status != noErr || unit == nullptr) {
            return status != noErr ? status : kAudioUnitErr_FailedInitialization;
        }

        const AudioStreamBasicDescription format = YTKACEPitchFloatFormat(sampleRate, channels, false);
        const UInt32 maximumFrames = YTKACEPitchSliceFrames;
        AURenderCallbackStruct input = {};
        input.inputProc = YTKACEPitchProvideInput;
        input.inputProcRefCon = this;
        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                      &format, sizeof(format));
        if (status == noErr) {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                                          &format, sizeof(format));
        }
        if (status == noErr) {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                          &maximumFrames, sizeof(maximumFrames));
        }
        if (status == noErr) {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &input, sizeof(input));
        }
        if (status == noErr) status = AudioUnitInitialize(unit);
        if (status != noErr) {
            AudioComponentInstanceDispose(unit);
            return status;
        }

        // Rate stays 1: only the pitch moves.
        AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, 1.0f, 0);
        appliedCents_ = cents_.load(std::memory_order_relaxed);
        AudioUnitSetParameter(unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)appliedCents_, 0);
        Float64 latency = 0.0;
        UInt32 size = sizeof(latency);
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                 &latency, &size) != noErr ||
            !std::isfinite(latency) || latency < 0.0) {
            latency = 0.0;
        }

        unit_ = unit;
        channels_ = channels;
        cushion_ = cushion;
        latency_ = std::min(latency, 1.0);
        latencyFrames_ = (int64_t)std::llround(latency_ * sampleRate);
        fifo_.configure(channels, std::max<size_t>(reserve, YTKACEPitchSliceFrames));
        discard_.assign(channels, std::vector<float>(YTKACEPitchSliceFrames, 0.0f));
        scratch_.assign(channels, std::vector<float>());
        YTKACEPitchBufferList(listStorage_, channels);
        reset();
        return noErr;
    }

    void tearDown() {
        if (unit_ == nullptr) return;
        AudioUnitUninitialize(unit_);
        AudioComponentInstanceDispose(unit_);
        unit_ = nullptr;
    }

    bool ready() const { return unit_ != nullptr; }
    double latency() const { return latency_; }
    int64_t latencyFrames() const { return latencyFrames_; }
    int64_t framesOut() const { return framesOut_; }
    int64_t prerollFrames() const { return preroll_; }
    size_t queuedFrames() const { return fifo_.count(); }
    UInt32 underruns() const { return underruns_; }

    OSStatus takeError() {
        const OSStatus error = lastError_;
        lastError_ = noErr;
        return error;
    }

    // Any thread; the processing thread applies it at the next slice.
    void setSemitones(double semitones) {
        cents_.store(semitones * 100.0, std::memory_order_relaxed);
    }

    void reset() {
        if (unit_ != nullptr) AudioUnitReset(unit_, kAudioUnitScope_Global, 0);
        fifo_.clear();
        framesOut_ = 0;
        preroll_ = 0;
        underruns_ = 0;
        needsPrime_ = true;
        priming_ = false;
    }

    void push(const float *const *planes, UInt32 frames) {
        if (unit_ == nullptr || frames == 0) return;
        if (needsPrime_) prime();
        fifo_.append(planes, frames);
    }

    // Renders up to `frames`, but stops while no more than `holdBack` frames
    // are queued (0 renders all of them, padding with silence if it must).
    UInt32 render(float *const *planes, UInt32 frames, UInt32 holdBack) {
        if (unit_ == nullptr) return 0;
        if (needsPrime_) prime();
        UInt32 done = 0;
        while (done < frames) {
            UInt32 slice = std::min<UInt32>(frames - done, YTKACEPitchSliceFrames);
            if (holdBack > 0) {
                const size_t queued = fifo_.count();
                if (queued <= holdBack) break;
                slice = (UInt32)std::min<size_t>(slice, queued - holdBack);
            }
            renderSlice(planes, done, slice);
            done += slice;
        }
        return done;
    }

    // The unit asking for input, from inside AudioUnitRender.
    void fill(AudioBufferList *data, UInt32 frames) {
        if (data == nullptr) return;
        const UInt32 buffers = std::min<UInt32>(data->mNumberBuffers, channels_);
        float *planes[YTKACEPitchMaxChannels] = {};
        for (UInt32 channel = 0; channel < buffers; channel++) {
            AudioBuffer &buffer = data->mBuffers[channel];
            if (buffer.mData == nullptr) {
                if (scratch_[channel].size() < frames) scratch_[channel].resize(frames);
                buffer.mData = scratch_[channel].data();
            }
            buffer.mDataByteSize = (UInt32)(frames * sizeof(float));
            planes[channel] = static_cast<float *>(buffer.mData);
        }
        size_t filled = 0;
        if (priming_) {
            preroll_ += frames;
        } else {
            filled = fifo_.read(planes, buffers, frames);
            if (filled < frames) underruns_++;
        }
        if (filled < frames) {
            for (UInt32 channel = 0; channel < buffers; channel++) {
                memset(planes[channel] + filled, 0, (frames - filled) * sizeof(float));
            }
        }
    }

private:
    // Runs the unit on silence before a segment's first frame, so it reads
    // input at its steady pace from then on.
    void prime() {
        needsPrime_ = false;
        float *planes[YTKACEPitchMaxChannels] = {};
        for (UInt32 channel = 0; channel < channels_; channel++) planes[channel] = discard_[channel].data();
        UInt32 remaining = (UInt32)std::max<int64_t>(latencyFrames_, 512);
        priming_ = true;
        while (remaining > 0) {
            const UInt32 slice = std::min(remaining, YTKACEPitchSliceFrames);
            renderSlice(planes, 0, slice);
            remaining -= slice;
        }
        priming_ = false;
        if (cushion_ > 0) {
            fifo_.append(nullptr, cushion_);
            preroll_ += cushion_;
        }
    }

    void renderSlice(float *const *planes, UInt32 offset, UInt32 frames) {
        const double cents = cents_.load(std::memory_order_relaxed);
        if (cents != appliedCents_) {
            AudioUnitSetParameter(unit_, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0,
                                  (AudioUnitParameterValue)cents, 0);
            appliedCents_ = cents;
        }
        AudioBufferList *list = YTKACEPitchBufferList(listStorage_, channels_);
        for (UInt32 channel = 0; channel < channels_; channel++) {
            list->mBuffers[channel].mNumberChannels = 1;
            list->mBuffers[channel].mDataByteSize = (UInt32)(frames * sizeof(float));
            list->mBuffers[channel].mData = planes[channel] + offset;
        }
        AudioTimeStamp stamp = {};
        stamp.mSampleTime = (Float64)framesOut_;
        stamp.mFlags = kAudioTimeStampSampleTimeValid;
        AudioUnitRenderActionFlags flags = 0;
        const OSStatus status = AudioUnitRender(unit_, &flags, &stamp, 0, frames, list);
        for (UInt32 channel = 0; channel < channels_; channel++) {
            float *target = planes[channel] + offset;
            const void *rendered = list->mBuffers[channel].mData;
            if (status != noErr) {
                memset(target, 0, frames * sizeof(float));
            } else if (rendered != nullptr && rendered != target) {
                // The unit may answer with its own buffers.
                memcpy(target, rendered, frames * sizeof(float));
            }
        }
        if (status != noErr) lastError_ = status;
        framesOut_ += frames;
    }

    AudioUnit unit_ = nullptr;
    UInt32 channels_ = 0;
    UInt32 cushion_ = 0;
    double latency_ = 0.0;
    int64_t latencyFrames_ = 0;
    std::atomic<double> cents_{0.0};
    double appliedCents_ = 0.0;
    PlanarFifo fifo_;
    std::vector<std::vector<float>> discard_;
    std::vector<std::vector<float>> scratch_;
    std::vector<uint8_t> listStorage_;
    int64_t framesOut_ = 0;
    int64_t preroll_ = 0;
    UInt32 underruns_ = 0;
    OSStatus lastError_ = noErr;
    bool needsPrime_ = true;
    bool priming_ = false;
};

OSStatus YTKACEPitchProvideInput(void *refCon,
                                 AudioUnitRenderActionFlags *actionFlags,
                                 const AudioTimeStamp *timeStamp,
                                 UInt32 bus,
                                 UInt32 frames,
                                 AudioBufferList *data) {
    (void)actionFlags;
    (void)timeStamp;
    (void)bus;
    static_cast<PitchProcessor *>(refCon)->fill(data, frames);
    return noErr;
}

#pragma mark - YouTube's renderer

// Everything one of YouTube's audio renderers needs: its decoder, its pitch
// unit, its effects, and where the current run of continuous audio started.
struct RendererStream {
    RendererStream() = default;
    ~RendererStream() {
        if (converter != nullptr) AudioConverterDispose(converter);
        if (sourceFormat != nullptr) CFRelease(sourceFormat);
        if (outputFormat != nullptr) CFRelease(outputFormat);
    }
    RendererStream(const RendererStream &) = delete;
    RendererStream &operator=(const RendererStream &) = delete;

    // Enqueue comes on HAM's render thread, flushes from wherever.
    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    // Moves on every flush, so audio made before one is never enqueued after.
    std::atomic<uint32_t> generation{0};

    CMFormatDescriptionRef sourceFormat = nullptr;
    AudioConverterRef converter = nullptr;
    bool sourceIsPCM = false;
    // No decoder or unit for this format: its buffers go through untouched.
    bool unsupported = false;
    UInt32 decodeFailures = 0;
    CMAudioFormatDescriptionRef outputFormat = nullptr;
    PitchProcessor processor;
    // The decoded audio's shape. Kept here rather than asked of the pitch unit,
    // which only exists while there is a pitch to move.
    double sampleRate = 0.0;
    UInt32 channels = 0;
    // This shape has no pitch unit and won't get one: its effects still run.
    bool pitchUnavailable = false;
    // The equalizer and the rest, built for the shape; NO once a unit failed
    // and the sound goes on untouched.
    YTKACEEffectChain *effects = nil;
    bool effectsReady = false;

    bool active = false;
    // Whether this run of audio goes through the pitch unit. Switching changes
    // the timing, so the run starts over instead of mixing the two.
    bool usingPitch = false;
    // Frames taken in and handed out since this run started. The pitch unit
    // has counters of its own, but the pass-through path doesn't use it.
    int64_t framesIn = 0;
    int64_t framesOut = 0;
    CMTime segmentStart = kCMTimeInvalid;
    CMTime nominalNext = kCMTimeInvalid;
    UInt32 reanchors = 0;

    // The speed HAM plays this renderer at. Pausing stops the timeline and
    // leaves this alone, so it's never 0.
    double speed = 1.0;
    // The speed whose own shift the queued audio allows for, or 1 when it
    // allows for none and the renderer stretches it. The first buffer after a
    // flush settles it, so everything queued since then is made the same way.
    double sharedSpeed = 1.0;
    bool speedSettled = false;
    // Moves with every change of speed, so only the last in a row is acted on.
    std::atomic<uint32_t> speedChanges{0};
    // Set by a change of speed, and cleared once there has been none for a moment.
    bool speedMoving = false;
    // The speed keeps changing: audio is made to allow for none, which is right
    // at any of them, until it stops.
    bool unsharedUntilStill = false;

    bool loggedDecodeError = false;
    bool loggedUnderrun = false;
    bool loggedOutputError = false;

    std::vector<std::vector<float>> decoded;
    size_t decodedFrames = 0;
    std::vector<std::vector<float>> chunk;
    std::vector<std::vector<float>> rendered;
    std::vector<char> packetCopy;
    std::vector<AudioStreamPacketDescription> packets;
    std::vector<uint8_t> listStorage;
    std::vector<uint8_t> sourceListStorage;
};

bool YTKACEPitchSameAudioFormat(CMFormatDescriptionRef first, CMFormatDescriptionRef second) {
    if (first == second) return true;
    if (first == nullptr || second == nullptr) return false;
    if (CMFormatDescriptionEqual(first, second)) return true;
    // A new description object for the same stream is still the same stream.
    const AudioStreamBasicDescription *a = CMAudioFormatDescriptionGetStreamBasicDescription(first);
    const AudioStreamBasicDescription *b = CMAudioFormatDescriptionGetStreamBasicDescription(second);
    if (a == nullptr || b == nullptr || memcmp(a, b, sizeof(AudioStreamBasicDescription)) != 0) return false;
    size_t firstSize = 0;
    size_t secondSize = 0;
    const void *firstCookie = CMAudioFormatDescriptionGetMagicCookie(first, &firstSize);
    const void *secondCookie = CMAudioFormatDescriptionGetMagicCookie(second, &secondSize);
    if (firstSize != secondSize) return false;
    return firstSize == 0 ||
        (firstCookie != nullptr && secondCookie != nullptr && memcmp(firstCookie, secondCookie, firstSize) == 0);
}

OSStatus YTKACEPitchMakeOutputFormat(RendererStream &stream, CMFormatDescriptionRef source,
                                     double sampleRate, UInt32 channels) {
    if (stream.outputFormat != nullptr) {
        CFRelease(stream.outputFormat);
        stream.outputFormat = nullptr;
    }
    const AudioStreamBasicDescription format = YTKACEPitchFloatFormat(sampleRate, channels, true);
    AudioChannelLayout simple = {};
    const AudioChannelLayout *layout = nullptr;
    size_t layoutSize = 0;
    if (channels <= 2) {
        simple.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
        layout = &simple;
        layoutSize = sizeof(simple);
    } else {
        layout = CMAudioFormatDescriptionGetChannelLayout(source, &layoutSize);
        if (layout == nullptr) layoutSize = 0;
    }
    OSStatus status = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &format, layoutSize, layout,
                                                     0, nullptr, nullptr, &stream.outputFormat);
    if (status != noErr && layout != nullptr) {
        status = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &format, 0, nullptr,
                                                0, nullptr, nullptr, &stream.outputFormat);
    }
    return status;
}

OSStatus YTKACEPitchMakeConverter(RendererStream &stream, CMFormatDescriptionRef format,
                                  const AudioStreamBasicDescription &source) {
    const AudioStreamBasicDescription output =
        YTKACEPitchFloatFormat(source.mSampleRate, source.mChannelsPerFrame, false);
    AudioConverterRef converter = nullptr;
    const OSStatus status = AudioConverterNew(&source, &output, &converter);
    if (status != noErr || converter == nullptr) {
        return status != noErr ? status : kAudioConverterErr_UnspecifiedError;
    }
    stream.sourceIsPCM = source.mFormatID == kAudioFormatLinearPCM;
    if (!stream.sourceIsPCM) {
        size_t cookieSize = 0;
        const void *cookie = CMAudioFormatDescriptionGetMagicCookie(format, &cookieSize);
        if (cookie != nullptr && cookieSize > 0) {
            const OSStatus cookieStatus = AudioConverterSetProperty(
                converter, kAudioConverterDecompressionMagicCookie, (UInt32)cookieSize, cookie);
            if (cookieStatus != noErr) {
                YTKACEDebugLog(@"pitch", @"stream %p: decoder refused the %zu-byte cookie (%d)",
                               (void *)&stream, cookieSize, (int)cookieStatus);
            }
        }
        // Frames come out as packets go in, so they line up with the stamps.
        const UInt32 prime = kConverterPrimeMethod_None;
        AudioConverterSetProperty(converter, kAudioConverterPrimeMethod, sizeof(prime), &prime);
    }
    stream.converter = converter;
    return noErr;
}

// Builds the decoder (and, when the rate or channels change, the PCM format and
// the effects) for a new format. NO means this format's buffers pass through
// untouched. The pitch unit is left to YTKACEPitchEnsureProcessor, which only
// makes one once there is a pitch to move.
bool YTKACEPitchPrepareFormat(RendererStream &stream, CMFormatDescriptionRef format,
                              const AudioStreamBasicDescription &source) {
    if (stream.sourceFormat != nullptr && YTKACEPitchSameAudioFormat(stream.sourceFormat, format)) {
        return !stream.unsupported;
    }
    if (stream.sourceFormat != nullptr) CFRelease(stream.sourceFormat);
    stream.sourceFormat = (CMFormatDescriptionRef)CFRetain(format);
    if (stream.converter != nullptr) {
        AudioConverterDispose(stream.converter);
        stream.converter = nullptr;
    }
    stream.unsupported = true;
    stream.decodeFailures = 0;
    stream.loggedDecodeError = false;
    size_t cookieSize = 0;
    (void)CMAudioFormatDescriptionGetMagicCookie(format, &cookieSize);
    YTKACEDebugLog(@"pitch", @"stream %p: %@ %.0f Hz, %u ch, %zu-byte cookie", (void *)&stream,
                   YTKACEPitchFourCC(source.mFormatID), source.mSampleRate,
                   (unsigned)source.mChannelsPerFrame, cookieSize);
    if (!(source.mSampleRate > 0.0) || source.mChannelsPerFrame == 0 ||
        source.mChannelsPerFrame > YTKACEPitchMaxChannels) {
        stream.active = false;
        return false;
    }

    // Only the rate and the channels matter to the units; a new format ID at
    // the same shape (an ABR switch) keeps them, so the sound has no seam.
    const bool sameShape = stream.outputFormat != nullptr &&
        stream.sampleRate == source.mSampleRate && stream.channels == source.mChannelsPerFrame;
    if (!sameShape) {
        stream.active = false;
        stream.processor.tearDown();
        stream.pitchUnavailable = false;
        stream.sampleRate = source.mSampleRate;
        stream.channels = source.mChannelsPerFrame;
        const OSStatus formatStatus =
            YTKACEPitchMakeOutputFormat(stream, format, stream.sampleRate, stream.channels);
        if (formatStatus != noErr) {
            YTKACEDebugLog(@"pitch", @"stream %p: no PCM format (%d)", (void *)&stream, (int)formatStatus);
            return false;
        }
        // The effects don't depend on the pitch, so they're built for the
        // shape and kept whether or not a pitch unit ever joins them.
        if (stream.effects == nil) stream.effects = [YTKACEEffectChain new];
        stream.effectsReady = [stream.effects prepareWithSampleRate:stream.sampleRate
                                                           channels:stream.channels] ? true : false;
        if (!stream.effectsReady) {
            YTKACEDebugLog(@"pitch", @"stream %p: no effect units, effects passed through",
                           (void *)&stream);
        }
    }
    const OSStatus status = YTKACEPitchMakeConverter(stream, format, source);
    if (status != noErr) {
        YTKACEDebugLog(@"pitch", @"stream %p: no decoder for %@ (%d), passed through", (void *)&stream,
                       YTKACEPitchFourCC(source.mFormatID), (int)status);
        stream.active = false;
        return false;
    }
    stream.unsupported = false;
    return true;
}

// The pitch unit is made the first time a pitch is asked for and kept for as
// long as the shape lasts. NO means this shape plays without one, so effects
// alone never pay for the phase vocoder's latency or its priming.
bool YTKACEPitchEnsureProcessor(RendererStream &stream) {
    if (stream.processor.ready()) return true;
    if (stream.pitchUnavailable) return false;
    const OSStatus status = stream.processor.setUp(stream.sampleRate, stream.channels, 0,
                                                   YTKACEPitchSliceFrames * 8);
    if (status != noErr) {
        stream.pitchUnavailable = true;
        YTKACEDebugLog(@"pitch", @"stream %p: pitch unit failed (%d)", (void *)&stream, (int)status);
        return false;
    }
    YTKACEDebugLog(@"pitch", @"stream %p: pitch unit latency %.1f ms", (void *)&stream,
                   stream.processor.latency() * 1000.0);
    return true;
}

void YTKACEPitchAppendDecoded(RendererStream &stream, const AudioBufferList *list, UInt32 frames, UInt32 channels) {
    YTKACEPitchEnsurePlanes(stream.decoded, channels, stream.decodedFrames + frames);
    for (UInt32 channel = 0; channel < channels; channel++) {
        float *destination = stream.decoded[channel].data() + stream.decodedFrames;
        const void *source = channel < list->mNumberBuffers ? list->mBuffers[channel].mData : nullptr;
        if (source != nullptr) {
            memcpy(destination, source, frames * sizeof(float));
        } else {
            memset(destination, 0, frames * sizeof(float));
        }
    }
    stream.decodedFrames += frames;
}

struct DecodeInput {
    char *data = nullptr;
    const AudioStreamPacketDescription *packets = nullptr;
    size_t count = 0;
    size_t next = 0;
    UInt32 channels = 0;
    AudioStreamPacketDescription current = {};
};

// Feeds the decoder one packet at a time, then says the buffer is used up.
OSStatus YTKACEPitchDecodeInput(AudioConverterRef converter,
                                UInt32 *packetCount,
                                AudioBufferList *data,
                                AudioStreamPacketDescription **packetDescriptions,
                                void *userData) {
    (void)converter;
    DecodeInput *input = static_cast<DecodeInput *>(userData);
    if (input == nullptr || input->next >= input->count || data == nullptr || data->mNumberBuffers == 0) {
        *packetCount = 0;
        return YTKACEPitchInputDrained;
    }
    const AudioStreamPacketDescription &packet = input->packets[input->next++];
    input->current = packet;
    input->current.mStartOffset = 0;
    data->mBuffers[0].mData = input->data + packet.mStartOffset;
    data->mBuffers[0].mDataByteSize = packet.mDataByteSize;
    data->mBuffers[0].mNumberChannels = input->channels;
    if (packetDescriptions != nullptr) *packetDescriptions = &input->current;
    *packetCount = 1;
    return noErr;
}

OSStatus YTKACEPitchDecodeCompressed(RendererStream &stream, CMSampleBufferRef buffer,
                                     CMItemCount samples, UInt32 sourceChannels) {
    stream.decodedFrames = 0;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
    if (block == nullptr) return kAudioConverterErr_UnspecifiedError;
    const size_t length = CMBlockBufferGetDataLength(block);
    if (length == 0) return kAudioConverterErr_InvalidInputSize;
    char *bytes = nullptr;
    if (CMBlockBufferIsRangeContiguous(block, 0, length)) {
        size_t contiguous = 0;
        if (CMBlockBufferGetDataPointer(block, 0, &contiguous, nullptr, &bytes) != kCMBlockBufferNoErr ||
            contiguous < length) {
            bytes = nullptr;
        }
    }
    if (bytes == nullptr) {
        stream.packetCopy.resize(length);
        if (CMBlockBufferCopyDataBytes(block, 0, length, stream.packetCopy.data()) != kCMBlockBufferNoErr) {
            return kAudioConverterErr_UnspecifiedError;
        }
        bytes = stream.packetCopy.data();
    }

    stream.packets.clear();
    const AudioStreamPacketDescription *described = nullptr;
    size_t describedSize = 0;
    if (CMSampleBufferGetAudioStreamPacketDescriptionsPtr(buffer, &described, &describedSize) == noErr &&
        described != nullptr && describedSize >= sizeof(AudioStreamPacketDescription)) {
        stream.packets.assign(described, described + describedSize / sizeof(AudioStreamPacketDescription));
    } else {
        // Buffers built from sample sizes instead of packet descriptions.
        SInt64 offset = 0;
        for (CMItemCount index = 0; index < samples; index++) {
            const size_t size = CMSampleBufferGetSampleSize(buffer, index);
            if (size == 0) {
                stream.packets.clear();
                break;
            }
            AudioStreamPacketDescription packet = {};
            packet.mStartOffset = offset;
            packet.mDataByteSize = (UInt32)size;
            stream.packets.push_back(packet);
            offset += (SInt64)size;
        }
    }
    if (stream.packets.empty()) return kAudioConverterErr_RequiresPacketDescriptionsError;
    for (const AudioStreamPacketDescription &packet : stream.packets) {
        if (packet.mStartOffset < 0 || (uint64_t)packet.mStartOffset + packet.mDataByteSize > length) {
            return kAudioConverterErr_InvalidInputSize;
        }
    }

    DecodeInput input;
    input.data = bytes;
    input.packets = stream.packets.data();
    input.count = stream.packets.size();
    input.channels = sourceChannels;
    const UInt32 channels = stream.channels;
    YTKACEPitchEnsurePlanes(stream.chunk, channels, YTKACEPitchDecodeChunk);
    AudioBufferList *list = YTKACEPitchBufferList(stream.listStorage, channels);
    for (;;) {
        list->mNumberBuffers = channels;
        for (UInt32 channel = 0; channel < channels; channel++) {
            list->mBuffers[channel].mNumberChannels = 1;
            list->mBuffers[channel].mDataByteSize = (UInt32)(YTKACEPitchDecodeChunk * sizeof(float));
            list->mBuffers[channel].mData = stream.chunk[channel].data();
        }
        UInt32 frames = YTKACEPitchDecodeChunk;
        const OSStatus status = AudioConverterFillComplexBuffer(stream.converter, YTKACEPitchDecodeInput,
                                                                &input, &frames, list, nullptr);
        if (frames > 0) YTKACEPitchAppendDecoded(stream, list, frames, channels);
        if (status == YTKACEPitchInputDrained) return noErr;
        if (status != noErr) return status;
        if (frames == 0) return noErr;
    }
}

// PCM needs no decoding, only a change to planar Float32.
OSStatus YTKACEPitchConvertPCM(RendererStream &stream, CMSampleBufferRef buffer, CMItemCount samples) {
    stream.decodedFrames = 0;
    size_t needed = 0;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        buffer, &needed, nullptr, 0, nullptr, nullptr,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, nullptr);
    if (status != noErr || needed < sizeof(AudioBufferList)) {
        return status != noErr ? status : kAudioConverterErr_UnspecifiedError;
    }
    if (stream.sourceListStorage.size() < needed) stream.sourceListStorage.resize(needed);
    AudioBufferList *source = reinterpret_cast<AudioBufferList *>(stream.sourceListStorage.data());
    CMBlockBufferRef retained = nullptr;
    status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        buffer, nullptr, source, needed, nullptr, nullptr,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &retained);
    if (status != noErr) return status;
    const UInt32 frames = (UInt32)samples;
    const UInt32 channels = stream.channels;
    YTKACEPitchEnsurePlanes(stream.decoded, channels, frames);
    AudioBufferList *output = YTKACEPitchBufferList(stream.listStorage, channels);
    for (UInt32 channel = 0; channel < channels; channel++) {
        output->mBuffers[channel].mNumberChannels = 1;
        output->mBuffers[channel].mDataByteSize = (UInt32)(frames * sizeof(float));
        output->mBuffers[channel].mData = stream.decoded[channel].data();
    }
    status = AudioConverterConvertComplexBuffer(stream.converter, frames, source, output);
    if (retained != nullptr) CFRelease(retained);
    if (status == noErr) stream.decodedFrames = frames;
    return status;
}

bool YTKACEPitchFlagAttachment(CMSampleBufferRef buffer, CFStringRef key) {
    CFTypeRef value = CMGetAttachment(buffer, key, nullptr);
    return value != nullptr && CFGetTypeID(value) == CFBooleanGetTypeID() &&
        CFBooleanGetValue((CFBooleanRef)value);
}

size_t YTKACEPitchTrimFrames(CMSampleBufferRef buffer, CFStringRef key, double sampleRate) {
    CFTypeRef value = CMGetAttachment(buffer, key, nullptr);
    if (value == nullptr || CFGetTypeID(value) != CFDictionaryGetTypeID()) return 0;
    const CMTime duration = CMTimeMakeFromDictionary((CFDictionaryRef)value);
    if (!CMTIME_IS_NUMERIC(duration)) return 0;
    const double frames = CMTimeGetSeconds(duration) * sampleRate;
    return std::isfinite(frames) && frames > 0.0 ? (size_t)std::llround(frames) : 0;
}

OSStatus YTKACEPitchMakeSampleBuffer(RendererStream &stream, float *const *planes, UInt32 offset,
                                     UInt32 frames, CMTime time, CMSampleBufferRef *result) {
    *result = nullptr;
    const UInt32 channels = stream.channels;
    const size_t bytes = (size_t)frames * channels * sizeof(float);
    CMBlockBufferRef block = nullptr;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, nullptr, bytes, kCFAllocatorDefault,
                                                         nullptr, 0, bytes, kCMBlockBufferAssureMemoryNowFlag,
                                                         &block);
    if (status != kCMBlockBufferNoErr || block == nullptr) {
        return status != kCMBlockBufferNoErr ? status : kAudioConverterErr_UnspecifiedError;
    }
    char *pointer = nullptr;
    status = CMBlockBufferGetDataPointer(block, 0, nullptr, nullptr, &pointer);
    if (status != kCMBlockBufferNoErr || pointer == nullptr) {
        CFRelease(block);
        return status != kCMBlockBufferNoErr ? status : kAudioConverterErr_UnspecifiedError;
    }
    // The renderer gets packed, interleaved Float32.
    float *interleaved = reinterpret_cast<float *>(pointer);
    for (UInt32 frame = 0; frame < frames; frame++) {
        float *slot = interleaved + (size_t)frame * channels;
        for (UInt32 channel = 0; channel < channels; channel++) {
            slot[channel] = planes[channel][offset + frame];
        }
    }
    status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, stream.outputFormat,
                                                                  (CMItemCount)frames, time, nullptr, result);
    CFRelease(block);
    return status;
}

// Builds the PCM buffer the renderer gets, or gives the original up. A failure
// here is told once and the run starts over.
bool YTKACEPitchFinishBuffer(RendererStream &stream, float *const *planes, UInt32 offset,
                             UInt32 frames, CMTime time, CMSampleBufferRef *output) {
    const OSStatus status = YTKACEPitchMakeSampleBuffer(stream, planes, offset, frames, time, output);
    if (status == noErr && *output != nullptr) return true;
    if (*output != nullptr) {
        CFRelease(*output);
        *output = nullptr;
    }
    if (!stream.loggedOutputError) {
        stream.loggedOutputError = true;
        YTKACEDebugLog(@"pitch", @"stream %p: PCM buffer failed (%d)", (void *)&stream, (int)status);
    }
    stream.active = false;
    return false;
}

// YouTube Volume's share above 100%, which the clipping guard moved out of the
// renderer. It goes on in front of the chain so the chain's limiter is the one
// that meets the peaks, instead of the renderer clipping after us.
void YTKACEPitchApplyGain(float *const *planes, UInt32 channels, UInt32 frames, double gain) {
    const float scale = (float)gain;
    for (UInt32 channel = 0; channel < channels; channel++) {
        float *samples = planes[channel];
        if (samples == nullptr) continue;
        for (UInt32 frame = 0; frame < frames; frame++) samples[frame] *= scale;
    }
}

// The chain, over frames that are about to be handed on. The voice-quieting has
// already run in front of the pitch unit, where it has to be, so the chain is
// told there is none of it left to do and can't take the middle out twice. With
// nothing else set there is no chain to run at all. NO means a unit failed and
// the caller should stop asking.
bool YTKACEPitchRunChain(YTKACEEffectChain *chain, float *const *planes, UInt32 frames,
                         int64_t position, YTKACEEffectSettings settings) {
    settings.vocalReduce = 0.0;
    if (!YTKACEEffectSettingsActive(settings)) return true;
    return [chain processPlanes:planes frames:frames position:position settings:settings] ? true : false;
}

// Everything from the equalizer on, over the frames about to be handed to the
// renderer. `position` for the spin is how many frames this run has sent, which
// is counted even with the chain idle: an effect switched on mid-run then picks
// the spin up where the sound is, not where it started.
void YTKACEPitchApplyEffects(RendererStream &stream, float *const *planes, UInt32 frames,
                             YTKACEEffectSettings settings, double boost) {
    if (frames == 0) return;
    if (boost > 1.0) YTKACEPitchApplyGain(planes, stream.channels, frames, boost);
    if (stream.effectsReady &&
        !YTKACEPitchRunChain(stream.effects, planes, frames, stream.framesOut, settings)) {
        stream.effectsReady = false;
        YTKACEDebugLog(@"pitch", @"stream %p: effects failed, passed through", (void *)&stream);
    }
    stream.framesOut += frames;
}

// A unit that fails to render gives only silence and stops reading its queue,
// which would then grow for good, so this format goes through untouched.
bool YTKACEPitchUnitFailed(RendererStream &stream) {
    const OSStatus error = stream.processor.takeError();
    if (error == noErr) return false;
    YTKACEDebugLog(@"pitch", @"stream %p: pitch unit render failed (%d), passed through",
                   (void *)&stream, (int)error);
    stream.unsupported = true;
    stream.active = false;
    return true;
}

// YES: YTKACE took the buffer, and `*output` (+1, may be NULL while the unit
// fills) goes to the renderer in its place. NO: enqueue the original.
bool YTKACEPitchProcessBuffer(RendererStream &stream, CMSampleBufferRef buffer, double semitones,
                              CMSampleBufferRef *output, uint32_t *generation) {
    *output = nullptr;
    UnfairLockGuard guard(&stream.lock);
    *generation = stream.generation.load();
    semitones = YTKACEPitchLeftAtSpeed(semitones, stream.sharedSpeed);
    // What the clipping guard left for us to multiply in; 1.0 when the
    // renderer still carries the whole of YouTube Volume.
    const double boost = YTKACEYouTubeVolumePCMBoost();
    // One copy a buffer: the dials can't move halfway through one.
    YTKACEEffectSettings settings = YTKACECurrentEffectSettings();
    // The guard is only an effect while there is a boost here for it to hold
    // down. At 100% the renderer still carries the whole level, so leaving it
    // set would put every renderer through a decode and a limiter without
    // changing the sound. A boost always keeps it, so the gate below still
    // lets the frames that carry one through.
    if (boost <= 1.0) settings.safeBoost = NO;
    const bool wantsPitch = std::fabs(semitones) >= 0.001;
    const bool wantsEffects = YTKACEEffectSettingsActive(settings) ? true : false;
    if (!wantsPitch && !wantsEffects) {
        stream.active = false;
        return false;
    }
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(buffer);
    const CMItemCount samples = CMSampleBufferGetNumSamples(buffer);
    // Markers and empty buffers go through as they are.
    if (format == nullptr || samples <= 0 || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Audio ||
        !CMSampleBufferDataIsReady(buffer)) {
        return false;
    }
    const AudioStreamBasicDescription *source = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (source == nullptr || !YTKACEPitchPrepareFormat(stream, format, *source)) {
        stream.active = false;
        return false;
    }

    // With no pitch to move the unit is never built, and the decoded audio goes
    // out as it is: no queue, no hold-back, nothing to make up for.
    const bool usePitch = wantsPitch && YTKACEPitchEnsureProcessor(stream);
    const double sampleRate = stream.sampleRate;
    const int32_t timescale = YTKACEPitchTimescale(sampleRate);
    const UInt32 channels = stream.channels;
    const CMTime presentation = CMSampleBufferGetPresentationTimeStamp(buffer);
    // Where the first frame left after trimming plays.
    CMTime start = CMSampleBufferGetOutputPresentationTimeStamp(buffer);
    if (!CMTIME_IS_NUMERIC(start)) start = presentation;
    if (!CMTIME_IS_NUMERIC(start)) {
        stream.active = false;
        return false;
    }

    // A jump HAM didn't flush for: what's in the unit belongs elsewhere.
    if (stream.active && CMTIME_IS_NUMERIC(presentation) && CMTIME_IS_NUMERIC(stream.nominalNext)) {
        const double jump = CMTimeGetSeconds(CMTimeSubtract(presentation, stream.nominalNext));
        if (!std::isfinite(jump) || std::fabs(jump) > YTKACEPitchJumpLimit) {
            YTKACEDebugLog(@"pitch", @"stream %p: %.3f s jump, starting over", (void *)&stream, jump);
            stream.active = false;
        }
    }
    // Stepping in or out of the pitch unit moves the output by its latency, so
    // the run starts over rather than carrying stamps made the other way.
    if (stream.active && stream.usingPitch != usePitch) stream.active = false;
    const bool starting = !stream.active;
    if (starting || YTKACEPitchFlagAttachment(buffer, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding)) {
        AudioConverterReset(stream.converter);
    }
    if (starting) {
        stream.processor.reset();
        // The reverb's tail belongs to the audio that came before.
        [stream.effects reset];
        stream.segmentStart = start;
        stream.reanchors = 0;
        stream.framesIn = 0;
        stream.framesOut = 0;
        stream.usingPitch = usePitch;
        stream.active = true;
    }

    const OSStatus status = stream.sourceIsPCM
        ? YTKACEPitchConvertPCM(stream, buffer, samples)
        : YTKACEPitchDecodeCompressed(stream, buffer, samples, source->mChannelsPerFrame);
    if (status != noErr) {
        stream.active = false;
        stream.decodeFailures++;
        if (!stream.loggedDecodeError) {
            stream.loggedDecodeError = true;
            YTKACEDebugLog(@"pitch", @"stream %p: decoding %@ failed (%d), passed through", (void *)&stream,
                           YTKACEPitchFourCC(source->mFormatID), (int)status);
        }
        if (stream.decodeFailures >= 3) {
            stream.unsupported = true;
            YTKACEDebugLog(@"pitch", @"stream %p: gave up on %@", (void *)&stream,
                           YTKACEPitchFourCC(source->mFormatID));
        }
        return false;
    }
    stream.decodeFailures = 0;

    const size_t total = stream.decodedFrames;
    const size_t front = std::min(total, YTKACEPitchTrimFrames(
        buffer, kCMSampleBufferAttachmentKey_TrimDurationAtStart, sampleRate));
    const size_t back = std::min(total - front, YTKACEPitchTrimFrames(
        buffer, kCMSampleBufferAttachmentKey_TrimDurationAtEnd, sampleRate));
    const size_t keep = total - front - back;

    const CMTime duration = CMSampleBufferGetDuration(buffer);
    stream.nominalNext = CMTIME_IS_NUMERIC(presentation)
        ? CMTimeAdd(presentation, CMTIME_IS_NUMERIC(duration) ? duration : CMTimeMake((int64_t)total, timescale))
        : kCMTimeInvalid;

    // A decoder doesn't always give back exactly a buffer's length (priming,
    // trims), so the stamps follow the buffers rather than the count.
    if (!starting) {
        const CMTime position = CMTimeAdd(stream.segmentStart, CMTimeMake(stream.framesIn, timescale));
        const double drift = CMTimeGetSeconds(CMTimeSubtract(start, position));
        if (std::isfinite(drift) && std::fabs(drift) > YTKACEPitchJumpLimit) {
            stream.segmentStart = CMTimeSubtract(start, CMTimeMake(stream.framesIn, timescale));
            if (stream.reanchors++ < 3) {
                YTKACEDebugLog(@"pitch", @"stream %p: stamps moved %.1f ms", (void *)&stream, drift * 1000.0);
            }
        }
    }
    stream.framesIn += (int64_t)keep;

    // Nothing left after the trims: the buffer was still ours to take.
    if (keep == 0) {
        if (!usePitch) return true;
        stream.processor.setSemitones(semitones);
        return !YTKACEPitchUnitFailed(stream);
    }
    // The decoder only has planes once it has given frames back, so this is
    // where the channel count is finally known to be real.
    float *planes[YTKACEPitchMaxChannels] = {};
    for (UInt32 channel = 0; channel < channels; channel++) {
        planes[channel] = stream.decoded[channel].data() + front;
    }
    // Taking the middle out has to come before the pitch unit: a phase vocoder
    // makes no promise to keep the channels in step, and what is cancelled is
    // exactly what the two have in common.
    if (settings.vocalReduce > 0.5) {
        YTKACEApplyVocalReduce(planes, (UInt32)keep, channels, settings.vocalReduce, sampleRate);
    }

    if (!usePitch) {
        YTKACEPitchApplyEffects(stream, planes, (UInt32)keep, settings, boost);
        return YTKACEPitchFinishBuffer(stream, planes, 0, (UInt32)keep, start, output);
    }

    stream.processor.setSemitones(semitones);
    stream.processor.push(planes, (UInt32)keep);
    // The first push of a segment renders too, to prime the unit.
    if (YTKACEPitchUnitFailed(stream)) return false;

    const size_t queued = stream.processor.queuedFrames();
    if (queued <= YTKACEPitchHoldBack) return true;
    const UInt32 wanted = (UInt32)(queued - YTKACEPitchHoldBack);
    YTKACEPitchEnsurePlanes(stream.rendered, channels, wanted);
    float *rendered[YTKACEPitchMaxChannels] = {};
    for (UInt32 channel = 0; channel < channels; channel++) rendered[channel] = stream.rendered[channel].data();
    const UInt32 made = stream.processor.render(rendered, wanted, YTKACEPitchHoldBack);

    if (YTKACEPitchUnitFailed(stream)) return false;
    if (stream.processor.underruns() > 0 && !stream.loggedUnderrun) {
        stream.loggedUnderrun = true;
        YTKACEDebugLog(@"pitch", @"stream %p: pitch unit ran out of input", (void *)&stream);
    }
    if (made == 0) return true;

    // Output frames before the segment's first frame are the unit warming up.
    const int64_t first = stream.processor.framesOut() - made -
        stream.processor.latencyFrames() - stream.processor.prerollFrames();
    const UInt32 skip = first < 0 ? (UInt32)std::min<int64_t>(-first, made) : 0u;
    if (skip >= made) return true;
    const CMTime time = CMTimeAdd(stream.segmentStart, CMTimeMake(first + skip, timescale));
    // Only the frames that are kept go through the effects: the warm-up ones
    // are thrown away, and the spin would count them as time that played.
    float *emitted[YTKACEPitchMaxChannels] = {};
    for (UInt32 channel = 0; channel < channels; channel++) emitted[channel] = rendered[channel] + skip;
    YTKACEPitchApplyEffects(stream, emitted, made - skip, settings, boost);
    return YTKACEPitchFinishBuffer(stream, emitted, 0, made - skip, time, output);
}

// A flush: nothing queued so far may come out after it.
void YTKACEPitchResetStream(RendererStream &stream) {
    UnfairLockGuard guard(&stream.lock);
    stream.generation.fetch_add(1);
    stream.active = false;
    stream.speedSettled = false;
    if (stream.converter != nullptr) AudioConverterReset(stream.converter);
    stream.processor.reset();
    // The reverb's tail is part of what was flushed away.
    [stream.effects reset];
}

#pragma mark - AVPlayer item tap

struct TapShared {
    std::atomic<double> semitones{0.0};
    // Moves when the speed takes on another share of the pitch: what the unit
    // still holds was made for the old one.
    std::atomic<uint32_t> restarts{0};
    // A download saved with these has them in its sound already.
    std::atomic<bool> hasEqualizer{false};
    std::atomic<bool> hasReverb{false};
};

struct TapStorage {
    std::shared_ptr<TapShared> shared;
    std::unique_ptr<PitchProcessor> processor;
    // Built in -prepare, because the tap runs on the audio thread and must not
    // make units there. Null or not ready means the effects are skipped.
    YTKACEEffectChain *effects = nil;
    bool effectsReady = false;
    double sampleRate = 0.0;
    UInt32 channels = 0;
    // How many frames this run has handed back, for the spin.
    int64_t framesOut = 0;
    CMTime lastEnd = kCMTimeInvalid;
    bool active = false;
    // Whether this run goes through the pitch unit; switching adds or drops
    // the cushion, so the run starts over.
    bool usingPitch = false;
    uint32_t restartsSeen = 0;
};

void YTKACEPitchTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    (void)tap;
    TapStorage *storage = new TapStorage();
    if (clientInfo != nullptr) storage->shared = *static_cast<std::shared_ptr<TapShared> *>(clientInfo);
    *tapStorageOut = storage;
}

void YTKACEPitchTapFinalize(MTAudioProcessingTapRef tap) {
    delete static_cast<TapStorage *>(MTAudioProcessingTapGetStorage(tap));
}

void YTKACEPitchTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                           const AudioStreamBasicDescription *format) {
    TapStorage *storage = static_cast<TapStorage *>(MTAudioProcessingTapGetStorage(tap));
    if (storage == nullptr || format == nullptr) return;
    storage->processor.reset();
    storage->effects = nil;
    storage->effectsReady = false;
    storage->sampleRate = 0.0;
    storage->channels = 0;
    storage->framesOut = 0;
    storage->active = false;
    storage->usingPitch = false;
    storage->lastEnd = kCMTimeInvalid;
    const bool planarFloat = format->mFormatID == kAudioFormatLinearPCM &&
        (format->mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
        (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 &&
        format->mBitsPerChannel == 32;
    if (!planarFloat || format->mChannelsPerFrame == 0 || format->mChannelsPerFrame > YTKACEPitchMaxChannels ||
        !(format->mSampleRate > 0.0)) {
        YTKACEDebugLog(@"pitch", @"tap: %@ flags 0x%x, %u-bit, %u ch isn't planar float, passed through",
                       YTKACEPitchFourCC(format->mFormatID), (unsigned)format->mFormatFlags,
                       (unsigned)format->mBitsPerChannel, (unsigned)format->mChannelsPerFrame);
        return;
    }
    storage->sampleRate = format->mSampleRate;
    storage->channels = format->mChannelsPerFrame;
    // The effects come first because they work with or without the pitch unit.
    storage->effects = [YTKACEEffectChain new];
    storage->effectsReady = [storage->effects prepareWithSampleRate:storage->sampleRate
                                                           channels:storage->channels] ? true : false;
    std::unique_ptr<PitchProcessor> processor = std::make_unique<PitchProcessor>();
    processor->setSemitones(storage->shared ? storage->shared->semitones.load(std::memory_order_relaxed) : 0.0);
    const size_t reserve = (size_t)std::max<CMItemCount>(maxFrames, 0) * 4 + YTKACEPitchTapCushion;
    const OSStatus status = processor->setUp(format->mSampleRate, format->mChannelsPerFrame,
                                             YTKACEPitchTapCushion, reserve);
    if (status != noErr) {
        // The effects can still run: only the pitch is lost.
        YTKACEDebugLog(@"pitch", @"tap: pitch unit failed (%d)", (int)status);
        return;
    }
    YTKACEDebugLog(@"pitch", @"tap: %.0f Hz, %u ch, latency %.1f ms, effects %d", format->mSampleRate,
                   (unsigned)format->mChannelsPerFrame, processor->latency() * 1000.0,
                   storage->effectsReady ? 1 : 0);
    storage->processor = std::move(processor);
}

void YTKACEPitchTapUnprepare(MTAudioProcessingTapRef tap) {
    TapStorage *storage = static_cast<TapStorage *>(MTAudioProcessingTapGetStorage(tap));
    if (storage == nullptr) return;
    storage->processor.reset();
    storage->effects = nil;
    storage->effectsReady = false;
    storage->active = false;
    storage->usingPitch = false;
}

void YTKACEPitchTapProcess(MTAudioProcessingTapRef tap,
                           CMItemCount numberFrames,
                           MTAudioProcessingTapFlags flags,
                           AudioBufferList *bufferList,
                           CMItemCount *numberFramesOut,
                           MTAudioProcessingTapFlags *flagsOut) {
    CMTimeRange range = kCMTimeRangeInvalid;
    const OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList, flagsOut,
                                                               &range, numberFramesOut);
    if (status != noErr) {
        *numberFramesOut = 0;
        return;
    }
    TapStorage *storage = static_cast<TapStorage *>(MTAudioProcessingTapGetStorage(tap));
    if (storage == nullptr || !storage->shared || storage->channels == 0) return;

    // A seek shows as a new stream or a jump in the item's time. Away from 1x
    // the ranges after the speed effect may not line up exactly, so only a
    // clear jump counts; a reset on every call would leave only silence.
    bool restart = ((flags | *flagsOut) & kMTAudioProcessingTapFlag_StartOfStream) != 0;
    if (CMTIMERANGE_IS_VALID(range)) {
        if (CMTIME_IS_NUMERIC(storage->lastEnd)) {
            const double gap = CMTimeGetSeconds(CMTimeSubtract(range.start, storage->lastEnd));
            if (!std::isfinite(gap) || std::fabs(gap) > 0.5) restart = true;
        }
        storage->lastEnd = CMTimeRangeGetEnd(range);
    } else {
        storage->lastEnd = kCMTimeInvalid;
    }
    // Read ahead of the amount it announces.
    const uint32_t restarts = storage->shared->restarts.load(std::memory_order_acquire);
    if (restarts != storage->restartsSeen) {
        storage->restartsSeen = restarts;
        restart = true;
    }

    // One copy a buffer, as on YouTube's side.
    YTKACEEffectSettings settings = YTKACECurrentEffectSettings();
    // Nothing multiplies a boost into a tap's samples, and the item's own
    // volume is applied after the tap, so a limiter here would hold down
    // nothing the guard is for. Clearing it keeps the guard on its own from
    // running the chain over every item.
    settings.safeBoost = NO;
    if (storage->shared->hasEqualizer.load(std::memory_order_relaxed)) settings.equalizerPreset = 0;
    if (storage->shared->hasReverb.load(std::memory_order_relaxed)) settings.reverbPreset = 0;
    const double semitones = storage->shared->semitones.load(std::memory_order_relaxed);
    // Everything here hands back as many frames as it got, so the effects need
    // no pitch unit to lean on and run with the pitch at 0 just as well.
    const bool usePitch = std::fabs(semitones) >= 0.001 && storage->processor != nullptr;
    const bool useEffects = YTKACEEffectSettingsActive(settings) ? true : false;
    if (!usePitch && !useEffects) {
        storage->active = false;
        return;
    }
    const CMItemCount frames = *numberFramesOut;
    if (frames <= 0 || bufferList->mNumberBuffers != storage->channels) return;
    float *planes[YTKACEPitchMaxChannels] = {};
    for (UInt32 channel = 0; channel < bufferList->mNumberBuffers; channel++) {
        AudioBuffer &buffer = bufferList->mBuffers[channel];
        if (buffer.mData == nullptr || buffer.mDataByteSize < (size_t)frames * sizeof(float)) return;
        planes[channel] = static_cast<float *>(buffer.mData);
    }
    if (restart || !storage->active || storage->usingPitch != usePitch) {
        if (storage->processor) storage->processor->reset();
        [storage->effects reset];
        storage->framesOut = 0;
        storage->usingPitch = usePitch;
        storage->active = true;
    }
    // Before the pitch unit, for the same reason as on YouTube's side.
    if (settings.vocalReduce > 0.5) {
        YTKACEApplyVocalReduce(planes, (UInt32)frames, storage->channels, settings.vocalReduce,
                               storage->sampleRate);
    }
    if (usePitch) {
        PitchProcessor &processor = *storage->processor;
        processor.setSemitones(semitones);
        processor.push(planes, (UInt32)frames);
        processor.render(planes, (UInt32)frames, 0);
        // A failing unit would only give silence: the item plays unshifted
        // until it's prepared again.
        const OSStatus error = processor.takeError();
        if (error != noErr) {
            YTKACEDebugLog(@"pitch", @"tap: pitch unit render failed (%d), passed through", (int)error);
            storage->processor.reset();
            storage->active = false;
        }
    }
    if (storage->effectsReady &&
        !YTKACEPitchRunChain(storage->effects, planes, (UInt32)frames, storage->framesOut, settings)) {
        storage->effectsReady = false;
        YTKACEDebugLog(@"pitch", @"tap: effects failed, passed through");
    }
    storage->framesOut += frames;
}

}  // namespace

#pragma mark - Objects

// Each of YouTube's renderers carries one, for as long as it lives.
@interface YTKACEPitchStreamState : NSObject
@property (nonatomic, readonly) RendererStream *stream;
@end

@implementation YTKACEPitchStreamState

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _stream = new RendererStream();
    }
    return self;
}

- (void)dealloc {
    delete _stream;
}

@end

// An item's tap amount, shared with the tap's own storage so either can
// outlive the other.
@interface YTKACEPitchItemContext : NSObject
// The speed that does part of the pitch's work, 1 when none does.
@property (nonatomic, readonly) double sharedSpeed;
// It does, so the item plays at varispeed.
@property (nonatomic, readonly) BOOL sharesSpeed;
- (void *)tapClientInfo;
// The file it plays, for the effects that are in its sound already.
- (void)readFile:(NSURL *)file;
// What's left for the unit at a speed that takes its share.
- (void)setSemitones:(double)semitones sharedSpeed:(double)sharedSpeed;
@end

@implementation YTKACEPitchItemContext {
    std::shared_ptr<TapShared> _shared;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _shared = std::make_shared<TapShared>();
        _sharedSpeed = 1.0;
    }
    return self;
}

- (BOOL)sharesSpeed {
    return _sharedSpeed != 1.0;
}

- (void *)tapClientInfo {
    return &_shared;
}

- (void)readFile:(NSURL *)file {
    BOOL equalizer = NO;
    BOOL reverb = NO;
    YTKACEDownloadedFileEffects(file, &equalizer, &reverb);
    _shared->hasEqualizer.store(equalizer, std::memory_order_relaxed);
    _shared->hasReverb.store(reverb, std::memory_order_relaxed);
}

- (void)setSemitones:(double)semitones sharedSpeed:(double)sharedSpeed {
    _shared->semitones.store(semitones, std::memory_order_relaxed);
    if (std::fabs(sharedSpeed - _sharedSpeed) < 0.001) return;
    _sharedSpeed = sharedSpeed;
    _shared->restarts.fetch_add(1, std::memory_order_release);
}

@end

// The view controller a player's media resources were made for.
@interface YTKACEPitchPlayerReference : NSObject
@property (nonatomic, weak) id player;
@end

@implementation YTKACEPitchPlayerReference
@end

static const void *YTKACEPitchStateKey = &YTKACEPitchStateKey;
static const void *YTKACEPitchItemKey = &YTKACEPitchItemKey;
static const void *YTKACEPitchPlayerKey = &YTKACEPitchPlayerKey;
static const void *YTKACEPitchShortsKey = &YTKACEPitchShortsKey;

// What YouTube's renderers use now: read on HAM's render thread, written on
// the main queue.
static std::atomic<double> YTKACEYouTubePitchAmount{0.0};
static std::atomic<bool> YTKACEFollowsSpeedApplied{false};
static NSUInteger YTKACEPitchRequeueGeneration;
// What the audio already queued was made with, so only a change that the ear
// would notice costs a requeue. Main queue only.
static YTKACEEffectSettings YTKACEPitchQueuedEffects;

static IMP OriginalCreateRenderer;
static IMP OriginalRendererEnqueue;
static IMP OriginalRendererFlush;
static IMP OriginalAssetPlayerLoad;
static IMP OriginalPlaybackControllerInit;
static IMP OriginalSetupAudio;
static IMP OriginalTrackSetRate;

// YouTube's audio renderers.
static NSHashTable *YTKACEPitchRenderers(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

// Every item given a pitch, so a change of algorithm reaches them all.
static NSHashTable *YTKACEPitchItems(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

// The items YouTube's AVPlayer fallback plays, which follow YouTube's pitch.
static NSHashTable *YTKACEPitchYouTubeItems(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static void YTKACEPitchTrack(NSHashTable *table, id object) {
    if (object == nil) return;
    @synchronized (table) {
        [table addObject:object];
    }
}

static NSArray *YTKACEPitchTracked(NSHashTable *table) {
    NSArray *objects;
    @synchronized (table) {
        objects = table.allObjects;
    }
    return objects;
}

#pragma mark - Values

double YTKACEClampPitch(double semitones) {
    if (std::isnan(semitones)) return 0.0;
    const double clamped = std::min(12.0, std::max(-12.0, semitones));
    // Tenths, which is what the ruler in the pitch sheet moves in; a coarser
    // step would quietly pull the finger's value to somewhere it never stopped.
    const double stepped = std::round(clamped * 10.0) / 10.0;
    return stepped == 0.0 ? 0.0 : stepped;
}

NSString *YTKACEPitchText(double semitones) {
    if (!std::isfinite(semitones)) return @"0";
    const double tenths = std::round(semitones * 10.0) / 10.0;
    if (std::fabs(tenths) < 0.05) return @"0";
    const double magnitude = std::fabs(tenths);
    NSString *number = std::fabs(magnitude - std::round(magnitude)) < 0.001
        ? [NSString stringWithFormat:@"%.0f", magnitude]
        : [NSString stringWithFormat:@"%.1f", magnitude];
    return [(tenths > 0.0 ? @"+" : @"−") stringByAppendingString:number];
}

NSArray<NSNumber *> *YTKACEPitchPresets(void) {
    return @[@-12, @-7, @-5, @-4, @-3, @-2, @-1, @0, @1, @2, @3, @4, @5, @7, @12];
}

double YTKACEPitchOfSpeed(double speed) {
    return speed > 0.0 ? 12.0 * std::log2(speed) : 0.0;
}

double YTKACEPitchLeftAtSpeed(double semitones, double sharedSpeed) {
    const double left = semitones - YTKACEPitchOfSpeed(sharedSpeed);
    // Nobody hears a twentieth of a semitone, so that little isn't worth a pass.
    return std::fabs(left) < 0.05 ? 0.0 : left;
}

double YTKACEPitchSharedSpeed(double semitones, double speed) {
    const double shift = YTKACEPitchOfSpeed(speed);
    if (!std::isfinite(shift) || std::fabs(shift) < 0.2 || std::fabs(semitones) < 0.05) return 1.0;
    // The other way round, the unit would have the speed's shift to undo too.
    if ((shift > 0.0) != (semitones > 0.0)) return 1.0;
    // A speed that goes well past the pitch leaves the unit bringing the sound
    // back, and raising it before it's slowed down costs its top end.
    return std::fabs(shift) <= std::fabs(semitones) + 4.0 ? speed : 1.0;
}

static double YTKACEStoredYouTubePitch(void) {
    id value = YTKACEPreferenceObject(YTKACEPitchSemitonesKey);
    return YTKACEClampPitch([value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0);
}

static BOOL YTKACEStoredFollowsSpeed(void) {
    return YTKACEFeatureEnabled(YTKACEPitchFollowsSpeedKey);
}

static void YTKACEPitchLoadPreferences(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEYouTubePitchAmount.store(YTKACEStoredYouTubePitch());
        YTKACEFollowsSpeedApplied.store(YTKACEStoredFollowsSpeed());
        YTKACEPitchQueuedEffects = YTKACECurrentEffectSettings();
    });
}

static void YTKACEPitchOnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

#pragma mark - Shorts

// Weak ivars come back as strong references, nil once gone.
static id YTKACEPitchIvar(id object, const char *name) {
    if (object == nil) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    if (ivar == NULL) return nil;
    const char *type = ivar_getTypeEncoding(ivar);
    return type != NULL && type[0] == '@' ? object_getIvar(object, ivar) : nil;
}

BOOL YTKACEPitchSkipsPlayer(id player) {
    if (player == nil) return NO;
    // What the player was made for: "com.google.youtube.reel.watch" for Shorts,
    // "com.google.youtube.creation.…" in the Shorts editor. Known from the
    // start, while a Short loaded ahead of time has no parent to tell it by.
    id traits = YTKACEPitchIvar(player, "_playerViewControllerTraits");
    SEL selector = NSSelectorFromString(@"name");
    if ([traits respondsToSelector:selector]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(traits, selector);
        if ([name isKindOfClass:NSString.class] &&
            ([name containsString:@".reel."] || [name containsString:@".creation."])) {
            return YES;
        }
    }
    // A Short playing inside a feed: YouTube tells it by the controls it gets.
    id factory = YTKACEPitchIvar(YTKACEPitchIvar(player, "_overlayManager"), "_playerOverlayFactory");
    SEL shortsSelector = NSSelectorFromString(@"isShortsPlayback");
    if ([factory respondsToSelector:shortsSelector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(factory, shortsSelector)) {
        return YES;
    }
    return NSThread.isMainThread && YTKACEPlayerIsShorts(player);
}

// Each playback controller makes one set of media resources and hands it to
// every player it asks for, which is how a player leads back to its screen.
static BOOL YTKACEPitchResourcesAreForShorts(id resources) {
    for (NSUInteger depth = 0; resources != nil && depth < 3; depth++) {
        YTKACEPitchPlayerReference *reference = objc_getAssociatedObject(resources, YTKACEPitchPlayerKey);
        if (reference != nil) return YTKACEPitchSkipsPlayer(reference.player);
        // A crossfading player gives the players inside it resources of their
        // own, which only lead back to it.
        resources = YTKACEPitchIvar(YTKACEPitchIvar(resources, "_audioTransitionProvider"),
                                    "_mediaPlayerResources");
    }
    return NO;
}

// On HAM's audio track, the renderers it makes, and AVPlayer items.
static void YTKACEPitchMarkForShorts(id object) {
    if (object == nil) return;
    objc_setAssociatedObject(object, YTKACEPitchShortsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL YTKACEPitchIsForShorts(id object) {
    return object != nil && objc_getAssociatedObject(object, YTKACEPitchShortsKey) != nil;
}

#pragma mark - Applying

// The renderer keeps seconds of audio queued. Seeking YouTube's player to where
// it already is makes HAM flush that and queue it again, with the new pitch.
static void YTKACEPitchRequeueYouTubeAudio(void) {
    if (YTKACEPitchTracked(YTKACEPitchRenderers()).count == 0) return;
    id controller = YTKACESponsorActiveController();
    SEL timeSelector = NSSelectorFromString(@"currentVideoMediaTime");
    SEL seekSelector = NSSelectorFromString(@"seekToTime:");
    if (![controller respondsToSelector:timeSelector] || ![controller respondsToSelector:seekSelector]) {
        YTKACEDebugLog(@"pitch", @"no player to requeue audio on");
        return;
    }
    const double now = ((double (*)(id, SEL))objc_msgSend)(controller, timeSelector);
    if (!std::isfinite(now) || now < 0.0) return;
    ((void (*)(id, SEL, double))objc_msgSend)(controller, seekSelector, now);
    YTKACEDebugLog(@"pitch", @"requeued YouTube's audio at %.2f s", now);
}

// Main queue only. Steps in quick succession seek once.
static void YTKACEPitchScheduleRequeue(void) {
    const NSUInteger generation = ++YTKACEPitchRequeueGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == YTKACEPitchRequeueGeneration) YTKACEPitchRequeueYouTubeAudio();
    });
}

void YTKACEPitchRequeueAudioSoon(void) {
    YTKACEPitchOnMain(^{ YTKACEPitchScheduleRequeue(); });
}

// For a change a Short wouldn't hear.
static void YTKACEPitchScheduleRequeueUnlessShort(void) {
    if (!YTKACEPitchSkipsPlayer(YTKACESponsorActiveController())) YTKACEPitchScheduleRequeue();
}

static AVAudioTimePitchAlgorithm YTKACEPitchAlgorithm(BOOL varispeed) {
    return varispeed ? AVAudioTimePitchAlgorithmVarispeed : AVAudioTimePitchAlgorithmTimeDomain;
}

// YTKACE doesn't hook the setter, so this is AVFoundation's own.
static void YTKACEPitchSetRendererAlgorithm(AVSampleBufferAudioRenderer *renderer, BOOL varispeed) {
    AVAudioTimePitchAlgorithm algorithm = YTKACEPitchAlgorithm(varispeed);
    if (![renderer.audioTimePitchAlgorithm isEqualToString:algorithm]) {
        renderer.audioTimePitchAlgorithm = algorithm;
    }
}

static void YTKACEPitchSetItemAlgorithm(AVPlayerItem *item, BOOL varispeed) {
    AVAudioTimePitchAlgorithm algorithm = YTKACEPitchAlgorithm(varispeed);
    if (![item.audioTimePitchAlgorithm isEqualToString:algorithm]) {
        item.audioTimePitchAlgorithm = algorithm;
    }
}

static YTKACEPitchStreamState *YTKACEPitchStateOf(id renderer) {
    return renderer != nil ? objc_getAssociatedObject(renderer, YTKACEPitchStateKey) : nil;
}

// The speed to make a renderer's audio for, with its stream's lock held. 1 when
// the track's speed can't be watched, since it could then change unnoticed.
static double YTKACEPitchWantedSpeed(const RendererStream &stream, double semitones) {
    if (OriginalTrackSetRate == NULL || YTKACEFollowsSpeedApplied.load() ||
        stream.unsharedUntilStill) {
        return 1.0;
    }
    return YTKACEPitchSharedSpeed(semitones, stream.speed);
}

// Varispeed while the speed is meant to move the pitch. Audio made for another
// speed than the one playing now gets whichever algorithm leaves it nearer to
// its pitch, until it's queued again.
static void YTKACEPitchChooseAlgorithm(AVSampleBufferAudioRenderer *renderer, RendererStream &stream) {
    BOOL varispeed = NO;
    if (!YTKACEPitchIsForShorts(renderer)) {
        UnfairLockGuard guard(&stream.lock);
        const double made = YTKACEPitchOfSpeed(stream.sharedSpeed);
        const double now = YTKACEPitchOfSpeed(stream.speed);
        varispeed = YTKACEFollowsSpeedApplied.load() ||
            (made != 0.0 && std::fabs(now - made) <= std::fabs(made));
    }
    YTKACEPitchSetRendererAlgorithm(renderer, varispeed);
}

// The first buffer after a flush decides how much of the pitch the speed takes
// on. HAM stops the timeline to flush, so changing the algorithm here adds no
// gap of its own.
static void YTKACEPitchSettleSpeed(AVSampleBufferAudioRenderer *renderer, RendererStream &stream,
                                   double semitones) {
    double shared = 1.0;
    {
        UnfairLockGuard guard(&stream.lock);
        if (stream.speedSettled) return;
        stream.speedSettled = true;
        shared = YTKACEPitchWantedSpeed(stream, semitones);
        stream.sharedSpeed = shared;
    }
    YTKACEPitchChooseAlgorithm(renderer, stream);
    if (shared == 1.0) return;
    YTKACEDebugLog(@"pitch", @"stream %p: %.2fx moves the pitch %@ of %@, %@ left for the unit",
                   (void *)&stream, shared, YTKACEPitchText(YTKACEPitchOfSpeed(shared)),
                   YTKACEPitchText(semitones), YTKACEPitchText(YTKACEPitchLeftAtSpeed(semitones, shared)));
}

// Stops making audio for a speed that no longer gets a share of the pitch. YES
// when the renderer holds some that has to be queued again. Should that seek not
// get through, the sound is right once the old audio has played out; audio that
// allows for no speed is at its pitch at any of them, and just runs on.
static BOOL YTKACEPitchDropOldSpeed(RendererStream &stream) {
    const double semitones = YTKACEYouTubePitchAmount.load();
    UnfairLockGuard guard(&stream.lock);
    if (!stream.speedSettled) return NO;
    if (std::fabs(stream.sharedSpeed - YTKACEPitchWantedSpeed(stream, semitones)) < 0.001) return NO;
    if (stream.sharedSpeed != 1.0) stream.speedSettled = false;
    return YES;
}

// With the stream's lock held, right after its speed changed. Queued audio that
// allows for the old speed is off by the difference at the new one, so it's made
// again at once: for the new speed the first time, and for none when more changes
// follow, so a run of them doesn't seek for each. Audio that allows for no speed
// is right at any, and waits for the speed to settle. YES to queue it again.
static BOOL YTKACEPitchLeaveOldSpeed(RendererStream &stream) {
    const bool moving = stream.speedMoving;
    stream.speedMoving = true;
    if (!stream.speedSettled || stream.sharedSpeed == 1.0) return NO;
    const double semitones = YTKACEYouTubePitchAmount.load();
    if (std::fabs(stream.sharedSpeed - YTKACEPitchWantedSpeed(stream, semitones)) < 0.001) return NO;
    if (moving) stream.unsharedUntilStill = true;
    stream.speedSettled = false;
    return YES;
}

// Once the speed has been still for a moment, queues the audio again if the
// speed could take on more of the pitch than it does. Holding for speed is
// waited out: letting go brings back the speed there was before.
static void YTKACEPitchCheckSpeedSoon(AVSampleBufferAudioRenderer *renderer, uint32_t change) {
    __weak AVSampleBufferAudioRenderer *weakRenderer = renderer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        AVSampleBufferAudioRenderer *current = weakRenderer;
        YTKACEPitchStreamState *state = YTKACEPitchStateOf(current);
        if (state == nil || state.stream->speedChanges.load() != change) return;
        {
            UnfairLockGuard guard(&state.stream->lock);
            state.stream->speedMoving = false;
            state.stream->unsharedUntilStill = false;
        }
        if (YTKACEHoldSpeedActive()) {
            YTKACEPitchCheckSpeedSoon(current, change);
            return;
        }
        if (YTKACEPitchSkipsPlayer(YTKACESponsorActiveController())) return;
        if (YTKACEPitchDropOldSpeed(*state.stream)) YTKACEPitchRequeueYouTubeAudio();
    });
}

// These two run on the main queue, from the setters and from settings that
// write the keys directly; the same value twice does nothing.
static void YTKACEPitchApplyYouTube(double semitones) {
    YTKACEPitchLoadPreferences();
    const double previous = YTKACEYouTubePitchAmount.exchange(semitones);
    if (std::fabs(previous - semitones) < 0.001) return;
    for (AVPlayerItem *item in YTKACEPitchTracked(YTKACEPitchYouTubeItems())) {
        YTKACEApplyPitchToPlayerItem(item, semitones);
    }
    YTKACEPitchScheduleRequeueUnlessShort();
    YTKACEDebugLog(@"pitch", @"YouTube pitch %@", YTKACEPitchText(semitones));
    [NSNotificationCenter.defaultCenter postNotificationName:YTKACEPitchDidChangeNotification object:nil];
}

static void YTKACEPitchApplyFollows(BOOL follows) {
    YTKACEPitchLoadPreferences();
    const bool wanted = follows;
    if (YTKACEFollowsSpeedApplied.exchange(wanted) == wanted) return;
    // At 1x the two algorithms sound the same, so the queued audio can stay,
    // unless it was made for a speed that has only just been left.
    BOOL again = std::fabs(YTKACECurrentPlaybackRate() - 1.0) > 0.01;
    for (AVSampleBufferAudioRenderer *renderer in YTKACEPitchTracked(YTKACEPitchRenderers())) {
        YTKACEPitchStreamState *state = YTKACEPitchStateOf(renderer);
        if (state == nil) continue;
        if (YTKACEPitchDropOldSpeed(*state.stream)) again = YES;
        YTKACEPitchChooseAlgorithm(renderer, *state.stream);
    }
    for (AVPlayerItem *item in YTKACEPitchTracked(YTKACEPitchItems())) {
        YTKACEPitchItemContext *context = objc_getAssociatedObject(item, YTKACEPitchItemKey);
        YTKACEPitchSetItemAlgorithm(item, (follows && !YTKACEPitchIsForShorts(item)) || context.sharesSpeed);
    }
    if (again) YTKACEPitchScheduleRequeueUnlessShort();
    YTKACEDebugLog(@"pitch", @"pitch follows speed %@", follows ? @"on" : @"off");
    [NSNotificationCenter.defaultCenter postNotificationName:YTKACEPitchDidChangeNotification object:nil];
}

double YTKACEYouTubePitch(void) {
    return YTKACEStoredYouTubePitch();
}

void YTKACESetYouTubePitch(double semitones) {
    const double value = YTKACEClampPitch(semitones);
    if (YTKACEPreferenceObject(YTKACEPitchSemitonesKey) == nil ||
        std::fabs(YTKACEStoredYouTubePitch() - value) >= 0.001) {
        YTKACESetPreferenceObject(YTKACEPitchSemitonesKey, @(value));
    }
    YTKACEPitchOnMain(^{
        YTKACEPitchApplyYouTube(YTKACEStoredYouTubePitch());
    });
}

BOOL YTKACEPitchFollowsSpeed(void) {
    return YTKACEStoredFollowsSpeed();
}

void YTKACESetPitchFollowsSpeed(BOOL follows) {
    const BOOL wanted = follows ? YES : NO;
    if (YTKACEStoredFollowsSpeed() != wanted) YTKACESetPreference(YTKACEPitchFollowsSpeedKey, wanted);
    YTKACEPitchOnMain(^{
        YTKACEPitchApplyFollows(YTKACEStoredFollowsSpeed());
    });
}

#pragma mark - Player items

static void YTKACEPitchAttachTap(AVPlayerItem *item, YTKACEPitchItemContext *context) {
    AVAsset *asset = item.asset;
    if (asset == nil) return;
    __weak AVPlayerItem *weakItem = item;
    void (^attach)(void) = ^{
        AVPlayerItem *target = weakItem;
        if (target == nil) return;
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (track == nil) {
            YTKACEDebugLog(@"pitch", @"item %p: no audio track for a tap", (__bridge void *)target);
            return;
        }
        MTAudioProcessingTapCallbacks callbacks = {};
        callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
        callbacks.clientInfo = [context tapClientInfo];
        callbacks.init = YTKACEPitchTapInit;
        callbacks.finalize = YTKACEPitchTapFinalize;
        callbacks.prepare = YTKACEPitchTapPrepare;
        callbacks.unprepare = YTKACEPitchTapUnprepare;
        callbacks.process = YTKACEPitchTapProcess;
        MTAudioProcessingTapRef tap = NULL;
        const OSStatus status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                           kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
        if (status != noErr || tap == NULL) {
            YTKACEDebugLog(@"pitch", @"item %p: tap failed (%d)", (__bridge void *)target, (int)status);
            return;
        }
        AVMutableAudioMixInputParameters *parameters =
            [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        parameters.audioTapProcessor = tap;
        CFRelease(tap);
        // Another track's settings, if the item had any, stay.
        NSMutableArray<AVAudioMixInputParameters *> *inputs = [NSMutableArray array];
        for (AVAudioMixInputParameters *existing in target.audioMix.inputParameters) {
            if (existing.trackID != track.trackID) [inputs addObject:existing];
        }
        [inputs addObject:parameters];
        AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
        mix.inputParameters = inputs;
        target.audioMix = mix;
        YTKACEDebugLog(@"pitch", @"item %p: pitch tap attached", (__bridge void *)target);
    };
    // A remote item's tracks load over the network, never on the caller's thread.
    if ([asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded) {
        attach();
        return;
    }
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), attach);
    }];
}

void YTKACEApplyPitchToPlayerItem(AVPlayerItem *item, double semitones) {
    YTKACEApplyPitchToPlayerItemAtSpeed(item, semitones, 1.0);
}

void YTKACEApplyPitchToPlayerItemAtSpeed(AVPlayerItem *item, double semitones, double speed) {
    if (![item isKindOfClass:AVPlayerItem.class]) return;
    // A Short's item only gets the effects.
    const BOOL shorts = YTKACEPitchIsForShorts(item);
    const double amount = shorts ? 0.0 : YTKACEClampPitch(semitones);
    const BOOL follows = !shorts && YTKACEPitchFollowsSpeed();
    const double shared = follows ? 1.0 : YTKACEPitchSharedSpeed(amount, speed);
    // The effects run in the same tap as the pitch (YTKACEPitchTapProcess), so
    // an item needs one even with the pitch at 0; with everything off no item
    // is tapped and the sound takes the path it always did.
    const BOOL wantsEffects = YTKACEEffectsActive();
    // Tracked even when left alone, so switching follows speed or an effect on
    // reaches it.
    YTKACEPitchTrack(YTKACEPitchItems(), item);
    YTKACEPitchItemContext *context = nil;
    BOOL attach = NO;
    @synchronized (YTKACEPitchItems()) {
        context = objc_getAssociatedObject(item, YTKACEPitchItemKey);
        // No tap until there's something to do; once there, it stays and only
        // its amount changes.
        if (context == nil && (std::fabs(amount) >= 0.001 || wantsEffects)) {
            context = [YTKACEPitchItemContext new];
            AVAsset *asset = item.asset;
            if ([asset isKindOfClass:AVURLAsset.class]) [context readFile:((AVURLAsset *)asset).URL];
            objc_setAssociatedObject(item, YTKACEPitchItemKey, context, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            attach = YES;
        }
    }
    // Never given a pitch and not following speed: the item plays as it
    // always did, its algorithm untouched.
    if (context == nil && !follows) return;
    YTKACEPitchSetItemAlgorithm(item, follows || (context != nil && shared != 1.0));
    if (context == nil) return;
    [context setSemitones:YTKACEPitchLeftAtSpeed(amount, shared) sharedSpeed:shared];
    if (attach) YTKACEPitchAttachTap(item, context);
}

#pragma mark - Hooks

static id YTKACEPitchPlaybackControllerInit(id self, SEL _cmd, id parent, id overlayFactory, id playerView,
                                            id delegate, id viewportSize, id recomposite,
                                            BOOL delayAds, BOOL prefetch, BOOL pictureInPicture) {
    if (OriginalPlaybackControllerInit == NULL) return nil;
    id controller = ((id (*)(id, SEL, id, id, id, id, id, id, BOOL, BOOL, BOOL))OriginalPlaybackControllerInit)(
        self, _cmd, parent, overlayFactory, playerView, delegate, viewportSize, recomposite,
        delayAds, prefetch, pictureInPicture);
    id resources = YTKACEPitchIvar(controller, "_mediaPlayerResources");
    if (resources != nil && parent != nil) {
        YTKACEPitchPlayerReference *reference = [YTKACEPitchPlayerReference new];
        reference.player = parent;
        objc_setAssociatedObject(resources, YTKACEPitchPlayerKey, reference, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return controller;
}

// HAM makes the player's audio track in here, before anything is loaded into
// it, so the mark is there by the time the track makes its renderer.
static void YTKACEPitchSetupAudio(id self, SEL _cmd) {
    if (OriginalSetupAudio != NULL) ((void (*)(id, SEL))OriginalSetupAudio)(self, _cmd);
    if (!YTKACEPitchResourcesAreForShorts(YTKACEPitchIvar(self, "_mediaPlayerResources"))) return;
    YTKACEPitchMarkForShorts(YTKACEPitchIvar(self, "_audioTrackRenderer"));
    YTKACEDebugLog(@"pitch", @"player %p is a Short's, pitch left alone", (__bridge void *)self);
}

static AVSampleBufferAudioRenderer *YTKACEPitchRendererOfTrack(id track) {
    SEL selector = NSSelectorFromString(@"underlyingRenderer");
    if (![track respondsToSelector:selector]) return nil;
    id renderer = ((id (*)(id, SEL))objc_msgSend)(track, selector);
    return [renderer isKindOfClass:AVSampleBufferAudioRenderer.class] ? renderer : nil;
}

// Only HAM's renderers get a state, so the Shorts editor's renderer is left
// alone. A renderer HAM rebuilds is picked up the same way.
static void YTKACEPitchAdoptRenderer(id owner) {
    AVSampleBufferAudioRenderer *renderer = YTKACEPitchRendererOfTrack(owner);
    if (renderer == nil) return;
    YTKACEPitchStreamState *state = YTKACEPitchStateOf(renderer);
    if (state == nil) {
        state = [YTKACEPitchStreamState new];
        objc_setAssociatedObject(renderer, YTKACEPitchStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (YTKACEPitchIsForShorts(owner)) YTKACEPitchMarkForShorts(renderer);
    YTKACEPitchTrack(YTKACEPitchRenderers(), renderer);
    // HAM gives the track its speed before there's a renderer to play it.
    SEL selector = NSSelectorFromString(@"rate");
    if ([owner respondsToSelector:selector]) {
        const float rate = ((float (*)(id, SEL))objc_msgSend)(owner, selector);
        UnfairLockGuard guard(&state.stream->lock);
        if (rate > 0.0f) state.stream->speed = rate;
    }
    // YouTube has just set TimeDomain here.
    YTKACEPitchChooseAlgorithm(renderer, *state.stream);
}

// HAM hands the audio track its speed here, right before the timeline gets it.
static void YTKACEPitchTrackSetRate(id self, SEL _cmd, float rate) {
    AVSampleBufferAudioRenderer *renderer = YTKACEPitchRendererOfTrack(self);
    YTKACEPitchStreamState *state = YTKACEPitchStateOf(renderer);
    BOOL changed = NO;
    BOOL again = NO;
    if (state != nil && !YTKACEPitchIsForShorts(renderer)) {
        RendererStream &stream = *state.stream;
        {
            UnfairLockGuard guard(&stream.lock);
            const double speed = rate > 0.0f ? (double)rate : 1.0;
            changed = std::fabs(stream.speed - speed) > 0.0005;
            stream.speed = speed;
            if (changed) again = YTKACEPitchLeaveOldSpeed(stream);
        }
        if (changed) YTKACEPitchChooseAlgorithm(renderer, stream);
    }
    if (OriginalTrackSetRate != NULL) ((void (*)(id, SEL, float))OriginalTrackSetRate)(self, _cmd, rate);
    if (again) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!YTKACEPitchSkipsPlayer(YTKACESponsorActiveController())) YTKACEPitchRequeueYouTubeAudio();
        });
    }
    if (changed) YTKACEPitchCheckSpeedSoon(renderer, state.stream->speedChanges.fetch_add(1) + 1);
}

static BOOL YTKACEPitchCreateRenderer(id self, SEL _cmd, NSError *__autoreleasing *error) {
    if (OriginalCreateRenderer == NULL) return NO;
    const BOOL created =
        ((BOOL (*)(id, SEL, NSError *__autoreleasing *))OriginalCreateRenderer)(self, _cmd, error);
    if (created) YTKACEPitchAdoptRenderer(self);
    return created;
}

static void YTKACEPitchRendererEnqueue(id self, SEL _cmd, CMSampleBufferRef buffer) {
    if (OriginalRendererEnqueue == NULL) return;
    YTKACEPitchStreamState *state = buffer != NULL ? YTKACEPitchStateOf(self) : nil;
    if (state != nil) {
        RendererStream *stream = state.stream;
        CMSampleBufferRef processed = NULL;
        uint32_t generation = 0;
        // A Short still goes through the effects.
        const double semitones = YTKACEPitchIsForShorts(self) ? 0.0 : YTKACEYouTubePitchAmount.load();
        YTKACEPitchSettleSpeed(self, *stream, semitones);
        if (YTKACEPitchProcessBuffer(*stream, buffer, semitones, &processed, &generation)) {
            if (processed != NULL) {
                // Made before a flush that has since come in: it belongs before it.
                if (stream->generation.load() == generation) {
                    ((void (*)(id, SEL, CMSampleBufferRef))OriginalRendererEnqueue)(self, _cmd, processed);
                }
                CFRelease(processed);
            }
            return;
        }
    }
    ((void (*)(id, SEL, CMSampleBufferRef))OriginalRendererEnqueue)(self, _cmd, buffer);
}

static void YTKACEPitchResetRenderer(id renderer) {
    YTKACEPitchStreamState *state = YTKACEPitchStateOf(renderer);
    if (state != nil) YTKACEPitchResetStream(*state.stream);
}

static void YTKACEPitchRendererFlush(id self, SEL _cmd) {
    YTKACEPitchResetRenderer(self);
    if (OriginalRendererFlush != NULL) ((void (*)(id, SEL))OriginalRendererFlush)(self, _cmd);
}

// YouTube's AVPlayer fallback (AirPlay, offline, DRM, the HLS fix) sets
// TimeDomain on its item in -load.
static void YTKACEPitchAssetPlayerLoad(id self, SEL _cmd) {
    if (OriginalAssetPlayerLoad != NULL) ((void (*)(id, SEL))OriginalAssetPlayerLoad)(self, _cmd);
    SEL selector = NSSelectorFromString(@"playerItem");
    if (![self respondsToSelector:selector]) return;
    id item = ((id (*)(id, SEL))objc_msgSend)(self, selector);
    if (![item isKindOfClass:AVPlayerItem.class]) return;
    YTKACEPitchTrack(YTKACEPitchYouTubeItems(), item);
    // The player it belongs to is its delegate, set before -load.
    id player = YTKACEPitchIvar(self, "_delegate");
    if (YTKACEPitchResourcesAreForShorts(YTKACEPitchIvar(player, "_mediaPlayerResources"))) {
        YTKACEPitchMarkForShorts(item);
    }
    // A tap may not run on HLS; the algorithm still does.
    YTKACEApplyPitchToPlayerItem(item, YTKACEYouTubePitchAmount.load());
}

void YTKACEInstallPitchHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEPitchLoadPreferences();
        const BOOL create = YTKACEInstallInstanceHook(
            @"HAMSBARAudioTrackRenderer", @"createRendererAndReturnError:",
            (IMP)YTKACEPitchCreateRenderer, &OriginalCreateRenderer);
        const BOOL enqueue = YTKACEInstallInstanceHook(
            @"AVSampleBufferAudioRenderer", @"enqueueSampleBuffer:",
            (IMP)YTKACEPitchRendererEnqueue, &OriginalRendererEnqueue);
        const BOOL flush = YTKACEInstallInstanceHook(
            @"AVSampleBufferAudioRenderer", @"flush",
            (IMP)YTKACEPitchRendererFlush, &OriginalRendererFlush);
        const BOOL load = YTKACEInstallInstanceHook(
            @"MLAVAssetPlayer", @"load",
            (IMP)YTKACEPitchAssetPlayerLoad, &OriginalAssetPlayerLoad);
        const BOOL controller = YTKACEInstallInstanceHook(
            @"YTLocalPlaybackController",
            @"initWithParentResponder:overlayFactory:playerView:playbackControllerDelegate:viewportSizeProvider:"
            @"recompositeProvider:shouldDelayAdsPlaybackCoordinatorCreation:shouldEnableMediaDrivenPrefetch:"
            @"enablePictureInPictureSupport:",
            (IMP)YTKACEPitchPlaybackControllerInit, &OriginalPlaybackControllerInit);
        const BOOL audio = YTKACEInstallInstanceHook(
            @"MLHAMQueuePlayer", @"setupAudio",
            (IMP)YTKACEPitchSetupAudio, &OriginalSetupAudio);
        const BOOL rate = YTKACEInstallInstanceHook(
            @"HAMSBARAudioTrackRenderer", @"internalSetRate:",
            (IMP)YTKACEPitchTrackSetRate, &OriginalTrackSetRate);

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        // The system can flush on its own without calling -flush.
        [center addObserverForName:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *note) {
            YTKACEPitchResetRenderer(note.object);
        }];
        // An effect changes the sound just as a pitch does, so the seconds of
        // audio the renderer already holds have to be made again. Dragging a
        // dial comes through as a run of changes: the same wait as a pitch step
        // keeps that to one seek, and a change the ear wouldn't notice (a
        // dial that came back to where it was) to none.
        [center addObserverForName:YTKACEEffectsDidChangeNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *note) {
            (void)note;
            YTKACEPitchOnMain(^{
                const YTKACEEffectSettings settings = YTKACECurrentEffectSettings();
                if (!YTKACEEffectSettingsDiffer(settings, YTKACEPitchQueuedEffects)) return;
                YTKACEPitchQueuedEffects = settings;
                // Items at the original pitch have done without a tap so far.
                for (AVPlayerItem *item in YTKACEPitchTracked(YTKACEPitchItems())) {
                    if (objc_getAssociatedObject(item, YTKACEPitchItemKey) != nil) continue;
                    YTKACEApplyPitchToPlayerItem(item, 0.0);
                }
                YTKACEPitchScheduleRequeue();
            });
        }];
        // Settings write the keys directly.
        [center addObserverForName:YTKACEPreferencesDidChangeNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *note) {
            id key = note.userInfo[@"key"];
            if (![key isKindOfClass:NSString.class]) return;
            if ([key isEqualToString:YTKACEPitchSemitonesKey]) {
                YTKACEPitchOnMain(^{
                    YTKACEPitchApplyYouTube(YTKACEStoredYouTubePitch());
                });
            } else if ([key isEqualToString:YTKACEPitchFollowsSpeedKey]) {
                YTKACEPitchOnMain(^{
                    YTKACEPitchApplyFollows(YTKACEStoredFollowsSpeed());
                });
            }
        }];
        YTKACEDebugLog(@"pitch", @"hooks create=%d enqueue=%d flush=%d load=%d controller=%d audio=%d rate=%d, "
                       @"pitch %@, follows speed %d",
                       create, enqueue, flush, load, controller, audio, rate,
                       YTKACEPitchText(YTKACEYouTubePitchAmount.load()),
                       YTKACEFollowsSpeedApplied.load() ? 1 : 0);
    });
}
