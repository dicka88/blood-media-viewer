#include <malloc/malloc.h>
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <VideoToolbox/VideoToolbox.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avstring.h>
#include <libavutil/display.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_videotoolbox.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include "codecs.h"

enum { VcRate = 48000, VcMaxSide = 2560 };
static const int64_t VcMaxQueued = 256 << 20;

// ---- Opening ---------------------------------------------------------------

static AVFormatContext *vc_format(const char *path) {
    AVFormatContext *fmt = NULL;
    AVDictionary *options = NULL;
    // A file never makes the app read another one, or the network.
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    char *url = av_asprintf("file:%s", path);
    // Some picture formats have no signature, only an extension: "pcx" is "pcx_pipe".
    const char *dot = strrchr(path, '.');
    char *name = av_asprintf("%s_pipe", dot ? dot + 1 : "");
    for (char *c = name; *c; c++) *c = (char)av_tolower(*c);
    int failed = avformat_open_input(&fmt, url, NULL, &options);
    if (failed < 0) {
        const AVInputFormat *picture = av_find_input_format(name);
        if (picture) failed = avformat_open_input(&fmt, url, picture, &options);
    }
    av_free(name);
    av_dict_free(&options);
    av_free(url);
    if (failed < 0) return NULL;
    if (avformat_find_stream_info(fmt, NULL) < 0) avformat_close_input(&fmt);
    return fmt;
}

// For a decoder on the video unit; `opaque` tells that the unit turned the stream down.
static enum AVPixelFormat vc_pick(AVCodecContext *ctx, const enum AVPixelFormat *formats) {
    for (const enum AVPixelFormat *f = formats; *f != AV_PIX_FMT_NONE; f++) {
        if (*f == AV_PIX_FMT_VIDEOTOOLBOX) return *f;
    }
    *(bool *)ctx->opaque = true;
    return AV_PIX_FMT_NONE;
}

static bool vc_has_hardware(const AVCodec *codec) {
    const AVCodecHWConfig *config;
    for (int i = 0; codec && (config = avcodec_get_hw_config(codec, i)); i++) {
        if (config->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) return true;
    }
    return false;
}

// Opens a decoder. With `refused`, which must outlive it, on the chip's video unit if that can do it.
static AVCodecContext *vc_codec(AVFormatContext *fmt, int stream, bool *refused) {
    if (stream < 0) return NULL;
    AVCodecParameters *par = fmt->streams[stream]->codecpar;
    const AVCodec *codec = avcodec_find_decoder(par->codec_id);
    bool hardware = refused != NULL;
    if (hardware) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9);
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1);
        });
        // dav1d comes first for AV1, but M3 and later chips have a unit for it.
        if (par->codec_id == AV_CODEC_ID_AV1 && VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) codec = avcodec_find_decoder_by_name("av1");
        hardware = vc_has_hardware(codec);
    }
    AVCodecContext *ctx = codec ? avcodec_alloc_context3(codec) : NULL;
    if (!ctx) return NULL;
    avcodec_parameters_to_context(ctx, par);
    ctx->pkt_timebase = fmt->streams[stream]->time_base;
    hardware = hardware && av_hwdevice_ctx_create(&ctx->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0;
    if (hardware) {
        ctx->opaque = refused;
        ctx->get_format = vc_pick;
    }
    // Threads only add delay and memory to the video unit.
    ctx->thread_count = hardware || par->codec_type == AVMEDIA_TYPE_AUDIO ? 1 : (int)MIN(8, NSProcessInfo.processInfo.activeProcessorCount);
    if (avcodec_open2(ctx, codec, NULL) < 0) avcodec_free_context(&ctx);
    return ctx;
}

// ---- Frames to pixel buffers -----------------------------------------------

typedef struct {
    struct SwsContext *sws;
    VTPixelTransferSessionRef transfer;
    VTPixelRotationSessionRef rotation;
    CVPixelBufferPoolRef pool;
    int w, h;
} VcConverter;

static void vc_converter_free(VcConverter *c) {
    sws_freeContext(c->sws);
    if (c->transfer) {
        VTPixelTransferSessionInvalidate(c->transfer);
        CFRelease(c->transfer);
    }
    if (c->rotation) {
        VTPixelRotationSessionInvalidate(c->rotation);
        CFRelease(c->rotation);
    }
    CVPixelBufferPoolRelease(c->pool);
    *c = (VcConverter){0};
}

static NSDictionary *vc_attributes(OSType type, int w, int h) {
    return @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(type),
        (id)kCVPixelBufferWidthKey : @(w),
        (id)kCVPixelBufferHeightKey : @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
    };
}

