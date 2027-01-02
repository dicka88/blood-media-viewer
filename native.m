#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "native.h"
#include "library.h"

// Wakes the toolkit's event loop so queued input is handled at once.
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

// Command numbers, shared with `command` in state.blood.
enum {
    CmdOpen = 1, CmdPrev, CmdNext, CmdFirst, CmdLast, CmdZoomIn, CmdZoomOut, CmdActual,
    CmdFit, CmdRotateLeft, CmdRotateRight, CmdInfo, CmdSlideshow, CmdCopy, CmdReveal,
    CmdTrash, CmdUndo, CmdPlay, CmdMute, CmdHelp, CmdEscape, CmdUp, CmdDown, CmdSpace,
    CmdSeekBack, CmdSeekForward, CmdPrint, CmdExport, CmdEdit, CmdWallpaper, CmdHidden,
    CmdImmerse, CmdThumbs, CmdPlayFull, CmdNewWindow, CmdGrid, CmdSubfolders, CmdLoop, CmdReverse,
    CmdSortName = 60, CmdSortDate, CmdSortSize, CmdSlower, CmdFaster, CmdStepBack, CmdStepForward,
    CmdQuieter, CmdLouder, CmdMoveShown, CmdCopyShown, CmdOpenWith,
    CmdRate = 80,    // plus 0 to 5 stars
    CmdFilter = 90,  // plus 0 for all, 1 to 5 for at least that many stars, 6 for unrated
};

@interface VpEvent : NSObject
@property uint32_t kind;
@property float x, y;
@property(copy) NSString *path;
@end
@implementation VpEvent
@end

static NSMutableArray<VpEvent *> *g_events;
static uint64_t g_host;
static __weak NSWindow *g_window;
NSView *vp_content_view(void) { return g_window.contentView; }
static BOOL g_zoomed;
static CGFloat g_top = 50, g_bottom = 90, g_right;
static BOOL g_immersive, g_active, g_low;
static CFTimeInterval g_moved;
static NSRect g_unzoomed;
static NSTimer *g_animation;
static NSToolbar *g_toolbar;
static uint32_t g_flags;
enum { FlagHas = 1, FlagSlideshow = 2, FlagInfo = 4, FlagImmersive = 8, FlagBars = 16, FlagAutohide = 32,
       FlagSubfolders = 64, FlagGrid = 128, FlagReverse = 256, FlagLoop = 512 };
// Above them: two bits for the sort order, three for the filter, and then these.
enum { FlagPages = 1 << 15, FlagVideo = 1 << 16, FlagPlaying = 1 << 17 };
static uint32_t vp_sort_order(void) { return g_flags >> 10 & 3; }
static uint32_t vp_filter(void) { return g_flags >> 12 & 7; }

// The type of the file on screen, whose name is the window's title.
static UTType *vp_shown_type(void) {
    return g_flags & FlagHas ? [UTType typeWithFilenameExtension:g_window.title.pathExtension] : nil;
}

// Does this command do anything now? Menus and toolbar dim the ones that do not.
static BOOL vp_can(uint32_t c) {
    BOOL has = (g_flags & FlagHas) != 0, video = (g_flags & FlagVideo) != 0, grid = (g_flags & FlagGrid) != 0;
    switch (c) {
        case CmdOpen: case CmdNewWindow: case CmdHelp: case CmdSubfolders: case CmdLoop: case CmdReverse: case CmdThumbs:
            return YES;
        case CmdUndo:
            return vp_can_take_back();
        case CmdPlay: case CmdSlower: case CmdFaster: case CmdStepBack: case CmdStepForward: case CmdQuieter: case CmdLouder: case CmdMute:
            return video && !grid;
        case CmdRotateLeft: case CmdRotateRight:
            return has && !video && !grid;
        case CmdZoomIn: case CmdZoomOut: case CmdActual: case CmdFit: case CmdInfo:
            return has && !grid;
        case CmdExport: case CmdWallpaper:
            return [vp_shown_type() conformsToType:UTTypeImage];
        case CmdPrint:
            return [vp_shown_type() conformsToType:UTTypeImage] || [vp_shown_type() conformsToType:UTTypePDF];
    }
    return has || (c >= CmdSortName && c <= CmdSortSize) || (c >= CmdFilter && c <= CmdFilter + 6);
}

// The toolkit's own backdrop call (its GlassKnobs): real system glass behind the window.
typedef struct { float glass, frost, tint, radius; uint32_t rgb, style, appearance; } VpGlass;
extern uint64_t blood_ui_set_glass(uint64_t host, const VpGlass *knobs, uint64_t count);
// Edges held during a window resize: 1 left, 2 right, 4 top, 8 bottom.
static unsigned g_edges;
static CGPoint g_grab;
static NSRect g_start;
static BOOL g_from_grid;

void vp_push(uint32_t kind, float x, float y, NSString *path) {
    if (!g_events) g_events = [NSMutableArray array];
    VpEvent *e = [VpEvent new];
    e.kind = kind;
    e.x = x;
    e.y = y;
    e.path = path;
    [g_events addObject:e];
    if (g_host) blood_ui_post_event(g_host, 0x4001, 0, 0, 0);
}

// Files double-clicked in Finder, "Open With", or dropped on the Dock icon.
static void vp_open_urls(id self, SEL cmd, NSApplication *app, NSArray<NSURL *> *urls) {
    for (NSURL *url in urls) {
        if (url.isFileURL) {
            vp_push(EvOpenPath, 0, 0, url.path);
            if (g_window) {
                [NSApp unhide:nil];
                [NSApp activateIgnoringOtherApps:YES];
                [g_window makeKeyAndOrderFront:nil];
            }
            break;
        }
    }
}

__attribute__((constructor)) static void vp_install_open_handler(void) {
    // The toolkit's app delegate does not handle documents; teach it to.
    Class delegate = objc_getClass("UiAppDelegate");
    if (delegate) class_addMethod(delegate, @selector(application:openURLs:), (IMP)vp_open_urls, "v@:@@");
}

@interface VpDropView : NSView
@end
@implementation VpDropView
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender { return NSDragOperationCopy; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSURL *url = [NSURL URLFromPasteboard:sender.draggingPasteboard];
    if (!url.isFileURL) return NO;
    vp_push(EvOpenPath, 0, 0, url.path);
    return YES;
}
@end

// The app picked from "Open With".
static NSURL *g_open_with;

// "Open at Login" is a launch agent that starts the app hidden, so that the
// first file of the day opens as quickly as the rest.
static NSString *vp_login_agent(void) {
    return [NSString stringWithFormat:@"%@/Library/LaunchAgents/%@.login.plist",
                                      NSHomeDirectory(), NSBundle.mainBundle.bundleIdentifier];
}

static BOOL vp_started_in_background(void) {
    return [NSProcessInfo.processInfo.arguments containsObject:@"--background"];
}

@interface VpMenuTarget : NSObject
@end
@implementation VpMenuTarget
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    uint32_t c = (uint32_t)item.tag;
    // Or a plain "1" typed in a panel would rate the picture behind it.
    if (c && (g_window.attachedSheet || NSApp.modalWindow || (NSApp.keyWindow && NSApp.keyWindow != g_window))) return NO;
    BOOL on = (c == CmdThumbs && (g_flags & FlagAutohide)) || (c == CmdSubfolders && (g_flags & FlagSubfolders)) ||
              (c == CmdGrid && (g_flags & FlagGrid)) || (c == CmdReverse && (g_flags & FlagReverse)) ||
              (c == CmdLoop && (g_flags & FlagLoop)) ||
              (c >= CmdSortName && c <= CmdSortSize && c - CmdSortName == vp_sort_order()) ||
              (c >= CmdFilter && c <= CmdFilter + 6 && c - CmdFilter == vp_filter());
    if (c) item.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    return !c || vp_can(c);
}
- (void)run:(NSMenuItem *)item { vp_push((uint32_t)item.tag, 0, 0, nil); }
- (void)close:(id)sender { [g_window performClose:nil]; }
- (void)tool:(NSToolbarItem *)item { vp_push((uint32_t)item.tag, 0, 0, nil); }
- (void)about:(id)sender {
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionCredits : [[NSAttributedString alloc]
            initWithString:@"Photo, video and PDF viewer.\nWritten in Blood 0.0.30, drawn with Metal."
                attributes:@{NSForegroundColorAttributeName : NSColor.secondaryLabelColor,
                             NSFontAttributeName : [NSFont systemFontOfSize:11]}],
    }];
    [NSApp activate];
}
- (void)activityMonitor:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"]];
}
- (void)openAtLogin:(NSMenuItem *)item {
    NSString *path = vp_login_agent();
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    if ([files fileExistsAtPath:path]) {
        [files removeItemAtPath:path error:&error];
    } else {
        NSDictionary *agent = @{
            @"Label" : [NSString stringWithFormat:@"%@.login", NSBundle.mainBundle.bundleIdentifier],
            @"ProgramArguments" : @[ @"/usr/bin/open", @"-g", @"-j", @"-a", NSBundle.mainBundle.bundlePath,
                                     @"--args", @"--background" ],
            @"RunAtLoad" : @YES,
            @"LimitLoadToSessionType" : @"Aqua",
        };
        [files createDirectoryAtPath:path.stringByDeletingLastPathComponent
         withIntermediateDirectories:YES attributes:nil error:NULL];
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:agent
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0 error:&error];
        [data writeToFile:path options:NSDataWritingAtomic error:&error];
    }
    item.state = [files fileExistsAtPath:path] ? NSControlStateValueOn : NSControlStateValueOff;
    if (error) [NSApp presentError:error];
}
- (void)recent:(NSMenuItem *)item { vp_push(EvOpenPath, 0, 0, item.representedObject); }
- (void)forget:(id)sender { vp_forget_folders(); }
- (void)openWith:(NSMenuItem *)item {
    g_open_with = item.representedObject;
    vp_push(CmdOpenWith, 0, 0, nil);
}
@end
static VpMenuTarget *g_target;

