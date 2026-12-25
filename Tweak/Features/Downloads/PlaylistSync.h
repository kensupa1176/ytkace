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
// The video ids that were downloaded, in the playlist's order.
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
// What the last check found and hasn't been fetched yet.
@property(nonatomic, copy, nullable) NSArray<NSString *> *pendingIDs;
@end

// Posted on the main queue when anything written down has changed, for a
// screen that is showing it.
FOUNDATION_EXPORT NSNotificationName const YTKACESyncedPlaylistsDidChangeNotification;

// Everything written down, newest first. A playlist whose folder is gone is
// dropped on the way.
FOUNDATION_EXPORT NSArray<YTKACESyncedPlaylist *> *YTKACESyncedPlaylists(void);
FOUNDATION_EXPORT YTKACESyncedPlaylist *_Nullable YTKACESyncedPlaylistForFolder(NSString *folder,
                                                                                NSString *category);
// Writes down a playlist that has just been downloaded (or adds to one that
// was). Saving to Photos leaves nothing in the library, so those aren't
// written down. `skippedIDs` are the playlist's videos that weren't picked.
FOUNDATION_EXPORT void YTKACERememberSyncedPlaylist(NSString *playlistID,
                                                    NSString *title,
                                                    NSString *category,
                                                    NSString *folder,
                                                    NSArray<NSString *> *videoIDs,
                                                    NSArray<NSString *> *skippedIDs,
                                                    NSString *_Nullable quality,
                                                    BOOL audioOnly,
                                                    NSDate *_Nullable orderBase);
FOUNDATION_EXPORT void YTKACEForgetSyncedPlaylist(NSString *playlistID, NSString *category);
// How many videos or songs its folder holds now, additions included.
FOUNDATION_EXPORT NSUInteger YTKACESyncedPlaylistFileCount(YTKACESyncedPlaylist *playlist);
// Additions that were offered and not picked: they aren't offered again.
FOUNDATION_EXPORT void YTKACESkipPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                                   NSArray<NSString *> *videoIDs);

// Looks the playlist up again and reports what is in it but not in the folder.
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
// ({videoId, title, position}).
FOUNDATION_EXPORT void YTKACEDownloadPlaylistAdditions(YTKACESyncedPlaylist *playlist,
                                                       NSArray<NSDictionary *> *additions,
                                                       UIViewController *_Nullable presenter);

// Shows what a check found, and offers to fetch it.
FOUNDATION_EXPORT void YTKACEPresentPlaylistUpdate(YTKACESyncedPlaylist *playlist,
                                                   UIViewController *presenter);
// Checks every playlist written down, once a day, when YouTube comes to the
// front; it only tells the person, and fetches nothing by itself.
FOUNDATION_EXPORT void YTKACEInstallPlaylistSync(void);

NS_ASSUME_NONNULL_END