static CVPixelBufferRef vc_new_buffer(OSType type, int w, int h) CF_RETURNS_RETAINED {
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferCreate(NULL, w, h, type, (__bridge CFDictionaryRef)vc_attributes(type, w, h), &buffer);
    return buffer;
}

// Copies a frame decoded in software into a buffer the system can convert.
static CVPixelBufferRef vc_upload(VcConverter *c, AVFrame *f) CF_RETURNS_RETAINED {
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(f->format);
    if (!desc) return NULL;
    bool rgb = (desc->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL)) || desc->nb_components < 3;
    bool odd = (f->width | f->height) & 1;
    bool deep = !rgb && desc->comp[0].depth > 8;
    enum AVPixelFormat to = rgb || odd ? AV_PIX_FMT_BGRA : deep ? AV_PIX_FMT_P010 : AV_PIX_FMT_NV12;
    OSType type = to == AV_PIX_FMT_BGRA ? kCVPixelFormatType_32BGRA
                  : deep ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    c->sws = sws_getCachedContext(c->sws, f->width, f->height, f->format, f->width, f->height, to, SWS_BILINEAR | SWS_ACCURATE_RND, NULL, NULL, NULL);
    CVPixelBufferRef buffer = c->sws ? vc_new_buffer(type, f->width, f->height) : NULL;
    if (!buffer) return NULL;
    const int *matrix = sws_getCoefficients(f->colorspace == AVCOL_SPC_UNSPECIFIED ? SWS_CS_ITU601 : (int)f->colorspace);
    bool full = f->color_range == AVCOL_RANGE_JPEG || rgb;
    sws_setColorspaceDetails(c->sws, matrix, full, matrix, to == AV_PIX_FMT_BGRA, 0, 1 << 16, 1 << 16);
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *data[4] = {0};
    int stride[4] = {0};
    if (to == AV_PIX_FMT_BGRA) {
        data[0] = CVPixelBufferGetBaseAddress(buffer);
        stride[0] = (int)CVPixelBufferGetBytesPerRow(buffer);
    } else {
        for (int i = 0; i < 2; i++) {
            data[i] = CVPixelBufferGetBaseAddressOfPlane(buffer, i);
            stride[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, i);
        }
    }
    sws_scale(c->sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, data, stride);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static void vc_tag(CVPixelBufferRef buffer, CFStringRef primaries, CFStringRef transfer) {
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, kCVAttachmentMode_ShouldPropagate);
}

// The frame as the decoder made it, marked with its colours.
static CVPixelBufferRef vc_source(VcConverter *c, AVFrame *f, AVRational sar) CF_RETURNS_RETAINED {
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(f->format);
    bool decoded = f->format == AV_PIX_FMT_VIDEOTOOLBOX;
    bool rgb = !decoded && desc && ((desc->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL)) || desc->nb_components < 3);
    bool hd = f->height >= 720;
    if (f->color_primaries == AVCOL_PRI_UNSPECIFIED) f->color_primaries = hd || rgb ? AVCOL_PRI_BT709 : AVCOL_PRI_SMPTE170M;
    if (f->color_trc == AVCOL_TRC_UNSPECIFIED) f->color_trc = rgb ? AVCOL_TRC_IEC61966_2_1 : AVCOL_TRC_BT709;
    if (f->colorspace == AVCOL_SPC_UNSPECIFIED) f->colorspace = hd ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;
    CVPixelBufferRef source = decoded ? CVPixelBufferRetain((CVPixelBufferRef)f->data[3]) : vc_upload(c, f);
    if (!source) return NULL;
    if (rgb) vc_tag(source, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferTransferFunction_sRGB);
    else av_vt_pixbuf_set_attachments(NULL, source, f);
    if (sar.num > 0 && sar.den > 0 && sar.num != sar.den) {
        NSDictionary *shape = @{(id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey : @(sar.num),
                                (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey : @(sar.den)};
        CVBufferSetAttachment(source, kCVImageBufferPixelAspectRatioKey, (__bridge CFDictionaryRef)shape, kCVAttachmentMode_ShouldPropagate);
    }
    return source;
}

// A copy for the toolkit: in Display P3, no larger than a texture needs to be,
// with square pixels and turned as the file asks.
static CVPixelBufferRef vc_convert(VcConverter *c, CVPixelBufferRef source, double sar, int turns) CF_RETURNS_RETAINED {
    double wide = CVPixelBufferGetWidth(source) * sar, high = CVPixelBufferGetHeight(source);
    double scale = MIN(1.0, VcMaxSide / MAX(wide, high));
    int w = MAX(1, (int)lround(wide * scale)), h = MAX(1, (int)lround(high * scale));
    if (!c->transfer) {
        VTPixelTransferSessionCreate(NULL, &c->transfer);
        VTSessionSetProperty(c->transfer, kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Normal);
        VTSessionSetProperty(c->transfer, kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_P3_D65);
        VTSessionSetProperty(c->transfer, kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_sRGB);
    }
    if (!c->pool || c->w != w || c->h != h) {
        CVPixelBufferPoolRelease(c->pool);
        c->pool = NULL;
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)vc_attributes(kCVPixelFormatType_32BGRA, w, h), &c->pool);
        c->w = w;
        c->h = h;
    }
    CVPixelBufferRef out = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, c->pool, &out);
    OSStatus failed = out ? VTPixelTransferSessionTransferImage(c->transfer, source, out) : -1;
    if (failed) {
        CVPixelBufferRelease(out);
        return NULL;
    }
    vc_tag(out, kCVImageBufferColorPrimaries_P3_D65, kCVImageBufferTransferFunction_sRGB);
    if (turns == 0) return out;
    if (!c->rotation) VTPixelRotationSessionCreate(NULL, &c->rotation);
    VTSessionSetProperty(c->rotation, kVTPixelRotationPropertyKey_Rotation,
                         turns == 1 ? kVTRotation_CW90 : turns == 2 ? kVTRotation_180 : kVTRotation_CCW90);
    CVPixelBufferRef turned = vc_new_buffer(kCVPixelFormatType_32BGRA, turns == 2 ? w : h, turns == 2 ? h : w);
    if (turned && VTPixelRotationSessionRotateImage(c->rotation, out, turned) == noErr) {
        vc_tag(turned, kCVImageBufferColorPrimaries_P3_D65, kCVImageBufferTransferFunction_sRGB);
        CVPixelBufferRelease(out);
        return turned;
    }
    CVPixelBufferRelease(turned);
    return out;
}

