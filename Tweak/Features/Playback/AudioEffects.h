#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

// Sound effects for YouTube's player and the library's: an equalizer, reverb,
// evened-out volume, stereo width, a slow spin, and a quieter vocal. They run
// on the decoded audio next to the pitch shift (PitchShift.mm), so one
// decode serves them all.

// Equalizer: a preset, or the three dials when the preset is Manual.
// 0 off, 1 more bass, 2 more treble, 3 clearer voice, 4 radio, 5 manual.
FOUNDATION_EXPORT NSString *const YTKACEEqualizerPresetKey;
// Each −12...+12 dB.
FOUNDATION_EXPORT NSString *const YTKACEEqualizerBassKey;
FOUNDATION_EXPORT NSString *const YTKACEEqualizerMidKey;
FOUNDATION_EXPORT NSString *const YTKACEEqualizerTrebleKey;
// Reverb: 0 off, 1 small room, 2 hall, 3 cathedral. Mix is 0...100%.
FOUNDATION_EXPORT NSString *const YTKACEReverbPresetKey;
FOUNDATION_EXPORT NSString *const YTKACEReverbMixKey;
// Evens out loud and quiet parts: 0 off, 1 light, 2 medium, 3 strong.
FOUNDATION_EXPORT NSString *const YTKACELevellerKey;
// Stereo width, 0...200%: 0 is mono, 100 unchanged, 200 wide.
FOUNDATION_EXPORT NSString *const YTKACEStereoWidthKey;
// Moves the sound slowly around the head; the seconds for one turn, 0 off.
FOUNDATION_EXPORT NSString *const YTKACESpinSecondsKey;
// Takes the middle of the picture out, where a song's voice usually sits:
// 0...100%. Only for stereo, and the voice's echo stays.
FOUNDATION_EXPORT NSString *const YTKACEVocalReduceKey;
// Keeps YouTube Volume above 100% from clipping, by raising the sound before
// the renderer and holding its peaks down.
FOUNDATION_EXPORT NSString *const YTKACESafeBoostKey;
// Posted on the main queue after any of the above changes.
FOUNDATION_EXPORT NSString *const YTKACEEffectsDidChangeNotification;

// What every effect is set to. Copied under the lock before a buffer is
// processed, so the values can't change halfway through one.
typedef struct {
    NSInteger equalizerPreset;
    double bass;
    double mid;
    double treble;
    NSInteger reverbPreset;
    double reverbMix;
    NSInteger leveller;
    double stereoWidth;
    double spinSeconds;
    double vocalReduce;
    BOOL safeBoost;
} YTKACEEffectSettings;

// The settings as stored. Safe from any thread.
FOUNDATION_EXPORT YTKACEEffectSettings YTKACECurrentEffectSettings(void);
// YES when something is set that changes the sound (so the audio has to be
// decoded even with no pitch shift).
FOUNDATION_EXPORT BOOL YTKACEEffectSettingsActive(YTKACEEffectSettings settings);
FOUNDATION_EXPORT BOOL YTKACEEffectsActive(void);
// YES when the two differ in a way that needs the queued audio replaced.
FOUNDATION_EXPORT BOOL YTKACEEffectSettingsDiffer(YTKACEEffectSettings a, YTKACEEffectSettings b);

// One stream's effects: the audio units and the state they carry. Made once
// per renderer (or per tap) and fed slices of planar Float32.
@interface YTKACEEffectChain : NSObject
// Builds for this format; call again when the format changes. NO when the
// units couldn't be made, and the sound then passes through untouched.
- (BOOL)prepareWithSampleRate:(double)sampleRate channels:(UInt32)channels;
// Applies everything to `frames` frames in place; `planes` holds one pointer
// per channel. `position` is how many frames have played, for the spin.
// Returns NO when something failed and the caller should pass the audio
// through unchanged from now on.
- (BOOL)processPlanes:(float *const *)planes
                frames:(UInt32)frames
              position:(int64_t)position
              settings:(YTKACEEffectSettings)settings;
// Drops the reverb's tail and the units' state, for a seek or a flush.
- (void)reset;
// The sound the reverb adds trails behind; this is how much (in frames).
- (UInt32)tailFrames;
@end

// The voice-quieting and width parts on their own, for the places that have
// planar Float32 but no audio units (the processing tap). Both are plain
// arithmetic on the samples.
FOUNDATION_EXPORT void YTKACEApplyVocalReduce(float *const *planes, UInt32 frames,
                                              UInt32 channels, double amount, double sampleRate);
FOUNDATION_EXPORT void YTKACEApplyStereoWidth(float *const *planes, UInt32 frames,
                                              UInt32 channels, double width);
