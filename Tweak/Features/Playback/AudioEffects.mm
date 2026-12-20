// Sound effects for the decoded audio, next to the pitch shift: an equalizer,
// reverb, an evened-out volume, stereo width, a slow spin and a quieter vocal.
//
// The whole order is: quieter vocal -> pitch (PitchShift.mm) -> equalizer ->
// reverb -> stereo width -> spin -> leveller -> limiter. The quieter vocal has
// to come first, before the pitch unit: it works by subtracting what both
// channels share, and a phase vocoder makes no promise about keeping the two
// channels in step, so after it there would be nothing left to subtract. That
// part is therefore a plain function the caller runs itself
// (YTKACEApplyVocalReduce), and -processPlanes: picks the chain up at the
// equalizer and carries it to the end.
//
// The equalizer, reverb, leveller and limiter are Apple's audio units, each
// rendered in turn over the same planes; AUGraph has long been deprecated, so
// the units are held one by one and fed through their own input callback. The
// width and the spin are a few multiplications on the samples instead - an
// audio unit would buy nothing there.
#import "AudioEffects.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

NSString *const YTKACEEqualizerPresetKey = @"YTKACE.Preference.Audio.EqualizerPreset";
NSString *const YTKACEEqualizerBassKey = @"YTKACE.Preference.Audio.EqualizerBass";
NSString *const YTKACEEqualizerMidKey = @"YTKACE.Preference.Audio.EqualizerMid";
NSString *const YTKACEEqualizerTrebleKey = @"YTKACE.Preference.Audio.EqualizerTreble";
NSString *const YTKACEReverbPresetKey = @"YTKACE.Preference.Audio.ReverbPreset";
NSString *const YTKACEReverbMixKey = @"YTKACE.Preference.Audio.ReverbMix";
NSString *const YTKACELevellerKey = @"YTKACE.Preference.Audio.Leveller";
NSString *const YTKACEStereoWidthKey = @"YTKACE.Preference.Audio.StereoWidth";
NSString *const YTKACESpinSecondsKey = @"YTKACE.Preference.Audio.SpinSeconds";
NSString *const YTKACEVocalReduceKey = @"YTKACE.Preference.Audio.VocalReduce";
NSString *const YTKACESafeBoostKey = @"YTKACE.Preference.Audio.SafeBoost";
NSString *const YTKACEEffectsDidChangeNotification = @"YTKACE.Audio.EffectsDidChange";

