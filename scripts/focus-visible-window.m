#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <fcntl.h>
#import <sys/file.h>
#import <unistd.h>

extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowId);

static NSArray<NSDictionary *> *onScreenWindows(void) {
    CGWindowListOption options = kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;
    return CFBridgingRelease(CGWindowListCopyWindowInfo(options, kCGNullWindowID));
}

static CGRect visibleWindowBounds(NSDictionary *windowInfo) {
    NSNumber *alpha = windowInfo[(NSString *)kCGWindowAlpha];
    NSDictionary *bounds = windowInfo[(NSString *)kCGWindowBounds];
    CGRect frame;
    if ((alpha != nil && alpha.doubleValue <= 0) || bounds == nil ||
        !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &frame)) {
        return CGRectNull;
    }
    return frame;
}

static BOOL intersectsAnyWindow(CGRect bounds, NSArray<NSValue *> *windowBounds) {
    for (NSValue *candidate in windowBounds) {
        if (CGRectIntersectsRect(bounds, candidate.rectValue)) {
            return YES;
        }
    }
    return NO;
}

static id accessibilityAttribute(AXUIElementRef element, CFStringRef attribute) {
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue(element, attribute, &value);
    return CFBridgingRelease(value);
}

static AXUIElementRef copyAccessibilityWindow(CGWindowID windowId, pid_t ownerPid,
                                               float timeout) CF_RETURNS_RETAINED {
    AXUIElementRef application = AXUIElementCreateApplication(ownerPid);
    if (timeout > 0) {
        AXUIElementSetMessagingTimeout(application, timeout);
    }
    NSArray *windows = accessibilityAttribute(application, kAXWindowsAttribute);
    CFRelease(application);

    for (id item in windows) {
        AXUIElementRef window = (__bridge AXUIElementRef)item;
        CGWindowID candidateId = kCGNullWindowID;
        if (_AXUIElementGetWindow(window, &candidateId) == kAXErrorSuccess && candidateId == windowId) {
            if (timeout > 0) {
                AXUIElementSetMessagingTimeout(window, timeout);
            }
            return (AXUIElementRef)CFRetain(window);
        }
    }
    return NULL;
}

static BOOL isConfirmationDialog(AXUIElementRef window) {
    id subrole = accessibilityAttribute(window, kAXSubroleAttribute);
    return [subrole isEqual:(__bridge NSString *)kAXSystemDialogSubrole] ||
           [subrole isEqual:(__bridge NSString *)kAXDialogSubrole] ||
           [accessibilityAttribute(window, kAXModalAttribute) isEqual:@YES];
}

static NSString *const VSCodeBundleId = @"com.microsoft.VSCode";

static BOOL canShowPasswordPrompt(NSString *bundleId) {
    return [bundleId isEqualToString:@"com.1password.1password"] ||
           [bundleId isEqualToString:@"com.apple.LocalAuthentication.UIAgent"];
}

static NSNumber *windowOwnerPid(CGWindowID windowId) {
    NSArray<NSDictionary *> *info = CFBridgingRelease(
        CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, windowId)
    );
    return info.firstObject[(NSString *)kCGWindowOwnerPID];
}

@interface FocusVisibleWindowController : NSObject

@property(nonatomic, copy) NSString *aerospacePath;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *managedWindowIds;
@property(nonatomic, strong, nullable) NSNumber *focusedWindowId;
@property(nonatomic, strong, nullable) id eventMonitor;
@property(nonatomic, strong, nullable) id modifierMonitor;
@property(nonatomic, strong, nullable) NSTimer *focusTimer;
@property(nonatomic, strong, nullable) NSTimer *dialogTimer;
@property(nonatomic, copy) NSSet<NSNumber *> *checkedWindowIds;
@property(nonatomic, copy) NSSet<NSNumber *> *deferredWindowIds;
@property(nonatomic, copy) NSSet<NSNumber *> *visibleDialogIds;
@property(nonatomic, strong, nullable) NSNumber *previousFocusedWindowId;
@property(nonatomic, strong, nullable) NSNumber *passwordOriginId;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *passwordPromptIds;
@property(nonatomic, strong, nullable) NSTimer *passwordReturnTimer;
@property(nonatomic) CGPoint pendingLocation;
@property(nonatomic, strong, nullable) NSTask *subscriptionTask;
@property(nonatomic, strong) NSMutableString *subscriptionBuffer;
@property(nonatomic, strong, nullable) NSTimer *reconnectTimer;

