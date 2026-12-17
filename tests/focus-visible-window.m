#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#define main focusVisibleWindowMain
#import "../scripts/focus-visible-window.m"
#undef main
#pragma clang diagnostic pop
#include <assert.h>

@interface TestController : FocusVisibleWindowController
@property(nonatomic, copy) NSString *frontmost;
@property(nonatomic, copy) NSString *visibleCodeIds;
@property(nonatomic, copy) NSString *focused;
@property(nonatomic, copy) NSString *prompts;
@property(nonatomic, strong) NSMutableArray<NSString *> *focusRequests;
@property(nonatomic) BOOL failing;
@property(nonatomic) BOOL commandKeyDown;
@end

@implementation TestController

- (instancetype)init {
    self = [super initWithAeroSpacePath:@"/unused"];
    if (self) {
        self.focusedWindowId = @11;
        _frontmost = VSCodeBundleId;
        _visibleCodeIds = @"11\n12\n";
        _focused = @"12\n";
        _prompts = @"21|floating|1Password\n22|floating|1Password\n";
        _focusRequests = [NSMutableArray array];
    }
    return self;
}

- (NSString *)bundleIdForWindow:(NSNumber *)windowId {
    return @{@11: VSCodeBundleId, @12: VSCodeBundleId, @21: @"com.1password.1password",
             @22: @"com.apple.LocalAuthentication.UIAgent", @31: @"com.apple.finder"}[windowId];
}

- (NSString *)frontmostBundleId {
    return self.frontmost;
}

- (NSNumber *)topVisibleManagedWindowIdAt:(CGPoint)location {
    return @((int)location.x);
}

- (NSString *)runAeroSpace:(NSArray<NSString *> *)arguments status:(int *)status {
    *status = self.failing ? 1 : 0;
    if ([arguments.firstObject isEqual:@"focus"]) {
        assert([arguments[1] isEqual:@"--window-id"]);
        [self.focusRequests addObject:arguments.lastObject];
        return @"";
    }
    assert([arguments.firstObject isEqual:@"list-windows"]);
    if ([arguments containsObject:@"--focused"]) {
        return self.focused;
    }
    assert([arguments[1] isEqual:@"--workspace"] && [arguments[2] isEqual:@"focused"]);
    assert([arguments[3] isEqual:@"--app-bundle-id"]);
    return [arguments[4] isEqual:VSCodeBundleId] ? self.visibleCodeIds : self.prompts;
}

- (void)event:(NSString *)type window:(NSNumber *)windowId {
    NSDictionary *event = @{@"_event": type, @"windowId": windowId,
                            @"appBundleId": [self bundleIdForWindow:windowId] ?: @""};
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:event options:0 error:nil] mutableCopy];
    [data appendBytes:"\n" length:1];
    [self consumeSubscriptionData:data];
}

- (void)closePrompts {
    [self checkPasswordPromptVisibility:[NSSet setWithObjects:@11, @12, nil]];
    [self.passwordReturnTimer fire];
}

@end

static void expectNoReturn(void (^prepare)(TestController *), void (^afterPrompt)(TestController *)) {
    TestController *test = [TestController new];
    if (prepare) prepare(test);
    [test event:@"focus-changed" window:@21];
    if (afterPrompt) afterPrompt(test);
    [test closePrompts];
    assert(test.focusRequests.count == 0 && test.passwordOriginId == nil);
}

int main(void) {
    @autoreleasepool {
        TestController *test = [TestController new];
        [test event:@"window-detected" window:@21];
        [test event:@"focus-changed" window:@21];
        [test event:@"focus-changed" window:@22];
        [test focusVisibleWindowAt:CGPointMake(12, 0)];
        [test checkPasswordPromptVisibility:[NSSet setWithObject:@22]];
        assert(test.focusRequests.count == 0 && test.passwordReturnTimer == nil);
        [test event:@"focus-changed" window:@12];
        [test closePrompts];
        [test closePrompts];
        assert([test.focusRequests isEqual:@[@"11"]]);
        [test focusVisibleWindowAt:CGPointMake(12, 0)];
        assert(test.focusRequests.count == 2 && [test.focusRequests.lastObject isEqual:@"12"]);

        test = [TestController new];
        [test event:@"focus-changed" window:@21];
        [test checkPasswordPromptVisibility:[NSSet set]];
        assert(test.passwordReturnTimer != nil);
        [test event:@"window-detected" window:@22];
        assert(test.passwordReturnTimer == nil);
        [test closePrompts];
        assert([test.focusRequests isEqual:@[@"11"]]);

        test = [TestController new];
        test.prompts = @"";
        [test event:@"focus-changed" window:@21];
        assert(test.passwordOriginId == nil);
        test.prompts = @"21|floating|1Password\n";
        [test event:@"window-detected" window:@21];
        [test event:@"focus-changed" window:@12];
        test.focusTimer = [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:NO block:^(NSTimer *timer) {
            (void)timer;
            [test focusVisibleWindowAt:CGPointMake(12, 0)];
        }];
        [test closePrompts];
        [test.focusTimer fire];
        assert([test.focusRequests isEqual:@[@"11"]]);

        test = [TestController new];
        [test notePasswordPrompt:@22 bundleId:[test bundleIdForWindow:@22] knownPrompt:YES];
        [test closePrompts];
        assert([test.focusRequests isEqual:@[@"11"]]);

        expectNoReturn(^(TestController *t) { t.focusedWindowId = @31; }, nil);
        expectNoReturn(^(TestController *t) { t.prompts = @"21|floating|Settings\n"; }, nil);
        expectNoReturn(^(TestController *t) { t.prompts = @"21|h_tiles|1Password\n"; }, nil);
        expectNoReturn(nil, ^(TestController *t) { t.focused = @"11\n"; });
        expectNoReturn(nil, ^(TestController *t) { t.visibleCodeIds = @"12\n"; });
        expectNoReturn(nil, ^(TestController *t) { t.frontmost = @"com.apple.finder"; });
        expectNoReturn(nil, ^(TestController *t) { t.focused = @"31\n"; });
        expectNoReturn(nil, ^(TestController *t) { t.focused = @""; });
        expectNoReturn(nil, ^(TestController *t) {
            t.commandKeyDown = YES;
            [t event:@"focus-changed" window:@12];
            t.commandKeyDown = NO;
        });
        expectNoReturn(nil, ^(TestController *t) {
            [t handleModifierFlags:NSEventModifierFlagCommand];
            [t handleModifierFlags:0];
            [t event:@"focus-changed" window:@12];
        });
        expectNoReturn(nil, ^(TestController *t) { t.failing = YES; });
        expectNoReturn(nil, ^(TestController *t) { [t event:@"binding-triggered" window:@11]; });
        expectNoReturn(nil, ^(TestController *t) { [t event:@"focus-changed" window:@31]; });
        expectNoReturn(nil, ^(TestController *t) {
            t.subscriptionTask = [NSTask new];
            [t subscriptionStopped:t.subscriptionTask];
            [t.reconnectTimer invalidate];
        });
        puts("focus-visible-window: all checks passed");
    }
    return 0;
}
