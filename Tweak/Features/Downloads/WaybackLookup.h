#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// What the Internet Archive's Wayback Machine kept about a YouTube video that
// is now private or deleted: the title, channel, description and thumbnail
// from an archived copy of its watch page. Only public archives are read
// (archive.org and web.archive.org, never YouTube or i.ytimg.com), and only
// that information: never the video itself.

// `completion` runs on the main queue: nil when nothing usable was archived,
// else a dictionary with any of
//   "title", "channel": NSString
//   "description": NSString, at most 300 characters
//   "thumbnailURL": NSString, an image served by web.archive.org
//   "snapshotURL": NSString, the archived watch page to open
//   "date": NSDate, when that page was archived
// Answers are remembered in memory and on disk. An answer with no title
// (nothing found, or only a thumbnail) is asked again after 7 days; one that
// failed on the network isn't kept, and for 10 minutes it gives the same
// answer without asking.
FOUNDATION_EXPORT void YTKACEWaybackLookup(NSString *videoID,
                                           void (^completion)(NSDictionary *_Nullable info));

// The remembered answer, for drawing rows without waiting: an empty
// dictionary for a remembered "nothing found", nil when it isn't known yet
// (or is due to be asked again, so a YTKACEWaybackLookup call is in order).
FOUNDATION_EXPORT NSDictionary *_Nullable YTKACEWaybackCachedInfo(NSString *videoID);

// Forgets every remembered answer, in memory and on disk (Clear Cache).
FOUNDATION_EXPORT void YTKACEWaybackForgetAll(void);

NS_ASSUME_NONNULL_END