static double vc_shape(AVRational sar) { return sar.num > 0 && sar.den > 0 ? av_q2d(sar) : 1.0; }

// Clockwise quarter turns the file asks for.
static int vc_turns(AVStream *s) {
    const AVPacketSideData *side = av_packet_side_data_get(s->codecpar->coded_side_data, s->codecpar->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    if (!side || side->size < 9 * sizeof(int32_t)) return 0;
    double angle = av_display_rotation_get((const int32_t *)side->data);
    return isnan(angle) ? 0 : (((int)lround(-angle / 90)) % 4 + 4) % 4;
}

// ---- Stills ------------------------------------------------------------------

// A picture with transparency, as premultiplied BGRA.
static CVPixelBufferRef vc_clear_picture(AVFrame *f) CF_RETURNS_RETAINED {
    struct SwsContext *sws = sws_getContext(f->width, f->height, f->format, f->width, f->height, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    CVPixelBufferRef buffer = sws ? vc_new_buffer(kCVPixelFormatType_32BGRA, f->width, f->height) : NULL;
    if (buffer) {
        CVPixelBufferLockBaseAddress(buffer, 0);
        uint8_t *data[4] = {CVPixelBufferGetBaseAddress(buffer)};
        int stride[4] = {(int)CVPixelBufferGetBytesPerRow(buffer)};
        sws_scale(sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, data, stride);
        vImage_Buffer pixels = {data[0], (vImagePixelCount)f->height, (vImagePixelCount)f->width, (size_t)stride[0]};
        vImagePremultiplyData_BGRA8888(&pixels, &pixels, kvImageNoFlags);
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        vc_tag(buffer, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferTransferFunction_sRGB);
    }
    sws_freeContext(sws);
    return buffer;
}

// `hardware` tells on return whether the video unit was used, so that the
// processor is worth a try when nothing came out.
static CVPixelBufferRef vc_picture(const char *path, double seconds, bool *clear, bool *hardware) CF_RETURNS_RETAINED {
    bool refused = false;
    AVFormatContext *fmt = vc_format(path);
    if (!fmt) return NULL;
    CVPixelBufferRef out = NULL;
    int at = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    AVCodecContext *ctx = vc_codec(fmt, at, *hardware ? &refused : NULL);
    *hardware = ctx && ctx->hw_device_ctx;
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc(), *kept = av_frame_alloc();
    if (ctx) {
        AVStream *s = fmt->streams[at];
        double start = s->start_time == AV_NOPTS_VALUE ? 0 : s->start_time * av_q2d(s->time_base);
        // Bad packets are skipped, but not for ever.
        for (int tries = 0, done = 0; !done && !refused && tries < 2000; tries++) {
            int ended = av_read_frame(fmt, packet) < 0;
            if (!ended && packet->stream_index != at) {
                av_packet_unref(packet);
                continue;
            }
            avcodec_send_packet(ctx, ended ? NULL : packet);
            av_packet_unref(packet);
            while (!done && avcodec_receive_frame(ctx, frame) >= 0) {
                av_frame_unref(kept);
                av_frame_move_ref(kept, frame);
                int64_t pts = kept->best_effort_timestamp;
                done = pts == AV_NOPTS_VALUE || pts * av_q2d(s->time_base) - start >= seconds;
            }
            if (ended) break;
        }
        if (kept->width > 0) {
            const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(kept->format);
            bool single = s->nb_frames == 1 || !(fmt->duration > 0) || strstr(fmt->iformat->name, "_pipe");
            if (single && desc && desc->flags & (AV_PIX_FMT_FLAG_ALPHA | AV_PIX_FMT_FLAG_PAL)) {
                *clear = true;
                out = vc_clear_picture(kept);
            } else {
                VcConverter c = {0};
                AVRational sar = av_guess_sample_aspect_ratio(fmt, s, kept);
                CVPixelBufferRef source = vc_source(&c, kept, sar);
                if (source) out = vc_convert(&c, source, vc_shape(sar), vc_turns(s));
                CVPixelBufferRelease(source);
                vc_converter_free(&c);
            }
        }
    }
    av_frame_free(&kept);
    av_frame_free(&frame);
    av_packet_free(&packet);
    avcodec_free_context(&ctx);
    avformat_close_input(&fmt);
    return out;
}

static CVPixelBufferRef vc_still(const char *path, double seconds, bool *clear) CF_RETURNS_RETAINED {
    *clear = false;
    bool hardware = true;
    CVPixelBufferRef out = vc_picture(path, seconds, clear, &hardware);
    if (!out && hardware) {
        hardware = false;
        out = vc_picture(path, seconds, clear, &hardware);
    }
    // A decoder frees hundreds of megabytes that malloc would keep for later.
    malloc_zone_pressure_relief(NULL, 0);
    return out;
}

static bool vc_describe(const char *path, char *out, size_t cap, int *w, int *h, double *seconds) {
    AVFormatContext *fmt = vc_format(path);
    if (!fmt) return false;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    int v = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int a = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, v, NULL, 0);
    *w = *h = 0;
    *seconds = fmt->duration > 0 ? (double)fmt->duration / AV_TIME_BASE : 0;
    if (v >= 0) {
        AVStream *s = fmt->streams[v];
        *w = s->codecpar->width;
        *h = s->codecpar->height;
        [parts addObject:@(avcodec_get_name(s->codecpar->codec_id)).uppercaseString];
        double fps = av_q2d(s->avg_frame_rate);
        if (*seconds > 0 && fps > 0 && fps < 1000) [parts addObject:[NSString stringWithFormat:@"%.4g fps", fps]];
    }
    if (a >= 0) [parts addObject:@(avcodec_get_name(fmt->streams[a]->codecpar->codec_id)).uppercaseString];
    strlcpy(out, [parts componentsJoinedByString:@", "].UTF8String, cap);
    avformat_close_input(&fmt);
    return v >= 0;
}

// ---- Playing -----------------------------------------------------------------

@interface VcFrame : NSObject {
  @public
    CVPixelBufferRef buffer;
    double pts, shape;
}
@end
@implementation VcFrame
- (void)dealloc { CVPixelBufferRelease(buffer); }
@end

// One thread reads and decodes. Frames go to a system layer, which shows them
// by the clock of the synchronizer, or wait until the main thread takes them to
// draw something over the video. The synchronizer also plays the sound.
@interface VcPlayer : NSObject {
  @public
    NSCondition *lock;
    AVSampleBufferRenderSynchronizer *sync;
    AVSampleBufferAudioRenderer *sound;
    AVSampleBufferDisplayLayer *screen; // nil if the layer can not show this file
    AVSampleBufferVideoRenderer *picture;
    VcConverter converter; // for the main thread

    // Guarded by `lock`.
    NSMutableArray<VcFrame *> *frames;
    double seek_to, start_at;
    BOOL seeking, ready, playing, closing, video_done, sound_done, first, loop;
    BOOL direct;  // frames go to the layer
    BOOL again;   // the main thread needs `current` once more
    VcFrame *current;
    float speed;
    double end, duration, shown;

    // Used by the decoding thread only.
    AVFormatContext *fmt;
    AVCodecContext *video, *audio;
    int video_at, audio_at, turns;
    double origin, frame_time, next_pts, sound_end, wanted;
    BOOL file_done;
    NSMutableArray<NSValue *> *video_packets, *audio_packets;
    int64_t queued;
    VcConverter upload;
    SwrContext *swr;
    AVFrame *frame, *last;
    BOOL video_drained, audio_drained;
    BOOL searching; // the frame a seek asked for is not there yet
    bool refused;
    int failures, ahead;
}
@end

@implementation VcPlayer

- (double)now { return CMTimeGetSeconds(sync.currentTime); }

// Hands a frame to the layer. Call with the lock held.
- (void)present:(VcFrame *)f now:(BOOL)now {
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, f->buffer, &format) != noErr) return;
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMakeWithSeconds(f->pts, 90000), kCMTimeInvalid};
    CMSampleBufferCreateReadyWithImageBuffer(NULL, f->buffer, format, &timing, &sample);
    CFRelease(format);
    if (!sample) return;
    if (now) {
        CFArrayRef list = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(list, 0), kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }
    if (picture.status == AVQueuedSampleBufferRenderingStatusFailed) [picture flush];
    [picture enqueueSampleBuffer:sample];
    CFRelease(sample);
}

