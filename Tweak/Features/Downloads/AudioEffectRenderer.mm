#import "AudioEffectRenderer.h"
#import "DownloadLog.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <atomic>
#import <stddef.h>
#import <string.h>
#import <unistd.h>

static NSString *const YTKACEAudioEffectDomain = @"YTKACEAudioEffect";

// Frames read at a time when the samples have to be touched before the graph
// sees them, and how far ahead of the player those reads are kept. A round
// renders at most 4096 frames, which the speed turns into at most four times
// that many read, so three seconds of lead is far more than enough.
static const AVAudioFrameCount YTKACEEffectReadChunk = 32768;
static const AVAudioFramePosition YTKACEEffectReadAhead = 131072;

// Behind other apps iOS stops one that keeps the processor busy for a minute,
// which an hour of audio would. There the work rests in between.
static std::atomic<bool> YTKACEEffectAway(false);
static const CFTimeInterval YTKACEEffectStint = 0.1;
// How many are at it. Together they get what one alone would, two fifths of the
// time.
static std::atomic<int> YTKACEEffectRunning(0);

// On the main queue.
static void YTKACEEffectWatchApp(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            YTKACEEffectAway.store(true);
        }];
        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            YTKACEEffectAway.store(false);
        }];
    });
    YTKACEEffectAway.store(UIApplication.sharedApplication.applicationState ==
                           UIApplicationStateBackground);
}

YTKACEEffectSettings YTKACEDownloadEffectsOff(void) {
    YTKACEEffectSettings effects = {};
    effects.stereoWidth = 100.0;
    return effects;
}

static double YTKACEEffectClamp(double value, double low, double high, double fallback) {
    if (!isfinite(value)) return fallback;
    return MIN(MAX(value, low), high);
}

// Brings a caller's dials into the ranges AudioEffects.h promises, so a stray
// value can't reach the units.
static YTKACEEffectSettings YTKACEEffectsChecked(YTKACEEffectSettings effects) {
    effects.bass = YTKACEEffectClamp(effects.bass, -12.0, 12.0, 0.0);
    effects.mid = YTKACEEffectClamp(effects.mid, -12.0, 12.0, 0.0);
    effects.treble = YTKACEEffectClamp(effects.treble, -12.0, 12.0, 0.0);
    effects.reverbMix = YTKACEEffectClamp(effects.reverbMix, 0.0, 100.0, 0.0);
    effects.stereoWidth = YTKACEEffectClamp(effects.stereoWidth, 0.0, 200.0, 100.0);
    effects.vocalReduce = YTKACEEffectClamp(effects.vocalReduce, 0.0, 100.0, 0.0);
    return effects;
}

// Keeps what AVFoundation said and the error under it, so a full disk is
// still told apart from other failures.
static NSError *YTKACEAudioEffectError(NSInteger code, NSString *stage, NSError *underlying) {
    NSString *detail = underlying.localizedDescription;
    NSMutableDictionary<NSString *, id> *info = [NSMutableDictionary dictionary];
    info[NSLocalizedDescriptionKey] = detail.length != 0
        ? [NSString stringWithFormat:@"%@: %@", stage, detail] : stage;
    if (underlying != nil) info[NSUnderlyingErrorKey] = underlying;
    return [NSError errorWithDomain:YTKACEAudioEffectDomain code:code userInfo:info];
}

