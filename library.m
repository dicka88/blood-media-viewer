#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <unistd.h>
#include "native.h"
#include "library.h"

NSView *vp_content_view(void);

// More files than this are not listed.
static const NSUInteger VpMaxFiles = 100000;

static NSString *vp_string(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static void vp_copy_out(NSString *text, uint8_t *out, size_t cap, uint64_t *len) {
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    *len = d.length <= cap ? d.length : 0;
    if (*len) memcpy(out, d.bytes, *len);
}

// A rating is the Finder tag "★" to "★★★★★".
static uint32_t vp_stars(NSArray<NSString *> *tags) {
    for (NSString *tag in tags) {
        NSUInteger n = tag.length;
        if (n >= 1 && n <= 5 && ![[tag stringByReplacingOccurrencesOfString:@"★" withString:@""] length]) return (uint32_t)n;
    }
    return 0;
}

// Leaves out what is surely no picture, video or PDF; the exact choice is made
// by `is_media` in state.blood. Types the system does not know pass.
static BOOL vp_may_show(NSString *ext, NSMutableDictionary<NSString *, NSNumber *> *known) {
    if (!ext.length) return NO;
    NSNumber *answer = known[ext];
    if (!answer) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        BOOL shown = !type || type.dynamic || [type conformsToType:UTTypeImage] ||
                     [type conformsToType:UTTypeMovie] || [type conformsToType:UTTypePDF];
        if (!shown) {
            shown = YES;
            for (UTType *other in @[ UTTypeText, UTTypeAudio, UTTypeArchive, UTTypeExecutable, UTTypeFont, UTTypeCompositeContent ]) {
                if ([type conformsToType:other]) shown = NO;
            }
        }
        answer = @(shown);
        known[ext] = answer;
    }
    return answer.boolValue;
}

// TypeScript and Go use these endings too. Video starts with a sync byte, which
// Blu-ray streams put after a four byte clock, or with an MPEG start code.
static BOOL vp_is_stream(NSURL *url) {
    NSString *ext = url.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"ts"] && ![ext isEqualToString:@"mod"]) return YES;
    uint8_t head[5] = {0};
    int file = open(url.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
    if (file < 0) return NO;
    ssize_t got = read(file, head, sizeof head);
    close(file);
    return got == sizeof head && (head[0] == 0x47 || head[4] == 0x47 || (!head[0] && !head[1] && head[2] == 1));
}

// Reading the tags takes most of the time, so the first listing goes without.
static NSData *vp_list(NSString *folder, BOOL deep, BOOL tags) {
    @autoreleasepool {
        NSArray *keys = @[ NSURLIsDirectoryKey, NSURLContentModificationDateKey, NSURLFileSizeKey ];
        if (tags) keys = [keys arrayByAddingObject:NSURLTagNamesKey];
        NSDirectoryEnumerationOptions options = NSDirectoryEnumerationSkipsHiddenFiles |
            NSDirectoryEnumerationSkipsPackageDescendants | NSDirectoryEnumerationProducesRelativePathURLs;
        if (!deep) options |= NSDirectoryEnumerationSkipsSubdirectoryDescendants;
        NSDirectoryEnumerator<NSURL *> *walk =
            [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:folder isDirectory:YES]
                               includingPropertiesForKeys:keys options:options
                                             errorHandler:^BOOL(NSURL *url, NSError *error) { return YES; }];
        NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"\x1e\x1f"];
        NSMutableDictionary *known = [NSMutableDictionary dictionary];
        NSMutableString *text = [NSMutableString string];
        NSUInteger count = 0;
        for (NSURL *url in walk) {
            @autoreleasepool {
                if (!vp_may_show(url.pathExtension.lowercaseString, known)) continue;
                if (!vp_is_stream(url)) continue;
                NSString *name = url.relativePath;
                NSDictionary *info = [url resourceValuesForKeys:keys error:NULL];
                if (!info || [info[NSURLIsDirectoryKey] boolValue]) continue;
                if ([name rangeOfCharacterFromSet:separators].location != NSNotFound) continue;
                double modified = [info[NSURLContentModificationDateKey] timeIntervalSince1970];
                [text appendFormat:@"%@\x1f%llu\x1f%llu\x1f%u\x1e", name, (unsigned long long)MAX(0.0, modified * 1000),
                                   [info[NSURLFileSizeKey] unsignedLongLongValue], vp_stars(info[NSURLTagNamesKey])];
                if (++count >= VpMaxFiles) break;
            }
        }
        return [text dataUsingEncoding:NSUTF8StringEncoding];
    }
}

static NSData *g_listing;
static NSString *g_folder;
static BOOL g_deep, g_listing_now, g_list_again;
static FSEventStreamRef g_watch;