- (void)dropPackets:(NSMutableArray<NSValue *> *)list {
    for (NSValue *v in list) {
        AVPacket *p = v.pointerValue;
        queued -= p->size;
        av_packet_free(&p);
    }
    [list removeAllObjects];
}

// The next packet of a stream; packets of the other one wait in their list.
- (AVPacket *)packetFrom:(NSMutableArray<NSValue *> *)list {
    while (!list.count && !file_done) {
        AVPacket *p = av_packet_alloc();
        int got = av_read_frame(fmt, p);
        if (got == AVERROR(EAGAIN)) {
            av_packet_free(&p);
            continue;
        }
        if (got < 0) {
            av_packet_free(&p);
            file_done = YES;
            break;
        }
        NSMutableArray *into = p->stream_index == video_at ? video_packets : audio && p->stream_index == audio_at ? audio_packets : nil;
        if (!into || (into != list && queued > VcMaxQueued)) {
            av_packet_free(&p);
            continue;
        }
        queued += p->size;
        [into addObject:[NSValue valueWithPointer:p]];
    }
    if (!list.count) return NULL;
    AVPacket *p = list.firstObject.pointerValue;
    [list removeObjectAtIndex:0];
    queued -= p->size;
    return p;
}

// Decodes until the stream gives one frame; NO at its end.
- (BOOL)decode:(AVCodecContext *)ctx from:(NSMutableArray<NSValue *> *)list drained:(BOOL *)drained {
    for (;;) {
        int got = avcodec_receive_frame(ctx, frame);
        if (got >= 0) {
            if (ctx == video) failures = 0;
            return YES;
        }
        if (got == AVERROR_EOF) return NO;
        if (*drained) return NO;
        AVPacket *p = [self packetFrom:list];
        if (!p) *drained = YES;
        int sent = avcodec_send_packet(ctx, p);
        av_packet_free(&p);
        if (ctx != video || !ctx->hw_device_ctx || (!refused && ((sent >= 0 && got == AVERROR(EAGAIN)) || ++failures < 12))) continue;
        // The video unit does not know this kind of stream, or gives up on
        // damage that the software decoder can skip.
        AVCodecContext *software = vc_codec(fmt, video_at, NULL);
        if (!software) continue;
        avcodec_free_context(&video);
        video = ctx = software;
        if (refused && next_pts < wanted + 0.5) {
            [self startAt:wanted];
            [lock lock];
            sound_done = audio == NULL;
            [lock unlock];
        }
        refused = false;
    }
}

