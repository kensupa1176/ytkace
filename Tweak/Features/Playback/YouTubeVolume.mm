// YouTube's own volume, separate from the phone's. The player's audio objects
// get their volume multiplied by this level, so it can go quieter than the
// phone or louder than 100%. Starts at 100% every launch.
//
// Above 100% the renderer simply clips, because it multiplies the samples after
// we have made them. With the clipping guard on, the level is split: the
// renderer is held to 1.0 and the boost is multiplied into the decoded audio
// instead (PitchShift.mm), where a limiter can hold its peaks down.
#import "YouTubeVolume.h"
#import "AudioEffects.h"
#import "PitchShift.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <atomic>

// Read on whichever thread decodes the audio, written on the main queue.
static std::atomic<double> YTKACEYouTubeVolumeLevel{1.0};
static NSHashTable *YTKACEYouTubeVolumeTargets;
static const void *YTKACEYouTubeVolumeBaseKey = &YTKACEYouTubeVolumeBaseKey;

static IMP OriginalRendererSetVolume;
static IMP OriginalPlayerSetVolume;
static IMP OriginalRendererInit;
static IMP OriginalPlayerInit;
static IMP OriginalPlayerInitWithItem;
static IMP OriginalSynchronizerAddRenderer;

double YTKACEYouTubeVolumeMax(void) {
    double max = [YTKACEPreferenceObject(@"YTKACE.Preference.Gestures.YouTubeVolumeMax") doubleValue];
    return max >= 1.0 ? MIN(8.0, max) : 4.0;
}

double YTKACEYouTubeVolume(void) {
    return YTKACEYouTubeVolumeLevel.load(std::memory_order_relaxed);
}

// Whether the clipping guard is on. Kept here because the decoded audio asks
// for its share once a sample buffer, and reading the whole of the settings
// means a defaults lookup for every dial; only this one matters to the split.
static std::atomic<bool> YTKACEYouTubeVolumeGuard{false};

// Also the first thing to ask for the settings, which is what starts them
// watching the keys, so the notification below arrives from then on.
static void YTKACEYouTubeVolumeReadGuard(void) {
    YTKACEYouTubeVolumeGuard.store(YTKACECurrentEffectSettings().safeBoost ? true : false,
                                   std::memory_order_relaxed);
}

// Only a boost can clip, and only the audio we decode ourselves can be held
// down before the renderer sees it.
static bool YTKACEYouTubeVolumeSplits(double level) {
    return level > 1.0 && YTKACEYouTubeVolumeGuard.load(std::memory_order_relaxed);
}

double YTKACEYouTubeVolumeForRenderer(void) {
    const double level = YTKACEYouTubeVolume();
    return YTKACEYouTubeVolumeSplits(level) ? 1.0 : level;
}

double YTKACEYouTubeVolumePCMBoost(void) {
    const double level = YTKACEYouTubeVolume();
    return YTKACEYouTubeVolumeSplits(level) ? level : 1.0;
}

static IMP YTKACEYouTubeVolumeOriginal(id target) {
    return [target isKindOfClass:AVPlayer.class] ? OriginalPlayerSetVolume : OriginalRendererSetVolume;
}

// The AVPlayer fallback's sound never passes through our PCM, so its whole
// level has to stay where it is.
static double YTKACEYouTubeVolumeShare(id target) {
    return [target isKindOfClass:AVPlayer.class] ? YTKACEYouTubeVolume() : YTKACEYouTubeVolumeForRenderer();
}

static float YTKACEYouTubeVolumeBase(id target) {
    NSNumber *base = objc_getAssociatedObject(target, YTKACEYouTubeVolumeBaseKey);
    return base != nil ? base.floatValue : 1.0f;
}

static void YTKACEYouTubeVolumeApply(id target) {
    IMP original = YTKACEYouTubeVolumeOriginal(target);
    if (original == NULL) return;
    float volume = (float)(YTKACEYouTubeVolumeBase(target) * YTKACEYouTubeVolumeShare(target));
    ((void (*)(id, SEL, float))original)(target, @selector(setVolume:), volume);
}

// Sends the level again to every player; for the level changing, and for the
// clipping guard moving the boost between the renderer and the PCM.
static NSUInteger YTKACEYouTubeVolumeApplyAll(void) {
    NSArray *targets;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        targets = YTKACEYouTubeVolumeTargets.allObjects;
    }
    for (id target in targets) YTKACEYouTubeVolumeApply(target);
    return targets.count;
}