// "Open Recent" and "Open With", filled each time they open.
@interface VpOpenMenus : NSObject <NSMenuDelegate>
@end
@implementation VpOpenMenus
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    if ([menu.title isEqualToString:@"Open Recent"]) {
        for (NSString *folder in vp_recent_folders()) {
            NSMenuItem *item = [menu addItemWithTitle:folder.lastPathComponent action:@selector(recent:) keyEquivalent:@""];
            item.toolTip = folder.stringByAbbreviatingWithTildeInPath;
            [self fill:item with:folder icon:folder];
        }
        if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *clear = [menu addItemWithTitle:@"Clear Menu" action:menu.numberOfItems ? @selector(forget:) : nil keyEquivalent:@""];
        clear.target = g_target;
        return;
    }
    UTType *type = vp_shown_type();
    if (!type) return;
    for (NSURL *app in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenContentType:type]) {
        if ([[NSBundle bundleWithURL:app].bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) continue;
        NSString *name = [NSFileManager.defaultManager displayNameAtPath:app.path];
        // Two copies of one app would look the same.
        if ([menu indexOfItemWithTitle:name] >= 0) continue;
        [self fill:[menu addItemWithTitle:name action:@selector(openWith:) keyEquivalent:@""] with:app icon:app.path];
    }
}
- (void)fill:(NSMenuItem *)item with:(id)object icon:(NSString *)path {
    item.target = g_target;
    item.representedObject = object;
    item.image = [NSWorkspace.sharedWorkspace iconForFile:path];
    item.image.size = NSMakeSize(16, 16);
}
@end
static VpOpenMenus *g_open_menus;

static NSMenuItem *vp_item(NSMenu *menu, NSString *title, uint32_t cmd, NSString *key,
                           NSEventModifierFlags mods) {
    NSMenuItem *item = [menu addItemWithTitle:title action:@selector(run:) keyEquivalent:key];
    item.keyEquivalentModifierMask = mods;
    item.target = g_target;
    item.tag = cmd;
    return item;
}

static NSMenu *vp_menu_at(NSMenu *bar, NSString *title, NSInteger index) {
    NSMenuItem *holder = [[NSMenuItem alloc] init];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    holder.submenu = menu;
    [bar insertItem:holder atIndex:MIN(index, bar.numberOfItems)];
    return menu;
}

static NSMenu *vp_submenu(NSMenu *menu, NSString *title) {
    NSMenuItem *holder = [menu addItemWithTitle:title action:nil keyEquivalent:@""];
    holder.submenu = [[NSMenu alloc] initWithTitle:title];
    return holder.submenu;
}

static NSString *vp_star_text(int stars) { return [@"★★★★★" substringToIndex:(NSUInteger)stars]; }

static void vp_fill_order_menus(NSMenu *m) {
    NSMenu *sort = vp_submenu(m, @"Sort By");
    vp_item(sort, @"Name", CmdSortName, @"", 0);
    vp_item(sort, @"Date Modified, Newest First", CmdSortDate, @"", 0);
    vp_item(sort, @"Size, Largest First", CmdSortSize, @"", 0);
    [sort addItem:NSMenuItem.separatorItem];
    vp_item(sort, @"Reverse Order", CmdReverse, @"", 0);
    NSMenu *filter = vp_submenu(m, @"Show Only");
    vp_item(filter, @"All Files", CmdFilter, @"0", NSEventModifierFlagOption);
    for (int n = 1; n <= 5; n++) {
        vp_item(filter, n < 5 ? [vp_star_text(n) stringByAppendingString:@" and Up"] : vp_star_text(n), CmdFilter + (uint32_t)n,
                [NSString stringWithFormat:@"%d", n], NSEventModifierFlagOption);
    }
    vp_item(filter, @"Unrated", CmdFilter + 6, @"6", NSEventModifierFlagOption);
    vp_item(m, @"Include Subfolders", CmdSubfolders, @"d", 0);
}

static void vp_fill_rate_menu(NSMenu *m) {
    for (int n = 1; n <= 5; n++) {
        vp_item(m, vp_star_text(n), CmdRate + (uint32_t)n, [NSString stringWithFormat:@"%d", n], 0);
    }
    vp_item(m, @"No Rating", CmdRate, @"`", 0);
}

