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
#include <dlfcn.h>
#include <unistd.h>
#include <zlib.h>
#include "codecs/codecs.h"
#include "media.h"
#include "native.h"

// What `vp_photo_request` makes: fitted to a box, a square thumbnail, or enlarged
// in whole steps with hard pixel edges. Shared with gpu.blood.
enum { VpFit = 0, VpSquare = 1, VpSharp = 2 };

static NSURL *vp_url(const uint8_t *path, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    return s ? [NSURL fileURLWithPath:s] : nil;
}

static BOOL vp_has_extension(NSURL *url, NSArray<NSString *> *list) {
    return [list containsObject:url.pathExtension.lowercaseString];
}

// The decoders for what macOS can not open. They are a library of their own,
// loaded when the first such file turns up; NULL if it is missing.
const VcApi *vp_codecs(void) {
    static const VcApi *api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundled = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libcodecs.dylib"];
        NSString *beside = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"libcodecs.dylib"];
        void *library = dlopen(bundled.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL) ?: dlopen(beside.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        const VcApi *(*get)(void) = library ? (const VcApi *(*)(void))dlsym(library, "vc_api") : NULL;
        if (get) api = get();
        else NSLog(@"no extra decoders: %s", dlerror());
    });
    return api;
}

// The colours of everything on screen. Display P3 covers all an iPhone photo
// holds and has the transfer curve of sRGB, which the toolkit's shaders assume.
CGColorSpaceRef vp_screen_space(void) {
    static CGColorSpaceRef space;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3); });
    return space;
}

// One Metal-backed Core Image context does decoding, orientation, scaling and cropping.
static CIContext *vp_context(void) {
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The screen gets 8 bits per channel, so half-float working buffers would only cost memory.
        ctx = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
                                      options:@{
            kCIContextCacheIntermediates : @NO,
            kCIContextMemoryLimit : @64, // megabytes
            kCIContextWorkingFormat : @(kCIFormatBGRA8),
            kCIContextWorkingColorSpace : (__bridge id)vp_screen_space(),
        }];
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
    // Illustrator files hold a PDF copy of their drawing.
    return vp_has_extension(url, @[ @"pdf", @"ai" ]);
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
        CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, vp_screen_space(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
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

// A frame near the start of a video.
static CIImage *vp_video_image(NSURL *url, uint32_t max_dim) {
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

static BOOL vp_is_svg(NSURL *url) { return vp_has_extension(url, @[ @"svg", @"svgz" ]); }

// The contents of a gzip file, up to 64 MB.
static NSData *vp_gunzip(NSData *data) {
    NSMutableData *out = [NSMutableData dataWithLength:64 << 20];
    z_stream z = {.next_in = (Bytef *)data.bytes, .avail_in = (uInt)data.length, .next_out = out.mutableBytes, .avail_out = (uInt)out.length};
    // 16 more than the window size asks for a gzip header.
    if (inflateInit2(&z, 15 + 16) != Z_OK) return nil;
    int end = inflate(&z, Z_FINISH);
    out.length = z.total_out;
    inflateEnd(&z);
    return end == Z_STREAM_END ? out : nil;
}

// Draws an SVG with its longer edge at `max_dim` pixels. It has no pixels of its
// own, so a small one counts as 1024 pixels large.
static CIImage *vp_svg_image(NSURL *url, uint32_t max_dim, CGSize *natural) {
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (vp_has_extension(url, @[ @"svgz" ])) data = vp_gunzip(data);
    NSImage *drawing = data ? [[NSImage alloc] initWithData:data] : nil;
    CGSize size = drawing.size;
    if (!drawing || size.width < 0.01 || size.height < 0.01) return nil;
    double longest = MAX(size.width, size.height), grow = MAX(1.0, 1024 / longest), scale = max_dim / longest;
    *natural = CGSizeMake(round(size.width * grow), round(size.height * grow));
    size_t w = MAX(1, (size_t)lround(size.width * scale)), h = MAX(1, (size_t)lround(size.height * scale));
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, vp_screen_space(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!ctx) return nil;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    [drawing drawInRect:NSMakeRect(0, 0, w, h)];
    [NSGraphicsContext restoreGraphicsState];
    CGImageRef bitmap = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CIImage *image = bitmap ? [CIImage imageWithCGImage:bitmap] : nil;
    CGImageRelease(bitmap);
    return image;
}

// Icon files hold one drawing in many sizes; this opens the largest.
static CIImage *vp_icon_image(NSURL *url) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    size_t best = 0, widest = 0;
    for (size_t i = 0; i < CGImageSourceGetCount(src); i++) {
        NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
        size_t width = [about[(__bridge id)kCGImagePropertyPixelWidth] unsignedLongValue];
        if (width > widest) {
            widest = width;
            best = i;
        }
    }
    CGImageRef icon = CGImageSourceCreateImageAtIndex(src, best, NULL);
    CFRelease(src);
    CIImage *image = icon ? [CIImage imageWithCGImage:icon] : nil;
    CGImageRelease(icon);
    return image;
}

// Any picture or video, by the system if it can and else by the extra decoders.
// `clear` says that the picture may have transparent parts.
static CIImage *vp_source_image(NSURL *url, uint32_t max_dim, BOOL *clear) {
    *clear = NO;
    CIImage *image = nil;
    if (vp_is_svg(url)) {
        CGSize natural;
        *clear = YES;
        return vp_svg_image(url, max_dim, &natural);
    }
    if (vp_has_extension(url, @[ @"ico", @"icns", @"cur" ])) {
        *clear = YES;
        image = vp_icon_image(url);
        if (image) return image;
    }
    // ImageIO's subsampled decode beats Core Image for small JPEG thumbnails.
    BOOL movie = vp_has_extension(url, @[ @"mp4", @"mov", @"m4v" ]);
    if (!movie && max_dim <= 320 && !vp_has_extension(url, @[ @"heic", @"heif", @"hif" ])) {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        CGImageRef thumb = src ? CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
            (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
            (__bridge id)kCGImageSourceCreateThumbnailWithTransform : @YES,
            (__bridge id)kCGImageSourceThumbnailMaxPixelSize : @(max_dim * 2),
        }) : NULL;
        if (src) CFRelease(src);
        if (thumb) {
            image = [CIImage imageWithCGImage:thumb];
            CGImageRelease(thumb);
            return image;
        }
    } else if (!movie) {
        image = [CIImage imageWithContentsOfURL:url options:@{ kCIImageApplyOrientationProperty : @YES }];
        if (image && !CGRectIsEmpty(image.extent)) {
            *clear = [image.properties[(__bridge id)kCGImagePropertyHasAlpha] boolValue];
            return image;
        }
    }
    image = vp_video_image(url, max_dim);
    if (image) return image;
    bool transparent = false;
    CVPixelBufferRef buffer = vp_codecs() ? vp_codecs()->still(url.fileSystemRepresentation, 0.1, &transparent) : NULL;
    if (!buffer) return nil;
    *clear = transparent;
    image = [CIImage imageWithCVPixelBuffer:buffer];
    CVPixelBufferRelease(buffer);
    return image;
}

