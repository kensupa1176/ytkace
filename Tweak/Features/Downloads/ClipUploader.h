#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// "1:23", "01:02:03" or plain seconds; -1 when it can't be read.
FOUNDATION_EXPORT NSTimeInterval YTKACEParseClipTime(NSString *text);
FOUNDATION_EXPORT NSString *YTKACEClipTimeText(NSTimeInterval seconds);

// Uploads a clip to the signed-in account's channel with the title,
// description and privacy set in Downloads. info: title, author, videoID,
// start, end. The file is removed afterwards when deleteWhenDone.
FOUNDATION_EXPORT void YTKACEUploadClip(NSURL *file, NSDictionary *info, BOOL deleteWhenDone);
FOUNDATION_EXPORT BOOL YTKACEClipUploadsActive(void);
// The retry button of a failed post's card: posts the clip again. NO when
// identifier isn't a post's, so it's retried as a download instead.
FOUNDATION_EXPORT BOOL YTKACERetryClipUpload(NSString *identifier);

NS_ASSUME_NONNULL_END
