#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// "1:23", "01:02:03" or plain seconds; -1 when it can't be read.
FOUNDATION_EXPORT NSTimeInterval YTKACEParseClipTime(NSString *text);
FOUNDATION_EXPORT NSString *YTKACEClipTimeText(NSTimeInterval seconds);

// Cuts start..end out of a downloaded video or audio file, next to it.
FOUNDATION_EXPORT void YTKACETrimMedia(NSURL *source, NSTimeInterval start, NSTimeInterval end,
                                       NSString *extension, void (^progress)(double fraction),
                                       void (^completion)(NSURL *_Nullable trimmed, NSError *_Nullable error));

// Uploads a clip to the signed-in account's channel with the title,
// description and privacy set in Downloads. info: title, author, videoID,
// start, end. The file is removed afterwards when deleteWhenDone.
FOUNDATION_EXPORT void YTKACEUploadClip(NSURL *file, NSDictionary *info, BOOL deleteWhenDone);
FOUNDATION_EXPORT BOOL YTKACEClipUploadsActive(void);

NS_ASSUME_NONNULL_END
