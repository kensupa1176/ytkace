#import "DownloadCoordinator.h"
#import "../../UI/OverlayButtonHost.h"
#import "../../YTKACE.h"
#import "DownloadLog.h"
#import "DownloadSponsor.h"
#import "DownloadProgressView.h"
#import "DownloadControl.h"
#import "ClipUploader.h"
#import "ClipPlayerFit.h"
#import "ClipRangePicker.h"
#import "PlaylistSync.h"
#import "FFmpegMuxer.h"
#import "AudioEffectRenderer.h"
#import "StemSeparator.h"
#import "MediaArtwork.h"
#import "YTKACEDownloadPlayerController.h"
#import "../Playback/PitchShift.h"
#import "../Playback/EffectsMenu.h"
#import "SABRDownloader.h"
#import "DirectDownloader.h"
#import <VideoToolbox/VideoToolbox.h>
#import "StreamResolver.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../Settings/YTKACEDownloadsController.h"
#import "../../Settings/YTKACERootOptionsController.h"
#import "../../UI/Assets.h"
#import "../../UI/Notice.h"

#import <AVKit/AVKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <errno.h>
#import <objc/message.h>
#import <objc/runtime.h>

@interface YTKACEDownloadJob : NSObject
@property(nonatomic, strong) NSURLSessionDownloadTask *task;
@property(nonatomic, strong) YTKACESABRTask *sabrTask;
@property(nonatomic, strong) YTKACEDirectTask *directTask;
@property(nonatomic, assign) BOOL useDirect;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *author;
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, copy) NSString *category;
@property(nonatomic, copy) NSString *extension;
@property(nonatomic, strong) NSURL *thumbnailURL;
@property(nonatomic, strong) id playerResponse;
@property(nonatomic, strong) YTKACEStreamOption *videoOption;
@property(nonatomic, strong) YTKACEStreamOption *audioOption;
@property(nonatomic, assign) BOOL audioOnly;
@property(nonatomic, assign) BOOL cancelled;
@property(nonatomic, assign) NSInteger fallbackCount;
@property(nonatomic, assign) int64_t audioBytes;
@property(nonatomic, assign) int64_t videoBytes;
@property(nonatomic, strong, nullable) NSURL *savedURL;
@property(nonatomic, assign) BOOL savesToPhotos;
@property(nonatomic, assign) BOOL sharesFile;
@property(nonatomic, strong, nullable) NSURL *captionURL;
@property(nonatomic, copy, nullable) NSString *captionLanguage;
// Playlist downloads: a folder named for the playlist, the video's place in
// it (1-based, 0 for none), and the moment the batch started.
@property(nonatomic, copy, nullable) NSString *folder;
@property(nonatomic, assign) NSInteger folderIndex;
@property(nonatomic, strong, nullable) NSDate *orderBase;
// Download a Range: the part that's downloaded and kept, and whether it's
// then posted to the account's channel.
@property(nonatomic, assign) NSTimeInterval clipStart;
@property(nonatomic, assign) NSTimeInterval clipEnd;
@property(nonatomic, assign) BOOL uploadsClip;
@property(nonatomic, copy, nullable) NSString *clipSourceTitle;
// The title and privacy the range sheet picked for the post.
@property(nonatomic, copy, nullable) NSDictionary *clipPost;
// Each method falls back to the other once: Direct when SABR gives up, SABR
// when Direct does. sabrError keeps SABR's reason for the card.
@property(nonatomic, assign) BOOL triedDirect;
@property(nonatomic, assign) BOOL sabrFailed;
@property(nonatomic, strong, nullable) NSError *sabrError;
// Called once with how the download ended, for whatever queued it.
@property(nonatomic, copy, nullable) YTKACEDownloadResultHandler resultHandler;
// Started by a playlist or by resuming, one after another: nothing is asked.
@property(nonatomic, assign) BOOL queued;
// When it was launched, so the oldest retry entries go first.
@property(nonatomic, assign) NSUInteger launchOrder;
// Pitch from the download menu, {"semitones", "speed"}; nil for none. The
// audio is rendered with it, and a video is sped up or slowed to match.
@property(nonatomic, copy, nullable) NSDictionary *audioEffect;
// Backing Track Only: the part of the sound that's kept, a YTKACEStemKind; nil
// for all of it.
@property(nonatomic, strong, nullable) NSNumber *stemKind;
// The card's cancel was tapped. Read by the Pitch steps, which run after the
// download task is done and so can't be cancelled through it.
@property(atomic, assign) BOOL cancelRequested;
@end

extern double YTKACESponsorActiveTime(void);
extern double YTKACESponsorActiveDuration(void);
NSString *YTKACESponsorActiveVideoID(void);
void YTKACESponsorSeekActive(double time);
id YTKACESponsorActiveController(void);

static BOOL YTKACEJobIsClip(YTKACEDownloadJob *job) {
    return job.clipEnd > job.clipStart;
}

// A full disk, however it came back: from the file system, wrapped in
// another error, or as FFmpeg's code for it.
static BOOL YTKACEErrorIsOutOfSpace(NSError *error) {
    for (NSUInteger depth = 0; error != nil && depth < 8; depth++) {
        if ([error.domain isEqualToString:NSPOSIXErrorDomain] && error.code == ENOSPC) return YES;
        if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
            error.code == NSFileWriteOutOfSpaceError) return YES;
        if ([error.domain isEqualToString:@"YTKACEFFmpeg"] && error.code == -ENOSPC) return YES;
        id underlying = error.userInfo[NSUnderlyingErrorKey];
        error = [underlying isKindOfClass:NSError.class] ? (NSError *)underlying : nil;
    }
    return NO;
}

double YTKACEActivePlaybackRate(void);

// Pitch in the download menu, kept as {"semitones", "speed"}: semitones move
// the pitch with the speed kept (-12...+12); speed plays it faster or slower
// with the pitch moving along (1 for none). "same" marks Same as Playback.
static double YTKACEDownloadEffectSemitones(NSDictionary *effect) {
    id value = [effect isKindOfClass:NSDictionary.class] ? effect[@"semitones"] : nil;
    return YTKACEClampPitch([value respondsToSelector:@selector(doubleValue)]
        ? [value doubleValue] : 0.0);
}

static double YTKACEDownloadEffectSpeed(NSDictionary *effect) {
    id value = [effect isKindOfClass:NSDictionary.class] ? effect[@"speed"] : nil;
    double speed = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 1.0;
    if (!isfinite(speed) || speed <= 0.0) return 1.0;
    // Varispeed goes from a quarter to four times.
    speed = MIN(MAX(speed, 0.25), 4.0);
    return fabs(speed - 1.0) < 0.005 ? 1.0 : speed;
}

