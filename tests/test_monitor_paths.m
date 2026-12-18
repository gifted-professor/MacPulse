/* Exercise the private pipe and socket helpers with synthetic input only. */
#import <Foundation/Foundation.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

extern NSDictionary *MPTestReadCredentials(char *const argv[], unsigned timeoutSeconds);
extern BOOL MPTestPrepareSSHDir(NSString *home);
extern NSString *MPTestControlPath(NSString *home);

static void check(BOOL ok, const char *label) {
    if (!ok) { fprintf(stderr, "FAIL monitor paths: %s\n", label); exit(1); }
}

static NSDictionary *readFixture(char *script, unsigned timeoutSeconds) {
    char *args[] = { "/bin/sh", "-c", script, NULL };
    return MPTestReadCredentials(args, timeoutSeconds);
}

static void testSSH(NSString *base) {
    NSString *home = [base stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    check(mkdir(home.fileSystemRepresentation, 0700) == 0, "test home");
    check(MPTestPrepareSSHDir(home), "fresh SSH directory");
    NSString *cache = [home stringByAppendingPathComponent:@".cache"];
    NSString *app = [cache stringByAppendingPathComponent:@"macpulse"];
    NSString *dir = [app stringByAppendingPathComponent:@"ssh"];
    check(chmod(cache.fileSystemRepresentation, 0755) == 0 &&
          chmod(app.fileSystemRepresentation, 0755) == 0 &&
          chmod(dir.fileSystemRepresentation, 0755) == 0, "fixture permissions");
    check(MPTestPrepareSSHDir(home), "0755 parents");
    struct stat st;
    check(lstat(dir.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode) &&
          (st.st_mode & 0777) == 0700, "SSH permissions tightened");
    NSString *alias = [home stringByAppendingPathComponent:@"alias"];
    NSString *link = [alias stringByAppendingPathComponent:@".cache"];
    check(mkdir(alias.fileSystemRepresentation, 0700) == 0 &&
          symlink(cache.fileSystemRepresentation, link.fileSystemRepresentation) == 0, "fixture symlink");
    check(!MPTestPrepareSSHDir(alias), "symlink blocked");
    NSString *normal = @"/Users/test-user-example";
    NSString *pattern = MPTestControlPath(normal);
    check([pattern isEqualToString:[normal stringByAppendingString:@"/.cache/macpulse/ssh/cm-%C"]],
          "ControlMaster pattern");
    NSString *longHome = [normal stringByAppendingString:@"超长用户名"];
    check(MPTestControlPath(longHome) == nil, "overlong UTF-8 socket blocked");
    puts("PASS SSH control path: 0755 parents, 0700 socket directory, symlink and length guards");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        check(argc == 2, "output directory required");
        signal(SIGTERM, SIG_IGN);
        NSDictionary *result = readFixture("echo '{\"field\":\"fixture value\"}'", 5);
        check([result[@"field"] isEqualToString:@"fixture value"], "valid JSON");
        check(!readFixture("echo '{}'; exit 7", 5), "nonzero exit");
        check(!readFixture("echo 'not JSON'", 5), "malformed output");
        check(!readFixture("echo '{}'; exec /bin/sleep 10", 1), "timeout");
        puts("PASS Keychain subprocess fixture: valid, nonzero, malformed, timeout");
        testSSH([NSString stringWithUTF8String:argv[1]]);
    }
    return 0;
}