static void vp_fill_video_menu(NSMenu *m) {
    vp_item(m, @"Play or Pause", CmdPlay, @"k", 0);
    vp_item(m, @"Repeat", CmdLoop, @"r", 0);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Slower", CmdSlower, @"[", 0);
    vp_item(m, @"Faster", CmdFaster, @"]", 0);
    vp_item(m, @"Previous Frame", CmdStepBack, @",", 0);
    vp_item(m, @"Next Frame", CmdStepForward, @".", 0);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Volume Up", CmdLouder, [NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey], NSEventModifierFlagShift);
    vp_item(m, @"Volume Down", CmdQuieter, [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey], NSEventModifierFlagShift);
    vp_item(m, @"Mute", CmdMute, @"m", 0);
}

static void vp_fill_view_menu(NSMenu *m) {
    NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    vp_item(m, @"Grid", CmdGrid, @"g", 0);
    vp_fill_order_menus(m);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Zoom In", CmdZoomIn, @"+", cmd);
    vp_item(m, @"Zoom Out", CmdZoomOut, @"-", cmd);
    vp_item(m, @"Actual Size", CmdActual, @"0", cmd);
    vp_item(m, @"Zoom to Fit", CmdFit, @"9", cmd);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Rotate Left", CmdRotateLeft, @"l", cmd);
    vp_item(m, @"Rotate Right", CmdRotateRight, @"r", cmd);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Full Screen Picture", CmdImmerse, @"f", 0);
    vp_item(m, @"Auto-hide Thumbnails", CmdThumbs, @"t", 0);
    vp_item(m, @"Show Info", CmdInfo, @"i", cmd);
    vp_item(m, @"Slideshow", CmdSlideshow, @"s", 0);
    // AppKit knows this item and names it "Enter" or "Exit" itself.
    NSMenuItem *full = [m addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    full.keyEquivalentModifierMask = cmd | NSEventModifierFlagControl;
}

static void vp_fill_file_menu(NSMenu *m) {
    NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    vp_item(m, @"New Window", CmdNewWindow, @"n", cmd);
    vp_item(m, @"Open…", CmdOpen, @"o", cmd);
    if (!g_open_menus) g_open_menus = [VpOpenMenus new];
    vp_submenu(m, @"Open Recent").delegate = g_open_menus;
    NSMenuItem *close = [m addItemWithTitle:@"Close Window" action:@selector(close:) keyEquivalent:@"w"];
    close.target = g_target;
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Copy File", CmdCopy, @"c", cmd);
    vp_item(m, @"Reveal in Finder", CmdReveal, @"r", cmd | NSEventModifierFlagShift);
    vp_item(m, @"Edit in Preview", CmdEdit, @"e", cmd);
    vp_submenu(m, @"Open With").delegate = g_open_menus;
    vp_item(m, @"Export As…", CmdExport, @"e", cmd | NSEventModifierFlagShift);
    vp_item(m, @"Print…", CmdPrint, @"p", cmd);
    vp_item(m, @"Set as Desktop Picture", CmdWallpaper, @"", 0);
    [m addItem:NSMenuItem.separatorItem];
    vp_fill_rate_menu(vp_submenu(m, @"Rating"));
    vp_item(m, @"Move All Shown Files To…", CmdMoveShown, @"m", cmd | NSEventModifierFlagShift);
    vp_item(m, @"Copy All Shown Files To…", CmdCopyShown, @"c", cmd | NSEventModifierFlagShift);
    [m addItem:NSMenuItem.separatorItem];
    vp_item(m, @"Move to Trash", CmdTrash, @"\b", cmd);
    vp_item(m, @"Undo Move", CmdUndo, @"z", cmd);
}

typedef struct { __unsafe_unretained NSString *name, *symbol, *label; uint32_t command; } VpTool;
static const VpTool g_tools[] = {
    {@"open", @"folder", @"Open", CmdOpen},
    {@"rotate", @"rotate.right", @"Rotate", CmdRotateRight},
    {@"zout", @"minus.magnifyingglass", @"Zoom Out", CmdZoomOut},
    {@"zin", @"plus.magnifyingglass", @"Zoom In", CmdZoomIn},
    {@"grid", @"square.grid.3x3", @"Grid", CmdGrid},
    {@"slides", @"play.rectangle", @"Slideshow", CmdSlideshow},
    {@"copy", @"doc.on.doc", @"Copy", CmdCopy},
    {@"trash", @"trash", @"Move to Trash", CmdTrash},
    {@"reveal", @"magnifyingglass.circle", @"Reveal in Finder", CmdReveal},
    {@"thumbs", @"rectangle.bottomthird.inset.filled", @"Auto-hide Thumbnails", CmdThumbs},
    {@"info", @"info.circle", @"Info", CmdInfo},
    {@"help", @"keyboard", @"Keyboard Shortcuts", CmdHelp},
};

// A real toolbar: the system draws its glass, hover, tooltips and overflow menu.
@interface VpToolbar : NSObject <NSToolbarDelegate>
@end
@implementation VpToolbar
- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)bar {
    return @[ @"open", NSToolbarFlexibleSpaceItemIdentifier, @"grid", NSToolbarSpaceItemIdentifier, @"rotate", @"zout", @"zin", NSToolbarSpaceItemIdentifier,
              @"slides", @"copy", @"trash", @"reveal", NSToolbarSpaceItemIdentifier, @"thumbs", @"info", @"help" ];
}
- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)bar { return [self toolbarDefaultItemIdentifiers:bar]; }
- (NSToolbarItem *)toolbar:(NSToolbar *)bar itemForItemIdentifier:(NSString *)name
    willBeInsertedIntoToolbar:(BOOL)inserted {
    for (size_t i = 0; i < sizeof g_tools / sizeof g_tools[0]; i++) {
        if (![g_tools[i].name isEqualToString:name]) continue;
        NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:name];
        item.image = [NSImage imageWithSystemSymbolName:g_tools[i].symbol accessibilityDescription:g_tools[i].label];
        item.label = g_tools[i].label;
        item.toolTip = g_tools[i].label;
        item.bordered = YES;
        item.tag = g_tools[i].command;
        item.target = g_target;
        item.action = @selector(tool:);
        item.autovalidates = NO;
        item.navigational = g_tools[i].command == CmdOpen;
        return item;
    }
    return nil;
}
@end
static VpToolbar *g_toolbar_owner;

static void vp_sync_toolbar(void) {
    // This runs for each zoom step, so only what differs is touched.
    static NSMutableDictionary<NSString *, NSString *> *symbols;
    if (!symbols) symbols = [NSMutableDictionary dictionary];
    for (NSToolbarItem *item in g_toolbar.items) {
        uint32_t c = (uint32_t)item.tag;
        if (!c) continue;
        if (item.enabled != vp_can(c)) item.enabled = vp_can(c);
        NSString *symbol = nil;
        if (c == CmdSlideshow) symbol = g_flags & FlagSlideshow ? @"pause.rectangle" : @"play.rectangle";
        if (c == CmdGrid) symbol = g_flags & FlagGrid ? @"photo" : @"square.grid.3x3";
        if (c == CmdInfo) symbol = g_flags & FlagInfo ? @"info.circle.fill" : @"info.circle";
        if (c == CmdThumbs) symbol = g_flags & FlagAutohide ? @"rectangle" : @"rectangle.bottomthird.inset.filled";
        if (!symbol || [symbols[item.itemIdentifier] isEqualToString:symbol]) continue;
        symbols[item.itemIdentifier] = symbol;
        item.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:item.label];
    }
    BOOL visible = !(g_flags & FlagImmersive) || (g_flags & FlagBars);
    if (g_toolbar.visible != visible) g_toolbar.visible = visible;
}

// The display stays on during a slideshow and while a video plays.
static void vp_keep_awake(void) {
    static id<NSObject> awake;
    BOOL want = (g_flags & FlagSlideshow) || ((g_flags & FlagVideo) && (g_flags & FlagPlaying));
    if (want == (awake != nil)) return;
    if (want) {
        awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled
                                                             reason:@"Showing a slideshow or video"];
    } else {
        [NSProcessInfo.processInfo endActivity:awake];
        awake = nil;
    }
}

static NSString *vp_bytes(long long n, NSByteCountFormatterCountStyle style) {
    return [NSByteCountFormatter stringFromByteCount:n countStyle:style];
}

// Sizes of the files directly inside `path`, or of the whole tree.
static long long vp_folder_size(NSString *path, BOOL deep, NSUInteger *count) {
    NSDirectoryEnumerator *walk = [NSFileManager.defaultManager enumeratorAtPath:path];
    long long total = 0;
    NSUInteger files = 0;
    while ([walk nextObject]) {
        NSDictionary *a = walk.fileAttributes;
        if (!deep && [a.fileType isEqualToString:NSFileTypeDirectory]) [walk skipDescendants];
        if (![a.fileType isEqualToString:NSFileTypeRegular]) continue;
        total += (long long)a.fileSize;
        files++;
    }
    if (count) *count = files;
    return total;
}