// The sound effects picked in the download menu, kept next to the pitch as
// {"equalizer", "reverb"}: the preset numbers of AudioEffects.h. The dials
// behind them (the three bands, the reverb's mix) are the ones Settings sets,
// so a download sounds like what the Audio page shows. Both are bounded by the
// name lists rather than by a number written here, since a preset becomes an
// index into those lists.
static NSInteger YTKACEDownloadEffectEqualizer(NSDictionary *effect) {
    id value = [effect isKindOfClass:NSDictionary.class] ? effect[@"equalizer"] : nil;
    const NSInteger preset =
        [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
    return (preset < 0 || preset >= (NSInteger)YTKACEEqualizerPresetNames().count)
        ? 0 : preset;
}

static NSInteger YTKACEDownloadEffectReverb(NSDictionary *effect) {
    id value = [effect isKindOfClass:NSDictionary.class] ? effect[@"reverb"] : nil;
    const NSInteger preset =
        [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
    return (preset < 0 || preset >= (NSInteger)YTKACEReverbPresetNames().count)
        ? 0 : preset;
}

// YES when the pitch or the speed is set. That part needs AAC audio and makes
// the video follow the speed; the equalizer and the reverb do neither.
static BOOL YTKACEDownloadEffectPitched(NSDictionary *effect) {
    return fabs(YTKACEDownloadEffectSemitones(effect)) > 0.001 ||
        YTKACEDownloadEffectSpeed(effect) != 1.0;
}

static BOOL YTKACEDownloadEffectActive(NSDictionary *effect) {
    return YTKACEDownloadEffectPitched(effect) ||
        YTKACEDownloadEffectEqualizer(effect) != 0 ||
        YTKACEDownloadEffectReverb(effect) != 0;
}

// YES when the pitch is all that the sound moves by, with the speed's own part
// of it counted in, as the player does it while pitch doesn't follow speed. NO
// has the speed move the sound on top of the pitch.
static BOOL YTKACEDownloadEffectKeepsPitch(NSDictionary *effect) {
    id value = [effect isKindOfClass:NSDictionary.class] ? effect[@"keepsPitch"] : nil;
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

// What a job carries: nil when nothing would change.
static NSDictionary *YTKACENormalizedDownloadEffect(NSDictionary *effect) {
    if (!YTKACEDownloadEffectActive(effect)) return nil;
    return @{@"semitones": @(YTKACEDownloadEffectSemitones(effect)),
             @"speed": @(YTKACEDownloadEffectSpeed(effect)),
             @"keepsPitch": @(YTKACEDownloadEffectKeepsPitch(effect)),
             @"equalizer": @(YTKACEDownloadEffectEqualizer(effect)),
             @"reverb": @(YTKACEDownloadEffectReverb(effect))};
}

// What the renderer is handed. Only the equalizer and the reverb: those are
// units it can put in its graph, while the evening-out, the spin and the
// clipping guard are playback-only (AudioEffectRenderer.h), and the width and
// the quieter vocals stay with playback rather than being baked into a file.
static YTKACEEffectSettings YTKACEDownloadRenderEffects(NSDictionary *effect) {
    YTKACEEffectSettings settings = YTKACEDownloadEffectsOff();
    const YTKACEEffectSettings stored = YTKACECurrentEffectSettings();
    settings.bass = stored.bass;
    settings.mid = stored.mid;
    settings.treble = stored.treble;
    settings.reverbMix = stored.reverbMix;
    settings.equalizerPreset = YTKACEDownloadEffectEqualizer(effect);
    settings.reverbPreset = YTKACEDownloadEffectReverb(effect);
    // Reverb Mix has no registered default, so it reads 0 until the slider is
    // moved, and a mix of 0 leaves the reverb unit out of the graph
    // (AudioEffectRenderer.mm). The Audio page shows 50% for that same unset
    // value, so an untouched slider means 50% here too: a reverb picked for a
    // file has to be in the file, not just in its name.
    if (settings.reverbPreset != 0 &&
        ![YTKACEPreferenceObject(YTKACEReverbMixKey) isKindOfClass:NSNumber.class]) {
        settings.reverbMix = 50.0;
    }
    return settings;
}

// A pick on the Pitch row keeps what the Effects row holds, and the other way
// round: the two rows set different parts of the same download. A nil pitch
// is Off, which still keeps the effects.
static NSDictionary *YTKACEDownloadEffectWithPitch(NSDictionary *current,
                                                   NSDictionary *pitch) {
    NSMutableDictionary *merged = [@{
        @"semitones": @0.0,
        @"speed": @1.0,
        @"equalizer": @(YTKACEDownloadEffectEqualizer(current)),
        @"reverb": @(YTKACEDownloadEffectReverb(current))
    } mutableCopy];
    if ([pitch isKindOfClass:NSDictionary.class]) [merged addEntriesFromDictionary:pitch];
    return merged;
}

static NSDictionary *YTKACEDownloadEffectWithSound(NSDictionary *current,
                                                   NSInteger equalizer,
                                                   NSInteger reverb) {
    NSMutableDictionary *merged = [current isKindOfClass:NSDictionary.class]
        ? [current mutableCopy] : [NSMutableDictionary dictionary];
    merged[@"equalizer"] = @(equalizer);
    merged[@"reverb"] = @(reverb);
    return merged;
}

// "×1.25", "×0.8".
static NSString *YTKACEDownloadSpeedText(double speed) {
    NSString *text = [NSString stringWithFormat:@"%.2f", speed];
    while ([text hasSuffix:@"0"]) text = [text substringToIndex:text.length - 1];
    if ([text hasSuffix:@"."]) text = [text substringToIndex:text.length - 1];
    return [@"×" stringByAppendingString:text];
}

// "Off", "+2", "Sped Up ×1.25", "+2 · ×1.25".
static NSString *YTKACEDownloadEffectText(NSDictionary *effect) {
    const double semitones = YTKACEDownloadEffectSemitones(effect);
    const double speed = YTKACEDownloadEffectSpeed(effect);
    const BOOL pitched = fabs(semitones) > 0.001;
    // "−3 · ×1" while the player is at another speed: the file doesn't get it.
    if (speed == 1.0 && !(pitched && [effect[@"leavesSpeed"] boolValue])) {
        return pitched ? YTKACEPitchText(semitones) : YTKACELocalized(@"Off");
    }
    NSString *speedText = YTKACEDownloadSpeedText(speed);
    if (pitched) {
        return [NSString stringWithFormat:@"%@ · %@", YTKACEPitchText(semitones), speedText];
    }
    return [NSString stringWithFormat:speed > 1.0 ? YTKACELocalized(@"Sped Up %@")
        : YTKACELocalized(@"Slowed %@"), speedText];
}

// The Effects row's own line: "Off", "Hall", "More Bass · Hall". The names are
// the ones the Audio page and the player's Audio sheet show.
static NSString *YTKACEDownloadEffectsText(NSDictionary *effect) {
    const NSInteger equalizer = YTKACEDownloadEffectEqualizer(effect);
    const NSInteger reverb = YTKACEDownloadEffectReverb(effect);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (equalizer != 0) {
        [parts addObject:YTKACELocalized(YTKACEEqualizerPresetNames()[(NSUInteger)equalizer])];
    }
    if (reverb != 0) {
        [parts addObject:YTKACELocalized(YTKACEReverbPresetNames()[(NSUInteger)reverb])];
    }
    return parts.count == 0 ? YTKACELocalized(@"Off")
        : [parts componentsJoinedByString:@" · "];
}

// What a failed render is called: a pitch change says so, effects on their own
// say that instead.
static NSString *YTKACEDownloadEffectFailureText(NSDictionary *effect) {
    return YTKACEDownloadEffectPitched(effect)
        ? YTKACELocalized(@"The pitch could not be changed.")
        : YTKACELocalized(@"The sound could not be changed.");
}

// Added to the file's name: " [+2]", " [×1.25]", " [+2 ×1.25 EQ]". The effects
// are short tags rather than preset names, which would make long names.
static NSString *YTKACEDownloadEffectSuffix(NSDictionary *effect) {
    const double semitones = YTKACEDownloadEffectSemitones(effect);
    const double speed = YTKACEDownloadEffectSpeed(effect);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (fabs(semitones) > 0.001) [parts addObject:YTKACEPitchText(semitones)];
    if (speed != 1.0) [parts addObject:YTKACEDownloadSpeedText(speed)];
    if (YTKACEDownloadEffectEqualizer(effect) != 0) [parts addObject:YTKACELocalized(@"EQ")];
    if (YTKACEDownloadEffectReverb(effect) != 0) [parts addObject:YTKACELocalized(@"Reverb")];
    return parts.count == 0 ? @"" :
        [NSString stringWithFormat:@" [%@]", [parts componentsJoinedByString:@" "]];
}

// Reads those tags back from a saved file's name: whether the equalizer and
// the reverb are in its sound, so that playing it doesn't add them once more.
void YTKACEDownloadedFileEffects(NSURL *file, BOOL *equalizer, BOOL *reverb) {
    *equalizer = NO;
    *reverb = NO;
    if (!file.isFileURL) return;
    NSString *name = file.lastPathComponent.stringByDeletingPathExtension
        .precomposedStringWithCanonicalMapping;
    NSRange open = [name rangeOfString:@" [" options:NSBackwardsSearch];
    // A part taken out of a saved file has its own tag behind those.
    for (BOOL again = YES; again && open.location != NSNotFound;) {
        again = NO;
        for (NSInteger kind = YTKACEStemBacking; kind <= YTKACEStemOther; kind++) {
            if (![[name substringFromIndex:open.location]
                    hasPrefix:YTKACEStemKindSuffix((YTKACEStemKind)kind)]) continue;
            name = [name substringToIndex:open.location];
            open = [name rangeOfString:@" [" options:NSBackwardsSearch];
            again = YES;
            break;
        }
    }
    if (open.location == NSNotFound) return;
    NSString *tags = [name substringFromIndex:NSMaxRange(open)];
    const NSRange close = [tags rangeOfString:@"]"];
    if (close.location == NSNotFound) return;
    tags = [@" " stringByAppendingString:[tags substringToIndex:close.location]];
    // Last to first, the way they were added.
    BOOL found[2] = {NO, NO};
    NSString *const names[2] = {YTKACELocalized(@"Reverb"), YTKACELocalized(@"EQ")};
    for (NSUInteger index = 0; index < 2; index++) {
        NSString *tag = [@" " stringByAppendingString:names[index]];
        if (![tags hasSuffix:tag]) continue;
        found[index] = YES;
        tags = [tags substringToIndex:tags.length - tag.length];
    }
    // Anything but a pitch and a speed in front, and the brackets are the
    // video's own: "[Slowed + Reverb]".
    NSCharacterSet *numbers = [NSCharacterSet characterSetWithCharactersInString:@"+−×.0123456789 "];
    if ([tags stringByTrimmingCharactersInSet:numbers].length != 0) return;
    *reverb = found[0];
    *equalizer = found[1];
}

// Same as Playback: YouTube's pitch, and its speed too where that is part of the
// sound: while pitch follows speed there, or when both go the same way. A speed
// that is only for watching faster isn't saved. Shorts play as uploaded, so for
// them that changes nothing.
static NSDictionary *YTKACEPlaybackDownloadEffect(BOOL shorts) {
    if (shorts) return @{@"semitones": @0.0, @"speed": @1.0, @"same": @YES};
    const double semitones = YTKACEClampPitch(YTKACEYouTubePitch());
    const double rate = YTKACEActivePlaybackRate();
    const BOOL follows = YTKACEPitchFollowsSpeed();
    const double speed = follows ? rate : YTKACEPitchSharedSpeed(semitones, rate);
    return @{@"semitones": @(semitones), @"speed": @(speed),
             @"keepsPitch": @(!follows && speed != 1.0),
             @"leavesSpeed": @(speed == 1.0 && rate != 1.0), @"same": @YES};
}

// A freshly opened download menu starts here: off, or Same as Playback when
// the Downloads setting says so.
static NSDictionary *YTKACEDefaultDownloadEffect(BOOL shorts) {
    return [YTKACEPreferenceObject(YTKACEDownloadPitchKey) integerValue] == 1
        ? YTKACEPlaybackDownloadEffect(shorts) : nil;
}

// FFmpeg here has no Opus decoder and iOS isn't sure to have one, so Pitch
// needs AAC audio.
static BOOL YTKACEDownloadAudioIsOpus(YTKACEStreamOption *option, NSURL *audioURL) {
    NSString *mime = option.mimeType.lowercaseString ?: @"";
    return [mime containsString:@"opus"] || [mime hasPrefix:@"audio/webm"] ||
        [audioURL.pathExtension.lowercaseString isEqualToString:@"webm"];
}

static const void *YTKACEShortsFullscreenKey = &YTKACEShortsFullscreenKey;
static const void *YTKACEShortsFullscreenAlphaKey =
    &YTKACEShortsFullscreenAlphaKey;
static NSInteger const YTKACEShortsDownloadButtonTag = 0x59544B44;

static BOOL YTKACEContainsShortsDownloadButton(UIView *view) {
    if (view.tag == YTKACEShortsDownloadButtonTag) return YES;
    for (UIView *subview in view.subviews) {
        if (YTKACEContainsShortsDownloadButton(subview)) return YES;
    }
    return NO;
}

void YTKACESetShortsOverlayFullscreen(UIView *overlay,
                                      BOOL fullscreen) {
    for (UIView *subview in overlay.subviews) {
        if (YTKACEContainsShortsDownloadButton(subview)) continue;
        if (fullscreen) {
            if (objc_getAssociatedObject(
                    subview, YTKACEShortsFullscreenAlphaKey) == nil) {
                objc_setAssociatedObject(subview,
                    YTKACEShortsFullscreenAlphaKey, @(subview.alpha),
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            subview.alpha = 0.0;
        } else {
            NSNumber *alpha = objc_getAssociatedObject(
                subview, YTKACEShortsFullscreenAlphaKey);
            if (alpha != nil) {
                subview.alpha = alpha.doubleValue;
                objc_setAssociatedObject(subview,
                    YTKACEShortsFullscreenAlphaKey, nil,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
}

static void YTKACECollectShortsElements(UIView *view, NSMutableArray<UIView *> *found, NSUInteger depth) {
    if (view == nil || depth > 12) return;
    NSString *name = NSStringFromClass(view.class);
    if ([name isEqualToString:@"YTReelElementAsyncComponentView"] ||
        [name isEqualToString:@"YTReelGradientView"] ||
        [name hasPrefix:@"YTShortsStickersView"]) {
        [found addObject:view];
        return;
    }
    for (UIView *subview in view.subviews) YTKACECollectShortsElements(subview, found, depth + 1);
}

void YTKACESetShortsElementsFullscreen(UIView *container, BOOL fullscreen) {
    NSMutableArray<UIView *> *elements = [NSMutableArray array];
    YTKACECollectShortsElements(container, elements, 0);
    for (UIView *element in elements) {
        if (YTKACEContainsShortsDownloadButton(element)) continue;
        if (fullscreen) {
            if (objc_getAssociatedObject(element, YTKACEShortsFullscreenAlphaKey) == nil) {
                objc_setAssociatedObject(element, YTKACEShortsFullscreenAlphaKey, @(element.alpha),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            element.alpha = 0.0;
        } else {
            NSNumber *alpha = objc_getAssociatedObject(element, YTKACEShortsFullscreenAlphaKey);
            element.alpha = alpha != nil ? alpha.doubleValue : 1.0;
            objc_setAssociatedObject(element, YTKACEShortsFullscreenAlphaKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

UIView *YTKACEShortsContainerForView(UIView *view, UIView *fallbackRoot) {
    Class containerClass = NSClassFromString(@"YTReelContainerView");
    if (containerClass == Nil) return nil;
    for (UIView *candidate = view; candidate != nil; candidate = candidate.superview) {
        if ([candidate isKindOfClass:containerClass]) return candidate;
    }
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:fallbackRoot ?: [UIView new]];
    while (stack.count != 0) {
        UIView *candidate = stack.lastObject;
        [stack removeLastObject];
        if ([candidate isKindOfClass:containerClass] && candidate.window != nil &&
            CGRectIntersectsRect([candidate convertRect:candidate.bounds toView:nil], candidate.window.bounds)) {
            return candidate;
        }
        [stack addObjectsFromArray:candidate.subviews];
    }
    return nil;
}

static BOOL YTKACEShortsGlobalFullscreen;
static NSHashTable<UIView *> *YTKACEFadedShortsContainers;
static BOOL YTKACEShortsPivotBypass;

BOOL YTKACEShortsPivotShowBlocked(void) {
    return YTKACEShortsGlobalFullscreen && !YTKACEShortsPivotBypass;
}

BOOL YTKACEShortsNewFullscreenActive(void) {
    return YTKACEShortsGlobalFullscreen;
}

void YTKACEFadeShortsElement(UIView *element) {
    if (element == nil || element.alpha <= 0.01 || YTKACEContainsShortsDownloadButton(element)) return;
    if (objc_getAssociatedObject(element, YTKACEShortsFullscreenAlphaKey) == nil) {
        objc_setAssociatedObject(element, YTKACEShortsFullscreenAlphaKey, @(element.alpha),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    element.alpha = 0.0;
}

void YTKACERegisterFadedShortsContainer(UIView *container) {
    if (container == nil) return;
    if (YTKACEFadedShortsContainers == nil) YTKACEFadedShortsContainers = [NSHashTable weakObjectsHashTable];
    [YTKACEFadedShortsContainers addObject:container];
}

void YTKACESetShortsNewFullscreen(UIView *container, BOOL fullscreen) {
    YTKACEShortsGlobalFullscreen = fullscreen;
    SEL pivotSelector = NSSelectorFromString(fullscreen ? @"hidePivotBar" : @"showPivotBar");
    YTKACEShortsPivotBypass = YES;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            id root = window.rootViewController;
            if ([root respondsToSelector:pivotSelector]) ((void (*)(id, SEL))objc_msgSend)(root, pivotSelector);
        }
    }
    YTKACEShortsPivotBypass = NO;
    if (fullscreen) {
        if (container == nil) return;
        YTKACERegisterFadedShortsContainer(container);
        [UIView animateWithDuration:0.25 animations:^{
            YTKACESetShortsElementsFullscreen(container, YES);
        }];
        return;
    }
    NSArray<UIView *> *faded = YTKACEFadedShortsContainers.allObjects;
    [YTKACEFadedShortsContainers removeAllObjects];
    [UIView animateWithDuration:0.25 animations:^{
        for (UIView *view in faded) YTKACESetShortsElementsFullscreen(view, NO);
    }];
}

@implementation YTKACEDownloadJob
@end

// One song being taken apart, or waiting for its turn: a file in the library,
// or the sound of a download that keeps only a part of it.
@interface YTKACEStemJob : NSObject
// The card's.
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) NSURL *input;
@property(nonatomic, assign) YTKACEStemKind kind;
// Where the work is done.
@property(nonatomic, strong) NSURL *folder;
@property(nonatomic, assign) BOOL started;
// Read from the separator's own queue, so it is atomic, as the download card's
// cancel is.
@property(atomic, assign) BOOL cancelled;
// Called once, on the main queue, with the file that was made in `folder` or
// what went wrong; with neither when it was cancelled. What is in `folder` is
// then the caller's to move or throw away.
@property(nonatomic, copy, nullable) void (^finished)(YTKACEStemJob *job, NSURL *_Nullable output,
                                                      NSString *_Nullable error);
@end

@implementation YTKACEStemJob
@end

// "<name> [Backing].m4a" next to the file it was made from, numbered when
// that name is taken, the way a download's own name is. Out of a video or a
// Short it goes to Audio, where a sound file is looked for; a playlist's folder
// keeps its own together. The suffix is the separator's, so the five parts are
// spelled the same way everywhere.
static NSURL *YTKACEStemDestination(NSURL *input, YTKACEStemKind kind) {
    NSURL *directory = input.URLByDeletingLastPathComponent;
    NSURL *downloads = directory.URLByDeletingLastPathComponent;
    if ([@[@"Video", @"Shorts"] containsObject:directory.lastPathComponent] &&
        [downloads.lastPathComponent isEqualToString:@"Downloads"]) {
        directory = [downloads URLByAppendingPathComponent:@"Audio" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:directory
            withIntermediateDirectories:YES attributes:nil error:nil];
    }
    NSString *base = [input.lastPathComponent.stringByDeletingPathExtension
        stringByAppendingString:YTKACEStemKindSuffix(kind)];
    NSURL *destination = [directory URLByAppendingPathComponent:
        [base stringByAppendingPathExtension:@"m4a"]];
    for (NSInteger suffix = 2;
         [NSFileManager.defaultManager fileExistsAtPath:destination.path] && suffix < 1000;
         suffix++) {
        destination = [directory URLByAppendingPathComponent:
            [[NSString stringWithFormat:@"%@ %ld", base, (long)suffix]
                stringByAppendingPathExtension:@"m4a"]];
    }
    return destination;
}

// What the library shows for the original goes with the new file: its artwork,
// put in a picture next to it, and its channel and segments. Reads files, so
// not on the main queue.
static void YTKACECopyStemDetails(NSURL *input, NSURL *destination) {
    NSData *artwork = YTKACEMediaArtworkData(input);
    if (artwork.length > 2) {
        const uint8_t *bytes = (const uint8_t *)artwork.bytes;
        NSString *extension = bytes[0] == 0x89 && bytes[1] == 0x50 ? @"png" : @"jpg";
        [artwork writeToURL:[destination.URLByDeletingPathExtension
                                URLByAppendingPathExtension:extension] atomically:YES];
    }
    YTKACECopyDownloadInfo(input, destination);
}

// The model doesn't run in the background, so the screen isn't left to go dark
// while a song is taken apart. YouTube sets this for itself as it plays and
// stops, so it is asked for again with every step, and left to YouTube at the
// end while it plays. The library's player never touches it, so nothing would
// put it back there.
static void YTKACEStemKeepAwake(BOOL awake) {
    if (!awake && !(YTKACEDownloadPlaybackSession.existingSession.player.rate > 0.0f)) {
        NSDictionary *playing = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
        if ([playing[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0.0) return;
    }
    UIApplication.sharedApplication.idleTimerDisabled = awake;
}

@interface YTKACEDownloadCoordinator () <NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, YTKACEDownloadJob *> *jobs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, YTKACEDownloadJob *> *activeJobs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, YTKACEDownloadJob *> *retryableJobs;
@property(nonatomic, weak) UIView *downloadSourceView;
@property(nonatomic, strong, nullable) id externalResponse;
@property(nonatomic, weak) UIView *externalSourceView;
@property(nonatomic, assign) BOOL pendingSavesToPhotos;
@property(nonatomic, assign) BOOL pendingSharesFile;
@property(nonatomic, copy, nullable) NSString *pendingFolder;
@property(nonatomic, assign) NSInteger pendingFolderIndex;
@property(nonatomic, strong, nullable) NSDate *pendingOrderBase;
@property(nonatomic, copy, nullable) NSDictionary *pendingClip;
// Pitch picked in the download menu, until a download takes it.
@property(nonatomic, copy, nullable) NSDictionary *pendingAudioEffect;
// The menu showing is the Shorts one.
@property(nonatomic, assign) BOOL pendingShorts;
// Backing Track Only was tapped, until the download takes it.
@property(nonatomic, strong, nullable) NSNumber *pendingStem;
// The songs to take apart in the order they were asked for, the first of them
// under way. One at a time: the model and its buffers are large, and this runs
// inside YouTube, which iOS stops as a whole when the process grows too far.
@property(nonatomic, strong) NSMutableArray<YTKACEStemJob *> *stemLine;
// The ones out of the library that failed, by their cards, for its retry.
@property(nonatomic, strong) NSMutableDictionary<NSString *, YTKACEStemJob *> *failedStems;
@property(nonatomic, assign) BOOL batchSharing;
@property(nonatomic, strong) NSMutableArray<NSURL *> *batchShareURLs;
// Finished downloads the share sheet is still to be shown for.
@property(nonatomic, strong, nullable) NSMutableArray<NSURL *> *unsharedURLs;
@property(nonatomic, copy, nullable) NSArray<YTKACEStreamOption *> *directOptions;
@property(nonatomic, copy, nullable) NSString *directOptionsVideoID;
@property(nonatomic, assign) BOOL forceSABRNext;
@property(nonatomic, copy, nullable) YTKACEDownloadResultHandler pendingResult;
@property(nonatomic, assign) BOOL pendingQueued;
@property(nonatomic, assign) NSUInteger launchCount;
- (void)resolveSaveDestinationFromView:(nullable UIView *)sourceView
                                  then:(dispatch_block_t)continuation;
- (void)showAudioLanguagesForVideo:(nullable YTKACEStreamOption *)videoOption
                         audioOnly:(BOOL)audioOnly
                          category:(NSString *)category;
- (BOOL)beginSABRDownloadVideo:(nullable YTKACEStreamOption *)videoOption
                         audio:(YTKACEStreamOption *)audioOption
                     audioOnly:(BOOL)audioOnly
                      category:(NSString *)category;
- (BOOL)hasStorageForJob:(YTKACEDownloadJob *)job;
- (void)reportOutcome:(YTKACEDownloadOutcome)outcome
               forJob:(YTKACEDownloadJob *)job;
- (void)failJob:(YTKACEDownloadJob *)job
          title:(NSString *)title
          error:(nullable NSError *)error;
- (void)rememberRetryableJob:(YTKACEDownloadJob *)job;
- (BOOL)startDirectFallbackForJob:(YTKACEDownloadJob *)job
                            error:(nullable NSError *)error;
- (void)startDirectJob:(YTKACEDownloadJob *)job;
- (void)presentShareSheetForURL:(NSURL *)url;
- (void)launchJob:(YTKACEDownloadJob *)job;
- (void)retryJobWithIdentifier:(NSString *)identifier;
- (void)resolveAudioDestinationFromView:(nullable UIView *)sourceView
                                   then:(dispatch_block_t)continuation;
- (void)mergeVideoURL:(NSURL *)videoURL audioURL:(NSURL *)audioURL
                   job:(YTKACEDownloadJob *)job;
- (void)saveCompletedURL:(NSURL *)URL job:(YTKACEDownloadJob *)job
                extension:(NSString *)extension;
- (void)startSABRJob:(YTKACEDownloadJob *)job;
- (nullable YTKACEStreamOption *)fallbackVideoForJob:(YTKACEDownloadJob *)job;
- (NSString *)safeFilename:(NSString *)filename;
- (NSString *)failureMessageForError:(nullable NSError *)error
                                  job:(nullable YTKACEDownloadJob *)job;
@end

static NSString * const YTKACESaveLocationKey =
    @"YTKACE.Preference.Downloads.SaveLocation";
static NSString * const YTKACEAudioSaveLocationKey =
    @"YTKACE.Preference.Downloads.AudioSaveLocation";

static NSString *YTKACEPhotosAlbumName(void) {
    id value = YTKACEPreferenceObject(@"YTKACE.Preference.Downloads.PhotosAlbum");
    if (![value isKindOfClass:NSString.class]) return @"";
    return [value stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// One save at a time, so back-to-back downloads don't each create the album.
static dispatch_queue_t YTKACEPhotosAlbumQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("YTKACE.PhotosAlbum", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static PHAssetCollection *YTKACEFetchPhotosAlbum(NSString *name) {
    PHFetchOptions *options = [PHFetchOptions new];
    options.predicate = [NSPredicate predicateWithFormat:@"title = %@", name];
    return [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                    subtype:PHAssetCollectionSubtypeAlbumRegular
                                                    options:options].firstObject;
}

void YTKACESaveVideoToPhotosFile(NSURL *url,
                                 void (^completion)(BOOL, NSError *)) {
    YTKACESaveVideoToPhotosFileWithDate(url, nil, completion);
}

void YTKACESaveVideoToPhotosFileWithDate(NSURL *url, NSDate *date,
                                         void (^completion)(BOOL, NSError *)) {
    if (url == nil) {
        if (completion != NULL) completion(NO, nil);
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSNumber *size = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        NSMutableString *codecs = [NSMutableString string];
        for (AVAssetTrack *track in asset.tracks) {
            for (id description in track.formatDescriptions) {
                const FourCharCode subtype = CMFormatDescriptionGetMediaSubType(
                    (CMFormatDescriptionRef)description);
                [codecs appendFormat:@"%c%c%c%c ",
                 (char)((subtype >> 24) & 0xFF), (char)((subtype >> 16) & 0xFF),
                 (char)((subtype >> 8) & 0xFF), (char)(subtype & 0xFF)];
            }
        }
        YTKACEDownloadLog(@"photos", @"save %@ bytes=%@ codecs=[%@]",
                          url.lastPathComponent, size, codecs);

        void (^finish)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
            if (!success) {
                YTKACEDownloadLog(@"photos", @"failed domain=%@ code=%ld",
                                  error.domain, (long)error.code);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion != NULL) completion(success, error);
            });
        };
        void (^save)(void) = ^{
            [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
                PHAssetChangeRequest *request =
                    [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
                if (date != nil) request.creationDate = date;
            } completionHandler:finish];
        };
        NSString *albumName = YTKACEPhotosAlbumName();
        void (^saveToAlbum)(void) = ^{
            dispatch_async(YTKACEPhotosAlbumQueue(), ^{
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                __block BOOL saved = NO;
                __block NSError *failure = nil;
                PHAssetCollection *album = YTKACEFetchPhotosAlbum(albumName);
                [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
                    PHAssetChangeRequest *request =
                        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
                    if (date != nil) request.creationDate = date;
                    PHObjectPlaceholder *placeholder = request.placeholderForCreatedAsset;
                    PHAssetCollectionChangeRequest *albumRequest = album != nil
                        ? [PHAssetCollectionChangeRequest changeRequestForAssetCollection:album]
                        : [PHAssetCollectionChangeRequest
                            creationRequestForAssetCollectionWithTitle:albumName];
                    if (placeholder != nil) [albumRequest addAssets:@[placeholder]];
                } completionHandler:^(BOOL success, NSError *error) {
                    saved = success;
                    failure = error;
                    dispatch_semaphore_signal(done);
                }];
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                if (saved) {
                    finish(YES, nil);
                    return;
                }
                YTKACEDownloadLog(@"photos", @"album %@ failed domain=%@ code=%ld, saving without it",
                                  albumName, failure.domain, (long)failure.code);
                save();
            });
        };

        void (^afterAuthorization)(PHAuthorizationStatus) =
            ^(PHAuthorizationStatus status) {
            if (status == PHAuthorizationStatusAuthorized ||
                status == PHAuthorizationStatusLimited) {
                save();
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                YTKACEShowNotice(YTKACELocalized(
                    @"YouTube needs permission to add to Photos."));
                if (completion != NULL) completion(NO, nil);
            });
        };

        if (@available(iOS 14.0, *)) {
            // Putting videos in an album needs full library access; without
            // it they still go to Photos on their own.
            if (albumName.length != 0) {
                [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite
                                                           handler:^(PHAuthorizationStatus status) {
                    if (status == PHAuthorizationStatusAuthorized ||
                        status == PHAuthorizationStatusLimited) {
                        saveToAlbum();
                        return;
                    }
                    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                                               handler:afterAuthorization];
                }];
                return;
            }
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                                       handler:afterAuthorization];
        } else {
            [PHPhotoLibrary requestAuthorization:afterAuthorization];
        }
    });
}

@implementation YTKACEDownloadCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACEDownloadCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACEDownloadCoordinator new];
    });
    return coordinator;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _jobs = [NSMutableDictionary dictionary];
        _activeJobs = [NSMutableDictionary dictionary];
        _stemLine = [NSMutableArray array];
        _failedStems = [NSMutableDictionary dictionary];
        __weak YTKACEDownloadCoordinator *weakCoordinator = self;
        void (^prune)(NSNotification *) = ^(__unused NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YTKACEDownloadCoordinator *strongCoordinator = weakCoordinator;
                if (strongCoordinator == nil) return;
                YTKACEPrunePendingDownloads([NSSet setWithArray:strongCoordinator.activeJobs.allKeys]);
            });
        };
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadJobsDidChangeNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:prune];
        NSURLSessionConfiguration *configuration =
            NSURLSessionConfiguration.defaultSessionConfiguration;
        configuration.timeoutIntervalForRequest = 30.0;
        configuration.timeoutIntervalForResource = 60.0 * 60.0;
        NSOperationQueue *queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 3;
        _session = [NSURLSession sessionWithConfiguration:configuration
                                                 delegate:self
                                            delegateQueue:queue];
        __weak YTKACEDownloadCoordinator *weakSelf = self;
        YTKACEDownloadProgressView.sharedView.retryHandler = ^(NSString *identifier) {
            [weakSelf retryJobWithIdentifier:identifier];
        };
        YTKACEDownloadProgressView.sharedView.cancelHandler = ^(NSString *identifier) {
            if (YTKACECancelClipUpload(identifier)) return;
            YTKACEDownloadJob *job = weakSelf.activeJobs[identifier];
            // A song being taken apart, in the library or for a download.
            YTKACEStemJob *stem = [weakSelf stemJobWithIdentifier:identifier];
            if (stem != nil ||
                (job != nil && job.sabrTask == nil && job.task == nil && job.directTask == nil)) {
                [YTKACEDownloadProgressView.sharedView finishJob:identifier
                    success:NO message:YTKACELocalized(@"Cancelled")];
                if (job != nil) {
                    job.cancelled = YES;
                    [weakSelf reportOutcome:YTKACEDownloadOutcomeCancelled forJob:job];
                    [weakSelf.activeJobs removeObjectForKey:identifier];
                }
                YTKACEDownloadLog(identifier, stem != nil ? @"cancelled while separating"
                    : @"cancelled before start");
                if (stem != nil) [weakSelf cancelStemJob:stem];
                return;
            }
            job.cancelRequested = YES;
            [job.sabrTask cancel];
            [job.directTask cancel];
            YTKACEFFmpegCancelConversion(identifier);
        };
    }
    return self;
}

- (UIViewController *)topViewController {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
    }
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    if ([controller isKindOfClass:UINavigationController.class]) {
        controller = ((UINavigationController *)controller).visibleViewController;
    }
    if ([controller isKindOfClass:UITabBarController.class]) {
        controller = ((UITabBarController *)controller).selectedViewController;
    }
    return controller;
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    NSString *notice = title.length != 0 && message.length != 0
        ? [NSString stringWithFormat:@"%@\n%@", title, message]
        : (title.length != 0 ? title : message);
    [self showCompactNotice:notice];
}

- (NSString *)failureMessageForError:(NSError *)error
                                  job:(YTKACEDownloadJob *)job {
    NSString *detail = error.localizedDescription ?: YTKACELocalized(@"The download did not complete.");
    // Before the merge's own message: FFmpeg reports a full disk as a
    // failed merge too.
    if (YTKACEErrorIsOutOfSpace(error)) {
        return job.audioOnly
            ? YTKACELocalized(@"There isn't enough storage to finish this download. Free up some space, then try again.")
            : YTKACELocalized(@"There isn't enough storage to finish this download. Free up some space or pick a lower quality, then try again.");
    }
    if (error.code == NSURLErrorCancelled) return YTKACELocalized(@"The download was cancelled.");
    if ([error.domain isEqualToString:@"YTKACESABR"]) {
        switch (error.code) {
            case 1:
            case 2:
                return YTKACELocalized(@"No usable download session came back. Start the video briefly so a fresh one is issued, then try again.");
            case 4:
                return YTKACELocalized(@"The stream request was turned down. Close and reopen the video, let it play for a moment, then try again.");
            case 5:
            case 8:
                return YTKACELocalized(@"The transfer ended early. Try once more, or drop to a lower quality.");
            case 6:
                return YTKACELocalized(@"This format is not permitted on this device. Pick a different quality.");
            case 9:
                return YTKACELocalized(@"The high-resolution stream could not be refreshed. Give the video a moment of playback and try again.");
            case 10:
                return YTKACELocalized(@"This video has not been set up for streaming yet. Start playing it for a second or two, then try the download again.");
            default:
                break;
        }
    }
    if ([error.domain isEqualToString:@"YTKACEFFmpeg"]) {
        NSString *quality = job.videoOption.qualityLabel.length != 0
            ? job.videoOption.qualityLabel : YTKACELocalized(@"selected quality");
        return [NSString stringWithFormat:
            YTKACELocalized(@"%@ downloaded, but its video and audio could not be merged. Try another %@ format.\n%@"),
            quality, quality, detail];
    }
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        if (error.code == NSURLErrorNotConnectedToInternet) {
            return YTKACELocalized(@"The network connection is offline. Reconnect and retry.");
        }
        if (error.code == NSURLErrorTimedOut) {
            return YTKACELocalized(@"The download timed out. Retry on a stable connection.");
        }
    }
    return detail;
}

- (id)findPlayerResponseFromObject:(id)object
                           visited:(NSHashTable *)visited
                             depth:(NSUInteger)depth
                             trace:(BOOL)trace {
    if (object == nil || depth > 14 || [visited containsObject:object]) {
        return nil;
    }
    [visited addObject:object];
    SEL dataSelector = NSSelectorFromString(@"playerData");
    if ([object respondsToSelector:dataSelector]) {
        id data = ((id (*)(id, SEL))objc_msgSend)(object, dataSelector);
        if (data != nil) {
            return object;
        }
    }
    for (NSString *name in @[@"contentPlayerResponse", @"playerResponse",
                              @"_youtubeiOSPlayerViewController",
                              @"parentViewController", @"eventsDelegate",
                              @"parentResponder", @"playbackController"]) {
        SEL selector = NSSelectorFromString(name);
        if (![object respondsToSelector:selector]) {
            continue;
        }
        id related = ((id (*)(id, SEL))objc_msgSend)(object, selector);
        id response = [self findPlayerResponseFromObject:related
                                                 visited:visited
                                                   depth:depth + 1
                                                   trace:trace];
        if (response != nil) {
            return response;
        }
    }
    if ([object isKindOfClass:UIResponder.class]) {
        return [self findPlayerResponseFromObject:
            ((UIResponder *)object).nextResponder visited:visited
                                                   depth:depth + 1
                                                   trace:trace];
    }
    return nil;
}

- (id)playerResponseFromView:(UIView *)view {
    NSHashTable *visited = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsObjectPointerPersonality];
    return [self findPlayerResponseFromObject:view visited:visited depth:0 trace:NO];
}

- (id)tracedPlayerResponseFromView:(UIView *)view {
    NSHashTable *visited = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsObjectPointerPersonality];
    return [self findPlayerResponseFromObject:view visited:visited depth:0 trace:NO];
}

- (id)videoOverlayControllerFromView:(UIView *)view {
    UIResponder *current = view;
    Class overlayClass = NSClassFromString(
        @"YTMainAppVideoPlayerOverlayViewController");
    for (NSUInteger depth = 0; current != nil && depth < 24; depth++) {
        if (overlayClass != Nil && [current isKindOfClass:overlayClass]) {
            return current;
        }
        current = current.nextResponder;
    }
    return nil;
}

