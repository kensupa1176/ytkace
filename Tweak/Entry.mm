#import "YTKACE.h"
#import "Features/Downloads/SABRDownloader.h"
#import "Features/Downloads/DownloadLog.h"
#import "Features/SponsorBlock/DeArrow.h"
#import "Features/Playback/YouTubeVolume.h"
#import "Features/Playback/PitchShift.h"
#import "Features/Playback/PitchControls.h"
#import "Features/Playback/EffectsMenu.h"
#import "Runtime/Preferences.h"

#import <UIKit/UIKit.h>

#ifndef YTKACE_COMBINED_SABR
#define YTKACE_COMBINED_SABR 0
#endif

NSString * const YTKACEVersion = @YTKACE_VERSION_STRING;
#ifndef YTKACE_BUILD_STRING
#define YTKACE_BUILD_STRING "dev"
#endif
NSString * const YTKACEBuild = @YTKACE_BUILD_STRING;

static void YTKACEInstallModules(void) {
    YTKACEInstallSideloadCompatibilityHooks();
    YTKACEInstallCastCompatibilityHooks();
    YTKACEInstallAdsHooks();
    YTKACEInstallPromoHooks();
    YTKACEInstallSponsorBlockHooks();
    YTKACEInstallDeArrow();
    YTKACEInstallOLEDHooks();
    YTKACEInstallCustomFontHooks();
    YTKACEInstallColorThemeHooks();
    YTKACEInstallStartupHooks();
    YTKACEInstallPremiumLogoHooks();
    YTKACEInstallBackgroundPlaybackHooks();
    YTKACEInstallSpeedHooks();
    YTKACEInstallLoopHooks();
    YTKACEInstallQualityButtonHooks();
    YTKACEInstallFullscreenHooks();
    YTKACEInstallPreviousNextSeekHooks();
    YTKACEInstallSponsorMenu();
    YTKACEInstallLinkCleaningHooks();
    YTKACEInstallHapticHooks();
    YTKACEInstallAutoplayHooks();
    YTKACEInstallCaptionHooks();
    YTKACEInstallAirPlayCaptionHooks();
    YTKACEInstallTranscriptHooks();
    YTKACEInstallSleepTimerHooks();
    YTKACEInstallPiPHooks();
    YTKACEInstallPlaybackFixHooks();
    YTKACEInstallDownloadHooks();
    YTKACESABRRestoreSeed();
    YTKACERestorePlayerRequest();
    YTKACEInstallPlaylistDownloaderHooks();
    YTKACEInstallFeedDownloadHooks();
    YTKACEInstallQueueHooks();
    YTKACEInstallPlayerActionButtons();
    YTKACEInstallBackgroundDownloads();
    YTKACEInstallLiveActivities();
    YTKACEInstallDownloadControls();
    YTKACEInstallClassicMiniplayer();
    YTKACEInstallDownloadDetails();
    YTKACEInstallDownloadResume();
    YTKACEInstallGlobalDownloadMiniPlayer();
    YTKACEInstallDoubleTapHooks();
    YTKACEInstallVideoZoomHooks();
    YTKACEInstallShortsLimitHooks();
    YTKACEInstallShortsStartupHooks();
    YTKACEInstallShortsPinchHooks();
    YTKACEInstallShortsPiPHooks();
    YTKACEInstallProgressBarHooks();
    YTKACEInstallStreamingHooks();
    YTKACEInstallHLSPlaybackHooks();
    YTKACEInstallShortsHooks();
    YTKACEInstallShortsFeedFilterHooks();
    YTKACEInstallTabBarHooks();
    YTKACEInstallDuoTabBarHooks();
    YTKACEInstallDuoDeskPlayerHooks();
    YTKACEInstallChapterHooks();
    YTKACEInstallDuoStatusBarHooks();
    YTKACEInstallNavigationBehaviorHooks();
    YTKACEInstallPlayerGestureHooks();
    YTKACEInstallYouTubeVolumeHooks();
    YTKACEInstallPitchHooks();
    YTKACEInstallPitchControls();
    YTKACEInstallEffectsControls();
    YTKACEInstallOverlayVisibilityHooks();
    YTKACEInstallContentVisibilityHooks();
    YTKACEInstallNavigationVisibilityHooks();
    YTKACEInstallMiscellaneousHooks();
    YTKACEInstallCopyCommentHooks();
    YTKACEInstallProfilePictureHooks();
    YTKACEInstallPostImageSaverHooks();
    YTKACEInstallNativeShareHooks();
    YTKACEInstallReturnDislikeHooks();
    YTKACEInstallSettingsEntryHooks();
    YTKACEInstallNativeSettingsHooks();
    YTKACEInstallBackgroundImageHooks();
}

__attribute__((constructor))
static void YTKACEEntryPoint(void) {
    @autoreleasepool {
        YTKACEOpenDownloadLog([NSString stringWithFormat:@"%@ (%@)", YTKACEVersion, YTKACEBuild]);
        YTKACERegisterDefaults();
        YTKACEScheduleFirstLaunch();
        YTKACEInstallModules();
    }
}