// An AAC writer at the source's rate and channels. About 128 kbps a channel,
// double what YouTube sends, so the second encoding loses little; the
// encoder's own rate when it won't take that one (low sample rates).
static AVAudioFile *YTKACEEffectWriter(NSURL *outputURL, AVAudioFormat *source,
                                       NSError **error) {
    const AVAudioChannelCount channels = source.channelCount;
    NSMutableDictionary<NSString *, id> *settings = [@{
        AVFormatIDKey: @((UInt32)kAudioFormatMPEG4AAC),
        AVSampleRateKey: @(source.sampleRate),
        AVNumberOfChannelsKey: @(channels)
    } mutableCopy];
    const AudioChannelLayout *layout = source.channelLayout.layout;
    if (channels > 2 && layout != NULL) {
        // Surround needs its layout spelled out for the encoder.
        const size_t size = offsetof(AudioChannelLayout, mChannelDescriptions) +
            (size_t)layout->mNumberChannelDescriptions * sizeof(AudioChannelDescription);
        settings[AVChannelLayoutKey] = [NSData dataWithBytes:layout length:size];
    }
    NSMutableDictionary<NSString *, id> *preferred = [settings mutableCopy];
    preferred[AVEncoderBitRateKey] =
        @(channels <= 2 ? (NSInteger)channels * 128000 : (NSInteger)384000);
    NSError *preferredError = nil;
    AVAudioFile *writer = [[AVAudioFile alloc] initForWriting:outputURL
        settings:preferred commonFormat:AVAudioPCMFormatFloat32 interleaved:NO
        error:&preferredError];
    if (writer != nil) return writer;
    YTKACEDownloadLog(@"effect", @"writer at %@ bps failed: %@, using the default rate",
        preferred[AVEncoderBitRateKey], preferredError.localizedDescription ?: @"unknown");
    [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
    return [[AVAudioFile alloc] initForWriting:outputURL settings:settings
        commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:error];
}

// Drops the first `count` frames of the buffer: the effects' delay.
static BOOL YTKACEDropLeadingFrames(AVAudioPCMBuffer *buffer, AVAudioFrameCount count) {
    const AVAudioFrameCount length = buffer.frameLength;
    if (count >= length) {
        buffer.frameLength = 0;
        return YES;
    }
    float *const *planes = buffer.floatChannelData;
    if (planes == NULL) return NO;
    const NSUInteger stride = buffer.stride;
    const AVAudioChannelCount planeCount =
        buffer.format.isInterleaved ? 1 : buffer.format.channelCount;
    const size_t kept = (size_t)(length - count) * stride;
    for (AVAudioChannelCount plane = 0; plane < planeCount; plane++) {
        memmove(planes[plane], planes[plane] + (size_t)count * stride,
                kept * sizeof(float));
    }
    buffer.frameLength = length - count;
    return YES;
}

// The three dials in dB, the same curve per preset as playback's
// (AudioEffects.mm, YTKACEEffectsEqualizerCurve): a download taken from what is
// playing has to sound like what was playing.
static void YTKACEEffectCurve(YTKACEEffectSettings effects, double *bass, double *mid,
                              double *treble) {
    *bass = 0.0;
    *mid = 0.0;
    *treble = 0.0;
    switch (effects.equalizerPreset) {
        case 1: *bass = 6.0; *mid = -1.0; break;                    // more bass
        case 2: *mid = -1.0; *treble = 6.0; break;                  // more treble
        case 3: *bass = -3.0; *mid = 4.0; *treble = 2.0; break;     // clearer voice
        case 4: *bass = -9.0; *mid = 3.0; *treble = -9.0; break;    // radio
        case 5: *bass = effects.bass; *mid = effects.mid; *treble = effects.treble; break;
        default: break;
    }
}

// Three bands standing in for the dials: a low shelf, a parametric middle and a
// high shelf, where playback puts them. nil when they add up to nothing.
static AVAudioUnitEQ *YTKACEEffectEqualizer(YTKACEEffectSettings effects, double sampleRate) {
    double bass = 0.0;
    double mid = 0.0;
    double treble = 0.0;
    YTKACEEffectCurve(effects, &bass, &mid, &treble);
    if (fabs(bass) < 0.01 && fabs(mid) < 0.01 && fabs(treble) < 0.01) return nil;
    // A band above the stream's own top end is refused, and a low-rate stream
    // (HE-AAC) has a low top end.
    const double ceiling = sampleRate * 0.45;
    const double gains[3] = { bass, mid, treble };
    const double frequencies[3] = { 120.0, 1500.0, 8000.0 };
    const AVAudioUnitEQFilterType types[3] = {
        AVAudioUnitEQFilterTypeLowShelf,
        AVAudioUnitEQFilterTypeParametric,
        AVAudioUnitEQFilterTypeHighShelf,
    };
    AVAudioUnitEQ *eq = [[AVAudioUnitEQ alloc] initWithNumberOfBands:3];
    eq.globalGain = 0.0f;
    for (NSUInteger band = 0; band < 3; band++) {
        AVAudioUnitEQFilterParameters *parameters = eq.bands[band];
        parameters.filterType = types[band];
        parameters.frequency = (float)MIN(frequencies[band], ceiling);
        // An octave around 1.5 kHz is about where a voice's body sits.
        if (band == 1) parameters.bandwidth = 1.0f;
        parameters.gain = (float)gains[band];
        parameters.bypass = fabs(gains[band]) < 0.01 ? YES : NO;
    }
    return eq;
}

// A factory room, blended by the mix. The rooms are the ones that ring for
// about as long as playback's three (0.8 s, 2.2 s, 5 s). nil when it's off.
static AVAudioUnitReverb *YTKACEEffectReverb(YTKACEEffectSettings effects) {
    if (effects.reverbPreset <= 0 || effects.reverbMix < 0.01) return nil;
    AVAudioUnitReverbPreset preset = AVAudioUnitReverbPresetMediumHall;
    switch (effects.reverbPreset) {
        case 1: preset = AVAudioUnitReverbPresetMediumRoom; break;
        case 2: preset = AVAudioUnitReverbPresetMediumHall; break;
        case 3: preset = AVAudioUnitReverbPresetCathedral; break;
        default: break;
    }
    AVAudioUnitReverb *reverb = [AVAudioUnitReverb new];
    [reverb loadFactoryPreset:preset];
    reverb.wetDryMix = (float)effects.reverbMix;
    return reverb;
}

// Reads the next chunk, quietens the middle and sets the width, and hands it to
// the player. `finished` is set once the file has nothing more to give; the
// return is nil unless something went wrong.
static NSError *YTKACEFeedEffectPlayer(AVAudioFile *reader, AVAudioPlayerNode *player,
                                       YTKACEEffectSettings effects,
                                       AVAudioFramePosition *scheduled, BOOL *finished) {
    AVAudioFormat *format = reader.processingFormat;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                             frameCapacity:YTKACEEffectReadChunk];
    if (buffer == nil) {
        *finished = YES;
        return YTKACEAudioEffectError(11, @"Prepare buffer", nil);
    }
    NSError *readError = nil;
    if (![reader readIntoBuffer:buffer frameCount:YTKACEEffectReadChunk error:&readError]) {
        *finished = YES;
        // The end can come back as a failure instead of as nothing read.
        if (readError == nil || readError.code == kAudioFileEndOfFileError ||
            reader.framePosition >= reader.length) return nil;
        return YTKACEAudioEffectError(12, @"Read audio", readError);
    }
    const AVAudioFrameCount read = buffer.frameLength;
    if (read == 0) {
        *finished = YES;
        return nil;
    }
    float *const *planes = buffer.floatChannelData;
    if (planes != NULL) {
        const UInt32 channels = (UInt32)format.channelCount;
        // Both before the pitch: a phase vocoder makes no promise to keep the
        // channels in step, and these two live on what the two have in common.
        if (effects.vocalReduce > 0.5) {
            YTKACEApplyVocalReduce(planes, read, channels, effects.vocalReduce, format.sampleRate);
        }
        if (fabs(effects.stereoWidth - 100.0) >= 0.01) {
            YTKACEApplyStereoWidth(planes, read, channels, effects.stereoWidth);
        }
    }
    [player scheduleBuffer:buffer completionHandler:nil];
    *scheduled += read;
    return nil;
}