- (id)videoPlayerResponseFromView:(UIView *)view {
    id overlay = [self videoOverlayControllerFromView:view];
    SEL parentSelector = NSSelectorFromString(@"parentViewController");
    id playerController = [overlay respondsToSelector:parentSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(overlay, parentSelector) : nil;
    for (NSString *name in @[@"contentPlayerResponse", @"playerResponse"]) {
        SEL selector = NSSelectorFromString(name);
        if ([playerController respondsToSelector:selector]) {
            id response = ((id (*)(id, SEL))objc_msgSend)(playerController, selector);
            if (response != nil) {
                return response;
            }
        }
    }
    return [self playerResponseFromView:view];
}

- (UIImage *)menuIcon:(NSString *)symbol {
    NSDictionary<NSString *, NSString *> *assets = @{
        @"play": @"ig_icon_play_outline_24_Normal",
        @"music.note": @"yt_outline_music_24pt",
        @"play.circle": @"play_arrow_circle_24pt_3x_Normal",
        @"photo": @"youtube_outline_image_24pt",
        @"doc.on.doc": @"yt_outline_copy_24pt",
        @"chevron.right": @"yt_outline_chevron_right_24pt_2x_Normal",
        @"arrow.up.left.and.arrow.down.right": @"ic_fullscreen_3x_Normal",
        @"arrow.down.right.and.arrow.up.left": @"ic_fullscreen_exit_3x_Normal",
        @"ytkace.system": @"ig_icon_play_outline_24_Normal",
        @"ytkace.infuse": @"play.tv",
        @"ytkace.vlc": @"play.circle"
    };
    UIImage *image = YTKACEAssetImage(assets[symbol] ?: @"", symbol);
    if (image != nil) {
        if ([symbol isEqualToString:@"ytkace.infuse"])
            return [[UIImage systemImageNamed:@"play.tv"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        if ([symbol isEqualToString:@"ytkace.vlc"])
            return [[UIImage systemImageNamed:@"play.circle"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0
                                                        weight:UIImageSymbolWeightRegular];
    return [[UIImage systemImageNamed:symbol withConfiguration:configuration]
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (void)presentNativeSheetWithTitle:(NSString *)title
                           subtitle:(NSString *)subtitle
                         sourceView:(UIView *)sourceView
                            actions:(NSArray<NSDictionary *> *)actions {

    id presenter = [self topViewController];
    UIResponder *responder = sourceView;
    id sourceController = nil;
    for (NSUInteger depth = 0; responder != nil && depth < 20; depth++) {
        if ([responder isKindOfClass:UIViewController.class]) {
            sourceController = (UIViewController *)responder;
        }
        SEL eventsSelector = NSSelectorFromString(@"eventsDelegate");
        if ([responder respondsToSelector:eventsSelector]) {
            id events = ((id (*)(id, SEL))objc_msgSend)(responder, eventsSelector);
            if (events != nil) {
                sourceController = events;
                break;
            }
        }
        responder = responder.nextResponder;
    }
    presenter = sourceController ?: presenter;
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL makeDetailed = NSSelectorFromString(
        @"actionWithTitle:iconImage:secondaryIconImage:accessibilityIdentifier:handler:");
    SEL makeSimple = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    id sheet = actionClass != Nil
        ? YTKACEMakeSheet(title.length != 0 ? title : nil, subtitle.length != 0 ? subtitle : nil)
        : nil;
    if (sheet != nil) {
        if (title.length != 0 || subtitle.length != 0) {
            @try {
                id header = [sheet valueForKey:@"_headerView"];
                SEL divider = NSSelectorFromString(@"showHeaderDivider");
                if ([header respondsToSelector:divider]) {
                    ((void (*)(id, SEL))objc_msgSend)(header, divider);
                }
            } @catch (__unused NSException *exception) {
            }
        }
        for (NSDictionary *item in actions) {
            dispatch_block_t handler = item[@"handler"];
            UIImage *icon = item[@"icon"];
            UIImage *secondary = item[@"secondary"];
            id action = nil;
            if (secondary != nil && [actionClass respondsToSelector:makeDetailed]) {
                action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                    actionClass, makeDetailed, item[@"title"], icon, secondary, nil,
                    handler);
            } else if ([actionClass respondsToSelector:makeSimple]) {
                action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
                    actionClass, makeSimple, item[@"title"], icon, 0, handler);
            }
            if (action != nil && [sheet respondsToSelector:NSSelectorFromString(@"addAction:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    sheet, NSSelectorFromString(@"addAction:"), action);
            }
        }
        YTKACEShowSheet(sheet, presenter);
        return;
    }
    [self showCompactNotice:YTKACELocalized(@"YouTube menu unavailable")];
}

- (NSDictionary *)sheetAction:(NSString *)title
                          icon:(NSString *)icon
                     secondary:(UIImage *)secondary
                       handler:(dispatch_block_t)handler {
    NSMutableDictionary *item = [@{
        @"title": title,
        @"icon": [self menuIcon:icon] ?: [UIImage new],
        @"handler": [handler copy]
    } mutableCopy];
    if (secondary != nil) {
        item[@"secondary"] = secondary;
    }
    return item;
}

- (void)resolveSaveDestinationFromView:(UIView *)sourceView
                                  then:(dispatch_block_t)continuation {
    const NSInteger mode = [NSUserDefaults.standardUserDefaults
        integerForKey:YTKACESaveLocationKey];
    YTKACEDownloadLog(@"save", @"destination mode=%ld", (long)mode);
    if (mode != 2) {
        self.pendingSavesToPhotos = mode == 1;
        self.pendingSharesFile = mode == 3;
        if (continuation != NULL) continuation();
        return;
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSArray *actions = @[
        [self sheetAction:YTKACELocalized(@"YTKACE Library") icon:@"arrow.down.circle"
            secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = NO;
                weakSelf.pendingSharesFile = NO;
                if (continuation != NULL) continuation();
            }],
        [self sheetAction:YTKACELocalized(@"Photos") icon:@"photo.on.rectangle"
            secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = YES;
                weakSelf.pendingSharesFile = NO;
                if (continuation != NULL) continuation();
            }],
        [self sheetAction:YTKACELocalized(@"Share Sheet")
            icon:@"square.and.arrow.up" secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = NO;
                weakSelf.pendingSharesFile = YES;
                if (continuation != NULL) continuation();
            }]
    ];
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Save to")
        subtitle:nil sourceView:sourceView actions:actions];
}

- (void)resolveAudioDestinationFromView:(UIView *)sourceView
                                   then:(dispatch_block_t)continuation {
    const NSInteger mode = [NSUserDefaults.standardUserDefaults
        integerForKey:YTKACEAudioSaveLocationKey];
    YTKACEDownloadLog(@"save", @"audio destination mode=%ld", (long)mode);
    if (mode != 2) {
        self.pendingSavesToPhotos = mode == 1;
        self.pendingSharesFile = mode == 3;
        if (continuation != NULL) continuation();
        return;
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSArray *actions = @[
        [self sheetAction:YTKACELocalized(@"YTKACE Library")
            icon:@"arrow.down.circle" secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = NO;
                weakSelf.pendingSharesFile = NO;
                if (continuation != NULL) continuation();
            }],
        [self sheetAction:YTKACELocalized(@"Photos")
            icon:@"photo.on.rectangle" secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = YES;
                weakSelf.pendingSharesFile = NO;
                if (continuation != NULL) continuation();
            }],
        [self sheetAction:YTKACELocalized(@"Share Sheet")
            icon:@"square.and.arrow.up" secondary:nil handler:^{
                weakSelf.pendingSavesToPhotos = NO;
                weakSelf.pendingSharesFile = YES;
                if (continuation != NULL) continuation();
            }]
    ];
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Save to")
        subtitle:nil sourceView:sourceView actions:actions];
}

- (void)showDownloadMenu {
    [self showDownloadMenuFromButton:nil];
}

- (UIView *)sheetAnchorForView:(UIView *)source {
    UIViewController *top = [self topViewController];
    UIView *host = top.viewIfLoaded;
    if (host == nil || host.window == nil) return source;
    if (source != nil && source.window != nil &&
        [source isDescendantOfView:host]) {
        return source;
    }
    static UIView *anchor;
    if (anchor == nil) {
        anchor = [[UIView alloc] initWithFrame:CGRectZero];
        anchor.userInteractionEnabled = NO;
        anchor.backgroundColor = UIColor.clearColor;
        anchor.accessibilityIdentifier = @"YTKACE Sheet Anchor";
    }
    if (anchor.superview != host) {
        [anchor removeFromSuperview];
        [host addSubview:anchor];
    }
    CGRect frame;
    if (source != nil && source.window != nil) {
        frame = [source convertRect:source.bounds toView:host];
    } else {
        frame = CGRectMake(CGRectGetWidth(host.bounds) - 60.0,
                           CGRectGetHeight(host.bounds) * 0.5, 44.0, 44.0);
    }
    anchor.frame = frame;
    [host sendSubviewToBack:anchor];
    return anchor;
}

- (void)showDownloadMenuForResponse:(id)response
                         sourceView:(UIView *)sourceView
                             shorts:(BOOL)shorts {
    sourceView = [self sheetAnchorForView:sourceView];
    self.externalResponse = response;
    self.externalSourceView = sourceView;
    [self showDownloadMenuFromButton:nil shorts:shorts];
    self.externalResponse = nil;
    self.externalSourceView = nil;
}

- (void)showDownloadMenuFromButton:(UIButton *)button {
    [self showDownloadMenuFromButton:button shorts:NO];
}

- (void)showDownloadMenuFromButton:(UIButton *)button shorts:(BOOL)shorts {
    if (!YTKACEDownloadsEnabled()) {
        return;
    }
    self.pendingClip = nil;
    // A fresh menu starts from the Downloads setting; coming back from the
    // Pitch picker goes straight to the sheet and keeps the choice.
    self.pendingShorts = shorts;
    self.pendingStem = nil;
    self.pendingAudioEffect = YTKACEDefaultDownloadEffect(shorts);
    UIView *anchor = self.externalSourceView ?: button;
    id currentResponse = self.externalResponse
        ?: ([self videoPlayerResponseFromView:button] ?: self.livePlayerResponse);
    if (currentResponse != nil) {
        self.playerResponse = currentResponse;
    }
    if (self.playerResponse == nil) {
        [self showAlertWithTitle:YTKACEBrandName message:YTKACELocalized(@"No active video was found.")];
        return;
    }
    // With the HLS swap the player's response has no formats; fetch the
    // video's own response like the menu's Download does.
    NSString *videoID = [YTKACEStreamResolver videoIDFromPlayerResponse:self.playerResponse];
    if (self.externalResponse == nil && videoID.length != 0 &&
        [YTKACEStreamResolver optionsFromPlayerResponse:self.playerResponse].count == 0) {
        YTKACEDownloadLog(@"resolver", @"player response has no formats, resolving video=%@", videoID);
        YTKACEShowNotice(YTKACELocalized(@"Preparing download"));
        __weak YTKACEDownloadCoordinator *weakSelf = self;
        __weak UIView *weakAnchor = anchor;
        YTKACEResolvePlayerResponse(videoID, ^(id response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (response == nil) {
                    YTKACEDownloadLog(@"resolver", @"resolve failed video=%@ error=%@",
                        videoID, error.localizedDescription ?: @"unknown");
                    YTKACEShowNotice(YTKACELocalized(@"Download unavailable"));
                    return;
                }
                [weakSelf showDownloadMenuForResponse:response sourceView:weakAnchor shorts:NO];
            });
        });
        return;
    }
    self.downloadSourceView = anchor;
    [self presentDownloadSheetFromView:anchor];
}

// Everything but the voice. The audio comes down as it always does and is
// taken apart before it's saved, so the pitch and the effects picked for it
// still count.
- (void)startBackingTrackFromView:(UIView *)sourceView {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    [self resolveAudioDestinationFromView:sourceView then:^{
        weakSelf.pendingStem = @(YTKACEStemBacking);
        [weakSelf startAudioDownload];
    }];
}

// The menus' Backing Track Only row, under Download Audio, where the model can
// run at all.
- (void)addBackingTrackActionTo:(NSMutableArray *)actions fromView:(UIView *)sourceView {
    if (!YTKACEStemSeparationAvailable()) return;
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    [actions insertObject:[self sheetAction:YTKACELocalized(@"Backing Track Only") icon:@"mic.slash"
        secondary:[self menuIcon:@"chevron.right"] handler:^{
            [weakSelf startBackingTrackFromView:sourceView];
        }] atIndex:2];
}

- (id)clipRangeActionFromView:(UIView *)sourceView {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    return [self sheetAction:YTKACELocalized(@"Download or Post a Range") icon:@"scissors"
        secondary:[self menuIcon:@"chevron.right"] handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [weakSelf showClipRangeFromView:sourceView];
                });
        }];
}

// Where in the library a video from the open menu goes.
- (NSString *)videoCategory {
    return self.pendingShorts ? @"Shorts" : @"Video";
}

- (void)presentDownloadSheetFromView:(UIView *)anchor {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    UIImage *chevron = [self menuIcon:@"chevron.right"];
    NSMutableArray *actions = [@[
        [self sheetAction:YTKACELocalized(@"Download Video") icon:@"play"
            secondary:chevron handler:^{
                [weakSelf resolveSaveDestinationFromView:anchor then:^{
                    [weakSelf startVideoDownloadForCategory:weakSelf.videoCategory];
                }];
            }],
        [self sheetAction:YTKACELocalized(@"Download Audio") icon:@"music.note"
            secondary:chevron handler:^{
                [weakSelf resolveAudioDestinationFromView:anchor then:^{
                    [weakSelf startAudioDownload];
                }];
            }],
        [self clipRangeActionFromView:anchor],
        [self audioEffectActionFromView:anchor reopen:^{
            [weakSelf presentDownloadSheetFromView:anchor];
        }],
        [self soundEffectActionFromView:anchor reopen:^{
            [weakSelf presentDownloadSheetFromView:anchor];
        }],
        [self sheetAction:YTKACELocalized(@"Play in External Player") icon:@"play.circle"
            secondary:chevron handler:^{ [weakSelf showExternalPlayerMenuFromView:anchor]; }],
        [self sheetAction:YTKACELocalized(@"Save Image") icon:@"photo"
            secondary:nil handler:^{ [weakSelf saveThumbnail]; }],
        [self sheetAction:YTKACELocalized(@"Copy Information") icon:@"doc.on.doc"
            secondary:chevron handler:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [weakSelf showCopyInformationMenuFromView:anchor];
                    });
            }]
    ] mutableCopy];
    [self addBackingTrackActionTo:actions fromView:anchor];
    [self presentNativeSheetWithTitle:
        [YTKACEStreamResolver authorFromPlayerResponse:self.playerResponse]
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:anchor actions:actions];
}

// The menus' Pitch row: what's picked now, opening the picker.
- (NSDictionary *)audioEffectActionFromView:(UIView *)anchor
                                     reopen:(dispatch_block_t)reopen {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSString *title = [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Pitch"),
        YTKACEDownloadEffectText(self.pendingAudioEffect)];
    return [self sheetAction:title icon:@"tuningfork"
        secondary:[self menuIcon:@"chevron.right"] handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [weakSelf showAudioEffectPickerFromView:anchor reopen:reopen];
                });
        }];
}

// One picker row. Sheets close on a tap, so the menu it came from opens
// again, keeping the choice for the download started there.
- (NSDictionary *)audioEffectChoice:(NSString *)title
                               icon:(NSString *)icon
                             effect:(NSDictionary *)effect
                           selected:(BOOL)selected
                             reopen:(dispatch_block_t)reopen {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    return [self sheetAction:title icon:icon
        secondary:selected ? [self menuIcon:@"checkmark"] : nil handler:^{
            weakSelf.pendingAudioEffect =
                YTKACEDownloadEffectWithPitch(weakSelf.pendingAudioEffect, effect);
            YTKACEDownloadLog(@"effect", @"picked %@", YTKACEDownloadEffectText(effect));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (reopen != nil) reopen();
                });
        }];
}

// Off, the pitch steps, sped up and slowed (pitch moving with the speed),
// and Same as Playback.
- (void)showAudioEffectPickerFromView:(UIView *)anchor reopen:(dispatch_block_t)reopen {
    NSDictionary *current = self.pendingAudioEffect;
    const BOOL same = [current[@"same"] boolValue];
    const double currentSemitones = YTKACEDownloadEffectSemitones(current);
    const double currentSpeed = YTKACEDownloadEffectSpeed(current);
    BOOL (^isCurrent)(double, double) = ^BOOL(double semitones, double speed) {
        return !same && fabs(currentSemitones - semitones) < 0.001 &&
            fabs(currentSpeed - speed) < 0.001;
    };
    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:[self audioEffectChoice:YTKACELocalized(@"Off") icon:@"slash.circle"
        effect:nil selected:isCurrent(0.0, 1.0) reopen:reopen]];
    NSDictionary *playback = YTKACEPlaybackDownloadEffect(self.pendingShorts);
    NSArray<NSNumber *> *steps = YTKACEPitchPresets();
    NSNumber *heard = playback[@"semitones"];
    if ([playback[@"speed"] doubleValue] != 1.0 && ![steps containsObject:heard]) {
        // Same as Playback takes the speed along; this is its pitch alone.
        steps = [[steps arrayByAddingObject:heard] sortedArrayUsingSelector:@selector(compare:)];
    }
    for (NSNumber *preset in steps) {
        const double semitones = YTKACEClampPitch(preset.doubleValue);
        if (fabs(semitones) < 0.001) continue;
        [actions addObject:[self audioEffectChoice:YTKACEPitchText(semitones) icon:@"tuningfork"
            effect:@{@"semitones": @(semitones), @"speed": @1.0}
            selected:isCurrent(semitones, 1.0) reopen:reopen]];
    }
    for (NSNumber *speedValue in @[@1.25, @1.5, @0.8]) {
        const double speed = speedValue.doubleValue;
        NSString *title = [NSString stringWithFormat:speed > 1.0
            ? YTKACELocalized(@"Sped Up %@") : YTKACELocalized(@"Slowed %@"),
            YTKACEDownloadSpeedText(speed)];
        [actions addObject:[self audioEffectChoice:title
            icon:speed > 1.0 ? @"hare" : @"tortoise"
            effect:@{@"semitones": @0.0, @"speed": speedValue}
            selected:isCurrent(0.0, speed) reopen:reopen]];
    }
    NSString *playbackTitle = [NSString stringWithFormat:@"%@ · %@",
        YTKACELocalized(@"Same as Playback"), YTKACEDownloadEffectText(playback)];
    [actions addObject:[self audioEffectChoice:playbackTitle icon:@"play.circle"
        effect:playback selected:same reopen:reopen]];
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Pitch")
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:anchor actions:actions];
}

// The menus' Effects row: what the file is saved with, picked here for this
// one download. Nothing is taken from playback on its own, so what is heard
// now is never quietly baked into a file.
- (NSDictionary *)soundEffectActionFromView:(UIView *)anchor
                                     reopen:(dispatch_block_t)reopen {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSString *title = [NSString stringWithFormat:@"%@ · %@", YTKACELocalized(@"Effects"),
        YTKACEDownloadEffectsText(self.pendingAudioEffect)];
    return [self sheetAction:title icon:@"slider.horizontal.3"
        secondary:[self menuIcon:@"chevron.right"] handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [weakSelf showSoundEffectPickerFromView:anchor reopen:reopen];
                });
        }];
}

// One picker row. A row keeps the other kind's choice, and tapping the one
// that is already on turns it off, so the equalizer and the reverb can each be
// set on their own.
- (NSDictionary *)soundEffectChoice:(NSString *)title
                               icon:(NSString *)icon
                          equalizer:(NSInteger)equalizer
                             reverb:(NSInteger)reverb
                           selected:(BOOL)selected
                             reopen:(dispatch_block_t)reopen {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    return [self sheetAction:title icon:icon
        secondary:selected ? [self menuIcon:@"checkmark"] : nil handler:^{
            weakSelf.pendingAudioEffect = YTKACEDownloadEffectWithSound(
                weakSelf.pendingAudioEffect, equalizer, reverb);
            YTKACEDownloadLog(@"effect", @"picked effects %@",
                YTKACEDownloadEffectsText(weakSelf.pendingAudioEffect));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (reopen != nil) reopen();
                });
        }];
}

// Off, the equalizer's presets, the reverb's. Only these two: the renderer
// has units for them, while the evening-out, the spin and the clipping guard
// are playback-only and would do nothing to a file.
- (void)showSoundEffectPickerFromView:(UIView *)anchor reopen:(dispatch_block_t)reopen {
    NSDictionary *current = self.pendingAudioEffect;
    const NSInteger equalizer = YTKACEDownloadEffectEqualizer(current);
    const NSInteger reverb = YTKACEDownloadEffectReverb(current);
    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:[self soundEffectChoice:YTKACELocalized(@"Off") icon:@"slash.circle"
        equalizer:0 reverb:0 selected:(equalizer == 0 && reverb == 0) reopen:reopen]];
    NSArray<NSString *> *equalizers = YTKACEEqualizerPresetNames();
    for (NSUInteger index = 1; index < equalizers.count; index++) {
        const BOOL on = equalizer == (NSInteger)index;
        [actions addObject:[self soundEffectChoice:YTKACELocalized(equalizers[index])
            icon:@"slider.horizontal.3" equalizer:(on ? 0 : (NSInteger)index) reverb:reverb
            selected:on reopen:reopen]];
    }
    NSArray<NSString *> *reverbs = YTKACEReverbPresetNames();
    for (NSUInteger index = 1; index < reverbs.count; index++) {
        const BOOL on = reverb == (NSInteger)index;
        [actions addObject:[self soundEffectChoice:YTKACELocalized(reverbs[index])
            icon:@"waveform" equalizer:equalizer reverb:(on ? 0 : (NSInteger)index)
            selected:on reopen:reopen]];
    }
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Effects")
        subtitle:YTKACELocalized(@"Only the equalizer and the reverb can be saved into a file; "
                                 @"the other sound effects are for playback. Both use the dials in Settings.")
        sourceView:anchor actions:actions];
}

- (void)showCompactNotice:(NSString *)message {
    YTKACEShowNotice(message);
}

- (void)showCopyInformationMenuFromView:(UIView *)sourceView {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSArray *actions = @[
        [self sheetAction:YTKACELocalized(@"Copy Title") icon:@"textformat"
            secondary:nil handler:^{
                UIPasteboard.generalPasteboard.string =
                    [YTKACEStreamResolver titleFromPlayerResponse:weakSelf.playerResponse];
                [weakSelf showCompactNotice:YTKACELocalized(@"Title copied")];
            }],
        [self sheetAction:YTKACELocalized(@"Copy Description") icon:@"line.3.horizontal"
            secondary:nil handler:^{
                NSString *description = [YTKACEStreamResolver
                    descriptionFromPlayerResponse:weakSelf.playerResponse];
                if (description.length == 0) {
                    [weakSelf showCompactNotice:YTKACELocalized(@"No description found")];
                } else {
                    UIPasteboard.generalPasteboard.string = description;
                    [weakSelf showCompactNotice:YTKACELocalized(@"Description copied")];
                }
            }]
    ];
    [self presentNativeSheetWithTitle:nil subtitle:nil
        sourceView:sourceView actions:actions];
}

