// Native media bridge: Core Image on Metal for photos, AVFoundation for video.
// The exported functions are called from the UI thread; decoding runs on a queue.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#include <unistd.h>
#include "media.h"

static NSURL *vp_url(const uint8_t *path, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    return s ? [NSURL fileURLWithPath:s] : nil;
}

static BOOL vp_is_video(NSURL *url) {
    NSString *e = url.pathExtension.lowercaseString;
    return [@[ @"mp4", @"mov", @"m4v" ] containsObject:e];
}

// One Metal-backed Core Image context does decoding, orientation, scaling and cropping.
static CIContext *vp_context(void) {
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The screen gets 8-bit sRGB, so half-float working buffers would only cost memory.
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        ctx = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
                                      options:@{
            kCIContextCacheIntermediates : @NO,
            kCIContextMemoryLimit : @64, // megabytes
            kCIContextWorkingFormat : @(kCIFormatBGRA8),
            kCIContextWorkingColorSpace : (__bridge id)srgb,
        }];
        CGColorSpaceRelease(srgb);
    });
    return ctx;
}

static NSDictionary *vp_buffer_attributes(void) {
    return @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
    };
}

static BOOL vp_is_pdf(NSURL *url) {
    return [url.pathExtension.lowercaseString isEqualToString:@"pdf"];
}

// Creating the GPU context and compiling its first kernels takes long enough to
// be worth doing while AppKit is still starting up.
__attribute__((constructor)) static void vp_warm_up(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CIImage *image = [[CIImage imageWithColor:CIColor.grayColor] imageByCroppingToRect:CGRectMake(0, 0, 64, 64)];
            image = [image imageByApplyingFilter:@"CILanczosScaleTransform" withInputParameters:@{ kCIInputScaleKey : @0.5 }];
            CVPixelBufferRef buffer = NULL;
            CVPixelBufferCreate(NULL, 32, 32, kCVPixelFormatType_32BGRA,
                                (__bridge CFDictionaryRef)vp_buffer_attributes(), &buffer);
            if (!buffer) return;
            CIRenderDestination *dest = [[CIRenderDestination alloc] initWithPixelBuffer:buffer];
            [[vp_context() startTaskToRender:image toDestination:dest error:NULL] waitUntilCompletedAndReturnError:NULL];
            CVPixelBufferRelease(buffer);
        }
    });
}

// Renders one PDF page on white, `max_dim` pixels on its longer edge.
static CIImage *vp_pdf_image(NSURL *url, uint32_t max_dim, uint32_t page_index,
                             uint32_t *pages, CGSize *natural) {
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
    if (!doc) return nil;
    size_t count = CGPDFDocumentGetNumberOfPages(doc);
    CGPDFPageRef page = count ? CGPDFDocumentGetPage(doc, MIN((size_t)page_index + 1, count)) : NULL;
    CIImage *image = nil;
    if (page) {
        CGRect box = CGPDFPageGetBoxRect(page, kCGPDFCropBox);
        BOOL turned = CGPDFPageGetRotationAngle(page) % 180 != 0;
        CGSize size = turned ? CGSizeMake(box.size.height, box.size.width) : box.size;
        double scale = max_dim / MAX(1.0, MAX(size.width, size.height));
        size_t w = MAX(1, (size_t)(size.width * scale)), h = MAX(1, (size_t)(size.height * scale));
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(srgb);
        if (ctx) {
            CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
            CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
            CGContextScaleCTM(ctx, scale, scale);
            CGContextConcatCTM(ctx, CGPDFPageGetDrawingTransform(page, kCGPDFCropBox,
                               CGRectMake(0, 0, size.width, size.height), 0, true));
            CGContextDrawPDFPage(ctx, page);
            CGImageRef bitmap = CGBitmapContextCreateImage(ctx);
            if (bitmap) image = [CIImage imageWithCGImage:bitmap];
            CGImageRelease(bitmap);
            CGContextRelease(ctx);
        }
        *pages = (uint32_t)count;
        // PDF points are 1/72 inch; show "actual size" at 144 dpi.
        *natural = CGSizeMake(size.width * 2, size.height * 2);
    }
    CGPDFDocumentRelease(doc);
    return image;
}

