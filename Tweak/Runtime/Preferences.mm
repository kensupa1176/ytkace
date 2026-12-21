#import "Preferences.h"
#import "Localization.h"
#import "../Features/Downloads/DownloadLog.h"
#import "../Features/Downloads/SABRDownloader.h"
// The sound effects' keys come from their own header, so the names registered
// here and the ones AudioEffects.mm reads can never drift apart.
#import "../Features/Playback/AudioEffects.h"

#import <UIKit/UIKit.h>

NSString * const YTKACEMasterEnabledKey = @"YTKACE.Preference.Enabled";
NSString * const YTKACEOLEDKey = @"YTKACE.Preference.Appearance.OLED";
NSString * const YTKACENoAdsKey = @"YTKACE.Preference.Ads.Blocking";
NSString * const YTKACESponsorBlockKey = @"YTKACE.Preference.SponsorBlock.Enabled";
NSString * const YTKACEDownloadKey = @"YTKACE.Preference.Downloads.Enabled";
NSString * const YTKACEBackgroundPlaybackKey = @"YTKACE.Preference.Playback.BackgroundAudio";
NSString * const YTKACEPiPKey = @"YTKACE.Preference.Player.PiP";
NSString * const YTKACEPiPButtonOnlyKey = @"YTKACE.Preference.Player.PiPButtonOnly";
NSString * const YTKACEFullscreenOrientationKey = @"YTKACE.Preference.Player.FullscreenOrientation";
NSString * const YTKACESpeedKey = @"YTKACE.Preference.Player.SpeedControls";
NSString * const YTKACELoopKey = @"YTKACE.Preference.Player.Loop";
NSString * const YTKACESleepTimerKey = @"YTKACE.Preference.Player.SleepTimer";
NSString * const YTKACEPreferencesDidChangeNotification =
    @"YTKACEPreferencesDidChangeNotification";

static NSString * const YTKACEDownloadsExcludedFromBackupKey =
    @"YTKACE.Preference.Downloads.ExcludeFromBackup";

static NSUserDefaults *YTKACEDefaults(void) {
    return NSUserDefaults.standardUserDefaults;
}

static void YTKACEWatchDownloadsBackupExclusion(void);

static void YTKACEAnnouncePreferenceChange(NSString *key) {
    if (key.length == 0) return;
    if ([key isEqualToString:@"YTKACE.Preference.Language"]) {
        YTKACEResetLocalizationCache();
    }
    void (^post)(void) = ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:YTKACEPreferencesDidChangeNotification
                          object:nil
                        userInfo:@{@"key": key}];
    };
    if (NSThread.isMainThread) {
        post();
    } else {
        dispatch_async(dispatch_get_main_queue(), post);
    }
}

