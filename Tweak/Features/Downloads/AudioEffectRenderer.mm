#import "AudioEffectRenderer.h"
#import "DownloadLog.h"

#import <AVFoundation/AVFoundation.h>
#import <stddef.h>
#import <string.h>
#import <unistd.h>

static NSString *const YTKACEAudioEffectDomain = @"YTKACEAudioEffect";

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

// player -> varispeed (speed, pitch moving with it) -> time pitch (pitch
// only) -> mixer, rendered offline as fast as it goes and written as AAC.
static NSError *YTKACERenderAudioEffect(NSURL *inputURL, NSURL *outputURL,
                                        double semitones, double speed,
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
    [engine connect:last to:engine.mainMixerNode format:format];
    [player scheduleFile:reader atTime:nil completionHandler:nil];
    if (![engine startAndReturnError:&error]) {
        return YTKACEAudioEffectError(5, @"Start rendering", error);
    }
    [player play];

    // The effects hold some sound back: that much more is rendered at the
    // end and dropped from the start, so the audio stays with the video.
    NSTimeInterval latency = 0.0;
    if (varispeed != nil) latency += varispeed.latency;
    if (timePitch != nil) latency += timePitch.latency;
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
    NSUInteger stalls = 0;
    double reported = 0.0;
    // A pool a round: an hour of audio is tens of thousands of rounds.
    while (failure == nil && engine.manualRenderingSampleTime < target) @autoreleasepool {
        if (cancelled != nil && cancelled()) {
            failure = [NSError errorWithDomain:NSCocoaErrorDomain
                                          code:NSUserCancelledError userInfo:nil];
            break;
        }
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
    }
    [player stop];
    [engine stop];
    YTKACEDownloadLog(@"effect",
        @"rendered frames=%lld of %lld delay=%lld rate=%.0f speed=%.3f semitones=%.1f",
        (long long)written, (long long)expected, (long long)delay, sampleRate, speed,
        semitones);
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
    // Time pitch goes to two octaves either way, varispeed from 1/4 to 4x.
    const double pitch = isfinite(semitones) ? MIN(MAX(semitones, -24.0), 24.0) : 0.0;
    const double rate = isfinite(speed) && speed > 0.0 ? MIN(MAX(speed, 0.25), 4.0) : 1.0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSError *error = nil;
        // Everything is let go of inside the pool, which closes the new file
        // before FFmpeg or the library opens it: AVAudioFile has no -close
        // before iOS 18.
        @autoreleasepool {
            error = YTKACERenderAudioEffect(inputURL, outputURL, pitch, rate,
                                            progress, cancelled);
        }
        if (error != nil) [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        YTKACEDownloadLog(@"effect", @"render elapsed=%.1fs error=%@",
            CFAbsoluteTimeGetCurrent() - started, error.localizedDescription ?: @"none");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

@end