namespace {

// Frames per AudioUnitRender call; also every unit's MaximumFramesPerSlice.
const UInt32 YTKACEEffectsSliceFrames = 4096;
const UInt32 YTKACEEffectsMaxChannels = 8;
// The equalizer's three bands. Low and high are shelves, the middle one a bell.
const UInt32 YTKACEEffectsBands = 3;
// How far a dial can go, each way.
const double YTKACEEffectsMaxDecibels = 12.0;
// A turn slower than this is no turn at all; anything above is brought inside.
const double YTKACEEffectsSpinMinSeconds = 4.0;
const double YTKACEEffectsSpinMaxSeconds = 30.0;
// 100% of "quieter vocal" still leaves a tenth of the middle in. Taking all of
// it out makes the two channels exact opposites, which a mono output (iOS's own
// Mono Audio, some Bluetooth speakers) would add back to near silence.
const double YTKACEEffectsVocalDepth = 0.9;
// Below this the middle is left alone, so the bass and the kick stay whole.
const double YTKACEEffectsVocalCorner = 150.0;
// A biquad's state going denormal is slow on some processors, and silence is
// where that happens.
const float YTKACEEffectsDenormal = 1.0e-20f;

enum : NSInteger {
    YTKACEEqualizerPresetOff = 0,
    YTKACEEqualizerPresetBass = 1,
    YTKACEEqualizerPresetTreble = 2,
    YTKACEEqualizerPresetVoice = 3,
    YTKACEEqualizerPresetRadio = 4,
    YTKACEEqualizerPresetManual = 5,
};

enum : NSInteger {
    YTKACEReverbPresetOff = 0,
    YTKACEReverbPresetRoom = 1,
    YTKACEReverbPresetHall = 2,
    YTKACEReverbPresetCathedral = 3,
};

enum : NSInteger {
    YTKACELevellerOff = 0,
    YTKACELevellerLight = 1,
    YTKACELevellerMedium = 2,
    YTKACELevellerStrong = 3,
};

// The three dials, in dB, whatever asked for them.
struct EqualizerCurve {
    double bass = 0.0;
    double mid = 0.0;
    double treble = 0.0;
};

// What tells one room from another: how long the low end rings, and how far
// apart the early reflections sit.
struct ReverbRoom {
    double decay = 1.0;
    double maxDelay = 0.05;
};

// The dynamics processor has no ratio of its own: a smaller head room is a
// harder squeeze, and the gain makes up for what the squeeze took away.
struct LevellerShape {
    double threshold = -20.0;
    double headRoom = 5.0;
    double attack = 0.01;
    double release = 0.2;
    double gain = 0.0;
};

double YTKACEEffectsClamp(double value, double low, double high) {
    if (!std::isfinite(value)) return low;
    return std::min(std::max(value, low), high);
}

bool YTKACEEffectsSame(double first, double second) {
    return std::fabs(first - second) < 0.01;
}

double YTKACEEffectsPreferenceDouble(NSString *key, double fallback) {
    id value = YTKACEPreferenceObject(key);
    if (![value isKindOfClass:NSNumber.class]) return fallback;
    const double number = [(NSNumber *)value doubleValue];
    return std::isfinite(number) ? number : fallback;
}

NSInteger YTKACEEffectsPreferenceInteger(NSString *key, NSInteger low, NSInteger high) {
    id value = YTKACEPreferenceObject(key);
    if (![value isKindOfClass:NSNumber.class]) return low;
    const NSInteger number = [(NSNumber *)value integerValue];
    return std::min(std::max(number, low), high);
}

// 0 means off; anything on is brought into the range the spin can run at.
double YTKACEEffectsSpinSeconds(double seconds) {
    if (!(seconds > 0.0)) return 0.0;
    return YTKACEEffectsClamp(seconds, YTKACEEffectsSpinMinSeconds, YTKACEEffectsSpinMaxSeconds);
}

EqualizerCurve YTKACEEffectsEqualizerCurve(const YTKACEEffectSettings &settings) {
    EqualizerCurve curve;
    switch (settings.equalizerPreset) {
        case YTKACEEqualizerPresetBass:
            curve.bass = 6.0;
            curve.mid = -1.0;
            curve.treble = 0.0;
            break;
        case YTKACEEqualizerPresetTreble:
            curve.bass = 0.0;
            curve.mid = -1.0;
            curve.treble = 6.0;
            break;
        case YTKACEEqualizerPresetVoice:
            curve.bass = -3.0;
            curve.mid = 4.0;
            curve.treble = 2.0;
            break;
        case YTKACEEqualizerPresetRadio:
            // A small speaker: no bottom, no top, all middle.
            curve.bass = -9.0;
            curve.mid = 3.0;
            curve.treble = -9.0;
            break;
        case YTKACEEqualizerPresetManual:
            curve.bass = settings.bass;
            curve.mid = settings.mid;
            curve.treble = settings.treble;
            break;
        default:
            break;
    }
    return curve;
}

ReverbRoom YTKACEEffectsReverbRoom(NSInteger preset) {
    ReverbRoom room;
    switch (preset) {
        case YTKACEReverbPresetHall:
            room.decay = 2.2;
            room.maxDelay = 0.08;
            break;
        case YTKACEReverbPresetCathedral:
            room.decay = 5.0;
            room.maxDelay = 0.15;
            break;
        case YTKACEReverbPresetRoom:
        default:
            room.decay = 0.8;
            room.maxDelay = 0.03;
            break;
    }
    return room;
}

LevellerShape YTKACEEffectsLevellerShape(NSInteger level) {
    LevellerShape shape;
    switch (level) {
        case YTKACELevellerMedium:
            shape.threshold = -24.0;
            shape.headRoom = 5.0;
            shape.attack = 0.01;
            shape.release = 0.2;
            shape.gain = 5.0;
            break;
        case YTKACELevellerStrong:
            shape.threshold = -30.0;
            shape.headRoom = 2.5;
            shape.attack = 0.005;
            shape.release = 0.15;
            shape.gain = 8.0;
            break;
        case YTKACELevellerLight:
        default:
            shape.threshold = -18.0;
            shape.headRoom = 8.0;
            shape.attack = 0.02;
            shape.release = 0.25;
            shape.gain = 2.0;
            break;
    }
    return shape;
}

bool YTKACEEffectsEqualizerActive(const YTKACEEffectSettings &settings) {
    if (settings.equalizerPreset == YTKACEEqualizerPresetManual) {
        const EqualizerCurve curve = YTKACEEffectsEqualizerCurve(settings);
        return !YTKACEEffectsSame(curve.bass, 0.0) || !YTKACEEffectsSame(curve.mid, 0.0) ||
            !YTKACEEffectsSame(curve.treble, 0.0);
    }
    return settings.equalizerPreset != YTKACEEqualizerPresetOff;
}

bool YTKACEEffectsReverbActive(const YTKACEEffectSettings &settings) {
    return settings.reverbPreset != YTKACEReverbPresetOff && settings.reverbMix > 0.5;
}

bool YTKACEEffectsWidthActive(const YTKACEEffectSettings &settings) {
    return !YTKACEEffectsSame(settings.stereoWidth, 100.0);
}

AudioStreamBasicDescription YTKACEEffectsFloatFormat(double sampleRate, UInt32 channels) {
    AudioStreamBasicDescription format = {};
    format.mSampleRate = sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = channels;
    format.mBitsPerChannel = 32;
    format.mBytesPerFrame = (UInt32)sizeof(float);
    format.mBytesPerPacket = format.mBytesPerFrame;
    return format;
}

AudioBufferList *YTKACEEffectsBufferList(std::vector<uint8_t> &storage, UInt32 buffers) {
    const size_t bytes = offsetof(AudioBufferList, mBuffers) +
        sizeof(AudioBuffer) * std::max<UInt32>(buffers, 1);
    if (storage.size() < bytes) storage.resize(bytes);
    AudioBufferList *list = reinterpret_cast<AudioBufferList *>(storage.data());
    list->mNumberBuffers = buffers;
    return list;
}

// Moves the sound slowly around the head. Equal power, so the loudness holds
// while it turns, and the angle comes from how many frames have played, so one
// slice carries on where the last one left off.
void YTKACEEffectsApplySpin(float *const *planes, UInt32 frames, UInt32 channels,
                            int64_t position, double seconds, double sampleRate) {
    if (planes == nullptr || channels != 2 || frames == 0) return;
    if (!(seconds > 0.0) || !(sampleRate > 0.0)) return;
    float *left = planes[0];
    float *right = planes[1];
    if (left == nullptr || right == nullptr) return;
    const double cycle = seconds * sampleRate;
    double turn = std::fmod((double)position, cycle) / cycle;
    if (turn < 0.0) turn += 1.0;
    const double step = 1.0 / cycle;
    for (UInt32 index = 0; index < frames; index++) {
        const double pan = std::sin(turn * 2.0 * M_PI);
        const double angle = (pan + 1.0) * (M_PI / 4.0);
        left[index] *= (float)std::cos(angle);
        right[index] *= (float)std::sin(angle);
        turn += step;
        if (turn >= 1.0) turn -= 1.0;
    }
}

OSStatus YTKACEEffectsProvideInput(void *refCon,
                                   AudioUnitRenderActionFlags *actionFlags,
                                   const AudioTimeStamp *timeStamp,
                                   UInt32 bus,
                                   UInt32 frames,
                                   AudioBufferList *data);

// One stream's effects. Each unit keeps its own render clock, and the slice a
// unit is about to read sits in `input_`, where its input callback can find it.
class EffectChain {
public:
    EffectChain() = default;
    ~EffectChain() { teardown(); }
    EffectChain(const EffectChain &) = delete;
    EffectChain &operator=(const EffectChain &) = delete;

