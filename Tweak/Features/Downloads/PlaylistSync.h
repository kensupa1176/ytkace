#import <UIKit/UIKit.h>

// Keeping a downloaded playlist up to date. What was downloaded is written
// down, so the playlist can be looked at again later and whatever was added
// to it since can be fetched into the same folder. Videos taken out of the
// playlist are left alone.

NS_ASSUME_NONNULL_BEGIN

// One playlist that was downloaded, as it was written down.
@interface YTKACESyncedPlaylist : NSObject
@property(nonatomic, copy) NSString *playlistID;
// "Video", "Audio" or "Shorts": the same playlist can be held as both video
// and audio, in two folders.
@property(nonatomic, copy) NSString *category;
// The folder's name on disk, after the characters a file name can't hold were
// replaced. Not the playlist's title, which changes.
@property(nonatomic, copy) NSString *folder;
// The title when it was downloaded, for showing in a list.
@property(nonatomic, copy) NSString *title;
// The video ids that were saved, as they arrived. One that failed or was never
// reached isn't here, so a check offers it; one deleted from the library since
// still is, so a check doesn't.
@property(nonatomic, copy) NSArray<NSString *> *videoIDs;
// The ones left out when picking what to download. They were seen and not
// wanted, so a check doesn't call them new; picking them later takes them off.
@property(nonatomic, copy, nullable) NSArray<NSString *> *skippedIDs;
// What the files were downloaded with, so an addition matches them.
@property(nonatomic, copy, nullable) NSString *quality;
@property(nonatomic, assign) BOOL audioOnly;
// The playlist's order shows in the library as "newest first", which rests on
// these dates; an addition continues from here.
@property(nonatomic, strong, nullable) NSDate *orderBase;
@property(nonatomic, strong, nullable) NSDate *checkedAt;
// What is in the playlist and hasn't been saved: what the last check found, and
// what a download has begun on and not brought in yet, or failed to.
@property(nonatomic, copy, nullable) NSArray<NSString *> *pendingIDs;
// Those of them the once-a-day check found and nobody has been told of yet.
@property(nonatomic, copy) NSArray<NSString *> *untoldIDs;
@end

// Posted on the main queue when anything written down has changed, for a
// screen that is showing it.
FOUNDATION_EXPORT NSNotificationName const YTKACESyncedPlaylistsDidChangeNotification;

// Everything written down, newest first. A playlist whose folder is gone is
// dropped on the way.
FOUNDATION_EXPORT NSArray<YTKACESyncedPlaylist *> *YTKACESyncedPlaylists(void);
FOUNDATION_EXPORT YTKACESyncedPlaylist *_Nullable YTKACESyncedPlaylistForFolder(NSString *folder,
                                                                                NSString *category);
// The same by its playlist: the record as it is now, or nil when it's forgotten.
FOUNDATION_EXPORT YTKACESyncedPlaylist *_Nullable YTKACECurrentSyncedPlaylist(NSString *_Nullable playlistID,
                                                                              NSString *category);
// The same playlist can be held as video and as audio: both, video first. One
// downloaded before playlists were written down is told by its folder: it has
// one of `folders` as its name on disk, and holds some of `videoIDs`, the
// playlist's videos. Such a one isn't written down until it is kept (below).
FOUNDATION_EXPORT NSArray<YTKACESyncedPlaylist *> *YTKACESyncedPlaylistsWithID(
    NSString *_Nullable playlistID, NSString *title, NSArray<NSString *> *folders,
    NSArray<NSString *> *videoIDs);
FOUNDATION_EXPORT void YTKACEKeepSyncedPlaylist(YTKACESyncedPlaylist *playlist);
// The folder a playlist's files go in: the one it already has, whatever it is
// called now, or `folder` (its name on disk). When another playlist has a
// folder of that name, a number is put after it.
FOUNDATION_EXPORT NSString *YTKACEPlaylistFolder(NSString *playlistID, NSString *category,
                                                 NSString *folder);
// The videos a playlist's folder holds now. Reads every file in it. A file that
// came back from a backup doesn't say which video it is, and is told by its name:
// `listing` is the playlist ({videoId, title}, the title as a file has it). Where
// that doesn't tell, the ids written down for the folder (`recorded`) count too.
// Of two videos with one title, the file is the one's that is written down.
FOUNDATION_EXPORT NSSet<NSString *> *YTKACEPlaylistFolderVideoIDs(NSString *folder, NSString *category,
                                                                  NSArray<NSDictionary *> *listing,
                                                                  NSArray<NSString *> *_Nullable recorded);
