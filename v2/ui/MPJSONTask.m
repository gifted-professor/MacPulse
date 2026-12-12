#import "MPJSONTask.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

static const NSUInteger kLineLimit = 8 * 1024 * 1024;

/* Keep draining even after a parse error. A child may be blocked on either
 * pipe, and process termination does not imply we have read its final line. */
static BOOL MPDrain(NSFileHandle *handle, void (^consume)(const char *, NSUInteger)) {
    char buffer[16384];
    for (;;) {
        ssize_t n = read(handle.fileDescriptor, buffer, sizeof buffer);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return n == 0;
        @autoreleasepool { consume(buffer, (NSUInteger)n); }
    }
}

void MPLaunchJSONTask(NSTask *task, NSDictionary *snapshot,
                      void (^event)(NSDictionary *message),
                      void (^finish)(NSDictionary *result, NSString *problem)) {
    NSPipe *out = [NSPipe pipe], *err = [NSPipe pipe];
    NSPipe *input = snapshot ? [NSPipe pipe] : nil;
    task.standardInput = input ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = out;
    task.standardError = err;
    NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
    env[@"PATH"] = @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    env[@"PYTHONUNBUFFERED"] = @"1";
    env[@"PYTHONDONTWRITEBYTECODE"] = @"1";
    task.environment = env;
    NSError *launch = nil;
    if (![task launchAndReturnError:&launch]) {
        dispatch_async(dispatch_get_main_queue(), ^{ finish(nil, launch.localizedDescription ?: @"无法启动"); });
        return;
    }
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __block NSDictionary *result = nil;
    __block NSString *protocolError = nil, *diagnostic = nil, *inputError = nil;
    if (input) dispatch_group_async(group, queue, ^{
        @autoreleasepool {
            NSFileHandle *writer = input.fileHandleForWriting;
            fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1);
            NSError *error = nil;
            NSData *data = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:&error];
            if (!data || ![writer writeData:data error:&error])
                inputError = error.localizedDescription ?: @"无法传递当前扫描结果";
            [writer closeAndReturnError:NULL];
        }
    });
    dispatch_group_async(group, queue, ^{
        NSMutableData *text = [NSMutableData data];
        MPDrain(err.fileHandleForReading, ^(const char *b, NSUInteger len) {
            [text appendBytes:b length:MIN(len, 4096 - text.length)];
        });
        diagnostic = [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
    });
    dispatch_group_async(group, queue, ^{
        NSMutableData *line = [NSMutableData data];
        void (^decode)(void) = ^{
            if (!line.length || protocolError) return;
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
            [line setLength:0];
            if (![obj isKindOfClass:NSDictionary.class] || result) {
                protocolError = @"扫描引擎返回了无效或重复的数据";
                return;
            }
            NSString *kind = obj[@"event"];
            if (!kind || [kind isEqual:@"result"]) {
                NSDictionary *payload = kind ? obj[@"data"] : obj;
                if ([payload isKindOfClass:NSDictionary.class]) result = payload;
                else protocolError = @"结果格式错误";
            } else if (event) {
                dispatch_async(dispatch_get_main_queue(), ^{ event(obj); });
            }
        };
        BOOL ok = MPDrain(out.fileHandleForReading, ^(const char *b, NSUInteger len) {
            while (len && !protocolError) {
                const char *end = memchr(b, '\n', len);
                NSUInteger part = end ? (NSUInteger)(end - b) : len;
                if (line.length + part > kLineLimit) {
                    protocolError = @"引擎返回的单条数据过大";
                    break;
                }
                [line appendBytes:b length:part];
                if (!end) break;
                decode();
                len -= part + 1;
                b = end + 1;
            }
        });
        if (!ok) protocolError = @"读取扫描引擎输出失败";
        decode();  // tolerate final JSON without a newline
    });
    dispatch_group_async(group, queue, ^{ [task waitUntilExit]; });
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        NSString *problem = inputError ?: protocolError;
        if (!problem && (task.terminationStatus != 0 || !result)) {
            NSString *detail = result[@"error"];
            if (![detail isKindOfClass:NSString.class] || !detail.length) detail = diagnostic;
            problem = detail.length ? [detail substringToIndex:MIN(detail.length, 240)] : @"引擎未返回完整结果";
        }
        finish(result, problem);
    });
}
