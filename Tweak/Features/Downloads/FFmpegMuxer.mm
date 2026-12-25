#import "FFmpegMuxer.h"
#import <copyfile.h>

#define AVMediaType YTKACEFFmpegMediaType
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>
#include <libavutil/hwcontext.h>
}
#undef AVMediaType

#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import "DownloadLog.h"

static NSString *YTKACEFFmpegMessage(int code) {
    char buffer[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(code, buffer, sizeof(buffer));
    return [NSString stringWithUTF8String:buffer] ?: @"FFmpeg failed";
}

static NSError *YTKACEFFmpegError(int code, NSString *stage) {
    NSString *message = [NSString stringWithFormat:@"%@: %@", stage,
        YTKACEFFmpegMessage(code)];
    return [NSError errorWithDomain:@"YTKACEFFmpeg" code:code
        userInfo:@{NSLocalizedDescriptionKey: message}];
}

static int YTKACEOpenInput(NSURL *URL, enum YTKACEFFmpegMediaType type,
                           AVFormatContext **context, int *streamIndex) {
    int result = avformat_open_input(context, URL.fileSystemRepresentation,
        NULL, NULL);
    if (result < 0) return result;
    result = avformat_find_stream_info(*context, NULL);
    if (result < 0) return result;
    result = av_find_best_stream(*context, type, -1, -1, NULL, 0);
    if (result < 0) return result;
    *streamIndex = result;
    return 0;
}

static int YTKACEReadPacket(AVFormatContext *context, int streamIndex,
                            AVPacket *packet) {
    int result = 0;
    while ((result = av_read_frame(context, packet)) >= 0) {
        if (packet->stream_index == streamIndex) return 0;
        av_packet_unref(packet);
    }
    return result;
}

// Times are read in `timeBase`: the stream's own, or a scaled one for a
// sped-up video (see YTKACERemux).
static int64_t YTKACEPacketTime(AVPacket *packet, AVRational timeBase) {
    int64_t value = packet->dts != AV_NOPTS_VALUE ? packet->dts : packet->pts;
    return value == AV_NOPTS_VALUE ? INT64_MAX :
        av_rescale_q(value, timeBase, AV_TIME_BASE_Q);
}

static int YTKACEWritePacket(AVFormatContext *output, AVPacket *packet,
                             AVRational inputTimeBase, AVStream *outputStream) {
    av_packet_rescale_ts(packet, inputTimeBase, outputStream->time_base);
    packet->stream_index = outputStream->index;
    packet->pos = -1;
    int result = av_interleaved_write_frame(output, packet);
    av_packet_unref(packet);
    return result;
}

// Download a Range: the part of the media that's kept, in AV_TIME_BASE units.
// Video starts at the keyframe before the start and its time is moved so the
// start lands on zero; the frames before it get negative times, which the MP4
// muxer hides with an edit list, so the cut is exact without re-encoding.
typedef struct {
    BOOL ranged;
    int64_t start;
    int64_t end;
    int64_t keyframe;
    BOOL videoStarted;
} YTKACECut;

static YTKACECut YTKACEMakeCut(NSTimeInterval start, NSTimeInterval end) {
    YTKACECut cut = {NO, 0, INT64_MAX, AV_NOPTS_VALUE, NO};
    if (end > start) {
        cut.ranged = YES;
        cut.start = (int64_t)llround(MAX(start, 0.0) * AV_TIME_BASE);
        cut.end = (int64_t)llround(end * AV_TIME_BASE);
    }
    return cut;
}

static int64_t YTKACEPacketMicroseconds(int64_t value, AVStream *stream) {
    return value == AV_NOPTS_VALUE ? AV_NOPTS_VALUE :
        av_rescale_q(value, stream->time_base, AV_TIME_BASE_Q);
}

// The last keyframe at or before the cut's start, or the first one there is.
static int64_t YTKACECutKeyframe(NSURL *videoURL, int64_t start) {
    AVFormatContext *context = NULL;
    AVPacket *packet = av_packet_alloc();
    int index = -1;
    int64_t found = AV_NOPTS_VALUE;
    int64_t first = AV_NOPTS_VALUE;
    if (packet != NULL &&
        YTKACEOpenInput(videoURL, AVMEDIA_TYPE_VIDEO, &context, &index) >= 0) {
        AVStream *stream = context->streams[index];
        while (YTKACEReadPacket(context, index, packet) >= 0) {
            BOOL key = (packet->flags & AV_PKT_FLAG_KEY) != 0;
            int64_t time = YTKACEPacketMicroseconds(
                packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts, stream);
            av_packet_unref(packet);
            if (!key || time == AV_NOPTS_VALUE) continue;
            if (first == AV_NOPTS_VALUE) first = time;
            if (time > start) break;
            found = time;
        }
    }
    av_packet_free(&packet);
    avformat_close_input(&context);
    return found != AV_NOPTS_VALUE ? found : first;
}

// The next packet of the stream inside the cut, its time moved so the cut
// starts at zero. Without a range it's just the next packet.
static int YTKACEReadCutPacket(AVFormatContext *context, int streamIndex, BOOL video,
                               YTKACECut *cut, AVPacket *packet) {
    int result = 0;
    while ((result = YTKACEReadPacket(context, streamIndex, packet)) >= 0) {
        if (!cut->ranged) return 0;
        AVStream *stream = context->streams[streamIndex];
        int64_t time = YTKACEPacketMicroseconds(
            packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts, stream);
        int64_t decode = packet->dts != AV_NOPTS_VALUE
            ? YTKACEPacketMicroseconds(packet->dts, stream) : time;
        if (video) {
            if (!cut->videoStarted) {
                if ((packet->flags & AV_PKT_FLAG_KEY) == 0 || time == AV_NOPTS_VALUE ||
                    time < cut->keyframe) {
                    av_packet_unref(packet);
                    continue;
                }
                cut->videoStarted = YES;
            }
            if (decode != AV_NOPTS_VALUE && decode >= cut->end) {
                av_packet_unref(packet);
                return AVERROR_EOF;
            }
        } else {
            if (time == AV_NOPTS_VALUE) {
                av_packet_unref(packet);
                continue;
            }
            int64_t length = packet->duration > 0
                ? YTKACEPacketMicroseconds(packet->duration, stream) : 0;
            if (time + length <= cut->start) {
                av_packet_unref(packet);
                continue;
            }
            if (time >= cut->end) {
                av_packet_unref(packet);
                return AVERROR_EOF;
            }
        }
        int64_t shift = av_rescale_q(cut->start, AV_TIME_BASE_Q, stream->time_base);
        if (packet->pts != AV_NOPTS_VALUE) packet->pts -= shift;
        if (packet->dts != AV_NOPTS_VALUE) packet->dts -= shift;
        return 0;
    }
    return result;
}

// audioPrecut: the audio was cut to the range already, so only the video is.
// videoSpeed: the video's times are divided by it (still copied, not
// re-encoded), for audio that was sped up or slowed down to match.
static NSError *YTKACERemux(NSURL *videoURL, NSURL *audioURL,
                            NSURL *outputURL, NSTimeInterval rangeStart,
                            NSTimeInterval rangeEnd, BOOL audioPrecut,
                            double videoSpeed) {
    AVFormatContext *video = NULL;
    AVFormatContext *audio = NULL;
    AVFormatContext *output = NULL;
    AVPacket *videoPacket = NULL;
    AVPacket *audioPacket = NULL;
    AVStream *videoInput = NULL;
    AVStream *audioInput = NULL;
    AVStream *videoOutput = NULL;
    AVStream *audioOutput = NULL;
    AVDictionary *options = NULL;
    int videoIndex = -1;
    int audioIndex = -1;
    BOOL hasVideo = NO;
    BOOL hasAudio = NO;
    YTKACECut videoCut = YTKACEMakeCut(rangeStart, rangeEnd);
    YTKACECut audioCut = audioPrecut ? YTKACEMakeCut(0.0, 0.0) : videoCut;
    // The time base the video's packets are read in. Scaling it scales
    // pts, dts and duration together; the cut works in the original time
    // first, so a range still lands where it was picked.
    AVRational videoTimeBase = {0, 1};
    NSString *stage = @"Open video";
    int result = YTKACEOpenInput(videoURL, AVMEDIA_TYPE_VIDEO, &video, &videoIndex);
    if (result < 0) goto cleanup;
    result = YTKACEOpenInput(audioURL, AVMEDIA_TYPE_AUDIO, &audio, &audioIndex);
    stage = @"Open audio";
    if (result < 0) goto cleanup;
    if (videoCut.ranged) {
        videoCut.keyframe = YTKACECutKeyframe(videoURL, videoCut.start);
        stage = @"Find cut";
        if (videoCut.keyframe == AV_NOPTS_VALUE) {
            result = AVERROR_INVALIDDATA;
            goto cleanup;
        }
    }
    result = avformat_alloc_output_context2(&output, NULL, "mp4",
        outputURL.fileSystemRepresentation);
    stage = @"Create output";
    if (result < 0 || output == NULL) {
        if (result >= 0) result = AVERROR_UNKNOWN;
        goto cleanup;
    }
    videoInput = video->streams[videoIndex];
    audioInput = audio->streams[audioIndex];
    videoTimeBase = videoInput->time_base;
    if (isfinite(videoSpeed) && videoSpeed > 0.0 && fabs(videoSpeed - 1.0) > 1e-6) {
        videoTimeBase = av_div_q(videoTimeBase, av_d2q(videoSpeed, 100000));
    }
    videoOutput = avformat_new_stream(output, NULL);
    audioOutput = avformat_new_stream(output, NULL);
    stage = @"Create tracks";
    if (videoOutput == NULL || audioOutput == NULL) {
        result = AVERROR(ENOMEM);
        goto cleanup;
    }
    result = avcodec_parameters_copy(videoOutput->codecpar, videoInput->codecpar);
    if (result < 0) goto cleanup;
    result = avcodec_parameters_copy(audioOutput->codecpar, audioInput->codecpar);
    if (result < 0) goto cleanup;
    videoOutput->codecpar->codec_tag = 0;
    audioOutput->codecpar->codec_tag = 0;
    // The input's own unless sped up, so the new times keep their precision.
    videoOutput->time_base = videoTimeBase;
    audioOutput->time_base = audioInput->time_base;
    if ((output->oformat->flags & AVFMT_NOFILE) == 0) {
        result = avio_open(&output->pb, outputURL.fileSystemRepresentation,
            AVIO_FLAG_WRITE);
        stage = @"Open output";
        if (result < 0) goto cleanup;
    }
    av_dict_set(&options, "movflags", "+faststart", 0);
    result = avformat_write_header(output, &options);
    stage = @"Write header";
    if (result < 0) goto cleanup;

    videoPacket = av_packet_alloc();
    audioPacket = av_packet_alloc();
    if (videoPacket == NULL || audioPacket == NULL) {
        result = AVERROR(ENOMEM);
        stage = @"Create packets";
        goto cleanup;
    }
    hasVideo = YTKACEReadCutPacket(video, videoIndex, YES, &videoCut, videoPacket) >= 0;
    hasAudio = YTKACEReadCutPacket(audio, audioIndex, NO, &audioCut, audioPacket) >= 0;
    while (hasVideo || hasAudio) {
        BOOL writeVideo = hasVideo;
        if (hasVideo && hasAudio) {
            writeVideo = YTKACEPacketTime(videoPacket, videoTimeBase) <=
                YTKACEPacketTime(audioPacket, audioInput->time_base);
        }
        if (writeVideo) {
            result = YTKACEWritePacket(output, videoPacket, videoTimeBase, videoOutput);
            stage = @"Write video";
            if (result < 0) goto cleanup;
            hasVideo = YTKACEReadCutPacket(video, videoIndex, YES, &videoCut, videoPacket) >= 0;
        } else {
            result = YTKACEWritePacket(output, audioPacket, audioInput->time_base,
                audioOutput);
            stage = @"Write audio";
            if (result < 0) goto cleanup;
            hasAudio = YTKACEReadCutPacket(audio, audioIndex, NO, &audioCut, audioPacket) >= 0;
        }
    }
    result = av_write_trailer(output);
    stage = @"Write trailer";

cleanup:
    av_dict_free(&options);
    av_packet_free(&videoPacket);
    av_packet_free(&audioPacket);
    avformat_close_input(&video);
    avformat_close_input(&audio);
    if (output != NULL) {
        if (output->pb != NULL) avio_closep(&output->pb);
        avformat_free_context(output);
    }
    return result < 0 ? YTKACEFFmpegError(result, stage) : nil;
}

static NSError *YTKACERemuxAudio(NSURL *audioURL, NSURL *outputURL,
                                 NSTimeInterval rangeStart, NSTimeInterval rangeEnd) {
    AVFormatContext *audio = NULL;
    AVFormatContext *output = NULL;
    AVPacket *packet = NULL;
    AVStream *audioInput = NULL;
    AVStream *audioOutput = NULL;
    AVDictionary *options = NULL;
    int audioIndex = -1;
    YTKACECut cut = YTKACEMakeCut(rangeStart, rangeEnd);
    NSString *stage = @"Open audio";
    int result = YTKACEOpenInput(audioURL, AVMEDIA_TYPE_AUDIO, &audio, &audioIndex);
    if (result < 0) goto cleanup;
    result = avformat_alloc_output_context2(&output, NULL, "mp4",
        outputURL.fileSystemRepresentation);
    stage = @"Create output";
    if (result < 0 || output == NULL) {
        if (result >= 0) result = AVERROR_UNKNOWN;
        goto cleanup;
    }
    audioInput = audio->streams[audioIndex];
    audioOutput = avformat_new_stream(output, NULL);
    stage = @"Create track";
    if (audioOutput == NULL) {
        result = AVERROR(ENOMEM);
        goto cleanup;
    }
    result = avcodec_parameters_copy(audioOutput->codecpar, audioInput->codecpar);
    if (result < 0) goto cleanup;
    audioOutput->codecpar->codec_tag = 0;
    audioOutput->time_base = audioInput->time_base;
    if ((output->oformat->flags & AVFMT_NOFILE) == 0) {
        result = avio_open(&output->pb, outputURL.fileSystemRepresentation,
            AVIO_FLAG_WRITE);
        stage = @"Open output";
        if (result < 0) goto cleanup;
    }
    av_dict_set(&options, "movflags", "+faststart", 0);
    result = avformat_write_header(output, &options);
    stage = @"Write header";
    if (result < 0) goto cleanup;
    packet = av_packet_alloc();
    if (packet == NULL) {
        result = AVERROR(ENOMEM);
        stage = @"Create packet";
        goto cleanup;
    }
    while ((result = YTKACEReadCutPacket(audio, audioIndex, NO, &cut, packet)) >= 0) {
        result = YTKACEWritePacket(output, packet, audioInput->time_base, audioOutput);
        stage = @"Write audio";
        if (result < 0) goto cleanup;
    }
    if (result == AVERROR_EOF) result = 0;
    if (result < 0) goto cleanup;
    result = av_write_trailer(output);
    stage = @"Write trailer";

cleanup:
    av_dict_free(&options);
    av_packet_free(&packet);
    avformat_close_input(&audio);
    if (output != NULL) {
        if (output->pb != NULL) avio_closep(&output->pb);
        avformat_free_context(output);
    }
    return result < 0 ? YTKACEFFmpegError(result, stage) : nil;
}


static NSMutableSet<NSString *> *YTKACECancelledConversions(void) {
    static NSMutableSet<NSString *> *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}

void YTKACEFFmpegCancelConversion(NSString *identifier) {
    if (identifier.length == 0) return;
    @synchronized (YTKACECancelledConversions()) {
        [YTKACECancelledConversions() addObject:identifier];
    }
    YTKACEDownloadLog(@"convert", @"cancel requested %@", identifier);
}

static NSError *YTKACEAudioToVideo(NSURL *audioURL, NSData *artwork,
                                   NSURL *outputURL,
                                   YTKACEFFmpegProgress progress) {
    NSString *artworkPath = nil;
    if (artwork.length != 0) {
        artworkPath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"ytkace-art.jpg"];
        [artwork writeToFile:artworkPath atomically:YES];
    }
    AVFormatContext *audioInput = NULL;
    AVFormatContext *imageInput = NULL;
    AVFormatContext *output = NULL;
    AVCodecContext *imageDecoder = NULL;
    AVCodecContext *encoder = NULL;
    struct SwsContext *scaler = NULL;
    AVFrame *imageFrame = av_frame_alloc();
    AVFrame *videoFrame = av_frame_alloc();
    AVPacket *packet = av_packet_alloc();
    NSError *error = nil;
    int audioIndex = -1;

    if (avformat_open_input(&audioInput, audioURL.path.UTF8String, NULL, NULL) < 0 ||
        avformat_find_stream_info(audioInput, NULL) < 0) {
        error = YTKACEFFmpegError(-1, @"Could not read the audio");
        goto finish;
    }
    for (unsigned int index = 0; index < audioInput->nb_streams; index++) {
        if (audioInput->streams[index]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
            audioIndex = (int)index;
            break;
        }
    }
    if (audioIndex < 0) {
        error = YTKACEFFmpegError(-1, @"No audio track");
        goto finish;
    }

    {
        const int width = 720;
        const int height = 720;
        avformat_alloc_output_context2(&output, NULL, "mp4",
                                       outputURL.path.UTF8String);
        if (output == NULL) {
            error = YTKACEFFmpegError(-1, @"Could not create the file");
            goto finish;
        }
        const AVCodec *encoderCodec =
            avcodec_find_encoder_by_name("h264_videotoolbox");
        if (encoderCodec == NULL) {
            error = YTKACEFFmpegError(-1, @"Conversion is unavailable");
            goto finish;
        }
        encoder = avcodec_alloc_context3(encoderCodec);
        encoder->width = width;
        encoder->height = height;
        encoder->pix_fmt = AV_PIX_FMT_NV12;
        encoder->time_base = (AVRational){1, 1};
        encoder->framerate = (AVRational){1, 1};
        encoder->bit_rate = 400000;
        if (output->oformat->flags & AVFMT_GLOBALHEADER) {
            encoder->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
        }
        if (avcodec_open2(encoder, encoderCodec, NULL) < 0) {
            error = YTKACEFFmpegError(-1, @"Conversion is unavailable");
            goto finish;
        }
        AVStream *videoStream = avformat_new_stream(output, NULL);
        avcodec_parameters_from_context(videoStream->codecpar, encoder);
        videoStream->codecpar->codec_tag = MKTAG('a', 'v', 'c', '1');
        videoStream->time_base = encoder->time_base;
        AVStream *audioStream = avformat_new_stream(output, NULL);
        avcodec_parameters_copy(audioStream->codecpar,
                                audioInput->streams[audioIndex]->codecpar);
        audioStream->codecpar->codec_tag = 0;

        if (!(output->oformat->flags & AVFMT_NOFILE)) {
            if (avio_open(&output->pb, outputURL.path.UTF8String,
                          AVIO_FLAG_WRITE) < 0) {
                error = YTKACEFFmpegError(-1, @"Could not create the file");
                goto finish;
            }
        }
        if (avformat_write_header(output, NULL) < 0) {
            error = YTKACEFFmpegError(-1, @"Could not create the file");
            goto finish;
        }

        videoFrame->format = AV_PIX_FMT_NV12;
        videoFrame->width = width;
        videoFrame->height = height;
        av_frame_get_buffer(videoFrame, 0);
        memset(videoFrame->data[0], 16, (size_t)videoFrame->linesize[0] * height);
        memset(videoFrame->data[1], 128,
               (size_t)videoFrame->linesize[1] * height / 2);

        YTKACEDownloadLog(@"convert", @"artwork bytes=%lu path=%@",
            (unsigned long)artwork.length, artworkPath ?: @"none");
        if (artworkPath != nil &&
            avformat_open_input(&imageInput, artworkPath.UTF8String, NULL, NULL) >= 0 &&
            avformat_find_stream_info(imageInput, NULL) >= 0) {
            const AVCodec *imageCodec =
                avcodec_find_decoder(imageInput->streams[0]->codecpar->codec_id);
            if (imageCodec != NULL) {
                imageDecoder = avcodec_alloc_context3(imageCodec);
                avcodec_parameters_to_context(imageDecoder,
                                              imageInput->streams[0]->codecpar);
                if (avcodec_open2(imageDecoder, imageCodec, NULL) >= 0 &&
                    av_read_frame(imageInput, packet) >= 0 &&
                    avcodec_send_packet(imageDecoder, packet) >= 0 &&
                    avcodec_receive_frame(imageDecoder, imageFrame) >= 0) {
                    scaler = sws_getContext(imageFrame->width, imageFrame->height,
                        (enum AVPixelFormat)imageFrame->format, width, height,
                        AV_PIX_FMT_NV12, SWS_BILINEAR, NULL, NULL, NULL);
                    if (scaler != NULL) {
                        sws_scale(scaler, imageFrame->data, imageFrame->linesize,
                                  0, imageFrame->height, videoFrame->data,
                                  videoFrame->linesize);
                    }
                    YTKACEDownloadLog(@"convert", @"artwork frame %dx%d scaler=%d",
                        imageFrame->width, imageFrame->height, scaler != NULL);
                }
                av_packet_unref(packet);
            }
        }

        const int64_t duration = audioInput->duration > 0
            ? audioInput->duration / AV_TIME_BASE : 0;
        const int64_t frames = MAX((int64_t)1, duration);
        for (int64_t index = 0; index < frames; index++) {
            videoFrame->pts = index;
            if (avcodec_send_frame(encoder, videoFrame) >= 0) {
                AVPacket *encoded = av_packet_alloc();
                while (avcodec_receive_packet(encoder, encoded) >= 0) {
                    encoded->stream_index = videoStream->index;
                    av_packet_rescale_ts(encoded, encoder->time_base,
                                         videoStream->time_base);
                    av_interleaved_write_frame(output, encoded);
                    av_packet_unref(encoded);
                }
                av_packet_free(&encoded);
            }
            if (progress != nil && frames > 0) {
                progress(MIN(1.0, (double)(index + 1) / (double)frames));
            }
        }
        avcodec_send_frame(encoder, NULL);
        AVPacket *flush = av_packet_alloc();
        while (avcodec_receive_packet(encoder, flush) >= 0) {
            flush->stream_index = videoStream->index;
            av_packet_rescale_ts(flush, encoder->time_base,
                                 videoStream->time_base);
            av_interleaved_write_frame(output, flush);
            av_packet_unref(flush);
        }
        av_packet_free(&flush);

        while (av_read_frame(audioInput, packet) >= 0) {
            if (packet->stream_index == audioIndex) {
                packet->stream_index = audioStream->index;
                av_packet_rescale_ts(packet,
                    audioInput->streams[audioIndex]->time_base,
                    audioStream->time_base);
                av_interleaved_write_frame(output, packet);
            }
            av_packet_unref(packet);
        }
        av_write_trailer(output);
    }

finish:
    if (scaler != NULL) sws_freeContext(scaler);
    if (imageDecoder != NULL) avcodec_free_context(&imageDecoder);
    if (encoder != NULL) avcodec_free_context(&encoder);
    if (output != NULL) {
        if (output->pb != NULL && !(output->oformat->flags & AVFMT_NOFILE)) {
            avio_closep(&output->pb);
        }
        avformat_free_context(output);
    }
    if (imageInput != NULL) avformat_close_input(&imageInput);
    if (audioInput != NULL) avformat_close_input(&audioInput);
    av_frame_free(&imageFrame);
    av_frame_free(&videoFrame);
    av_packet_free(&packet);
    if (artworkPath != nil) {
        [NSFileManager.defaultManager removeItemAtPath:artworkPath error:NULL];
    }
    return error;
}