    bool prepare(double sampleRate, UInt32 channels) {
        teardown();
        if (!(sampleRate > 0.0) || channels == 0 || channels > YTKACEEffectsMaxChannels) {
            YTKACEDebugLog(@"fx", @"no chain for %.0f Hz %u ch", sampleRate, (unsigned)channels);
            return false;
        }
        sampleRate_ = sampleRate;
        channels_ = channels;
        input_.assign(channels, std::vector<float>(YTKACEEffectsSliceFrames, 0.0f));
        consumed_ = 0;
        ready_ = true;
        broken_ = false;
        YTKACEDebugLog(@"fx", @"chain for %.0f Hz %u ch, planar float", sampleRate, (unsigned)channels);
        // Make what the settings ask for now, so the first buffer doesn't pay
        // for it; whatever is turned on later is made when it is first needed.
        const YTKACEEffectSettings settings = YTKACECurrentEffectSettings();
        bool made = true;
        if (YTKACEEffectsEqualizerActive(settings)) {
            made = ensureUnit(equalizer_, kAudioUnitSubType_NBandEQ, @"equalizer");
        }
        if (made && YTKACEEffectsReverbActive(settings)) {
            made = ensureUnit(reverb_, kAudioUnitSubType_Reverb2, @"reverb");
        }
        if (made && settings.leveller != YTKACELevellerOff) {
            made = ensureUnit(leveller_, kAudioUnitSubType_DynamicsProcessor, @"leveller");
        }
        if (made && settings.safeBoost) {
            made = ensureUnit(limiter_, kAudioUnitSubType_PeakLimiter, @"limiter");
        }
        if (!made) {
            teardown();
            return false;
        }
        return true;
    }

    bool process(float *const *planes, UInt32 frames, int64_t position,
                 const YTKACEEffectSettings &settings) {
        if (!ready_ || broken_) return false;
        if (frames == 0) return true;
        if (planes == nullptr) return false;
        for (UInt32 channel = 0; channel < channels_; channel++) {
            if (planes[channel] == nullptr) return false;
        }

        if (YTKACEEffectsEqualizerActive(settings)) {
            if (!ensureUnit(equalizer_, kAudioUnitSubType_NBandEQ, @"equalizer")) {
                return breakChain(@"equalizer");
            }
            applyEqualizer(settings);
            if (!renderUnit(equalizer_, @"equalizer", planes, frames)) return breakChain(@"equalizer");
        }
        if (YTKACEEffectsReverbActive(settings)) {
            if (!ensureUnit(reverb_, kAudioUnitSubType_Reverb2, @"reverb")) {
                return breakChain(@"reverb");
            }
            applyReverb(settings);
            if (!renderUnit(reverb_, @"reverb", planes, frames)) return breakChain(@"reverb");
        }
        if (YTKACEEffectsWidthActive(settings)) {
            YTKACEApplyStereoWidth(planes, frames, channels_, settings.stereoWidth);
        }
        YTKACEEffectsApplySpin(planes, frames, channels_, position, settings.spinSeconds, sampleRate_);
        if (settings.leveller != YTKACELevellerOff) {
            if (!ensureUnit(leveller_, kAudioUnitSubType_DynamicsProcessor, @"leveller")) {
                return breakChain(@"leveller");
            }
            applyLeveller(settings);
            if (!renderUnit(leveller_, @"leveller", planes, frames)) return breakChain(@"leveller");
        }
        // Last, so it holds down whatever everything above added.
        if (settings.safeBoost) {
            if (!ensureUnit(limiter_, kAudioUnitSubType_PeakLimiter, @"limiter")) {
                return breakChain(@"limiter");
            }
            if (!renderUnit(limiter_, @"limiter", planes, frames)) return breakChain(@"limiter");
        }
        return true;
    }