- (void)addFrame:(AVFrame *)f at:(double)pts {
    AVRational sar = av_guess_sample_aspect_ratio(fmt, fmt->streams[video_at], f);
    CVPixelBufferRef buffer = vc_source(&upload, f, sar);
    if (!buffer) return;
    VcFrame *made = [VcFrame new];
    made->buffer = buffer;
    made->pts = pts;
    made->shape = vc_shape(sar);
    [lock lock];
    if (!seeking) [frames addObject:made];
    if (direct) [self present:made now:seeking];
    // While the slider is dragged on, this is what there is to see.
    if (seeking) {
        current = made;
        again = !direct;
    }
    [lock unlock];
    searching = NO;
}

- (void)stepVideo {
    if (![self decode:video from:video_packets drained:&video_drained]) {
        // A seek past the last frame shows that one.
        if (last->width > 0) [self addFrame:last at:wanted];
        av_frame_unref(last);
        searching = NO;
        [lock lock];
        video_done = YES;
        end = MAX(end, next_pts);
        [lock unlock];
        return;
    }
    AVRational base = fmt->streams[video_at]->time_base;
    double pts = frame->best_effort_timestamp == AV_NOPTS_VALUE ? next_pts : frame->best_effort_timestamp * av_q2d(base) - origin;
    double length = frame->duration > 0 ? frame->duration * av_q2d(base) : frame_time;
    next_pts = pts + length;
    if (pts + length * 0.5 <= wanted) {
        av_frame_unref(last);
        av_frame_move_ref(last, frame);
        return;
    }
    av_frame_unref(last);
    // A frame whose time has passed is not worth converting, but some must show.
    [lock lock];
    BOOL late = ready && playing && !first && frames.count == 0 && pts < [self now] - 0.1 && pts < shown + 0.25;
    [lock unlock];
    if (!late) [self addFrame:frame at:pts];
    av_frame_unref(frame);
}