// The same items ({videoId, position, …}), numbered for a folder that has
// files already: a playlist that gains videos at its top gives them the
// numbers of older ones, so those go on after the last file instead.
FOUNDATION_EXPORT NSArray<NSDictionary *> *YTKACENumberPlaylistItems(NSArray<NSDictionary *> *items,
                                                                     NSString *folder,
                                                                     NSString *category);
// Writes down a playlist whose download is starting (or adds to one that was
// downloaded before). Saving to Photos leaves nothing in the library, so those
// aren't written down. `videoIDs` are the ones about to be fetched, and are
// written down one by one as they're saved; `heldIDs` are in the folder already,
// fetched again or not; `skippedIDs` are the playlist's videos that weren't
// picked.
FOUNDATION_EXPORT void YTKACERememberSyncedPlaylist(NSString *playlistID,
                                                    NSString *title,
                                                    NSString *category,
                                                    NSString *folder,
                                                    NSArray<NSString *> *videoIDs,
                                                    NSSet<NSString *> *heldIDs,
                                                    NSArray<NSString *> *skippedIDs,
                                                    NSString *_Nullable quality,
                                                    BOOL audioOnly,
                                                    NSDate *_Nullable orderBase);
// A video has been saved into a playlist's folder. `folder` is its name on disk
// and `category` "Video" or "Audio".
FOUNDATION_EXPORT void YTKACENoteSyncedVideo(NSString *folder, NSString *category, NSString *videoID);
FOUNDATION_EXPORT void YTKACEForgetSyncedPlaylist(NSString *playlistID, NSString *category);
// The same for whatever a folder in the library held, once it's deleted there.
FOUNDATION_EXPORT void YTKACEForgetPlaylistFolder(NSString *folder, NSString *category);
// How many videos or songs its folder holds now, additions included.
FOUNDATION_EXPORT NSUInteger YTKACESyncedPlaylistFileCount(YTKACESyncedPlaylist *playlist);
// Videos that were offered and turned down: they aren't offered again.
FOUNDATION_EXPORT void YTKACESkipPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                                   NSArray<NSString *> *videoIDs);

// Looks the playlist up again and reports what is in it but was never saved:
// videos added to it since, and ones an earlier download failed on.
// Only videos that can still be played are counted; one that has been made
// private or taken down is not an addition. What it finds is written down as
// the playlist's `pendingIDs`. `completion` runs on the main queue. `error` is
// set when the playlist couldn't be read, and `additions` is then nil (not an
// empty list, which means "nothing new").
FOUNDATION_EXPORT void YTKACECheckPlaylistForAdditions(YTKACESyncedPlaylist *playlist,
                                                       void (^completion)(NSArray<NSDictionary *> *_Nullable additions,
                                                                          NSString *_Nullable error));
// Fetches the additions into the playlist's own folder, with the quality it
// was downloaded at. Each addition is a dictionary from the check above
// ({videoId, title, author, thumbnail, position}).
FOUNDATION_EXPORT void YTKACEDownloadPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                                       NSArray<NSDictionary *> *additions,
                                                       UIViewController *_Nullable presenter);

// What is written down goes into a backup that has the library in it, under
// this name, and comes back with the files. Restoring adds to what is written
// down now rather than replacing it; `backup` is what the first returned.
FOUNDATION_EXPORT NSString *const YTKACESyncedPlaylistsKey;
FOUNDATION_EXPORT NSDictionary *YTKACESyncedPlaylistsForBackup(void);
FOUNDATION_EXPORT void YTKACERestoreSyncedPlaylists(id _Nullable backup);

// Shows what a check found, and offers to fetch it.
FOUNDATION_EXPORT void YTKACEPresentPlaylistUpdate(YTKACESyncedPlaylist *playlist,
                                                   UIViewController *presenter);
// Checks every playlist written down, once a day, when YouTube comes to the
// front; it only tells the person, and fetches nothing by itself.
FOUNDATION_EXPORT void YTKACEInstallPlaylistSync(void);

NS_ASSUME_NONNULL_END