    void reset() {
        resetUnit(equalizer_);
        resetUnit(reverb_);
        resetUnit(leveller_);
        resetUnit(limiter_);
        for (std::vector<float> &plane : input_) {
            std::fill(plane.begin(), plane.end(), 0.0f);
        }
        consumed_ = 0;
    }

    UInt32 tailFrames() const {
        if (!ready_) return 0;
        const YTKACEEffectSettings settings = YTKACECurrentEffectSettings();
        if (!YTKACEEffectsReverbActive(settings)) return 0;
        const ReverbRoom room = YTKACEEffectsReverbRoom(settings.reverbPreset);
        // The quieter the reverb is mixed in, the sooner its tail stops
        // mattering; six seconds is as long as anything here rings.
        const double seconds = std::min(room.decay * (settings.reverbMix / 100.0), 6.0);
        return (UInt32)std::llround(seconds * sampleRate_);
    }

    // A unit asking for input, from inside AudioUnitRender.
    OSStatus provideInput(AudioBufferList *data, UInt32 frames) {
        const size_t capacity = input_.empty() ? 0 : input_[0].size();
        if (data->mNumberBuffers != channels_ || consumed_ + frames > capacity) {
            // More than the slice that was staged: hand back silence rather
            // than somebody else's samples, and let the render fail.
            for (UInt32 channel = 0; channel < data->mNumberBuffers; channel++) {
                AudioBuffer &buffer = data->mBuffers[channel];
                if (buffer.mData != nullptr) memset(buffer.mData, 0, buffer.mDataByteSize);
            }
            return kAudio_ParamError;
        }
        for (UInt32 channel = 0; channel < channels_; channel++) {
            AudioBuffer &buffer = data->mBuffers[channel];
            float *source = input_[channel].data() + consumed_;
            if (buffer.mData == nullptr) {
                // The unit is happy to read out of our own working area.
                buffer.mData = source;
            } else if (buffer.mData != source) {
                memcpy(buffer.mData, source, frames * sizeof(float));
            }
            buffer.mNumberChannels = 1;
            buffer.mDataByteSize = (UInt32)(frames * sizeof(float));
        }
        consumed_ += frames;
        return noErr;
    }

private:
    struct EffectUnit {
        AudioUnit unit = nullptr;
        // Its own clock, in frames: audio units want the time to move forward.
        Float64 time = 0.0;
    };

    bool breakChain(NSString *reason) {
        broken_ = true;
        YTKACEDebugLog(@"fx", @"chain off, %@ failed", reason);
        return false;
    }

    void resetUnit(EffectUnit &slot) {
        if (slot.unit == nullptr) return;
        AudioUnitReset(slot.unit, kAudioUnitScope_Global, 0);
        slot.time = 0.0;
    }

    void disposeUnit(EffectUnit &slot) {
        if (slot.unit != nullptr) {
            AudioUnitUninitialize(slot.unit);
            AudioComponentInstanceDispose(slot.unit);
        }
        slot.unit = nullptr;
        slot.time = 0.0;
    }

    void teardown() {
        disposeUnit(equalizer_);
        disposeUnit(reverb_);
        disposeUnit(leveller_);
        disposeUnit(limiter_);
        input_.clear();
        consumed_ = 0;
        sampleRate_ = 0.0;
        channels_ = 0;
        ready_ = false;
        broken_ = false;
        appliedEqualizerPreset_ = -1;
        appliedCurve_ = EqualizerCurve();
        appliedReverbPreset_ = -1;
        appliedReverbMix_ = -1.0;
        appliedLeveller_ = -1;
    }