static CIImage *vp_source_image(NSURL *url, uint32_t max_dim) {
    if (vp_is_video(url)) {
        AVURLAsset *asset = [AVURLAsset assetWithURL:url];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(max_dim * 2, max_dim * 2);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CGImageRef frame = [gen copyCGImageAtTime:CMTimeMake(1, 10) actualTime:NULL error:NULL];
#pragma clang diagnostic pop
        if (!frame) return nil;
        CIImage *image = [CIImage imageWithCGImage:frame];
        CGImageRelease(frame);
        return image;
    }
    // ImageIO's subsampled decode beats Core Image for small JPEG thumbnails.
    NSString *ext = url.pathExtension.lowercaseString;
    if (max_dim <= 320 && ![ext isEqualToString:@"heic"]) {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!src) return nil;
        CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
            (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
            (__bridge id)kCGImageSourceCreateThumbnailWithTransform : @YES,
            (__bridge id)kCGImageSourceThumbnailMaxPixelSize : @(max_dim * 2),
        });
        CFRelease(src);
        if (!thumb) return nil;
        CIImage *image = [CIImage imageWithCGImage:thumb];
        CGImageRelease(thumb);
        return image;
    }
    return [CIImage imageWithContentsOfURL:url options:@{ kCIImageApplyOrientationProperty : @YES }];
}

// Returns a retained buffer, or NULL. `square` centre-crops for the filmstrip.
static CVPixelBufferRef vp_render(NSURL *url, uint32_t size, BOOL square, uint32_t page,
                                  uint32_t *pages, CGSize *natural,
                                  uint32_t turns) CF_RETURNS_RETAINED {
    // `size` is a longest edge, or a width << 16 | height box to fit inside.
    uint32_t box_w = size >> 16, box_h = size & 0xffff;
    uint32_t max_dim = box_w ? MAX(box_w, box_h) : size;
    BOOL pdf = vp_is_pdf(url);
    CIImage *image = pdf ? vp_pdf_image(url, max_dim, page, pages, natural) : vp_source_image(url, max_dim);
    if (!image || CGRectIsEmpty(image.extent) || CGRectIsInfinite(image.extent)) return NULL;
    if (!pdf) *natural = image.extent.size;
    if (turns % 4) {
        // Clockwise quarter turns, done on the GPU with the rest of the render.
        const CGImagePropertyOrientation turned[4] = {kCGImagePropertyOrientationUp, kCGImagePropertyOrientationRight,
                                                      kCGImagePropertyOrientationDown, kCGImagePropertyOrientationLeft};
        image = [image imageByApplyingCGOrientation:turned[turns % 4]];
        if (turns % 2) *natural = CGSizeMake(natural->height, natural->width);
    }
    if (square) {
        CGRect e = image.extent;
        CGFloat side = MIN(e.size.width, e.size.height);
        image = [image imageByCroppingToRect:CGRectMake(CGRectGetMidX(e) - side / 2,
                                                        CGRectGetMidY(e) - side / 2, side, side)];
    }
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(
                       -image.extent.origin.x, -image.extent.origin.y)];
    double scale = box_w ? MIN(1.0, MIN(box_w / image.extent.size.width, box_h / image.extent.size.height))
                         : MIN(1.0, max_dim / MAX(image.extent.size.width, image.extent.size.height));
    if (scale < 1.0) {
        image = [image imageByApplyingFilter:@"CILanczosScaleTransform"
                         withInputParameters:@{ kCIInputScaleKey : @(scale) }];
    }
    size_t w = MAX(1, (size_t)floor(image.extent.size.width));
    size_t h = MAX(1, (size_t)floor(image.extent.size.height));
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA,
                        (__bridge CFDictionaryRef)vp_buffer_attributes(), &buffer);
    if (!buffer) return NULL;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CIRenderDestination *dest = [[CIRenderDestination alloc] initWithPixelBuffer:buffer];
    dest.colorSpace = srgb;
    NSError *error = nil;
    CIRenderTask *task = [vp_context() startTaskToRender:image
                                                fromRect:CGRectMake(0, 0, w, h)
                                           toDestination:dest
                                                 atPoint:CGPointZero
                                                   error:&error];
    BOOL ok = task && [task waitUntilCompletedAndReturnError:&error];
    CGColorSpaceRelease(srgb);
    if (!ok) {
        NSLog(@"render failed for %@: %@", url.lastPathComponent, error);
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}

typedef struct {
    uint64_t key;
    uint32_t w, h, source_w, source_h, pages;
    uint64_t buffer;
} VpResult;

static NSMutableArray<NSData *> *g_done;
static NSLock *g_done_lock;
static NSOperationQueue *g_queue;

