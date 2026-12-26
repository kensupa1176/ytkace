#import <Foundation/Foundation.h>

// Every other header here is wrapped this way, and this one has to be: once a
// file uses _Nullable anywhere, clang asks every other pointer in it for an
// answer too (-Wnullability-completeness, on by default), and this header is
// read by a dozen translation units through DownloadCoordinator.h.
NS_ASSUME_NONNULL_BEGIN

// Takes a song apart: the drums, the bass, the voice, or everything but the
// voice. A model does the work, so it runs over a file that has been
// downloaded, not while something plays. iOS 17 and up.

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

// YES on iOS 17 and up, where the model can run at all.
FOUNDATION_EXPORT BOOL YTKACEStemSeparationAvailable(void);

// Writes `kind` of `input` (any audio file iOS can read) to `output` as an
// m4a. The model is fetched first when it isn't there yet, which `fetching`
// hears about. `cancelled` is asked often and from a background queue;
// returning YES stops the work and leaves no output. The other blocks run on
// the main queue. While YouTube is in the background the work waits, and goes
// on when it's back. `output` has to be in a folder of its own: a file iOS
// doesn't open as audio is unpacked beside it first.
FOUNDATION_EXPORT void YTKACESeparateStem(NSURL *input,
                                          NSURL *output,
                                          YTKACEStemKind kind,
                                          void (^_Nullable fetching)(int64_t bytes, int64_t total),
                                          void (^_Nullable progress)(double fraction),
                                          BOOL (^_Nullable cancelled)(void),
                                          void (^completion)(BOOL saved,
                                                             NSString *_Nullable error));
// YES while one is being taken apart; there is only ever one.
FOUNDATION_EXPORT BOOL YTKACEStemSeparationRunning(void);

// The model has to be fetched and compiled once before it runs, which the first
// separation does. NO until then, for saying why that one takes longer.
FOUNDATION_EXPORT BOOL YTKACEStemModelReady(void);
// Deletes what that left on the disk, and answers how much it was; the next
// separation fetches it again. 0 while one is running.
FOUNDATION_EXPORT unsigned long long YTKACEPurgeStemModel(void);

NS_ASSUME_NONNULL_END