    bool ensureUnit(EffectUnit &slot, OSType subType, NSString *name) {
        if (slot.unit != nullptr) return true;
        if (!ready_) return false;
        AudioComponentDescription description = {};
        description.componentType = kAudioUnitType_Effect;
        description.componentSubType = subType;
        description.componentManufacturer = kAudioUnitManufacturer_Apple;
        AudioComponent component = AudioComponentFindNext(nullptr, &description);
        if (component == nullptr) {
            YTKACEDebugLog(@"fx", @"%@ unit missing", name);
            return false;
        }
        AudioUnit unit = nullptr;
        OSStatus status = AudioComponentInstanceNew(component, &unit);
        if (status != noErr || unit == nullptr) {
            YTKACEDebugLog(@"fx", @"%@ unit not made, %d", name, (int)status);
            return false;
        }
        if (subType == kAudioUnitSubType_NBandEQ) {
            // Three bands, and only an uninitialized unit takes the count.
            const UInt32 bands = YTKACEEffectsBands;
            const OSStatus bandStatus = AudioUnitSetProperty(unit, kAUNBandEQProperty_NumberOfBands,
                                                             kAudioUnitScope_Global, 0,
                                                             &bands, sizeof(bands));
            if (bandStatus != noErr) {
                YTKACEDebugLog(@"fx", @"equalizer kept its own bands, %d", (int)bandStatus);
            }
        }
        const AudioStreamBasicDescription format = YTKACEEffectsFloatFormat(sampleRate_, channels_);
        const UInt32 maximumFrames = YTKACEEffectsSliceFrames;
        AURenderCallbackStruct input = {};
        input.inputProc = YTKACEEffectsProvideInput;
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
            YTKACEDebugLog(@"fx", @"%@ turned down %.0f Hz %u ch, %d", name, sampleRate_,
                           (unsigned)channels_, (int)status);
            return false;
        }
        slot.unit = unit;
        slot.time = 0.0;
        if (subType == kAudioUnitSubType_NBandEQ) layOutEqualizer();
        YTKACEDebugLog(@"fx", @"%@ ready", name);
        return true;
    }

