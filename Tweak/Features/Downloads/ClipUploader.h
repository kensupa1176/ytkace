#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// "1:23", "01:02:03" or plain seconds; -1 when it can't be read.
FOUNDATION_EXPORT NSTimeInterval YTKACEParseClipTime(NSString *text);
FOUNDATION_EXPORT NSString *YTKACEClipTimeText(NSTimeInterval seconds);

// Uploads a clip to the signed-in account's channel. info: title, author,
// videoID, start, end, and what the range sheet picked for this one post:
// postTitle, and privacy (0 private, 1 unlisted, 2 public). Without those, and
// for the description, what Downloads has set is used. The file is the post's
// own, and is removed once nothing needs it any more.
FOUNDATION_EXPORT void YTKACEUploadClip(NSURL *file, NSDictionary *info);
// The title a clip gets on its own: the one set in Downloads, filled in from
// the same info.
FOUNDATION_EXPORT NSString *YTKACEClipAutomaticTitle(NSDictionary *info);
// The part of that title that says the range, "0:10〜0:40". Nil when the one set
// in Downloads doesn't have both times.
FOUNDATION_EXPORT NSString *_Nullable YTKACEClipTitleRange(NSDictionary *info);
// The privacy set in Downloads.
FOUNDATION_EXPORT NSInteger YTKACEClipDefaultPrivacy(void);
FOUNDATION_EXPORT BOOL YTKACEClipUploadsActive(void);
// The retry button of a failed post's card: posts the clip again. NO when
// identifier isn't a post's, so it's retried as a download instead.
FOUNDATION_EXPORT BOOL YTKACERetryClipUpload(NSString *identifier);
// The cancel button of a post's card: nothing more is sent for it. Once
// YouTube has been asked to make the video it can't be taken back, and the
// post goes through. NO when identifier isn't a post's.
FOUNDATION_EXPORT BOOL YTKACECancelClipUpload(NSString *identifier);
FOUNDATION_EXPORT void YTKACECancelClipUploads(void);
// Says why there is no post, in a dialog that stays until it's closed, once
// YouTube is on the screen. For what comes before a post too: the download of
// its range.
FOUNDATION_EXPORT void YTKACESayAboutPost(NSString *title, NSString *_Nullable message);

NS_ASSUME_NONNULL_END
