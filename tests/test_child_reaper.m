#import <Foundation/Foundation.h>
#import "MPChildReaper.h"
#include <poll.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

static void check(bool ok, const char *message) {
    if (!ok) { fprintf(stderr, "FAIL child reaper: %s\n", message); exit(1); }
}

static int child(int fd, const char *mode) {
    if (!strcmp(mode, "exit")) return 17;
    if (!strcmp(mode, "hold")) {
        /* The grandchild keeps the pipe open if only the leader gets killed. */
        signal(SIGTERM, SIG_IGN);
        pid_t descendant = fork();
        if (descendant < 0) return 2;
        if (descendant == 0) {
            alarm(10);
            for (;;) pause();
        }
    }
    alarm(10);
    if (write(fd, "R", 1) != 1) return 3;
    for (;;) pause();
}

static void exercise(char *exe, char *mode, unsigned graceMs) {
    int fds[2];
    check(pipe(fds) == 0, "pipe");
    char fdStr[24];
    snprintf(fdStr, sizeof fdStr, "%d", fds[1]);
    char *args[] = { exe, mode, fdStr, NULL };
    posix_spawnattr_t attr;
    check(posix_spawnattr_init(&attr) == 0, "attributes");
    sigset_t defSigs;
    sigemptyset(&defSigs);
    sigaddset(&defSigs, SIGTERM);
    posix_spawnattr_setsigdefault(&attr, &defSigs);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
    pid_t pid;
    int rc = posix_spawn(&pid, exe, NULL, &attr, args, environ);
    posix_spawnattr_destroy(&attr);
    close(fds[1]);
    check(rc == 0, "spawn");
    bool natural = !strcmp(mode, "exit");
    struct pollfd pfd = { fds[0], POLLIN, 0 };
    char c;
    check(poll(&pfd, 1, 10000) == 1, "child ready");
    check(read(fds[0], &c, 1) == (natural ? 0 : 1), "handshake");

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int status = -1;
    __weak NSObject *captured = nil;
    @autoreleasepool {
        NSObject *owned = [NSObject new];
        captured = owned;
        mp_reap_child_async(pid, graceMs, ^(int result) {
            (void)owned;
            status = result;
            dispatch_semaphore_signal(done);
        });
    }
    if (!strcmp(mode, "term")) {
        /* This signal is issued after the call, so a synchronous wait would fail. */
        check(kill(pid, SIGTERM) == 0, "signal delivery");
    }
    long wait = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    check(wait == 0 && status >= 0, "asynchronous completion");
    if (natural) check(WIFEXITED(status) && WEXITSTATUS(status) == 17, "early exit");
    else {
        int expected = !strcmp(mode, "term") ? SIGTERM : SIGKILL;
        check(WIFSIGNALED(status) && WTERMSIG(status) == expected, "termination status");
        check(poll(&pfd, 1, 1000) == 1 && read(fds[0], &c, 1) == 0, "entire group exited");
    }
    close(fds[0]);
    /* The watchdog must not keep the completion alive until the grace period ends. */
    for (int i = 0; captured && i < 200; ++i) usleep(5000);
    check(!captured, "completion released after the child exited");
    pid_t got = waitpid(pid, NULL, WNOHANG);
    check(got == -1 && errno == ECHILD, "no zombie");
}

int main(int argc, char **argv) {
    if (argc == 3) return child(atoi(argv[2]), argv[1]);
    signal(SIGTERM, SIG_IGN);
    exercise(argv[0], "exit", 60000);
    exercise(argv[0], "term", 60000);
    exercise(argv[0], "hold", 100);
    exercise(argv[0], "hold", 0);
    puts("PASS child reaper: early exit, SIGTERM default, group timeout, expired I/O deadline, no zombies, blocks freed on exit");
    return 0;
}
