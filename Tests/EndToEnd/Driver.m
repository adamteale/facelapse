// Loaded into the packaged app by EndToEndTests (DYLD_INSERT_LIBRARIES), so
// the app that ships holds no test code. It stands in for the Photos app,
// keeps the window out of the way, and works the app's own controls through
// the accessibility tree. Requests come in on stdin and answers go out on
// stdout, one line of JSON each; answers start with "driver: ".
#import <AppKit/AppKit.h>
#import <MetalKit/MetalKit.h>
#import <Photos/Photos.h>
#import <objc/runtime.h>

static NSString *photosFolder;
static NSMutableArray<NSString *> *revealed;
/// "allowed", "refused", or "empty": allowed, but Photos finds nothing.
static NSString *photosAccess = @"allowed";

static void replace(Class cls, SEL selector, id block) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) { fprintf(stderr, "driver: no %s\n", sel_getName(selector)); abort(); }
    method_setImplementation(method, imp_implementationWithBlock(block));
}

#pragma mark - Photos

@interface DriverAsset : NSObject
@property NSString *localIdentifier;
@end
@implementation DriverAsset
@end

static NSString *photoPath(NSString *identifier) {
    return [photosFolder stringByAppendingPathComponent:
            [identifier stringByAppendingPathExtension:@"jpg"]];
}

static void standInForPhotos(void) {
    replace(object_getClass(PHPhotoLibrary.class), @selector(authorizationStatusForAccessLevel:),
            ^(id self, PHAccessLevel level) {
        return [photosAccess isEqual:@"refused"] ? PHAuthorizationStatusDenied : PHAuthorizationStatusAuthorized;
    });
    replace(object_getClass(PHAsset.class), @selector(fetchAssetsWithLocalIdentifiers:options:),
            ^id(id self, NSArray<NSString *> *identifiers, id options) {
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *identifier in identifiers) {
            if (![photosAccess isEqual:@"allowed"]) break;
            if (![NSFileManager.defaultManager fileExistsAtPath:photoPath(identifier)]) continue;
            DriverAsset *asset = [DriverAsset new];
            asset.localIdentifier = identifier;
            [found addObject:asset];
        }
        return found;   // the app only asks for its firstObject
    });
    replace(PHImageManager.class,
            @selector(requestImageDataAndOrientationForAsset:options:resultHandler:),
            ^PHImageRequestID(id self, DriverAsset *asset, id options,
                              void (^handler)(NSData *, NSString *, CGImagePropertyOrientation, NSDictionary *)) {
        handler([NSData dataWithContentsOfFile:photoPath(asset.localIdentifier)],
                @"public.jpeg", kCGImagePropertyOrientationUp, @{});
        return 1;
    });
}

#pragma mark - Out of the way

/// Nobody's screen, focus or saved window position is touched.
static void stayOutOfTheWay(void) {
    replace(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(id self, BOOL flag) {});
    Method policy = class_getInstanceMethod(NSApplication.class, @selector(setActivationPolicy:));
    BOOL (*setPolicy)(id, SEL, NSApplicationActivationPolicy) = (void *)method_getImplementation(policy);
    replace(NSApplication.class, @selector(setActivationPolicy:), ^BOOL(id self, NSInteger wanted) {
        return setPolicy(self, @selector(setActivationPolicy:), NSApplicationActivationPolicyAccessory);
    });
    replace(NSWindow.class, @selector(setFrameAutosaveName:), ^BOOL(id self, NSString *name) { return YES; });
    replace(NSWindow.class, @selector(makeKeyAndOrderFront:), ^(NSWindow *self, id sender) {
        self.alphaValue = 0;
        self.ignoresMouseEvents = YES;
        [self setContentSize:NSMakeSize(1180, 760)];
        [self orderBack:nil];
    });
    revealed = [NSMutableArray array];
    replace(NSWorkspace.class, @selector(activateFileViewerSelectingURLs:), ^(id self, NSArray<NSURL *> *urls) {
        for (NSURL *url in urls) [revealed addObject:url.path];
    });
}

#pragma mark - The app's controls

static void walk(id element, int depth, void (^visit)(id)) {
    if (!element || depth > 80) return;
    visit(element);
    if (![element respondsToSelector:@selector(accessibilityChildren)]) return;
    for (id child in [element accessibilityChildren]) walk(child, depth + 1, visit);
}

static NSString *text(id element, SEL selector) {
    if (![element respondsToSelector:selector]) return @"";
    id value = ((id (*)(id, SEL))[element methodForSelector:selector])(element, selector);
    return value ? [value description] : @"";
}

/// What a screen reader would call it.
static NSString *name(id element) {
    NSString *label = text(element, @selector(accessibilityLabel));
    if (label.length) return label;
    label = text(element, @selector(accessibilityTitle));
    if (label.length) return label;
    if ([text(element, @selector(accessibilityRole)) isEqual:NSAccessibilityStaticTextRole])
        return text(element, @selector(accessibilityValue));
    return @"";
}

static NSWindow *mainWindow(void) {
    for (NSWindow *window in NSApp.windows) if ([window.title isEqual:@"Facelapse"]) return window;
    return nil;
}

static id find(NSString *wanted, NSString *role) {
    __block id found = nil;
    walk(mainWindow(), 0, ^(id element) {
        if (!found && [name(element) isEqual:wanted]
            && (!role || [text(element, @selector(accessibilityRole)) isEqual:role])) found = element;
    });
    return found;
}

static void eachView(NSView *view, void (^visit)(NSView *)) {
    visit(view);
    for (NSView *child in view.subviews) eachView(child, visit);
}