    // Where the three bands sit. Only their gains move after this.
    void layOutEqualizer() {
        // A band above the stream's own top end is refused, and a low-rate
        // stream (HE-AAC) has a low top end.
        const double ceiling = sampleRate_ * 0.45;
        const double frequencies[YTKACEEffectsBands] = { 120.0, 1500.0, 8000.0 };
        const long types[YTKACEEffectsBands] = {
            kAUNBandEQFilterType_LowShelf,
            kAUNBandEQFilterType_Parametric,
            kAUNBandEQFilterType_HighShelf,
        };
        for (UInt32 band = 0; band < YTKACEEffectsBands; band++) {
            AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_FilterType + band,
                                  kAudioUnitScope_Global, 0,
                                  (AudioUnitParameterValue)types[band], 0);
            AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_Frequency + band,
                                  kAudioUnitScope_Global, 0,
                                  (AudioUnitParameterValue)std::min(frequencies[band], ceiling), 0);
            // Bands start bypassed; a gain of its own wakes one up.
            AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_BypassBand + band,
                                  kAudioUnitScope_Global, 0, 1.0f, 0);
        }
        // An octave around 1.5 kHz is about where a voice's body sits.
        AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_Bandwidth + 1,
                              kAudioUnitScope_Global, 0, 1.0f, 0);
    }

    void applyEqualizer(const YTKACEEffectSettings &settings) {
        const EqualizerCurve curve = YTKACEEffectsEqualizerCurve(settings);
        if (settings.equalizerPreset == appliedEqualizerPreset_ &&
            YTKACEEffectsSame(curve.bass, appliedCurve_.bass) &&
            YTKACEEffectsSame(curve.mid, appliedCurve_.mid) &&
            YTKACEEffectsSame(curve.treble, appliedCurve_.treble)) {
            return;
        }
        YTKACEDebugLog(@"fx", @"equalizer %ld: %.1f/%.1f/%.1f dB", (long)settings.equalizerPreset,
                       curve.bass, curve.mid, curve.treble);
        const double gains[YTKACEEffectsBands] = { curve.bass, curve.mid, curve.treble };
        for (UInt32 band = 0; band < YTKACEEffectsBands; band++) {
            const bool flat = YTKACEEffectsSame(gains[band], 0.0);
            AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_BypassBand + band,
                                  kAudioUnitScope_Global, 0, flat ? 1.0f : 0.0f, 0);
            if (!flat) {
                AudioUnitSetParameter(equalizer_.unit, kAUNBandEQParam_Gain + band,
                                      kAudioUnitScope_Global, 0,
                                      (AudioUnitParameterValue)gains[band], 0);
            }
        }
        appliedEqualizerPreset_ = settings.equalizerPreset;
        appliedCurve_ = curve;
    }

    void applyReverb(const YTKACEEffectSettings &settings) {
        if (settings.reverbPreset == appliedReverbPreset_ &&
            YTKACEEffectsSame(settings.reverbMix, appliedReverbMix_)) {
            return;
        }
        const ReverbRoom room = YTKACEEffectsReverbRoom(settings.reverbPreset);
        YTKACEDebugLog(@"fx", @"reverb %ld: %.0f%% wet, %.1f s", (long)settings.reverbPreset,
                       settings.reverbMix, room.decay);
        AudioUnitSetParameter(reverb_.unit, kReverb2Param_DryWetMix, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)settings.reverbMix, 0);
        AudioUnitSetParameter(reverb_.unit, kReverb2Param_DecayTimeAt0Hz, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)room.decay, 0);
        AudioUnitSetParameter(reverb_.unit, kReverb2Param_MaxDelayTime, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)room.maxDelay, 0);
        appliedReverbPreset_ = settings.reverbPreset;
        appliedReverbMix_ = settings.reverbMix;
    }

    void applyLeveller(const YTKACEEffectSettings &settings) {
        if (settings.leveller == appliedLeveller_) return;
        const LevellerShape shape = YTKACEEffectsLevellerShape(settings.leveller);
        YTKACEDebugLog(@"fx", @"leveller %ld: %.0f dB threshold, %.1f dB head room",
                       (long)settings.leveller, shape.threshold, shape.headRoom);
        AudioUnitSetParameter(leveller_.unit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)shape.threshold, 0);
        AudioUnitSetParameter(leveller_.unit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)shape.headRoom, 0);
        AudioUnitSetParameter(leveller_.unit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)shape.attack, 0);
        AudioUnitSetParameter(leveller_.unit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)shape.release, 0);
        AudioUnitSetParameter(leveller_.unit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0,
                              (AudioUnitParameterValue)shape.gain, 0);
        appliedLeveller_ = settings.leveller;
    }

    bool renderUnit(EffectUnit &slot, NSString *name, float *const *planes, UInt32 frames) {
        if (slot.unit == nullptr || input_.size() < channels_) return false;
        AudioBufferList *list = YTKACEEffectsBufferList(listStorage_, channels_);
        UInt32 done = 0;
        while (done < frames) {
            const UInt32 slice = std::min<UInt32>(frames - done, YTKACEEffectsSliceFrames);
            // Stage the slice where the input callback reads from: the unit
            // pulls its input while it writes over the planes.
            for (UInt32 channel = 0; channel < channels_; channel++) {
                std::vector<float> &staged = input_[channel];
                memcpy(staged.data(), planes[channel] + done, slice * sizeof(float));
                if (slice < staged.size()) {
                    memset(staged.data() + slice, 0, (staged.size() - slice) * sizeof(float));
                }
                list->mBuffers[channel].mNumberChannels = 1;
                list->mBuffers[channel].mDataByteSize = (UInt32)(slice * sizeof(float));
                list->mBuffers[channel].mData = planes[channel] + done;
            }
            consumed_ = 0;
            AudioTimeStamp stamp = {};
            stamp.mSampleTime = slot.time;
            stamp.mFlags = kAudioTimeStampSampleTimeValid;
            AudioUnitRenderActionFlags flags = 0;
            const OSStatus status = AudioUnitRender(slot.unit, &flags, &stamp, 0, slice, list);
            if (status != noErr) {
                YTKACEDebugLog(@"fx", @"%@ render %d", name, (int)status);
                return false;
            }
            for (UInt32 channel = 0; channel < channels_; channel++) {
                float *target = planes[channel] + done;
                const void *rendered = list->mBuffers[channel].mData;
                // The unit may answer with its own buffers.
                if (rendered != nullptr && rendered != target) {
                    memcpy(target, rendered, slice * sizeof(float));
                }
            }
            slot.time += slice;
            done += slice;
        }
        return true;
    }

    double sampleRate_ = 0.0;
    UInt32 channels_ = 0;
    bool ready_ = false;
    // A render went wrong: the caller passes the sound through from now on.
    bool broken_ = false;

    EffectUnit equalizer_;
    EffectUnit reverb_;
    EffectUnit leveller_;
    EffectUnit limiter_;

    // What the units were last set to, so a slice that changes nothing costs
    // no parameter calls.
    NSInteger appliedEqualizerPreset_ = -1;
    EqualizerCurve appliedCurve_;
    NSInteger appliedReverbPreset_ = -1;
    double appliedReverbMix_ = -1.0;
    NSInteger appliedLeveller_ = -1;

    // The slice a unit reads through its input callback, and how much of it
    // the unit has taken.
    std::vector<std::vector<float>> input_;
    size_t consumed_ = 0;
    std::vector<uint8_t> listStorage_;
};

OSStatus YTKACEEffectsProvideInput(void *refCon,
                                   AudioUnitRenderActionFlags *actionFlags,
                                   const AudioTimeStamp *timeStamp,
                                   UInt32 bus,
                                   UInt32 frames,
                                   AudioBufferList *data) {
    (void)actionFlags;
    (void)timeStamp;
    (void)bus;
    EffectChain *chain = static_cast<EffectChain *>(refCon);
    if (chain == nullptr || data == nullptr) return kAudio_ParamError;
    return chain->provideInput(data, frames);
}