void YTKACERegisterDefaults(void) {
    id legacyBrightnessSide = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Gestures.BrightnessSide"];
    id legacyVolumeSide = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Gestures.VolumeSide"];
    BOOL hasLeftAction = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Gestures.LeftAction"] != nil;
    BOOL hasRightAction = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Gestures.RightAction"] != nil;
    id legacyDownloadButton = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Downloads.Enabled"];
    BOOL hasPlacement = [YTKACEDefaults()
        objectForKey:@"YTKACE.Preference.Downloads.Placement"] != nil;
    [YTKACEDefaults() registerDefaults:@{
        YTKACEMasterEnabledKey: @YES,
        YTKACENoAdsKey: @YES,
        @"YTKACE.Preference.Tabs.DuoNativeBar": @NO,
        @"YTKACE.Preference.Player.DuoDeskSplit": @NO,
        @"YTKACE.Preference.Player.DuoStatusBarHidden": @NO,
        YTKACEOLEDKey: @NO,
        YTKACEDownloadKey: @NO,
        YTKACEBackgroundPlaybackKey: @YES,
        YTKACEPiPKey: @YES,
        YTKACEPiPButtonOnlyKey: @YES,
        @"YTKACE.Preference.Player.ClassicMiniplayer": @YES,
        @"YTKACE.Preference.Player.MiniplayerStyle": @2,
        YTKACESpeedKey: @NO,
        YTKACELoopKey: @NO,
        @"YTKACE.Preference.Player.QualityButton": @NO,
        @"YTKACE.Preference.Player.QualityButtonStyle": @0,
        @"YTKACE.Preference.Playback.YouThereDisabled": @NO,
        @"YTKACE.Preference.Playback.BlockHeartbeat": @NO,
        @"YTKACE.Preference.Player.AutoFullscreen": @NO,
        @"YTKACE.Preference.Player.AutoFullscreenDuoOpenOnly": @NO,
        YTKACEFullscreenOrientationKey: @(YTKACEFullscreenOrientationNeither),
        @"YTKACE.Preference.Player.ExitFullscreenAtEnd": @NO,
        @"YTKACE.Preference.Player.NotchSafeVideo": @NO,
        @"YTKACE.Preference.Player.AmbientDisabled": @NO,
        @"YTKACE.Preference.Feed.AISummariesHidden": @NO,
        @"YTKACE.Preference.Gestures.SwipeToSeek": @NO,
        @"YTKACE.Preference.Gestures.SwipeSeekRange": @90,
        @"YTKACE.Preference.Gestures.SwipeSeekWholeLimit": @0,
        @"YTKACE.Preference.Playback.CustomDoubleTap": @NO,
        @"YTKACE.Preference.Playback.TapToSeek": @NO,
        @"YTKACE.Preference.Sharing.NativeSheet": @NO,
        @"YTKACE.Preference.Playback.OpenPaused": @NO,
        @"YTKACE.Preference.Playback.Transcript": @NO,
        @"YTKACE.Preference.Downloads.Subtitles": @NO,
        @"YTKACE.Preference.Playback.CaptionLanguage": @"",
        @"YTKACE.Preference.Shorts.PinchFullscreen": @NO,
        @"YTKACE.Preference.Shorts.RemixHidden": @NO,
        @"YTKACE.Preference.Shorts.ShareHidden": @NO,
        @"YTKACE.Preference.Shorts.SaveHidden": @NO,
        @"YTKACE.Preference.Downloads.PlaylistEnabled": @NO,
        // Looking for what a downloaded playlist gained is on from the start:
        // it only reads the playlist and says what it found. Registered rather
        // than left unwritten, so the switch shows what really happens.
        @"YTKACE.Preference.Downloads.PlaylistSyncCheck": @YES,
        @"YTKACE.Preference.Playlists.HiddenSection": @YES,
        @"YTKACE.Preference.Downloads.Placement": @0,
        @"YTKACE.Preference.Shorts.CommentsHidden": @NO,
        @"YTKACE.Preference.Shorts.LikeHidden": @NO,
        @"YTKACE.Preference.Shorts.SoundHidden": @NO,
        @"YTKACE.Preference.Shorts.AskHidden": @NO,
        @"YTKACE.Preference.Shorts.LensHidden": @NO,
        @"YTKACE.Preference.Shorts.LiveHidden": @NO,
        @"YTKACE.Preference.Shorts.PostsHidden": @NO,
        @"YTKACE.Preference.Shorts.DownloadPosition": @0,
        @"YTKACE.Preference.Shorts.DownloadButton": @YES,
        @"YTKACE.Preference.Shorts.PiPButton": @YES,
        @"YTKACE.Preference.Clips.Privacy": @0,
        @"YTKACE.Preference.Clips.TitleTemplate": @"{title}【{start}〜{end}】",
        @"YTKACE.Preference.Clips.DescriptionTemplate": @"元動画: {url}<br>チャンネル: {channel}",
        @"YTKACE.Preference.Clips.ShortsTag": @NO,
        @"YTKACE.Preference.Overlay.ProductsHidden": @NO,
        @"YTKACE.Preference.Player.HoldSpeedSwipe": @NO,
        @"YTKACE.Preference.Shorts.AutoScrollWaitForComments": @NO,
        @"YTKACE.Preference.Overlay.MoreVideosHidden": @NO,
        @"YTKACE.Preference.Fullscreen.LikeHidden": @NO,
        @"YTKACE.Preference.Fullscreen.DislikeHidden": @NO,
        @"YTKACE.Preference.Fullscreen.CommentsHidden": @NO,
        @"YTKACE.Preference.Fullscreen.SaveHidden": @NO,
        @"YTKACE.Preference.Fullscreen.ShareHidden": @NO,
        @"YTKACE.Preference.Fullscreen.AskHidden": @NO,
        @"YTKACE.Preference.Fullscreen.OverflowHidden": @NO,
        @"YTKACE.Preference.Feed.CommunityPostsHidden": @NO,
        @"YTKACE.Preference.Feed.ChannelPostsKept": @NO,
        @"YTKACE.Preference.Feed.HorizontalShelvesHidden": @NO,
        @"YTKACE.Preference.Feed.MixesHidden": @NO,
        @"YTKACE.Preference.Feed.HomeLiveHidden": @NO,
        @"YTKACE.Preference.Feed.PlayablesHidden": @NO,
        @"YTKACE.Preference.Navigation.MessagesHidden": @NO,
        @"YTKACE.Preference.Navigation.HoldSearchOpenLink": @NO,
        @"YTKACE.Preference.ActionBar.LikeHidden": @NO,
        @"YTKACE.Preference.ActionBar.DislikeHidden": @NO,
        @"YTKACE.Preference.ActionBar.ReturnDislike": @YES,
        @"YTKACE.Preference.ActionBar.ReturnDislikeVotes": @NO,
        @"YTKACE.Preference.Shorts.DislikeCount": @YES,
        @"YTKACE.Preference.ActionBar.ShareHidden": @NO,
        @"YTKACE.Preference.ActionBar.DownloadHidden": @NO,
        @"YTKACE.Preference.ActionBar.SaveHidden": @NO,
        @"YTKACE.Preference.ActionBar.ClipHidden": @NO,
        @"YTKACE.Preference.ActionBar.RemixHidden": @NO,
        @"YTKACE.Preference.ActionBar.ThanksHidden": @NO,
        @"YTKACE.Preference.ActionBar.HypeHidden": @NO,
        @"YTKACE.Preference.ActionBar.ReportHidden": @NO,
        @"YTKACE.Preference.ActionBar.AskHidden": @NO,
        @"YTKACE.Preference.ActionBar.OverflowHidden": @NO,
        @"YTKACE.Preference.Overlay.FullscreenActionsHidden": @NO,
        @"YTKACE.Preference.Player.HoldSpeedEnabled": @NO,
        @"YTKACE.Preference.Player.HoldSpeedRate": @2.0,
        @"YTKACE.Preference.Gestures.LandscapeOnly": @NO,
        @"YTKACE.Preference.Profiles.Preview": @YES,
        @"YTKACE.Preference.Posts.SaveImage": @YES,
        @"YTKACE.Preference.Downloads.SaveLocation": @0,
        @"YTKACE.Preference.Appearance.LaunchAnimationDisabled": @NO,
        @"YTKACE.Preference.Appearance.BackgroundImage": @NO,
        @"YTKACE.Preference.Appearance.BackgroundImageFade": @40,
        @"YTKACE.Preference.Appearance.BackgroundImageBacking": @45,
        @"YTKACE.Preference.Appearance.BackgroundAnimate": @YES,
        @"YTKACE.Preference.Appearance.BackgroundPauseWhileWatching": @YES,
        @"YTKACE.Preference.Appearance.BackgroundMoving": @NO,
        @"YTKACE.Preference.Appearance.SurfaceColors": @NO,
        @"YTKACE.Preference.Appearance.ButtonColor": @"#FFFFFF",
        @"YTKACE.Preference.Appearance.ButtonOpacity": @20,
        @"YTKACE.Preference.Appearance.FrameColor": @"#000000",
        @"YTKACE.Preference.Appearance.FrameOpacity": @45,
        @"YTKACE.Preference.Appearance.ButtonOutline": @NO,
        @"YTKACE.Preference.Appearance.ButtonOutlineColor": @"#FFFFFF",
        @"YTKACE.Preference.Appearance.ButtonOutlineOpacity": @40,
        @"YTKACE.Preference.Appearance.ButtonFrost": @NO,
        @"YTKACE.Preference.Appearance.ButtonFrostStrength": @50,
        @"YTKACE.Preference.Appearance.ButtonGradient": @NO,
        @"YTKACE.Preference.Appearance.ButtonGradientColor": @"#FF4FA3",
        @"YTKACE.Preference.Appearance.FontFamily": @"",
        @"YTKACE.Preference.Appearance.FontScale": @100,
        @"YTKACE.Preference.Appearance.LaunchStyle": @0,
        @"YTKACE.Preference.Downloads.PhotosAlbum": @"YouTube",
        @"YTKACE.Preference.Downloads.KeepRunning": @YES,
        @"YTKACE.Preference.Downloads.ResumePlayback": @NO,
        @"YTKACE.Preference.LiveActivity.Downloads": @YES,
        @"YTKACE.Preference.LiveActivity.NowPlaying": @YES,
        @"YTKACE.Preference.Downloads.CompatibleMP4": @YES,
        @"YTKACE.Preference.Appearance.ThemeColorEnabled": @NO,
        @"YTKACE.Preference.Appearance.ThemeColor": @"#7C4DFF",
        @"YTKACE.Preference.Captions.CustomStyle": @NO,
        @"YTKACE.Preference.Captions.TextColor": @"#FFFFFF",
        @"YTKACE.Preference.Captions.BackgroundColor": @"#000000",
        @"YTKACE.Preference.Captions.BackgroundOpacity": @60,
        @"YTKACE.Preference.Captions.Size": @100,
        @"YTKACE.Preference.Player.StartRate": @0,
        @"YTKACE.Preference.Player.CustomRate": @1.5,
        @"YTKACE.Preference.Player.PitchButton": @NO,
        @"YTKACE.Preference.Player.PitchSemitones": @0.0,
        @"YTKACE.Preference.Player.PitchFollowsSpeed": @NO,
        @"YTKACE.Preference.Library.PitchSemitones": @0.0,
        @"YTKACE.Preference.Downloads.PitchMode": @0,
        @"YTKACE.Preference.Player.EffectsButton": @NO,
        // Every effect starts off: the equalizer and the reverb have no preset
        // chosen, the dials sit flat, the width is untouched and nothing spins.
        YTKACEEqualizerPresetKey: @0,
        YTKACEEqualizerBassKey: @0.0,
        YTKACEEqualizerMidKey: @0.0,
        YTKACEEqualizerTrebleKey: @0.0,
        YTKACEReverbPresetKey: @0,
        YTKACEReverbMixKey: @50.0,
        YTKACELevellerKey: @0,
        YTKACEStereoWidthKey: @100.0,
        YTKACESpinSecondsKey: @0.0,
        YTKACEVocalReduceKey: @0.0,
        YTKACESafeBoostKey: @NO,
        @"YTKACE.Preference.Playback.DoubleTapSeconds": @10.0,
        @"YTKACE.Preference.Gestures.HoldSeekSeconds": @10.0,
        @"YTKACE.Preference.Gestures.VolumeSide": @2,
        @"YTKACE.Preference.Gestures.BrightnessSide": @2,
        @"YTKACE.Preference.Gestures.Enabled": @NO,
        @"YTKACE.Preference.Gestures.ActivationArea": @20.0,
        @"YTKACE.Preference.Gestures.LeftAction": @0,
        @"YTKACE.Preference.Gestures.RightAction": @0,
        @"YTKACE.Preference.Gestures.HUDEnabled": @YES,
        @"YTKACE.Preference.Gestures.HUDSize": @1,
        @"YTKACE.Preference.Gestures.HUDPosition": @0,
        @"YTKACE.Preference.Tabs.Startup": @"",
        @"YTKACE.Preference.Feed.HomeTabsHidden": @NO,
        @"YTKACE.Preference.Shorts.LimitEnabled": @NO,
        @"YTKACE.Preference.Shorts.FeedHidden": @NO,
        @"YTKACE.Preference.Shorts.HomeKept": @NO,
        @"YTKACE.Preference.Shorts.SubscriptionsKept": @NO,
        @"YTKACE.Preference.Shorts.SearchKept": @NO,
        @"YTKACE.Preference.Shorts.ChannelsKept": @NO,
        @"YTKACE.Preference.Playback.HLSMode": @NO,
        @"YTKACE.Preference.Playback.Fix": @NO,
        @"YTKACE.Preference.Shorts.LimitCount": @20,
        @"YTKACE.Preference.Tabs.FrostedHidden": @NO,
        @"YTKACE.Preference.Tabs.GlassMinimize": @NO,
        @"YTKACE.Preference.Tabs.SelectedTint": @0,
        @"YTKACE.Preference.Glass.Menus": @NO,
        @"YTKACE.Preference.Glass.Notices": @NO,
        @"YTKACE.Preference.Glass.Player": @NO,
        @"YTKACE.Preference.Playback.WiFiQuality": @0,
        @"YTKACE.Preference.Playback.CellularQuality": @0,
        @"YTKACE.Preference.Playback.AirPlayWiFiQuality": @(-1),
        @"YTKACE.Preference.Playback.AirPlayCellularQuality": @(-1),
        @"YTKACE.Preference.Playback.LowPowerQuality": @(-1),
        @"YTKACE.Preference.SponsorBlock.Mode": @0,
        @"YTKACE.Preference.SponsorBlock.SkipAlertSeconds": @4.0,
        @"YTKACE.Preference.SponsorBlock.UnskipAlertSeconds": @4.0,
        @"YTKACE.Preference.Downloads.ClearOnStartup": @NO,
        // Which conversion of the separation model to fetch: off is the
        // lighter one, which is what every device should want. Registered
        // rather than left unwritten, like the switches around it; StemModel
        // reads it straight out of the defaults.
        @"YTKACE.Preference.Downloads.StemModelExact": @NO,
        YTKACEDownloadsExcludedFromBackupKey: @NO,
        @"YTKACE.Preference.Tabs.Hidden.Create": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Music": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Live": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Gaming": @YES,
        @"YTKACE.Preference.Tabs.Hidden.News": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Posts": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Sports": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Learning": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Fashion": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Playlists": @YES,
        @"YTKACE.Preference.Tabs.Hidden.History": @YES,
        @"YTKACE.Preference.Tabs.Hidden.Notifs": @YES,
        @"YTKACE.Preference.Tabs.Hidden.WatchLater": @YES,
        @"YTKACE.Preference.Tabs.Hidden.CustomPlaylist": @YES,
        @"YTKACE.Preference.Tabs.Order": @[@"home", @"shorts", @"subscriptions", @"library", @"ytkace"]
    }];
    if (!hasPlacement && [legacyDownloadButton boolValue]) {
        [YTKACEDefaults() setInteger:1
                              forKey:@"YTKACE.Preference.Downloads.Placement"];
    }
    if ((!hasLeftAction || !hasRightAction) &&
        (legacyBrightnessSide != nil || legacyVolumeSide != nil)) {
        NSInteger brightness = legacyBrightnessSide != nil
            ? [legacyBrightnessSide integerValue] : 2;
        NSInteger volume = legacyVolumeSide != nil
            ? [legacyVolumeSide integerValue] : 2;
        BOOL leftBrightness = brightness == 1;
        BOOL rightBrightness = brightness == 0;
        BOOL leftVolume = volume == 1 || volume == 3;
        BOOL rightVolume = volume == 0 || volume == 3;
        NSInteger leftAction = leftBrightness && leftVolume
            ? 3 : (leftVolume ? 2 : (leftBrightness ? 1 : 0));
        NSInteger rightAction = rightBrightness && rightVolume
            ? 3 : (rightVolume ? 2 : (rightBrightness ? 1 : 0));
        if (!hasLeftAction) {
            [YTKACEDefaults() setInteger:leftAction
                                  forKey:@"YTKACE.Preference.Gestures.LeftAction"];
        }
        if (!hasRightAction) {
            [YTKACEDefaults() setInteger:rightAction
                                   forKey:@"YTKACE.Preference.Gestures.RightAction"];
        }
    }
    [YTKACEDefaults() setBool:YES forKey:YTKACEMasterEnabledKey];
    if ([YTKACEDefaults() objectForKey:@"YTKACE.Preference.Shorts.ProductsHidden"] != nil) {
        if ([YTKACEDefaults() boolForKey:@"YTKACE.Preference.Shorts.ProductsHidden"]) {
            [YTKACEDefaults() setBool:YES
                               forKey:@"YTKACE.Preference.Overlay.ProductsHidden"];
        }
        [YTKACEDefaults() removeObjectForKey:@"YTKACE.Preference.Shorts.ProductsHidden"];
    }
    if ([YTKACEDefaults() boolForKey:@"YTKACE.Preference.Downloads.ClearOnStartup"]) {
        NSDate *lastClear = [YTKACEDefaults() objectForKey:@"YTKACE.Preference.Downloads.LastCacheClear"];
        if (![lastClear isKindOfClass:NSDate.class] ||
            -lastClear.timeIntervalSinceNow >= 86400.0) {
            NSURL *cache = [YTKACEApplicationSupportDirectory()
                URLByAppendingPathComponent:@"Cache"
                                isDirectory:YES];
            [NSFileManager.defaultManager removeItemAtURL:cache error:nil];
            YTKACEPurgeSystemCaches();
            [YTKACEDefaults() setObject:NSDate.date
                                 forKey:@"YTKACE.Preference.Downloads.LastCacheClear"];
        }
    }
    YTKACEPurgeDownloadScratch(NO);
    YTKACEWatchDownloadsBackupExclusion();
}