static NSMenuItem *itemNamed(NSString *title, NSMenu *menu) {
    for (NSMenuItem *item in menu.itemArray) {
        if ([item.title isEqual:title]) return item;
        NSMenuItem *deeper = item.submenu ? itemNamed(title, item.submenu) : nil;
        if (deeper) return deeper;
    }
    return nil;
}

/// Opens a menu button and picks an item. SwiftUI fills the menu only as it
/// opens, and an open menu holds the app, so the choice is made from within.
/// Closing it too early does nothing, so that's repeated until it's gone.
static NSString *choose(NSString *item, NSString *button) {
    id element = find(button, nil);
    if (![element isKindOfClass:NSPopUpButtonCell.class]) return [@"no menu button: " stringByAppendingString:button];
    __block NSMenuItem *chosen = nil;
    __block NSMenu *menu = nil;
    __block int looks = 0;
    id watcher = [NSNotificationCenter.defaultCenter
        addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { menu = menu ?: note.object; }];
    NSTimer *chooser = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
        if (!menu) return;
        chosen = chosen ?: itemNamed(item, menu);
        if (chosen || ++looks > 40) [menu cancelTrackingWithoutAnimation];
    }];
    [NSRunLoop.mainRunLoop addTimer:chooser forMode:NSEventTrackingRunLoopMode];
    [(NSPopUpButton *)[element controlView] performClick:nil];
    [chooser invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:watcher];
    if (!chosen) return [NSString stringWithFormat:@"%@ has no %@", button, item];
    if (!chosen.enabled) return [@"greyed out: " stringByAppendingString:item];
    [chosen.menu performActionForItemAtIndex:[chosen.menu indexOfItem:chosen]];
    return nil;
}

/// The picture the player shows now, drawn by the app's own renderer.
static NSString *savePlayerPicture(NSString *path) {
    __block MTKView *player = nil;
    eachView(mainWindow().contentView, ^(NSView *view) {
        if (!player && [view isKindOfClass:MTKView.class]) player = (MTKView *)view;
    });
    if (!player) return @"no player on screen";
    BOOL paused = player.paused;
    player.paused = YES;
    player.framebufferOnly = NO;
    [player draw];   // a fresh frame whose pixels may be read
    id<MTLTexture> texture = player.currentDrawable.texture;
    if (!texture) return @"no picture to draw into";
    [player.delegate drawInMTKView:player];
    [NSThread sleepForTimeInterval:0.3];   // the renderer doesn't say when it's done
    size_t width = texture.width, height = texture.height;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    [texture getBytes:pixels.mutableBytes bytesPerRow:width * 4
           fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
    player.paused = paused;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        pixels.mutableBytes, width, height, 8, width * 4, space,
        (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    BOOL saved = [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                  writeToFile:path atomically:YES];
    CGImageRelease(image); CGContextRelease(context); CGColorSpaceRelease(space);
    return saved ? nil : @"could not save the picture";
}

/// SwiftUI only describes its controls once something like VoiceOver asks.
static void askForControls(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp accessibilitySetValue:@YES forAttribute:@"AXEnhancedUserInterface"];
    [NSApp accessibilitySetValue:@YES forAttribute:@"AXManualAccessibility"];
#pragma clang diagnostic pop
}

static NSDictionary *answer(NSDictionary *request) {
    askForControls();
    NSString *action = request[@"do"], *wanted = request[@"name"], *problem = nil;
    if ([action isEqual:@"list"]) {
        NSMutableArray *items = [NSMutableArray array];
        walk(mainWindow(), 0, ^(id element) {
            NSString *label = name(element);
            if (!label.length) return;
            [items addObject:@{@"role": text(element, @selector(accessibilityRole)), @"name": label,
                               @"value": text(element, @selector(accessibilityValue))}];
        });
        return @{@"items": items, @"revealed": revealed};
    } else if ([action isEqual:@"press"]) {
        id element = find(wanted, request[@"role"]);
        if (!element) problem = [@"not on screen: " stringByAppendingString:wanted];
        else if (![element accessibilityPerformPress]) problem = [@"can't be pressed: " stringByAppendingString:wanted];
    } else if ([action isEqual:@"menu"]) {
        problem = choose(request[@"item"], wanted);
    } else if ([action isEqual:@"access"]) {
        photosAccess = wanted;
    } else if ([action isEqual:@"picture"]) {
        problem = savePlayerPicture(request[@"path"]);
    } else if ([action isEqual:@"quit"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    } else problem = @"unknown request";
    return problem ? @{@"problem": problem} : @{};
}

__attribute__((constructor)) static void start(void) {
    const char *folder = getenv("FACELAPSE_E2E_PHOTOS");
    if (!folder) return;
    photosFolder = @(folder);
    unsetenv("DYLD_INSERT_LIBRARIES");
    standInForPhotos();
    stayOutOfTheWay();
    [NSThread detachNewThreadWithBlock:^{
        char *line = NULL;
        size_t size = 0;
        while (getline(&line, &size, stdin) > 0) @autoreleasepool {
            NSDictionary *request = [NSJSONSerialization JSONObjectWithData:
                [NSData dataWithBytes:line length:strlen(line)] options:0 error:nil];
            __block NSDictionary *reply;
            dispatch_sync(dispatch_get_main_queue(), ^{ reply = answer(request); });
            NSData *json = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
            printf("driver: %.*s\n", (int)json.length, (const char *)json.bytes);
            fflush(stdout);
        }
        exit(0);   // the test is gone
    }];
}