- (void)stepSound {
    if (![self decode:audio from:audio_packets drained:&audio_drained]) {
        [lock lock];
        sound_done = YES;
        end = MAX(end, sound_end);
        [lock unlock];
        return;
    }
    AVRational base = fmt->streams[audio_at]->time_base;
    double pts = frame->best_effort_timestamp == AV_NOPTS_VALUE ? sound_end : frame->best_effort_timestamp * av_q2d(base) - origin;
    AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
    // Cheap when nothing changed; some files switch layout on the way.
    if (!swr || swr_is_initialized(swr) == 0 || audio->opaque != (void *)(intptr_t)(frame->sample_rate * 64 + frame->ch_layout.nb_channels)) {
        swr_free(&swr);
        if (frame->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC) av_channel_layout_default(&frame->ch_layout, frame->ch_layout.nb_channels);
        if (swr_alloc_set_opts2(&swr, &stereo, AV_SAMPLE_FMT_FLT, VcRate, &frame->ch_layout, frame->format, frame->sample_rate, 0, NULL) < 0 || swr_init(swr) < 0) {
            swr_free(&swr);
            av_frame_unref(frame);
            return;
        }
        audio->opaque = (void *)(intptr_t)(frame->sample_rate * 64 + frame->ch_layout.nb_channels);
    }
    int room = swr_get_out_samples(swr, frame->nb_samples);
    float *samples = malloc((size_t)MAX(1, room) * 2 * sizeof(float));
    int count = swr_convert(swr, (uint8_t *[]){(uint8_t *)samples}, room, (const uint8_t **)frame->extended_data, frame->nb_samples);
    av_frame_unref(frame);
    // Samples follow each other without gaps unless the file really has one.
    if (fabs(pts - sound_end) > 0.08) sound_end = pts;
    double from = sound_end;
    sound_end += MAX(0, count) / (double)VcRate;
    if (count <= 0 || sound_end <= wanted) {
        free(samples);
        return;
    }
    static CMAudioFormatDescriptionRef format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AudioStreamBasicDescription d = {VcRate, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0};
        CMAudioFormatDescriptionCreate(NULL, &d, 0, NULL, 0, NULL, NULL, &format);
    });
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    size_t size = (size_t)count * 8;
    // The block buffer takes over `samples`.
    if (CMBlockBufferCreateWithMemoryBlock(NULL, samples, size, kCFAllocatorMalloc, NULL, 0, size, 0, &block) != noErr) {
        free(samples);
        return;
    }
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, count, CMTimeMakeWithSeconds(from, VcRate), NULL, &sample);
    if (sample) {
        [sound enqueueSampleBuffer:sample];
        CFRelease(sample);
    }
    CFRelease(block);
}

- (void)startAt:(double)to {
    int64_t ts = (int64_t)((to + origin) * AV_TIME_BASE);
    if (avformat_seek_file(fmt, -1, INT64_MIN, ts, ts, 0) < 0 && av_seek_frame(fmt, -1, ts, AVSEEK_FLAG_BACKWARD) < 0) {
        // Streams without an index can only start over.
        av_seek_frame(fmt, -1, 0, AVSEEK_FLAG_BYTE);
    }
    [self dropPackets:video_packets];
    [self dropPackets:audio_packets];
    avcodec_flush_buffers(video);
    if (audio) avcodec_flush_buffers(audio);
    if (swr) swr_init(swr);
    av_frame_unref(last);
    [sound flush];
    [picture flush];
    searching = YES;
    file_done = video_drained = audio_drained = NO;
    wanted = to;
    next_pts = sound_end = to;
}