CIImage *vp_picture(NSURL *url) {
    BOOL clear;
    return vp_source_image(url, 4096, &clear);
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
    CIRenderDestination *dest = [[CIRenderDestination alloc] initWithPixelBuffer:buffer];
    dest.colorSpace = vp_screen_space();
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
    BOOL pdf = vp_is_pdf(url), svg = vp_is_svg(url), clear = svg;
    // A drawing is sharp at any size, so it is drawn larger instead of enlarged.
    if (svg && mode == VpSharp) max_dim = 4096;
    CIImage *image = pdf ? vp_pdf_image(url, max_dim, page, pages, natural)
                     : svg ? vp_svg_image(url, max_dim, natural) : vp_source_image(url, max_dim, &clear);
    if (!image || CGRectIsEmpty(image.extent) || CGRectIsInfinite(image.extent)) return NULL;
    if (!pdf && !svg) *natural = image.extent.size;
    if (mode == VpSquare) clear = NO;
    image = vp_turn(image, turns);
    if (turns % 2) *natural = CGSizeMake(natural->height, natural->width);
    if (mode == VpSquare) {
        CGRect e = image.extent;
        CGFloat side = MIN(e.size.width, e.size.height);
        image = [image imageByCroppingToRect:CGRectMake(CGRectGetMidX(e) - side / 2,
                                                        CGRectGetMidY(e) - side / 2, side, side)];
    }
    image = vp_to_origin(image);
    if (mode == VpSharp && !svg) {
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
// Requests whose decode has not begun, by key. Used on the UI thread and, under
// the lock, by the decodes.
static NSMutableDictionary<NSNumber *, NSOperation *> *g_waiting;

static void vp_start_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_done = [NSMutableArray array];
        g_done_lock = [NSLock new];
        g_waiting = [NSMutableDictionary dictionary];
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
                [g_done_lock lock];
                BOOL wanted = g_waiting[@(key)] != nil;
                [g_waiting removeObjectForKey:@(key)];
                [g_done_lock unlock];
                if (!wanted) return;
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
        [g_done_lock lock];
        g_waiting[@(key)] = op;
        [g_done_lock unlock];
        [g_queue addOperation:op];
    }
}