- (void)showExternalPlayerMenuFromView:(UIView *)sourceView {
    YTKACEStreamOption *option =
        [YTKACEStreamResolver bestPiPVideoFromPlayerResponse:self.playerResponse];
    if (option.URL == nil) {
        [self showAlertWithTitle:YTKACELocalized(@"External Player")
                         message:YTKACELocalized(@"No playable stream is available.")];
        return;
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSString *escaped = [option.URL.absoluteString
        stringByAddingPercentEncodingWithAllowedCharacters:
            NSCharacterSet.URLQueryAllowedCharacterSet];
    NSArray *actions = @[
        [self sheetAction:YTKACELocalized(@"System Player") icon:@"ytkace.system"
            secondary:nil handler:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [weakSelf playInSystemPlayer:option.URL sourceView:sourceView];
                    });
            }],
        [self sheetAction:YTKACELocalized(@"Infuse") icon:@"ytkace.infuse"
            secondary:nil handler:^{
                NSURL *url = [NSURL URLWithString:[NSString
                    stringWithFormat:@"infuse://x-callback-url/play?url=%@",
                    escaped ?: @""]];
                [UIApplication.sharedApplication openURL:url options:@{}
                    completionHandler:^(BOOL success) {
                        if (!success) {
                            [weakSelf showAlertWithTitle:YTKACELocalized(@"Infuse")
                                message:YTKACELocalized(@"Infuse is not installed.")];
                        }
                    }];
            }],
        [self sheetAction:YTKACELocalized(@"VLC") icon:@"ytkace.vlc"
            secondary:nil handler:^{
                NSURL *url = [NSURL URLWithString:[NSString
                    stringWithFormat:@"vlc-x-callback://x-callback-url/stream?url=%@",
                    escaped ?: @""]];
                [UIApplication.sharedApplication openURL:url options:@{}
                    completionHandler:^(BOOL success) {
                        if (!success) {
                            [weakSelf showAlertWithTitle:YTKACELocalized(@"VLC")
                                message:YTKACELocalized(@"VLC is not installed.")];
                        }
                    }];
            }]
    ];
    [self presentNativeSheetWithTitle:YTKACELocalized(@"External Player") subtitle:nil
        sourceView:sourceView actions:actions];
}

- (double)mediaTimeFromObject:(id)object {
    for (NSString *name in @[@"currentVideoMediaTime", @"currentVideoTime",
                              @"currentMediaTime", @"mediaTime"]) {
        SEL selector = NSSelectorFromString(name);
        Method method = class_getInstanceMethod([object class], selector);
        if (method == NULL) {
            continue;
        }
        char type[16] = {};
        method_getReturnType(method, type, sizeof(type));
        if (strcmp(type, @encode(double)) == 0) {
            return ((double (*)(id, SEL))objc_msgSend)(object, selector);
        }
        if (strcmp(type, @encode(float)) == 0) {
            return ((float (*)(id, SEL))objc_msgSend)(object, selector);
        }
    }
    return 0.0;
}

- (void)playInSystemPlayer:(NSURL *)URL sourceView:(UIView *)sourceView {
    if (URL == nil) {
        return;
    }
    double mediaTime = 0.0;
    UIViewController *presenter = nil;
    UIResponder *current = sourceView;
    for (NSUInteger depth = 0; current != nil && depth < 20; depth++) {
        if (mediaTime <= 0.0) {
            mediaTime = [self mediaTimeFromObject:current];
        }
        for (NSString *name in @[@"pauseVideo", @"pausePlayback", @"pause"]) {
            SEL selector = NSSelectorFromString(name);
            Method method = class_getInstanceMethod([current class], selector);
            if (method != NULL && method_getNumberOfArguments(method) == 2) {
                ((void (*)(id, SEL))objc_msgSend)(current, selector);
                break;
            }
        }
        SEL eventsSelector = NSSelectorFromString(@"eventsDelegate");
        if ([current respondsToSelector:eventsSelector]) {
            id events = ((id (*)(id, SEL))objc_msgSend)(current, eventsSelector);
            if (mediaTime <= 0.0) {
                mediaTime = [self mediaTimeFromObject:events];
                SEL parentSelector = NSSelectorFromString(@"parentResponder");
                if ([events respondsToSelector:parentSelector]) {
                    id parent = ((id (*)(id, SEL))objc_msgSend)(events, parentSelector);
                    mediaTime = MAX(mediaTime, [self mediaTimeFromObject:parent]);
                }
            }
            if ([events isKindOfClass:UIViewController.class]) {
                presenter = events;
            }
        }
        if (presenter == nil && [current isKindOfClass:UIViewController.class]) {
            presenter = (UIViewController *)current;
        }
        current = current.nextResponder;
    }
    presenter = presenter ?: [self topViewController];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:URL options:nil];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    // The same pitch as YouTube's player, which this stream stands in for.
    YTKACEApplyPitchToPlayerItem(item, self.pendingShorts ? 0.0 : YTKACEYouTubePitch());
    if (![NSUserDefaults.standardUserDefaults
            boolForKey:@"YTKACE.Preference.Downloads.SubtitlesHidden"]) {
        NSString *key = @"availableMediaCharacteristicsWithMediaSelectionOptions";
        [asset loadValuesAsynchronouslyForKeys:@[key] completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                AVMediaSelectionGroup *group = [asset
                    mediaSelectionGroupForMediaCharacteristic:
                        AVMediaCharacteristicLegible];
                if (group == nil) {
                    YTKACEDownloadLog(@"subs", @"default player no legible group");
                    return;
                }
                for (AVMediaSelectionOption *option in group.options) {
                    if (option.displayName.length == 0) continue;
                    if ([option hasMediaCharacteristic:
                            AVMediaCharacteristicContainsOnlyForcedSubtitles]) {
                        continue;
                    }
                    [item selectMediaOption:option inMediaSelectionGroup:group];
                    YTKACEDownloadLog(@"subs", @"default player selected %@",
                                      option.displayName);
                    return;
                }
                YTKACEDownloadLog(@"subs", @"default player %lu options, none used",
                                  (unsigned long)group.options.count);
            });
        }];
    }
    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    AVPlayerViewController *controller = [AVPlayerViewController new];
    controller.player = player;
    controller.showsPlaybackControls = YES;
    controller.allowsPictureInPicturePlayback = YES;
    if (mediaTime > 0.0) {
        [player seekToTime:CMTimeMakeWithSeconds(mediaTime, NSEC_PER_SEC)
           toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
    [presenter presentViewController:controller animated:YES completion:^{
        [player play];
    }];
}

- (void)saveThumbnail {
    NSURL *url = [YTKACEStreamResolver thumbnailURLFromPlayerResponse:self.playerResponse];
    if (url == nil) {
        [self showAlertWithTitle:YTKACELocalized(@"Save Image") message:YTKACELocalized(@"No thumbnail is available.")];
        return;
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            (void)response;
            UIImage *image = error == nil ? [UIImage imageWithData:data] : nil;
            if (image == nil) {
                [weakSelf showAlertWithTitle:YTKACELocalized(@"Save Image")
                    message:error.localizedDescription ?: YTKACELocalized(@"The image could not be loaded.")];
                return;
            }
            [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
                [PHAssetChangeRequest creationRequestForAssetFromImage:image];
            } completionHandler:^(BOOL success, NSError *saveError) {
                if (success) {
                    [weakSelf showCompactNotice:YTKACELocalized(@"Image saved")];
                } else {
                    [weakSelf showAlertWithTitle:YTKACELocalized(@"Save Image")
                        message:saveError.localizedDescription ?:
                            YTKACELocalized(@"The image could not be saved.")];
                }
            }];
        }];
    [task resume];
}

- (UIViewController *)shortsControllerFromView:(UIView *)sourceView {
    UIResponder *responder = sourceView.nextResponder;
    UIViewController *controller = nil;
    while (responder != nil) {
        if ([responder isKindOfClass:UIViewController.class]) {
            controller = (UIViewController *)responder;
            break;
        }
        responder = responder.nextResponder;
    }
    Class shortsClass = NSClassFromString(@"YTShortsPlayerViewController");
    while (controller != nil) {
        if (shortsClass != Nil && [controller isKindOfClass:shortsClass]) {
            return controller;
        }
        controller = controller.parentViewController;
    }
    return nil;
}

- (void)toggleShortsFullscreenFromView:(UIView *)sourceView {
    UIViewController *controller = [self shortsControllerFromView:sourceView];
    if (controller == nil) {
        UIView *container = YTKACEShortsContainerForView(sourceView, sourceView.window);
        if (container == nil) return;
        YTKACESetShortsNewFullscreen(container, !YTKACEShortsGlobalFullscreen);
        return;
    }
    if (controller != nil) {
            BOOL fullscreen = [objc_getAssociatedObject(
                controller, YTKACEShortsFullscreenKey) boolValue];
            id pivotController = controller.navigationController.parentViewController;
            SEL pivotSelector = NSSelectorFromString(
                fullscreen ? @"showPivotBar" : @"hidePivotBar");
            if ([pivotController respondsToSelector:pivotSelector]) {
                ((void (*)(id, SEL))objc_msgSend)(pivotController, pivotSelector);
            }
            id shortsView = controller.view;
            SEL overlaySelector = NSSelectorFromString(@"playbackOverlay");
            id overlay = [shortsView respondsToSelector:overlaySelector]
                ? ((id (*)(id, SEL))objc_msgSend)(shortsView, overlaySelector) : nil;
            UIView *container = [overlay isKindOfClass:UIView.class]
                ? nil : YTKACEShortsContainerForView(sourceView, controller.view);
            [UIView animateWithDuration:0.3 animations:^{
                if ([overlay isKindOfClass:UIView.class]) {
                    YTKACESetShortsOverlayFullscreen(
                        (UIView *)overlay, !fullscreen);
                } else if (container != nil) {
                    YTKACESetShortsElementsFullscreen(container, !fullscreen);
                }
            }];
            objc_setAssociatedObject(controller, YTKACEShortsFullscreenKey, @(!fullscreen),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            for (NSNumber *delay in @[@0.05, @0.20]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        [controller.view setNeedsLayout];
                        [controller.view layoutIfNeeded];
                    });
            }
            return;
    }
}

- (void)presentShortsDownloadMenuFromView:(UIView *)sourceView
                                  response:(id)response {
    // Shorts have their own download switch.
    if (response == nil) {
        [self showAlertWithTitle:YTKACEBrandName message:YTKACELocalized(@"No active Short was found.")];
        return;
    }
    self.playerResponse = response;
    self.downloadSourceView = sourceView;
    self.pendingClip = nil;
    self.pendingShorts = YES;
    self.pendingStem = nil;
    self.pendingAudioEffect = YTKACEDefaultDownloadEffect(YES);
    [self presentShortsSheetFromView:sourceView];
}

- (void)presentShortsSheetFromView:(UIView *)sourceView {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    UIImage *chevron = [self menuIcon:@"chevron.right"];
    BOOL autoSkip = YTKACEFeatureEnabled(@"autoSkipShorts");
    UIViewController *shortsController = [self shortsControllerFromView:sourceView];
    BOOL fullscreen = shortsController != nil
        ? [objc_getAssociatedObject(shortsController, YTKACEShortsFullscreenKey) boolValue]
        : YTKACEShortsGlobalFullscreen;
    NSString *fullscreenTitle = fullscreen ? YTKACELocalized(@"Exit Fullscreen") : YTKACELocalized(@"Fullscreen");
    NSString *fullscreenIcon = fullscreen
        ? @"arrow.down.right.and.arrow.up.left"
        : @"arrow.up.left.and.arrow.down.right";
    NSMutableArray *actions = [@[
        [self sheetAction:YTKACELocalized(@"Download Video") icon:@"play"
            secondary:chevron handler:^{
                [weakSelf resolveSaveDestinationFromView:sourceView then:^{
                    [weakSelf startVideoDownloadForCategory:@"Shorts"];
                }];
            }],
        [self sheetAction:YTKACELocalized(@"Download Audio") icon:@"music.note"
            secondary:chevron handler:^{
                [weakSelf resolveAudioDestinationFromView:sourceView then:^{
                    [weakSelf startAudioDownload];
                }];
            }],
        [self clipRangeActionFromView:sourceView],
        [self audioEffectActionFromView:sourceView reopen:^{
            [weakSelf presentShortsSheetFromView:sourceView];
        }],
        [self soundEffectActionFromView:sourceView reopen:^{
            [weakSelf presentShortsSheetFromView:sourceView];
        }],
        [self sheetAction:fullscreenTitle icon:fullscreenIcon
            secondary:chevron handler:^{
                [weakSelf toggleShortsFullscreenFromView:sourceView];
            }],
        [self sheetAction:YTKACELocalized(@"Auto-Skip") icon:@"forward.end.fill"
            secondary:[self menuIcon:autoSkip ? @"checkmark.square" : @"square"]
            handler:^{ YTKACESetPreference(@"autoSkipShorts", !autoSkip); }]
    ] mutableCopy];
    [self addBackingTrackActionTo:actions fromView:sourceView];
    [self presentNativeSheetWithTitle:
        [YTKACEStreamResolver authorFromPlayerResponse:self.playerResponse]
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:sourceView actions:actions];
}

- (NSString *)activeReelVideoIDFromView:(UIView *)sourceView {
    SEL activeSelector = NSSelectorFromString(@"activeReelPlaybackVideoID");
    UIResponder *current = sourceView;
    for (NSUInteger depth = 0; current != nil && depth < 16; depth++) {
        if ([current respondsToSelector:activeSelector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(current, activeSelector);
            if ([value isKindOfClass:NSString.class] && [value length] != 0) {
                return value;
            }
        }
        current = current.nextResponder;
    }
    return nil;
}

- (id)reelModelFromView:(UIView *)sourceView {
    SEL contentModel = NSSelectorFromString(@"contentModel");
    UIResponder *current = sourceView;
    for (NSUInteger depth = 0; current != nil && depth < 14; depth++) {
        if ([current respondsToSelector:contentModel]) {
            id model = ((id (*)(id, SEL))objc_msgSend)(current, contentModel);
            if (model != nil) return model;
        }
        current = current.nextResponder;
    }
    return nil;
}

- (void)showShortsDownloadMenuFromView:(UIView *)sourceView {
    id currentResponse = [self tracedPlayerResponseFromView:sourceView];
    if (currentResponse != nil) {
        [self presentShortsDownloadMenuFromView:sourceView
                                       response:currentResponse];
        return;
    }

    id reel = [self reelModelFromView:sourceView];
    NSString *reelID = nil;
    SEL videoSelector = NSSelectorFromString(@"videoId");
    if ([reel respondsToSelector:videoSelector]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(reel, videoSelector);
        if ([value isKindOfClass:NSString.class]) reelID = value;
    }
    NSString *activeID = [self activeReelVideoIDFromView:sourceView];
    NSString *videoID = activeID.length != 0 ? activeID : reelID;

    id cached = YTKACECachedPlayerResponse(videoID);
    if (cached != nil) {
        [self presentShortsDownloadMenuFromView:sourceView response:cached];
        return;
    }

    SEL overrideSelector = NSSelectorFromString(@"playerResponseOverride");
    BOOL reelIsCurrent = reelID.length != 0 &&
        (activeID.length == 0 || [reelID isEqualToString:activeID]);
    if (reelIsCurrent && [reel respondsToSelector:overrideSelector]) {
        id override = ((id (*)(id, SEL))objc_msgSend)(reel, overrideSelector);
        if (override != nil) {
            [self presentShortsDownloadMenuFromView:sourceView response:override];
            return;
        }
    }
    if (videoID.length == 0) {
        [self presentShortsDownloadMenuFromView:sourceView response:nil];
        return;
    }

    __weak YTKACEDownloadCoordinator *weakSelf = self;
    __weak UIView *weakSource = sourceView;
    YTKACEPreparePlayerWithRoute(videoID, NO, ^(id playerResponse,
                                                __unused NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEDownloadCoordinator *strongSelf = weakSelf;
            UIView *strongSource = weakSource;
            if (strongSelf == nil || strongSource == nil) return;
            NSString *resolvedID = [YTKACEStreamResolver
                videoIDFromPlayerResponse:playerResponse];
            BOOL matched = playerResponse != nil &&
                (resolvedID.length == 0 ||
                 [resolvedID isEqualToString:videoID]);
            if (matched) {
                YTKACEStorePlayerResponse(videoID, playerResponse);
                [strongSelf presentShortsDownloadMenuFromView:strongSource
                    response:playerResponse];
                return;
            }
            YTKACEPreparePlayerWithRoute(videoID, YES, ^(id retryResponse,
                                                        __unused NSError *retryError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTKACEDownloadCoordinator *retrySelf = weakSelf;
                    UIView *retrySource = weakSource;
                    if (retrySelf == nil || retrySource == nil) return;
                    NSString *retryID = [YTKACEStreamResolver
                        videoIDFromPlayerResponse:retryResponse];
                    BOOL retryMatched = retryResponse != nil &&
                        (retryID.length == 0 ||
                         [retryID isEqualToString:videoID]);
                    if (retryMatched) {
                        YTKACEStorePlayerResponse(videoID, retryResponse);
                    }
                    [retrySelf presentShortsDownloadMenuFromView:retrySource
                        response:retryMatched ? retryResponse : nil];
                });
            });
        });
    });
}

- (BOOL)loadDirectOptionsThen:(dispatch_block_t)continuation {
    if (!YTKACEDirectDownloadsEnabled()) {
        self.directOptions = nil;
        return NO;
    }
    NSString *videoID = [YTKACEStreamResolver videoIDFromPlayerResponse:self.playerResponse];
    if (videoID.length != 0 && [videoID isEqualToString:self.directOptionsVideoID]) return NO;
    self.directOptionsVideoID = videoID;
    self.directOptions = nil;
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    [YTKACEDirectDownloader fetchOptionsForVideoID:videoID completion:^(NSArray *options) {
        weakSelf.directOptions = options;
        continuation();
    }];
    return YES;
}

- (NSString *)sizeTextForOption:(YTKACEStreamOption *)option {
    return option.contentLength > 0
        ? [NSByteCountFormatter stringFromByteCount:option.contentLength
            countStyle:NSByteCountFormatterCountStyleFile] : YTKACELocalized(@"Unknown size");
}

// Download defaults: Ask (0), Best (-1) or a maximum height for video, and
// Ask (0) or YouTube's default track (1) for audio.
static NSInteger YTKACEDefaultDownloadQuality(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:@"YTKACE.Preference.Downloads.DefaultQuality"];
}

static BOOL YTKACEDefaultDownloadAudio(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:@"YTKACE.Preference.Downloads.DefaultAudio"] == 1;
}

// The number a quality goes by, 1080 for 1080p. For an upright video that's its
// width: 1080p is 1080 wide and 1920 high there.
static NSInteger YTKACEOptionHeight(YTKACEStreamOption *option) {
    NSScanner *scanner = [NSScanner scannerWithString:option.qualityLabel ?: @""];
    NSInteger value = 0;
    if ([scanner scanInteger:&value] && value > 0) return value;
    return option.width > 0 ? MIN(option.width, option.height) : option.height;
}

// The best option at or below the saved maximum, from a best-first list.
static YTKACEStreamOption *YTKACEPreferredVideo(NSArray<YTKACEStreamOption *> *bestFirst) {
    const NSInteger setting = YTKACEDefaultDownloadQuality();
    if (setting == 0) return nil;
    for (YTKACEStreamOption *option in bestFirst) {
        if (setting < 0 || YTKACEOptionHeight(option) <= setting) return option;
    }
    return nil;
}

static YTKACEStreamOption *YTKACEPreferredAudio(NSArray<YTKACEStreamOption *> *options, BOOL always) {
    if (!always && !YTKACEDefaultDownloadAudio()) return nil;
    for (YTKACEStreamOption *option in options) {
        if (option.isDefaultAudio) return option;
    }
    // In one language they only differ in quality, and the best comes first.
    for (YTKACEStreamOption *option in options) {
        if (![option.languageLabel isEqualToString:options.firstObject.languageLabel]) return nil;
    }
    return options.firstObject;
}

- (void)presentDirectVideoMenuForCategory:(NSString *)category {
    NSArray<NSString *> *codecOrder = @[@"H.264", @"VP9", @"AV1"];
    NSMutableArray<YTKACEStreamOption *> *videos = [NSMutableArray array];
    BOOL vp9 = VTIsHardwareDecodeSupported('vp09');
    BOOL av1 = VTIsHardwareDecodeSupported('av01');
    for (YTKACEStreamOption *option in self.directOptions) {
        if (option.audioOnly || option.height <= 0) continue;
        NSString *codec = [YTKACEDirectDownloader codecNameForOption:option];
        if ([codec isEqualToString:@"VP9"] && !vp9) continue;
        if ([codec isEqualToString:@"AV1"] && !av1) continue;
        [videos addObject:option];
    }
    if (YTKACECompatibleDownloads()) {
        NSMutableArray<YTKACEStreamOption *> *h264 = [NSMutableArray array];
        for (YTKACEStreamOption *option in videos) {
            if ([[YTKACEDirectDownloader codecNameForOption:option] isEqualToString:@"H.264"]) {
                [h264 addObject:option];
            }
        }
        if (h264.count != 0) videos = h264;
    }
    [videos sortUsingComparator:^NSComparisonResult(YTKACEStreamOption *left,
                                                    YTKACEStreamOption *right) {
        if (left.height != right.height) {
            return left.height > right.height ? NSOrderedAscending : NSOrderedDescending;
        }
        BOOL leftHigh = [left.qualityLabel hasSuffix:@"60"];
        BOOL rightHigh = [right.qualityLabel hasSuffix:@"60"];
        if (leftHigh != rightHigh) return leftHigh ? NSOrderedAscending : NSOrderedDescending;
        NSUInteger leftCodec = [codecOrder indexOfObject:[YTKACEDirectDownloader codecNameForOption:left]];
        NSUInteger rightCodec = [codecOrder indexOfObject:[YTKACEDirectDownloader codecNameForOption:right]];
        return leftCodec < rightCodec ? NSOrderedAscending :
            (leftCodec > rightCodec ? NSOrderedDescending : NSOrderedSame);
    }];
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    YTKACEStreamOption *preferred = YTKACEPreferredVideo(videos);
    if (preferred != nil) {
        YTKACEDownloadLog(@"resolver", @"default quality %@", preferred.qualityLabel ?: @"-");
        [self showAudioLanguagesForVideo:preferred audioOnly:NO category:category];
        return;
    }
    NSMutableArray *actions = [NSMutableArray array];
    for (YTKACEStreamOption *option in videos) {
        NSString *title = [NSString stringWithFormat:@"%@ · %@ · %@",
            option.qualityLabel.length != 0 ? option.qualityLabel
                : [NSString stringWithFormat:@"%ldp", (long)option.height],
            [YTKACEDirectDownloader codecNameForOption:option], [self sizeTextForOption:option]];
        [actions addObject:[self sheetAction:title icon:@"play" secondary:nil handler:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                    [weakSelf showAudioLanguagesForVideo:option audioOnly:NO category:category];
                });
        }]];
    }
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Video Quality")
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:self.downloadSourceView actions:actions];
}