- (instancetype)initWithAeroSpacePath:(NSString *)aerospacePath;
- (void)start;
- (nullable NSNumber *)visibleWindowIdUnderPointer;
- (nullable NSNumber *)frontmostManagedWindowIdOnScreenNamed:(NSString *)screenName;
- (BOOL)raiseWindowWithId:(CGWindowID)windowId;

@end

static int singletonLockFileDescriptor = -1;

static BOOL acquireSingletonLock(NSString *lockFilePath, BOOL waitForExit) {
    singletonLockFileDescriptor = open(lockFilePath.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
    if (singletonLockFileDescriptor < 0) {
        return NO;
    }
    for (int attempt = 0; ; attempt++) {
        if (flock(singletonLockFileDescriptor, LOCK_EX | LOCK_NB) == 0) {
            return YES;
        }
        if (waitForExit && errno == EWOULDBLOCK && attempt < 100) {
            usleep(50000);
            continue;
        }
        close(singletonLockFileDescriptor);
        singletonLockFileDescriptor = -1;
        return NO;
    }
}

@implementation FocusVisibleWindowController

- (instancetype)initWithAeroSpacePath:(NSString *)aerospacePath {
    self = [super init];
    if (self) {
        _aerospacePath = [aerospacePath copy];
        _managedWindowIds = [NSMutableSet set];
        _checkedWindowIds = [NSSet set];
        _deferredWindowIds = [NSSet set];
        _visibleDialogIds = [NSSet set];
        _passwordPromptIds = [NSMutableSet set];
        _subscriptionBuffer = [NSMutableString string];
    }
    return self;
}

- (void)start {
    [self refreshWindowState];
    [self startSubscription];

    __weak typeof(self) weakSelf = self;
    NSEventMask mouseEvents = NSEventMaskMouseMoved | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown;
    self.eventMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mouseEvents
                                                               handler:^(NSEvent *event) {
        if (event.type == NSEventTypeMouseMoved) {
            [weakSelf handleMouseMoved:event];
        } else if (weakSelf.passwordOriginId != nil) {
            CGPoint location = [weakSelf flippedMouseLocation:event.locationInWindow];
            [weakSelf handleMouseDownAt:location];
        }
    }];

    if (self.eventMonitor == nil) {
        fprintf(stderr, "Unable to install the global mouse monitor\n");
        exit(1);
    }

    // The user may release Command before the focus notification arrives.
    if (AXIsProcessTrusted()) {
        self.modifierMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
                                                                     handler:^(NSEvent *event) {
            [weakSelf handleModifierFlags:event.modifierFlags];
        }];
    }

    self.dialogTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                        repeats:YES
                                                          block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf updateVisibleDialogs];
    }];
}

- (nullable NSNumber *)visibleWindowIdUnderPointer {
    [self refreshWindowState];
    return [self topVisibleManagedWindowIdAt:[self currentMouseLocation]];
}

- (nullable NSNumber *)frontmostManagedWindowIdOnScreenNamed:(NSString *)screenName {
    [self refreshWindowState];

    NSScreen *targetScreen = nil;
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.localizedName isEqualToString:screenName]) {
            targetScreen = screen;
            break;
        }
    }
    if (targetScreen == nil) {
        return nil;
    }

    NSRect frame = targetScreen.frame;
    CGFloat mainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).size.height;
    CGRect screenBounds = CGRectMake(
        frame.origin.x,
        mainDisplayHeight - NSMaxY(frame),
        frame.size.width,
        frame.size.height
    );

    for (NSDictionary *windowInfo in onScreenWindows()) {
        NSNumber *windowId = windowInfo[(NSString *)kCGWindowNumber];
        if (windowId == nil || ![self.managedWindowIds containsObject:windowId]) {
            continue;
        }

        CGRect bounds = visibleWindowBounds(windowInfo);
        if (CGRectIsEmpty(bounds)) {
            continue;
        }

        CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        if (CGRectContainsPoint(screenBounds, center)) {
            return windowId;
        }
    }

    return nil;
}

- (BOOL)raiseWindowWithId:(CGWindowID)windowId {
    NSNumber *ownerPid = windowOwnerPid(windowId);
    if (ownerPid == nil) {
        return NO;
    }

    AXUIElementRef window = copyAccessibilityWindow(windowId, ownerPid.intValue, 0);
    if (window == NULL) {
        return NO;
    }
    BOOL raised = AXUIElementPerformAction(window, kAXRaiseAction) == kAXErrorSuccess;
    CFRelease(window);
    return raised;
}