// One listing at a time: changes that arrive meanwhile ask for one more.
static void vp_list_later(void) {
    if (g_listing_now) {
        g_list_again = YES;
        return;
    }
    g_listing_now = YES;
    NSString *folder = g_folder;
    BOOL deep = g_deep;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *found = vp_list(folder, deep, YES);
        dispatch_async(dispatch_get_main_queue(), ^{
            g_listing_now = NO;
            if ([folder isEqualToString:g_folder] && deep == g_deep) {
                g_listing = found;
                vp_push(EvListed, 0, 0, nil);
            }
            if (g_list_again) {
                g_list_again = NO;
                vp_list_later();
            }
        });
    });
}

static void vp_changed(ConstFSEventStreamRef stream, void *info, size_t count, void *paths,
                       const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    char root[PATH_MAX];
    if (!realpath(g_folder.fileSystemRepresentation, root)) return;
    size_t n = strlen(root);
    for (size_t i = 0; i < count; i++) {
        const char *at = ((const char **)paths)[i];
        // Events name the folder that changed. Only its own files matter when flat.
        BOOL same = strncmp(at, root, n) == 0 && (at[n] == 0 || strcmp(at + n, "/") == 0);
        if (g_deep || same || (flags[i] & kFSEventStreamEventFlagMustScanSubDirs)) {
            vp_list_later();
            return;
        }
    }
}

static void vp_watch(void) {
    if (g_watch) {
        FSEventStreamStop(g_watch);
        FSEventStreamInvalidate(g_watch);
        FSEventStreamRelease(g_watch);
        g_watch = NULL;
    }
    g_watch = FSEventStreamCreate(NULL, vp_changed, NULL, (__bridge CFArrayRef)@[ g_folder ], kFSEventStreamEventIdSinceNow,
                                  0.3, kFSEventStreamCreateFlagNoDefer);
    if (!g_watch) return;
    FSEventStreamSetDispatchQueue(g_watch, dispatch_get_main_queue());
    FSEventStreamStart(g_watch);
}

void vp_folder(const uint8_t *path, size_t path_len, uint32_t deep, uint32_t now) {
    NSString *folder = vp_string(path, path_len);
    if (!folder) return;
    BOOL moved = ![folder isEqualToString:g_folder];
    g_folder = folder;
    g_deep = deep != 0;
    if (moved || !g_watch) vp_watch();
    if (now) g_listing = vp_list(folder, NO, NO);
    vp_list_later();
}

uint64_t vp_listing_size(void) { return g_listing.length; }

void vp_listing(uint8_t *out, size_t out_cap, uint64_t *out_len) {
    *out_len = g_listing.length <= out_cap ? g_listing.length : 0;
    if (*out_len) memcpy(out, g_listing.bytes, *out_len);
    g_listing = nil;
}

int32_t vp_rate(const uint8_t *path, size_t path_len, uint32_t stars) {
    NSString *s = vp_string(path, path_len);
    if (!s) return -1;
    NSURL *url = [NSURL fileURLWithPath:s];
    NSArray<NSString *> *tags = nil;
    if (![url getResourceValue:&tags forKey:NSURLTagNamesKey error:NULL]) return -2;
    // The person's other tags stay.
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *tag in tags) {
        if (!vp_stars(@[ tag ])) [kept addObject:tag];
    }
    if (stars) [kept addObject:[@"★★★★★" substringToIndex:MIN(stars, 5u)]];
    return [url setResourceValue:kept forKey:NSURLTagNamesKey error:NULL] ? 0 : -3;
}

// Each entry is what one command moved, as [from, to] pairs.
static NSMutableArray<NSArray<NSArray<NSURL *> *> *> *g_undo;

static void vp_can_undo(NSArray<NSArray<NSURL *> *> *pairs) {
    if (!pairs.count) return;
    if (!g_undo) g_undo = [NSMutableArray array];
    [g_undo addObject:pairs];
}

// "a.jpg", else "a 2.jpg", "a 3.jpg": a file that is already there is never replaced.
static NSURL *vp_free_name(NSURL *folder, NSString *name) {
    NSURL *to = [folder URLByAppendingPathComponent:name];
    for (int n = 2; [NSFileManager.defaultManager fileExistsAtPath:to.path]; n++) {
        NSString *numbered = [NSString stringWithFormat:@"%@ %d", name.stringByDeletingPathExtension, n];
        if (name.pathExtension.length) numbered = [numbered stringByAppendingPathExtension:name.pathExtension];
        to = [folder URLByAppendingPathComponent:numbered];
    }
    return to;
}

NSUInteger vp_transfer(NSArray<NSString *> *paths, NSURL *folder, BOOL copy, NSMutableArray<NSArray<NSURL *> *> *moved) {
    NSFileManager *files = [NSFileManager new];
    NSString *into = folder.URLByResolvingSymlinksInPath.path;
    NSUInteger done = 0;
    for (NSString *path in paths) {
        NSURL *from = [NSURL fileURLWithPath:path];
        if (!copy && [from.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath.path isEqualToString:into]) continue;
        NSURL *to = vp_free_name(folder, from.lastPathComponent);
        BOOL ok = copy ? [files copyItemAtURL:from toURL:to error:NULL] : [files moveItemAtURL:from toURL:to error:NULL];
        if (!ok) continue;
        done++;
        if (!copy) [moved addObject:@[ from, to ]];
    }
    return done;
}