- (void)presentDirectAudioMenuForVideo:(YTKACEStreamOption *)videoOption
                             audioOnly:(BOOL)audioOnly
                              category:(NSString *)category {
    NSMutableArray<YTKACEStreamOption *> *audios = [NSMutableArray array];
    for (YTKACEStreamOption *option in self.directOptions) {
        if (option.audioOnly) [audios addObject:option];
    }
    // Pitch, the effects and a backing track need AAC as Compatible MP4 does:
    // Opus can't be decoded for them.
    if (YTKACECompatibleDownloads() || YTKACEDownloadEffectActive(self.pendingAudioEffect) ||
        self.pendingStem != nil) {
        NSMutableArray<YTKACEStreamOption *> *aac = [NSMutableArray array];
        for (YTKACEStreamOption *option in audios) {
            if ([option.mimeType hasPrefix:@"audio/mp4"]) [aac addObject:option];
        }
        if (aac.count != 0) audios = aac;
    }
    [audios sortUsingComparator:^NSComparisonResult(YTKACEStreamOption *left,
                                                    YTKACEStreamOption *right) {
        if (left.isDefaultAudio != right.isDefaultAudio) {
            return left.isDefaultAudio ? NSOrderedAscending : NSOrderedDescending;
        }
        NSComparisonResult language = [left.languageLabel compare:right.languageLabel];
        if (language != NSOrderedSame) return language;
        if (left.isStableVolume != right.isStableVolume) {
            return left.isStableVolume ? NSOrderedDescending : NSOrderedAscending;
        }
        return left.bitrate > right.bitrate ? NSOrderedAscending : NSOrderedDescending;
    }];
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    // The language makes little difference once the voice is gone.
    YTKACEStreamOption *preferredAudio = YTKACEPreferredAudio(audios, self.pendingStem != nil);
    if (preferredAudio != nil) {
        [self beginSABRDownloadVideo:videoOption audio:preferredAudio audioOnly:audioOnly category:category];
        return;
    }
    NSMutableArray *actions = [NSMutableArray array];
    for (YTKACEStreamOption *option in audios) {
        NSString *stable = option.isStableVolume
            ? [@" · " stringByAppendingString:YTKACELocalized(@"Stable volume")] : @"";
        NSString *title = [NSString stringWithFormat:@"%@ · %@ %ld kbps%@ · %@",
            option.languageLabel, [YTKACEDirectDownloader codecNameForOption:option],
            (long)(option.bitrate / 1000), stable, [self sizeTextForOption:option]];
        [actions addObject:[self sheetAction:title icon:@"music.note" secondary:nil handler:^{
            [weakSelf beginSABRDownloadVideo:videoOption audio:option
                                   audioOnly:audioOnly category:category];
        }]];
    }
    NSMutableSet<NSString *> *directLanguages = [NSMutableSet set];
    for (YTKACEStreamOption *option in audios) {
        [directLanguages addObject:option.languageLabel.lowercaseString ?: @""];
    }
    for (YTKACEStreamOption *option in
         [YTKACEStreamResolver audioOptionsFromPlayerResponse:self.playerResponse]) {
        NSString *language = option.languageLabel.lowercaseString ?: @"";
        BOOL covered = NO;
        for (NSString *direct in directLanguages) {
            if ([direct isEqualToString:language] ||
                (direct.length != 0 && language.length != 0 &&
                 ([direct hasPrefix:language] || [language hasPrefix:direct]))) {
                covered = YES;
                break;
            }
        }
        if (covered) continue;
        NSString *title = [NSString stringWithFormat:@"%@ · %@ · %@",
            option.languageLabel, YTKACELocalized(@"via SABR"), [self sizeTextForOption:option]];
        [actions addObject:[self sheetAction:title icon:@"music.note" secondary:nil handler:^{
            weakSelf.forceSABRNext = YES;
            [weakSelf beginSABRDownloadVideo:videoOption audio:option
                                   audioOnly:audioOnly category:category];
        }]];
    }
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Audio Language")
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:self.downloadSourceView actions:actions];
}

- (void)startVideoDownloadForCategory:(NSString *)category {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    if ([self loadDirectOptionsThen:^{ [weakSelf startVideoDownloadForCategory:category]; }]) {
        return;
    }
    if (self.directOptions.count != 0) {
        [self presentDirectVideoMenuForCategory:category];
        return;
    }
    NSArray<YTKACEStreamOption *> *options =
        [YTKACEStreamResolver videoOptionsFromPlayerResponse:self.playerResponse];
    YTKACEDownloadLog(@"resolver", @"video menu count=%lu category=%@",
        (unsigned long)options.count, category);
    if (options.count == 0) {
        [self showAlertWithTitle:YTKACELocalized(@"Download unavailable")
                         message:YTKACELocalized(@"No compatible video formats were found.")];
        return;
    }
    NSArray<YTKACEStreamOption *> *bestFirst = [options sortedArrayWithOptions:NSSortStable
        usingComparator:^NSComparisonResult(YTKACEStreamOption *left, YTKACEStreamOption *right) {
        const NSInteger a = YTKACEOptionHeight(left), b = YTKACEOptionHeight(right);
        return a == b ? NSOrderedSame : (a > b ? NSOrderedAscending : NSOrderedDescending);
    }];
    YTKACEStreamOption *preferred = YTKACEPreferredVideo(bestFirst);
    if (preferred != nil) {
        [self showAudioLanguagesForVideo:preferred audioOnly:NO category:category];
        return;
    }
    NSMutableArray *actions = [NSMutableArray array];
    for (YTKACEStreamOption *option in options) {
        NSString *size = option.contentLength > 0
            ? [NSByteCountFormatter stringFromByteCount:option.contentLength
                countStyle:NSByteCountFormatterCountStyleFile] : YTKACELocalized(@"Unknown size");
        NSString *title = [NSString stringWithFormat:@"%@ (mp4) · %@",
            option.qualityLabel.length != 0 ? option.qualityLabel : YTKACELocalized(@"Video"), size];
        [actions addObject:[self sheetAction:title icon:@"play"
            secondary:nil handler:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [weakSelf showAudioLanguagesForVideo:option audioOnly:NO
                            category:category];
                    });
            }]];
    }
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Video Quality")
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:self.downloadSourceView actions:actions];
}

- (void)startAudioDownload {
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    if ([self loadDirectOptionsThen:^{ [weakSelf startAudioDownload]; }]) return;
    [self showAudioLanguagesForVideo:nil audioOnly:YES category:@"Audio"];
}

- (void)showAudioLanguagesForVideo:(YTKACEStreamOption *)videoOption
                         audioOnly:(BOOL)audioOnly
                          category:(NSString *)category {
    if (self.directOptions.count != 0) {
        [self presentDirectAudioMenuForVideo:videoOption audioOnly:audioOnly category:category];
        return;
    }
    NSArray<YTKACEStreamOption *> *options =
        [YTKACEStreamResolver audioOptionsFromPlayerResponse:self.playerResponse];
    if (options.count == 0) {
        [self showAlertWithTitle:YTKACELocalized(@"Download unavailable")
                         message:YTKACELocalized(@"No compatible audio formats were found.")];
        return;
    }
    YTKACEStreamOption *preferredAudio = YTKACEPreferredAudio(options, self.pendingStem != nil);
    if (preferredAudio != nil) {
        [self beginSABRDownloadVideo:videoOption audio:preferredAudio audioOnly:audioOnly category:category];
        return;
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    NSMutableArray *actions = [NSMutableArray array];
    for (YTKACEStreamOption *option in options) {
        NSString *size = option.contentLength > 0
            ? [NSByteCountFormatter stringFromByteCount:option.contentLength
                countStyle:NSByteCountFormatterCountStyleFile] : YTKACELocalized(@"Unknown size");
        NSString *defaultText = option.isDefaultAudio ? YTKACELocalized(@" (Default)") : @"";
        NSString *title = [NSString stringWithFormat:@"%@%@ · %@",
            option.languageLabel, defaultText, size];
        [actions addObject:[self sheetAction:title icon:@"music.note"
            secondary:nil handler:^{
                [weakSelf beginSABRDownloadVideo:videoOption
                    audio:option audioOnly:audioOnly category:category];
            }]];
    }
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Audio Language")
        subtitle:[YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]
        sourceView:self.downloadSourceView actions:actions];
}

// NO when the formats are unavailable and nothing was started. A download
// turned down for storage still counts as handled: its result says so.
- (BOOL)beginSABRDownloadVideo:(YTKACEStreamOption *)videoOption
                         audio:(YTKACEStreamOption *)audioOption
                     audioOnly:(BOOL)audioOnly
                      category:(NSString *)category {
    YTKACEDownloadResultHandler result = self.pendingResult;
    self.pendingResult = nil;
    if (videoOption == nil) {
        videoOption = [YTKACEStreamResolver
            videoOptionsFromPlayerResponse:self.playerResponse].firstObject;
    }
    if (videoOption == nil || audioOption == nil) {
        [self showAlertWithTitle:YTKACELocalized(@"Download unavailable")
                         message:YTKACELocalized(@"The selected formats are unavailable.")];
        return NO;
    }
    id response = self.playerResponse;
    YTKACEDownloadJob *job = [YTKACEDownloadJob new];
    job.identifier = NSUUID.UUID.UUIDString;
    job.title = [self safeFilename:
        [YTKACEStreamResolver titleFromPlayerResponse:response]];
    job.author = [YTKACEStreamResolver authorFromPlayerResponse:response];
    job.videoID = [YTKACEStreamResolver videoIDFromPlayerResponse:response] ?: @"";
    job.thumbnailURL = [YTKACEStreamResolver thumbnailURLFromPlayerResponse:response];
    job.category = audioOnly ? @"Audio" : category;
    job.playerResponse = response;
    job.videoOption = videoOption;
    job.audioOption = audioOption;
    job.audioOnly = audioOnly;
    job.savesToPhotos = self.pendingSavesToPhotos;
    job.sharesFile = self.pendingSharesFile;
    job.folder = self.pendingFolder;
    job.folderIndex = self.pendingFolderIndex;
    job.orderBase = self.pendingOrderBase;
    job.resultHandler = result;
    job.queued = self.pendingQueued;
    // Pitch from the menu is taken once, as the range is, and before it: a
    // range with Pitch isn't posted.
    job.audioEffect = YTKACENormalizedDownloadEffect(self.pendingAudioEffect);
    self.pendingAudioEffect = nil;
    job.stemKind = audioOnly ? self.pendingStem : nil;
    self.pendingStem = nil;
    // Taken now: choosing captions may wait for a tap, and the range must not
    // be lost in between.
    [self applyPendingClipToJob:job];
    if (job.stemKind != nil) {
        job.title = [job.title stringByAppendingString:
            YTKACEStemKindSuffix((YTKACEStemKind)job.stemKind.integerValue)];
    }
    if (job.audioEffect != nil) {
        // Named for the change once, here: a retry keeps the title as it is.
        job.title = [job.title stringByAppendingString:
            YTKACEDownloadEffectSuffix(job.audioEffect)];
        YTKACEDownloadLog(job.identifier,
            @"effect semitones=%.1f speed=%.3f equalizer=%ld reverb=%ld",
            YTKACEDownloadEffectSemitones(job.audioEffect),
            YTKACEDownloadEffectSpeed(job.audioEffect),
            (long)YTKACEDownloadEffectEqualizer(job.audioEffect),
            (long)YTKACEDownloadEffectReverb(job.audioEffect));
    }
    job.useDirect = YTKACEDirectDownloadsEnabled() && !self.forceSABRNext;
    // An audio language picked "via SABR" isn't one Direct has, so Direct
    // isn't tried if SABR gives up on it.
    job.triedDirect = self.forceSABRNext;
    self.forceSABRNext = NO;
    if (!job.useDirect && self.directOptions.count != 0 &&
        ![self prepareSABRFallbackForJob:job]) {
        [self showAlertWithTitle:YTKACELocalized(@"Download unavailable")
                         message:YTKACELocalized(@"The selected formats are unavailable.")];
        return NO;
    }
    if (![self hasStorageForJob:job]) {
        [self reportOutcome:YTKACEDownloadOutcomeNoStorage forJob:job];
        return YES;
    }
    YTKACEDownloadLog(job.identifier, @"destination photos=%d share=%d",
        job.savesToPhotos, job.sharesFile);
    [self chooseCaptionsForJob:job then:^{
        [self launchJob:job];
    }];
    return YES;
}

// A download needs room for its streams and then for the merged copy made
// from them: about twice what it fetches. When the sizes are known and that
// much isn't free, it isn't started.
- (BOOL)hasStorageForJob:(YTKACEDownloadJob *)job {
    int64_t audioBytes = (int64_t)job.audioOption.contentLength;
    int64_t videoBytes = job.audioOnly ? 0 : (int64_t)job.videoOption.contentLength;
    if (audioBytes <= 0 || (!job.audioOnly && videoBytes <= 0)) return YES;
    double share = 1.0;
    if (YTKACEJobIsClip(job)) {
        // A range fetches about its share of the video.
        const double duration = [YTKACEStreamResolver durationFromPlayerResponse:job.playerResponse];
        if (!isfinite(duration) || duration <= 0.0) return YES;
        share = MIN(1.0, (job.clipEnd - job.clipStart) / duration);
    }
    double estimate = (double)(audioBytes + videoBytes) * share * 2.2;
    if (job.audioEffect != nil) {
        // Pitch adds the cut audio and the new one, which is written at about
        // twice YouTube's bitrate, and is longer when slowed down.
        estimate += (double)audioBytes * share *
            (1.0 + 2.0 / MIN(YTKACEDownloadEffectSpeed(job.audioEffect), 1.0));
    }
    // The sound once more to work from, and the part that's kept of it.
    if (job.stemKind != nil) estimate += (double)audioBytes * share * 3.0;
    const int64_t needed = (int64_t)estimate;
    NSURL *downloads = [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:downloads
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSNumber *available = nil;
    if (![downloads getResourceValue:&available
                              forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                               error:nil] || available == nil) {
        return YES;
    }
    const int64_t freeBytes = available.longLongValue;
    if (freeBytes >= needed) return YES;
    YTKACEDownloadLog(job.identifier, @"not enough storage needed=%lld free=%lld",
        needed, freeBytes);
    NSString *shortfall = [NSByteCountFormatter stringFromByteCount:needed - freeBytes
        countStyle:NSByteCountFormatterCountStyleFile];
    [self showAlertWithTitle:[NSString stringWithFormat:
            YTKACELocalized(@"Not enough storage. About %@ more is needed."), shortfall]
        message:job.audioOnly ? YTKACELocalized(@"Free up some space, then try again.")
            : YTKACELocalized(@"Free up some space or pick a lower quality.")];
    return NO;
}

- (void)showClipRangeFromView:(UIView *)anchor {
    id response = self.playerResponse;
    NSString *videoID = [YTKACEStreamResolver videoIDFromPlayerResponse:response] ?: @"";
    // The player above the sheet can only preview the video it's playing.
    BOOL live = videoID.length != 0 && [YTKACESponsorActiveVideoID() isEqualToString:videoID];
    double duration = live ? YTKACESponsorActiveDuration() : 0.0;
    if (!isfinite(duration) || duration <= 0.0) {
        duration = [YTKACEStreamResolver durationFromPlayerResponse:response];
    }
    // A minute from here, the last minute at the end of the video, and all of a
    // Short.
    NSString *category = self.videoCategory;
    double now = live && !self.pendingShorts ? YTKACESponsorActiveTime() : 0.0;
    if (!isfinite(now) || now < 0.0) now = 0.0;
    double end = now + (self.pendingShorts ? MAX(duration, 60.0) : 60.0);
    if (isfinite(duration) && duration > 0.0) {
        end = MIN(end, duration);
        if (end - now < 5.0) now = MAX(end - 60.0, 0.0);
    }
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    YTKACEClipRangeController *picker = [[YTKACEClipRangeController alloc]
        initWithTitle:[YTKACEStreamResolver titleFromPlayerResponse:response]
             duration:duration start:now end:end
              handler:^(NSTimeInterval from, NSTimeInterval to, BOOL audioOnly, NSDictionary *post) {
        YTKACEDownloadCoordinator *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        strongSelf.playerResponse = response;
        NSMutableDictionary *clip =
            [@{@"videoID": videoID, @"start": @(from), @"end": @(to)} mutableCopy];
        if (post != nil) {
            clip[@"post"] = post;
            // Only the video's own sound is posted, which the sheet says.
            strongSelf.pendingAudioEffect = nil;
        }
        strongSelf.pendingClip = clip;
        YTKACEDownloadLog(@"clip", @"range %.1f-%.1f audio=%d post=%d privacy=%@", from, to, audioOnly,
                          post != nil, post[@"privacy"] ?: @"-");
        if (audioOnly) {
            [strongSelf resolveAudioDestinationFromView:anchor then:^{
                [weakSelf startAudioDownload];
            }];
        } else {
            [strongSelf resolveSaveDestinationFromView:anchor then:^{
                [weakSelf startVideoDownloadForCategory:category];
            }];
        }
    }];
    picker.postInfo = @{
        @"title": [YTKACEStreamResolver titleFromPlayerResponse:response] ?: @"",
        @"author": [YTKACEStreamResolver authorFromPlayerResponse:response] ?: @"",
        @"videoID": videoID
    };
    picker.postDropsEffects = YTKACEDownloadEffectActive(self.pendingAudioEffect);
    if (live) {
        picker.stillGoing = YTKACEQueueVideoIsLive(videoID, YTKACESponsorActiveController());
        picker.chapters = YTKACEVideoChapters(duration);
        // The player can get another video while the sheet is open.
        BOOL (^here)(void) = ^BOOL {
            return [YTKACESponsorActiveVideoID() isEqualToString:videoID];
        };
        picker.currentTime = ^NSTimeInterval {
            return here() ? YTKACESponsorActiveTime() : NAN;
        };
        picker.seek = ^(NSTimeInterval time) {
            if (here()) YTKACESponsorSeekActive(time);
        };
        picker.playback = ^(BOOL play) {
            if (!here()) return;
            id controller = YTKACESponsorActiveController();
            SEL selector = NSSelectorFromString(play ? @"play" : @"pause");
            if ([controller respondsToSelector:selector]) {
                ((void (*)(id, SEL))objc_msgSend)(controller, selector);
            }
        };
        YTKACEClipPlayerFit *fit = [YTKACEClipPlayerFit new];
        picker.fitPlayer = ^(CGFloat top) {
            if (top <= 0.0) [fit restore];
            else if (here()) [fit fitAbove:top];
        };
    }
    [picker presentFromViewController:[self topViewController]];
}

// The range chosen in the sheet goes to the download it started. A menu opened
// since has dropped it.
- (void)applyPendingClipToJob:(YTKACEDownloadJob *)job {
    NSDictionary *clip = self.pendingClip;
    if (clip == nil || YTKACEJobIsClip(job)) return;
    self.pendingClip = nil;
    if (![clip[@"videoID"] isEqual:job.videoID ?: @""]) return;
    job.clipStart = [clip[@"start"] doubleValue];
    job.clipEnd = [clip[@"end"] doubleValue];
    // A clip with Pitch isn't posted: its sound is no longer the video's.
    NSDictionary *post = clip[@"post"];
    job.uploadsClip = post != nil && !job.audioOnly && job.audioEffect == nil;
    job.clipPost = post;
    // Not the file's name, which has had some characters replaced.
    NSString *sourceTitle = [YTKACEStreamResolver titleFromPlayerResponse:job.playerResponse];
    job.clipSourceTitle = sourceTitle.length != 0 ? sourceTitle : job.title;
    NSString *range = [NSString stringWithFormat:@"%@〜%@", YTKACEClipTimeText(job.clipStart),
                       YTKACEClipTimeText(job.clipEnd)];
    job.title = [NSString stringWithFormat:@"%@ [%@]", job.title ?: @"",
                 [range stringByReplacingOccurrencesOfString:@":" withString:@"："]];
    YTKACEDownloadLog(job.identifier, @"clip %.1f-%.1f upload=%d", job.clipStart, job.clipEnd, job.uploadsClip);
}

- (NSDictionary *)clipInfoForJob:(YTKACEDownloadJob *)job {
    NSMutableDictionary *info = [@{
        @"title": job.clipSourceTitle ?: job.title ?: @"",
        @"author": job.author ?: @"",
        @"videoID": job.videoID ?: @"",
        @"start": @(job.clipStart),
        @"end": @(job.clipEnd)
    } mutableCopy];
    if (job.thumbnailURL != nil) info[@"thumbnailURL"] = job.thumbnailURL;
    if (job.clipPost != nil) [info addEntriesFromDictionary:job.clipPost];
    return info;
}

- (void)launchJob:(YTKACEDownloadJob *)job {
    {
        [self rememberRetryableJob:job];
        self.activeJobs[job.identifier] = job;
        // Playlist batches keep their own place; single downloads are
        // remembered here in case YouTube is closed mid-download.
        if (job.folder.length == 0 && !job.sharesFile && job.videoID.length != 0) {
            NSMutableDictionary *entry = [@{
                @"videoID": job.videoID, @"title": job.title ?: @"",
                @"audioOnly": @(job.audioOnly), @"height": @(YTKACEOptionHeight(job.videoOption)),
                @"photos": @(job.savesToPhotos), @"category": job.category ?: @"",
                @"qualityLabel": job.audioOnly ? @"" : job.videoOption.qualityLabel ?: @""
            } mutableCopy];
            if (YTKACEJobIsClip(job)) {
                entry[@"clipStart"] = @(job.clipStart);
                entry[@"clipEnd"] = @(job.clipEnd);
                if (job.uploadsClip) entry[@"post"] = job.clipPost ?: @{};
            }
            if (job.audioEffect != nil) entry[@"audioEffect"] = job.audioEffect;
            if (job.stemKind != nil) entry[@"stem"] = job.stemKind;
            YTKACERememberPendingDownload(job.identifier, entry);
        }
        [YTKACEDownloadProgressView.sharedView beginJob:job.identifier
            title:job.title thumbnailURL:job.thumbnailURL];
        YTKACEDownloadLog(job.identifier,
            @"queued title=%@ author=%@ category=%@ audioOnly=%d active=%lu",
            job.title, job.author, job.category, job.audioOnly,
            (unsigned long)self.activeJobs.count);
        [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
            stage:YTKACELocalized(@"Preparing download") progress:0.0 downloadedBytes:0 totalBytes:0];
        if (job.useDirect) {
            [self startDirectJob:job];
        } else {
            [self startSABRJob:job];
        }
    }
}

// Kept so a failed download's card can start it again. Saved and cancelled
// ones leave when they end; past the limit, the oldest that isn't running
// goes first.
- (void)rememberRetryableJob:(YTKACEDownloadJob *)job {
    if (self.retryableJobs == nil) self.retryableJobs = [NSMutableDictionary dictionary];
    self.launchCount += 1;
    job.launchOrder = self.launchCount;
    while (self.retryableJobs.count >= 24) {
        YTKACEDownloadJob *oldest = nil;
        BOOL oldestRunning = NO;
        for (YTKACEDownloadJob *candidate in self.retryableJobs.allValues) {
            const BOOL running = self.activeJobs[candidate.identifier] != nil;
            if (oldest == nil || (oldestRunning && !running) ||
                (running == oldestRunning && candidate.launchOrder < oldest.launchOrder)) {
                oldest = candidate;
                oldestRunning = running;
            }
        }
        if (oldest == nil) break;
        [self.retryableJobs removeObjectForKey:oldest.identifier];
    }
    self.retryableJobs[job.identifier] = job;
}

- (void)retryJobWithIdentifier:(NSString *)identifier {
    // A failed post goes up again; it isn't a download.
    if (YTKACERetryClipUpload(identifier)) return;
    // Nor is a failed separation: it starts over on the same file.
    YTKACEStemJob *stem = self.failedStems[identifier];
    if (stem != nil) {
        [self.failedStems removeObjectForKey:identifier];
        [self separateStemForURL:stem.input kind:stem.kind];
        return;
    }
    YTKACEDownloadJob *old = self.retryableJobs[identifier];
    if (old == nil) {
        YTKACEShowNotice(YTKACELocalized(@"Download unavailable"));
        return;
    }
    YTKACEDownloadJob *job = [YTKACEDownloadJob new];
    job.identifier = NSUUID.UUID.UUIDString;
    job.title = old.title;
    job.author = old.author;
    job.videoID = old.videoID;
    job.thumbnailURL = old.thumbnailURL;
    job.category = old.category;
    job.playerResponse = old.playerResponse;
    job.videoOption = old.videoOption;
    job.audioOption = old.audioOption;
    job.audioOnly = old.audioOnly;
    job.savesToPhotos = old.savesToPhotos;
    job.sharesFile = old.sharesFile;
    job.useDirect = old.useDirect;
    job.captionURL = old.captionURL;
    job.captionLanguage = old.captionLanguage;
    job.folder = old.folder;
    job.folderIndex = old.folderIndex;
    job.orderBase = old.orderBase;
    job.clipStart = old.clipStart;
    job.clipEnd = old.clipEnd;
    job.uploadsClip = old.uploadsClip;
    job.clipSourceTitle = old.clipSourceTitle;
    job.clipPost = old.clipPost;
    job.audioEffect = old.audioEffect;
    job.stemKind = old.stemKind;
    YTKACEDownloadLog(job.identifier, @"retry of %@", identifier);
    if (![self hasStorageForJob:job]) {
        // The tap took the card away; it comes back so the download can be
        // retried once there's room. The job stays in retryableJobs.
        [YTKACEDownloadProgressView.sharedView beginJob:identifier
            title:old.title ?: @"" thumbnailURL:old.thumbnailURL];
        [YTKACEDownloadProgressView.sharedView finishJob:identifier success:NO
            message:[self failureMessageForError:[NSError errorWithDomain:NSPOSIXErrorDomain
                code:ENOSPC userInfo:nil] job:old]];
        return;
    }
    [self.retryableJobs removeObjectForKey:identifier];
    [self launchJob:job];
}

// How much two language codes have in common from the front: "zh-Hant-TW" and
// "zh-Hant" two parts, "ja-JP" and "ja" one.
static NSUInteger YTKACESharedLanguageParts(NSString *left, NSString *right) {
    NSArray<NSString *> *first = [left.lowercaseString componentsSeparatedByString:@"-"];
    NSArray<NSString *> *second = [right.lowercaseString componentsSeparatedByString:@"-"];
    NSUInteger shared = 0;
    while (shared < first.count && shared < second.count &&
           [first[shared] isEqualToString:second[shared]]) shared += 1;
    return shared;
}

// The captions for a download that nobody picks them for: in the Caption
// Language setting's language, else one of the phone's, else the first of the
// video's own, which the list has ahead of the translated ones.
static NSDictionary *YTKACEPreferredCaptionChoice(NSArray<NSDictionary *> *choices) {
    NSString *setting = [NSUserDefaults.standardUserDefaults
        stringForKey:@"YTKACE.Preference.Playback.CaptionLanguage"];
    NSMutableArray<NSString *> *wanted = [NSMutableArray array];
    if (setting.length != 0) [wanted addObject:setting];
    [wanted addObjectsFromArray:NSLocale.preferredLanguages];
    for (NSString *language in wanted) {
        NSDictionary *best = nil;
        NSUInteger most = 0;
        for (NSDictionary *choice in choices) {
            const NSUInteger shared = YTKACESharedLanguageParts(language, choice[@"language"]);
            if (shared <= most) continue;
            best = choice;
            most = shared;
        }
        if (best != nil) return best;
    }
    return choices.firstObject;
}

- (void)chooseCaptionsForJob:(YTKACEDownloadJob *)job
                        then:(dispatch_block_t)handler {
    if (job.audioOnly ||
        !YTKACEFeatureEnabled(@"YTKACE.Preference.Downloads.Subtitles")) {
        handler();
        return;
    }
    NSArray<NSDictionary *> *choices =
        YTKACECaptionChoicesForResponse(job.playerResponse);
    if (choices.count == 0) {
        YTKACEDownloadLog(@"subs", @"no caption tracks for %@", job.videoID);
        handler();
        return;
    }
    // Asking would hold up the queue, or have it put one list over another.
    NSDictionary *only = choices.count == 1 ? choices.firstObject
        : (job.queued ? YTKACEPreferredCaptionChoice(choices) : nil);
    if (only != nil) {
        job.captionURL = only[@"url"];
        job.captionLanguage = only[@"language"];
        handler();
        return;
    }
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    for (NSDictionary *choice in choices) {
        [actions addObject:@{
            @"title": choice[@"label"],
            @"handler": ^{
                job.captionURL = choice[@"url"];
                job.captionLanguage = choice[@"language"];
                handler();
            }
        }];
    }
    [actions addObject:@{
        @"title": YTKACELocalized(@"No Subtitles"),
        @"handler": ^{ handler(); }
    }];
    UIView *anchor = self.downloadSourceView ?: self.externalSourceView;
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Subtitles")
                             subtitle:YTKACELocalized(@"Choose a caption track")
                           sourceView:[self sheetAnchorForView:anchor]
                              actions:actions];
}

