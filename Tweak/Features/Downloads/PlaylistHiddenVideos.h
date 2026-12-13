#import <Foundation/Foundation.h>

@class UIView;

NS_ASSUME_NONNULL_BEGIN

// What a playlist entry is, from what YouTube's response says about it.
typedef NS_ENUM(NSInteger, YTKACEPlaylistEntryStatus) {
    YTKACEPlaylistEntryAvailable,
    YTKACEPlaylistEntryUnlisted,
    YTKACEPlaylistEntryPrivate,
    YTKACEPlaylistEntryDeleted,
    // No title, channel or views: the iOS client gives private and deleted
    // videos the same shape.
    YTKACEPlaylistEntryPrivateOrDeleted,
    // Hidden for another reason (blocked in the region, for example).
    YTKACEPlaylistEntryUnavailable
};

// Every entry of a playlist, in its order (as the playlist download reads
// it). With `includeHidden`, YouTube is asked to keep the entries it hides,
// and each item also has "status" (a YTKACEPlaylistEntryStatus) and "titled"
// (NO when YouTube gave no title; "title" is then the video ID). `cancelled`
// is asked between pages, off the main queue. `completion` runs on the main
// queue, with nil when nothing came back; `complete` is NO when the list was
// cut short (a failed page, the page cap). In PlaylistDownloader.mm.
FOUNDATION_EXPORT void YTKACEFetchPlaylistEntries(
    NSString *playlistID, BOOL includeHidden, BOOL (^_Nullable cancelled)(void),
    void (^completion)(NSArray<NSDictionary *> *_Nullable items, BOOL complete));

// A sheet with the playlist's videos YouTube hides or marks: private,
// deleted, unlisted or unavailable. `visible` is the whole playlist as
// YouTube normally lists it, when it's already loaded. `source` (in
// YouTube's own screen) is where a video opened from the sheet starts.
FOUNDATION_EXPORT void YTKACEPresentPlaylistHiddenVideos(
    NSString *playlistID, NSArray<NSDictionary *> *_Nullable visible, UIView *_Nullable source);

NS_ASSUME_NONNULL_END
