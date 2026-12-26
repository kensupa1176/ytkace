#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The weights of the network in StemNetwork.h, for reading, fetched first if that
// hasn't been done yet. It is 11 MB that only those who take a song apart need,
// so it isn't in the app: it comes from the stem-model branch of this project's
// repository (see THIRD_PARTY_NOTICES.md).
//
// Nil with a line to show in `message`, which stays nil when `cancelled` said to
// stop. It may take a while, so not on the main queue, and only one at a time.
// `fetching` hears on the main queue how much has come down.
FOUNDATION_EXPORT NSData *_Nullable YTKACEStemWeights(
    void (^_Nullable fetching)(int64_t bytes, int64_t total),
    BOOL (^_Nullable cancelled)(void), NSString *_Nullable *_Nonnull message);

NS_ASSUME_NONNULL_END