// player -> varispeed (speed, pitch moving with it) -> time pitch (pitch
// only) -> equalizer -> reverb -> mixer, rendered offline as fast as it goes
// and written as AAC. The voice-quieting and the width are arithmetic on the
// samples with no unit to put in the graph, so they go on the frames as they
// are read, which is also where they have to be: in front of the pitch.
static NSError *YTKACERenderAudioEffect(NSURL *inputURL, NSURL *outputURL,
                                        double semitones, double speed,
                                        YTKACEEffectSettings effects,
                                        YTKACEFFmpegProgress progress,
                                        YTKACEAudioEffectCancelled cancelled) {
    NSError *error = nil;
    AVAudioFile *reader = [[AVAudioFile alloc] initForReading:inputURL error:&error];
    if (reader == nil) return YTKACEAudioEffectError(1, @"Open audio", error);
    AVAudioFormat *format = reader.processingFormat;
    const AVAudioFramePosition frames = reader.length;
    const double sampleRate = format.sampleRate;
    if (frames <= 0 || !(sampleRate > 0.0) || format.channelCount == 0) {
        return YTKACEAudioEffectError(2, @"Open audio: no samples", nil);
    }
    [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
    AVAudioFile *writer = YTKACEEffectWriter(outputURL, format, &error);
    if (writer == nil) return YTKACEAudioEffectError(3, @"Create audio", error);

    // Offline: the engine never touches the speaker and renders only when
    // asked. Turned on before the graph is built, so the mixer feeds the
    // offline output from the start; the mixer converts to the writer's format.
    AVAudioEngine *engine = [AVAudioEngine new];
    if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
                                    format:writer.processingFormat
                         maximumFrameCount:4096
                                     error:&error]) {
        return YTKACEAudioEffectError(4, @"Prepare rendering", error);
    }
    AVAudioPlayerNode *player = [AVAudioPlayerNode new];
    [engine attachNode:player];
    AVAudioNode *last = player;
    AVAudioUnitVarispeed *varispeed = nil;
    if (fabs(speed - 1.0) > 0.0001) {
        varispeed = [AVAudioUnitVarispeed new];
        varispeed.rate = (float)speed;
        [engine attachNode:varispeed];
        [engine connect:last to:varispeed format:format];
        last = varispeed;
    } else {
        speed = 1.0;
    }
    AVAudioUnitTimePitch *timePitch = nil;
    if (fabs(semitones) > 0.001) {
        timePitch = [AVAudioUnitTimePitch new];
        timePitch.pitch = (float)(semitones * 100.0);
        timePitch.rate = 1.0f;
        [engine attachNode:timePitch];
        [engine connect:last to:timePitch format:format];
        last = timePitch;
    }
    AVAudioUnitEQ *equalizer = YTKACEEffectEqualizer(effects, sampleRate);
    if (equalizer != nil) {
        [engine attachNode:equalizer];
        [engine connect:last to:equalizer format:format];
        last = equalizer;
    }
    // Last, so it is the room the whole of the rest is heard in.
    AVAudioUnitReverb *reverb = YTKACEEffectReverb(effects);
    if (reverb != nil) {
        [engine attachNode:reverb];
        [engine connect:last to:reverb format:format];
        last = reverb;
    }
    [engine connect:last to:engine.mainMixerNode format:format];
    // Only the two that work on the samples need the reads in our hands; with
    // neither of them on, the player reads the file itself as it always did.
    const BOOL feeds = format.channelCount == 2 &&
        (effects.vocalReduce > 0.5 || fabs(effects.stereoWidth - 100.0) >= 0.01);
    if (!feeds) [player scheduleFile:reader atTime:nil completionHandler:nil];
    if (![engine startAndReturnError:&error]) {
        return YTKACEAudioEffectError(5, @"Start rendering", error);
    }
    [player play];

    // The effects hold some sound back: that much more is rendered at the
    // end and dropped from the start, so the audio stays with the video.
    NSTimeInterval latency = 0.0;
    if (varispeed != nil) latency += varispeed.latency;
    if (timePitch != nil) latency += timePitch.latency;
    if (equalizer != nil) latency += equalizer.latency;
    if (reverb != nil) latency += reverb.latency;
    const AVAudioFramePosition delay = isfinite(latency) && latency > 0.0
        ? (AVAudioFramePosition)llround(latency * sampleRate) : 0;
    const AVAudioFramePosition expected = MAX((AVAudioFramePosition)1,
        (AVAudioFramePosition)llround((double)frames / speed));
    const AVAudioFramePosition target = expected + delay;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc]
        initWithPCMFormat:engine.manualRenderingFormat
            frameCapacity:engine.manualRenderingMaximumFrameCount];
    NSError *failure = buffer == nil
        ? YTKACEAudioEffectError(6, @"Prepare buffer", nil) : nil;
    AVAudioFramePosition skip = delay;
    AVAudioFramePosition written = 0;
    AVAudioFramePosition scheduled = 0;
    BOOL readAll = feeds ? NO : YES;
    NSUInteger stalls = 0;
    double reported = 0.0;
    CFAbsoluteTime rested = CFAbsoluteTimeGetCurrent();
    // A pool a round: an hour of audio is tens of thousands of rounds.
    while (failure == nil && engine.manualRenderingSampleTime < target) @autoreleasepool {
        if (cancelled != nil && cancelled()) {
            failure = [NSError errorWithDomain:NSCocoaErrorDomain
                                          code:NSUserCancelledError userInfo:nil];
            break;
        }
        // The player is handed input frames at the speed the varispeed asks
        // for, so this is the most it can have taken; keeping the lead ahead of
        // that means it never runs dry and renders silence.
        while (!readAll && failure == nil &&
               scheduled < (AVAudioFramePosition)llround(
                   (double)engine.manualRenderingSampleTime * speed) + YTKACEEffectReadAhead) {
            failure = YTKACEFeedEffectPlayer(reader, player, effects, &scheduled, &readAll);
        }
        if (failure != nil) break;
        const AVAudioFramePosition left = target - engine.manualRenderingSampleTime;
        const AVAudioFrameCount count = (AVAudioFrameCount)MIN(left,
            (AVAudioFramePosition)buffer.frameCapacity);
        NSError *renderError = nil;
        BOOL usable = NO;
        switch ([engine renderOffline:count toBuffer:buffer error:&renderError]) {
            case AVAudioEngineManualRenderingStatusSuccess:
                usable = YES;
                break;
            case AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode:
                // Only the input node runs short, and it isn't used; what did
                // come out is kept.
                usable = YES;
                break;
            case AVAudioEngineManualRenderingStatusCannotDoInCurrentContext:
                // Not right now: asked again after a moment.
                break;
            case AVAudioEngineManualRenderingStatusError:
                failure = YTKACEAudioEffectError(7, @"Render", renderError);
                break;
        }
        if (failure != nil) break;
        const AVAudioFrameCount rendered = usable ? buffer.frameLength : 0;
        if (rendered == 0) {
            if (++stalls > 200) {
                failure = YTKACEAudioEffectError(8, @"Render stalled", nil);
                break;
            }
            usleep(2000);
            continue;
        }
        stalls = 0;
        AVAudioFrameCount dropped = 0;
        if (skip > 0) {
            dropped = (AVAudioFrameCount)MIN(skip, (AVAudioFramePosition)rendered);
            skip -= dropped;
        }
        if (dropped < rendered) {
            if (dropped > 0 && !YTKACEDropLeadingFrames(buffer, dropped)) {
                failure = YTKACEAudioEffectError(9, @"Render format", nil);
                break;
            }
            NSError *writeError = nil;
            if (![writer writeFromBuffer:buffer error:&writeError]) {
                failure = YTKACEAudioEffectError(10, @"Write audio", writeError);
                break;
            }
            written += rendered - dropped;
        }
        if (progress != nil) {
            const double fraction = MIN(1.0,
                (double)engine.manualRenderingSampleTime / (double)target);
            if (fraction - reported >= 0.01 || fraction >= 1.0) {
                reported = fraction;
                progress(fraction);
            }
        }
        if (YTKACEEffectAway.load() &&
            CFAbsoluteTimeGetCurrent() - rested >= YTKACEEffectStint) {
            const int running = MAX(YTKACEEffectRunning.load(), 1);
            [NSThread sleepForTimeInterval:YTKACEEffectStint * (2.5 * running - 1.0)];
            rested = CFAbsoluteTimeGetCurrent();
        }
    }
    [player stop];
    [engine stop];
    YTKACEDownloadLog(@"effect",
        @"rendered frames=%lld of %lld delay=%lld rate=%.0f speed=%.3f semitones=%.1f "
        @"eq=%ld reverb=%ld/%.0f width=%.0f vocal=%.0f fed=%d",
        (long long)written, (long long)expected, (long long)delay, sampleRate, speed,
        semitones, (long)effects.equalizerPreset, (long)effects.reverbPreset,
        effects.reverbMix, effects.stereoWidth, effects.vocalReduce, feeds ? 1 : 0);
    return failure;
}

