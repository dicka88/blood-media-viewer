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
#include "native.h"

// What `vp_photo_request` makes: fitted to a box, a square thumbnail, or enlarged
// in whole steps with hard pixel edges. Shared with gpu.blood.
enum { VpFit = 0, VpSquare = 1, VpSharp = 2 };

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
    if (max_dim <= 320 && ![@[ @"heic", @"heif", @"hif" ] containsObject:ext]) {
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

static CIImage *vp_to_origin(CIImage *image) {
    return [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-image.extent.origin.x, -image.extent.origin.y)];
}

static CIImage *vp_turn(CIImage *image, uint32_t turns) {
    if (turns % 4 == 0) return image;
    // Clockwise quarter turns, done on the GPU with the rest of the render.
    const CGImagePropertyOrientation turned[4] = {kCGImagePropertyOrientationUp, kCGImagePropertyOrientationRight,
                                                  kCGImagePropertyOrientationDown, kCGImagePropertyOrientationLeft};
    return [image imageByApplyingCGOrientation:turned[turns % 4]];
}

// Puts a checkerboard behind a transparent picture. Its squares depend on the
// picture's own size, so the preview and the zoomed-in copy show the same ones.
static CIImage *vp_over_checks(CIImage *image, CGSize natural) {
    CGRect e = image.extent;
    double across = MIN(96.0, MAX(2.0, MAX(natural.width, natural.height) / 8));
    CIImage *checks = [CIFilter filterWithName:@"CICheckerboardGenerator" withInputParameters:@{
        kCIInputCenterKey : [CIVector vectorWithX:0 Y:0],
        @"inputColor0" : [CIColor colorWithRed:0.80 green:0.80 blue:0.80],
        @"inputColor1" : [CIColor colorWithRed:0.62 green:0.62 blue:0.62],
        kCIInputWidthKey : @(MAX(e.size.width, e.size.height) / across),
        kCIInputSharpnessKey : @1,
    }].outputImage;
    return [image imageByCompositingOverImage:[checks imageByCroppingToRect:e]];
}

// Whole steps to enlarge a picture by, within 24 megapixels; 1 when it is too large.
static double vp_steps(CGSize size) {
    double steps = floor(sqrt(24e6 / MAX(1.0, size.width * size.height)));
    return MAX(1.0, MIN(16.0, MIN(steps, floor(16384 / MAX(size.width, size.height)))));
}

static CVPixelBufferRef vp_new_buffer(size_t w, size_t h) CF_RETURNS_RETAINED {
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)vp_buffer_attributes(), &buffer);
    return buffer;
}

// Draws `from` of the image into the buffer at `at`.
static BOOL vp_draw(CIImage *image, CGRect from, CVPixelBufferRef buffer, CGPoint at, NSString *name) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CIRenderDestination *dest = [[CIRenderDestination alloc] initWithPixelBuffer:buffer];
    dest.colorSpace = srgb;
    CGColorSpaceRelease(srgb);
    NSError *error = nil;
    CIRenderTask *task = [vp_context() startTaskToRender:image fromRect:from toDestination:dest atPoint:at error:&error];
    if (task && [task waitUntilCompletedAndReturnError:&error]) return YES;
    NSLog(@"render failed for %@: %@", name, error);
    return NO;
}