- (NSDictionary *)nativeSheetAction:(NSString *)title
                               icon:(NSString *)icon
                            handler:(dispatch_block_t)handler {
    return [self sheetAction:title icon:icon secondary:nil handler:handler];
}

- (void)presentPlaylistSheetWithTitle:(NSString *)title
                             subtitle:(NSString *)subtitle
                           sourceView:(UIView *)sourceView
                              actions:(NSArray<NSDictionary *> *)actions {
    [self presentNativeSheetWithTitle:title subtitle:subtitle
                           sourceView:sourceView actions:actions];
}

// A download that is having its voice taken out has all it needs: the next one
// doesn't wait for it, and it's no reason to keep YouTube running behind other
// apps, where that work stands still.
- (NSUInteger)activeJobCount {
    NSUInteger count = 0;
    for (NSString *identifier in self.activeJobs) {
        if ([self stemJobWithIdentifier:identifier] == nil) count += 1;
    }
    return count;
}

- (void)cancelJobs:(NSArray<NSString *> *)identifiers {
    YTKACEDownloadCancelHandler cancel = YTKACEDownloadProgressView.sharedView.cancelHandler;
    if (cancel == nil) return;
    for (NSString *identifier in identifiers) cancel(identifier);
}

- (NSArray<NSString *> *)jobsInFolder:(NSString *)folder category:(NSString *)category {
    NSString *name = folder.precomposedStringWithCanonicalMapping;
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (NSString *identifier in self.activeJobs) {
        YTKACEDownloadJob *job = self.activeJobs[identifier];
        if (!job.savesToPhotos && [job.category isEqualToString:category] &&
            [job.folder.precomposedStringWithCanonicalMapping isEqualToString:name]) {
            [identifiers addObject:identifier];
        }
    }
    return identifiers;
}

- (BOOL)isDownloadingIntoFolder:(NSString *)folder category:(NSString *)category {
    return [self jobsInFolder:folder category:category].count != 0;
}

- (void)cancelJobsInFolder:(NSString *)folder category:(NSString *)category {
    [self cancelJobs:[self jobsInFolder:folder category:category]];
}

- (void)dropFailedJobsInFolder:(NSString *)folder category:(NSString *)category
                      videoIDs:(NSSet<NSString *> *)videoIDs {
    NSString *name = folder.precomposedStringWithCanonicalMapping;
    for (YTKACEDownloadJob *job in self.retryableJobs.allValues) {
        if (self.activeJobs[job.identifier] != nil || job.savesToPhotos || job.sharesFile ||
            ![job.category isEqualToString:category] || ![videoIDs containsObject:job.videoID ?: @""] ||
            ![job.folder.precomposedStringWithCanonicalMapping isEqualToString:name]) continue;
        [self.retryableJobs removeObjectForKey:job.identifier];
        [YTKACEDownloadProgressView.sharedView cancelOrDismissJob:job.identifier];
    }
}

- (NSDate *)orderBaseOfJob:(NSString *)identifier {
    return self.activeJobs[identifier].orderBase;
}

- (BOOL)jobReportsBack:(NSString *)identifier {
    return self.activeJobs[identifier].resultHandler != nil;
}

- (void)cancelJobsWithOrderBase:(NSDate *)orderBase {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (NSString *identifier in self.activeJobs) {
        if ([self.activeJobs[identifier].orderBase isEqual:orderBase]) [identifiers addObject:identifier];
    }
    [self cancelJobs:identifiers];
}

- (void)cancelAllJobs {
    YTKACEDownloadCancelHandler cancel = YTKACEDownloadProgressView.sharedView.cancelHandler;
    if (cancel == nil) return;
    for (NSString *identifier in self.activeJobs.allKeys) cancel(identifier);
    for (YTKACEStemJob *job in [self.stemLine copy]) cancel(job.identifier);
}

- (void)resolvePlaylistDestinationFromView:(UIView *)sourceView
                                 audioOnly:(BOOL)audioOnly
                                      then:(void (^)(BOOL, BOOL))handler {
    NSString *key = audioOnly ? YTKACEAudioSaveLocationKey
                              : YTKACESaveLocationKey;
    const NSInteger mode =
        [NSUserDefaults.standardUserDefaults integerForKey:key];
    YTKACEDownloadLog(@"save", @"playlist destination mode=%ld audio=%d",
        (long)mode, audioOnly);
    if (mode != 2) {
        handler(mode == 1, mode == 3);
        return;
    }
    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:[self sheetAction:YTKACELocalized(@"YTKACE Library")
        icon:@"arrow.down.circle" secondary:nil
        handler:^{ handler(NO, NO); }]];
    [actions addObject:[self sheetAction:YTKACELocalized(@"Photos")
        icon:@"photo.on.rectangle" secondary:nil
        handler:^{ handler(YES, NO); }]];
    [actions addObject:[self sheetAction:YTKACELocalized(@"Share Sheet")
        icon:@"square.and.arrow.up" secondary:nil
        handler:^{ handler(NO, YES); }]];
    [self presentNativeSheetWithTitle:YTKACELocalized(@"Save to")
        subtitle:nil sourceView:sourceView actions:actions];
}

- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile {
    return [self enqueueDownloadForResponse:response quality:quality audioOnly:audioOnly
                              savesToPhotos:savesToPhotos sharesFile:sharesFile
                                     folder:nil folderIndex:0 orderBase:nil];
}

- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(NSDate *)orderBase {
    return [self enqueueDownloadForResponse:response quality:quality audioOnly:audioOnly
                              savesToPhotos:savesToPhotos sharesFile:sharesFile folder:folder
                                folderIndex:folderIndex orderBase:orderBase clipStart:0.0 clipEnd:0.0];
}

- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd {
    return [self enqueueDownloadForResponse:response quality:quality audioOnly:audioOnly
                              savesToPhotos:savesToPhotos sharesFile:sharesFile folder:folder
                                folderIndex:folderIndex orderBase:orderBase clipStart:clipStart
                                    clipEnd:clipEnd result:nil];
}

- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd
                            result:(YTKACEDownloadResultHandler)result {
    return [self enqueueDownloadForResponse:response quality:quality audioOnly:audioOnly
                              savesToPhotos:savesToPhotos sharesFile:sharesFile folder:folder
                                folderIndex:folderIndex orderBase:orderBase clipStart:clipStart
                                    clipEnd:clipEnd result:result audioEffect:nil stemKind:nil
                                   clipPost:nil category:nil qualityLabel:nil];
}

- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd
                            result:(YTKACEDownloadResultHandler)result
                       audioEffect:(NSDictionary *)audioEffect
                          stemKind:(NSNumber *)stemKind
                          clipPost:(NSDictionary *)clipPost
                          category:(NSString *)category
                      qualityLabel:(NSString *)qualityLabel {
    if (response == nil) return NO;
    YTKACEStreamOption *audio =
        [YTKACEStreamResolver audioOptionsFromPlayerResponse:response].firstObject;
    if (audio == nil) return NO;
    YTKACEStreamOption *video = nil;
    if (!audioOnly) {
        NSArray<YTKACEStreamOption *> *options =
            [YTKACEStreamResolver videoOptionsFromPlayerResponse:response];
        if (options.count == 0) return NO;
        for (YTKACEStreamOption *option in options) {
            if (qualityLabel.length == 0 || ![option.qualityLabel isEqualToString:qualityLabel]) continue;
            video = option;
            break;
        }
        if (video == nil && quality > 0) {
            for (YTKACEStreamOption *option in options) {
                if (YTKACEOptionHeight(option) <= quality) {
                    video = option;
                    break;
                }
            }
        }
        if (video == nil) video = options.firstObject;
    }
    id previousResponse = self.playerResponse;
    BOOL previousPhotos = self.pendingSavesToPhotos;
    BOOL previousShare = self.pendingSharesFile;
    self.playerResponse = response;
    self.pendingSavesToPhotos = savesToPhotos;
    self.pendingSharesFile = sharesFile;
    self.pendingFolder = folder.length != 0 ? [self safeFilename:folder] : nil;
    self.pendingFolderIndex = folderIndex;
    self.pendingOrderBase = orderBase;
    NSDictionary *previousClip = self.pendingClip;
    NSString *videoID = [YTKACEStreamResolver videoIDFromPlayerResponse:response] ?: @"";
    self.pendingClip = nil;
    if (clipEnd > clipStart) {
        NSMutableDictionary *clip =
            [@{@"videoID": videoID, @"start": @(clipStart), @"end": @(clipEnd)} mutableCopy];
        if (clipPost != nil) clip[@"post"] = clipPost;
        self.pendingClip = clip;
    }
    self.pendingResult = result;
    // Set for this download alone, so Pitch picked in an open menu doesn't
    // reach a queued video, and is still there afterwards.
    NSDictionary *previousEffect = self.pendingAudioEffect;
    NSNumber *previousStem = self.pendingStem;
    self.pendingAudioEffect = audioEffect;
    self.pendingStem = stemKind;
    self.pendingQueued = YES;
    const BOOL started = [self beginSABRDownloadVideo:video audio:audio audioOnly:audioOnly
                                             category:category.length != 0 ? category : @"Video"];
    self.pendingQueued = NO;
    self.pendingAudioEffect = previousEffect;
    self.pendingStem = previousStem;
    self.pendingResult = nil;
    self.pendingClip = previousClip;
    self.playerResponse = previousResponse;
    self.pendingSavesToPhotos = previousPhotos;
    self.pendingSharesFile = previousShare;
    self.pendingFolder = nil;
    self.pendingFolderIndex = 0;
    self.pendingOrderBase = nil;
    return started;
}

- (YTKACEStreamOption *)fallbackVideoForJob:(YTKACEDownloadJob *)job {
    if (job.fallbackCount >= 3) return nil;
    NSArray<YTKACEStreamOption *> *options =
        [YTKACEStreamResolver videoOptionsFromPlayerResponse:job.playerResponse];
    NSInteger currentIndex = NSNotFound;
    for (NSUInteger index = 0; index < options.count; index++) {
        YTKACEStreamOption *option = options[index];
        if (option.itag == job.videoOption.itag &&
            [option.xtags isEqualToString:job.videoOption.xtags]) {
            currentIndex = (NSInteger)index;
            break;
        }
    }
    if (currentIndex == NSNotFound) return nil;
    for (NSUInteger index = (NSUInteger)currentIndex + 1; index < options.count; index++) {
        YTKACEStreamOption *option = options[index];
        if (option.itag != job.videoOption.itag) return option;
    }
    return nil;
}

- (void)reportProgressForJob:(YTKACEDownloadJob *)job
               audioProgress:(double)audioProgress
               videoProgress:(double)videoProgress
                  audioBytes:(int64_t)audioBytes
                  videoBytes:(int64_t)videoBytes
                       phase:(NSInteger)mediaPhase {
    job.audioBytes = audioBytes;
    job.videoBytes = videoBytes;
    if (YTKACEJobIsClip(job)) {
        double fraction = job.audioOnly ? audioProgress : audioProgress * 0.15 + videoProgress * 0.85;
        fraction = MIN(MAX(fraction, 0.0), 1.0);
        int64_t received = audioBytes + (job.audioOnly ? 0 : videoBytes);
        int64_t expected = fraction > 0.02 ? (int64_t)((double)received / fraction) : 0;
        NSString *clipStage = job.audioOnly || mediaPhase == 1
            ? YTKACELocalized(@"Downloading audio") : YTKACELocalized(@"Downloading video");
        [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
            stage:clipStage progress:fraction * 0.95
            downloadedBytes:received totalBytes:MAX(expected, received)];
        return;
    }
    int64_t audioTotal = MAX((int64_t)job.audioOption.contentLength, 0);
    int64_t videoTotal = job.audioOnly ? 0 :
        MAX((int64_t)job.videoOption.contentLength, 0);
    int64_t downloaded = audioBytes + (job.audioOnly ? 0 : videoBytes);
    int64_t total = audioTotal + videoTotal;
    double transferProgress = 0.0;
    if (total > 0) {
        transferProgress = (double)downloaded / (double)total;
    } else if (job.audioOnly) {
        transferProgress = audioProgress;
    } else {
        transferProgress = audioProgress * 0.08 + videoProgress * 0.92;
    }
    transferProgress = MIN(MAX(transferProgress, 0.0), 1.0);
    NSString *stage = job.audioOnly || mediaPhase == 1
        ? YTKACELocalized(@"Downloading audio") : YTKACELocalized(@"Downloading video");
    [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
        stage:stage progress:transferProgress * 0.95
        downloadedBytes:downloaded totalBytes:total];
}

- (void)completeJob:(YTKACEDownloadJob *)job
           videoURL:(NSURL *)videoURL
           audioURL:(NSURL *)audioURL {
    if ([self stopJobIfCancelled:job leftovers:audioURL.URLByDeletingLastPathComponent]) return;
    if (job.stemKind != nil) {
        [self completeStemJob:job videoURL:videoURL audioURL:audioURL];
        return;
    }
    if (job.audioEffect != nil) {
        [self completeEffectJob:job videoURL:videoURL audioURL:audioURL];
        return;
    }
    if (job.audioOnly) {
        if (videoURL != nil) {
            [NSFileManager.defaultManager removeItemAtURL:videoURL error:nil];
        }
        [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
            stage:YTKACELocalized(@"Finalizing") progress:0.96
            downloadedBytes:job.audioBytes totalBytes:job.audioBytes];
        NSURL *output = [audioURL.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:@"final.m4a"];
        YTKACEDownloadLog(job.identifier, @"audio remux start");
        [YTKACEFFmpegMuxer remuxAudioURL:audioURL outputURL:output
            startTime:job.clipStart endTime:job.clipEnd
            completion:^(NSError *remuxError) {
                if ([self stopJobIfCancelled:job
                        leftovers:audioURL.URLByDeletingLastPathComponent]) return;
                if (remuxError != nil) {
                    YTKACEDownloadLog(job.identifier,
                        @"audio remux failed error=%@",
                        remuxError.localizedDescription);
                    [NSFileManager.defaultManager
                        removeItemAtURL:audioURL.URLByDeletingLastPathComponent
                        error:nil];
                    [self failJob:job title:YTKACELocalized(@"Download failed")
                            error:remuxError];
                    return;
                }
                [NSFileManager.defaultManager removeItemAtURL:audioURL error:nil];
                YTKACEDownloadLog(job.identifier, @"audio remux complete");
                [self saveCompletedURL:output job:job extension:@"m4a"];
            }];
        return;
    }
    [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
        stage:YTKACELocalized(@"Merging") progress:0.96
        downloadedBytes:job.audioBytes + job.videoBytes
        totalBytes:job.audioBytes + job.videoBytes];
    [self mergeVideoURL:videoURL audioURL:audioURL job:job];
}

// The card's cancel, seen between the steps after the download itself and while
// rendering. `leftovers` is the file or folder to clear away. A Direct job's
// card was closed by the cancel handler already; a SABR job's, whose finished
// task can't be cancelled, is closed here.
- (BOOL)stopJobIfCancelled:(YTKACEDownloadJob *)job leftovers:(NSURL *)leftovers {
    if (!job.cancelled && !job.cancelRequested) return NO;
    if (leftovers != nil) [NSFileManager.defaultManager removeItemAtURL:leftovers error:nil];
    YTKACEDownloadLog(job.identifier, @"stopped after cancel");
    if (job.cancelled) return YES;
    job.cancelled = YES;
    [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
        success:NO message:YTKACELocalized(@"Cancelled")];
    [self reportOutcome:YTKACEDownloadOutcomeCancelled forJob:job];
    [self.activeJobs removeObjectForKey:job.identifier];
    return YES;
}