static void YTKACEYouTubeVolumeTrack(id target) {
    if (target == nil) return;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        if ([YTKACEYouTubeVolumeTargets containsObject:target]) return;
        [YTKACEYouTubeVolumeTargets addObject:target];
    }
    // A player made after the level changed starts at the level too.
    if (YTKACEYouTubeVolume() != 1.0) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACEYouTubeVolumeApply(target); });
    }
}

void YTKACESetYouTubeVolume(double level) {
    level = MIN(YTKACEYouTubeVolumeMax(), MAX(0.0, level));
    if (fabs(level - YTKACEYouTubeVolume()) < 0.001) return;
    const double wasPCM = YTKACEYouTubeVolumePCMBoost();
    YTKACEYouTubeVolumeLevel.store(level, std::memory_order_relaxed);
    const NSUInteger count = YTKACEYouTubeVolumeApplyAll();
    // While the guard carries the boost, the seconds the renderer already holds
    // were made with the old one and the renderer no longer makes up for it, so
    // they would stay at the old level until they drained. They are made again
    // instead. With the guard off the renderer carries the whole level and the
    // change is heard at once, as it always was.
    if (fabs(YTKACEYouTubeVolumePCMBoost() - wasPCM) >= 0.001) YTKACEPitchRequeueAudioSoon();
    YTKACEDebugLog(@"ytvolume", @"level %.0f%% on %lu players", level * 100.0, (unsigned long)count);
}

static void YTKACERendererSetVolume(id self, SEL _cmd, float volume) {
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalRendererSetVolume)(self, _cmd,
                                                         (float)(volume * YTKACEYouTubeVolumeForRenderer()));
}

static void YTKACEPlayerSetVolume(id self, SEL _cmd, float volume) {
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalPlayerSetVolume)(self, _cmd, (float)(volume * YTKACEYouTubeVolume()));
}

static id YTKACERendererInit(id self, SEL _cmd) {
    id result = ((id (*)(id, SEL))OriginalRendererInit)(self, _cmd);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static id YTKACEPlayerInit(id self, SEL _cmd) {
    id result = ((id (*)(id, SEL))OriginalPlayerInit)(self, _cmd);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static id YTKACEPlayerInitWithItem(id self, SEL _cmd, id item) {
    id result = ((id (*)(id, SEL, id))OriginalPlayerInitWithItem)(self, _cmd, item);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static void YTKACESynchronizerAddRenderer(id self, SEL _cmd, id renderer) {
    ((void (*)(id, SEL, id))OriginalSynchronizerAddRenderer)(self, _cmd, renderer);
    if ([renderer isKindOfClass:AVSampleBufferAudioRenderer.class]) YTKACEYouTubeVolumeTrack(renderer);
}

void YTKACEInstallYouTubeVolumeHooks(void) {
    YTKACEYouTubeVolumeTargets = [NSHashTable weakObjectsHashTable];
    YTKACEInstallInstanceHook(@"AVSampleBufferAudioRenderer", @"setVolume:",
                              (IMP)YTKACERendererSetVolume, &OriginalRendererSetVolume);
    YTKACEInstallInstanceHook(@"AVSampleBufferAudioRenderer", @"init",
                              (IMP)YTKACERendererInit, &OriginalRendererInit);
    YTKACEInstallInstanceHook(@"AVSampleBufferRenderSynchronizer", @"addRenderer:",
                              (IMP)YTKACESynchronizerAddRenderer, &OriginalSynchronizerAddRenderer);
    YTKACEInstallInstanceHook(@"AVPlayer", @"setVolume:",
                              (IMP)YTKACEPlayerSetVolume, &OriginalPlayerSetVolume);
    YTKACEInstallInstanceHook(@"AVPlayer", @"init",
                              (IMP)YTKACEPlayerInit, &OriginalPlayerInit);
    YTKACEInstallInstanceHook(@"AVPlayer", @"initWithPlayerItem:",
                              (IMP)YTKACEPlayerInitWithItem, &OriginalPlayerInitWithItem);
    // Turning the clipping guard on or off moves a boost between the renderer
    // and the decoded audio, so the renderers are told their new share at once.
    // Only a boost is split, so nothing below 100% is touched. The audio
    // already queued carries the old share until PitchShift.mm has had it made
    // again, which is a moment later.
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEEffectsDidChangeNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACEYouTubeVolumeReadGuard();
        if (YTKACEYouTubeVolume() > 1.0) YTKACEYouTubeVolumeApplyAll();
    }];
    // Read after the observer is in place, so a change in between is not lost.
    YTKACEYouTubeVolumeReadGuard();
}