- (void)run {
    @autoreleasepool {
        for (;;) {
            @autoreleasepool {
                [lock lock];
                if (closing) {
                    [lock unlock];
                    break;
                }
                BOOL seek = seeking && !searching;
                double to = seek_to;
                if (seek) {
                    seeking = NO;
                    video_done = NO;
                    sound_done = audio == NULL;
                    [frames removeAllObjects];
                }
                [lock unlock];
                if (seek) [self startAt:to];

                [lock lock];
                double now = ready ? [self now] : start_at;
                while (direct && ready && frames.count && frames[0]->pts <= now) {
                    current = frames[0];
                    shown = current->pts;
                    first = NO;
                    [frames removeObjectAtIndex:0];
                }
                if (!seeking && ready && playing && video_done && sound_done && !frames.count && now >= end) {
                    duration = end;
                    if (loop) {
                        [self seekTo:0];
                    } else {
                        playing = NO;
                        [sync setRate:0 time:CMTimeMakeWithSeconds(end, 90000)];
                    }
                }
                BOOL need_video = !video_done && frames.count < (NSUInteger)ahead;
                BOOL need_sound = !sound_done && sound_end < now + 0.5 * MAX(1.0f, speed) + 0.3;
                if (!seeking && !ready && (frames.count > 0 || video_done) && (sound_done || sound_end > start_at + 0.2)) {
                    ready = YES;
                    [sync setRate:playing ? speed : 0 time:CMTimeMakeWithSeconds(start_at, 90000)];
                }
                if ((!seeking || searching) && !need_video && !need_sound) {
                    [lock waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:playing ? 0.02 : 0.5]];
                    [lock unlock];
                    continue;
                }
                [lock unlock];
                if (need_sound) [self stepSound];
                if (need_video) [self stepVideo];
            }
        }
        [self dropPackets:video_packets];
        [self dropPackets:audio_packets];
        av_frame_free(&frame);
        av_frame_free(&last);
        swr_free(&swr);
        vc_converter_free(&upload);
        avcodec_free_context(&video);
        avcodec_free_context(&audio);
        avformat_close_input(&fmt);
        malloc_zone_pressure_relief(NULL, 0);
    }
}

// Call with the lock held.
- (void)seekTo:(double)to {
    seek_to = start_at = MAX(0.0, to);
    seeking = YES;
    ready = NO;
    first = YES;
    [frames removeAllObjects];
    [sync setRate:0 time:CMTimeMakeWithSeconds(start_at, 90000)];
    [lock signal];
}

@end

static VcMovie *vc_open(const char *path, bool play, float speed, float volume, bool muted) {
    AVFormatContext *fmt = vc_format(path);
    if (!fmt) return NULL;
    int v = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int a = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, v, NULL, 0);
    VcPlayer *p = [VcPlayer new];
    AVCodecContext *video = vc_codec(fmt, v, &p->refused);
    if (!video) {
        avformat_close_input(&fmt);
        return NULL;
    }
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        if ((int)i != v && (int)i != a) fmt->streams[i]->discard = AVDISCARD_ALL;
    }
    p->lock = [NSCondition new];
    p->frames = [NSMutableArray array];
    p->video_packets = [NSMutableArray array];
    p->audio_packets = [NSMutableArray array];
    p->fmt = fmt;
    p->video = video;
    p->audio = vc_codec(fmt, a, NULL);
    p->video_at = v;
    p->audio_at = a;
    p->turns = vc_turns(fmt->streams[v]);
    p->origin = fmt->start_time == AV_NOPTS_VALUE ? 0 : (double)fmt->start_time / AV_TIME_BASE;
    p->duration = fmt->duration > 0 ? (double)fmt->duration / AV_TIME_BASE : 0;
    AVRational rate = av_guess_frame_rate(fmt, fmt->streams[v], NULL);
    p->frame_time = rate.num > 0 && rate.den > 0 ? 1 / av_q2d(rate) : 1 / 25.0;
    // Enough for the 20 ms the thread sleeps and a slow frame after it.
    p->ahead = (int)MAX(3, MIN(10, ceil(0.1 / p->frame_time)));
    p->frame = av_frame_alloc();
    p->last = av_frame_alloc();
    p->sync = [AVSampleBufferRenderSynchronizer new];
    p->sync.delaysRateChangeUntilHasSufficientMediaData = NO;
    if (p->audio) {
        p->sound = [AVSampleBufferAudioRenderer new];
        p->sound.volume = volume;
        p->sound.muted = muted;
        p->sound.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmTimeDomain;
        [p->sync addRenderer:p->sound];
    }
    if (p->turns == 0) {
        p->screen = [AVSampleBufferDisplayLayer new];
        p->screen.videoGravity = AVLayerVideoGravityResizeAspect;
        p->picture = p->screen.sampleBufferRenderer;
        [p->sync addRenderer:p->picture];
    }
    p->speed = speed;
    p->playing = play;
    [p seekTo:0];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{ [p run]; }];
    thread.name = @"viewer.codecs";
    thread.qualityOfService = NSQualityOfServiceUserInitiated;
    [thread start];
    return (VcMovie *)CFBridgingRetain(p);
}

