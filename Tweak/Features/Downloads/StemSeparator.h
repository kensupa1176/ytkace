#import <Foundation/Foundation.h>

// Every other header here is wrapped this way, and this one has to be: once a
// file uses _Nullable anywhere, clang asks every other pointer in it for an
// answer too (-Wnullability-completeness, on by default), and this header is
// read by a dozen translation units through DownloadCoordinator.h.
NS_ASSUME_NONNULL_BEGIN

// Takes a song apart: the drums, the bass, the voice, or everything but the
// voice. A model does the work, so it runs over a file that has been
// downloaded, not while something plays. iOS 16 and up.

typedef NS_ENUM(NSInteger, YTKACEStemKind) {
    YTKACEStemBacking = 0,  // everything but the voice
    YTKACEStemVocals,       // the voice alone
    YTKACEStemDrums,        // the drums alone
    YTKACEStemBass,         // the bass alone
    // Whatever is neither drums, bass nor voice: guitars, keys, strings. A
    // way of playing, like an arpeggio, can't be asked for; the model only
    // knows these four parts.
    YTKACEStemOther,
};

// The name to show for a part, already localized.
FOUNDATION_EXPORT NSString *YTKACEStemKindName(YTKACEStemKind kind);
// The suffix put on the file that is written, like " [Bass]".
FOUNDATION_EXPORT NSString *YTKACEStemKindSuffix(YTKACEStemKind kind);

// Where the model file lives once it has been fetched, and whether it is
// there. The model is fetched the first time it is needed, not shipped.
FOUNDATION_EXPORT BOOL YTKACEStemModelReady(void);
// About 23 MB, or 45 MB for the exact one.
FOUNDATION_EXPORT unsigned long long YTKACEStemModelBytes(void);
// The lighter model returned nothing but silence in Apple's simulator, and
// nobody has said whether an iPhone does the same. When that happens, this
// turns on the exact one, which is twice the size, and the next fetch brings
// it instead.
FOUNDATION_EXPORT BOOL YTKACEStemModelUsesExact(void);
FOUNDATION_EXPORT void YTKACESetStemModelUsesExact(BOOL exact);
// Fetches and prepares the model. `progress` runs on the main queue with
// 0...1; `completion` on the main queue. Calling it while a fetch is running
// joins that one instead of starting a second.
FOUNDATION_EXPORT void YTKACEFetchStemModel(void (^_Nullable progress)(double fraction),
                                            void (^_Nullable completion)(BOOL ready,
                                                                         NSString *_Nullable error));
// Throws the model file away, for the setting that frees the space.
FOUNDATION_EXPORT BOOL YTKACERemoveStemModel(void);

// Writes `kind` of `input` (any audio file iOS can read) to `output` as an
// m4a. Both blocks run on the main queue. `cancelled` is asked often and from
// a background queue; returning YES stops the work and leaves no output.
// The model is fetched first when it isn't there yet, and its progress
// counts as the first part of `progress`.
FOUNDATION_EXPORT void YTKACESeparateStem(NSURL *input,
                                          NSURL *output,
                                          YTKACEStemKind kind,
                                          void (^_Nullable progress)(double fraction),
                                          BOOL (^_Nullable cancelled)(void),
                                          void (^completion)(BOOL saved,
                                                             NSString *_Nullable error));

// YES on iOS 16 and up, where the model can run at all.
FOUNDATION_EXPORT BOOL YTKACEStemSeparationAvailable(void);

NS_ASSUME_NONNULL_END