static NSArray<NSDictionary *> *YTKACENormalizedCues(NSArray<NSDictionary *> *cues) {
    NSCharacterSet *invisible = [NSCharacterSet characterSetWithCharactersInString:@"\u200b\u200c\u200d\ufeff"];
    NSMutableArray<NSMutableDictionary *> *clean = [NSMutableArray array];
    for (NSDictionary *cue in cues) {
        NSString *text = cue[@"text"];
        if (![text isKindOfClass:NSString.class]) continue;
        text = [[text componentsSeparatedByCharactersInSet:invisible] componentsJoinedByString:@""];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
            if (trimmed.length != 0) [lines addObject:trimmed];
        }
        text = [lines componentsJoinedByString:@"\n"];
        double start = [cue[@"start"] doubleValue];
        double end = [cue[@"end"] doubleValue];
        if (text.length == 0 || !isfinite(start) || !isfinite(end) || end - start < 0.05) continue;
        [clean addObject:[@{@"text": text, @"start": @(start), @"end": @(end)} mutableCopy]];
    }
    [clean sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"start"] compare:right[@"start"]];
    }];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (NSMutableDictionary *cue in clean) {
        NSMutableDictionary *previous = (NSMutableDictionary *)result.lastObject;
        double start = [cue[@"start"] doubleValue];
        if (previous != nil) {
            double previousStart = [previous[@"start"] doubleValue];
            if (start - previousStart < 0.05) {
                if ([cue[@"text"] length] >= [previous[@"text"] length]) {
                    previous[@"text"] = cue[@"text"];
                }
                previous[@"end"] = @(MAX([previous[@"end"] doubleValue], [cue[@"end"] doubleValue]));
                continue;
            }
            if ([previous[@"end"] doubleValue] > start) previous[@"end"] = @(start);
            if ([previous[@"text"] isEqualToString:cue[@"text"]]) {
                previous[@"end"] = cue[@"end"];
                continue;
            }
        }
        [result addObject:cue];
    }
    return result;
}