uint32_t vp_photo_cancel(uint64_t key) {
    vp_start_queue();
    [g_done_lock lock];
    NSOperation *op = g_waiting[@(key)];
    [g_waiting removeObjectForKey:@(key)];
    [g_done_lock unlock];
    [op cancel];
    return op != nil;
}

void vp_photo_cancel_all(void) {
    vp_start_queue();
    [g_done_lock lock];
    NSArray<NSOperation *> *waiting = g_waiting.allValues;
    [g_waiting removeAllObjects];
    [g_done_lock unlock];
    for (NSOperation *op in waiting) [op cancel];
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
            BOOL clear;
            CIImage *image = vp_is_pdf(url) ? vp_pdf_image(url, side * 2, 0, &pages, &natural) : vp_source_image(url, side, &clear);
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
// Set instead of the player for a video that needs the extra decoders.
static VcMovie *g_movie;
static BOOL g_muted;
static BOOL g_loop = YES;
static float g_speed = 1, g_volume = 1;
static AVPlayerItemVideoOutput *g_output;
// While the slider is dragged only one seek runs; the next one goes to where it is then.
static BOOL g_seeking;
static CMTime g_seek_to;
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
        CALayer *shown = g_movie ? vp_codecs()->layer(g_movie) : g_layer;
        if (!content || (!g_player && !shown)) return 0;
        NSRect rect = NSMakeRect(x, content.isFlipped ? y : content.bounds.size.height - y - h, w, h);
        BOOL moved = !NSEqualRects(rect, g_rect);
        g_rect = rect;
        if (!on || moved || w < 2 || h < 2) {
            g_clear_since = 0;
            // The layer stays up until the toolkit has the current frame.
            if (g_layered) {
                g_layered = NO;
                g_handoff = YES;
                if (g_movie) vp_codecs()->direct(g_movie, false);
                if (moved) vp_surface_hide();
            }
            return 0;
        }
        if (g_layered) return 1;
        if (g_clear_since == 0) g_clear_since = CACurrentMediaTime();
        if (CACurrentMediaTime() - g_clear_since < 0.4) return 0;
        if (!g_surface) {
            g_surface = [[VpVideoView alloc] initWithFrame:rect];
            g_surface.layer = [CALayer layer];
            g_surface.wantsLayer = YES;
        }
        if (!shown) {
            shown = g_layer = [AVPlayerLayer layer];
            g_layer.videoGravity = AVLayerVideoGravityResizeAspect;
        }
        if (g_surface.superview != content) [content addSubview:g_surface];
        g_surface.frame = rect;
        [CATransaction begin];
        CATransaction.disableActions = YES;
        if (g_surface.layer.sublayers.firstObject != shown) g_surface.layer.sublayers = @[ shown ];
        shown.frame = g_surface.layer.bounds;
        [CATransaction commit];
        if (g_movie) vp_codecs()->direct(g_movie, true);
        else g_layer.player = g_player;
        g_surface.hidden = NO;
        g_handoff = NO;
        g_layered = YES;
        return 1;
    }
}

void vp_video_close(void) {
    vp_surface_hide();
    g_surface.layer.sublayers = nil;
    g_layer.player = nil;
    g_seeking = NO;
    g_layered = NO;
    g_clear_since = 0;
    if (g_movie) vp_codecs()->close(g_movie);
    g_movie = NULL;
    [g_player pause];
    if (g_end_watch) [NSNotificationCenter.defaultCenter removeObserver:g_end_watch];
    g_end_watch = nil;
    g_ended = NO;
    g_player = nil;
    g_output = nil;
}