- (NSString *)bundleIdForWindow:(NSNumber *)windowId {
    if (windowId == nil) {
        return nil;
    }
    NSNumber *pid = windowOwnerPid(windowId.unsignedIntValue);
    return pid ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue].bundleIdentifier : nil;
}

- (void)recordFocusedWindow:(NSNumber *)windowId {
    if (![self.focusedWindowId isEqualToNumber:windowId]) {
        self.previousFocusedWindowId = self.focusedWindowId;
        self.focusedWindowId = windowId;
    }
}

- (void)cancelPasswordReturn {
    self.previousFocusedWindowId = nil;
    [self.passwordReturnTimer invalidate];
    self.passwordReturnTimer = nil;
    self.passwordOriginId = nil;
    [self.passwordPromptIds removeAllObjects];
}

- (void)handleMouseDownAt:(CGPoint)location {
    for (NSDictionary *info in onScreenWindows()) {
        if (CGRectContainsPoint(visibleWindowBounds(info), location)) {
            NSNumber *clicked = info[(NSString *)kCGWindowNumber];
            if (![self.passwordPromptIds containsObject:clicked] &&
                !canShowPasswordPrompt([self bundleIdForWindow:clicked])) {
                [self cancelPasswordReturn];
            }
            return;
        }
    }
}

- (void)notePasswordPrompt:(NSNumber *)windowId bundleId:(NSString *)bundleId knownPrompt:(BOOL)knownPrompt {
    if (!canShowPasswordPrompt(bundleId) || [self.passwordPromptIds containsObject:windowId]) {
        return;
    }
    // Focus may arrive before the app exposes its title or floating layout.
    NSNumber *prior = [windowId isEqualToNumber:self.focusedWindowId] ? self.previousFocusedWindowId : self.focusedWindowId;
    NSNumber *originId = self.passwordOriginId ?: prior;
    if (![[self bundleIdForWindow:originId] isEqualToString:VSCodeBundleId]) {
        return;
    }
    if (!knownPrompt) {
        // Match the local floating rules even when the helper lacks Accessibility permission.
        int status = 1;
        NSString *windows = [self runAeroSpace:@[@"list-windows", @"--workspace", @"focused",
                                                @"--app-bundle-id", bundleId, @"--format",
                                                @"%{window-id}|%{window-layout}|%{window-title}"] status:&status];
        NSString *prompt = [windowId.stringValue stringByAppendingString:@"|floating|1Password"];
        if (status != 0 || ![[windows componentsSeparatedByString:@"\n"] containsObject:prompt]) {
            return;
        }
    }
    [self.passwordReturnTimer invalidate];
    self.passwordReturnTimer = nil;
    self.passwordOriginId = originId;
    [self.passwordPromptIds addObject:windowId];
    [self.focusTimer invalidate];
}

- (NSString *)frontmostBundleId {
    return NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
}

- (BOOL)commandKeyDown {
    return (NSEvent.modifierFlags & NSEventModifierFlagCommand) != 0;
}

- (void)handleModifierFlags:(NSEventModifierFlags)flags {
    if (self.passwordOriginId != nil && (flags & NSEventModifierFlagCommand)) {
        [self cancelPasswordReturn];
    }
}

- (void)returnToPasswordOrigin {
    NSNumber *originId = self.passwordOriginId;
    [self.focusTimer invalidate];
    [self cancelPasswordReturn];
    if (originId == nil || [self commandKeyDown] || ![[self frontmostBundleId] isEqualToString:VSCodeBundleId]) {
        return;
    }

    int status = 1;
    NSString *windows = [self runAeroSpace:@[@"list-windows", @"--workspace", @"focused",
                                            @"--app-bundle-id", VSCodeBundleId, @"--format", @"%{window-id}"]
                                     status:&status];
    NSArray *ids = [windows componentsSeparatedByString:@"\n"];
    if (status != 0 || ![ids containsObject:originId.stringValue]) {
        return;
    }
    NSString *focused = [self runAeroSpace:@[@"list-windows", @"--focused", @"--format", @"%{window-id}"]
                                     status:&status];
    NSString *current = [focused stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (status == 0 && current.length > 0 && [ids containsObject:current] &&
        ![originId.stringValue isEqualToString:current] && [[self frontmostBundleId] isEqualToString:VSCodeBundleId]) {
        [self focusWindow:originId];
    }
}

- (void)checkPasswordPromptVisibility:(NSSet<NSNumber *> *)visibleIds {
    if (self.passwordOriginId == nil || self.passwordReturnTimer != nil) {
        return;
    }
    [self.passwordPromptIds intersectSet:visibleIds];
    if (self.passwordPromptIds.count != 0) {
        return;
    }
    // Allow the app and macOS authentication windows to hand off focus.
    __weak typeof(self) weakSelf = self;
    self.passwordReturnTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf returnToPasswordOrigin];
    }];
}

