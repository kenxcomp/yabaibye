#import <AppKit/AppKit.h>

// Separate AppKit process: integration tests must move a foreign window, not
// just their own. This helper never enumerates or controls another application.
@interface SpaceMoveFixture : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property NSURL *directory;
@end
@implementation SpaceMoveFixture
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSArray *arguments = NSProcessInfo.processInfo.arguments;
    if (arguments.count != 3) { [NSApp terminate:nil]; return; }
    self.directory = [NSURL fileURLWithPath:arguments[1] isDirectory:YES];
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
    if ([arguments[2] isEqualToString:@"resizable"]) style |= NSWindowStyleMaskResizable;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(180, 240, 520, 360)
        styleMask:style
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Yabaibye 移窗回归（仅测试窗口，自动关闭）";
    self.window.releasedWhenClosed = NO;
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSDictionary *identity = @{@"pid": @(getpid()), @"window": @(self.window.windowNumber)};
        NSData *data = [NSJSONSerialization dataWithJSONObject:identity options:0 error:nil];
        [data writeToURL:[self.directory URLByAppendingPathComponent:@"window.json"] atomically:YES];
    });
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[self.directory URLByAppendingPathComponent:@"stop"].path]) {
            [timer invalidate]; [self.window close]; [NSApp terminate:nil];
        }
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [self.window close]; [NSApp terminate:nil];
    });
}
@end
int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        SpaceMoveFixture *delegate = [SpaceMoveFixture new]; app.delegate = delegate;
        [app run];
    }
}
