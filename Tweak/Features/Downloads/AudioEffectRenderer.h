#import <Foundation/Foundation.h>
#import "FFmpegMuxer.h"

NS_ASSUME_NONNULL_BEGIN

// Asked between rendering steps, on the rendering queue; YES stops the work.
typedef BOOL (^YTKACEAudioEffectCancelled)(void);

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
@end

NS_ASSUME_NONNULL_END
