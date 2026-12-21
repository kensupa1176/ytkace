#import <Foundation/Foundation.h>

@class YTKACESyncedPlaylist;

NS_ASSUME_NONNULL_BEGIN

// What keeping a playlist up to date borrows from the playlist download
// itself (PlaylistDownloader.mm): its one-at-a-time queue, and the way it
// speaks to the person. Kept apart from PlaylistSync.h, which is what the
// rest of the tweak asks about a downloaded playlist.

// Fetches the videos a playlist gained, through the same queue a whole
// playlist goes through: one at a time, stopped by Stop Downloads, resumed
// when YouTube is closed partway.
//
// `items` are the additions a check reported ({videoId, title, position}),
// `position` being the place in the playlist each file is numbered with.
// `folder` and `orderBase` come from what was written down when the playlist
// was downloaded, so the additions land in that folder and keep the order
// the library sorts by. `savesToPhotos` and `sharesFile` say where a
// finished file goes; an addition to a folder in the library is neither.
// Safe to call from any queue (it moves to the main one by itself).
FOUNDATION_EXPORT void YTKACERunPlaylistAdditions(NSArray<NSDictionary *> *items,
                                                  NSString *folder,
                                                  NSDate *_Nullable orderBase,
                                                  NSInteger quality,
                                                  BOOL audioOnly,
                                                  BOOL savesToPhotos,
                                                  BOOL sharesFile);

// Tells the person what the once-a-day check found, quietly and only once:
// a single playlist comes up as a dialog that opens what was found, several
// as a notice with the count. Nothing is fetched until the person asks for
// it. Each playlist's `pendingIDs` is what it found.
FOUNDATION_EXPORT void YTKACEAnnouncePlaylistAdditions(
    NSArray<YTKACESyncedPlaylist *> *playlists);

NS_ASSUME_NONNULL_END