// Filled each time the menu opens.
@interface VpUsage : NSObject <NSMenuDelegate>
@end
@implementation VpUsage
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    void (^row)(NSString *) = ^(NSString *text) {
        [menu addItem:[[NSMenuItem alloc] initWithTitle:text action:nil keyEquivalent:@""]];
    };
    task_vm_info_data_t task = {0};
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&task, &n) == KERN_SUCCESS) {
        row([NSString stringWithFormat:@"RAM, this app: %@ (peak %@)",
             vp_bytes((long long)task.phys_footprint, NSByteCountFormatterCountStyleMemory),
             vp_bytes((long long)task.ledger_phys_footprint_peak, NSByteCountFormatterCountStyleMemory)]);
    }
    vm_statistics64_data_t vm = {0};
    mach_msg_type_number_t m = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &m) == KERN_SUCCESS) {
        long long used = (long long)(vm.internal_page_count - vm.purgeable_count + vm.wire_count +
                                     vm.compressor_page_count) * (long long)vm_page_size;
        row([NSString stringWithFormat:@"RAM, this Mac: %@ of %@ used",
             vp_bytes(used, NSByteCountFormatterCountStyleMemory),
             vp_bytes((long long)NSProcessInfo.processInfo.physicalMemory, NSByteCountFormatterCountStyleMemory)]);
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSDictionary *disk = [[NSURL fileURLWithPath:NSHomeDirectory()]
        resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey, NSURLVolumeTotalCapacityKey ]
                        error:NULL];
    if (disk) {
        row([NSString stringWithFormat:@"Disk: %@ free of %@",
             vp_bytes([disk[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue], NSByteCountFormatterCountStyleFile),
             vp_bytes([disk[NSURLVolumeTotalCapacityKey] longLongValue], NSByteCountFormatterCountStyleFile)]);
    }
    row([NSString stringWithFormat:@"Disk, this app: %@",
         vp_bytes(vp_folder_size(NSBundle.mainBundle.bundlePath, YES, NULL), NSByteCountFormatterCountStyleFile)]);
    NSString *saved = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MediaViewer/last-folder"];
    NSString *folder = [[NSString stringWithContentsOfFile:saved encoding:NSUTF8StringEncoding error:NULL]
        stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    if (folder.length) {
        NSUInteger files = 0;
        long long size = vp_folder_size(folder, NO, &files);
        row([NSString stringWithFormat:@"Disk, current folder: %@ in %lu files",
             vp_bytes(size, NSByteCountFormatterCountStyleFile), (unsigned long)files]);
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *monitor = [[NSMenuItem alloc] initWithTitle:@"Open Activity Monitor"
                                                     action:@selector(activityMonitor:) keyEquivalent:@""];
    monitor.target = g_target;
    [menu addItem:monitor];
}
@end
static VpUsage *g_usage;

static void vp_build_menus(void) {
    NSMenu *bar = NSApp.mainMenu;
    if (!bar) return;
    // The toolkit's Edit menu is for text fields, which this app has none of, and
    // the View menu below takes the place of its own.
    for (NSInteger i = bar.numberOfItems - 1; i >= 1; i--) {
        if ([@[ @"Edit", @"View" ] containsObject:[bar itemAtIndex:i].submenu.title]) [bar removeItemAtIndex:i];
    }
    NSMenu *app = bar.numberOfItems ? [bar itemAtIndex:0].submenu : nil;
    if (app) {
        NSInteger at = MAX(0, app.numberOfItems - 1);  // above Quit
        NSMenuItem *login = [[NSMenuItem alloc] initWithTitle:@"Open at Login"
                                                       action:@selector(openAtLogin:) keyEquivalent:@""];
        login.target = g_target;
        login.state = [NSFileManager.defaultManager fileExistsAtPath:vp_login_agent()] ? NSControlStateValueOn
                                                                                      : NSControlStateValueOff;
        [app insertItem:login atIndex:at];
        [app insertItem:NSMenuItem.separatorItem atIndex:at + 1];
        NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About Media Viewer"
                                                       action:@selector(about:) keyEquivalent:@""];
        about.target = g_target;
        [app insertItem:about atIndex:0];
        [app insertItem:NSMenuItem.separatorItem atIndex:1];
    }
    vp_fill_file_menu(vp_menu_at(bar, @"File", 1));
    vp_fill_view_menu(vp_menu_at(bar, @"View", 2));
    NSMenu *go = vp_menu_at(bar, @"Go", 3);
    vp_item(go, @"Previous", CmdPrev, @"", 0);
    vp_item(go, @"Next", CmdNext, @"", 0);
    vp_item(go, @"First", CmdFirst, @"", 0);
    vp_item(go, @"Last", CmdLast, @"", 0);
    vp_fill_video_menu(vp_menu_at(bar, @"Video", 4));
    NSMenu *usage = vp_menu_at(bar, @"Usage", 5);
    g_usage = [VpUsage new];
    usage.delegate = g_usage;
    usage.autoenablesItems = YES;
    vp_item(vp_menu_at(bar, @"Help", 99), @"Keyboard Shortcuts", CmdHelp, @"/", NSEventModifierFlagCommand);
}

// Returns 0 for keys the app leaves to the system (Cmd+Q, Cmd+H, Cmd+M, ...).
static uint32_t vp_key_command(NSEvent *e) {
    NSEventModifierFlags m = e.modifierFlags;
    BOOL cmd = (m & NSEventModifierFlagCommand) != 0;
    BOOL shift = (m & NSEventModifierFlagShift) != 0, option = (m & NSEventModifierFlagOption) != 0;
    NSString *s = e.charactersIgnoringModifiers.lowercaseString;
    unichar c = s.length ? [s characterAtIndex:0] : 0;
    // By position, as Option changes what the digit keys type.
    static const uint16_t digits[7] = {29, 18, 19, 20, 21, 23, 22};
    for (uint32_t n = 0; n < 7 && !cmd && !shift; n++) {
        if (e.keyCode != digits[n]) continue;
        if (option) return CmdFilter + n;
        if (n >= 1 && n <= 5) return CmdRate + n;
    }
    switch (e.keyCode) {
        case 123: return cmd ? CmdFirst : CmdPrev;
        case 124: return cmd ? CmdLast : CmdNext;
        case 126: return shift ? CmdLouder : CmdUp;
        case 125: return shift ? CmdQuieter : CmdDown;
        case 115: return CmdFirst;
        case 119: return CmdLast;
        case 116: return CmdUp;
        case 121: return CmdDown;
        case 53: return CmdEscape;
        case 49: return CmdSpace;
        case 36: case 76: return cmd ? 0 : CmdImmerse;
        case 51: case 117: return cmd ? CmdTrash : CmdPrev;
    }
    if (cmd) {
        if (c == 'n') return CmdNewWindow;
        if (c == 'o') return CmdOpen;
        if (c == 'c') return shift ? CmdCopyShown : CmdCopy;
        if (c == 'm' && shift) return CmdMoveShown;
        if (c == 'p') return CmdPrint;
        if (c == 'e') return shift ? CmdExport : CmdEdit;
        if (c == 'i') return CmdInfo;
        if (c == 'l') return CmdRotateLeft;
        if (c == 'r') return shift ? CmdReveal : CmdRotateRight;
        if (c == 'z') return CmdUndo;
        if (c == '=' || c == '+') return CmdZoomIn;
        if (c == '-') return CmdZoomOut;
        if (c == '0') return CmdActual;
        if (c == '9') return CmdFit;
        if (c == '/' || c == '?') return CmdHelp;
        return 0;
    }
    if (c == 'g') return CmdGrid;
    if (c == 'd') return CmdSubfolders;
    if (c == 'r') return CmdLoop;
    if (c == '[') return CmdSlower;
    if (c == ']') return CmdFaster;
    if (c == ',') return CmdStepBack;
    if (c == '.') return CmdStepForward;
    if (c == '`') return CmdRate;
    if (c == 'i') return CmdInfo;
    if (c == 'f') return CmdImmerse;
    if (c == 't') return CmdThumbs;
    if (c == 's') return CmdSlideshow;
    if (c == 'm') return CmdMute;
    if (c == 'k') return CmdPlay;
    if (c == 'j') return CmdSeekBack;
    if (c == 'l') return CmdSeekForward;
    if (c == '=' || c == '+') return CmdZoomIn;
    if (c == '-') return CmdZoomOut;
    if (c == '0') return CmdFit;
    if (c == '?' || c == '/') return CmdHelp;
    return 0;
}

// Commands that go on while their key is held. The others act once: a held
// Cmd+Delete must not empty the folder, nor F flicker in and out of full screen.
static BOOL vp_repeats(uint32_t c) {
    switch (c) {
        case CmdPrev: case CmdNext: case CmdUp: case CmdDown: case CmdZoomIn: case CmdZoomOut: case CmdSeekBack: case CmdSeekForward:
        case CmdStepBack: case CmdStepForward: case CmdQuieter: case CmdLouder:
            return YES;
    }
    return NO;
}

static BOOL vp_window_key(NSEvent *e) {
    NSEventModifierFlags m = e.modifierFlags;
    if (!(m & NSEventModifierFlagCommand)) return NO;
    NSString *s = e.charactersIgnoringModifiers.lowercaseString;
    unichar c = s.length ? [s characterAtIndex:0] : 0;
    void (^action)(void) = nil;
    if (c == 'w') action = ^{ [g_window performClose:nil]; };
    else if (c == 'm') action = ^{ [g_window miniaturize:nil]; };
    else if (c == 'h' && (m & NSEventModifierFlagOption)) action = ^{ [NSApp hideOtherApplications:nil]; };
    else if (c == 'h') action = ^{ [NSApp hide:nil]; };
    else if (c == 'f' && (m & NSEventModifierFlagControl)) action = ^{ [g_window toggleFullScreen:nil]; };
    if (!action) return NO;
    if (!e.isARepeat) dispatch_async(dispatch_get_main_queue(), action);
    return YES;
}

static unsigned vp_edges_at(NSPoint p) {
    if (g_window.styleMask & NSWindowStyleMaskFullScreen) return 0;
    NSSize s = g_window.frame.size;
    const CGFloat grip = 6;
    return (p.x < grip ? 1 : 0) | (p.x > s.width - grip ? 2 : 0) |
           (p.y > s.height - 4 ? 4 : 0) | (p.y < grip ? 8 : 0);
}

// AppKit's own live resize runs a loop in which the toolkit cannot redraw, so
// the app resizes the window itself and draws every step.
static void vp_resize_to(NSEvent *e) {
    CGPoint at = CGEventGetLocation(e.CGEvent);
    CGFloat dx = at.x - g_grab.x, dy = at.y - g_grab.y;
    NSSize min = g_window.minSize;
    NSRect f = g_start;
    if (g_edges & 1) f.size.width = MAX(min.width, g_start.size.width - dx);
    if (g_edges & 2) f.size.width = MAX(min.width, g_start.size.width + dx);
    if (g_edges & 1) f.origin.x = NSMaxX(g_start) - f.size.width;
    if (g_edges & 4) f.size.height = MAX(min.height, g_start.size.height - dy);
    if (g_edges & 8) {
        f.size.height = MAX(min.height, g_start.size.height + dy);
        f.origin.y = NSMaxY(g_start) - f.size.height;
    }
    [g_window setFrame:f display:YES];
    vp_push(EvResize, 0, 0, nil);
}

// Moves the window there step by step, so the picture is refitted on each one
// (AppKit's own animation would only stretch the last frame).
static void vp_animate_frame(NSRect to) {
    NSRect from = g_window.frame;
    CFTimeInterval began = CACurrentMediaTime();
    [g_animation invalidate];
    g_animation = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
        double t = MIN(1.0, (CACurrentMediaTime() - began) / 0.28), k = 1 - pow(1 - t, 3);
        NSRect f = NSMakeRect(from.origin.x + (to.origin.x - from.origin.x) * k,
                              from.origin.y + (to.origin.y - from.origin.y) * k,
                              from.size.width + (to.size.width - from.size.width) * k,
                              from.size.height + (to.size.height - from.size.height) * k);
        [g_window setFrame:f display:YES];
        if (t >= 1) {
            [timer invalidate];
            g_animation = nil;
        }
        vp_push(EvResize, 0, 0, nil);
    }];
    [NSRunLoop.mainRunLoop addTimer:g_animation forMode:NSRunLoopCommonModes];
}

