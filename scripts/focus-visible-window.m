#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <fcntl.h>
#import <sys/file.h>
#import <unistd.h>

@interface FocusVisibleWindowController : NSObject

@property(nonatomic, copy) NSString *aerospacePath;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *managedWindowIds;
@property(nonatomic, strong, nullable) NSNumber *focusedWindowId;
@property(nonatomic, strong, nullable) id eventMonitor;
@property(nonatomic, strong, nullable) NSTimer *focusTimer;
@property(nonatomic) CGPoint pendingLocation;
@property(nonatomic, strong, nullable) NSTask *subscriptionTask;
@property(nonatomic, strong) NSMutableString *subscriptionBuffer;
@property(nonatomic, strong, nullable) NSTimer *reconnectTimer;

- (instancetype)initWithAeroSpacePath:(NSString *)aerospacePath;
- (void)start;
- (nullable NSNumber *)visibleWindowIdUnderPointer;

@end

static int singletonLockFileDescriptor = -1;

static BOOL acquireSingletonLock(NSString *lockFilePath) {
    singletonLockFileDescriptor = open(lockFilePath.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
    if (singletonLockFileDescriptor < 0) {
        return NO;
    }
    if (flock(singletonLockFileDescriptor, LOCK_EX | LOCK_NB) != 0) {
        close(singletonLockFileDescriptor);
        singletonLockFileDescriptor = -1;
        return NO;
    }
    return YES;
}

@implementation FocusVisibleWindowController

- (instancetype)initWithAeroSpacePath:(NSString *)aerospacePath {
    self = [super init];
    if (self) {
        _aerospacePath = [aerospacePath copy];
        _managedWindowIds = [NSMutableSet set];
        _subscriptionBuffer = [NSMutableString string];
    }
    return self;
}

- (void)start {
    [self refreshWindowState];
    [self startSubscription];

    __weak typeof(self) weakSelf = self;
    self.eventMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
                                                               handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf handleMouseMoved:event];
        });
    }];

    if (self.eventMonitor == nil) {
        fprintf(stderr, "Unable to install the global mouse monitor\n");
        exit(1);
    }
}

- (nullable NSNumber *)visibleWindowIdUnderPointer {
    [self refreshWindowState];
    return [self topVisibleManagedWindowIdAt:[self currentMouseLocation]];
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

    self.focusedWindowId = targetWindowId;
    int status = 1;
    [self runAeroSpace:@[@"focus", @"--window-id", targetWindowId.stringValue] status:&status];
    if (status != 0) {
        [self refreshWindowState];
    }
}

- (nullable NSNumber *)topVisibleManagedWindowIdAt:(CGPoint)location {
    CGWindowListOption options = kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;
    NSArray<NSDictionary *> *windowList = CFBridgingRelease(
        CGWindowListCopyWindowInfo(options, kCGNullWindowID)
    );

    for (NSDictionary *windowInfo in windowList) {
        NSNumber *alpha = windowInfo[(NSString *)kCGWindowAlpha];
        if (alpha != nil && alpha.doubleValue <= 0) {
            continue;
        }

        NSDictionary *boundsValue = windowInfo[(NSString *)kCGWindowBounds];
        CGRect bounds;
        if (boundsValue == nil ||
            !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsValue, &bounds) ||
            !CGRectContainsPoint(bounds, location)) {
            continue;
        }

        NSNumber *windowId = windowInfo[(NSString *)kCGWindowNumber];
        if (windowId == nil) {
            continue;
        }

        if ([self.managedWindowIds containsObject:windowId]) {
            return windowId;
        }

        return nil;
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
    task.arguments = @[@"subscribe", @"focus-changed", @"window-detected"];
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
            self.focusedWindowId = [windowId isKindOfClass:NSNumber.class] ? windowId : nil;
        } else if ([eventType isEqualToString:@"window-detected"] && [windowId isKindOfClass:NSNumber.class]) {
            [self.managedWindowIds addObject:windowId];
        }
    }
}

- (void)subscriptionStopped:(NSTask *)task {
    if (self.subscriptionTask != task) {
        return;
    }
    self.subscriptionTask = nil;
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

        if (argc < 4 || strcmp(argv[2], "--lock-file") != 0) {
            return 2;
        }
        NSString *lockFilePath = [NSString stringWithUTF8String:argv[3]];
        if (![lockFilePath length] || !acquireSingletonLock(lockFilePath)) {
            return 0;
        }

        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [controller start];
        [application run];
    }
    return 0;
}