NSInteger YTKACEDownloadPlacement(void) {
    return [YTKACEDefaults() integerForKey:@"YTKACE.Preference.Downloads.Placement"];
}

BOOL YTKACEDownloadsEnabled(void) {
    return YTKACEDownloadPlacement() != 0;
}

BOOL YTKACEMasterEnabled(void) {
    return YES;
}

BOOL YTKACEFeatureEnabled(NSString *key) {
    if (!YTKACEMasterEnabled() || key.length == 0) {
        return NO;
    }
    return [YTKACEDefaults() boolForKey:key];
}

BOOL YTKACEOLEDActive(UITraitCollection *traits) {
    if (!YTKACEFeatureEnabled(YTKACEOLEDKey)) {
        return NO;
    }
    UITraitCollection *current = traits;
    if (current == nil) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] ||
                scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) {
                    current = window.traitCollection;
                    break;
                }
            }
            if (current != nil) break;
        }
    }
    current = current ?: UIScreen.mainScreen.traitCollection;
    return current.userInterfaceStyle == UIUserInterfaceStyleDark;
}

UIColor *YTKACEInterfaceBackgroundColor(UITraitCollection *traits) {
    if (YTKACEOLEDActive(traits)) return UIColor.blackColor;
    UIUserInterfaceStyle style = traits.userInterfaceStyle;
    if (style == UIUserInterfaceStyleUnspecified) {
        style = UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    }
    return style == UIUserInterfaceStyleDark
        ? [UIColor colorWithWhite:0.075 alpha:1.0]
        : UIColor.whiteColor;
}