// Fills the screen with the window, or puts it back; not the full screen space.
static void vp_fill_screen(void) {
    if (g_window.styleMask & NSWindowStyleMaskFullScreen) return;
    NSRect screen = (g_window.screen ?: NSScreen.mainScreen).visibleFrame;
    if (NSEqualRects(g_window.frame, screen)) {
        // A window restored already filled has no earlier size to go back to.
        vp_animate_frame(NSIsEmptyRect(g_unzoomed)
            ? NSInsetRect(screen, screen.size.width * 0.19, screen.size.height * 0.14) : g_unzoomed);
    } else {
        g_unzoomed = g_window.frame;
        vp_animate_frame(screen);
    }
}

// Twice on the toolbar fills the screen; twice on the picture shows only the picture.
static NSEvent *vp_double_click(NSEvent *e) {
    NSSize s = g_window.contentView.bounds.size;
    NSPoint p = e.locationInWindow;
    BOOL bar = g_top > 0 && p.y >= s.height - g_top;
    if (bar) {
        // A button keeps its own double click.
        for (NSView *v = [g_window.contentView.superview hitTest:p]; v; v = v.superview) {
            if ([v isKindOfClass:NSButton.class] || [NSStringFromClass(v.class) containsString:@"ItemViewer"]) return e;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ vp_fill_screen(); });
        // Consumed so AppKit does not also apply its own title bar action.
        return nil;
    }
    if (p.y > g_bottom && p.x > 40 && p.x < s.width - 40 - g_right) vp_push(CmdImmerse, 0, 0, nil);
    return e;
}

// The bars of the picture-only view appear while the pointer moves, and the
// thumbnails, when they auto-hide, while it is near the bottom.
static void vp_pointer(BOOL active, BOOL low) {
    if (active == g_active && low == g_low) return;
    g_active = active;
    g_low = low;
    vp_push(EvChrome, active, low, nil);
}

static void vp_pointer_idle(void) {
    if (!g_active || CACurrentMediaTime() - g_moved < 2.5) return;
    NSPoint p = g_window.mouseLocationOutsideOfEventStream;
    NSSize s = g_window.contentView.bounds.size;
    // Resting on a bar keeps it.
    if (NSPointInRect(p, NSMakeRect(0, 0, s.width, s.height)) && (p.y < 140 || p.y > s.height - 56)) return;
    vp_pointer(NO, NO);
    if (g_immersive) [NSCursor setHiddenUntilMouseMoves:YES];
}

// Each window is its own instance of the app, with its own player and zoom.
// The two take one half of the screen each, ready to compare.
static int32_t vp_new_window(NSString *path) {
    NSURL *bundle = NSBundle.mainBundle.bundleURL;
    if (![bundle.pathExtension isEqualToString:@"app"]) return -1;
    NSRect screen = (g_window.screen ?: NSScreen.mainScreen).visibleFrame;
    NSRect left = screen, right = screen;
    left.size.width = right.size.width = floor(screen.size.width / 2);
    right.origin.x += left.size.width;
    // This window keeps the side it is already on.
    BOOL on_right = NSMidX(g_window.frame) > NSMidX(screen) + 1;
    if (!(g_window.styleMask & NSWindowStyleMaskFullScreen)) vp_animate_frame(on_right ? right : left);
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.createsNewApplicationInstance = YES;
    NSMutableDictionary *env = [NSMutableDictionary dictionary];
    env[@"VP_FRAME"] = NSStringFromRect(on_right ? left : right);
    if (path.length) env[@"VP_OPEN"] = path;
    config.environment = env;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:bundle configuration:config completionHandler:nil];
    return 0;
}

// Closing the last window hides the app, as Preview keeps running, so the next
// file opens at once. Any other window quits its instance.
static BOOL vp_window_should_close(id self, SEL cmd, NSWindow *window) {
    vp_push(CmdHidden, 0, 0, nil);
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
    if (bundle && [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle].count > 1) {
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    } else {
        [NSApp hide:nil];
    }
    return NO;
}

// True over the picture area: below the toolbar and above the filmstrip.
static BOOL vp_over_stage(NSEvent *e) {
    CGFloat h = g_window.contentView.bounds.size.height;
    return e.locationInWindow.y > g_bottom && e.locationInWindow.y < h - g_top;
}

// Scrolling over the thumbnails moves only them. A swipe belongs to where it
// began, also while it glides on after the fingers have left.
static BOOL vp_scroll_strip(NSEvent *e) {
    static BOOL held;
    const CGFloat height = 92; // STRIP_H in view.blood
    BOOL over = g_bottom >= height && e.locationInWindow.y < height;
    BOOL precise = e.hasPreciseScrollingDeltas;
    if (e.phase & (NSEventPhaseMayBegin | NSEventPhaseBegan)) held = over;
    BOOL swipe = e.phase != NSEventPhaseNone || e.momentumPhase != NSEventPhaseNone;
    if (!(swipe ? held : over)) return NO;
    // Up and down count too, for a plain wheel.
    CGFloat dx = e.scrollingDeltaX, dy = e.scrollingDeltaY;
    CGFloat by = fabs(dx) >= fabs(dy) ? dx : dy;
    if (by != 0) vp_push(EvStrip, (float)(precise ? by : by * 60), 0, nil);
    return YES;
}

// Zooming keeps what is under the pointer in place.
static void vp_aim(NSEvent *e) {
    vp_push(EvAim, (float)e.locationInWindow.x, (float)(g_window.contentView.bounds.size.height - e.locationInWindow.y), nil);
}

static void vp_scroll(NSEvent *e) {
    static CGFloat travelled, turned;
    static BOOL fired;
    BOOL precise = e.hasPreciseScrollingDeltas;
    CGFloat dx = e.scrollingDeltaX, dy = e.scrollingDeltaY;
    if (g_flags & FlagGrid) {
        if (dy != 0) vp_push(EvScroll, 0, (float)(precise ? dy : dy * 40), nil);
        return;
    }
    if (e.modifierFlags & NSEventModifierFlagCommand) {
        vp_aim(e);
        vp_push(EvWheelZoom, 0, (float)(precise ? dy / 200.0 : dy / 10.0), nil);
    } else if (g_zoomed) {
        CGFloat unit = precise ? 1.0 : 16.0;
        vp_push(EvPan, (float)(dx * unit), (float)(dy * unit), nil);
    } else if (!precise) {
        // A wheel notch steps one item, or one page of a PDF.
        if (dy != 0 || dx != 0) vp_push((dy + dx) > 0 ? CmdUp : CmdDown, 0, 0, nil);
    } else {
        // One horizontal two-finger swipe steps one item; momentum is ignored.
        // Up and down turn the pages of a PDF, more of them the further it goes.
        if (e.phase == NSEventPhaseBegan) {
            travelled = turned = 0;
            fired = NO;
        }
        if (e.momentumPhase != NSEventPhaseNone || fired) return;
        if (fabs(dx) < fabs(dy)) {
            if (!(g_flags & FlagPages)) return;
            turned += dy;
            if (fabs(turned) > 60) {
                vp_push(turned > 0 ? CmdUp : CmdDown, 0, 0, nil);
                turned = 0;
            }
            return;
        }
        travelled += dx;
        if (fabs(travelled) > 50) {
            fired = YES;
            vp_push(travelled > 0 ? CmdPrev : CmdNext, 0, 0, nil);
        }
    }
}

