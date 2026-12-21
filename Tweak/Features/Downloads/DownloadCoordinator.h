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
@property(nonatomic, strong, nullable) id playerResponse;
- (void)showDownloadMenu;
- (void)showDownloadMenuFromButton:(nullable UIButton *)button;
- (void)showShortsDownloadMenuFromView:(UIView *)sourceView;
- (void)showDownloadMenuForResponse:(id)response
                        sourceView:(nullable UIView *)sourceView;
- (NSUInteger)activeJobCount;
// The same as tapping cancel on each download.
- (void)cancelAllJobs;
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
// download menu sets it, nil for none.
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
                       audioEffect:(nullable NSDictionary *)audioEffect;
// Writes one part of a file that is already in the library — the drums, the
// bass, what is left of the band, the voice, or everything but the voice —
// next to it as "<name> [Backing].m4a". The work is shown on the usual
// download card, whose cancel stops it, and the library is told to reload
// itself when the file is there. NO when it didn't start: iOS 15, or another
// song is still being separated (only one runs at a time, as the model is
// large and this lives inside YouTube's own process).
- (BOOL)separateStemForURL:(NSURL *)url kind:(YTKACEStemKind)kind;
// YES while a song is being separated.
- (BOOL)isSeparatingStem;
- (void)beginBatchSharing;
- (void)flushBatchSharingFromView:(nullable UIView *)sourceView;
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