- (void)updateVisibleDialogs {
    BOOL trusted = AXIsProcessTrusted();
    if ((!trusted && self.passwordOriginId == nil) || NSEvent.pressedMouseButtons != 0) {
        return;
    }

    NSArray<NSDictionary *> *windowList = onScreenWindows();
    if (windowList == nil) {
        return;
    }

    NSMutableSet<NSNumber *> *checkedWindowIds = [NSMutableSet set];
    NSMutableSet<NSNumber *> *deferredWindowIds = [NSMutableSet set];
    NSMutableSet<NSNumber *> *dialogIds = [NSMutableSet set];
    NSMutableArray<NSValue *> *foregroundWindowBounds = [NSMutableArray array];
    for (NSDictionary *windowInfo in windowList) {
        NSNumber *windowId = windowInfo[(NSString *)kCGWindowNumber];
        NSNumber *ownerPid = windowInfo[(NSString *)kCGWindowOwnerPID];
        CGRect bounds = visibleWindowBounds(windowInfo);
        uint32_t displayCount = 0;
        if (windowId == nil || ownerPid.intValue <= 0 || CGRectIsEmpty(bounds) ||
            CGGetDisplaysWithPoint(CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds)),
                                   0, NULL, &displayCount) != kCGErrorSuccess || displayCount == 0) {
            continue;
        }

        BOOL checked = [self.checkedWindowIds containsObject:windowId];
        BOOL isDialog = [self.visibleDialogIds containsObject:windowId];
        if (trusted && !checked) {
            AXUIElementRef window = copyAccessibilityWindow(windowId.unsignedIntValue, ownerPid.intValue, 0.1);
            // WindowServer may report the window before the owner exposes its AX element.
            checked = window != NULL || [self.deferredWindowIds containsObject:windowId];
            if (window != NULL) {
                isDialog = isConfirmationDialog(window);
                NSRunningApplication *owner = [NSRunningApplication
                    runningApplicationWithProcessIdentifier:ownerPid.intValue];
                if (isDialog && canShowPasswordPrompt(owner.bundleIdentifier) &&
                    [accessibilityAttribute(window, kAXTitleAttribute) isEqual:@"1Password"]) {
                    [self notePasswordPrompt:windowId bundleId:owner.bundleIdentifier knownPrompt:YES];
                }
                if (isDialog && intersectsAnyWindow(bounds, foregroundWindowBounds) &&
                    AXUIElementPerformAction(window, kAXRaiseAction) == kAXErrorSuccess) {
                    [owner activateWithOptions:0];
                }
                CFRelease(window);
            }
        }

        [checked ? checkedWindowIds : deferredWindowIds addObject:windowId];
        if (isDialog) {
            [dialogIds addObject:windowId];
        }
        if ([windowInfo[(NSString *)kCGWindowLayer] intValue] == kCGNormalWindowLevel) {
            [foregroundWindowBounds addObject:[NSValue valueWithRect:bounds]];
        }
    }
    self.checkedWindowIds = checkedWindowIds;
    self.deferredWindowIds = deferredWindowIds;
    self.visibleDialogIds = dialogIds;
    if (self.passwordOriginId != nil) {
        [self checkPasswordPromptVisibility:[checkedWindowIds setByAddingObjectsFromSet:deferredWindowIds]];
    }
}

- (void)handleMouseMoved:(NSEvent *)event {
    if (NSEvent.pressedMouseButtons != 0) {
        return;
    }

    self.pendingLocation = [self flippedMouseLocation:event.locationInWindow];
    [self.focusTimer invalidate];

    __weak typeof(self) weakSelf = self;
    self.focusTimer = [NSTimer scheduledTimerWithTimeInterval:0.03
                                                       repeats:NO
                                                       block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf focusVisibleWindowAt:weakSelf.pendingLocation];
    }];
}