static NSEvent *vp_monitor(NSEvent *e) {
    // Panels such as the folder picker keep their own input.
    if (e.window != g_window || g_window.attachedSheet || NSApp.modalWindow) return e;
    switch (e.type) {
        case NSEventTypeKeyDown: {
            uint32_t cmd = vp_key_command(e);
            // Window shortcuts: the toolkit's key path does not reach the menu bar.
            if (!cmd) return vp_window_key(e) ? nil : e;
            if (!e.isARepeat || vp_repeats(cmd)) vp_push(cmd, 0, 0, nil);
            return nil;
        }
        case NSEventTypeScrollWheel:
            if (vp_scroll_strip(e)) return nil;
            // The info panel scrolls by itself.
            if (g_right > 0 && e.locationInWindow.x > g_window.contentView.bounds.size.width - g_right) return e;
            vp_scroll(e);
            return nil;
        case NSEventTypeMouseMoved:
            g_moved = CACurrentMediaTime();
            vp_pointer(YES, e.locationInWindow.y < 140);
            return e;
        case NSEventTypeMagnify:
            vp_aim(e);
            vp_push(EvPinch, (float)e.magnification, 0, nil);
            return nil;
        case NSEventTypeSmartMagnify:
            vp_aim(e);
            vp_push(EvSmartZoom, 0, 0, nil);
            return nil;
        case NSEventTypeSwipe:
            if (e.deltaX != 0) vp_push(e.deltaX > 0 ? CmdPrev : CmdNext, 0, 0, nil);
            return nil;
        case NSEventTypeLeftMouseDown:
            g_edges = vp_edges_at(e.locationInWindow);
            if (g_edges) {
                g_grab = CGEventGetLocation(e.CGEvent);
                g_start = g_window.frame;
                return nil;
            }
            // The first click opened the picture from the grid; the second does nothing.
            if (e.clickCount == 1) g_from_grid = (g_flags & FlagGrid) != 0;
            if (e.clickCount > 1 && g_from_grid && e.locationInWindow.y < g_window.contentView.bounds.size.height - g_top) return nil;
            return e.clickCount == 2 ? vp_double_click(e) : e;
        case NSEventTypeLeftMouseUp:
            if (!g_edges) return e;
            g_edges = 0;
            vp_push(EvResize, 0, 0, nil);
            return nil;
        case NSEventTypeLeftMouseDragged:
            if (g_edges) {
                vp_resize_to(e);
                return nil;
            }
            if (g_zoomed && vp_over_stage(e)) vp_push(EvPan, (float)e.deltaX, (float)e.deltaY, nil);
            return e;
        case NSEventTypeRightMouseDown: {
            // In the grid the menu is for the picture under the pointer.
            vp_push(EvPoint, (float)e.locationInWindow.x,
                    (float)(g_window.contentView.bounds.size.height - e.locationInWindow.y), nil);
            NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
            vp_fill_file_menu(menu);
            [menu addItem:NSMenuItem.separatorItem];
            vp_fill_view_menu(menu);
            [NSMenu popUpContextMenu:menu withEvent:e forView:g_window.contentView];
            return nil;
        }
        default:
            return e;
    }
}

// The toolkit reads events itself and does not send keys or scrolling through
// -sendEvent:, so a local event monitor never sees them. Filter at the source.
typedef NSEvent *(*VpNextEvent)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL);
static VpNextEvent g_next_event;

static NSEvent *vp_next_event(id app, SEL cmd, NSEventMask mask, NSDate *until, NSRunLoopMode mode,
                              BOOL dequeue) {
    for (;;) {
        NSEvent *e = g_next_event(app, cmd, mask, until, mode, dequeue);
        // A consumed event posts a wake-up, so this loop always has something next.
        if (!e || !dequeue || vp_monitor(e)) return e;
    }
}

// The toolkit marks what it draws as sRGB. Pictures come in Display P3, which
// differs in its primaries only, so the mark is all that has to change.
static void vp_tag_layers(CALayer *layer) {
    if ([layer isKindOfClass:CAMetalLayer.class]) ((CAMetalLayer *)layer).colorspace = vp_screen_space();
    for (CALayer *inner in layer.sublayers) vp_tag_layers(inner);
}

void vp_app_start(uint64_t host) {
    static BOOL started;
    if (started) return;
    started = YES;
    g_host = host;
    g_target = [VpMenuTarget new];
    for (NSWindow *w in NSApp.windows) {
        // Not `isVisible`: after a start at login the window is still hidden.
        if ((w.styleMask & NSWindowStyleMaskTitled) && w.delegate && w.contentView) {
            g_window = w;
            vp_tag_layers(w.contentView.superview.layer ?: w.contentView.layer);
            break;
        }
    }
    // Come back at the size and place the window was left.
    // A window made by "New Window" takes the place it was given instead.
    NSString *frame = NSProcessInfo.processInfo.environment[@"VP_FRAME"];
    if (frame) {
        [g_window setFrame:NSRectFromString(frame) display:YES];
    } else {
        [g_window setFrameAutosaveName:@"viewer"];
    }
    Class delegate = [g_window.delegate class];
    class_replaceMethod(delegate, @selector(windowShouldClose:), (IMP)vp_window_should_close, "c@:@");
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidEnterFullScreenNotification object:g_window
        queue:nil usingBlock:^(NSNotification *n) { vp_push(EvFullscreen, 1, 0, nil); }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidExitFullScreenNotification object:g_window
        queue:nil usingBlock:^(NSNotification *n) { vp_push(EvFullscreen, 0, 0, nil); }];
    g_window.acceptsMouseMovedEvents = YES;
    g_toolbar_owner = [VpToolbar new];
    g_toolbar = [[NSToolbar alloc] initWithIdentifier:@"viewer.tools"];
    g_toolbar.delegate = g_toolbar_owner;
    g_toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    g_window.toolbar = g_toolbar;
    g_window.toolbarStyle = NSWindowToolbarStyleUnified;
    g_window.titleVisibility = NSWindowTitleVisible;
    g_window.titlebarAppearsTransparent = YES;
    vp_sync_toolbar();
    const VpGlass glass = {.glass = 1, .tint = 0.55f, .rgb = 0x101012};
    blood_ui_set_glass(host, &glass, 1);
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) { vp_pointer_idle(); }];
    VpDropView *drop = [[VpDropView alloc] initWithFrame:g_window.contentView.bounds];
    drop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [drop registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    [g_window.contentView addSubview:drop];
    vp_build_menus();
    if (vp_started_in_background()) [NSApp hide:nil];
    Method next = class_getInstanceMethod([NSApp class], @selector(nextEventMatchingMask:untilDate:inMode:dequeue:));
    g_next_event = (VpNextEvent)method_setImplementation(next, (IMP)vp_next_event);
}

static void vp_copy_path(NSString *path, uint8_t *out, size_t cap, uint64_t *len) {
    NSData *d = [path dataUsingEncoding:NSUTF8StringEncoding];
    *len = d.length <= cap ? d.length : 0;
    if (*len) memcpy(out, d.bytes, *len);
}

int32_t vp_app_event(uint32_t *kind, float *x, float *y, uint8_t *path, size_t path_cap,
                     uint64_t *path_len) {
    VpEvent *e = g_events.firstObject;
    if (!e) return 0;
    [g_events removeObjectAtIndex:0];
    *kind = e.kind;
    *x = e.x;
    *y = e.y;
    vp_copy_path(e.path ?: @"", path, path_cap, path_len);
    return 1;
}

uint32_t vp_resizing(void) { return g_edges != 0 || g_animation != nil; }

uint32_t vp_reduce_motion(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

uint32_t vp_window_width(void) { return (uint32_t)g_window.contentView.bounds.size.width; }

uint32_t vp_window_height(void) { return (uint32_t)g_window.contentView.bounds.size.height; }

float vp_window_scale(void) { return g_window ? (float)g_window.backingScaleFactor : 2; }

void vp_fullscreen(uint32_t on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL full = (g_window.styleMask & NSWindowStyleMaskFullScreen) != 0;
        if (full != (on != 0)) [g_window toggleFullScreen:nil];
    });
}

