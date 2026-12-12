#import <Foundation/Foundation.h>
#import "MPJSONTask.h"
#import "MPScanSnapshot.h"
#include <assert.h>
#include <sys/stat.h>
#include <unistd.h>

static int completed = 0;
static BOOL done = NO;

static NSTask *python(NSString *source) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
    task.arguments = @[@"-B", @"-c", source];
    return task;
}

static void run(NSString *source, NSDictionary *snapshot, BOOL success, BOOL events) {
    NSTask *task = python(source);
    __block int calls = 0;
    MPLaunchJSONTask(task, snapshot, ^(NSDictionary *evt) {
        assert(events && [evt[@"message"] isEqual:@"测试中文"]);
        calls++;
    }, ^(NSDictionary *obj, NSString *problem) {
        if (success && problem) NSLog(@"%@", problem);
        assert((!problem) == success);
        if (success) assert([obj[@"answer"] isEqual:@"正确"]);
        assert(calls == (events ? 1 : 0));
        completed++;
    });
}

static void snapshotChecks(NSString *path) {
    NSDictionary *scan = @{@"items": @[], @"stats": @{}, @"volume": @{@"path": @"/Volumes/A"}};
    assert(MPScanMatchesVolume(scan, @"/Volumes/A"));
    assert(!MPScanMatchesVolume(scan, @"/Volumes/B"));
    assert(!MPScanMatchesVolume(@{}, @"/"));
    assert([@"a" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    struct stat st;
    assert(lstat(path.fileSystemRepresentation, &st) == 0);
    NSDictionary *idn = @{@"device":@(st.st_dev), @"inode":@(st.st_ino), @"mode":@(st.st_mode),
                          @"mtime_ns":@(st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec),
                          @"ctime_ns":@(st.st_ctimespec.tv_sec * 1000000000LL + st.st_ctimespec.tv_nsec)};
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"path":path, @"identity":idn} options:0 error:NULL];
    NSDictionary *item = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
    assert(MPScanItemUnchanged(item));
    assert([@"b" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    assert(!MPScanItemUnchanged(item));
    NSLog(@"PASS snapshot and identity checks");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        snapshotChecks([NSString stringWithUTF8String:argv[1]]);
        NSString *longText = [@"" stringByPaddingToLength:200000 withString:@"a" startingAtIndex:0];
        run(@"import sys,json,os\n"
            "sys.stderr.write('X'*300000)\n"
            "data=json.load(sys.stdin)\n"
            "assert len(data['value'])==200000\n"
            "for b in (json.dumps({'event':'progress','message':'测试中文'},ensure_ascii=False)+'\\n').encode(): os.write(1,bytes([b]))\n"
            "sys.stdout.write(json.dumps({'event':'result','data':{'answer':'正确'}}))",
            @{@"value": longText}, YES, YES);
        run(@"print('{bad}')", nil, NO, NO);
        run(@"print('{}');print('{}')", nil, NO, NO);
        run(@"print('x'*(9*1024*1024))", nil, NO, NO);
        run(@"pass", nil, NO, NO);
        run(@"import json;print(json.dumps({'answer':'正确'}))", nil, YES, NO);
        run(@"import sys;print('{}');sys.exit(10)", nil, NO, NO);
        NSTask *missing = [NSTask new];
        missing.executableURL = [NSURL fileURLWithPath:@"/nonexistent-macpulse-test"];
        MPLaunchJSONTask(missing, nil, nil, ^(NSDictionary *obj, NSString *problem) {
            assert(!obj && problem.length);
            completed++;
        });
        NSTask *cancelled = python(@"import time;time.sleep(9)");
        MPLaunchJSONTask(cancelled, nil, nil, ^(NSDictionary *obj, NSString *problem) {
            assert(!obj && problem.length);
            done = YES;
        });
        [cancelled terminate];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:8];
        while ((!done || completed < 8) && end.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        assert(done && completed == 8);
        NSLog(@"PASS 9 process lifecycle and stream cases");
    }
    return 0;
}
