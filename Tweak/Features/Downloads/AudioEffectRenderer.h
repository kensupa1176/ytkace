#import <Foundation/Foundation.h>
#import "FFmpegMuxer.h"
#import "../Playback/AudioEffects.h"

NS_ASSUME_NONNULL_BEGIN

// Asked between rendering steps, on the rendering queue; YES stops the work.
typedef BOOL (^YTKACEAudioEffectCancelled)(void);

// Every effect off, the width left at 100%. A caller builds the settings it
// wants from this, so a dial it doesn't know about stays where it was.
FOUNDATION_EXPORT YTKACEEffectSettings YTKACEDownloadEffectsOff(void);

@interface YTKACEAudioEffectRenderer : NSObject
// Renders an AAC .m4a that FFmpeg wrote (audio only, starting at zero) into a
// new AAC .m4a: its pitch moved by `semitones` with the speed kept, and played
// at `speed` with the pitch moving along (a faster record sounds higher).
// 0 semitones and speed 1 leave that part alone. Progress (0...1) comes on the
// rendering queue, as FFmpeg's does; completion comes on the main queue.
+ (void)renderAudioURL:(NSURL *)inputURL
             outputURL:(NSURL *)outputURL
             semitones:(double)semitones
                 speed:(double)speed
              progress:(nullable YTKACEFFmpegProgress)progress
             cancelled:(nullable YTKACEAudioEffectCancelled)cancelled
            completion:(YTKACEFFmpegCompletion)completion;
// The same, with the sound effects too: the voice quieted and the width set on
// the samples as they're read (both before the pitch, which a phase vocoder
// would otherwise undo), then the equalizer and the reverb in the graph. The
// evening-out, the spin and the clipping guard are playback-only and ignored
// here. YTKACEDownloadEffectsOff() gives exactly the call above.
+ (void)renderAudioURL:(NSURL *)inputURL
             outputURL:(NSURL *)outputURL
             semitones:(double)semitones
                 speed:(double)speed
               effects:(YTKACEEffectSettings)effects
              progress:(nullable YTKACEFFmpegProgress)progress
             cancelled:(nullable YTKACEAudioEffectCancelled)cancelled
            completion:(YTKACEFFmpegCompletion)completion;
@end

NS_ASSUME_NONNULL_END
