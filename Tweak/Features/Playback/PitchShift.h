#import <AVFoundation/AVFoundation.h>

// Pitch: moves the sound up or down in semitones while the speed stays, for
// YouTube's player and the library's. With "pitch follows speed" on, a faster
// speed also sounds higher (varispeed), as sped-up songs do. Shorts are left
// out of both.

FOUNDATION_EXPORT NSString *const YTKACEPitchButtonKey;        // BOOL, the − value + overlay buttons
FOUNDATION_EXPORT NSString *const YTKACEPitchSemitonesKey;     // double, YouTube's pitch
FOUNDATION_EXPORT NSString *const YTKACEPitchFollowsSpeedKey;  // BOOL, varispeed for YouTube and the library
FOUNDATION_EXPORT NSString *const YTKACELibraryPitchKey;       // double, the downloaded-files player's pitch
FOUNDATION_EXPORT NSString *const YTKACEDownloadPitchKey;      // NSInteger, 0 off, 1 same as playback
// Posted on the main queue after YouTube's or the library's pitch, or the
// follows-speed mode, changes.
FOUNDATION_EXPORT NSString *const YTKACEPitchDidChangeNotification;

// -12...+12, in steps of 0.1; anything else (NaN too) is brought into range.
double YTKACEClampPitch(double semitones);
// "+2", "−1.5" (U+2212 minus), "0".
NSString *YTKACEPitchText(double semitones);
// The choices offered in sheets, low to high, 0 included.
NSArray<NSNumber *> *YTKACEPitchPresets(void);

// Playing slower lowers the sound by itself and playing faster raises it. The
// speed that is left to do that because it helps a pitch of `semitones` along:
// `speed`, or 1 when the sound is stretched to it instead.
double YTKACEPitchSharedSpeed(double semitones, double speed);

// YouTube's own player. Setting saves the value, applies it at once (the
// audio already queued is replaced) and posts the notification.
double YTKACEYouTubePitch(void);
void YTKACESetYouTubePitch(double semitones);
BOOL YTKACEPitchFollowsSpeed(void);
void YTKACESetPitchFollowsSpeed(BOOL follows);
void YTKACEInstallPitchHooks(void);

// YES for the YTPlayerViewController that plays Shorts. Shorts have no pitch
// buttons, so they always play as uploaded.
BOOL YTKACEPitchSkipsPlayer(id player);

// Makes the seconds of audio YouTube's renderer already holds over again, for
// anything else that changes what the decoded PCM should sound like (the
// clipping guard moving a boost into it). A short wait first, so a dial being
// dragged costs one seek; safe from any thread.
void YTKACEPitchRequeueAudioSoon(void);

// The tweak's own AVPlayer items (downloaded files, the PiP fallback). Shifts
// the item's sound by `semitones`, and sets the varispeed algorithm while pitch
// follows speed. Call it once the item exists; calling it again on the same
// item just changes the amount.
void YTKACEApplyPitchToPlayerItem(AVPlayerItem *item, double semitones);
// The same for an item whose speed is known, so the speed can take over its
// share of the pitch. Call it again when the speed changes.
void YTKACEApplyPitchToPlayerItemAtSpeed(AVPlayerItem *item, double semitones, double speed);