// Settings are written straight to the keys, so the sound follows them from
// here. Started the first time anything asks what the settings are, because
// this file has no install function of its own.
void YTKACEEffectsWatchPreferences(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:YTKACEPreferencesDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            id key = note.userInfo[@"key"];
            if (![key isKindOfClass:NSString.class]) return;
            NSString *name = (NSString *)key;
            // The master switch counts too: with the tweak off, nothing here
            // touches the sound.
            if (![name isEqualToString:YTKACEEqualizerPresetKey] &&
                ![name isEqualToString:YTKACEEqualizerBassKey] &&
                ![name isEqualToString:YTKACEEqualizerMidKey] &&
                ![name isEqualToString:YTKACEEqualizerTrebleKey] &&
                ![name isEqualToString:YTKACEReverbPresetKey] &&
                ![name isEqualToString:YTKACEReverbMixKey] &&
                ![name isEqualToString:YTKACELevellerKey] &&
                ![name isEqualToString:YTKACEStereoWidthKey] &&
                ![name isEqualToString:YTKACESpinSecondsKey] &&
                ![name isEqualToString:YTKACEVocalReduceKey] &&
                ![name isEqualToString:YTKACESafeBoostKey] &&
                ![name isEqualToString:YTKACEMasterEnabledKey]) {
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter
                    postNotificationName:YTKACEEffectsDidChangeNotification
                                  object:nil];
            });
        }];
    });
}

}  // namespace

#pragma mark - Settings

YTKACEEffectSettings YTKACECurrentEffectSettings(void) {
    YTKACEEffectsWatchPreferences();
    YTKACEEffectSettings settings = {};
    settings.stereoWidth = 100.0;
    // One switch turns the whole tweak off, this included: with it off the
    // audio path is left alone and nothing is decoded for us.
    if (!YTKACEMasterEnabled()) return settings;
    settings.equalizerPreset = YTKACEEffectsPreferenceInteger(YTKACEEqualizerPresetKey,
                                                              YTKACEEqualizerPresetOff,
                                                              YTKACEEqualizerPresetManual);
    settings.bass = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEEqualizerBassKey, 0.0),
                                       -YTKACEEffectsMaxDecibels, YTKACEEffectsMaxDecibels);
    settings.mid = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEEqualizerMidKey, 0.0),
                                      -YTKACEEffectsMaxDecibels, YTKACEEffectsMaxDecibels);
    settings.treble = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEEqualizerTrebleKey, 0.0),
                                         -YTKACEEffectsMaxDecibels, YTKACEEffectsMaxDecibels);
    settings.reverbPreset = YTKACEEffectsPreferenceInteger(YTKACEReverbPresetKey,
                                                           YTKACEReverbPresetOff,
                                                           YTKACEReverbPresetCathedral);
    settings.reverbMix = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEReverbMixKey, 0.0),
                                            0.0, 100.0);
    settings.leveller = YTKACEEffectsPreferenceInteger(YTKACELevellerKey, YTKACELevellerOff,
                                                       YTKACELevellerStrong);
    settings.stereoWidth = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEStereoWidthKey, 100.0),
                                              0.0, 200.0);
    settings.spinSeconds = YTKACEEffectsSpinSeconds(
        YTKACEEffectsPreferenceDouble(YTKACESpinSecondsKey, 0.0));
    settings.vocalReduce = YTKACEEffectsClamp(YTKACEEffectsPreferenceDouble(YTKACEVocalReduceKey, 0.0),
                                              0.0, 100.0);
    settings.safeBoost = YTKACEFeatureEnabled(YTKACESafeBoostKey);
    return settings;
}

BOOL YTKACEEffectSettingsActive(YTKACEEffectSettings settings) {
    if (YTKACEEffectsEqualizerActive(settings)) return YES;
    if (YTKACEEffectsReverbActive(settings)) return YES;
    if (settings.leveller != YTKACELevellerOff) return YES;
    if (YTKACEEffectsWidthActive(settings)) return YES;
    if (settings.spinSeconds > 0.0) return YES;
    if (settings.vocalReduce > 0.5) return YES;
    return settings.safeBoost ? YES : NO;
}

BOOL YTKACEEffectsActive(void) {
    return YTKACEEffectSettingsActive(YTKACECurrentEffectSettings());
}

BOOL YTKACEEffectSettingsDiffer(YTKACEEffectSettings a, YTKACEEffectSettings b) {
    const BOOL activeA = YTKACEEffectSettingsActive(a);
    const BOOL activeB = YTKACEEffectSettingsActive(b);
    if (!activeA && !activeB) return NO;
    if (activeA != activeB) return YES;
    // Only what is turned on counts: the dials behind a preset that doesn't
    // use them change nothing anybody can hear.
    const bool equalizerA = YTKACEEffectsEqualizerActive(a);
    if (equalizerA != YTKACEEffectsEqualizerActive(b)) return YES;
    if (equalizerA) {
        const EqualizerCurve curveA = YTKACEEffectsEqualizerCurve(a);
        const EqualizerCurve curveB = YTKACEEffectsEqualizerCurve(b);
        if (!YTKACEEffectsSame(curveA.bass, curveB.bass) ||
            !YTKACEEffectsSame(curveA.mid, curveB.mid) ||
            !YTKACEEffectsSame(curveA.treble, curveB.treble)) {
            return YES;
        }
    }
    const bool reverbA = YTKACEEffectsReverbActive(a);
    if (reverbA != YTKACEEffectsReverbActive(b)) return YES;
    if (reverbA && (a.reverbPreset != b.reverbPreset ||
                    !YTKACEEffectsSame(a.reverbMix, b.reverbMix))) {
        return YES;
    }
    if (a.leveller != b.leveller) return YES;
    if (!YTKACEEffectsSame(a.stereoWidth, b.stereoWidth)) return YES;
    if (!YTKACEEffectsSame(a.spinSeconds, b.spinSeconds)) return YES;
    if (!YTKACEEffectsSame(a.vocalReduce, b.vocalReduce)) return YES;
    return (a.safeBoost ? YES : NO) != (b.safeBoost ? YES : NO);
}