void vp_app_state(uint32_t zoomed, const uint8_t *title, size_t title_len, const uint8_t *subtitle,
                  size_t subtitle_len, uint32_t top, uint32_t bottom, uint32_t right, uint32_t flags) {
    g_zoomed = zoomed != 0;
    g_top = top;
    g_immersive = (flags & FlagImmersive) != 0;
    g_bottom = bottom;
    g_right = right;
    g_flags = flags;
    NSString *t = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
    NSString *sub = [[NSString alloc] initWithBytes:subtitle length:subtitle_len encoding:NSUTF8StringEncoding];
    if (t && g_window) g_window.title = t;
    if (sub && g_window) g_window.subtitle = sub;
    vp_sync_toolbar();
    vp_keep_awake();
}

static NSURL *vp_file(const uint8_t *path, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    return s ? [NSURL fileURLWithPath:s] : nil;
}

static UTType *vp_type(NSURL *url) { return [UTType typeWithFilenameExtension:url.pathExtension]; }

// Makes the picture's pixels only when something is pasted that asks for them, as
// they take a second and hundreds of megabytes for a large photo.
@interface VpPixels : NSObject <NSPasteboardItemDataProvider>
@property NSURL *url;
@end
@implementation VpPixels
- (void)pasteboard:(NSPasteboard *)board item:(NSPasteboardItem *)item provideDataForType:(NSPasteboardType)type {
    NSData *tiff = [[[NSImage alloc] initWithContentsOfURL:self.url] TIFFRepresentation];
    if (tiff) [item setData:tiff forType:type];
}
@end

// One pasteboard item: Finder pastes the file, editors and chats paste the picture.
static BOOL vp_copy(NSURL *url) {
    NSPasteboardItem *item = [NSPasteboardItem new];
    [item setString:url.absoluteString forType:NSPasteboardTypeFileURL];
    if ([vp_type(url) conformsToType:UTTypeImage]) {
        VpPixels *pixels = [VpPixels new];
        pixels.url = url;
        [item setDataProvider:pixels forTypes:@[ NSPasteboardTypeTIFF ]];
    }
    [NSPasteboard.generalPasteboard clearContents];
    return [NSPasteboard.generalPasteboard writeObjects:@[ item ]];
}

static void vp_print(NSURL *url) {
    NSPrintInfo *info = [NSPrintInfo.sharedPrintInfo copy];
    info.horizontalPagination = NSPrintingPaginationModeFit;
    info.verticalPagination = NSPrintingPaginationModeFit;
    info.horizontallyCentered = info.verticallyCentered = YES;
    NSPrintOperation *op = nil;
    if ([vp_type(url) conformsToType:UTTypePDF]) {
        op = [[[PDFDocument alloc] initWithURL:url] printOperationForPrintInfo:info
                                                               scalingMode:kPDFPrintPageScaleToFit
                                                                autoRotate:YES];
    } else {
        NSImage *image = [[NSImage alloc] initWithContentsOfURL:url];
        if (!image) return;
        info.orientation = image.size.width > image.size.height ? NSPaperOrientationLandscape
                                                                : NSPaperOrientationPortrait;
        NSImageView *view = [[NSImageView alloc] initWithFrame:info.imageablePageBounds];
        view.image = image;
        view.imageScaling = NSImageScaleProportionallyUpOrDown;
        op = [NSPrintOperation printOperationWithView:view printInfo:info];
    }
    [op runOperationModalForWindow:g_window delegate:nil didRunSelector:NULL contextInfo:NULL];
}

// Writes a copy as JPEG, PNG or HEIC, with the rotation on screen applied.
static void vp_export(NSURL *url, uint32_t turns) {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[ UTTypeJPEG, UTTypePNG, UTTypeHEIC ];
    panel.allowsOtherFileTypes = NO;
    panel.nameFieldStringValue = [url.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@" copy"];
    [panel beginSheetModalForWindow:g_window completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        CIImage *image = vp_picture(url);
        if (turns % 4) {
            const CGImagePropertyOrientation turned[4] = {kCGImagePropertyOrientationUp, kCGImagePropertyOrientationRight,
                                                          kCGImagePropertyOrientationDown, kCGImagePropertyOrientationLeft};
            image = [image imageByApplyingCGOrientation:turned[turns % 4]];
        }
        CIContext *context = [CIContext context];
        CGColorSpaceRef space = image.colorSpace ?: CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        UTType *type = vp_type(panel.URL);
        NSError *error = nil;
        BOOL done = NO;
        if (!image) {
            error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil];
        } else if ([type conformsToType:UTTypePNG]) {
            done = [context writePNGRepresentationOfImage:image toURL:panel.URL format:kCIFormatRGBA8 colorSpace:space options:@{} error:&error];
        } else if ([type conformsToType:UTTypeHEIC]) {
            done = [context writeHEIFRepresentationOfImage:image toURL:panel.URL format:kCIFormatRGBA8 colorSpace:space options:@{} error:&error];
        } else {
            done = [context writeJPEGRepresentationOfImage:image toURL:panel.URL colorSpace:space options:@{} error:&error];
        }
        if (!done) [NSApp presentError:error];
    }];
}

