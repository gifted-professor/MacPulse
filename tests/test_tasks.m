#import <Foundation/Foundation.h>
#import "MPJSONTask.h"
#import "MPScanSnapshot.h"
#include <assert.h>
#include <signal.h>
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
        BOOL messageOK = events && [evt[@"message"] isEqual:@"测试中文"];
        assert(messageOK);
        calls++;
    }, ^(NSDictionary *obj, NSString *problem) {
        if (success && problem) NSLog(@"%@", problem);
        assert((!problem) == success);
        if (success) {
            BOOL answered = [obj[@"answer"] isEqual:@"正确"];
            assert(answered);
        }
        assert(calls == (events ? 1 : 0));
        completed++;
    });
}

static void expectProblem(NSString *source, NSDictionary *snapshot, NSString *expected) {
    MPLaunchJSONTask(python(source), snapshot, nil, ^(NSDictionary *obj, NSString *problem) {
        (void)obj;
        BOOL matches = [problem isEqual:expected];
        if (!matches) NSLog(@"unexpected diagnostic %@", problem);
        assert(matches);
        completed++;
    });
}

static void malformedSnapshots(NSDictionary *scan, NSDictionary *row) {
    NSMutableDictionary *parent = [@{@"path":[row[@"path"] stringByDeletingLastPathComponent],
                                    @"sub_items":@[row], @"partial":@NO} mutableCopy];
    NSMutableDictionary *result = scan.mutableCopy;
    result[@"items"] = @[parent];
    BOOL valid = MPScanMatchesVolume(result, @"/Volumes/A");
    assert(valid);
    for (NSString *key in @[@"path", @"partial", @"safety", @"shared_links", @"tier",
                            @"identity", @"can_trash", @"can_offload", @"is_dir", @"is_package",
                            @"active_procs", @"hard_protected", @"launchd_refs", @"symlink_refs"]) {
        NSMutableDictionary *broken = row.mutableCopy;
        NSMutableDictionary *safety = [row[@"safety"] mutableCopy];
        if (safety[key]) {
            safety[key] = NSNull.null;
            broken[@"safety"] = safety;
        } else {
            broken[key] = NSNull.null;
        }
        parent[@"sub_items"] = @[broken];
        BOOL childOK = MPScanMatchesVolume(result, @"/Volumes/A");
        BOOL same = MPScanItemUnchanged(broken);
        BOOL approved = MPScanAllowsAction(broken, @"trash");
        assert(!childOK && !same && !approved);
        broken[@"sub_items"] = @[];
        result[@"items"] = @[broken];
        BOOL rowOK = MPScanMatchesVolume(result, @"/Volumes/A");
        assert(!rowOK);
        result[@"items"] = @[parent];
    }
    id null = NSNull.null;
    BOOL matches = MPScanMatchesVolume(null, null);
    BOOL same = MPScanItemUnchanged(null);
    BOOL approved = MPScanAllowsAction(null, null);
    assert(!matches && !same && !approved);
}