UIColor *YTKACEInterfaceSurfaceColor(UITraitCollection *traits) {
    if (YTKACEOLEDActive(traits)) {
        return UIColor.blackColor;
    }
    UIUserInterfaceStyle style = traits.userInterfaceStyle;
    if (style == UIUserInterfaceStyleUnspecified) {
        style = UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    }
    return style == UIUserInterfaceStyleDark
        ? [UIColor colorWithWhite:0.16 alpha:1.0]
        : [UIColor colorWithWhite:0.95 alpha:1.0];
}

BOOL YTKACESponsorBlockEnabled(void) {
    if (!YTKACEMasterEnabled()) {
        return NO;
    }

    return [YTKACEDefaults() boolForKey:YTKACESponsorBlockKey];
}

void YTKACESetPreference(NSString *key, BOOL enabled) {
    if (key.length == 0) {
        return;
    }

    if ([key isEqualToString:YTKACEMasterEnabledKey]) {
        [YTKACEDefaults() setBool:YES forKey:key];
        YTKACEAnnouncePreferenceChange(key);
        return;
    }
    [YTKACEDefaults() setBool:enabled forKey:key];
    YTKACEAnnouncePreferenceChange(key);
}

id YTKACEPreferenceObject(NSString *key) {
    if (key.length == 0) {
        return nil;
    }
    return [YTKACEDefaults() objectForKey:key];
}