static NSString *YTKACEMP4LanguageCode(NSString *language) {
    NSString *base = [[language.lowercaseString componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"-_"]] firstObject];
    if (base.length == 3) return base;
    static NSDictionary<NSString *, NSString *> *codes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        codes = @{@"af": @"afr", @"am": @"amh", @"ar": @"ara", @"az": @"aze", @"be": @"bel", @"bg": @"bul", @"bn": @"ben", @"bs": @"bos", @"ca": @"cat", @"cs": @"ces", @"cy": @"cym", @"da": @"dan", @"de": @"deu", @"el": @"ell", @"en": @"eng", @"es": @"spa", @"et": @"est", @"eu": @"eus", @"fa": @"fas", @"fi": @"fin", @"fil": @"fil", @"fr": @"fra", @"ga": @"gle", @"gl": @"glg", @"gu": @"guj", @"he": @"heb", @"iw": @"heb", @"hi": @"hin", @"hr": @"hrv", @"hu": @"hun", @"hy": @"hye", @"id": @"ind", @"is": @"isl", @"it": @"ita", @"ja": @"jpn", @"jv": @"jav", @"ka": @"kat", @"kk": @"kaz", @"km": @"khm", @"kn": @"kan", @"ko": @"kor", @"ku": @"kur", @"ky": @"kir", @"lo": @"lao", @"lt": @"lit", @"lv": @"lav", @"mk": @"mkd", @"ml": @"mal", @"mn": @"mon", @"mr": @"mar", @"ms": @"msa", @"my": @"mya", @"ne": @"nep", @"nl": @"nld", @"no": @"nor", @"nb": @"nob", @"pa": @"pan", @"pl": @"pol", @"ps": @"pus", @"pt": @"por", @"ro": @"ron", @"ru": @"rus", @"si": @"sin", @"sk": @"slk", @"sl": @"slv", @"so": @"som", @"sq": @"sqi", @"sr": @"srp", @"sv": @"swe", @"sw": @"swa", @"ta": @"tam", @"te": @"tel", @"th": @"tha", @"tl": @"tgl", @"tr": @"tur", @"uk": @"ukr", @"ur": @"urd", @"uz": @"uzb", @"vi": @"vie", @"zh": @"zho", @"zu": @"zul"};
    });
    return base.length != 0 ? codes[base] : nil;
}

