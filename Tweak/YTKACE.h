#import <Foundation/Foundation.h>

@class UIView;
@class CALayer;
@class UIImage;
@class UIColor;

NS_ASSUME_NONNULL_BEGIN

void YTKACERouteSpeedMenuItem(id _Nullable renderers, id _Nullable actions, UIView *_Nullable view, id _Nullable responder);

FOUNDATION_EXPORT NSString * const YTKACEVersion;
// The build's time (Japan) and commit, to tell builds apart.
FOUNDATION_EXPORT NSString * const YTKACEBuild;

void YTKACEInstallAdsHooks(void);
NSArray *YTKACEFilterAdSections(NSArray *sections);
void YTKACEInstallPromoHooks(void);
void YTKACEInstallSponsorBlockHooks(void);
void YTKACEInstallDownloadHooks(void);
void YTKACEInstallQueueHooks(void);
void YTKACEQueuePrepareMenuRenderers(id _Nullable renderers);
void YTKACEQueueWrapMenuActions(id _Nullable renderers, id _Nullable actions);
NSAttributedString *_Nullable YTKACEQueuePremiumText(NSAttributedString *_Nullable value);
BOOL YTKACEQueueHasItems(void);
BOOL YTKACEQueueOwnsCurrentVideo(void);
NSString * _Nullable YTKACELastVideoID(void);
void YTKACEInstallGlobalDownloadMiniPlayer(void);
// Closes YouTube's floating miniplayer (as its X does) when it's showing, so
// downloaded media that starts playing has the miniplayer spot to itself.
void YTKACECloseYouTubeMiniplayer(void);
// YouTube's watch page is open full size.
BOOL YTKACEYouTubeWatchExpanded(void);
// The video fills the screen.
BOOL YTKACEYouTubeWatchFullscreen(void);
// Shorts are on the screen, wherever they were opened from.
BOOL YTKACEShortsVisible(void);
void YTKACEInstallOLEDHooks(void);
void YTKACEInstallBackgroundImageHooks(void);
void YTKACEInstallCustomFontHooks(void);
NSInteger YTKACELaunchAnimationStyle(void);
void YTKACEBeginLaunchAnimation(void);
void YTKACEPreviewLaunchAnimation(void);
void YTKACEInstallPlayerActionButtons(void);
void YTKACEInstallBackgroundDownloads(void);
// A playlist download keeps going between videos; downloads stay awake.
void YTKACESetPlaylistDownloadRunning(BOOL running);
// It waits for a connection. For a while it's kept going in the background
// even so; after that it goes on when YouTube is opened.
void YTKACESetPlaylistDownloadHeld(BOOL held);
BOOL YTKACEPlaylistDownloadIsHeld(void);
// That while is over.
BOOL YTKACEPlaylistDownloadIsLetGo(void);
BOOL YTKACEPlaylistDownloadIsRunning(void);
// Single downloads left from an earlier launch are being started one by one,
// and whether they wait for a connection.
BOOL YTKACEResumingDownloads(void);
BOOL YTKACEResumedDownloadIsHeld(void);
// Ends the playlist queue for good: no next video, nothing left to resume.
void YTKACEStopPlaylistDownload(void);
// Only the playlist that is downloading; the ones waiting come next.
void YTKACEStopCurrentPlaylist(void);
// Whether a card is for one of its videos.
BOOL YTKACEJobIsFromPlaylist(NSString *identifier);
// Pause, resume and stop, from the Live Activity's buttons.
void YTKACEInstallDownloadControls(void);
void YTKACEInstallClassicMiniplayer(void);
void YTKACEToggleShortsPiP(id _Nullable player);
// The account and channel YouTube is using, for YouTube requests YTKACE makes
// itself: "authorization" (that header's value), "accountID" (what YouTube's own
// services take for it) and, for a channel that isn't the account's own,
// "pageID" and "user" (what the request's context takes as its user). Nil when
// nobody is signed in. Not on the main thread: it may have to wait for the
// sign-in to be renewed.
NSDictionary<NSString *, id> *_Nullable YTKACEAccountCredentials(void);
void YTKACESignRequest(NSMutableURLRequest *request, NSDictionary<NSString *, id> *_Nullable account);
// What that channel is called, when it's known.
NSString *_Nullable YTKACEAccountName(void);
// What tells it from any other; the credentials have it as "key".
NSString *_Nullable YTKACEAccountKey(void);
// YouTube is being used signed out, or in incognito.
BOOL YTKACEAccountSignedOut(void);
// The download in progress and the queue: current (job), batch, done, total,
// progress, overall, paused, left (seconds, -1 when unknown), name, begun.
NSDictionary *YTKACEDownloadOverview(void);
// The playlist being downloaded and the index of the video it is on.
NSArray<NSDictionary *> *_Nullable YTKACECurrentPlaylistQueue(NSUInteger *_Nullable index);
// NO while it still waits for a download from before it.
BOOL YTKACECurrentPlaylistHasBegun(void);
// The playlists waiting behind it, each with its "folder" and "items".
NSArray<NSDictionary *> *YTKACEWaitingPlaylists(void);
void YTKACEInstallDownloadDetails(void);
void YTKACEPresentDownloadDetails(void);
// Takes the download Live Activity down after everything was stopped.
void YTKACELiveActivityDownloadsStopped(void);
void YTKACEInstallColorThemeHooks(void);
void YTKACEInstallLiveActivities(void);
// A playlist download's name and place, for the Live Activity.
void YTKACELiveActivityBatch(NSString *_Nullable name, NSUInteger done, NSUInteger total, BOOL active);
void YTKACEInstallDownloadResume(void);
// Starts a sample Live Activity and says how it went.
NSString *YTKACELiveActivityTestMessage(void);
void YTKACERememberPendingDownload(NSString *identifier, NSDictionary *entry);
void YTKACEPrunePendingDownloads(NSSet<NSString *> *active);
void YTKACEInstallStartupHooks(void);
void YTKACEInstallPremiumLogoHooks(void);
void YTKACEInstallBackgroundPlaybackHooks(void);
void YTKACEInstallPiPHooks(void);
void YTKACEInstallSpeedHooks(void);
double YTKACEStartPlaybackRate(void);
// A video or Short was made the one that plays.
void YTKACESpeedVideoActivated(id player);
// Videos start at the last speed, which has to be followed for that.
BOOL YTKACESpeedStartsAtLast(void);
UIImage *YTKACESpeedButtonImage(BOOL plus);
void YTKACEInstallLoopHooks(void);
void YTKACEInstallQualityButtonHooks(void);
void YTKACEInstallFullscreenHooks(void);
void YTKACEInstallPreviousNextSeekHooks(void);
NSInteger YTKACEPreviousNextSeekSeconds(void);
void YTKACEInstallSponsorMenu(void);
void YTKACEInstallLinkCleaningHooks(void);
void YTKACEInstallHapticHooks(void);
void YTKACEInstallAutoplayHooks(void);
void YTKACEOpenPausedVideoActivated(id player);
void YTKACEFullscreenVideoActivated(id player);
BOOL YTKACEQueueVideoIsLive(NSString * _Nullable videoID, id _Nullable player);
void YTKACEInstallCaptionHooks(void);
void YTKACEInstallAirPlayCaptionHooks(void);
void YTKACEInstallTranscriptHooks(void);
NSArray<NSDictionary *> *_Nullable YTKACEParseCaptionCues(NSData *data);
NSArray *_Nullable YTKACECaptionTracksForResponse(id playerResponse);
NSArray<NSDictionary *> *_Nullable YTKACECaptionChoicesForResponse(id playerResponse);
NSString *YTKACECaptionTrackLabel(id track);
NSString *_Nullable YTKACECaptionTrackLanguage(id track);
NSURL *_Nullable YTKACECaptionTrackURL(id track);
void YTKACEFetchCuesForURL(NSURL *_Nullable url,
                           void (^completion)(NSArray<NSDictionary *> *_Nullable cues));
