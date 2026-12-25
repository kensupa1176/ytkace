#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^YTKACEFFmpegCompletion)(NSError * _Nullable error);
typedef void (^YTKACEFFmpegProgress)(double fraction);

FOUNDATION_EXPORT void YTKACEFFmpegCancelConversion(NSString *identifier);

@interface YTKACEFFmpegMuxer : NSObject
+ (void)remuxAudioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
           completion:(YTKACEFFmpegCompletion)completion;
+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
           completion:(YTKACEFFmpegCompletion)completion;
// Download a Range: keep start to end (seconds of the video's own time), cut
// exactly without re-encoding, starting the file at zero.
+ (void)remuxAudioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
           completion:(YTKACEFFmpegCompletion)completion;
+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
           completion:(YTKACEFFmpegCompletion)completion;
// Pitch and speed: the video is copied and cut as above, with audio that's
// already cut and processed (audioPrecut keeps it whole). A videoSpeed other
// than 1 divides the video's times by it, so it plays faster or slower with
// the audio without re-encoding.
+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
          audioPrecut:(BOOL)audioPrecut
           videoSpeed:(double)videoSpeed
           completion:(YTKACEFFmpegCompletion)completion;
// How much of the video isn't shown at its start, in seconds: a cut keeps the
// pictures from the keyframe before it on, hidden by an edit list.
+ (NSTimeInterval)hiddenStartOfVideoURL:(NSURL *)videoURL;
+ (void)normalizeMediaURL:(NSURL *)mediaURL
                outputURL:(NSURL *)outputURL
               completion:(YTKACEFFmpegCompletion)completion;
+ (void)videoFromAudioURL:(NSURL *)audioURL
             artworkData:(nullable NSData *)artworkData
                outputURL:(NSURL *)outputURL
                 progress:(nullable YTKACEFFmpegProgress)progress
               completion:(YTKACEFFmpegCompletion)completion;
+ (void)muxSubtitlesIntoURL:(NSURL *)mediaURL
                       cues:(NSArray<NSDictionary *> *)cues
                   language:(nullable NSString *)language
                  outputURL:(NSURL *)outputURL
                 completion:(YTKACEFFmpegCompletion)completion;
+ (void)embedArtworkData:(NSData *)artworkData
                 mediaURL:(NSURL *)mediaURL
               completion:(YTKACEFFmpegCompletion)completion;
@end

NS_ASSUME_NONNULL_END