void YTKACESetPreferenceObject(NSString *key, id value) {
    if (key.length == 0) {
        return;
    }
    if (value == nil) {
        [YTKACEDefaults() removeObjectForKey:key];
    } else {
        [YTKACEDefaults() setObject:value forKey:key];
    }
    YTKACEAnnouncePreferenceChange(key);
}

static NSString *YTKACERelativeStoragePath(NSURL *URL, NSURL *baseURL) {
    NSString *path = URL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    NSString *base = baseURL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    NSString *prefix = [base stringByAppendingString:@"/"];
    if (![path hasPrefix:prefix]) return nil;
    return [path substringFromIndex:prefix.length];
}

static void YTKACERepairDownloads(NSURL *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *downloads = [root URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    NSArray<NSURL *> *items = [[manager enumeratorAtURL:downloads
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                           options:0 errorHandler:nil] allObjects];
    for (NSURL *source in items) {
        NSNumber *directory = nil;
        [source getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
        if (directory.boolValue) continue;
        NSString *relative = YTKACERelativeStoragePath(source, downloads);
        NSArray<NSString *> *components = relative.pathComponents;
        NSUInteger categoryIndex = NSNotFound;
        NSString *category = nil;
        for (NSUInteger index = 0; index < components.count; index++) {
            for (NSString *candidate in @[@"Video", @"Audio", @"Shorts"]) {
                if ([components[index] caseInsensitiveCompare:candidate] == NSOrderedSame) {
                    categoryIndex = index;
                    category = candidate;
                    break;
                }
            }
            if (categoryIndex != NSNotFound) break;
        }
        if (categoryIndex == NSNotFound || categoryIndex + 1 >= components.count) continue;
        NSURL *target = [downloads URLByAppendingPathComponent:category isDirectory:YES];
        for (NSUInteger index = categoryIndex + 1; index < components.count; index++) {
            target = [target URLByAppendingPathComponent:components[index]];
        }
        if ([source.URLByResolvingSymlinksInPath.path
                isEqualToString:target.URLByResolvingSymlinksInPath.path]) continue;
        [manager createDirectoryAtURL:target.URLByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil];
        if ([manager fileExistsAtPath:target.path]) {
            [manager removeItemAtURL:source error:nil];
        } else {
            [manager moveItemAtURL:source toURL:target error:nil];
        }
    }
    for (NSString *name in @[@"Downloads", @"ownloads"]) {
        [manager removeItemAtURL:[downloads URLByAppendingPathComponent:name isDirectory:YES]
                           error:nil];
    }
}

NSUInteger YTKACEPurgeSystemCaches(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSArray<NSURL *> *roots = [manager URLsForDirectory:NSCachesDirectory
                                             inDomains:NSUserDomainMask];
    NSUInteger freed = 0;
    for (NSURL *root in roots) {
        NSArray<NSURL *> *entries = [manager contentsOfDirectoryAtURL:root
            includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                               options:0 error:nil];
        for (NSURL *entry in entries) {
            NSDirectoryEnumerator *walker = [manager enumeratorAtURL:entry
                includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey]
                                   options:0 errorHandler:nil];
            NSNumber *own = nil;
            [entry getResourceValue:&own forKey:NSURLTotalFileAllocatedSizeKey
                              error:nil];
            freed += own.unsignedIntegerValue;
            for (NSURL *child in walker) {
                NSNumber *size = nil;
                [child getResourceValue:&size
                                 forKey:NSURLTotalFileAllocatedSizeKey error:nil];
                freed += size.unsignedIntegerValue;
            }
            [manager removeItemAtURL:entry error:nil];
        }
    }
    return freed;
}

// Documents/YTKACE, without the move from the old location that the first
// YTKACEApplicationSupportDirectory() call makes.
static NSURL *YTKACEStorageRootURL(void) {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    return [documents URLByAppendingPathComponent:@"YTKACE" isDirectory:YES];
}

NSURL *YTKACEApplicationSupportDirectory(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *directory = YTKACEStorageRootURL();
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *support = [manager URLsForDirectory:NSApplicationSupportDirectory
                                         inDomains:NSUserDomainMask].firstObject;
        NSURL *legacy = [support URLByAppendingPathComponent:@"YTKACE"
                                                  isDirectory:YES];
        BOOL targetExists = [manager fileExistsAtPath:directory.path];
        if (!targetExists && [manager fileExistsAtPath:legacy.path]) {
            [manager moveItemAtURL:legacy toURL:directory error:nil];
        }
        [manager createDirectoryAtURL:directory
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
        if ([manager fileExistsAtPath:legacy.path]) {
            NSDirectoryEnumerator<NSURL *> *items = [manager
                enumeratorAtURL:legacy
     includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                        options:0
                   errorHandler:nil];
            for (NSURL *source in items) {
                NSString *relative = YTKACERelativeStoragePath(source, legacy);
                if (relative.length == 0) continue;
                NSURL *destination = [directory URLByAppendingPathComponent:relative];
                NSNumber *isDirectory = nil;
                [source getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
                if (isDirectory.boolValue) {
                    [manager createDirectoryAtURL:destination
                      withIntermediateDirectories:YES attributes:nil error:nil];
                } else if (![manager fileExistsAtPath:destination.path]) {
                    [manager createDirectoryAtURL:destination.URLByDeletingLastPathComponent
                      withIntermediateDirectories:YES attributes:nil error:nil];
                    [manager moveItemAtURL:source toURL:destination error:nil];
                }
            }
            [manager removeItemAtURL:legacy error:nil];
        }
        YTKACERepairDownloads(directory);
    });
    return directory;
}

// Downloads can be left out of iCloud and computer backups. The flag sits on
// the Downloads folder and covers everything in it; it's set at launch and
// whenever the setting changes, and taken off again when the setting is off.
static void YTKACEApplyDownloadsBackupExclusion(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("YTKACE.BackupExclusion", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{
        const BOOL exclude = [YTKACEDefaults() boolForKey:YTKACEDownloadsExcludedFromBackupKey];
        NSFileManager *manager = NSFileManager.defaultManager;
        NSURL *downloads = [YTKACEStorageRootURL() URLByAppendingPathComponent:@"Downloads"
                                                                   isDirectory:YES];
        if (exclude) {
            [manager createDirectoryAtURL:downloads withIntermediateDirectories:YES
                               attributes:nil error:nil];
        } else if (![manager fileExistsAtPath:downloads.path]) {
            return;
        }
        NSNumber *current = nil;
        [downloads getResourceValue:&current forKey:NSURLIsExcludedFromBackupKey error:nil];
        if (current != nil && current.boolValue == exclude) return;
        NSError *error = nil;
        if ([downloads setResourceValue:@(exclude) forKey:NSURLIsExcludedFromBackupKey
                                  error:&error]) {
            YTKACEDownloadLog(@"backup", @"downloads excluded from backup=%d", exclude);
        } else {
            YTKACEDownloadLog(@"backup", @"backup exclusion failed error=%@",
                error.localizedDescription ?: @"unknown");
        }
    });
}

static void YTKACEWatchDownloadsBackupExclusion(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:YTKACEPreferencesDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            if ([note.userInfo[@"key"] isEqual:YTKACEDownloadsExcludedFromBackupKey]) {
                YTKACEApplyDownloadsBackupExclusion();
            }
        }];
    });
    YTKACEApplyDownloadsBackupExclusion();
}
