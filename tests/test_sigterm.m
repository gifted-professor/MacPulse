/* Compile the real delegate in a test executable. Do not run its single-instance
 * activation, monitors, preferences or production listeners. */
#undef main  // The build renames the app entry point, leaving the delegate unchanged.
#import <AppKit/AppKit.h>
#import "MPTelemetryServer.h"
#include <signal.h>
#include <unistd.h>

@interface MPAppDelegate : NSObject
- (void)installTerminationHandlerForServer:(MPTelemetryServer *)server;
- (void)stopPreUIBackgroundEngine;
@end

@interface SignalProbeServer : MPTelemetryServer
@end
@implementation SignalProbeServer
- (void)stop {
    [super stop];
    puts("stopped");
}
@end

@interface SignalProbeDelegate : NSObject <NSApplicationDelegate>
@end
@implementation SignalProbeDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    puts("ready");
}
- (void)applicationWillTerminate:(NSNotification *)note {
    puts("terminated");
}
@end

static void test_sigterm_noop(int sig) { (void)sig; }

int main(int argc, const char *argv[]) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = test_sigterm_noop;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    setbuf(stdout, NULL);
    @autoreleasepool {
        if (argc != 2) return 2;
        if (!strcmp(argv[1], "child-sigterm")) {
            /* Verify POSIX execve resets caught SIGTERM to SIG_DFL in child processes. */
            NSTask *child = [NSTask new];
            child.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
            NSString *probe = @"import signal, sys; d = signal.getsignal(signal.SIGTERM); sys.exit(0 if d == signal.SIG_DFL else 42)";
            child.arguments = @[@"-B", @"-c", probe];
            NSError *err = nil;
            if (![child launchAndReturnError:&err]) return 4;
            [child waitUntilExit];
            if (child.terminationStatus != 0) return child.terminationStatus;
            NSTask *sleeper = [NSTask new];
            sleeper.executableURL = [NSURL fileURLWithPath:@"/bin/sleep"];
            sleeper.arguments = @[@"30"];
            if (![sleeper launchAndReturnError:&err]) return 5;
            [sleeper terminate];
            [sleeper waitUntilExit];
            BOOL killedBySigterm = (sleeper.terminationReason == NSTaskTerminationReasonUncaughtSignal &&
                                    sleeper.terminationStatus == SIGTERM);
            if (!killedBySigterm) return 6;
            puts("child-sigterm-ok");
            return 0;
        }
        static MPAppDelegate *delegate;
        delegate = [MPAppDelegate new];
        SignalProbeServer *hub = [[SignalProbeServer alloc] initWithPort:19890 enableLocal:NO
                                                         enableTailscale:NO bearerToken:nil];
        [hub start];
        [delegate installTerminationHandlerForServer:hub];
        if (strcmp(argv[1], "pre-ui") != 0) [delegate stopPreUIBackgroundEngine];
        if (!strcmp(argv[1], "ui")) {
            static SignalProbeDelegate *probe;
            probe = [SignalProbeDelegate new];
            NSApplication *app = NSApplication.sharedApplication;
            app.delegate = probe;
            [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
            [app run];
            return 3;
        }
        puts("ready");
        for (;;) pause();  // Deliberately block the main thread.
    }
}
