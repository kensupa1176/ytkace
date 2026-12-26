#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT void YTKACEDownloadLog(NSString *identifier,
                                         NSString *format, ...)
    NS_FORMAT_FUNCTION(2, 3);
FOUNDATION_EXPORT BOOL YTKACEDebugLogsEnabled(void);
FOUNDATION_EXPORT void YTKACESetDebugLogsEnabled(BOOL enabled);
FOUNDATION_EXPORT void YTKACEDebugLogWrite(NSString *identifier,
                                           NSString *format, ...)
    NS_FORMAT_FUNCTION(2, 3);
// Once, as the app starts. The end of what was there stays, under a line that
// says what this is and what it runs on: when iOS stops the app, the last thing
// it did is only there.
FOUNDATION_EXPORT void YTKACEOpenDownloadLog(NSString *version);
// Lines are written half a second late; this waits until they are.
FOUNDATION_EXPORT void YTKACEFlushDownloadLog(void);
FOUNDATION_EXPORT NSString *YTKACEDownloadLogContents(void);
FOUNDATION_EXPORT void YTKACEClearDownloadLog(void);

NS_ASSUME_NONNULL_END

// Debug lines cost nothing while debug logging is off: the check comes first,
// so the message and its arguments are never built.
#define YTKACEDebugLog(identifier, ...) \
    do { \
        if (YTKACEDebugLogsEnabled()) YTKACEDebugLogWrite(identifier, __VA_ARGS__); \
    } while (0)