static void vp_start_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_done = [NSMutableArray array];
        g_done_lock = [NSLock new];
        g_queue = [NSOperationQueue new];
        g_queue.maxConcurrentOperationCount = 2;
    });
}

// Decodes off the UI thread; collect the result with vp_photo_take.
void vp_photo_request(const uint8_t *path, size_t path_len, uint64_t key,
                      uint32_t max_dim, uint32_t square, uint32_t page, uint32_t turns) {
    @autoreleasepool {
        vp_start_queue();
        NSURL *url = vp_url(path, path_len);
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
            @autoreleasepool {
                VpResult r = { .key = key };
                CGSize natural = CGSizeZero;
                CVPixelBufferRef buffer = NULL;
                // The GPU can discard work after another process's fault; try again.
                for (int attempt = 0; url && !buffer && attempt < 3; attempt++) {
                    if (attempt) usleep(100000);
                    buffer = vp_render(url, max_dim, square != 0, page, &r.pages, &natural, turns);
                }
                r.source_w = (uint32_t)natural.width;
                r.source_h = (uint32_t)natural.height;
                if (buffer) {
                    r.w = (uint32_t)CVPixelBufferGetWidth(buffer);
                    r.h = (uint32_t)CVPixelBufferGetHeight(buffer);
                    r.buffer = (uint64_t)(uintptr_t)buffer;
                }
                [g_done_lock lock];
                [g_done addObject:[NSData dataWithBytes:&r length:sizeof r]];
                [g_done_lock unlock];
                // Give the scratch surfaces back once nothing else is queued.
                if (g_queue.operationCount <= 1) [vp_context() clearCaches];
            }
        }];
        // The large preview jumps ahead of filmstrip thumbnails.
        op.queuePriority = square ? NSOperationQueuePriorityNormal : NSOperationQueuePriorityHigh;
        op.qualityOfService = NSQualityOfServiceUserInitiated;
        [g_queue addOperation:op];
    }
}

int32_t vp_photo_take(uint64_t *key, uint32_t *w, uint32_t *h, uint32_t *source_w,
                      uint32_t *source_h, uint32_t *pages, uint64_t *buffer) {
    @autoreleasepool {
        vp_start_queue();
        [g_done_lock lock];
        NSData *first = g_done.firstObject;
        if (first) [g_done removeObjectAtIndex:0];
        [g_done_lock unlock];
        if (!first) return 0;
        VpResult r;
        [first getBytes:&r length:sizeof r];
        *key = r.key;
        *w = r.w;
        *h = r.h;
        *source_w = r.source_w;
        *source_h = r.source_h;
        *pages = r.pages;
        *buffer = r.buffer;
        return 1;
    }
}

void vp_release(uint64_t buffer) {
    if (buffer) CVPixelBufferRelease((CVPixelBufferRef)(uintptr_t)buffer);
}

static AVPlayer *g_player;
static AVPlayerItemVideoOutput *g_output;

// While nothing has to be drawn over a playing video, the system composites it
// from a player layer and no frame goes through the toolkit.
NSView *vp_content_view(void);

@interface VpVideoView : NSView
@end
@implementation VpVideoView
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

static VpVideoView *g_surface;
static AVPlayerLayer *g_layer;
static BOOL g_layered, g_handoff;
static CFTimeInterval g_clear_since;
static NSRect g_rect;

static void vp_surface_hide(void) {
    g_surface.hidden = YES;
    g_handoff = NO;
}

// `on` says nothing overlaps the picture. The layer only takes over once that
// and the rect (points from the top left) have held while bars slid away.
// Returns 1 while the layer shows the video.
uint32_t vp_video_surface(float x, float y, float w, float h, uint32_t on) {
    @autoreleasepool {
        NSView *content = vp_content_view();
        if (!content || !g_player) return 0;
        NSRect rect = NSMakeRect(x, content.isFlipped ? y : content.bounds.size.height - y - h, w, h);
        BOOL moved = !NSEqualRects(rect, g_rect);
        g_rect = rect;
        if (!on || moved || w < 2 || h < 2) {
            g_clear_since = 0;
            // The layer stays up until the toolkit has the current frame.
            if (g_layered) {
                g_layered = NO;
                g_handoff = YES;
                if (moved) vp_surface_hide();
            }
            return 0;
        }
        if (g_layered) return 1;
        if (g_clear_since == 0) g_clear_since = CACurrentMediaTime();
        if (CACurrentMediaTime() - g_clear_since < 0.4) return 0;
        if (!g_surface) {
            g_surface = [[VpVideoView alloc] initWithFrame:rect];
            g_layer = [AVPlayerLayer layer];
            g_layer.videoGravity = AVLayerVideoGravityResizeAspect;
            g_surface.layer = g_layer;
            g_surface.wantsLayer = YES;
        }
        if (g_surface.superview != content) [content addSubview:g_surface];
        g_surface.frame = rect;
        g_layer.player = g_player;
        g_surface.hidden = NO;
        g_handoff = NO;
        g_layered = YES;
        return 1;
    }
}