static void snapshotChecks(NSString *path) {
    NSDictionary *scan = @{@"schema_version":@4, @"items": @[], @"stats": @{}, @"volume": @{@"path": @"/Volumes/A"}};
    BOOL matches = MPScanMatchesVolume(scan, @"/Volumes/A");
    assert(matches);
    NSMutableDictionary *old = [scan mutableCopy];
    old[@"schema_version"] = @3;
    BOOL wrongSchema = !MPScanMatchesVolume(old, @"/Volumes/A");
    assert(wrongSchema);
    BOOL written = [@"a" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    assert(written);
    struct stat st;
    BOOL statOK = lstat(path.fileSystemRepresentation, &st) == 0;
    assert(statOK);
    NSDictionary *idn = @{@"device":@(st.st_dev), @"inode":@(st.st_ino), @"mode":@(st.st_mode),
                          @"mtime_ns":@(st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec),
                          @"ctime_ns":@(st.st_ctimespec.tv_sec * 1000000000LL + st.st_ctimespec.tv_nsec)};
    NSMutableDictionary *row = [@{@"path":path, @"identity":@{}, @"is_dir":@NO, @"tier":@"safe",
        @"partial":@NO, @"can_trash":@YES, @"can_offload":@NO, @"recommended_action":@"trash",
        @"safety":@{@"hard_protected":@NO, @"launchd_refs":@[], @"symlink_refs":@[], @"active_procs":@[]}} mutableCopy];
    BOOL missingIdentity = MPScanAllowsAction(row, @"trash");
    assert(!missingIdentity);
    row[@"identity"] = idn;
    BOOL canTrash = MPScanAllowsAction(row, @"trash");
    assert(canTrash);
    BOOL noOffload = !MPScanAllowsAction(row, @"move_external");
    assert(noOffload);
    row[@"recommended_action"] = @"keep";
    BOOL kept = !MPScanAllowsAction(row, @"trash");
    assert(kept);
    row[@"recommended_action"] = @"trash";
    row[@"tier"] = @"review";
    BOOL noReviewTrash = !MPScanAllowsAction(row, @"trash");
    assert(noReviewTrash);
    row[@"recommended_action"] = @"move_external";
    row[@"can_offload"] = @YES;
    row[@"can_trash"] = @NO;
    BOOL canOffload = MPScanAllowsAction(row, @"move_external");
    assert(canOffload);
    row[@"is_dir"] = @YES;
    BOOL noDirOffload = !MPScanAllowsAction(row, @"move_external");
    assert(noDirOffload);
    NSString *folder = [path stringByAppendingString:@".review"];
    int created = mkdir(folder.fileSystemRepresentation, 0700);
    int listed = lstat(folder.fileSystemRepresentation, &st);
    assert(!created && !listed);
    NSDictionary *folderID = @{@"device":@(st.st_dev), @"inode":@(st.st_ino), @"mode":@(st.st_mode),
        @"mtime_ns":@(st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec),
        @"ctime_ns":@(st.st_ctimespec.tv_sec * 1000000000LL + st.st_ctimespec.tv_nsec)};
    NSMutableDictionary *dir = row.mutableCopy;
    [dir addEntriesFromDictionary:@{@"path":folder, @"identity":folderID, @"is_package":@NO}];
    BOOL dirAllowed = MPScanAllowsAction(dir, @"move_external");
    BOOL sameDir = MPScanItemUnchanged(dir);
    assert(dirAllowed && sameDir);
    for (NSString *key in @[@"is_package", @"partial", @"is_dir", @"identity", @"safety"]) {
        NSMutableDictionary *bad = dir.mutableCopy;
        bad[key] = NSNull.null;
        BOOL accepted = MPScanAllowsAction(bad, @"move_external");
        assert(!accepted);
    }
    for (NSDictionary *veto in @[@{@"is_package":@YES}, @{@"partial":@YES}, @{@"tier":@"protected"},
                                 @{@"path":@"/Users/test/Photo.photoslibrary/Media"},
                                 @{@"path":@"/Users/test/App.app"}]) {
        NSMutableDictionary *bad = dir.mutableCopy;
        [bad addEntriesFromDictionary:veto];
        BOOL accepted = MPScanAllowsAction(bad, @"move_external");
        assert(!accepted);
    }
    for (NSString *key in @[@"hard_protected", @"active_procs", @"launchd_refs", @"symlink_refs"]) {
        NSMutableDictionary *bad = dir.mutableCopy, *guard = [dir[@"safety"] mutableCopy];
        guard[key] = [key isEqual:@"hard_protected"] ? (id)@YES : @[@"blocked"];
        bad[@"safety"] = guard;
        BOOL accepted = MPScanAllowsAction(bad, @"move_external");
        assert(!accepted);
    }
    [dir addEntriesFromDictionary:@{@"tier":@"safe", @"recommended_action":@"trash",
                                     @"can_offload":@NO, @"can_trash":@YES}];
    BOOL dirTrash = MPScanAllowsAction(dir, @"trash");
    assert(!dirTrash);
    NSString *changedPath = [folder stringByAppendingPathComponent:@"change"];
    BOOL dirMutated = [@"change" writeToFile:changedPath atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    BOOL dirStillSame = MPScanItemUnchanged(dir);
    assert(dirMutated && !dirStillSame);
    NSLog(@"PASS C-01 directory move_external, deny trash/package/protected/partial/stale");
    NSMutableDictionary *unsafe = [scan mutableCopy];
    unsafe[@"items"] = @[@{@"path":path.stringByDeletingLastPathComponent, @"tier":@"protected",
                           @"sub_items":@[row]}];
    BOOL inherited = !MPScanMatchesVolume(unsafe, @"/Volumes/A");
    assert(inherited);
    NSString *journal = [path stringByAppendingString:@".jsonl"];
    BOOL journalPending = MPAppendTrashEvent(journal, @{@"status":@"pending", @"source":path});
    assert(journalPending);
    BOOL journalSkipped = MPAppendTrashEvent(journal, @{@"status":@"skipped", @"source":path});
    assert(journalSkipped);
    NSString *events = [NSString stringWithContentsOfFile:journal encoding:NSUTF8StringEncoding error:NULL];
    BOOL lineCount = [events componentsSeparatedByString:@"\n"].count == 3;
    assert(lineCount);
    BOOL logged = [events containsString:@"+08:00"] && [events containsString:@"skipped"];
    assert(logged);
    struct stat logStat;
    BOOL privateMode = stat(journal.fileSystemRepresentation, &logStat) == 0 && (logStat.st_mode & 0777) == 0600;
    assert(privateMode);
    NSString *alias = [path stringByAppendingString:@".alias"];
    BOOL linked = symlink(journal.fileSystemRepresentation, alias.fileSystemRepresentation) == 0;
    assert(linked);
    BOOL refusedAlias = !MPAppendTrashEvent(alias, @{@"status":@"pending"});
    assert(refusedAlias);
    BOOL wrongVolume = !MPScanMatchesVolume(scan, @"/Volumes/B");
    assert(wrongVolume);
    BOOL noSchema = !MPScanMatchesVolume(@{}, @"/");
    assert(noSchema);
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"path":path, @"identity":idn} options:0 error:NULL];
    NSDictionary *item = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
    BOOL unchanged = MPScanItemUnchanged(item);
    assert(unchanged);
    [row addEntriesFromDictionary:@{@"is_dir":@NO, @"tier":@"safe",
        @"recommended_action":@"trash", @"can_trash":@YES, @"can_offload":@NO}];
    malformedSnapshots(scan, row);
    BOOL replaced = [@"b" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    assert(replaced);
    BOOL changed = !MPScanItemUnchanged(item);
    assert(changed);
    NSLog(@"PASS snapshot, identity and NSNull rejection");
}

static void spin(double seconds, BOOL (^until)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!until() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

/* Cancels a child and returns the seconds until NSTask reports its exit. NSTask can
 * only know the true status if nobody else called waitpid for this PID. */
static double cancelChild(NSString *setup, NSTaskTerminationReason reason, int status) {
    __block BOOL ready = NO;
    __block int finished = 0;
    NSTask *task = python([NSString stringWithFormat:@"import os,signal,sys,time\n%@\n"
                           "sys.stdout.write('{\"event\":\"ready\"}\\n');sys.stdout.flush()\n"
                           "end=time.time()+9\nwhile time.time()<end: time.sleep(.05)", setup]);
    MPLaunchJSONTask(task, nil, ^(NSDictionary *evt) { ready = [evt[@"event"] isEqual:@"ready"]; },
                     ^(NSDictionary *obj, NSString *problem) {
        assert(!obj && [problem isEqual:@"已取消"]);
        ++finished;
    });
    pid_t pid = task.processIdentifier;
    spin(5, ^{ return ready; });
    assert(ready);
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    MPCancelJSONTask(task);
    MPCancelJSONTask(task);
    spin(1, ^{ return (BOOL)(finished > 0); });
    assert(finished == 1 && CFAbsoluteTimeGetCurrent() - start < 1);     /* never waits for the child */
    MPCancelJSONTask(task);                                             /* still known while it runs */
    spin(6, ^{ return (BOOL)!task.isRunning; });
    double elapsed = CFAbsoluteTimeGetCurrent() - start;
    if (task.isRunning || task.terminationReason != reason || task.terminationStatus != status) {
        fprintf(stderr, "FAIL cancel: running=%d reason=%ld status=%d after %.2fs\n", task.isRunning,
                task.isRunning ? 0L : (long)task.terminationReason, task.isRunning ? 0 : task.terminationStatus, elapsed);
        exit(1);
    }
    pid_t got = waitpid(pid, NULL, WNOHANG);
    assert(got == -1 && errno == ECHILD);
    spin(0.1, ^{ return NO; });
    assert(finished == 1);
    return elapsed;
}

static void testCancelOwnership(void) {
    for (NSString *group in @[@"os.setpgrp()", @"pass"]) {
        double polite = cancelChild(group, NSTaskTerminationReasonUncaughtSignal, SIGTERM);
        assert(polite < 1.5);
        /* A child that needs two seconds to put its own children down is left alone. */
        double slow = cancelChild([group stringByAppendingString:
            @"\nsignal.signal(signal.SIGTERM,lambda *_:(time.sleep(1.8),os._exit(43)))"], NSTaskTerminationReasonExit, 43);
        assert(slow > 1.7 && slow < 2.5);
        double stubborn = cancelChild([group stringByAppendingString:@"\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)"],
                                      NSTaskTerminationReasonUncaughtSignal, SIGKILL);
        assert(stubborn > 2.4 && stubborn < 4);
    }
    /* Many exits at once, racing the signal. Every status still belongs to NSTask. */
    __block int finished = 0;
    NSMutableArray<NSTask *> *tasks = [NSMutableArray array];
    for (int i = 0; i < 24; ++i) {
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        task.arguments = @[@"-c", @"exit 7"];
        MPLaunchJSONTask(task, nil, nil, ^(NSDictionary *obj, NSString *problem) {
            assert(!obj && problem.length);
            ++finished;
        });
        [tasks addObject:task];
        if (i % 3) usleep((useconds_t)(i * 400));
        MPCancelJSONTask(task);
    }
    spin(8, ^{
        if (finished != 24) return NO;
        for (NSTask *t in tasks) if (t.isRunning) return NO;
        return YES;
    });
    assert(finished == 24);
    for (NSTask *t in tasks) {
        assert(!t.isRunning);
        BOOL natural = t.terminationReason == NSTaskTerminationReasonExit && t.terminationStatus == 7;
        BOOL signalled = t.terminationReason == NSTaskTerminationReasonUncaughtSignal && t.terminationStatus == SIGTERM;
        assert(natural || signalled);
    }
    NSLog(@"PASS cancel: NSTask alone reaps, SIGKILL after 2.5 s with and without a group, slow cleanup and early exits untouched");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGTERM, SIG_IGN);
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
        NSDictionary *largeInput = @{@"value":longText};
        expectProblem(@"import os,sys;os.close(0);print('拒绝输入',file=sys.stderr);sys.exit(4)",
                      largeInput, @"拒绝输入\n");
        expectProblem(@"import os,sys,json;os.close(0);print('secondary',file=sys.stderr);"
                       "print(json.dumps({'error':'主错误'}));sys.exit(3)", largeInput, @"主错误");
        // 4095 bytes + a split 4-byte scalar, plus a surrogate pair across the 240-unit limit.
        expectProblem(@"import sys;sys.stderr.write('汉'*1365+'🌐');sys.exit(1)", nil,
                      [@"" stringByPaddingToLength:240 withString:@"汉" startingAtIndex:0]);
        expectProblem(@"import sys;sys.stderr.write('a'*239+'🌐');sys.exit(1)", nil,
                      [@"" stringByPaddingToLength:239 withString:@"a" startingAtIndex:0]);
        run(@"import os,json\np=os.environ['PATH'].split(':')\n"
             "assert any(s.endswith('/.local/bin') for s in p)\n"
             "assert os.environ['PYTHONDONTWRITEBYTECODE']=='1'\n"
             "assert os.environ['NVM_DIR']+'/versions/node/v20.10.0/bin' in p\n"
             "assert not any(s.endswith('/v20.9.0/bin') for s in p)\n"
             "print(json.dumps({'answer':'正确'}))", nil, YES, NO);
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
        while ((!done || completed < 13) && end.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        assert(done && completed == 13);
        NSLog(@"PASS 14 process cases including EPIPE, UTF-8, PATH, bytecode and cancellation");

        // Verify MPResolvePythonPath returns an executable regular file.
        NSString *resolvedPy = MPResolvePythonPath();
        assert(resolvedPy.length > 0 && access(resolvedPy.fileSystemRepresentation, X_OK) == 0);

        // Verify PYTHONPATH and PYTHONHOME are stripped from child environment.
        setenv("PYTHONPATH", "/tmp/macpulse_should_strip_pypath", 1);
        setenv("PYTHONHOME", "/tmp/macpulse_should_strip_pyhome", 1);
        __block BOOL envCleanDone = NO;
        MPLaunchJSONTask(python(@"import os,json\n"
                                "assert 'PYTHONPATH' not in os.environ\n"
                                "assert 'PYTHONHOME' not in os.environ\n"
                                "print(json.dumps({'answer':'clean'}))"),
                         nil, nil, ^(NSDictionary *obj, NSString *problem) {
            assert(!problem && [obj[@"answer"] isEqual:@"clean"]);
            envCleanDone = YES;
        });
        end = [NSDate dateWithTimeIntervalSinceNow:5];
        while (!envCleanDone && end.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        unsetenv("PYTHONPATH");
        unsetenv("PYTHONHOME");
        assert(envCleanDone);

        // Verify MPCancelJSONTask closes parent read FDs immediately even if an
        // orphaned grandchild inherits stdout/stderr, and terminates a process group.
        __block BOOL orphanDone = NO;
        __block BOOL readySeen = NO;
        NSTask *orphanTask = python(@"import json,os,subprocess,sys,time\n"
                                    "os.setpgrp()\n"
                                    "subprocess.Popen(['/bin/sleep','4'])\n"
                                    "sys.stdout.write(json.dumps({'event':'ready'})+'\\n')\n"
                                    "sys.stdout.flush()\n"
                                    "time.sleep(10)\n");
        CFAbsoluteTime cancelStarted = 0;
        MPLaunchJSONTask(orphanTask, nil, ^(NSDictionary *evt) {
            if ([evt[@"event"] isEqual:@"ready"]) readySeen = YES;
        }, ^(NSDictionary *obj, NSString *problem) {
            assert(!obj && problem.length);
            orphanDone = YES;
        });
        end = [NSDate dateWithTimeIntervalSinceNow:5];
        while (!readySeen && end.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        assert(readySeen);
        cancelStarted = CFAbsoluteTimeGetCurrent();
        MPCancelJSONTask(orphanTask);
        end = [NSDate dateWithTimeIntervalSinceNow:3];
        while (!orphanDone && end.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        double cancelElapsed = CFAbsoluteTimeGetCurrent() - cancelStarted;
        assert(orphanDone && cancelElapsed < 1.5);
        NSLog(@"PASS MPResolvePythonPath, PYTHONPATH/PYTHONHOME strip, MPCancelJSONTask pgrp+grandchild (%.3fs)", cancelElapsed);

        testCancelOwnership();
    }
    return 0;
}