void YTKACEFetchCaptionCues(id playerResponse,
                            void (^completion)(NSArray<NSDictionary *> *_Nullable cues,
                                               NSString *_Nullable language));
void YTKACECaptionsSnapshot(id player);
void YTKACECaptionsRestore(id player);
void YTKACEApplyPreferredCaptionLanguage(id player);
NSInteger YTKACECaptionsMode(void);
void YTKACEInstallSleepTimerHooks(void);
void YTKACEInstallDoubleTapHooks(void);
void YTKACEInstallVideoZoomHooks(void);
void YTKACEPauseYouTubePlayer(void);
void YTKACEConfigureTapToSeek(UIView *view);
void YTKACEInstallShortsLimitHooks(void);
void YTKACEInstallShortsStartupHooks(void);
void YTKACEInstallShortsPinchHooks(void);
void YTKACEInstallShortsPiPHooks(void);
void YTKACESetShortsOverlayFullscreen(UIView *overlay, BOOL fullscreen);
void YTKACESetShortsElementsFullscreen(UIView *container, BOOL fullscreen);
UIView *YTKACEShortsContainerForView(UIView *view, UIView *fallbackRoot);
BOOL YTKACEShortsNewFullscreenActive(void);
void YTKACERegisterFadedShortsContainer(UIView *container);
void YTKACEFadeShortsElement(UIView *element);
BOOL YTKACEShortsPivotShowBlocked(void);
void YTKACESetShortsNewFullscreen(UIView *_Nullable container, BOOL fullscreen);
BOOL YTKACEShortsLimitReached(void);
BOOL YTKACEPlayerIsShorts(id player);
// What a YTPlayerViewController was made for: "com.google.youtube.youtube.watch"
// for videos and "com.google.youtube.reel.watch" for Shorts; the feed's previews
// and voice replies have other names. nil when it can't be read.
NSString *_Nullable YTKACEPlayerPurpose(id _Nullable player);
// Made for one of the first two, or for something that can't be read.
BOOL YTKACEPlayerIsWatched(id _Nullable player);
NSInteger YTKACERealUserInterfaceIdiom(void);
void YTKACEInstallProgressBarHooks(void);
void YTKACEApplyProgressStyleToBar(UIView *bar);
void YTKACEStyleProgressLayer(CALayer *layer, CGFloat trackWidth);
UIImage *YTKACEProgressFillImage(CGFloat width, CGFloat height);
UIColor *YTKACEProgressScrubberTint(void);
void YTKACEInstallStreamingHooks(void);
void YTKACEInstallHLSPlaybackHooks(void);
NSInteger YTKACEPlaybackFixMode(void);
id _Nullable YTKACEHLSOriginalResponse(NSString * _Nullable videoID);
BOOL YTKACEHLSBeginFallback(NSString * _Nullable videoID, void (^ _Nonnull ready)(BOOL available));
void YTKACEInstallShortsHooks(void);
void YTKACEInstallShortsFeedFilterHooks(void);
void YTKACEInstallSideloadCompatibilityHooks(void);
void YTKACEInstallCastCompatibilityHooks(void);
void YTKACEStartCastDiscovery(void);
void YTKACEInstallTabBarHooks(void);
void YTKACEInstallDuoTabBarHooks(void);
void YTKACEInstallDuoDeskPlayerHooks(void);
void YTKACEInstallDuoDeskPanelHooks(void);
// Chapters, for Download a Range: {start, end, title} of the video that is
// `total` seconds long, or nil without chapters.
void YTKACEInstallChapterHooks(void);
NSArray<NSDictionary *> *_Nullable YTKACEVideoChapters(double total);
// The laptop panel below the crease (CGRectNull for the crease hides it).
void YTKACEDuoDeskPanelUpdate(UIView *player, CGRect fold);
// Crops the laptop layout's picture to fill the half above the crease.
extern NSString * const YTKACEDuoDeskFillKey;
void YTKACEInstallDuoStatusBarHooks(void);
void YTKACERefreshPivotBarBackground(void);
BOOL YTKACELiquidGlassAvailable(void);
NSInteger YTKACETabBarGlassMode(void);
BOOL YTKACETabBarOwnGlass(void);
NSInteger YTKACEFrostedTabBarMode(void);
void YTKACEApplyTopNavigationGlass(UIView *container);
UIView *YTKACEMakeSettingsGlass(void);
void YTKACEInstallNavigationBehaviorHooks(void);
void YTKACEInstallPlayerGestureHooks(void);
void YTKACEInstallSettingsEntryHooks(void);
void YTKACEInstallNativeSettingsHooks(void);
void YTKACEInstallOverlayVisibilityHooks(void);
void YTKACEInstallContentVisibilityHooks(void);
void YTKACEInstallNavigationVisibilityHooks(void);
void YTKACEInstallMiscellaneousHooks(void);
void YTKACEInstallCopyCommentHooks(void);
void YTKACEInstallProfilePictureHooks(void);
void YTKACEInstallPostImageSaverHooks(void);
void YTKACEInstallPlaylistDownloaderHooks(void);
BOOL YTKACEProductIdentifierMatches(NSString * _Nullable identifier);
BOOL YTKACEViewIsInsidePlayerOverlay(UIView *view);
void YTKACEHideProductSubtree(UIView *view);
BOOL YTKACEProductOverlayMatches(id overlay);
NSAttributedString * _Nullable YTKACESubtitleWithoutProductCount(id _Nullable node,
    NSAttributedString * _Nullable text);