void vp_video_close(void) {
    vp_surface_hide();
    g_layer.player = nil;
    g_layered = NO;
    g_clear_since = 0;
    [g_player pause];
    g_player = nil;
    g_output = nil;
}

int32_t vp_video_open(const uint8_t *path, size_t path_len, uint32_t autoplay) {
    @autoreleasepool {
        vp_video_close();
        NSURL *url = vp_url(path, path_len);
        if (!url) return -1;
        AVURLAsset *asset = [AVURLAsset assetWithURL:url];
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        CGSize size = track.naturalSize;
        // Only a turned track (portrait phone video) needs a composition; without
        // one the decoder's own surfaces are shown, which costs far less.
        if (track && !CGAffineTransformIsIdentity(track.preferredTransform)) {
            AVMutableVideoComposition *comp = [AVMutableVideoComposition videoCompositionWithPropertiesOfAsset:asset];
            size = comp.renderSize;
            item.videoComposition = comp;
        }
#pragma clang diagnostic pop
        if (size.width < 1 || size.height < 1) return -2;
        double scale = MIN(1.0, 2560.0 / MAX(size.width, size.height));
        g_output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES,
            (id)kCVPixelBufferWidthKey : @((int)(size.width * scale)),
            (id)kCVPixelBufferHeightKey : @((int)(size.height * scale)),
        }];
        [item addOutput:g_output];
        g_player = [AVPlayer playerWithPlayerItem:item];
        // Opened paused, the first frame shows until play is pressed.
        if (autoplay) [g_player play];
        return 0;
    }
}

void vp_video_toggle(void) {
    if (!g_player) return;
    if (g_player.rate == 0) [g_player play];
    else [g_player pause];
}

// Returns 1 when a new frame is ready. The caller owns `buffer`.
int32_t vp_video_frame(uint32_t *w, uint32_t *h, uint64_t *buffer) {
    @autoreleasepool {
        if (!g_player) return 0;
        AVPlayerItem *item = g_player.currentItem;
        if (CMTIME_IS_NUMERIC(item.duration) && g_player.rate == 0 &&
            CMTimeCompare(item.currentTime, item.duration) >= 0) {
            [g_player seekToTime:kCMTimeZero];
            [g_player play];
        }
        if (g_layered) return 0;
        CMTime now = item.currentTime;
        if (!g_handoff && ![g_output hasNewPixelBufferForItemTime:now]) return 0;
        CVPixelBufferRef pb = [g_output copyPixelBufferForItemTime:now itemTimeForDisplay:NULL];
        if (!pb) return 0;
        if (g_handoff) vp_surface_hide();
        *w = (uint32_t)CVPixelBufferGetWidth(pb);
        *h = (uint32_t)CVPixelBufferGetHeight(pb);
        *buffer = (uint64_t)(uintptr_t)pb;
        return 1;
    }
}

void vp_video_info(uint32_t *pos_ms, uint32_t *dur_ms, uint32_t *playing) {
    *pos_ms = 0;
    *dur_ms = 0;
    *playing = 0;
    if (!g_player) return;
    AVPlayerItem *item = g_player.currentItem;
    if (CMTIME_IS_NUMERIC(item.duration)) *dur_ms = (uint32_t)(CMTimeGetSeconds(item.duration) * 1000);
    if (CMTIME_IS_NUMERIC(item.currentTime)) *pos_ms = (uint32_t)MAX(0.0, CMTimeGetSeconds(item.currentTime) * 1000);
    *playing = g_player.rate != 0;
}

void vp_video_seek(uint32_t permille) {
    AVPlayerItem *item = g_player.currentItem;
    if (!item || !CMTIME_IS_NUMERIC(item.duration)) return;
    CMTime to = CMTimeMultiplyByRatio(item.duration, (int32_t)MIN(permille, 1000u), 1000);
    [g_player seekToTime:to toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

void vp_video_mute(uint32_t muted) {
    g_player.muted = muted != 0;
}