static void vc_close(VcMovie *m) {
    VcPlayer *p = CFBridgingRelease(m);
    [p->lock lock];
    p->closing = YES;
    p->sync.rate = 0;
    p->sound.muted = YES;
    vc_converter_free(&p->converter);
    [p->lock signal];
    [p->lock unlock];
}

static CVPixelBufferRef vc_frame(VcMovie *m, bool loop) CF_RETURNS_RETAINED {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    p->loop = loop;
    double now = p->ready ? [p now] : p->start_at;
    VcFrame *due = p->again ? p->current : nil;
    while (!p->direct && p->frames.count && (p->first || (p->ready && p->frames[0]->pts <= now + 0.004))) {
        due = p->current = p->frames[0];
        p->shown = due->pts;
        [p->frames removeObjectAtIndex:0];
        p->first = NO;
        [p->lock signal];
    }
    p->again = NO;
    [p->lock unlock];
    return due ? vc_convert(&p->converter, due->buffer, due->shape, p->turns) : NULL;
}

static CALayer *vc_layer(VcMovie *m) { return ((__bridge VcPlayer *)m)->screen; }

static void vc_direct(VcMovie *m, bool on) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    on = on && p->screen;
    if (on && !p->direct) {
        // The picture drawn so far stays below until the next frame is due.
        [p->picture flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
        for (VcFrame *f in p->frames) [p present:f now:NO];
    }
    if (!on && p->direct) p->again = p->current != nil;
    p->direct = on;
    [p->lock unlock];
}

static void vc_info(VcMovie *m, double *pos, double *seconds, bool *playing) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    *seconds = MAX(p->duration, p->end);
    *pos = MAX(0.0, p->ready ? [p now] : p->start_at);
    if (*seconds > 0) *pos = MIN(*pos, *seconds);
    *playing = p->playing;
    [p->lock unlock];
}

static void vc_play(VcMovie *m, bool on) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    p->playing = on;
    BOOL over = p->ready && p->video_done && p->sound_done && !p->frames.count && [p now] >= p->end - 0.001;
    if (on && over) [p seekTo:0];
    else if (p->ready) p->sync.rate = on ? p->speed : 0;
    [p->lock signal];
    [p->lock unlock];
}

static void vc_seek(VcMovie *m, double seconds) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    double length = MAX(p->duration, p->end);
    [p seekTo:length > 0 ? MIN(seconds, length) : seconds];
    [p->lock unlock];
}

static void vc_step(VcMovie *m, int frames) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    p->playing = NO;
    double from = p->ready ? p->shown : p->start_at;
    double to = MAX(0.0, from + frames * p->frame_time);
    // The next frames are usually decoded already.
    if (p->ready && frames > 0 && p->frames.count >= (NSUInteger)frames) {
        [p->sync setRate:0 time:CMTimeMakeWithSeconds(p->frames[(NSUInteger)frames - 1]->pts, 90000)];
    } else if (!(frames > 0 && p->video_done && !p->frames.count)) {
        [p seekTo:to];
    } else {
        p->sync.rate = 0;
    }
    [p->lock unlock];
}

static void vc_speed(VcMovie *m, float speed) {
    VcPlayer *p = (__bridge VcPlayer *)m;
    [p->lock lock];
    p->speed = speed;
    if (p->ready && p->playing) p->sync.rate = speed;
    [p->lock unlock];
}

static void vc_volume(VcMovie *m, float volume) { ((__bridge VcPlayer *)m)->sound.volume = volume; }
static void vc_mute(VcMovie *m, bool muted) { ((__bridge VcPlayer *)m)->sound.muted = muted; }

__attribute__((visibility("default"))) const VcApi *vc_api(void) {
    static const VcApi api = {vc_still, vc_describe, vc_open, vc_close, vc_frame, vc_layer, vc_direct, vc_info,
                              vc_play, vc_seek, vc_step, vc_speed, vc_volume, vc_mute};
    av_log_set_level(AV_LOG_QUIET);
    return &api;
}