int32_t vp_action(uint32_t cmd, const uint8_t *path, size_t path_len, uint32_t turns) {
    // Without a file on screen the path is empty.
    if (cmd == CmdNewWindow) {
        return vp_new_window([[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding]);
    }
    NSURL *url = vp_file(path, path_len);
    if (!url) return -1;
    BOOL image = [vp_type(url) conformsToType:UTTypeImage];
    switch (cmd) {
        case CmdCopy:
            return vp_copy(url) ? 0 : -1;
        case CmdEdit: {
            NSURL *preview = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.Preview"];
            if (!preview) return -1;
            [NSWorkspace.sharedWorkspace openURLs:@[ url ] withApplicationAtURL:preview
                                    configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
            return 0;
        }
        case CmdOpenWith:
            if (!g_open_with) return -1;
            [NSWorkspace.sharedWorkspace openURLs:@[ url ] withApplicationAtURL:g_open_with
                                    configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
            return 0;
        case CmdPrint: {
            if (!image && ![vp_type(url) conformsToType:UTTypePDF]) return -1;
            // Sheets must not start from inside the event read.
            dispatch_async(dispatch_get_main_queue(), ^{ vp_print(url); });
            return 0;
        }
        case CmdExport: {
            if (!image) return -1;
            dispatch_async(dispatch_get_main_queue(), ^{ vp_export(url, turns); });
            return 0;
        }
        case CmdWallpaper:
            if (!image) return -1;
            return [NSWorkspace.sharedWorkspace setDesktopImageURL:url forScreen:g_window.screen ?: NSScreen.mainScreen
                                                           options:@{} error:NULL] ? 0 : -1;
        default:
            return -1;
    }
}

static NSString *vp_date(NSDate *date) {
    return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle
                                                 timeStyle:NSDateFormatterShortStyle] : nil;
}

static NSString *vp_fourcc(FourCharCode code) {
    char c[5] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
    NSDictionary *names = @{@"avc1" : @"H.264", @"hvc1" : @"HEVC", @"hev1" : @"HEVC", @"mp4a" : @"AAC",
                            @"apcn" : @"ProRes 422", @"apch" : @"ProRes 422 HQ", @"ap4h" : @"ProRes 4444"};
    NSString *raw = [[NSString alloc] initWithBytes:c length:4 encoding:NSMacOSRomanStringEncoding];
    return names[raw] ?: [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

typedef void (^VpLine)(NSString *, NSString *);

static void vp_image_details(NSURL *url, VpLine line) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return;
    NSDictionary *all = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    CFRelease(source);
    NSDictionary *exif = all[(__bridge id)kCGImagePropertyExifDictionary];
    NSDictionary *tiff = all[(__bridge id)kCGImagePropertyTIFFDictionary];
    NSDictionary *gps = all[(__bridge id)kCGImagePropertyGPSDictionary];
    long w = [all[(__bridge id)kCGImagePropertyPixelWidth] longValue];
    long h = [all[(__bridge id)kCGImagePropertyPixelHeight] longValue];
    if ([all[(__bridge id)kCGImagePropertyOrientation] intValue] > 4) {
        long t = w; w = h; h = t;
    }
    if (w && h) {
        line(@"DIMENSIONS", [NSString stringWithFormat:@"%ld x %ld", w, h]);
        line(@"MEGAPIXELS", [NSString stringWithFormat:@"%.1f MP", w * h / 1e6]);
        long a = w, b = h;
        while (b) { long t = a % b; a = b; b = t; }
        if (w / a <= 32 && h / a <= 32) line(@"ASPECT", [NSString stringWithFormat:@"%ld:%ld", w / a, h / a]);
    }
    NSString *model = all[(__bridge id)kCGImagePropertyColorModel];
    NSNumber *depth = all[(__bridge id)kCGImagePropertyDepth];
    if (model) line(@"COLOR", [NSString stringWithFormat:@"%@, %@ bit", model, depth ?: @8]);
    line(@"PROFILE", all[(__bridge id)kCGImagePropertyProfileName]);
    NSNumber *dpi = all[(__bridge id)kCGImagePropertyDPIWidth];
    if (dpi) line(@"DPI", [NSString stringWithFormat:@"%.0f", dpi.doubleValue]);
    line(@"TAKEN", exif[(__bridge id)kCGImagePropertyExifDateTimeOriginal]);
    NSString *make = tiff[(__bridge id)kCGImagePropertyTIFFMake], *camera = tiff[(__bridge id)kCGImagePropertyTIFFModel];
    if (camera) line(@"CAMERA", make && ![camera hasPrefix:make] ? [NSString stringWithFormat:@"%@ %@", make, camera] : camera);
    line(@"LENS", exif[(__bridge id)kCGImagePropertyExifLensModel]);
    NSNumber *time = exif[(__bridge id)kCGImagePropertyExifExposureTime];
    if (time.doubleValue > 0) {
        double t = time.doubleValue;
        line(@"SHUTTER", t < 1 ? [NSString stringWithFormat:@"1/%.0f s", 1 / t] : [NSString stringWithFormat:@"%.1f s", t]);
    }
    NSNumber *f = exif[(__bridge id)kCGImagePropertyExifFNumber];
    if (f) line(@"APERTURE", [NSString stringWithFormat:@"f/%.1f", f.doubleValue]);
    NSNumber *iso = [exif[(__bridge id)kCGImagePropertyExifISOSpeedRatings] firstObject];
    if (iso) line(@"ISO", iso.stringValue);
    NSNumber *focal = exif[(__bridge id)kCGImagePropertyExifFocalLength];
    NSNumber *wide = exif[(__bridge id)kCGImagePropertyExifFocalLenIn35mmFilm];
    if (focal) line(@"FOCAL LENGTH", wide ? [NSString stringWithFormat:@"%.1f mm (%@ mm in 35mm)", focal.doubleValue, wide]
                                          : [NSString stringWithFormat:@"%.1f mm", focal.doubleValue]);
    NSNumber *bias = exif[(__bridge id)kCGImagePropertyExifExposureBiasValue];
    if (bias) line(@"EXPOSURE BIAS", [NSString stringWithFormat:@"%+.1f EV", bias.doubleValue]);
    NSNumber *flash = exif[(__bridge id)kCGImagePropertyExifFlash];
    if (flash) line(@"FLASH", flash.intValue & 1 ? @"Fired" : @"Off");
    NSNumber *white = exif[(__bridge id)kCGImagePropertyExifWhiteBalance];
    if (white) line(@"WHITE BALANCE", white.intValue ? @"Manual" : @"Auto");
    line(@"SOFTWARE", tiff[(__bridge id)kCGImagePropertyTIFFSoftware]);
    NSNumber *lat = gps[(__bridge id)kCGImagePropertyGPSLatitude], *lon = gps[(__bridge id)kCGImagePropertyGPSLongitude];
    if (lat && lon) {
        line(@"LOCATION", [NSString stringWithFormat:@"%.5f %@, %.5f %@",
                           lat.doubleValue, gps[(__bridge id)kCGImagePropertyGPSLatitudeRef] ?: @"",
                           lon.doubleValue, gps[(__bridge id)kCGImagePropertyGPSLongitudeRef] ?: @""]);
    }
}

static void vp_movie_details(NSURL *url, VpLine line) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AVURLAsset *asset = [AVURLAsset assetWithURL:url];
    if (![asset tracksWithMediaType:AVMediaTypeVideo].count) {
        char streams[200];
        int w, h;
        double length;
        if (!vp_codecs() || !vp_codecs()->describe(url.fileSystemRepresentation, streams, sizeof streams, &w, &h, &length)) return;
        if (length > 0) line(@"DURATION", [NSString stringWithFormat:@"%d:%02d", (int)length / 60, (int)length % 60]);
        line(@"DIMENSIONS", [NSString stringWithFormat:@"%d x %d", w, h]);
        line(@"CODEC", @(streams));
        return;
    }
    double seconds = CMTimeGetSeconds(asset.duration);
    if (seconds > 0) line(@"DURATION", [NSString stringWithFormat:@"%d:%02d", (int)seconds / 60, (int)seconds % 60]);
    AVAssetTrack *video = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (video) {
        CGSize s = CGSizeApplyAffineTransform(video.naturalSize, video.preferredTransform);
        line(@"DIMENSIONS", [NSString stringWithFormat:@"%.0f x %.0f", fabs(s.width), fabs(s.height)]);
        line(@"FRAME RATE", [NSString stringWithFormat:@"%.2f fps", video.nominalFrameRate]);
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)video.formatDescriptions.firstObject;
        if (format) line(@"VIDEO CODEC", vp_fourcc(CMFormatDescriptionGetMediaSubType(format)));
        line(@"VIDEO BITRATE", [NSString stringWithFormat:@"%.1f Mbit/s", video.estimatedDataRate / 1e6]);
    }
    AVAssetTrack *audio = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    CMFormatDescriptionRef sound = (__bridge CMFormatDescriptionRef)audio.formatDescriptions.firstObject;
    if (sound) {
        const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription(sound);
        line(@"AUDIO", [NSString stringWithFormat:@"%@, %.1f kHz, %u ch", vp_fourcc(CMFormatDescriptionGetMediaSubType(sound)),
                        d ? d->mSampleRate / 1000 : 0, d ? (unsigned)d->mChannelsPerFrame : 0]);
    } else {
        line(@"AUDIO", @"None");
    }
#pragma clang diagnostic pop
}

static void vp_pdf_details(NSURL *url, VpLine line) {
    PDFDocument *doc = [[PDFDocument alloc] initWithURL:url];
    if (!doc) return;
    line(@"PAGES", [NSString stringWithFormat:@"%lu", (unsigned long)doc.pageCount]);
    CGRect box = [[doc pageAtIndex:0] boundsForBox:kPDFDisplayBoxCropBox];
    line(@"PAGE SIZE", [NSString stringWithFormat:@"%.0f x %.0f mm", box.size.width * 25.4 / 72, box.size.height * 25.4 / 72]);
    line(@"TITLE", doc.documentAttributes[PDFDocumentTitleAttribute]);
    line(@"AUTHOR", doc.documentAttributes[PDFDocumentAuthorAttribute]);
    line(@"PDF VERSION", [NSString stringWithFormat:@"%ld.%ld", (long)doc.majorVersion, (long)doc.minorVersion]);
}

void vp_details(const uint8_t *path, size_t path_len, uint8_t *out, size_t out_cap, uint64_t *out_len) {
    @autoreleasepool {
        NSURL *url = vp_file(path, path_len);
        NSMutableString *text = [NSMutableString string];
        VpLine line = ^(NSString *label, NSString *value) {
            if (![value isKindOfClass:NSString.class] || !value.length) return;
            // Tabs and newlines separate the fields.
            NSString *flat = [[value componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet]
                componentsJoinedByString:@" "];
            [text appendFormat:@"%@\t%@\n", label, flat];
        };
        if (url) {
            UTType *type = vp_type(url);
            line(@"KIND", type.localizedDescription);
            NSDictionary *file = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:NULL];
            if (file) {
                line(@"FILE SIZE", [NSByteCountFormatter stringFromByteCount:(long long)file.fileSize
                                                                 countStyle:NSByteCountFormatterCountStyleFile]);
            }
            if ([type conformsToType:UTTypeImage]) vp_image_details(url, line);
            else if ([type conformsToType:UTTypePDF]) vp_pdf_details(url, line);
            else vp_movie_details(url, line);
            line(@"CREATED", vp_date(file.fileCreationDate));
            line(@"MODIFIED", vp_date(file.fileModificationDate));
            line(@"FOLDER", url.path.stringByDeletingLastPathComponent.stringByAbbreviatingWithTildeInPath);
        }
        NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
        *out_len = d.length <= out_cap ? d.length : 0;
        if (*out_len) memcpy(out, d.bytes, *out_len);
    }
}