@implementation YTKACEFFmpegMuxer

+ (void)remuxAudioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
           completion:(YTKACEFFmpegCompletion)completion {
    [self remuxAudioURL:audioURL outputURL:outputURL startTime:0.0 endTime:0.0
             completion:completion];
}

+ (void)remuxAudioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
           completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        av_log_set_level(AV_LOG_ERROR);
        NSError *error = YTKACERemuxAudio(audioURL, outputURL, startTime, endTime);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
           completion:(YTKACEFFmpegCompletion)completion {
    [self remuxVideoURL:videoURL audioURL:audioURL outputURL:outputURL
              startTime:0.0 endTime:0.0 completion:completion];
}

+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
           completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        av_log_set_level(AV_LOG_ERROR);
        NSError *error = YTKACERemux(videoURL, audioURL, outputURL, startTime, endTime,
            NO, 1.0);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

+ (void)remuxVideoURL:(NSURL *)videoURL
             audioURL:(NSURL *)audioURL
            outputURL:(NSURL *)outputURL
            startTime:(NSTimeInterval)startTime
              endTime:(NSTimeInterval)endTime
          audioPrecut:(BOOL)audioPrecut
           videoSpeed:(double)videoSpeed
           completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        av_log_set_level(AV_LOG_ERROR);
        NSError *error = YTKACERemux(videoURL, audioURL, outputURL, startTime, endTime,
            audioPrecut, videoSpeed);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