// Returns a retained buffer, or NULL.
static CVPixelBufferRef vp_render(NSURL *url, uint32_t size, uint32_t mode, uint32_t page,
                                  uint32_t *pages, CGSize *natural,
                                  uint32_t turns) CF_RETURNS_RETAINED {
    // `size` is a longest edge, or a width << 16 | height box to fit inside.
    uint32_t box_w = size >> 16, box_h = size & 0xffff;
    uint32_t max_dim = box_w ? MAX(box_w, box_h) : size;
    BOOL pdf = vp_is_pdf(url);
    CIImage *image = pdf ? vp_pdf_image(url, max_dim, page, pages, natural) : vp_source_image(url, max_dim);
    if (!image || CGRectIsEmpty(image.extent) || CGRectIsInfinite(image.extent)) return NULL;
    if (!pdf) *natural = image.extent.size;
    BOOL clear = mode != VpSquare && [image.properties[(__bridge id)kCGImagePropertyHasAlpha] boolValue];
    image = vp_turn(image, turns);
    if (turns % 2) *natural = CGSizeMake(natural->height, natural->width);
    if (mode == VpSquare) {
        CGRect e = image.extent;
        CGFloat side = MIN(e.size.width, e.size.height);
        image = [image imageByCroppingToRect:CGRectMake(CGRectGetMidX(e) - side / 2,
                                                        CGRectGetMidY(e) - side / 2, side, side)];
    }
    image = vp_to_origin(image);
    if (mode == VpSharp) {
        double steps = vp_steps(image.extent.size);
        image = [[image imageBySamplingNearest] imageByApplyingTransform:CGAffineTransformMakeScale(steps, steps)];
        max_dim = 16384;
    }
    double scale = box_w ? MIN(1.0, MIN(box_w / image.extent.size.width, box_h / image.extent.size.height))
                         : MIN(1.0, max_dim / MAX(image.extent.size.width, image.extent.size.height));
    if (scale < 1.0) {
        image = [image imageByApplyingFilter:@"CILanczosScaleTransform"
                         withInputParameters:@{ kCIInputScaleKey : @(scale) }];
    }
    if (clear) image = vp_over_checks(image, *natural);
    size_t w = MAX(1, (size_t)floor(image.extent.size.width));
    size_t h = MAX(1, (size_t)floor(image.extent.size.height));
    CVPixelBufferRef buffer = vp_new_buffer(w, h);
    if (!buffer) return NULL;
    if (!vp_draw(image, CGRectMake(0, 0, w, h), buffer, CGPointZero, url.lastPathComponent)) {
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
                      uint32_t max_dim, uint32_t mode, uint32_t page, uint32_t turns) {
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
                    buffer = vp_render(url, max_dim, mode, page, &r.pages, &natural, turns);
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
        op.queuePriority = mode == VpSquare ? NSOperationQueuePriorityNormal : NSOperationQueuePriorityHigh;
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

// Rows that are still wanted, by number. Cells of a row that scrolled away are skipped.
static NSMutableDictionary<NSNumber *, id> *g_rows;
static NSLock *g_rows_lock;
static NSOperationQueue *g_cells;

uint64_t vp_row_open(uint32_t w, uint32_t h, uint64_t *row) {
    static dispatch_once_t once;
    static uint64_t last;
    dispatch_once(&once, ^{
        g_rows = [NSMutableDictionary dictionary];
        g_rows_lock = [NSLock new];
        g_cells = [NSOperationQueue new];
        g_cells.maxConcurrentOperationCount = 4;
    });
    CVPixelBufferRef buffer = vp_new_buffer(MAX(1u, w), MAX(1u, h));
    if (!buffer) return 0;
    CVPixelBufferLockBaseAddress(buffer, 0);
    memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer));
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    *row = ++last;
    [g_rows_lock lock];
    g_rows[@(last)] = (__bridge id)buffer;
    [g_rows_lock unlock];
    return (uint64_t)(uintptr_t)buffer;
}

void vp_row_close(uint64_t row) {
    [g_rows_lock lock];
    [g_rows removeObjectForKey:@(row)];
    [g_rows_lock unlock];
}