void YTKACEInstallNativeShareHooks(void);
void YTKACEReturnDislikeConsiderView(UIView *view);
NSAttributedString *YTKACEDislikeMetaText(id node, NSAttributedString *value);
void YTKACEInstallReturnDislikeHooks(void);
void YTKACEProfileConsiderDisplayView(UIView *view, id node);
void YTKACEScheduleFirstLaunch(void);

NS_ASSUME_NONNULL_END
void YTKACEInstallPlaybackFixHooks(void);
BOOL YTKACEShouldBlockPlaybackHeartbeat(NSURL * _Nullable URL);
NSDictionary<NSString *, NSString *> * _Nullable YTKACESolveChallenges(NSString * _Nullable playerID,
    NSString * _Nullable playerJS, NSString * _Nonnull type, NSArray<NSString *> * _Nonnull challenges);
NSData * _Nonnull YTKACETVClientInfo(void);
NSDictionary<NSString *, NSString *> * _Nonnull YTKACETVHeaders(NSString * _Nullable visitor);
void YTKACETVFetchPlayerResponse(NSString * _Nonnull videoID,
    void (^ _Nonnull completion)(id _Nullable response, NSString * _Nullable visitor, NSError * _Nullable error));
NSString * _Nonnull YTKACESolveURLParameterN(NSString * _Nullable playerID, NSString * _Nullable playerJS,
    NSString * _Nonnull URLString);