- (void)focusVisibleWindowAt:(CGPoint)location {
    NSNumber *targetWindowId = [self topVisibleManagedWindowIdAt:location];
    if (targetWindowId == nil || [targetWindowId isEqualToNumber:self.focusedWindowId]) {
        return;
    }

    if (self.passwordOriginId != nil && [[self bundleIdForWindow:targetWindowId] isEqualToString:VSCodeBundleId]) {
        return;
    }
    [self focusWindow:targetWindowId];
}

- (void)focusWindow:(NSNumber *)targetWindowId {
    [self recordFocusedWindow:targetWindowId];
    int status = 1;
    [self runAeroSpace:@[@"focus", @"--window-id", targetWindowId.stringValue] status:&status];
    if (status != 0) {
        [self refreshWindowState];
    }
}

- (nullable NSNumber *)topVisibleManagedWindowIdAt:(CGPoint)location {
    NSMutableArray<NSValue *> *foregroundDialogBounds = [NSMutableArray array];
    for (NSDictionary *windowInfo in onScreenWindows()) {
        NSNumber *windowId = windowInfo[(NSString *)kCGWindowNumber];
        CGRect bounds = visibleWindowBounds(windowInfo);
        if (windowId == nil || CGRectIsEmpty(bounds)) {
            continue;
        }

        if (CGRectContainsPoint(bounds, location)) {
            if (![self.managedWindowIds containsObject:windowId] ||
                intersectsAnyWindow(bounds, foregroundDialogBounds)) {
                return nil;
            }
            return windowId;
        }

        if ([self.visibleDialogIds containsObject:windowId]) {
            [foregroundDialogBounds addObject:[NSValue valueWithRect:bounds]];
        }
    }

    return nil;
}

- (void)refreshWindowState {
    int allStatus = 1;
    NSString *allWindows = [self runAeroSpace:@[@"list-windows", @"--all", @"--format", @"%{window-id}"]
                                        status:&allStatus];
    if (allStatus == 0) {
        [self.managedWindowIds removeAllObjects];
        for (NSString *line in [allWindows componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSInteger value = line.integerValue;
            if (value > 0) {
                [self.managedWindowIds addObject:@(value)];
            }
        }
    }

    int focusedStatus = 1;
    NSString *focusedWindow = [self runAeroSpace:@[@"list-windows", @"--focused", @"--format", @"%{window-id}"]
                                            status:&focusedStatus];
    NSInteger focusedValue = focusedWindow.integerValue;
    self.focusedWindowId = focusedStatus == 0 && focusedValue > 0 ? @(focusedValue) : nil;
}

- (void)startSubscription {
    [self.reconnectTimer invalidate];
    self.reconnectTimer = nil;
    [self.subscriptionBuffer setString:@""];

    NSTask *task = [[NSTask alloc] init];
    NSPipe *outputPipe = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:self.aerospacePath];
    task.arguments = @[@"subscribe", @"focus-changed", @"window-detected", @"binding-triggered"];
    task.standardOutput = outputPipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    self.subscriptionTask = task;

    __weak typeof(self) weakSelf = self;
    __weak NSTask *weakTask = task;
    outputPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            NSTask *strongTask = weakTask;
            if (strongSelf == nil || strongTask == nil || strongSelf.subscriptionTask != strongTask) {
                return;
            }
            if (data.length == 0) {
                handle.readabilityHandler = nil;
                [strongSelf subscriptionStopped:strongTask];
            } else {
                [strongSelf consumeSubscriptionData:data];
            }
        });
    };

    task.terminationHandler = ^(NSTask *finishedTask) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf subscriptionStopped:finishedTask];
        });
    };

    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        self.subscriptionTask = nil;
        [self scheduleReconnect];
    }
}