#pragma mark - Sample arithmetic

void YTKACEApplyVocalReduce(float *const *planes, UInt32 frames, UInt32 channels,
                            double amount, double sampleRate) {
    // Only a stereo picture has a middle to take out. In mono the two channels
    // are the same and the whole thing would cancel to silence; with more than
    // two the channel order isn't ours to assume.
    if (planes == nullptr || channels != 2 || frames == 0) return;
    const double depth = YTKACEEffectsClamp(amount, 0.0, 100.0) / 100.0 * YTKACEEffectsVocalDepth;
    if (!(depth > 0.0)) return;
    if (!(sampleRate > 4.0 * YTKACEEffectsVocalCorner)) return;
    float *left = planes[0];
    float *right = planes[1];
    if (left == nullptr || right == nullptr) return;

    // The middle, high-passed once and subtracted from both sides. Below the
    // corner the filter gives nothing back, so the bass and the kick come out
    // of the arithmetic untouched - the same as keeping the low band, but
    // without a crossover's seam.
    //
    // RBJ's second-order high pass, Q = 1/sqrt(2) (a Butterworth corner).
    const double w0 = 2.0 * M_PI * YTKACEEffectsVocalCorner / sampleRate;
    const double cs = std::cos(w0);
    const double alpha = std::sin(w0) / (2.0 * (1.0 / std::sqrt(2.0)));
    const double a0 = 1.0 + alpha;
    const float b0 = (float)(((1.0 + cs) / 2.0) / a0);
    const float b1 = (float)((-(1.0 + cs)) / a0);
    const float b2 = b0;
    const float a1 = (float)((-2.0 * cs) / a0);
    const float a2 = (float)((1.0 - alpha) / a0);

    // There is nowhere to keep the filter's state between calls, so it starts
    // each one already settled on the first sample: for a steady input a high
    // pass answers nothing, and these are the two state values that say so.
    // What is left is a millisecond or so of error wherever the bass moved
    // across the seam, instead of a full step every time.
    const float first = 0.5f * (left[0] + right[0]);
    float z1 = -b0 * first;
    float z2 = b2 * first;
    for (UInt32 index = 0; index < frames; index++) {
        const float middle = 0.5f * (left[index] + right[index]);
        // Transposed direct form II: two state values, and the coefficients
        // multiply the input and the output rather than a delay line.
        const float band = b0 * middle + z1;
        z1 = b1 * middle - a1 * band + z2;
        z2 = b2 * middle - a2 * band;
        if (std::fabs(z1) < YTKACEEffectsDenormal) z1 = 0.0f;
        if (std::fabs(z2) < YTKACEEffectsDenormal) z2 = 0.0f;
        const float taken = (float)depth * band;
        left[index] -= taken;
        right[index] -= taken;
    }
}

void YTKACEApplyStereoWidth(float *const *planes, UInt32 frames, UInt32 channels, double width) {
    if (planes == nullptr || channels != 2 || frames == 0) return;
    // The same test as the one that decides the width is doing something at
    // all, so the two can't disagree over a hair either side of 100%.
    const double percent = YTKACEEffectsClamp(width, 0.0, 200.0);
    if (YTKACEEffectsSame(percent, 100.0)) return;
    float *left = planes[0];
    float *right = planes[1];
    if (left == nullptr || right == nullptr) return;
    // Keep the middle, scale what the two channels differ by: none of it is
    // mono, twice as much is wide.
    const float scale = (float)(percent / 100.0);
    for (UInt32 index = 0; index < frames; index++) {
        const float middle = 0.5f * (left[index] + right[index]);
        const float side = 0.5f * (left[index] - right[index]) * scale;
        left[index] = middle + side;
        right[index] = middle - side;
    }
}

#pragma mark - The chain

@implementation YTKACEEffectChain {
    EffectChain *_chain;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _chain = new EffectChain();
    }
    return self;
}

- (void)dealloc {
    delete _chain;
}

- (BOOL)prepareWithSampleRate:(double)sampleRate channels:(UInt32)channels {
    return _chain->prepare(sampleRate, channels) ? YES : NO;
}

- (BOOL)processPlanes:(float *const *)planes
               frames:(UInt32)frames
             position:(int64_t)position
             settings:(YTKACEEffectSettings)settings {
    return _chain->process(planes, frames, position, settings) ? YES : NO;
}

- (void)reset {
    _chain->reset();
}

- (UInt32)tailFrames {
    return _chain->tailFrames();
}

@end