@implementation YTKACEAudioEffectRenderer

+ (void)renderAudioURL:(NSURL *)inputURL
             outputURL:(NSURL *)outputURL
             semitones:(double)semitones
                 speed:(double)speed
              progress:(YTKACEFFmpegProgress)progress
             cancelled:(YTKACEAudioEffectCancelled)cancelled
            completion:(YTKACEFFmpegCompletion)completion {
    [self renderAudioURL:inputURL outputURL:outputURL semitones:semitones speed:speed
                 effects:YTKACEDownloadEffectsOff() progress:progress cancelled:cancelled
              completion:completion];
}

+ (void)renderAudioURL:(NSURL *)inputURL
             outputURL:(NSURL *)outputURL
             semitones:(double)semitones
                 speed:(double)speed
               effects:(YTKACEEffectSettings)effects
              progress:(YTKACEFFmpegProgress)progress
             cancelled:(YTKACEAudioEffectCancelled)cancelled
            completion:(YTKACEFFmpegCompletion)completion {
    // Time pitch goes to two octaves either way, varispeed from 1/4 to 4x.
    const double pitch = isfinite(semitones) ? MIN(MAX(semitones, -24.0), 24.0) : 0.0;
    const double rate = isfinite(speed) && speed > 0.0 ? MIN(MAX(speed, 0.25), 4.0) : 1.0;
    const YTKACEEffectSettings checked = YTKACEEffectsChecked(effects);
    dispatch_async(dispatch_get_main_queue(), ^{ YTKACEEffectWatchApp(); });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSError *error = nil;
        // Everything is let go of inside the pool, which closes the new file
        // before FFmpeg or the library opens it: AVAudioFile has no -close
        // before iOS 18.
        YTKACEEffectRunning.fetch_add(1);
        @autoreleasepool {
            error = YTKACERenderAudioEffect(inputURL, outputURL, pitch, rate, checked,
                                            progress, cancelled);
        }
        YTKACEEffectRunning.fetch_sub(1);
        if (error != nil) [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        YTKACEDownloadLog(@"effect", @"render elapsed=%.1fs error=%@",
            CFAbsoluteTimeGetCurrent() - started, error.localizedDescription ?: @"none");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

@end
