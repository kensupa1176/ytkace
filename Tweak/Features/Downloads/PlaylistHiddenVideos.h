#import <Foundation/Foundation.h>

@class UIColor, UIImage, UIView, UIViewController;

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

// The same, reading at most `maxPages` pages (0: as many as the download
// reads). A list cut by the cap comes back with `complete` NO.
FOUNDATION_EXPORT void YTKACEFetchPlaylistEntriesLimited(
    NSString *playlistID, BOOL includeHidden, NSUInteger maxPages, BOOL (^_Nullable cancelled)(void),
    void (^completion)(NSArray<NSDictionary *> *_Nullable items, BOOL complete));

// A sheet with the playlist's videos YouTube hides or marks: private,
// deleted, unlisted or unavailable. `visible` is the whole playlist as
// YouTube normally lists it, when it's already loaded. `source` (in
// YouTube's own screen) is where a video opened from the sheet starts.
FOUNDATION_EXPORT void YTKACEPresentPlaylistHiddenVideos(
    NSString *playlistID, NSArray<NSDictionary *> *_Nullable visible, UIView *_Nullable source);

// The name, SF Symbol and colour the sheet and the playlist's own section
// give a status.
FOUNDATION_EXPORT NSString *YTKACEHiddenStatusName(YTKACEPlaylistEntryStatus status);
FOUNDATION_EXPORT NSString *YTKACEHiddenStatusSymbol(YTKACEPlaylistEntryStatus status);
FOUNDATION_EXPORT UIColor *YTKACEHiddenStatusColor(YTKACEPlaylistEntryStatus status);

// Copy Link and Search Wayback Machine for one hidden entry (and Open, with
// `opener`), as an action sheet pointing at `anchor`. Without `presenter` it
// comes up over whatever is on top.
FOUNDATION_EXPORT void YTKACEPresentHiddenVideoActions(
    NSDictionary *entry, UIViewController *_Nullable presenter, UIView *_Nullable anchor,
    dispatch_block_t _Nullable opener);

// The "Hidden videos" section at the top of YouTube's own playlist screen
// (PlaylistHiddenSection.mm). PlaylistDownloader.mm, which watches the
// browse screens, says when one appears (`playlistID` is nil when it isn't
// a playlist) and when it goes away.
FOUNDATION_EXPORT void YTKACEPlaylistHiddenSectionAppear(UIViewController *browse,
                                                         NSString *_Nullable playlistID);
FOUNDATION_EXPORT void YTKACEPlaylistHiddenSectionDisappear(UIViewController *browse);
FOUNDATION_EXPORT void YTKACEInstallPlaylistHiddenSection(void);

// What the Wayback Machine kept about an entry YouTube no longer describes
// (private, deleted or unavailable ones): WaybackLookup's dictionary, or nil
// when nothing was found or it isn't known yet. In the second case it's asked
// for, and `ready` runs on the main queue once something was found.
FOUNDATION_EXPORT NSDictionary *_Nullable YTKACEHiddenArchiveInfo(NSDictionary *entry,
                                                                  dispatch_block_t _Nullable ready);

// An archived thumbnail (from YTKACEHiddenArchiveInfo's "thumbnailURL"),
// remembered for the launch. `done` runs on the main queue, only on success.
FOUNDATION_EXPORT void YTKACEHiddenArchiveThumbnail(NSString *URLString, void (^done)(UIImage *image));

NS_ASSUME_NONNULL_END