- (void)consumeSubscriptionData:(NSData *)data {
    NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (chunk == nil) {
        return;
    }
    [self.subscriptionBuffer appendString:chunk];

    while (true) {
        NSRange newlineRange = [self.subscriptionBuffer rangeOfString:@"\n"];
        if (newlineRange.location == NSNotFound) {
            break;
        }

        NSString *line = [self.subscriptionBuffer substringToIndex:newlineRange.location];
        [self.subscriptionBuffer deleteCharactersInRange:NSMakeRange(0, NSMaxRange(newlineRange))];
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *event = lineData == nil ? nil : [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if (![event isKindOfClass:NSDictionary.class]) {
            continue;
        }

        NSString *eventType = event[@"_event"];
        NSNumber *windowId = event[@"windowId"];
        if ([eventType isEqualToString:@"focus-changed"]) {
            windowId = [windowId isKindOfClass:NSNumber.class] ? windowId : nil;
            NSString *bundleId = [self bundleIdForWindow:windowId];
            if (canShowPasswordPrompt(bundleId)) {
                [self notePasswordPrompt:windowId bundleId:bundleId knownPrompt:NO];
            } else if (self.passwordOriginId != nil && bundleId &&
                       (![bundleId isEqualToString:VSCodeBundleId] || [self commandKeyDown])) {
                [self cancelPasswordReturn];
            }
            [self recordFocusedWindow:windowId];
        } else if ([eventType isEqualToString:@"window-detected"] && [windowId isKindOfClass:NSNumber.class]) {
            [self.managedWindowIds addObject:windowId];
            if ([event[@"appBundleId"] isKindOfClass:NSString.class]) {
                [self notePasswordPrompt:windowId bundleId:event[@"appBundleId"] knownPrompt:NO];
            }
        } else if ([eventType isEqualToString:@"binding-triggered"]) {
            [self cancelPasswordReturn];
        }
    }
}

- (void)subscriptionStopped:(NSTask *)task {
    if (self.subscriptionTask != task) {
        return;
    }
    self.subscriptionTask = nil;
    [self cancelPasswordReturn];
    [self scheduleReconnect];
}

- (void)scheduleReconnect {
    if (self.reconnectTimer != nil) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    self.reconnectTimer = [NSTimer scheduledTimerWithTimeInterval:1
                                                          repeats:NO
                                                            block:^(NSTimer *timer) {
        (void)timer;
        typeof(self) strongSelf = weakSelf;
        strongSelf.reconnectTimer = nil;
        [strongSelf refreshWindowState];
        [strongSelf startSubscription];
    }];
}

- (NSString *)runAeroSpace:(NSArray<NSString *> *)arguments status:(int *)status {
    NSTask *task = [[NSTask alloc] init];
    NSPipe *outputPipe = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:self.aerospacePath];
    task.arguments = arguments;
    task.standardOutput = outputPipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;

    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        *status = 1;
        return @"";
    }

    NSData *data = [outputPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    *status = task.terminationStatus;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

- (CGPoint)currentMouseLocation {
    return [self flippedMouseLocation:NSEvent.mouseLocation];
}

- (CGPoint)flippedMouseLocation:(CGPoint)location {
    CGFloat mainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).size.height;
    return CGPointMake(location.x, mainDisplayHeight - location.y);
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            return 2;
        }

        NSString *aerospacePath = [NSString stringWithUTF8String:argv[1]];
        FocusVisibleWindowController *controller = [
            [FocusVisibleWindowController alloc] initWithAeroSpacePath:aerospacePath
        ];

        if (argc >= 3 && strcmp(argv[2], "--print-target") == 0) {
            NSNumber *windowId = [controller visibleWindowIdUnderPointer];
            if (windowId != nil) {
                printf("%u\n", windowId.unsignedIntValue);
            }
            return 0;
        }

        if (argc >= 4 && strcmp(argv[2], "--print-frontmost-on-screen") == 0) {
            NSString *screenName = [NSString stringWithUTF8String:argv[3]];
            NSNumber *windowId = [controller frontmostManagedWindowIdOnScreenNamed:screenName];
            if (windowId != nil) {
                printf("%u\n", windowId.unsignedIntValue);
            }
            return 0;
        }

        if (argc >= 4 && strcmp(argv[2], "--raise-window") == 0) {
            CGWindowID windowId = (CGWindowID)strtoul(argv[3], NULL, 10);
            return windowId > 0 && [controller raiseWindowWithId:windowId] ? 0 : 1;
        }

        if (argc < 4 || strcmp(argv[2], "--lock-file") != 0) {
            return 2;
        }
        NSString *lockFilePath = [NSString stringWithUTF8String:argv[3]];
        BOOL restarting = argc == 5 && strcmp(argv[4], "--wait-for-lock") == 0;
        if (![lockFilePath length] || (!restarting && !acquireSingletonLock(lockFilePath, NO))) {
            return 0;
        }

        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [controller start];
        // During restart the launcher waits for this open descriptor before stopping the old monitor.
        if (restarting && !acquireSingletonLock(lockFilePath, YES)) {
            return 1;
        }
        [application run];
    }
    return 0;
}