+ (NSTimeInterval)hiddenStartOfVideoURL:(NSURL *)videoURL {
    AVFormatContext *context = NULL;
    AVPacket *packet = av_packet_alloc();
    int index = -1;
    int64_t first = AV_NOPTS_VALUE;
    // What the edit list hides is read all the same, at times before zero.
    if (packet != NULL &&
        YTKACEOpenInput(videoURL, AVMEDIA_TYPE_VIDEO, &context, &index) >= 0 &&
        YTKACEReadPacket(context, index, packet) >= 0) {
        first = YTKACEPacketMicroseconds(packet->pts, context->streams[index]);
        av_packet_unref(packet);
    }
    av_packet_free(&packet);
    avformat_close_input(&context);
    return first != AV_NOPTS_VALUE && first < 0
        ? (NSTimeInterval)-first / (NSTimeInterval)AV_TIME_BASE : 0.0;
}

+ (void)normalizeMediaURL:(NSURL *)mediaURL
                outputURL:(NSURL *)outputURL
               completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        av_log_set_level(AV_LOG_ERROR);
        NSError *error = YTKACERemux(mediaURL, mediaURL, outputURL, 0.0, 0.0, NO, 1.0);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}

static BOOL YTKACEPatchTextSampleDescription(NSURL *URL,
                                             int width,
                                             int height) {
    NSMutableData *data = [NSMutableData dataWithContentsOfURL:URL];
    if (data.length < 64) return NO;
    uint8_t *bytes = (uint8_t *)data.mutableBytes;
    const NSUInteger length = data.length;
    NSUInteger patched = 0;
    for (NSUInteger index = 4; index + 46 <= length; index++) {
        if (memcmp(bytes + index, "tx3g", 4) != 0) continue;
        const NSUInteger entry = index - 4;
        const uint32_t size = ((uint32_t)bytes[entry] << 24) |
            ((uint32_t)bytes[entry + 1] << 16) |
            ((uint32_t)bytes[entry + 2] << 8) | bytes[entry + 3];
        if (size < 46 || entry + size > length) continue;
        NSUInteger cursor = entry + 16;
        if (cursor + 30 > length) continue;
        memset(bytes + cursor, 0, 4);
        cursor += 4;
        bytes[cursor++] = 0x01;
        bytes[cursor++] = 0xFF;
        memset(bytes + cursor, 0, 4);
        cursor += 4;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = (uint8_t)((height >> 8) & 0xFF);
        bytes[cursor++] = (uint8_t)(height & 0xFF);
        bytes[cursor++] = (uint8_t)((width >> 8) & 0xFF);
        bytes[cursor++] = (uint8_t)(width & 0xFF);
        memset(bytes + cursor, 0, 4);
        cursor += 4;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = 0x01;
        bytes[cursor++] = 0x00;
        bytes[cursor++] = (uint8_t)MAX(16, MIN(72, height / 20));
        bytes[cursor++] = 0xFF;
        bytes[cursor++] = 0xFF;
        bytes[cursor++] = 0xFF;
        bytes[cursor++] = 0xFF;
        patched++;
    }
    if (patched == 0) return NO;
    if (![data writeToURL:URL atomically:YES]) return NO;
    YTKACEDownloadLog(@"subs", @"patched %lu tx3g entries %dx%d",
                      (unsigned long)patched, width, height);
    return YES;
}

