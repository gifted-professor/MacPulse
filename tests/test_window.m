#import "MPDiskScanWindowController.h"
#import "MPScanSnapshot.h"
#include <assert.h>

@interface MPDiskScanWindowController (TestCalls)
- (void)handleScanButtonClick;
- (void)submitFollowUpQuestion;
- (void)volumeChanged:(id)sender;
- (void)setExecuting:(BOOL)busy;
@end

static NSString *base;
@interface FixtureController : MPDiskScanWindowController
@end
@implementation FixtureController
- (NSString *)selectedVolumePath { return [base stringByAppendingPathComponent:@"test-volume"]; }
- (NSString *)cachedScanPath { return [base stringByAppendingPathComponent:@"test-cache/last_scan_latest.json"]; }
- (void)populateVolumesSelecting:(NSString *)volume { (void)volume; }
- (NSString *)resolveScriptNamed:(NSString *)script {
    assert([script isEqual:@"smart_disk_scan.py"]);
    return [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"tests/window_fixture.py"];
}
@end

static void spin(double seconds) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        base = [NSString stringWithUTF8String:argv[1]];
        [NSApplication sharedApplication];
        FixtureController *c = [[FixtureController alloc] initWithInitialVolume:@"/"];
        NSPopUpButton *model = [c valueForKey:@"modelPopup"];
        [model selectItemAtIndex:3];
        [c handleScanButtonClick];
        [c handleScanButtonClick]; // cancel before output
        [c handleScanButtonClick]; // new generation
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:8];
        while ([[c valueForKey:@"isScanning"] boolValue] && end.timeIntervalSinceNow > 0) spin(0.02);
        assert([[c valueForKey:@"resultIsLive"] boolValue]);
        NSDictionary *result = [c valueForKey:@"currentResult"];
        assert([result[@"items"] count] == 1);
        assert(MPScanItemUnchanged([result[@"items"] firstObject]));
        assert([result[@"ai"][@"mode"] isEqual:@"rules_only"]);
        [[c valueForKey:@"qaInput"] setStringValue:@"离线提问"];
        [c submitFollowUpQuestion];
        assert(![c valueForKey:@"askTask"]);
        [c setExecuting:YES];
        [c handleScanButtonClick];
        assert(![c valueForKey:@"scanTask"]);
        [c setExecuting:NO];
        for (NSValue *v in @[[NSValue valueWithSize:NSMakeSize(760, 600)], [NSValue valueWithSize:NSMakeSize(1180, 820)]]) {
            [c.window setContentSize:v.sizeValue];
            [c.window.contentView layoutSubtreeIfNeeded];
            assert([[[c valueForKey:@"listDocView"] subviews] count] > 0);
        }
        [c volumeChanged:nil];
        spin(0.2);
        assert(![[c valueForKey:@"resultIsLive"] boolValue]);
        assert([c valueForKey:@"currentResult"] != nil);
        assert([[c valueForKey:@"selectableByPath"] count] == 0);
        [c.window close];
        NSLog(@"PASS offscreen AppKit, cancel/restart, identity, offline Q&A, busy state, resize and cached preview");
    }
    return 0;
}
