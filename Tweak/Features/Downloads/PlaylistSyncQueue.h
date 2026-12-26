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
// While another playlist is downloading, they wait for it to end.
// Safe to call from any queue (it moves to the main one by itself).
FOUNDATION_EXPORT void YTKACERunPlaylistAdditions(NSArray<NSDictionary *> *items,
                                                  NSString *folder,
                                                  NSDate *_Nullable orderBase,
                                                  NSInteger quality,
                                                  BOOL audioOnly,
                                                  BOOL savesToPhotos,
                                                  BOOL sharesFile);

// A playlist's or a video's title as its folder or file has it.
FOUNDATION_EXPORT NSString *YTKACEPlaylistFolderOnDisk(NSString *_Nullable folder);

// Whether the playlist held in that folder (its name on disk) is being
// downloaded, or waiting for its turn, or one of its videos is.
FOUNDATION_EXPORT BOOL YTKACEPlaylistIsDownloading(NSString *folder, NSString *category);
// The same without those that only wait.
FOUNDATION_EXPORT BOOL YTKACEPlaylistHasBegun(NSString *folder, NSString *category);
// Ends that, and goes on to the next playlist. What it hasn't brought in is
// found again by a check.
FOUNDATION_EXPORT void YTKACECancelPlaylistDownload(NSString *folder, NSString *category);
// The same for one that only waits, without a word; NO when there is none.
FOUNDATION_EXPORT BOOL YTKACEDropWaitingPlaylist(NSString *folder, NSString *category);
// Says `message`, which is about its being downloaded, and offers to stop it.
FOUNDATION_EXPORT void YTKACEOfferToStopPlaylist(NSString *folder, NSString *category, NSString *message);
// Its folder is gone from the library: what the last launch left of it isn't
// asked about any more.
FOUNDATION_EXPORT void YTKACEForgetInterruptedPlaylist(NSString *folder, NSString *category);

// Tells the person what the once-a-day check found, as a dialog: for a single
// playlist it opens what was found, for several the list of downloaded
// playlists. Nothing is fetched until the person asks for it. `playlists` are
// the ones with videos nobody was told of, and `videos` is how many of those
// there are: what was left for later, failed or was stopped shows on the
// folder, and isn't told of every day.
FOUNDATION_EXPORT void YTKACEAnnouncePlaylistAdditions(
    NSArray<YTKACESyncedPlaylist *> *playlists, NSUInteger videos);

NS_ASSUME_NONNULL_END