+ (void)muxSubtitlesIntoURL:(NSURL *)mediaURL
                       cues:(NSArray<NSDictionary *> *)cues
                   language:(NSString *)language
                  outputURL:(NSURL *)outputURL
                 completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AVFormatContext *input = NULL;
        AVFormatContext *output = NULL;
        int *streamMap = NULL;
        AVPacket *packet = NULL;
        AVStream *text = NULL;
        NSError *failure = nil;
        int textIndex = -1;
        int status = 0;
        int videoWidth = 1280;
        int videoHeight = 720;
        long written = 0;

        do {
            status = avformat_open_input(
                &input, mediaURL.fileSystemRepresentation, NULL, NULL);
            if (status < 0) {
                failure = YTKACEFFmpegError(status, @"subtitle open");
                break;
            }
            status = avformat_find_stream_info(input, NULL);
            if (status < 0) {
                failure = YTKACEFFmpegError(status, @"subtitle probe");
                break;
            }
            status = avformat_alloc_output_context2(
                &output, NULL, "mp4", outputURL.fileSystemRepresentation);
            if (status < 0 || output == NULL) {
                failure = YTKACEFFmpegError(status, @"subtitle output");
                break;
            }
            streamMap = (int *)av_calloc(input->nb_streams, sizeof(int));
            if (streamMap == NULL) {
                failure = YTKACEFFmpegError(AVERROR(ENOMEM), @"subtitle map");
                break;
            }
            for (unsigned int index = 0; index < input->nb_streams; index++) {
                AVStream *source = input->streams[index];
                const enum YTKACEFFmpegMediaType type =
                    source->codecpar->codec_type;
                if (type != AVMEDIA_TYPE_VIDEO && type != AVMEDIA_TYPE_AUDIO) {
                    streamMap[index] = -1;
                    continue;
                }
                AVStream *copy = avformat_new_stream(output, NULL);
                if (copy == NULL) {
                    failure = YTKACEFFmpegError(AVERROR(ENOMEM),
                                                @"subtitle stream");
                    break;
                }
                status = avcodec_parameters_copy(copy->codecpar,
                                                 source->codecpar);
                if (status < 0) {
                    failure = YTKACEFFmpegError(status, @"subtitle params");
                    break;
                }
                if (type == AVMEDIA_TYPE_VIDEO) {
                    if (source->codecpar->width > 0) {
                        videoWidth = source->codecpar->width;
                    }
                    if (source->codecpar->height > 0) {
                        videoHeight = source->codecpar->height;
                    }
                }
                copy->codecpar->codec_tag = 0;
                copy->time_base = source->time_base;
                streamMap[index] = (int)(output->nb_streams - 1);
            }
            if (failure != nil) break;

            text = avformat_new_stream(output, NULL);
            if (text == NULL) {
                failure = YTKACEFFmpegError(AVERROR(ENOMEM), @"subtitle track");
                break;
            }
            text->codecpar->codec_type = AVMEDIA_TYPE_SUBTITLE;
            text->codecpar->codec_id = AV_CODEC_ID_MOV_TEXT;
            text->time_base = (AVRational){1, 1000};
            text->disposition = AV_DISPOSITION_DEFAULT;
            uint8_t description[48];
            size_t cursor = 0;
            memset(description, 0, sizeof(description));
            cursor += 4;
            description[cursor++] = 0x01;
            description[cursor++] = 0xFF;
            cursor += 4;
            description[cursor++] = 0x00;
            description[cursor++] = 0x00;
            description[cursor++] = 0x00;
            description[cursor++] = 0x00;
            description[cursor++] = (uint8_t)((videoHeight >> 8) & 0xFF);
            description[cursor++] = (uint8_t)(videoHeight & 0xFF);
            description[cursor++] = (uint8_t)((videoWidth >> 8) & 0xFF);
            description[cursor++] = (uint8_t)(videoWidth & 0xFF);
            cursor += 4;
            description[cursor++] = 0x00;
            description[cursor++] = 0x01;
            description[cursor++] = 0x00;
            description[cursor++] = (uint8_t)MAX(16, MIN(72, videoHeight / 20));
            description[cursor++] = 0xFF;
            description[cursor++] = 0xFF;
            description[cursor++] = 0xFF;
            description[cursor++] = 0xFF;
            static const uint8_t fontTable[] = {
                0x00, 0x00, 0x00, 0x12, 0x66, 0x74, 0x61, 0x62,
                0x00, 0x01, 0x00, 0x01, 0x05, 0x53, 0x65, 0x72,
                0x69, 0x66
            };
            memcpy(description + cursor, fontTable, sizeof(fontTable));
            cursor += sizeof(fontTable);

            text->codecpar->extradata = (uint8_t *)av_mallocz(
                cursor + AV_INPUT_BUFFER_PADDING_SIZE);
            if (text->codecpar->extradata == NULL) {
                failure = YTKACEFFmpegError(AVERROR(ENOMEM),
                                            @"subtitle extradata");
                break;
            }
            memcpy(text->codecpar->extradata, description, cursor);
            text->codecpar->extradata_size = (int)cursor;
            text->codecpar->width = videoWidth;
            text->codecpar->height = videoHeight;
            YTKACEDownloadLog(@"subs", @"tx3g desc %zu bytes box=%dx%d",
                              cursor, videoWidth, videoHeight);
            NSString *mp4Language = YTKACEMP4LanguageCode(language);
            if (mp4Language.length != 0) {
                av_dict_set(&text->metadata, "language", mp4Language.UTF8String, 0);
            }
            textIndex = (int)(output->nb_streams - 1);

            if (!(output->oformat->flags & AVFMT_NOFILE)) {
                status = avio_open(&output->pb,
                                   outputURL.fileSystemRepresentation,
                                   AVIO_FLAG_WRITE);
                if (status < 0) {
                    failure = YTKACEFFmpegError(status, @"subtitle avio");
                    break;
                }
            }
            status = avformat_write_header(output, NULL);
            if (status < 0) {
                failure = YTKACEFFmpegError(status, @"subtitle header");
                break;
            }

            packet = av_packet_alloc();
            if (packet == NULL) {
                failure = YTKACEFFmpegError(AVERROR(ENOMEM), @"subtitle packet");
                break;
            }
            while (av_read_frame(input, packet) >= 0) {
                const int mapped = streamMap[packet->stream_index];
                if (mapped < 0) {
                    av_packet_unref(packet);
                    continue;
                }
                AVStream *source = input->streams[packet->stream_index];
                AVStream *destination = output->streams[mapped];
                av_packet_rescale_ts(packet, source->time_base,
                                     destination->time_base);
                packet->stream_index = mapped;
                packet->pos = -1;
                if (av_interleaved_write_frame(output, packet) < 0) {
                    av_packet_unref(packet);
                    break;
                }
                av_packet_unref(packet);
            }

            for (NSDictionary *cue in YTKACENormalizedCues(cues)) {
                NSString *value = cue[@"text"];
                if (![value isKindOfClass:NSString.class] || value.length == 0) {
                    continue;
                }
                NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
                if (utf8.length == 0 || utf8.length > 0xFFFF) continue;
                const double start = [cue[@"start"] doubleValue];
                const double end = [cue[@"end"] doubleValue];
                if (end <= start) continue;
                if (av_new_packet(packet, (int)utf8.length + 2) < 0) continue;
                packet->data[0] = (uint8_t)((utf8.length >> 8) & 0xFF);
                packet->data[1] = (uint8_t)(utf8.length & 0xFF);
                memcpy(packet->data + 2, utf8.bytes, utf8.length);
                packet->stream_index = textIndex;
                packet->pts = (int64_t)(start * 1000.0);
                packet->dts = packet->pts;
                packet->duration = (int64_t)((end - start) * 1000.0);
                packet->pos = -1;
                const int rc = av_interleaved_write_frame(output, packet);
                if (rc < 0) {
                    YTKACEDownloadLog(@"subs", @"cue write failed: %@",
                                      YTKACEFFmpegMessage(rc));
                    av_packet_unref(packet);
                    break;
                }
                written++;
                av_packet_unref(packet);
            }

            status = av_write_trailer(output);
            if (status < 0) {
                failure = YTKACEFFmpegError(status, @"subtitle trailer");
            }
        } while (0);

        if (packet != NULL) av_packet_free(&packet);
        if (streamMap != NULL) av_free(streamMap);
        if (input != NULL) avformat_close_input(&input);
        if (output != NULL) {
            if (output->pb != NULL && !(output->oformat->flags & AVFMT_NOFILE)) {
                avio_closep(&output->pb);
            }
            avformat_free_context(output);
        }
        if (failure != nil) {
            [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
            YTKACEDownloadLog(@"subs", @"mux failed: %@",
                              failure.localizedDescription);
        } else {
            YTKACEDownloadLog(@"subs", @"muxed %ld/%lu cues written",
                              (long)written, (unsigned long)cues.count);
            if (!YTKACEPatchTextSampleDescription(outputURL, videoWidth,
                                                  videoHeight)) {
                YTKACEDownloadLog(@"subs", @"tx3g patch skipped");
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(failure); });
    });
}