// Pitch and effects: FFmpeg cuts the audio to the range as usual, into an AAC
// file that starts at zero; that is rendered with the pitch and the equalizer
// and reverb, then saved alone or put with the video, which is sped up or
// slowed to match. Every file stays in the download's scratch folder, which
// saving removes.
- (void)completeEffectJob:(YTKACEDownloadJob *)job
                 videoURL:(NSURL *)videoURL
                 audioURL:(NSURL *)audioURL {
    NSURL *scratch = job.audioOnly || videoURL == nil
        ? audioURL.URLByDeletingLastPathComponent : videoURL.URLByDeletingLastPathComponent;
    if (job.audioOnly && videoURL != nil) {
        [NSFileManager.defaultManager removeItemAtURL:videoURL error:nil];
    }
    if ([self stopJobIfCancelled:job leftovers:scratch]) return;
    if (YTKACEDownloadAudioIsOpus(job.audioOption, audioURL)) {
        YTKACEDownloadLog(job.identifier, @"effect needs aac, got %@",
            job.audioOption.mimeType ?: audioURL.pathExtension);
        [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
        [self failJob:job title:YTKACELocalized(@"Download failed")
                error:[NSError errorWithDomain:@"YTKACEAudioEffect" code:-1 userInfo:@{
                    NSLocalizedDescriptionKey: YTKACEDownloadEffectPitched(job.audioEffect)
                        ? YTKACELocalized(
                            @"Changing the pitch needs AAC audio. Pick an AAC (M4A) audio track, then try again.")
                        : YTKACELocalized(
                            @"Adding effects needs AAC audio. Pick an AAC (M4A) audio track, then try again.")
                }]];
        return;
    }
    const double speed = YTKACEDownloadEffectSpeed(job.audioEffect);
    // The speed moves the sound part of the way by itself.
    const double semitones = YTKACEDownloadEffectKeepsPitch(job.audioEffect)
        ? YTKACEPitchLeftAtSpeed(YTKACEDownloadEffectSemitones(job.audioEffect), speed)
        : YTKACEDownloadEffectSemitones(job.audioEffect);
    const YTKACEEffectSettings effects = YTKACEDownloadRenderEffects(job.audioEffect);
    const int64_t bytes = job.audioBytes + (job.audioOnly ? 0 : job.videoBytes);
    NSString *identifier = job.identifier;
    NSString *stage = YTKACEDownloadEffectPitched(job.audioEffect)
        ? YTKACELocalized(@"Changing Pitch") : YTKACELocalized(@"Adding Effects");
    [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:stage progress:0.96
        downloadedBytes:bytes totalBytes:bytes];
    NSURL *cut = [scratch URLByAppendingPathComponent:@"cut.m4a"];
    NSURL *effect = [scratch URLByAppendingPathComponent:@"effect.m4a"];
    YTKACEDownloadLog(identifier, @"effect cut start");
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    // A backing track was cut to the range before the voice was taken out.
    const BOOL precut = job.stemKind != nil;
    [YTKACEFFmpegMuxer remuxAudioURL:audioURL outputURL:cut
        startTime:(precut ? 0.0 : job.clipStart) endTime:(precut ? 0.0 : job.clipEnd)
        completion:^(NSError *cutError) {
        YTKACEDownloadCoordinator *strongSelf = weakSelf;
        if (strongSelf == nil || [strongSelf stopJobIfCancelled:job leftovers:scratch]) return;
        if (cutError != nil) {
            YTKACEDownloadLog(identifier, @"effect cut failed error=%@",
                cutError.localizedDescription);
            [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
            [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:cutError];
            return;
        }
        [NSFileManager.defaultManager removeItemAtURL:audioURL error:nil];
        [YTKACEAudioEffectRenderer renderAudioURL:cut outputURL:effect
            semitones:semitones speed:speed effects:effects
            progress:^(double fraction) {
                [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:stage
                    progress:0.96 + 0.03 * fraction downloadedBytes:bytes totalBytes:bytes];
            }
            cancelled:^BOOL {
                return job.cancelled || job.cancelRequested;
            }
            completion:^(NSError *renderError) {
                YTKACEDownloadCoordinator *renderSelf = weakSelf;
                if (renderSelf == nil ||
                    [renderSelf stopJobIfCancelled:job leftovers:scratch]) return;
                if (renderError != nil) {
                    YTKACEDownloadLog(identifier, @"effect render failed error=%@",
                        renderError.localizedDescription);
                    [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
                    NSString *message = YTKACEDownloadEffectFailureText(job.audioEffect);
                    NSString *detail = renderError.localizedDescription;
                    [renderSelf failJob:job title:YTKACELocalized(@"Download failed")
                        error:[NSError errorWithDomain:@"YTKACEAudioEffect"
                            code:renderError.code userInfo:@{
                                NSLocalizedDescriptionKey: detail.length != 0
                                    ? [NSString stringWithFormat:@"%@\n%@", message, detail]
                                    : message,
                                NSUnderlyingErrorKey: renderError
                            }]];
                    return;
                }
                [NSFileManager.defaultManager removeItemAtURL:cut error:nil];
                YTKACEDownloadLog(identifier, @"effect rendered");
                if (job.audioOnly) {
                    [renderSelf saveCompletedURL:effect job:job extension:@"m4a"];
                    return;
                }
                [YTKACEDownloadProgressView.sharedView updateJob:identifier
                    stage:YTKACELocalized(@"Merging") progress:0.99
                    downloadedBytes:bytes totalBytes:bytes];
                NSURL *merged = [scratch URLByAppendingPathComponent:@"merged.mp4"];
                [YTKACEFFmpegMuxer remuxVideoURL:videoURL audioURL:effect outputURL:merged
                    startTime:job.clipStart endTime:job.clipEnd audioPrecut:YES
                    videoSpeed:speed completion:^(NSError *mergeError) {
                    YTKACEDownloadCoordinator *mergeSelf = weakSelf;
                    if (mergeSelf == nil ||
                        [mergeSelf stopJobIfCancelled:job leftovers:scratch]) return;
                    if (mergeError != nil) {
                        YTKACEDownloadLog(identifier, @"effect merge failed error=%@",
                            mergeError.localizedDescription);
                        [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
                        [mergeSelf failJob:job title:YTKACEErrorIsOutOfSpace(mergeError)
                            ? YTKACELocalized(@"Download failed") : YTKACELocalized(@"Merge failed")
                                     error:mergeError];
                        return;
                    }
                    [NSFileManager.defaultManager removeItemAtURL:videoURL error:nil];
                    [NSFileManager.defaultManager removeItemAtURL:effect error:nil];
                    YTKACEDownloadLog(identifier, @"effect merge complete");
                    [mergeSelf saveCompletedURL:merged job:job extension:@"mp4"];
                }];
            }];
    }];
}

#pragma mark - Audio separation

- (YTKACEStemJob *)stemJobWithIdentifier:(NSString *)identifier {
    for (YTKACEStemJob *job in self.stemLine) {
        if ([job.identifier isEqualToString:identifier]) return job;
    }
    return nil;
}

- (BOOL)separateStemForURL:(NSURL *)url kind:(YTKACEStemKind)kind {
    if (url == nil) return NO;
    if (!YTKACEStemSeparationAvailable()) {
        [self showCompactNotice:YTKACELocalized(@"Separating audio needs iOS 17 or later.")];
        return NO;
    }
    YTKACEStemJob *job = [YTKACEStemJob new];
    // The Live Activity knows by the name that this isn't a download.
    job.identifier = [@"stem-" stringByAppendingString:NSUUID.UUID.UUIDString];
    job.input = url;
    job.kind = kind;
    job.folder = [NSFileManager.defaultManager.temporaryDirectory
        URLByAppendingPathComponent:[@"YTKACE-" stringByAppendingString:job.identifier]
                        isDirectory:YES];
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    job.finished = ^(YTKACEStemJob *done, NSURL *output, NSString *error) {
        [weakSelf keepStemJob:done output:output error:error];
    };
    // The card carries the part in its title: five of them can be asked for,
    // and the same song is often put through more than once.
    [YTKACEDownloadProgressView.sharedView beginJob:job.identifier
        title:[url.lastPathComponent.stringByDeletingPathExtension
                  stringByAppendingString:YTKACEStemKindSuffix(kind)]
        thumbnailURL:nil];
    [self lineUpStemJob:job];
    return YES;
}

- (void)lineUpStemJob:(YTKACEStemJob *)job {
    [self.stemLine addObject:job];
    // The downloads that are running are logged too: they share the memory
    // this needs, and a crash report here starts with that number.
    YTKACEDownloadLog(job.identifier, @"stem queued kind=%ld place=%lu downloads=%lu file=%@",
        (long)job.kind, (unsigned long)self.stemLine.count, (unsigned long)self.activeJobs.count,
        job.input.lastPathComponent);
    if (self.stemLine.count > 1) {
        [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
            stage:YTKACELocalized(@"Waiting for the other song") progress:0.0
            downloadedBytes:0 totalBytes:0];
    }
    [self startNextStem];
}

- (void)startNextStem {
    YTKACEStemJob *job = self.stemLine.firstObject;
    YTKACEStemKeepAwake(job != nil);
    if (job == nil || job.started) return;
    job.started = YES;
    NSString *identifier = job.identifier;
    NSError *folderError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:job.folder
            withIntermediateDirectories:YES attributes:nil error:&folderError]) {
        [self endStemJob:job output:nil error:folderError.localizedDescription ?:
            YTKACELocalized(@"Something went wrong partway. Try again.")];
        return;
    }
    // The first song also has the model fetched and made ready.
    NSString *stage = YTKACELocalized(@"Separating audio");
    NSString *preparing = YTKACELocalized(@"Getting ready (takes a moment)");
    [YTKACEDownloadProgressView.sharedView updateJob:identifier
        stage:YTKACEStemModelReady() ? stage : preparing
        progress:0.0 downloadedBytes:0 totalBytes:0];
    YTKACEDownloadLog(identifier, @"stem start");
    NSURL *output = [job.folder URLByAppendingPathComponent:@"stem.m4a"];
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    YTKACESeparateStem(job.input, output, job.kind, ^(int64_t bytes, int64_t total) {
        if (job.cancelled) return;
        YTKACEStemKeepAwake(YES);
        // The last tenth is for compiling it, which has nothing to count. The
        // card has no room for the total beside this stage.
        [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:preparing
            progress:0.9 * (double)bytes / (double)total downloadedBytes:bytes totalBytes:0];
    }, ^(double fraction) {
        if (job.cancelled) return;
        YTKACEStemKeepAwake(YES);
        [YTKACEDownloadProgressView.sharedView updateJob:identifier stage:stage
            progress:fraction downloadedBytes:0 totalBytes:0];
    }, ^BOOL {
        return job.cancelled;
    }, ^(BOOL saved, NSString *error) {
        const BOOL stopped = job.cancelled;
        [weakSelf endStemJob:job output:(saved && !stopped ? output : nil)
                       error:(saved || stopped ? nil
                              : error ?: YTKACELocalized(@"Something went wrong partway. Try again."))];
    });
}

- (void)endStemJob:(YTKACEStemJob *)job output:(NSURL *)output error:(NSString *)error {
    [self.stemLine removeObjectIdenticalTo:job];
    YTKACEDownloadLog(job.identifier, @"stem ended made=%d stopped=%d error=%@",
        output != nil, job.cancelled, error ?: @"none");
    void (^finished)(YTKACEStemJob *, NSURL *, NSString *) = job.finished;
    job.finished = nil;
    if (finished != nil) finished(job, output, error);
    [self startNextStem];
}

// The card is closed by now. A song under way keeps its place until the work
// has noticed: starting the next one while it still holds the model would put
// two of them in YouTube's memory at once.
- (void)cancelStemJob:(YTKACEStemJob *)job {
    job.cancelled = YES;
    if (!job.started) [self endStemJob:job output:nil error:nil];
}

// The new file is put next to the original only once it is whole, as a
// finished download is: a failure partway leaves nothing in the library.
- (void)keepStemJob:(YTKACEStemJob *)job output:(NSURL *)output error:(NSString *)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *identifier = job.identifier;
    NSURL *destination = nil;
    if (output != nil) {
        destination = YTKACEStemDestination(job.input, job.kind);
        NSError *moveError = nil;
        if (![manager moveItemAtURL:output toURL:destination error:&moveError]) {
            destination = nil;
            error = moveError.localizedDescription ?: YTKACELocalized(@"Save failed");
        }
    }
    [manager removeItemAtURL:job.folder error:nil];
    if (destination == nil) {
        if (error != nil) [self failStemJob:job message:error];
        return;
    }
    YTKACEDownloadLog(identifier, @"stem saved path=%@", destination.path);
    NSURL *input = job.input;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        YTKACECopyStemDetails(input, destination);
        dispatch_async(dispatch_get_main_queue(), ^{
            [YTKACEDownloadProgressView.sharedView finishJob:identifier success:YES
                message:YTKACELocalized(@"Saved in the YTKACE tab")];
            [NSNotificationCenter.defaultCenter
                postNotificationName:@"YTKACEDownloadLibraryChanged" object:nil];
        });
    });
}

