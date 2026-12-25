#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Compatible MP4: H.264 video and AAC audio, so files play anywhere.
FOUNDATION_EXPORT BOOL YTKACECompatibleDownloads(void);

@interface YTKACEStreamOption : NSObject
@property(nonatomic, strong, nullable) NSURL *URL;
@property(nonatomic, copy) NSString *mimeType;
@property(nonatomic, copy) NSString *qualityLabel;
@property(nonatomic, copy) NSString *languageLabel;
@property(nonatomic, copy) NSString *audioTrackID;
@property(nonatomic, copy) NSString *xtags;
@property(nonatomic, assign) NSInteger bitrate;
@property(nonatomic, assign) NSInteger itag;
@property(nonatomic, assign) NSInteger contentLength;
@property(nonatomic, assign) NSInteger lastModified;
@property(nonatomic, assign) NSInteger width;
@property(nonatomic, assign) NSInteger height;
@property(nonatomic, assign, getter=isAudioOnly) BOOL audioOnly;
@property(nonatomic, assign, getter=isAdaptive) BOOL adaptive;
@property(nonatomic, assign, getter=isDefaultAudio) BOOL defaultAudio;
// YouTube's Stable volume: the same audio track with its loudness evened out.
@property(nonatomic, assign, getter=isStableVolume) BOOL stableVolume;
// How long its segments are, in seconds; 0 when the response doesn't say.
@property(nonatomic, assign) NSTimeInterval segmentDuration;
@property(nonatomic, strong) id rawFormat;
@end

@interface YTKACEStreamResolver : NSObject
+ (NSArray<YTKACEStreamOption *> *)optionsFromPlayerResponse:(id)playerResponse;
+ (NSArray<YTKACEStreamOption *> *)videoOptionsFromPlayerResponse:(id)playerResponse;
+ (NSArray<YTKACEStreamOption *> *)audioOptionsFromPlayerResponse:(id)playerResponse;
+ (nullable YTKACEStreamOption *)bestVideoFromPlayerResponse:(id)playerResponse;
+ (nullable YTKACEStreamOption *)bestPiPVideoFromPlayerResponse:(id)playerResponse;
+ (nullable YTKACEStreamOption *)bestAudioFromPlayerResponse:(id)playerResponse;
+ (NSString *)titleFromPlayerResponse:(id)playerResponse;
+ (NSString *)authorFromPlayerResponse:(id)playerResponse;
+ (NSString *)descriptionFromPlayerResponse:(id)playerResponse;
+ (nullable NSString *)videoIDFromPlayerResponse:(id)playerResponse;
+ (nullable NSURL *)thumbnailURLFromPlayerResponse:(id)playerResponse;
// The video's length in seconds, or 0 when the response doesn't say.
+ (NSTimeInterval)durationFromPlayerResponse:(id)playerResponse;
@end

NS_ASSUME_NONNULL_END