+ (void)embedArtworkData:(NSData *)artworkData
                 mediaURL:(NSURL *)mediaURL
               completion:(YTKACEFFmpegCompletion)completion {
    if (artworkData.length == 0 || mediaURL == nil) {
        completion(YTKACEFFmpegError(AVERROR(EINVAL), @"Read artwork"));
        return;
    }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:mediaURL options:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc]
        initWithAsset:asset presetName:AVAssetExportPresetPassthrough];
    if (exporter == nil) {
        completion(YTKACEFFmpegError(AVERROR_UNKNOWN, @"Create artwork export"));
        return;
    }
    NSString *extension = mediaURL.pathExtension.lowercaseString;
    AVFileType outputType = [extension isEqualToString:@"m4a"]
        ? AVFileTypeAppleM4A : AVFileTypeMPEG4;
    if (![exporter.supportedFileTypes containsObject:outputType]) {
        completion(YTKACEFFmpegError(AVERROR(ENOTSUP), @"Embed artwork"));
        return;
    }
    NSURL *temporary = [mediaURL.URLByDeletingLastPathComponent
        URLByAppendingPathComponent:[NSString stringWithFormat:@".%@-artwork.%@",
            NSUUID.UUID.UUIDString, extension.length == 0 ? @"mp4" : extension]];
    [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
    AVMutableMetadataItem *artwork = [AVMutableMetadataItem metadataItem];
    artwork.identifier = AVMetadataCommonIdentifierArtwork;
    artwork.value = artworkData;
    artwork.dataType = @"com.apple.metadata.datatype.JPEG";
    NSMutableArray<AVMetadataItem *> *metadata = [asset.commonMetadata mutableCopy] ?:
        [NSMutableArray array];
    [metadata addObject:artwork];
    exporter.metadata = metadata;
    exporter.outputURL = temporary;
    exporter.outputFileType = outputType;
    exporter.shouldOptimizeForNetworkUse = YES;
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        NSError *error = exporter.error;
        if (exporter.status == AVAssetExportSessionStatusCompleted) {
            NSFileManager *manager = NSFileManager.defaultManager;
            copyfile(mediaURL.fileSystemRepresentation, temporary.fileSystemRepresentation,
                     NULL, COPYFILE_XATTR);
            // The library sorts by it, and a playlist's own order rests on it.
            NSDate *modified = [manager attributesOfItemAtPath:mediaURL.path error:nil].fileModificationDate;
            if (modified != nil) {
                [manager setAttributes:@{NSFileModificationDate: modified}
                          ofItemAtPath:temporary.path error:nil];
            }
            NSURL *backup = [mediaURL.URLByDeletingLastPathComponent
                URLByAppendingPathComponent:[@"." stringByAppendingString:
                    NSUUID.UUID.UUIDString]];
            if (![manager moveItemAtURL:mediaURL toURL:backup error:&error] ||
                ![manager moveItemAtURL:temporary toURL:mediaURL error:&error]) {
                if (![manager fileExistsAtPath:mediaURL.path]) {
                    [manager moveItemAtURL:backup toURL:mediaURL error:nil];
                }
            } else {
                [manager removeItemAtURL:backup error:nil];
            }
        }
        [NSFileManager.defaultManager removeItemAtURL:temporary error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    }];
}


+ (void)videoFromAudioURL:(NSURL *)audioURL
             artworkData:(NSData *)artworkData
                outputURL:(NSURL *)outputURL
                 progress:(YTKACEFFmpegProgress)progress
               completion:(YTKACEFFmpegCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSError *error = YTKACEAudioToVideo(audioURL, artworkData, outputURL,
                                            progress);
        YTKACEDownloadLog(@"convert", @"audio video elapsed=%.1fs error=%@",
            CFAbsoluteTimeGetCurrent() - started,
            error.localizedDescription ?: @"none");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
    });
}


@end
