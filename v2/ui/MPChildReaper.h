/* The caller transfers exclusive waitpid ownership of its POSIX_SPAWN_SETPGROUP
 * child. No monitor worker waits for process cleanup.
 * Never pass the PID of an NSTask: NSTask reaps its own child. */
#pragma once
#include <dispatch/dispatch.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <sys/wait.h>

static inline void mp_reap_child_async(pid_t pid, unsigned graceMs,
                                       void (^completion)(int status)) {
    if (pid <= 1) return;
    /* Serialize the exit notification and watchdog. Once reaped, a PID may
     * already refer to a different process when the watchdog runs. */
    dispatch_queue_t queue = dispatch_queue_create("com.giftedprofessor.macpulse.reap",
                                                   DISPATCH_QUEUE_SERIAL);
    dispatch_source_t proc = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC,
                                                    (uintptr_t)pid, DISPATCH_PROC_EXIT, queue);
    dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    __block bool finished = false;
    void (^reap)(int) = ^(int flags) {
        if (finished) return;
        int status = 0;
        pid_t result;
        do { result = waitpid(pid, &status, flags); } while (result < 0 && errno == EINTR);
        if (result == 0) return;
        finished = true;
        /* Cancelling both sources drops their blocks, so an early exit frees the
         * queue and whatever completion captured without waiting for graceMs. */
        if (proc) dispatch_source_cancel(proc);
        dispatch_source_cancel(watchdog);
        if (completion) completion(result == pid ? status : -1);
    };

    /* With an expired I/O deadline, descendants may still hold the pipe even
     * if the leader has exited. Signal the group before releasing its PID. */
    if (!graceMs) kill(-pid, SIGKILL);
    /* Also covers failure to register or a child that exited before registration. */
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, (int64_t)graceMs * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(watchdog, ^{
        if (finished) return;
        if (graceMs) kill(-pid, SIGKILL);
        reap(0);
    });
    dispatch_activate(watchdog);
    if (proc) {
        /* Close the race between posix_spawn and kernel registration once. */
        dispatch_source_set_registration_handler(proc, ^{ reap(WNOHANG); });
        dispatch_source_set_event_handler(proc, ^{ reap(0); });
        dispatch_activate(proc);
    }
}