void vp_batch(uint32_t copy, const uint8_t *paths, size_t paths_len) {
    NSArray<NSString *> *list = [vp_string(paths, paths_len) componentsSeparatedByString:@"\x1e"];
    if (!list.count) return;
    NSString *what = list.count == 1 ? @"1 file" : [NSString stringWithFormat:@"%lu files", (unsigned long)list.count];
    // Sheets must not start from inside the event read.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.canCreateDirectories = YES;
        panel.message = [NSString stringWithFormat:@"%@ %@ to:", copy ? @"Copy" : @"Move", what];
        panel.prompt = copy ? @"Copy" : @"Move";
        [panel beginSheetModalForWindow:vp_content_view().window completionHandler:^(NSModalResponse response) {
            if (response != NSModalResponseOK || !panel.URL) return;
            NSURL *folder = panel.URL;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSMutableArray *moved = [NSMutableArray array];
                NSUInteger done = vp_transfer(list, folder, copy != 0, moved);
                dispatch_async(dispatch_get_main_queue(), ^{
                    vp_can_undo(moved);
                    vp_list_later();
                    NSString *verb = copy ? @"Copied" : @"Moved";
                    vp_push(EvSay, 0, 0, done == list.count
                        ? [NSString stringWithFormat:@"%@ %@%@", verb, what, copy ? @"" : @"  -  Cmd+Z to undo"]
                        : [NSString stringWithFormat:@"%@ %lu of %@", verb, (unsigned long)done, what]);
                });
            });
        }];
    });
}

int32_t vp_trash(const uint8_t *path, size_t path_len) {
    NSString *s = vp_string(path, path_len);
    if (!s) return -1;
    NSURL *from = [NSURL fileURLWithPath:s], *to = nil;
    if (![NSFileManager.defaultManager trashItemAtURL:from resultingItemURL:&to error:NULL]) return -2;
    if (to) vp_can_undo(@[ @[ from, to ] ]);
    return 0;
}

int32_t vp_undo(uint8_t *path, size_t path_cap, uint64_t *path_len) {
    *path_len = 0;
    NSArray<NSArray<NSURL *> *> *pairs = g_undo.lastObject;
    if (!pairs) return 0;
    [g_undo removeLastObject];
    int32_t back = 0;
    for (NSArray<NSURL *> *pair in pairs) {
        // Fails rather than replace a file that took the old name meanwhile.
        if (![NSFileManager.defaultManager moveItemAtURL:pair[1] toURL:pair[0] error:NULL]) continue;
        if (!back) vp_copy_out(pair[0].path, path, path_cap, path_len);
        back++;
    }
    return back ? back : -1;
}

BOOL vp_can_take_back(void) { return g_undo.count > 0; }

// Folder and file name in turn, the latest folder last.
static NSString *const VpPlaces = @"places";

NSArray<NSString *> *vp_recent_folders(void) {
    NSArray<NSString *> *places = [NSUserDefaults.standardUserDefaults stringArrayForKey:VpPlaces];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (NSUInteger i = places.count / 2; i-- > 0 && found.count < 10;) {
        NSString *folder = places[i * 2];
        if (![folder isEqualToString:g_folder] && [NSFileManager.defaultManager fileExistsAtPath:folder]) [found addObject:folder];
    }
    return found;
}

void vp_forget_folders(void) { [NSUserDefaults.standardUserDefaults removeObjectForKey:VpPlaces]; }

void vp_remember(const uint8_t *folder, size_t folder_len, const uint8_t *name, size_t name_len) {
    NSString *at = vp_string(folder, folder_len), *file = vp_string(name, name_len);
    if (!at || !file) return;
    NSMutableArray *places = [[NSUserDefaults.standardUserDefaults stringArrayForKey:VpPlaces] mutableCopy] ?: [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < places.count; i += 2) {
        if ([places[i] isEqualToString:at]) {
            [places removeObjectsInRange:NSMakeRange(i, 2)];
            break;
        }
    }
    [places addObjectsFromArray:@[ at, file ]];
    if (places.count > 200) [places removeObjectsInRange:NSMakeRange(0, places.count - 200)];
    [NSUserDefaults.standardUserDefaults setObject:places forKey:VpPlaces];
}

void vp_recall(const uint8_t *folder, size_t folder_len, uint8_t *name, size_t name_cap, uint64_t *name_len) {
    *name_len = 0;
    NSString *at = vp_string(folder, folder_len);
    NSArray<NSString *> *places = [NSUserDefaults.standardUserDefaults stringArrayForKey:VpPlaces];
    for (NSUInteger i = 0; i + 1 < places.count; i += 2) {
        if ([places[i] isEqualToString:at]) vp_copy_out(places[i + 1], name, name_cap, name_len);
    }
}
