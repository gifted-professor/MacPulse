/* MacPulse --preflight: verdicts, arguments and the exit codes and launch time
 * of the built program. Usage: test_preflight <MacPulse executable> */
#include "mp_core.h"
#include <fcntl.h>
#include <math.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "FAIL preflight line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)

static char text[512];
#define RUN(...) run((const char *const[]){ "MacPulse", "--preflight", __VA_ARGS__, NULL })
static int run(const char *const *argv) {
    int argc = 0;
    while (argv[argc]) ++argc;
    memset(text, 'x', sizeof(text));
    int code = mp_preflight(argc, argv, text, sizeof(text));
    REQUIRE(text[strlen(text) - 1] == '}' && strlen(text) < 400);
    return code;
}

static void test_judge(void) {
    mp_preflight_t p = { .free_bytes = 20, .min_free_bytes = 20, .swap_used_bytes = 35, .ram_bytes = 100, .max_swap_ratio = 0.35 };
    REQUIRE(mp_preflight_judge(&p) == MP_PREFLIGHT_OK && !p.low_space && !p.high_swap);   /* both limits are inclusive */
    p.free_bytes = 19;
    REQUIRE(mp_preflight_judge(&p) == MP_PREFLIGHT_BLOCKED && p.low_space && !p.high_swap);
    p.free_bytes = 20;
    p.swap_used_bytes = 36;
    REQUIRE(mp_preflight_judge(&p) == MP_PREFLIGHT_BLOCKED && !p.low_space && p.high_swap);
    p.free_bytes = 0;
    REQUIRE(mp_preflight_judge(&p) == MP_PREFLIGHT_BLOCKED && p.low_space && p.high_swap);
    puts("PASS preflight verdicts at, below and above both limits");
}

static void test_arguments(void) {
    /* Limits that this machine meets whatever its state. */
    REQUIRE(RUN("--min-free-gb", "0", "--max-swap-ratio", "1000000", "--json") == MP_PREFLIGHT_OK);
    const char *keys[] = { "\"ok\":true", "\"free_bytes\":", "\"min_free_bytes\":0", "\"swap_used_bytes\":", "\"ram_bytes\":",
                           "\"swap_ratio\":", "\"max_swap_ratio\":1000000.0", "\"reasons\":[]" };
    for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); ++i) REQUIRE(strstr(text, keys[i]));
    struct statfs fs;
    REQUIRE(statfs("/", &fs) == 0);
    double expected = (double)fs.f_bavail * fs.f_bsize, seen = strtod(strstr(text, "free_bytes\":") + 12, NULL);
    REQUIRE(fabs(expected - seen) < 2e9);      /* strictly f_bavail, other programs keep writing */
    uint64_t ram = 0;
    size_t size = sizeof(ram);
    REQUIRE(sysctlbyname("hw.memsize", &ram, &size, NULL, 0) == 0);
    REQUIRE(strtoull(strstr(text, "ram_bytes\":") + 11, NULL, 10) == ram);

    REQUIRE(RUN("--min-free-gb", "900000000", "--max-swap-ratio", "1000000") == MP_PREFLIGHT_BLOCKED);
    REQUIRE(strstr(text, "\"ok\":false") && strstr(text, "\"reasons\":[\"low_free_space\"]"));
    REQUIRE(strstr(text, "\"min_free_bytes\":900000000000000000"));

    const char *defaults[] = { "MacPulse", "--preflight", NULL };
    REQUIRE(run(defaults) != MP_PREFLIGHT_ERROR);
    REQUIRE(strstr(text, "\"min_free_bytes\":20000000000,") && strstr(text, "\"max_swap_ratio\":0.350000"));

    REQUIRE(RUN("--volume", "/nonexistent/volume") == MP_PREFLIGHT_ERROR && strstr(text, "volume_unavailable"));
    const char *bad[] = { "", "nan", "inf", "-1", "2x", "1e99", "--json" };
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); ++i) {
        REQUIRE(RUN("--min-free-gb", bad[i]) == MP_PREFLIGHT_ERROR && strstr(text, "invalid_argument"));
        REQUIRE(RUN("--max-swap-ratio", bad[i]) == MP_PREFLIGHT_ERROR);
        REQUIRE(RUN("--volume", bad[i]) == MP_PREFLIGHT_ERROR);
    }
    REQUIRE(RUN("--min-free-gb") == MP_PREFLIGHT_ERROR);
    REQUIRE(RUN("--volume") == MP_PREFLIGHT_ERROR);
    REQUIRE(RUN("--min-fre-gb", "1") == MP_PREFLIGHT_ERROR);
    /* A quote in the path must never reach the JSON. */
    REQUIRE(RUN("--volume", "/no\"such") == MP_PREFLIGHT_ERROR && !strstr(text, "such"));

    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (int i = 0; i < 200; ++i) (void)run(defaults);
    double each = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 200 / 1e6;
    REQUIRE(each < 2.0);
    printf("PASS preflight arguments, strict f_bavail, JSON fields, %.4f ms per check\n", each);
}

static int launch(const char *binary, const char *const *extra, double *ms) {
    const char *argv[8] = { binary, "--preflight" };
    for (int i = 0; extra[i]; ++i) argv[i + 2] = extra[i];
    posix_spawn_file_actions_t files;
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid;
    int status;
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    REQUIRE(posix_spawn(&pid, binary, &files, NULL, (char *const *)argv, environ) == 0);
    REQUIRE(waitpid(pid, &status, 0) == pid && WIFEXITED(status));
    if (ms) *ms = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e6;
    posix_spawn_file_actions_destroy(&files);
    return WEXITSTATUS(status);
}

static int ascending(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static void test_program(const char *binary) {
    const char *pass[] = { "--min-free-gb", "0", "--max-swap-ratio", "1000000", NULL };
    const char *blocked[] = { "--min-free-gb", "900000000", "--json", NULL };
    const char *missing[] = { "--volume", "/nonexistent/volume", NULL }, *unknown[] = { "--what", NULL };
    REQUIRE(launch(binary, pass, NULL) == 0);
    REQUIRE(launch(binary, blocked, NULL) == 2);
    REQUIRE(launch(binary, missing, NULL) == 1 && launch(binary, unknown, NULL) == 1);
    /* Whole process, from spawn to exit. Other programs can slow down one
     * round, so the best median of five rounds counts. */
    double best = INFINITY, fastest = INFINITY;
    for (int round = 0; round < 5 && best >= 2.0; ++round) {
        double ms[21];
        for (int i = 0; i < 21; ++i) REQUIRE(launch(binary, pass, &ms[i]) == 0);
        qsort(ms, 21, sizeof(*ms), ascending);
        best = fmin(best, ms[10]);
        fastest = fmin(fastest, ms[0]);
    }
    printf("preflight process launch to exit: median %.2f ms, fastest %.2f ms\n", best, fastest);
    REQUIRE(best < 5.0);
    puts("PASS MacPulse --preflight exit codes 0 / 2 / 1, under 5 ms");
}

int main(int argc, char **argv) {
    REQUIRE(argc == 2);
    test_judge();
    test_arguments();
    test_program(argv[1]);
    return 0;
}