void vp_cell_request(const uint8_t *path, size_t path_len, uint64_t row, uint32_t x, uint32_t side) {
    NSURL *url = vp_url(path, path_len);
    if (!url) return;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        @autoreleasepool {
            [g_rows_lock lock];
            id kept = g_rows[@(row)];
            [g_rows_lock unlock];
            if (!kept) return;
            uint32_t pages = 0;
            CGSize natural = CGSizeZero;
            CIImage *image = vp_is_pdf(url) ? vp_pdf_image(url, side * 2, 0, &pages, &natural) : vp_source_image(url, side);
            if (!image || CGRectIsEmpty(image.extent) || CGRectIsInfinite(image.extent)) return;
            CGRect e = image.extent;
            CGFloat edge = MIN(e.size.width, e.size.height);
            // A picture smaller than its cell keeps its size, in the middle.
            CGFloat shown = MIN(edge, side), margin = floor((side - shown) / 2);
            if (edge > side) {
                image = [image imageByCroppingToRect:CGRectMake(CGRectGetMidX(e) - edge / 2, CGRectGetMidY(e) - edge / 2, edge, edge)];
                image = [vp_to_origin(image) imageByApplyingFilter:@"CILanczosScaleTransform"
                                               withInputParameters:@{ kCIInputScaleKey : @(side / edge) }];
            } else {
                image = vp_to_origin([image imageByCroppingToRect:CGRectMake(CGRectGetMidX(e) - edge / 2, CGRectGetMidY(e) - edge / 2,
                                                                             edge, edge)]);
            }
            vp_draw(image, CGRectMake(0, 0, floor(shown), floor(shown)), (__bridge CVPixelBufferRef)kept,
                    CGPointMake(x + margin, margin), url.lastPathComponent);
            dispatch_async(dispatch_get_main_queue(), ^{ vp_push(EvCell, 0, 0, nil); });
            if (g_cells.operationCount <= 1) [vp_context() clearCaches];
        }
    }];
    op.qualityOfService = NSQualityOfServiceUserInitiated;
    [g_cells addOperation:op];
}

NSView *vp_content_view(void);

// Counts up whenever the animation on screen changes, which ends the one before.
static uint64_t g_anim;
static CVPixelBufferRef g_anim_frame;
static BOOL g_anim_busy;

void vp_anim_close(void) {
    g_anim++;
    CVPixelBufferRelease(g_anim_frame);
    g_anim_frame = NULL;
}

uint32_t vp_anim_open(const uint8_t *path, size_t path_len, uint32_t box, uint32_t turns) {
    @autoreleasepool {
        vp_anim_close();
        NSURL *url = vp_url(path, path_len);
        CGImageSourceRef source = url ? CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL) : NULL;
        if (!source) return 0;
        uint32_t frames = (uint32_t)CGImageSourceGetCount(source);
        CFRelease(source);
        if (frames < 2) return 0;
        uint64_t mine = g_anim;
        static dispatch_queue_t queue;
        if (!queue) queue = dispatch_queue_create("viewer.animation", DISPATCH_QUEUE_SERIAL);
        NSDictionary *options = @{(__bridge id)kCGImageAnimationLoopCount : (__bridge id)kCFNumberPositiveInfinity};
        OSStatus started = CGAnimateImageAtURLWithBlock((__bridge CFURLRef)url, (__bridge CFDictionaryRef)options,
                                                        ^(size_t index, CGImageRef frame, bool *stop) {
            if (mine != g_anim) {
                *stop = true;
                return;
            }
            // A frame is skipped while the last one is being drawn, or out of sight.
            BOOL seen = (vp_content_view().window.occlusionState & NSWindowOcclusionStateVisible) != 0;
            if (g_anim_busy || !seen) return;
            g_anim_busy = YES;
            CIImage *image = [CIImage imageWithCGImage:frame];
            CGImageAlphaInfo alpha = CGImageGetAlphaInfo(frame);
            BOOL clear = alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast;
            dispatch_async(queue, ^{
                @autoreleasepool {
                    CIImage *shown = vp_to_origin(vp_turn(image, turns));
                    CGSize natural = shown.extent.size;
                    double scale = MIN(1.0, MIN((box >> 16) / natural.width, (box & 0xffff) / natural.height));
                    if (scale < 1) {
                        shown = [shown imageByApplyingFilter:@"CILanczosScaleTransform" withInputParameters:@{ kCIInputScaleKey : @(scale) }];
                    }
                    if (clear) shown = vp_over_checks(shown, natural);
                    size_t w = MAX(1, (size_t)floor(shown.extent.size.width)), h = MAX(1, (size_t)floor(shown.extent.size.height));
                    CVPixelBufferRef buffer = vp_new_buffer(w, h);
                    if (buffer && !vp_draw(shown, CGRectMake(0, 0, w, h), buffer, CGPointZero, url.lastPathComponent)) {
                        CVPixelBufferRelease(buffer);
                        buffer = NULL;
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        g_anim_busy = NO;
                        if (mine != g_anim || !buffer) {
                            CVPixelBufferRelease(buffer);
                            return;
                        }
                        CVPixelBufferRelease(g_anim_frame);
                        g_anim_frame = buffer;
                        vp_push(EvCell, 0, 0, nil);
                    });
                }
            });
        });
        return started == noErr ? frames : 0;
    }
}

