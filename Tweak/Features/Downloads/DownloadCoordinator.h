#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "StemSeparator.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT UIImage *YTKACEDownloadGlyphImage(void);

FOUNDATION_EXPORT void YTKACESaveVideoToPhotosFile(
    NSURL *url, void (^_Nullable completion)(BOOL success, NSError *_Nullable error));
// `date` becomes the video's date in Photos, so a playlist keeps its order.
FOUNDATION_EXPORT void YTKACESaveVideoToPhotosFileWithDate(
    NSURL *url, NSDate *_Nullable date,
    void (^_Nullable completion)(BOOL success, NSError *_Nullable error));

// Shows the playlist download menu (download all or select videos, then
// quality) for a list of videos; items need a "videoId" key.
FOUNDATION_EXPORT void YTKACEPresentVideoListDownloadMenu(
    NSArray<NSDictionary *> *items, NSString *title, UIView *_Nullable source);

// How a download queued from code ended. NoStorage: it wasn't started, as
// there isn't room for it.
typedef NS_ENUM(NSInteger, YTKACEDownloadOutcome) {
    YTKACEDownloadOutcomeSaved,
    YTKACEDownloadOutcomeFailed,
    YTKACEDownloadOutcomeCancelled,
    YTKACEDownloadOutcomeNoStorage
};
typedef void (^YTKACEDownloadResultHandler)(YTKACEDownloadOutcome outcome);

@interface YTKACEDownloadCoordinator : NSObject
+ (instancetype)sharedCoordinator;
// The video the open menu is for, and the download it starts. What the player
// goes on to is livePlayerResponse, or autoplay behind a menu that asks for a
// quality would change what is downloaded.
@property(nonatomic, strong, nullable) id playerResponse;
@property(nonatomic, strong, nullable) id livePlayerResponse;
- (void)showDownloadMenu;
- (void)showDownloadMenuFromButton:(nullable UIButton *)button;
- (void)showShortsDownloadMenuFromView:(UIView *)sourceView;
// `shorts`: the video is a Short, which plays without the pitch.
- (void)showDownloadMenuForResponse:(id)response
                         sourceView:(nullable UIView *)sourceView
                             shorts:(BOOL)shorts;
// The downloads under way, without those that have come down and are having
// their voice taken out.
- (NSUInteger)activeJobCount;
// The same as tapping cancel on each download.
- (void)cancelAllJobs;
// The ones that go in a playlist's folder (its name on disk; `category` is
// "Video" or "Audio").
- (BOOL)isDownloadingIntoFolder:(NSString *)folder category:(NSString *)category;
- (void)cancelJobsInFolder:(NSString *)folder category:(NSString *)category;
// Closes the cards of those of its downloads of `videoIDs` that failed.
- (void)dropFailedJobsInFolder:(NSString *)folder category:(NSString *)category
                      videoIDs:(NSSet<NSString *> *)videoIDs;
// What a playlist's download was started with, which tells it from the others;
// nil for a single one.
- (nullable NSDate *)orderBaseOfJob:(NSString *)identifier;
// Whether whatever queued it is still to hear how it ends: a playlist's
// download, but not one that is tried again from its card.
- (BOOL)jobReportsBack:(NSString *)identifier;
- (void)cancelJobsWithOrderBase:(NSDate *)orderBase;
- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                      savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile;
- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(nullable NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(nullable NSDate *)orderBase;
// Download a Range when clipEnd is after clipStart (seconds).
- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(nullable NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(nullable NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd;
// The same, with `result` called once when the download ends (on the
// thread that ended it).
- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(nullable NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(nullable NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd
                            result:(nullable YTKACEDownloadResultHandler)result;
// The same, saved with Pitch: audioEffect is {"semitones", "speed"} as the
// download menu sets it, nil for none. `clipPost` posts the range to YouTube
// once it's saved, with the title and privacy the range sheet picked (its
// "postTitle" and "privacy"), nil to only save it. `stemKind` keeps one part of
// the sound (a YTKACEStemKind), nil for all of it. `category` is where a video
// is kept, "Shorts" for a Short, nil for Video; sound goes to Audio.
// `qualityLabel` is the very quality to take when the video has it, as two can
// have the same number (1080p60 and 1080p60 HDR); nil goes by the number alone.
- (BOOL)enqueueDownloadForResponse:(id)response
                           quality:(NSInteger)quality
                         audioOnly:(BOOL)audioOnly
                     savesToPhotos:(BOOL)savesToPhotos
                        sharesFile:(BOOL)sharesFile
                            folder:(nullable NSString *)folder
                       folderIndex:(NSInteger)folderIndex
                         orderBase:(nullable NSDate *)orderBase
                         clipStart:(NSTimeInterval)clipStart
                           clipEnd:(NSTimeInterval)clipEnd
                            result:(nullable YTKACEDownloadResultHandler)result
                       audioEffect:(nullable NSDictionary *)audioEffect
                          stemKind:(nullable NSNumber *)stemKind
                          clipPost:(nullable NSDictionary *)clipPost
                          category:(nullable NSString *)category
                      qualityLabel:(nullable NSString *)qualityLabel;
// Writes one part of a file that is already in the library — the drums, the
// bass, what is left of the band, the voice, or everything but the voice —
// next to it as "<name> [Backing].m4a", or in Audio for a video that isn't in
// a playlist's folder. The work is shown on the usual download card, whose
// cancel stops it, and the library is told to reload itself when the file is
// there. One song is done at a time and the others wait. NO when it can't be
// done at all, before iOS 17.
- (BOOL)separateStemForURL:(NSURL *)url kind:(YTKACEStemKind)kind;
- (void)beginBatchSharing;
- (void)flushBatchSharingFromView:(nullable UIView *)sourceView;
// The same without the sheet, for a playlist that was stopped.
- (void)endBatchSharing;
- (void)resolvePlaylistDestinationFromView:(nullable UIView *)sourceView
                                 audioOnly:(BOOL)audioOnly
                                      then:(void (^)(BOOL savesToPhotos,
                                                     BOOL sharesFile))handler;
- (NSDictionary *)nativeSheetAction:(NSString *)title
                               icon:(NSString *)icon
                            handler:(dispatch_block_t)handler;
- (void)presentPlaylistSheetWithTitle:(nullable NSString *)title
                             subtitle:(nullable NSString *)subtitle
                           sourceView:(nullable UIView *)sourceView
                              actions:(NSArray<NSDictionary *> *)actions;
@end

NS_ASSUME_NONNULL_END