- (void)failStemJob:(YTKACEStemJob *)job message:(NSString *)message {
    // Kept so the card's retry starts it again, as a failed download's is.
    self.failedStems[job.identifier] = job;
    [YTKACEDownloadProgressView.sharedView finishJob:job.identifier success:NO
        message:[message stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
    // It may have been minutes since the phone was looked at, so this one stays
    // until it's closed.
    NSString *title = YTKACELocalized(@"Separating audio failed");
    if (!YTKACEShowYouTubeDialog(title, message)) [self showAlertWithTitle:title message:message];
}

// Backing Track Only: the last step before the file is saved. The sound is cut
// to the range first, and gets its pitch and effects once it's been taken
// apart, which the model does best on the song as it was.
- (void)completeStemJob:(YTKACEDownloadJob *)job
               videoURL:(NSURL *)videoURL
               audioURL:(NSURL *)audioURL {
    NSURL *scratch = audioURL.URLByDeletingLastPathComponent;
    if (videoURL != nil) [NSFileManager.defaultManager removeItemAtURL:videoURL error:nil];
    if (YTKACEDownloadAudioIsOpus(job.audioOption, audioURL)) {
        YTKACEDownloadLog(job.identifier, @"stem needs aac, got %@",
            job.audioOption.mimeType ?: audioURL.pathExtension);
        [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
        [self failJob:job title:YTKACELocalized(@"Download failed")
                error:[NSError errorWithDomain:@"YTKACEStem" code:1 userInfo:@{
                    NSLocalizedDescriptionKey: YTKACELocalized(
                        @"Taking out the voice needs AAC audio. Pick an AAC (M4A) audio track, then try again.")
                }]];
        return;
    }
    [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
        stage:YTKACELocalized(@"Finalizing") progress:0.96
        downloadedBytes:job.audioBytes totalBytes:job.audioBytes];
    NSURL *whole = [scratch URLByAppendingPathComponent:@"whole.m4a"];
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    [YTKACEFFmpegMuxer remuxAudioURL:audioURL outputURL:whole
        startTime:job.clipStart endTime:job.clipEnd completion:^(NSError *cutError) {
        YTKACEDownloadCoordinator *strongSelf = weakSelf;
        if (strongSelf == nil || [strongSelf stopJobIfCancelled:job leftovers:scratch]) return;
        if (cutError != nil) {
            YTKACEDownloadLog(job.identifier, @"stem cut failed error=%@",
                cutError.localizedDescription);
            [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
            [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:cutError];
            return;
        }
        [NSFileManager.defaultManager removeItemAtURL:audioURL error:nil];
        YTKACEStemJob *stem = [YTKACEStemJob new];
        stem.identifier = job.identifier;
        stem.input = whole;
        stem.kind = (YTKACEStemKind)job.stemKind.integerValue;
        stem.folder = scratch;
        stem.finished = ^(__unused YTKACEStemJob *done, NSURL *output, NSString *error) {
            YTKACEDownloadCoordinator *stemSelf = weakSelf;
            if (stemSelf == nil || [stemSelf stopJobIfCancelled:job leftovers:scratch]) return;
            if (output == nil) {
                [NSFileManager.defaultManager removeItemAtURL:scratch error:nil];
                [stemSelf failJob:job title:YTKACELocalized(@"Separating audio failed")
                    error:[NSError errorWithDomain:@"YTKACEStem" code:2 userInfo:@{
                        NSLocalizedDescriptionKey:
                            error ?: YTKACELocalized(@"Something went wrong partway. Try again.")
                    }]];
                return;
            }
            [NSFileManager.defaultManager removeItemAtURL:whole error:nil];
            if (job.audioEffect != nil) {
                [stemSelf completeEffectJob:job videoURL:nil audioURL:output];
            } else {
                [stemSelf saveCompletedURL:output job:job extension:@"m4a"];
            }
        };
        [strongSelf lineUpStemJob:stem];
    }];
}

#pragma mark - Downloads

- (BOOL)prepareSABRFallbackForJob:(YTKACEDownloadJob *)job {
    NSArray<YTKACEStreamOption *> *audios =
        [YTKACEStreamResolver audioOptionsFromPlayerResponse:job.playerResponse];
    YTKACEStreamOption *audio = nil;
    for (YTKACEStreamOption *option in audios) {
        if ([option.languageLabel isEqualToString:job.audioOption.languageLabel]) {
            audio = option;
            break;
        }
    }
    audio = audio ?: audios.firstObject;
    if (audio == nil) return NO;
    YTKACEStreamOption *video = nil;
    if (!job.audioOnly) {
        NSArray<YTKACEStreamOption *> *videos =
            [YTKACEStreamResolver videoOptionsFromPlayerResponse:job.playerResponse];
        for (YTKACEStreamOption *option in videos) {
            if (option.height <= job.videoOption.height) {
                video = option;
                break;
            }
        }
        video = video ?: videos.lastObject;
        if (video == nil) return NO;
    }
    job.audioOption = audio;
    job.videoOption = video ?: job.videoOption;
    return YES;
}

- (void)startDirectJob:(YTKACEDownloadJob *)job {
    if ([self stopJobIfCancelled:job leftovers:nil]) return;
    job.triedDirect = YES;
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    job.directTask = [YTKACEDirectDownloader downloadVideoID:job.videoID
        videoOption:job.audioOnly ? nil : job.videoOption audioOption:job.audioOption
        audioOnly:job.audioOnly identifier:job.identifier
        startTime:job.clipStart endTime:job.clipEnd
        progress:^(double audioProgress, double videoProgress,
                   int64_t audioBytes, int64_t videoBytes, NSInteger mediaPhase) {
            [weakSelf reportProgressForJob:job audioProgress:audioProgress
                videoProgress:videoProgress audioBytes:audioBytes
                videoBytes:videoBytes phase:mediaPhase];
        }
        completion:^(NSURL *videoURL, NSURL *audioURL, NSError *error) {
            job.directTask = nil;
            YTKACEDownloadCoordinator *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            // Before it can go on to the other method.
            if ([strongSelf stopJobIfCancelled:job
                    leftovers:audioURL.URLByDeletingLastPathComponent]) return;
            if (error == nil && audioURL != nil && (job.audioOnly || videoURL != nil)) {
                [strongSelf completeJob:job videoURL:videoURL audioURL:audioURL];
                return;
            }
            if ([error.domain isEqualToString:NSURLErrorDomain] &&
                error.code == NSURLErrorCancelled) {
                [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
                    success:NO message:YTKACELocalized(@"Cancelled")];
                [strongSelf reportOutcome:YTKACEDownloadOutcomeCancelled forJob:job];
                [strongSelf.activeJobs removeObjectForKey:job.identifier];
                return;
            }
            if (job.sabrFailed) {
                // Direct was the second try. A full disk is the reason that
                // matters; otherwise SABR's says more than a failed request.
                YTKACEDownloadLog(job.identifier, @"direct failed error=%@ after sabr",
                    error.localizedDescription ?: @"incomplete");
                NSError *reason = (YTKACEErrorIsOutOfSpace(error) || job.sabrError == nil)
                    ? error : job.sabrError;
                [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:reason];
                return;
            }
            if (YTKACEErrorIsOutOfSpace(error)) {
                YTKACEDownloadLog(job.identifier, @"direct failed: out of storage");
                [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:error];
                return;
            }
            YTKACEDownloadLog(job.identifier, @"direct failed error=%@ fallback=sabr",
                error.localizedDescription ?: @"incomplete");
            if (![strongSelf prepareSABRFallbackForJob:job]) {
                [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:error];
                return;
            }
            job.useDirect = NO;
            [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
                stage:YTKACELocalized(@"Preparing download") progress:0.0
                downloadedBytes:0 totalBytes:0];
            [strongSelf startSABRJob:job];
        }];
}

- (void)startSABRJob:(YTKACEDownloadJob *)job {
    // Cancelled in the moment before a lower quality is tried.
    if ([self stopJobIfCancelled:job leftovers:nil]) return;
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    job.sabrTask = [YTKACESABRDownloader downloadPlayerResponse:job.playerResponse
        videoOption:job.videoOption audioOption:job.audioOption audioOnly:job.audioOnly
        videoID:job.videoID identifier:job.identifier
        startTime:job.clipStart endTime:job.clipEnd
        progress:^(double audioProgress, double videoProgress,
                   int64_t audioBytes, int64_t videoBytes,
                   NSInteger mediaPhase) {
            [weakSelf reportProgressForJob:job audioProgress:audioProgress
                videoProgress:videoProgress audioBytes:audioBytes
                videoBytes:videoBytes phase:mediaPhase];
        }
        completion:^(NSURL *videoURL, NSURL *audioURL, NSError *error) {
            if (error != nil || audioURL == nil || (!job.audioOnly && videoURL == nil)) {
                YTKACEStreamOption *fallback = nil;
                if ([error.domain isEqualToString:@"YTKACESABR"] &&
                    error.code == 8) {
                    fallback = [weakSelf fallbackVideoForJob:job];
                }
                if (fallback != nil) {
                    NSInteger previous = job.videoOption.itag;
                    job.videoOption = fallback;
                    job.fallbackCount += 1;
                    YTKACEDownloadLog(job.identifier,
                        @"fallback video itag=%ld to=%ld attempt=%ld",
                        (long)previous, (long)fallback.itag,
                        (long)job.fallbackCount);
                    [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
                        stage:YTKACELocalized(@"Retrying lower quality") progress:0.0
                        downloadedBytes:0 totalBytes:job.audioOption.contentLength +
                            (job.audioOnly ? 0 : job.videoOption.contentLength)];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            [weakSelf startSABRJob:job];
                        });
                    return;
                }
                YTKACEDownloadLog(job.identifier, @"job failed error=%@",
                    error.localizedDescription ?: @"incomplete stream");
                YTKACEDownloadCoordinator *strongSelf = weakSelf;
                if (error.code == NSURLErrorCancelled) {
                    [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
                        success:NO message:YTKACELocalized(@"Cancelled")];
                    [strongSelf reportOutcome:YTKACEDownloadOutcomeCancelled forJob:job];
                    [strongSelf.activeJobs removeObjectForKey:job.identifier];
                    return;
                }
                if ([strongSelf startDirectFallbackForJob:job error:error]) return;
                if (strongSelf != nil) {
                    [strongSelf failJob:job title:YTKACELocalized(@"Download failed") error:error];
                } else {
                    [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
                        success:NO message:YTKACELocalized(@"Failed")];
                }
                return;
            }
            [weakSelf completeJob:job videoURL:videoURL audioURL:audioURL];
        }];
}

// SABR gave up after its own retries (TV client, lower qualities): Direct
// gets one try when it may have the same formats, as SABR does for Direct.
// The direct downloader looks the formats up itself and stops at once when
// they aren't there. An audio track picked by its ID needs Direct's own
// list to show it, so another language can't come down in its place.
- (BOOL)startDirectFallbackForJob:(YTKACEDownloadJob *)job error:(NSError *)error {
    if (job.triedDirect || job.cancelled || job.videoID.length == 0 ||
        YTKACEErrorIsOutOfSpace(error)) {
        return NO;
    }
    NSArray<YTKACEStreamOption *> *listed =
        [job.videoID isEqualToString:self.directOptionsVideoID] ? self.directOptions : nil;
    if (listed != nil && listed.count == 0) return NO;
    NSString *track = job.audioOption.audioTrackID;
    if (track.length != 0) {
        BOOL offered = NO;
        for (YTKACEStreamOption *option in listed) {
            if (option.audioOnly && [option.audioTrackID isEqualToString:track]) {
                offered = YES;
                break;
            }
        }
        if (!offered) return NO;
    }
    job.sabrFailed = YES;
    job.sabrError = error;
    job.useDirect = YES;
    YTKACEDownloadLog(job.identifier, @"sabr gave up, trying direct once");
    [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
        stage:YTKACELocalized(@"Trying another method") progress:0.0
        downloadedBytes:0 totalBytes:0];
    [self startDirectJob:job];
    return YES;
}

// Whatever queued the download hears how it ended, once. Saved and
// cancelled downloads can't be retried, so they're let go of here.
- (void)reportOutcome:(YTKACEDownloadOutcome)outcome forJob:(YTKACEDownloadJob *)job {
    if (outcome != YTKACEDownloadOutcomeFailed) {
        [self.retryableJobs removeObjectForKey:job.identifier];
    }
    // Off the record right away: should YouTube be closed now, it isn't fetched
    // once more.
    NSMutableSet<NSString *> *going = [NSMutableSet setWithArray:self.activeJobs.allKeys];
    [going removeObject:job.identifier];
    YTKACEPrunePendingDownloads(going);
    YTKACEDownloadResultHandler handler = job.resultHandler;
    job.resultHandler = nil;
    if (handler != nil) handler(outcome);
}

// A download that won't finish. Its card, and the library's row for it,
// keep the reason; the notice gives it in full.
- (void)failJob:(YTKACEDownloadJob *)job title:(NSString *)title error:(NSError *)error {
    NSString *message = [self failureMessageForError:error job:job];
    [YTKACEDownloadProgressView.sharedView finishJob:job.identifier success:NO
        message:[message stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
    if (job.uploadsClip) {
        // The post it was for doesn't come either.
        YTKACESayAboutPost(title, message);
    } else if (job.stemKind == nil || !YTKACEShowYouTubeDialog(title, message)) {
        // A song has had minutes to be taken apart in, as in failStemJob.
        [self showAlertWithTitle:title message:message];
    }
    [self reportOutcome:YTKACEDownloadOutcomeFailed forJob:job];
    [self.activeJobs removeObjectForKey:job.identifier];
}

- (NSString *)safeFilename:(NSString *)filename {
    NSCharacterSet *invalid =
        [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    NSArray<NSString *> *parts = [filename componentsSeparatedByCharactersInSet:invalid];
    NSString *safe = [parts componentsJoinedByString:@"-"];
    if (safe.length > 120) {
        safe = [safe substringToIndex:120];
    }
    return safe.length == 0 ? YTKACELocalized(@"YouTube Video") : safe;
}

- (NSURL *)destinationForTitle:(NSString *)title
                       category:(NSString *)category
                      extension:(NSString *)extension {
    NSURL *downloads = [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    NSURL *directory = [downloads URLByAppendingPathComponent:category isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:directory
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *destination = [directory URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.%@", title, extension]];
    NSInteger suffix = 2;
    while ([NSFileManager.defaultManager fileExistsAtPath:destination.path]) {
        destination = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@"%@ %ld.%@", title, (long)suffix++, extension]];
    }
    return destination;
}

// Playlist videos go in a folder named for the playlist, numbered in its
// order: Video/<playlist>/007 <title>.mp4.
- (NSURL *)destinationForJob:(YTKACEDownloadJob *)job extension:(NSString *)extension {
    if (job.folder.length == 0) {
        return [self destinationForTitle:job.title category:job.category extension:extension];
    }
    NSString *title = job.folderIndex > 0
        ? [NSString stringWithFormat:@"%03ld %@", (long)job.folderIndex, job.title] : job.title;
    return [self destinationForTitle:title
                            category:[job.category stringByAppendingPathComponent:job.folder]
                           extension:extension];
}

- (void)writeMetadataForJob:(YTKACEDownloadJob *)job
                destination:(NSURL *)destination {
    NSURL *base = [destination URLByDeletingPathExtension];
    NSString *videoID = job.videoID;
    NSString *author = job.author;
    NSTimeInterval clipStart = job.clipStart;
    NSTimeInterval clipEnd = job.clipEnd;
    // A sped-up or slowed file keeps its segments in its own timing.
    const double speed = YTKACEDownloadEffectSpeed(job.audioEffect);
    YTKACEAttachEffectSponsorSegments(destination, videoID, author, clipStart, clipEnd, speed);
    if (job.thumbnailURL == nil) return;
    NSURL *imageURL = [base URLByAppendingPathExtension:@"jpg"];
    NSString *identifier = job.identifier;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithURL:job.thumbnailURL completionHandler:^(NSData *data,
            NSURLResponse *response, NSError *error) {
        (void)response;
        if (error == nil && data.length != 0) {
            UIImage *image = [UIImage imageWithData:data];
            NSData *artwork = image == nil ? data : UIImageJPEGRepresentation(image, 0.9);
            [artwork writeToURL:imageURL atomically:YES];
            YTKACEDownloadLog(identifier, @"thumbnail saved bytes=%lu",
                (unsigned long)artwork.length);
            [YTKACEFFmpegMuxer embedArtworkData:artwork mediaURL:destination
                completion:^(NSError *embedError) {
                    if (embedError == nil) {
                        [NSFileManager.defaultManager removeItemAtURL:imageURL error:nil];
                        YTKACEDownloadLog(identifier, @"thumbnail embedded");
                    } else {
                        YTKACEDownloadLog(identifier, @"thumbnail sidecar kept error=%@",
                            embedError.localizedDescription);
                    }
                    YTKACEAttachEffectSponsorSegments(destination, videoID, author,
                        clipStart, clipEnd, speed);
                    [NSNotificationCenter.defaultCenter
                        postNotificationName:@"YTKACEDownloadLibraryChanged" object:nil];
                }];
        } else {
            YTKACEDownloadLog(identifier, @"thumbnail failed error=%@",
                error.localizedDescription ?: @"empty response");
            YTKACEAttachEffectSponsorSegments(destination, videoID, author,
                clipStart, clipEnd, speed);
        }
    }];
    [task resume];
}

// Captions inside the range, moved so the range starts at zero.
static NSArray<NSDictionary *> *YTKACEClipCues(NSArray<NSDictionary *> *cues,
                                              NSTimeInterval start, NSTimeInterval end) {
    NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
    for (NSDictionary *cue in cues) {
        id startValue = cue[@"start"];
        if (![startValue respondsToSelector:@selector(doubleValue)]) continue;
        double from = [startValue doubleValue];
        id endValue = cue[@"end"];
        id durationValue = cue[@"duration"];
        double to = [endValue respondsToSelector:@selector(doubleValue)] ? [endValue doubleValue]
            : from + ([durationValue respondsToSelector:@selector(doubleValue)] ? [durationValue doubleValue] : 0.0);
        if (to <= start || from >= end) continue;
        NSMutableDictionary *moved = [cue mutableCopy];
        double newStart = MAX(from, start) - start;
        double newEnd = MIN(to, end) - start;
        moved[@"start"] = @(newStart);
        if (endValue != nil) moved[@"end"] = @(newEnd);
        if (durationValue != nil) moved[@"duration"] = @(newEnd - newStart);
        [kept addObject:moved];
    }
    return kept;
}

// Captions for a sped-up or slowed file, in its own timing.
static NSArray<NSDictionary *> *YTKACESpeedCues(NSArray<NSDictionary *> *cues, double speed) {
    NSMutableArray<NSDictionary *> *moved = [NSMutableArray arrayWithCapacity:cues.count];
    for (NSDictionary *cue in cues) {
        NSMutableDictionary *copy = [cue mutableCopy];
        for (NSString *key in @[@"start", @"end", @"duration"]) {
            id value = cue[key];
            if ([value respondsToSelector:@selector(doubleValue)]) {
                copy[key] = @([value doubleValue] / speed);
            }
        }
        [moved addObject:copy];
    }
    return moved;
}

- (void)attachSubtitlesForJob:(YTKACEDownloadJob *)job
                  destination:(NSURL *)destination
                         then:(dispatch_block_t)handler {
    if (job.audioOnly ||
        !YTKACEFeatureEnabled(@"YTKACE.Preference.Downloads.Subtitles")) {
        handler();
        return;
    }
    if (job.captionURL == nil) {
        handler();
        return;
    }
    NSString *language = job.captionLanguage;
    YTKACEFetchCuesForURL(job.captionURL, ^(NSArray<NSDictionary *> *fetched) {
        NSArray<NSDictionary *> *cues = YTKACEJobIsClip(job)
            ? YTKACEClipCues(fetched, job.clipStart, job.clipEnd) : fetched;
        const double speed = YTKACEDownloadEffectSpeed(job.audioEffect);
        if (speed != 1.0) cues = YTKACESpeedCues(cues, speed);
        if (cues.count == 0) {
            YTKACEDownloadLog(@"subs", @"no captions for %@", job.identifier);
            handler();
            return;
        }
        NSURL *staging = [destination.URLByDeletingPathExtension
            URLByAppendingPathExtension:@"subs.mp4"];
        [NSFileManager.defaultManager removeItemAtURL:staging error:nil];
        [YTKACEFFmpegMuxer muxSubtitlesIntoURL:destination
                                          cues:cues
                                      language:language
                                     outputURL:staging
                                    completion:^(NSError *muxError) {
            if (muxError == nil &&
                [NSFileManager.defaultManager fileExistsAtPath:staging.path]) {
                [NSFileManager.defaultManager removeItemAtURL:destination
                                                        error:nil];
                [NSFileManager.defaultManager moveItemAtURL:staging
                                                      toURL:destination
                                                      error:nil];
            } else {
                [NSFileManager.defaultManager removeItemAtURL:staging error:nil];
            }
            handler();
        }];
    });
}

- (void)saveCompletedURL:(NSURL *)URL
                      job:(YTKACEDownloadJob *)job
                extension:(NSString *)extension {
    NSURL *temporaryDirectory = URL.URLByDeletingLastPathComponent;
    if ([self stopJobIfCancelled:job leftovers:temporaryDirectory]) return;
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    // The captions go in before it's in the library. Should YouTube be closed
    // meanwhile, the library has nothing half done, and the video is fetched
    // again without there being two of it.
    [self attachSubtitlesForJob:job destination:URL then:^{
        YTKACEDownloadCoordinator *strongSelf = weakSelf;
        // Cancelled while they were fetched and put in.
        if (strongSelf == nil ||
            [strongSelf stopJobIfCancelled:job leftovers:temporaryDirectory]) return;
        NSURL *destination = [strongSelf destinationForJob:job extension:extension];
        NSError *error = nil;
        [NSFileManager.defaultManager moveItemAtURL:URL toURL:destination error:&error];
        [NSFileManager.defaultManager removeItemAtURL:temporaryDirectory error:nil];
        if (error != nil) {
            YTKACEDownloadLog(job.identifier, @"save failed error=%@",
                error.localizedDescription);
            [strongSelf failJob:job title:YTKACELocalized(@"Save failed") error:error];
            return;
        }
        // Newest first then lists a playlist in its own order.
        if (job.orderBase != nil) {
            [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:
                [job.orderBase dateByAddingTimeInterval:-(double)job.folderIndex]}
                                           ofItemAtPath:destination.path error:nil];
        }
        if (job.uploadsClip) {
            // The library's file is written again for its artwork, and may
            // go to Photos, while the post is being sent: it gets its own.
            NSURL *copy = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:
                [NSString stringWithFormat:@"%@.%@", NSUUID.UUID.UUIDString, extension]];
            NSError *copyError = nil;
            if ([NSFileManager.defaultManager copyItemAtURL:destination toURL:copy error:&copyError]) {
                YTKACEUploadClip(copy, [strongSelf clipInfoForJob:job]);
            } else {
                YTKACEDownloadLog(job.identifier, @"no copy to post error=%@",
                    copyError.localizedDescription);
                YTKACESayAboutPost(YTKACELocalized(@"Couldn't post to YouTube."),
                                   copyError.localizedDescription);
            }
        }
        if (job.savesToPhotos) {
            YTKACEDownloadLog(job.identifier, @"saved path=%@ pending photos",
                destination.path);
            [strongSelf prepareForPhotosJob:job destination:destination
                                       then:^(NSURL *ready) {
                [strongSelf deliverToPhotosJob:job importURL:ready
                                    libraryURL:destination];
            }];
        } else {
            [strongSelf writeMetadataForJob:job destination:destination];
            if (job.folder.length != 0) YTKACENoteSyncedVideo(job.folder, job.category, job.videoID);
            [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
                success:YES message:YTKACELocalized(@"Complete")];
            YTKACEDownloadLog(job.identifier, @"saved path=%@",
                              destination.path);
            [NSNotificationCenter.defaultCenter
                postNotificationName:@"YTKACEDownloadLibraryChanged"
                              object:nil];
            if (job.sharesFile) {
                [strongSelf presentShareSheetForURL:destination];
            }
        }
        [strongSelf reportOutcome:YTKACEDownloadOutcomeSaved forJob:job];
        [strongSelf.activeJobs removeObjectForKey:job.identifier];
    }];
}

- (void)squareArtworkForJob:(YTKACEDownloadJob *)job
                       then:(void (^)(NSData *artwork))handler {
    if (job.thumbnailURL == nil) {
        handler(nil);
        return;
    }
    NSURLSessionDataTask *task = [NSURLSession.sharedSession
        dataTaskWithURL:job.thumbnailURL
      completionHandler:^(NSData *data, __unused NSURLResponse *response,
                          __unused NSError *error) {
        UIImage *image = data.length != 0 ? [UIImage imageWithData:data] : nil;
        if (image == nil) {
            YTKACEDownloadLog(job.identifier, @"artwork decode failed bytes=%lu",
                (unsigned long)data.length);
            handler(nil);
            return;
        }
        const CGFloat side = 720.0;
        UIGraphicsImageRendererFormat *format =
            [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = YES;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)
                                                   format:format];
        UIImage *square = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *context) {
            [UIColor.blackColor setFill];
            [context fillRect:CGRectMake(0, 0, side, side)];
            const CGFloat scale = MIN(side / image.size.width,
                                      side / image.size.height);
            const CGSize target = CGSizeMake(image.size.width * scale,
                                             image.size.height * scale);
            [image drawInRect:CGRectMake((side - target.width) / 2.0,
                                         (side - target.height) / 2.0,
                                         target.width, target.height)];
        }];
        NSData *jpeg = UIImageJPEGRepresentation(square, 0.9);
        YTKACEDownloadLog(job.identifier, @"artwork ready bytes=%lu",
            (unsigned long)jpeg.length);
        handler(jpeg);
    }];
    [task resume];
}

- (void)prepareForPhotosJob:(YTKACEDownloadJob *)job
                destination:(NSURL *)destination
                       then:(void (^)(NSURL *ready))handler {
    NSURL *converted = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString stringWithFormat:@"photos-%@.mp4",
            job.identifier]];
    void (^report)(double) = ^(double fraction) {
        [YTKACEDownloadProgressView.sharedView updateJob:job.identifier
            stage:YTKACELocalized(@"Converting") progress:fraction
            downloadedBytes:0 totalBytes:0];
    };
    if (job.audioOnly) {
        [self squareArtworkForJob:job then:^(NSData *artwork) {
            [YTKACEFFmpegMuxer videoFromAudioURL:destination artworkData:artwork
                outputURL:converted progress:report completion:^(NSError *error) {
                handler(error == nil ? converted : destination);
            }];
        }];
        return;
    }
    handler(destination);
}

- (void)deliverToPhotosJob:(YTKACEDownloadJob *)job
                 importURL:(NSURL *)importURL
                libraryURL:(NSURL *)libraryURL {
    {
        [YTKACEDownloadProgressView.sharedView finishJob:job.identifier
            success:YES message:YTKACELocalized(@"Complete")];
        __weak YTKACEDownloadCoordinator *weakSelf = self;
        const BOOL converted = ![importURL isEqual:libraryURL];
        NSDate *photosDate = job.orderBase != nil
            ? [job.orderBase dateByAddingTimeInterval:(double)job.folderIndex] : nil;
        YTKACESaveVideoToPhotosFileWithDate(importURL, photosDate, ^(BOOL success, NSError *error) {
            if (success) {
                [NSFileManager.defaultManager removeItemAtURL:importURL error:nil];
                if (converted) {
                    [NSFileManager.defaultManager removeItemAtURL:libraryURL
                        error:nil];
                }
                YTKACEDownloadLog(job.identifier, @"moved to photos converted=%d",
                    converted);
                YTKACEShowNotice(YTKACELocalized(@"Saved to Photos"));
            } else {
                if (converted) {
                    [NSFileManager.defaultManager removeItemAtURL:importURL
                        error:nil];
                }
                [weakSelf writeMetadataForJob:job destination:libraryURL];
                if (error.code == 3302 &&
                    [error.domain isEqualToString:PHPhotosErrorDomain]) {
                    YTKACEShowNotice(YTKACELocalized(
                        @"Photos cannot import this format. Kept in the YTKACE "
                        @"library instead."));
                } else if (error != nil) {
                    YTKACEShowNotice(YTKACELocalized(
                        @"Could not add to Photos. Kept in the YTKACE library "
                        @"instead."));
                }
            }
            [NSNotificationCenter.defaultCenter
                postNotificationName:@"YTKACEDownloadLibraryChanged" object:nil];
        });
    }
}

- (void)beginBatchSharing {
    self.batchSharing = YES;
    self.batchShareURLs = [NSMutableArray array];
}

- (void)endBatchSharing {
    self.batchSharing = NO;
    self.batchShareURLs = nil;
}

- (void)flushBatchSharingFromView:(UIView *)sourceView {
    NSArray<NSURL *> *urls = [self.batchShareURLs copy];
    [self endBatchSharing];
    if (urls.count != 0) [self shareURLs:urls fromView:sourceView];
}

// Offered in one sheet once YouTube is on the screen: with it away there is
// nothing to show the sheet on, and it would never come up. More that finish
// until then join it.
- (void)shareURLs:(NSArray<NSURL *> *)urls fromView:(UIView *)sourceView {
    __weak UIView *source = sourceView;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.unsharedURLs != nil) {
            [self.unsharedURLs addObjectsFromArray:urls];
            return;
        }
        self.unsharedURLs = [urls mutableCopy];
        YTKACEWhenOnScreen(^{
            NSArray<NSURL *> *ready = [self.unsharedURLs copy];
            self.unsharedURLs = nil;
            UIViewController *top = [self topViewController];
            if (top == nil || ready.count == 0) return;
            UIActivityViewController *controller =
                [[UIActivityViewController alloc] initWithActivityItems:ready
                                                 applicationActivities:nil];
            UIView *anchor = [self sheetAnchorForView:source];
            controller.popoverPresentationController.sourceView = anchor;
            controller.popoverPresentationController.sourceRect = anchor.bounds;
            YTKACEDownloadLog(@"save", @"share sheet count=%lu", (unsigned long)ready.count);
            [top presentViewController:controller animated:YES completion:nil];
        });
    });
}

- (void)presentShareSheetForURL:(NSURL *)url {
    if (url == nil) return;
    if (self.batchSharing) {
        [self.batchShareURLs addObject:url];
        return;
    }
    [self shareURLs:@[url] fromView:self.downloadSourceView];
}

- (void)mergeVideoURL:(NSURL *)videoURL
              audioURL:(NSURL *)audioURL
                   job:(YTKACEDownloadJob *)job {
    NSURL *output = [videoURL.URLByDeletingLastPathComponent
        URLByAppendingPathComponent:@"merged.mp4"];
    YTKACEDownloadLog(job.identifier, @"merge start video=%@ audio=%@",
        videoURL.lastPathComponent, audioURL.lastPathComponent);
    __weak YTKACEDownloadCoordinator *weakSelf = self;
    [YTKACEFFmpegMuxer remuxVideoURL:videoURL audioURL:audioURL
        outputURL:output startTime:job.clipStart endTime:job.clipEnd completion:^(NSError *error) {
            YTKACEDownloadCoordinator *strongSelf = weakSelf;
            if (strongSelf != nil && [strongSelf stopJobIfCancelled:job
                    leftovers:videoURL.URLByDeletingLastPathComponent]) return;
            if (error != nil) {
                YTKACEDownloadLog(job.identifier, @"merge failed error=%@",
                    error.localizedDescription);
                [NSFileManager.defaultManager removeItemAtURL:output error:nil];
                [NSFileManager.defaultManager
                    removeItemAtURL:videoURL.URLByDeletingLastPathComponent error:nil];
                [weakSelf failJob:job title:YTKACEErrorIsOutOfSpace(error)
                    ? YTKACELocalized(@"Download failed") : YTKACELocalized(@"Merge failed")
                            error:error];
                return;
            }
            [NSFileManager.defaultManager removeItemAtURL:videoURL error:nil];
            [NSFileManager.defaultManager removeItemAtURL:audioURL error:nil];
            YTKACEDownloadLog(job.identifier, @"merge complete");
            [weakSelf saveCompletedURL:output job:job extension:@"mp4"];
        }];
}

- (void)startDownload:(NSURL *)url
              category:(NSString *)category
             extension:(NSString *)extension {
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:url];
    YTKACEDownloadJob *job = [YTKACEDownloadJob new];
    job.task = task;
    job.title = [self safeFilename:
        [YTKACEStreamResolver titleFromPlayerResponse:self.playerResponse]];
    job.category = category;
    job.extension = extension;
    @synchronized (self.jobs) {
        self.jobs[@(task.taskIdentifier)] = job;
    }

    [self showCompactNotice:YTKACELocalized(@"Download started")];
    YTKACEStartDownloadTask(task);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session;
    (void)bytesWritten;
    YTKACEDownloadJob *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(downloadTask.taskIdentifier)];
    }
    if (job == nil || totalBytesExpectedToWrite <= 0) {
        return;
    }
    (void)totalBytesWritten;
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    YTKACEDownloadJob *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(downloadTask.taskIdentifier)];
    }
    if (job == nil) {
        return;
    }

    NSURL *downloads = [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Downloads"
                        isDirectory:YES];
    NSURL *directory = [downloads URLByAppendingPathComponent:job.category isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:directory
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];

    NSString *filename =
        [NSString stringWithFormat:@"%@.%@", job.title, job.extension];
    NSURL *destination = [directory URLByAppendingPathComponent:filename];
    NSInteger suffix = 2;
    while ([NSFileManager.defaultManager fileExistsAtPath:destination.path]) {
        filename = [NSString stringWithFormat:@"%@ %ld.%@",
                    job.title,
                    (long)suffix++,
                    job.extension];
        destination = [directory URLByAppendingPathComponent:filename];
    }

    NSError *error = nil;
    [NSFileManager.defaultManager moveItemAtURL:location
                                         toURL:destination
                                         error:&error];
    if (error == nil) {
        job.savedURL = destination;
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    YTKACEDownloadJob *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(task.taskIdentifier)];
    }
    if (job == nil) {
        return;
    }
    @synchronized (self.jobs) {
        [self.jobs removeObjectForKey:@(task.taskIdentifier)];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (error != nil) {
            if (error.code != NSURLErrorCancelled) {
                [self showAlertWithTitle:YTKACELocalized(@"Download failed")
                                 message:error.localizedDescription ?: YTKACELocalized(@"Unknown error")];
            }
        } else if (job.savedURL != nil) {
            [self showAlertWithTitle:YTKACELocalized(@"Download complete")
                             message:job.savedURL.lastPathComponent];
        } else {
            [self showAlertWithTitle:YTKACELocalized(@"Download failed")
                             message:YTKACELocalized(@"The file could not be saved.")];
        }
    });
}

@end