// Returns 1 when a new frame is ready. The caller owns `buffer`.
int32_t vp_anim_frame(uint64_t *buffer) {
    if (!g_anim_frame) return 0;
    *buffer = (uint64_t)(uintptr_t)g_anim_frame;
    g_anim_frame = NULL;
    return 1;
}

static AVPlayer *g_player;
static BOOL g_loop = YES;
static float g_speed = 1, g_volume = 1;
static AVPlayerItemVideoOutput *g_output;
static BOOL g_ended;
static id g_end_watch;

// While nothing has to be drawn over a playing video, the system composites it
// from a player layer and no frame goes through the toolkit.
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
    if (g_end_watch) [NSNotificationCenter.defaultCenter removeObserver:g_end_watch];
    g_end_watch = nil;
    g_ended = NO;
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
        g_player.volume = g_volume;
        g_end_watch = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { g_ended = YES; }];
        // Opened paused, the first frame shows until play is pressed.
        if (autoplay) g_player.rate = g_speed;
        return 0;
    }
}

static BOOL vp_at_end(void) {
    AVPlayerItem *item = g_player.currentItem;
    return CMTIME_IS_NUMERIC(item.duration) && CMTimeCompare(item.currentTime, item.duration) >= 0;
}

void vp_video_toggle(void) {
    if (!g_player) return;
    if (g_player.rate != 0) {
        [g_player pause];
        return;
    }
    if (vp_at_end()) [g_player seekToTime:kCMTimeZero];
    g_player.rate = g_speed;
}

void vp_video_loop(uint32_t on) { g_loop = on != 0; }

void vp_video_speed(uint32_t percent) {
    g_speed = percent / 100.0f;
    if (g_player.rate != 0) g_player.rate = g_speed;
}

void vp_video_step(int32_t frames) {
    [g_player pause];
    [g_player.currentItem stepByCount:frames];
}

static NSString *const VpVolume = @"volume";

void vp_video_volume(uint32_t percent) {
    g_volume = MIN(percent, 100u) / 100.0f;
    g_player.volume = g_volume;
    [NSUserDefaults.standardUserDefaults setInteger:(NSInteger)percent forKey:VpVolume];
}

uint32_t vp_video_volume_saved(void) {
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:VpVolume];
    uint32_t percent = saved ? (uint32_t)MAX(0, MIN(100, saved.intValue)) : 100;
    g_volume = percent / 100.0f;
    return percent;
}

// Returns 1 when a new frame is ready. The caller owns `buffer`.
int32_t vp_video_frame(uint32_t *w, uint32_t *h, uint64_t *buffer) {
    @autoreleasepool {
        if (!g_player) return 0;
        AVPlayerItem *item = g_player.currentItem;
        // Playing to the end pauses the player; seeking or stepping there does not count.
        if (g_ended) {
            g_ended = NO;
            if (g_loop && vp_at_end()) {
                [g_player seekToTime:kCMTimeZero];
                g_player.rate = g_speed;
            }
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

void vp_video_seek(uint32_t ms) {
    AVPlayerItem *item = g_player.currentItem;
    if (!item || !CMTIME_IS_NUMERIC(item.duration)) return;
    CMTime to = CMTimeMinimum(CMTimeMake(ms, 1000), item.duration);
    [g_player seekToTime:to toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

void vp_video_mute(uint32_t muted) {
    g_player.muted = muted != 0;
}