// Can the system play every picture and sound track of this file?
static BOOL vp_system_plays(AVURLAsset *asset) {
    // It opens raw DV files but stays on their first frame.
    if (vp_has_extension(asset.URL, @[ @"dv" ])) return NO;
    BOOL video = NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (AVAssetTrack *track in asset.tracks) {
        BOOL picture = [track.mediaType isEqualToString:AVMediaTypeVideo];
        if (!picture && ![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        if (!track.decodable) return NO;
        video |= picture;
    }
    return video && asset.playable;
#pragma clang diagnostic pop
}

int32_t vp_video_open(const uint8_t *path, size_t path_len, uint32_t autoplay) {
    @autoreleasepool {
        vp_video_close();
        NSURL *url = vp_url(path, path_len);
        if (!url) return -1;
        AVURLAsset *asset = [AVURLAsset assetWithURL:url];
        if (!vp_system_plays(asset)) {
            const VcApi *codecs = vp_codecs();
            g_movie = codecs ? codecs->open(url.fileSystemRepresentation, autoplay, g_speed, g_volume, g_muted) : NULL;
            return g_movie ? 0 : -3;
        }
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
        g_output = [[AVPlayerItemVideoOutput alloc] initWithOutputSettings:@{
            AVVideoAllowWideColorKey : @YES,
            AVVideoColorPropertiesKey : @{
                AVVideoColorPrimariesKey : AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey : AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
            },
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
    if (g_movie) {
        bool playing;
        double pos, length;
        vp_codecs()->info(g_movie, &pos, &length, &playing);
        vp_codecs()->play(g_movie, !playing);
        return;
    }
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
    if (g_movie) vp_codecs()->speed(g_movie, g_speed);
    if (g_player.rate != 0) g_player.rate = g_speed;
}

void vp_video_step(int32_t frames) {
    if (g_movie) vp_codecs()->step(g_movie, frames);
    [g_player pause];
    [g_player.currentItem stepByCount:frames];
}

static NSString *const VpVolume = @"volume";

void vp_video_volume(uint32_t percent) {
    g_volume = MIN(percent, 100u) / 100.0f;
    g_player.volume = g_volume;
    if (g_movie) vp_codecs()->volume(g_movie, g_volume);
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
        if (g_movie) {
            CVPixelBufferRef frame = vp_codecs()->frame(g_movie, g_loop);
            if (!frame) return 0;
            if (g_handoff) vp_surface_hide();
            *w = (uint32_t)CVPixelBufferGetWidth(frame);
            *h = (uint32_t)CVPixelBufferGetHeight(frame);
            *buffer = (uint64_t)(uintptr_t)frame;
            return 1;
        }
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
    if (g_movie) {
        double pos, length;
        bool on;
        vp_codecs()->info(g_movie, &pos, &length, &on);
        *pos_ms = (uint32_t)(pos * 1000);
        *dur_ms = (uint32_t)(length * 1000);
        *playing = on;
        return;
    }
    if (!g_player) return;
    AVPlayerItem *item = g_player.currentItem;
    if (CMTIME_IS_NUMERIC(item.duration)) *dur_ms = (uint32_t)(CMTimeGetSeconds(item.duration) * 1000);
    CMTime now = g_seeking ? g_seek_to : item.currentTime;
    if (CMTIME_IS_NUMERIC(now)) *pos_ms = (uint32_t)MAX(0.0, CMTimeGetSeconds(now) * 1000);
    *playing = g_player.rate != 0;
}

static void vp_seek_on(void) {
    g_seeking = YES;
    CMTime to = g_seek_to;
    AVPlayer *player = g_player;
    [player seekToTime:to toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (player != g_player || !g_seeking) return;
            if (finished && CMTimeCompare(to, g_seek_to) != 0) vp_seek_on();
            else g_seeking = NO;
        });
    }];
}

void vp_video_seek(uint32_t ms) {
    if (g_movie) {
        vp_codecs()->seek(g_movie, ms / 1000.0);
        return;
    }
    AVPlayerItem *item = g_player.currentItem;
    if (!item || !CMTIME_IS_NUMERIC(item.duration)) return;
    g_seek_to = CMTimeMinimum(CMTimeMake(ms, 1000), item.duration);
    if (!g_seeking) vp_seek_on();
}

void vp_video_mute(uint32_t muted) {
    g_muted = muted != 0;
    g_player.muted = g_muted;
    if (g_movie) vp_codecs()->mute(g_movie, g_muted);
}
