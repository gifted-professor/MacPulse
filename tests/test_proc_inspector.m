/* Process drawer back end and SMB mount projection. Only signals children that
 * this test itself started. */
#import <Foundation/Foundation.h>
#import "MPNetVolumes.h"
#import "MPPolicyFile.h"
#import "MPProcInspector.h"
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "FAIL proc inspector line %d: %s\n", __LINE__, #expr); exit(1); } } while (0)

/* ---- ps ---- */
static void test_parse(void) {
    mp_ps_row_t r;
    REQUIRE(mp_ps_parse_line("  448     1    88  25.8 281184 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer\n", &r));
    REQUIRE(r.pid == 448 && r.ppid == 1 && r.uid == 88 && r.cpu_pct > 25.7f && r.rss_bytes == 281184ull * 1024);
    char name[64];
    mp_ps_display_name(r.command, name, sizeof(name));
    REQUIRE(!strcmp(name, "WindowServer"));

    REQUIRE(mp_ps_parse_line("29697 29200 501 103.6 642672 /Applications/My App.app/Contents/MacOS/My Helper (Renderer)  \n", &r));
    REQUIRE(!strcmp(r.command, "/Applications/My App.app/Contents/MacOS/My Helper (Renderer)"));
    mp_ps_display_name(r.command, name, sizeof(name));
    REQUIRE(!strcmp(name, "My Helper (Renderer)") && r.cpu_pct > 103 && r.ppid == 29200);

    REQUIRE(mp_ps_parse_line("1 0 4294967294 0.0 0 x\n", &r) && r.uid == (uid_t)-2);
    const char *bad[] = { "", "\n", "1 2 3 4 5\n", "1 2 3 4 5   \n", "a 2 3 4 5 x\n", "1 2 3 nan 5 x\n", "1 2 3 inf 5 x\n",
                          "-1 2 3 4 5 x\n", "0 2 3 4 5 x\n", "1 2 3 -4 5 x\n", "1 2 3 4,5 6 x\n", "99999999999 2 3 4 5 x\n" };
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); ++i) REQUIRE(!mp_ps_parse_line(bad[i], &r));

    /* A rewritten title can carry arguments: only its first word is a name. */
    mp_ps_display_name("ssh: /Users/x/.ssh/cm-82b0 [mux]", name, sizeof(name));
    REQUIRE(!strcmp(name, "ssh"));
    mp_ps_display_name("worker --key=abc", name, sizeof(name));
    REQUIRE(!strcmp(name, "worker"));
    mp_ps_display_name("/usr/bin/a\033[31mb", name, sizeof(name));
    REQUIRE(!strcmp(name, "a?[31mb"));
    char tiny[6];
    mp_ps_display_name("/x/内存内存", tiny, sizeof(tiny));
    REQUIRE([NSString stringWithUTF8String:tiny] && strlen(tiny) == 3);

    char line[1200] = "7 1 0 2.5 10 /";
    memset(line + strlen(line), 'd', 900);
    strlcat(line, "/tail name\n", sizeof(line));
    REQUIRE(mp_ps_parse_line(line, &r) && strlen(r.command) == sizeof(r.command) - 1);
    REQUIRE(!strcmp(strrchr(r.command, '/'), "/tail name"));
    /* The shortened path is still a path, so the name is the last component and
     * not the first word of whatever the cut left over. */
    mp_ps_display_name(r.command, name, sizeof(name));
    REQUIRE(r.command[0] == '/' && !strcmp(name, "tail name"));
    for (int shift = 0; shift < 4; ++shift) {        /* the cut falls on every byte of a character */
        strlcpy(line, "7 1 0 2.5 10 /", sizeof(line));
        for (int i = 0; i < shift; ++i) strlcat(line, "x", sizeof(line));
        for (int i = 0; i < 100; ++i) strlcat(line, "内 存", sizeof(line));
        strlcat(line, "/转码 工具\n", sizeof(line));
        REQUIRE(mp_ps_parse_line(line, &r) && r.command[0] == '/' && [NSString stringWithUTF8String:r.command]);
        mp_ps_display_name(r.command, name, sizeof(name));
        REQUIRE(!strcmp(name, "转码 工具"));
        /* One component longer than the field: its beginning counts. */
        strlcpy(line, "7 1 0 2.5 10 /a/b/", sizeof(line));
        for (int i = 0; i < shift; ++i) strlcat(line, "x", sizeof(line));
        for (int i = 0; i < 100; ++i) strlcat(line, "长", sizeof(line));
        REQUIRE(mp_ps_parse_line(line, &r) && [NSString stringWithUTF8String:r.command] && strlen(r.command) < sizeof(r.command));
        mp_ps_display_name(r.command, name, sizeof(name));
        REQUIRE(!strncmp(name, &"xxx长"[3 - shift], (size_t)shift + 3));
    }
    strlcpy(line, "7 1 0 2.5 10 worker --key=", sizeof(line));
    for (int i = 0; i < 400; ++i) strlcat(line, "k", sizeof(line));
    REQUIRE(mp_ps_parse_line(line, &r));
    mp_ps_display_name(r.command, name, sizeof(name));
    REQUIRE(!strcmp(name, "worker"));                /* a long title keeps its first word */
    puts("PASS ps columns, comm with spaces and brackets, overlong paths, malformed rows, titles with arguments");
}

typedef struct { unsigned rows, self; bool spaced, after; } seen_t;
static void record(const mp_ps_row_t *row, void *context) {
    seen_t *s = context;
    ++s->rows;
    if (row->pid == getpid()) ++s->self;
    if (row->pid == 11 && !strcmp(row->command, "/A B/c d (e)")) s->spaced = true;
    if (row->pid == 13 && !strcmp(row->command, "/after")) s->after = true;
}

static void no_children_left(void) {
    /* The reaper is asynchronous. Every child must be gone, none a zombie. */
    for (int i = 0; i < 300; ++i) {
        siginfo_t info = {0};
        if (waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT) < 0 && errno == ECHILD) return;
        usleep(10000);
    }
    REQUIRE(!"child not reaped");
}

static void test_stream(void) {
    seen_t s = {0};
    const char *script = "printf '11 1 0 2.0 5 /A B/c d (e)\\n12 1 0 9.0 5 /'; head -c 3000 /dev/zero | tr '\\0' z; "
                         "printf ' 14 1 0 9 9 /forged\\n13 1 0 1.0 5 /after\\n15 1 0 1.0 5 /no-newline'";
    const char *const ok[] = { "/bin/sh", "-c", script, NULL };
    REQUIRE(mp_ps_stream(ok, 5000, record, &s));
    /* A 3000-byte line is one row. Its tail is not parsed as another one. */
    REQUIRE(s.rows == 4 && s.spaced && s.after);

    const char *const environment[] = { "/usr/bin/awk", "BEGIN{n=0; for(k in ENVIRON) n++; "
        "print 11,1,0,2.0,5,(ENVIRON[\"LC_ALL\"]==\"C\" && ENVIRON[\"PATH\"]==\"/usr/bin:/bin\" && !ENVIRON[\"MP_LEAK\"]) ? \"/A B/c d (e)\" : \"bad\"}", NULL };
    setenv("MP_LEAK", "1", 1);
    s = (seen_t){0};
    REQUIRE(mp_ps_stream(environment, 5000, record, &s) && s.rows == 1 && s.spaced);

    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    const char *const hang[] = { "/bin/sh", "-c", "printf '11 1 0 2.0 5 /A B/c d (e)\\n12 1 0'; sleep 30 & sleep 30", NULL };
    s = (seen_t){0};
    REQUIRE(!mp_ps_stream(hang, 300, record, &s) && s.rows <= 1);
    uint64_t ms = (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1000000;
    REQUIRE(ms >= 290 && ms < 3000);

    const char *const missing[] = { "/nonexistent/ps", NULL };
    REQUIRE(!mp_ps_stream(missing, 300, record, &s));

    s = (seen_t){0};
    REQUIRE(mp_ps_snapshot(record, &s) && s.rows > 20 && s.self == 1);
    no_children_left();
    printf("PASS ps stream: LC_ALL/PATH only, overlong line, %llu ms timeout kill, no zombies, live rows=%u\n", ms, s.rows);
}

/* ---- ranking ---- */
static mp_proc_item_t item(pid_t pid, const char *name, float cpu, uint64_t mem, bool system) {
    mp_proc_item_t i = { .pid = pid, .start_abstime = system ? 0 : (uint64_t)pid * 10, .cpu_pct = cpu, .mem_bytes = mem, .system = system };
    strlcpy(i.name, name, sizeof(i.name));
    return i;
}

static void test_families(void) {
    const char *pairs[][2] = { { "Google Chrome Helper (Renderer)", "Google Chrome Helper" },
        { "Google Chrome Helper", "Google Chrome Helper" }, { "Chrome Helper (Plugin) (GPU)", "Chrome Helper (Plugin)" },
        { "An App With A Long Name (Render", "An App With A Long Name" }, { "x (beta", "x (beta" },
        { " (odd)", " (odd)" }, { "ffmpeg", "ffmpeg" }, { "", "" } };
    char name[64];
    for (size_t i = 0; i < sizeof(pairs) / sizeof(*pairs); ++i) {
        mp_proc_family_name(pairs[i][0], name, sizeof(name));
        REQUIRE(!strcmp(name, pairs[i][1]));
    }

    mp_roster_t *r = mp_roster_create();
    REQUIRE(r);
    mp_proc_item_t in[] = {
        item(1, "ffmpeg", 90, 10, false), item(2, "ffmpeg", 95, 20, false), item(3, "ffmpeg", 80, 70, false), item(4, "ffmpeg", 85, 5, false),
        item(5, "Chrome Helper (Renderer)", 30, 900, false), item(6, "Chrome Helper (GPU)", 10, 100, false),
        item(7, "WindowServer", 60, 5000, true), item(8, "mds_stores", 200, 5000, true), item(9, "ffmpeg", 1, 1, true),
    };
    for (size_t i = 0; i < sizeof(in) / sizeof(*in); ++i) mp_roster_add(r, &in[i]);
    mp_proc_board_t b;
    mp_roster_finish(r, &b);
    REQUIRE(b.cpu_count == 5 && b.cpu[0].pid == 8 && b.cpu[0].system && b.cpu[1].pid == 2 && b.cpu[1].count == 1);
    REQUIRE(b.mem_count == 5 && b.mem[0].pid == 5 && b.mem[1].pid == 6);
    for (uint32_t i = 0; i < b.mem_count; ++i) REQUIRE(!b.mem[i].system);
    const mp_proc_item_t *f = &b.cpu_family[0];
    REQUIRE(!strcmp(f->name, "ffmpeg") && f->count == 4 && f->cpu_pct == 350 && f->pid == 2 && f->start_abstime == 20 && !f->system);
    REQUIRE(b.cpu_family_count == 5 && b.cpu_family[1].pid == 8 && b.cpu_family[4].system && b.cpu_family[4].count == 1);
    REQUIRE(b.mem_family_count == 2 && b.mem_family[0].count == 2 && b.mem_family[0].mem_bytes == 1000 && b.mem_family[0].pid == 5);
    REQUIRE(!strcmp(b.mem_family[1].name, "ffmpeg") && b.mem_family[1].pid == 3 && b.mem_family[1].start_abstime == 30);

    mp_roster_reset(r);
    for (int i = 0; i < 4000; ++i) {
        char unique[64];
        snprintf(unique, sizeof(unique), "proc-%d", i);
        mp_proc_item_t one = item(i + 2, unique, (float)i, (uint64_t)i, false);
        mp_roster_add(r, &one);
    }
    mp_roster_finish(r, &b);
    REQUIRE(b.cpu[0].cpu_pct == 3999 && b.cpu_family_count == 5);  /* bounded table, exact singles */

    mp_engine_t *e = calloc(1, sizeof(*e));
    REQUIRE(e && mp_engine_init(e) == 0);
    mp_tick(e, MP_SAMPLE_PROCS);
    usleep(250000);
    mp_tick(e, MP_SAMPLE_CPU_MEM | MP_SAMPLE_PROCS);
    mp_proc_collect(e, r, false, &b);
    REQUIRE(!b.system_sampled && b.cpu_count == 5 && b.mem[0].mem_bytes == e->top_mem[0].mem_bytes);
    REQUIRE(b.mem[0].pid == e->top_mem[0].pid && b.self_uid_cpu_pct == e->self_uid_cpu_pct);
    mp_proc_collect(e, r, true, &b);
    REQUIRE(b.system_sampled);
    for (uint32_t i = 0; i < b.cpu_count; ++i) REQUIRE(!b.cpu[i].system || (b.cpu[i].cpu_pct >= 1 && !b.cpu[i].start_abstime));
    mp_engine_destroy(e);
    free(e);
    mp_roster_free(r);
    puts("PASS families ffmpeg x4, helper brackets, [系统] kept apart and out of memory ranking, bounded table");
}

/* ---- KERN_PROCARGS2 ---- */
static size_t block(char *out, int argc, const char *exec, const char *const args[], const char *const env[]) {
    char *p = out;
    memcpy(p, &argc, sizeof(argc));
    p += sizeof(argc);
    p = stpcpy(p, exec) + 1;
    for (int i = 0; i < 5; ++i) *p++ = '\0';
    for (int i = 0; args[i]; ++i) p = stpcpy(p, args[i]) + 1;
    for (int i = 0; env && env[i]; ++i) p = stpcpy(p, env[i]) + 1;
    return (size_t)(p - out);
}

static void expect(const char *const args[], const char *script) {
    char raw[4096], out[64] = "stale";
    int argc = 0;
    while (args[argc]) ++argc;
    const char *const env[] = { "LEAK=/tmp/environment.py", "/tmp/environment.py", NULL };
    char program[64];
    snprintf(program, sizeof(program), "/opt/bin/%s", args[0]);
    size_t len = block(raw, argc, program, args, env);
    bool found = mp_script_from_procargs(raw, len, out, sizeof(out));
    if (found != (script != NULL) || strcmp(out, script ?: "")) {
        fprintf(stderr, "FAIL script: expected %s, got %s\n", script ?: "none", out);
        exit(1);
    }
}
#define ARGS(...) (const char *const[]){ __VA_ARGS__, NULL }

static void test_script(void) {
    expect(ARGS("python3", "/Users/x/work/render 1/batch.py", "--token", "sk-live-1"), "batch.py");
    expect(ARGS("node", "--max-old-space-size=8192", "--inspect=1.js", "./server.mjs"), "server.mjs");
    expect(ARGS("bash", "deploy.SH"), "deploy.SH");
    expect(ARGS("tsx", "main.ts", "other.js"), "main.ts");
    expect(ARGS("node", "/opt/a.js"), "a.js");
    expect(ARGS("python3", "/Users/x/脚本/转码.py"), "转码.py");
    const char *const suffixes[] = { "a.cjs", "a.mts", "a.zsh", "a.rb", "a.pl" };
    for (size_t i = 0; i < sizeof(suffixes) / sizeof(*suffixes); ++i) expect(ARGS("node", suffixes[i]), suffixes[i]);
    /* The value of an option is not what runs. */
    expect(ARGS("node", "-r", "hook.js", "--loader", "ts.mjs", "--import", "./reg.js", "app.js"), "app.js");
    expect(ARGS("node", "--require", "hook.js", "--require=b.js", "serve"), NULL);
    expect(ARGS("python3", "-W", "ignore.py", "-X", "dev.py", "-Wonce", "main.py"), "main.py");
    expect(ARGS("python3", "-uW", "ignore.py", "main.py"), "main.py");
    expect(ARGS("bash", "--rcfile", "rc.sh", "-euo", "pipefail", "run.sh"), "run.sh");
    expect(ARGS("bash", "-e", "deploy.sh"), "deploy.sh");             /* errexit, not inline code */
    expect(ARGS("ruby", "-r", "set.rb", "job.rb"), "job.rb");
    expect(ARGS("deno", "run", "-r", "main.ts"), "main.ts");          /* --reload takes no value */
    /* Modules, and everything behind them is theirs. */
    expect(ARGS("python3", "-m", "http.server", "x.py"), "http.server");
    expect(ARGS("python3", "-um", "pytest", "tests/a.py"), "pytest");
    expect(ARGS("python3", "-mvenv"), "venv");
    expect(ARGS("python3", "-m"), NULL);
    expect(ARGS("python3", "-m", "a b; c"), NULL);
    expect(ARGS("python3", "-m", "print_token"), NULL);
    /* Inline programs end the search, also inside a cluster. */
    expect(ARGS("python3", "-c", "import x", "args.py"), NULL);
    expect(ARGS("python3", "-Bc", "x.py", "args.py"), NULL);
    expect(ARGS("node", "-e", "1", "args.js"), NULL);
    expect(ARGS("node", "-p", "1", "args.js"), NULL);
    expect(ARGS("node", "--eval", "1", "args.js"), NULL);
    expect(ARGS("node", "--eval=1", "args.js"), NULL);
    expect(ARGS("zsh", "-lc", "x", "args.sh"), NULL);
    expect(ARGS("perl", "-ne", "x", "args.pl"), NULL);
    expect(ARGS("python3", "-", "args.py"), NULL);
    expect(ARGS("node", "--", "-odd.js"), "-odd.js");
    /* Programs that open a script instead of running it. */
    expect(ARGS("vim", "notes.py"), NULL);
    expect(ARGS("rg", "x", "main.ts"), NULL);
    expect(ARGS("git", "diff", "a.js"), NULL);
    /* No script argument: the walk ends at argc and the environment stays unread. */
    expect(ARGS("python3"), NULL);
    expect(ARGS("python3", "-u", "data.json"), NULL);
    expect(ARGS("run.py"), NULL);                                    /* argv[0] is the program */
    /* Inline code, URLs and flag values that merely end like a script. */
    expect(ARGS("bash", "-c", "API_KEY=sk-1 python run.py"), NULL);
    expect(ARGS("bash", "-c", "run.py"), NULL);
    expect(ARGS("sh", "curl https://u:p@host/x.sh"), NULL);
    expect(ARGS("node", "https://host/x?key=abc.js"), NULL);
    expect(ARGS("python3", "A=1;b.py"), NULL);
    expect(ARGS("python3", ".py"), NULL);
    /* Sensitive paths are dropped, the next script still counts. */
    expect(ARGS("python3", "/Users/x/.ssh/agent.py"), NULL);
    expect(ARGS("python3", "/srv/credentials/load.py", "work.py"), "work.py");
    expect(ARGS("python3", "print_token.py"), NULL);
    char longest[80] = "";
    memset(longest, 'a', 70);
    strlcat(longest, ".py", sizeof(longest));
    expect(ARGS("python3", longest), NULL);

    char raw[512], out[64];
    const char *const two[] = { "python3", "job.py", NULL };
    size_t len = block(raw, 2, "/usr/bin/python3", two, NULL);
    int lies[] = { 0, -1, 1, INT32_MIN };
    for (size_t i = 0; i < sizeof(lies) / sizeof(*lies); ++i) {
        memcpy(raw, &lies[i], sizeof(int));
        REQUIRE(!mp_script_from_procargs(raw, len, out, sizeof(out)));
    }
    int many = INT32_MAX;       /* an absurd argc is still bounded by the block */
    memcpy(raw, &many, sizeof(int));
    const char *const plain[] = { "python3", "job", NULL };
    len = block(raw, 2, "/usr/bin/python3", plain, NULL);
    memcpy(raw, &many, sizeof(int));
    REQUIRE(!mp_script_from_procargs(raw, len, out, sizeof(out)));
    /* Every truncation, on an exact-size heap copy so ASan sees any overrun. */
    len = block(raw, 2, "/usr/bin/python3", two, NULL);
    for (size_t n = 0; n < len; ++n) {
        char *copy = malloc(n ? n : 1);
        REQUIRE(copy);
        memcpy(copy, raw, n);
        REQUIRE(!mp_script_from_procargs(copy, n, out, sizeof(out)));
        free(copy);
    }
    REQUIRE(mp_script_from_procargs(raw, len, out, sizeof(out)) && !strcmp(out, "job.py"));
    puts("PASS KERN_PROCARGS2 base name only, bounded by argc, option values/inline code/sensitive paths dropped, -m modules, interpreters only");
}

/* ---- actions ---- */
static pid_t launch(const char *path, const char *const argv[], uint64_t *start) {
    pid_t pid = 0;
    char *const env[] = { "SECRET_FILE=/tmp/environment.py", NULL };
    REQUIRE(posix_spawn(&pid, path, NULL, NULL, (char *const *)argv, env) == 0);
    struct rusage_info_v6 usage;
    for (int i = 0; i < 200; ++i) {
        char now[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&usage) == 0 &&
            proc_pidpath(pid, now, sizeof(now)) > 0 && !strcmp(now, path)) break;
        usleep(5000);
    }
    *start = usage.ri_proc_start_abstime;
    return pid;
}

static void test_actions(const char *home) {
    const char *protected[] = { "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", "/usr/libexec/rapportd",
        "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", "/usr/sbin/cfprefsd", "/opt/x/loginwindow", "/x/BIRD",
        "/Applications/MacPulse.app/Contents/MacOS/MacPulse", "/tmp/build/MacPulse.app/Contents/Helpers/mp_indexer",
        "/x/WindowServer", "", "relative", "/x/" };
    for (size_t i = 0; i < sizeof(protected) / sizeof(*protected); ++i) REQUIRE(mp_proc_path_protected(protected[i]));
    REQUIRE(mp_proc_path_protected(NULL));
    const char *allowed[] = { "/opt/homebrew/bin/ffmpeg", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/usr/bin/python3", "/System/Applications/Music.app/Contents/MacOS/Music", "/Users/x/Dockyard" };
    for (size_t i = 0; i < sizeof(allowed) / sizeof(*allowed); ++i) REQUIRE(!mp_proc_path_protected(allowed[i]));

    char script[1024];
    snprintf(script, sizeof(script), "%s/idle-job.sh", home);
    FILE *f = fopen(script, "w");
    REQUIRE(f && fputs("while :; do /bin/sleep 1; done\n", f) >= 0 && fclose(f) == 0);
    uint64_t start = 0;
    pid_t pid = launch("/bin/bash", ARGS("bash", script, "--token=sk-1"), &start);
    mp_proc_detail_t d;
    mp_proc_inspect(pid, start, &d);
    REQUIRE(d.alive && d.actionable && !d.background && !strcmp(d.script, "idle-job.sh"));
    mp_proc_inspect(pid, start + 1, &d);         /* same PID, another process */
    REQUIRE(!d.alive && !d.actionable && !d.script[0]);
    REQUIRE(mp_proc_perform(pid, start + 1, MP_PROC_ACTION_TERMINATE) == MP_PROC_GONE);
    REQUIRE(mp_proc_perform(pid, 0, MP_PROC_ACTION_TERMINATE) == MP_PROC_GONE);
    REQUIRE(kill(pid, 0) == 0);

    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_BACKGROUND) == MP_PROC_DONE);
    mp_proc_inspect(pid, start, &d);
    REQUIRE(d.background);
    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_RESTORE) == MP_PROC_DONE);
    mp_proc_inspect(pid, start, &d);
    REQUIRE(!d.background);
    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_TERMINATE) == MP_PROC_DONE);
    int status = 0;
    REQUIRE(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);
    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_TERMINATE) == MP_PROC_GONE);
    mp_proc_inspect(pid, start, &d);
    REQUIRE(!d.alive && !d.actionable);

    /* Reading a script is not running it. */
    pid = launch("/usr/bin/tail", ARGS("tail", "-f", script), &start);
    mp_proc_inspect(pid, start, &d);
    REQUIRE(d.alive && d.actionable && !d.script[0] && !mp_proc_script_name(pid, script, sizeof(script)) && !script[0]);
    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_TERMINATE) == MP_PROC_DONE && waitpid(pid, &status, 0) == pid);

    /* Self, the parent, launchd and other users are refused with a valid identity. */
    struct rusage_info_v6 usage;
    pid_t refused[] = { getpid(), getppid() };
    for (size_t i = 0; i < 2; ++i) {
        if (proc_pid_rusage(refused[i], RUSAGE_INFO_V6, (rusage_info_t *)&usage) != 0) continue;
        REQUIRE(mp_proc_perform(refused[i], usage.ri_proc_start_abstime, MP_PROC_ACTION_BACKGROUND) == MP_PROC_PROTECTED);
    }
    REQUIRE(mp_proc_perform(1, 1, MP_PROC_ACTION_TERMINATE) == MP_PROC_GONE);
    puts("PASS actions: PID identity, protected paths, demote/restore/SIGTERM on own child only");
}

/* ---- protected services ---- */
static bool service(const char *path, const char *const args[], const char *names) {
    char raw[4096];
    int argc = 0;
    while (args && args[argc]) ++argc;
    const char *const env[] = { "PWD=/x/raft/run.py", "/x/raft/run.py", NULL };
    size_t len = args ? block(raw, argc, path, args, env) : 0;
    bool found = mp_proc_is_daemon(path, args ? raw : NULL, len, names);
    for (size_t n = 0; args && n < len; ++n) {           /* exact-size copies for ASan */
        char *copy = malloc(n ? n : 1);
        REQUIRE(copy);
        memcpy(copy, raw, n);
        (void)mp_proc_is_daemon(path, copy, n, names);
        free(copy);
    }
    return found;
}

static void write_policy(NSString *path, NSString *text, mode_t mode) {
    REQUIRE([text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    REQUIRE(chmod(path.fileSystemRepresentation, mode) == 0);
}

static void test_daemons(NSString *home) {
    const char *yes[] = { "tailscaled", "Tailscale", "clash-verge-service", "ClashX", "verge-mihomo", "UURemoteServer",
                          "raft-computer", "Phone_Publish", "session-bridge.mjs", "my.raft" };
    const char *no[] = { "Minecraft", "aircraft", "eclash", "ffmpeg", "phone", "", "\xe6\x9c\xbaraft" };
    for (size_t i = 0; i < sizeof(yes) / sizeof(*yes); ++i)
        REQUIRE(mp_daemon_name_matches(yes[i], NULL));
    for (size_t i = 0; i < sizeof(no) / sizeof(*no); ++i) REQUIRE(!mp_daemon_name_matches(no[i], NULL));
    REQUIRE(mp_daemon_name_matches("Studio Sync Helper", "x\nstudio-sync\n") && !mp_daemon_name_matches("raft", "x\n"));

    REQUIRE(service("/Applications/Tailscale.app/Contents/MacOS/IPNExtension", NULL, NULL));
    REQUIRE(service("/Applications/Clash Verge.app/Contents/MacOS/verge", NULL, NULL));
    REQUIRE(!service("/Users/x/raft/bin/worker", NULL, NULL));              /* a folder is not a program */
    REQUIRE(service("/usr/bin/python3", ARGS("python3", "-u", "/srv/phone-publish/server.py"), NULL));
    REQUIRE(service("/opt/node", ARGS("node", "/srv/session-bridge/dist/main.js", "--port", "1"), NULL));
    REQUIRE(service("/opt/python3.14", ARGS("python3", "-m", "phone_publish.web"), NULL));
    REQUIRE(!service("/opt/node", ARGS("node", "/srv/build.js", "/srv/raft/in.json"), NULL));   /* data of the script */
    REQUIRE(!service("/bin/bash", ARGS("bash", "-c", "ls /srv/raft"), NULL));
    /* A preloaded hook must not hide the service behind it, nor make one. */
    REQUIRE(service("/opt/node", ARGS("node", "--require", "/srv/hook.js", "/srv/session-bridge/main.js"), NULL));
    REQUIRE(service("/opt/node", ARGS("node", "-r", "hook.js", "--loader", "l.mjs", "--import", "i.js", "/srv/raft/m.js"), NULL));
    REQUIRE(service("/usr/bin/python3", ARGS("python3", "-W", "w.py", "-X", "x.py", "/srv/raft/m.py"), NULL));
    REQUIRE(!service("/opt/node", ARGS("node", "--require", "/srv/raft/hook.js", "/srv/app.js"), NULL));
    REQUIRE(service("/bin/bash", ARGS("bash", "-e", "/srv/raft/start.sh"), NULL));
    REQUIRE(service("/bin/bash", ARGS("bash", "-euo", "pipefail", "/srv/raft/start.sh"), NULL));
    REQUIRE(!service("/bin/zsh", ARGS("zsh", "-lc", "ls /srv/raft"), NULL));
    REQUIRE(service("/opt/python3", ARGS("python3", "-m", "uvicorn", "phone_publish.app:app"), NULL));
    REQUIRE(service("/opt/python3", ARGS("python3", "/venv/bin/uvicorn", "phone_publish.app:app"), NULL));
    REQUIRE(!service("/opt/ffmpeg", ARGS("ffmpeg", "-i", "/media/raft/clash.mov"), NULL));
    REQUIRE(!service("/usr/bin/python3", ARGS("python3"), NULL));           /* the environment is never read */
    REQUIRE(!mp_proc_is_daemon("/usr/bin/python3", NULL, 0, NULL));

    /* Never the real settings. */
    REQUIRE([NSHomeDirectory().stringByResolvingSymlinksInPath isEqualToString:home.stringByResolvingSymlinksInPath]);
    NSString *folder = [home stringByAppendingPathComponent:@".config/macpulse"];
    REQUIRE([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *policy = [folder stringByAppendingPathComponent:@"safety_policy.json"];
    const char *file = policy.fileSystemRepresentation;
    char names[16384];
    (void)unlink(file);
    REQUIRE(mp_load_daemons(file, names, sizeof(names)) && strstr(names, "mihomo\n"));
    write_policy(policy, @"{\"protected_daemons\":[\"studio-sync\"],\"project_roots\":[],\"service_trees\":[],\"link_dirs\":[],"
                          "\"recovery_prefixes\":[],\"protected_globs\":[],\"render_temp_dirs\":[],\"render_artifact_globs\":[],"
                          "\"alerts\":{},\"vps_script\":\"/x\"}", 0600);
    REQUIRE(mp_load_daemons(file, names, sizeof(names)) && strstr(names, "raft\n") && strstr(names, "studio-sync\n"));
    REQUIRE(!mp_load_daemons(file, names, 20));
    for (int i = 0; i < 2; ++i) {
        REQUIRE(chmod(file, i ? 0602 : 0620) == 0);
        REQUIRE(!mp_load_daemons(file, names, sizeof(names)));
    }
    NSArray<NSString *> *bad = @[@"[]", @"{", @"", @"{\"protected_daemons\":\"raft\"}", @"{\"protected_daemons\":[7]}",
                                 @"{\"protected_daemons\":[\"*\"]}", @"{\"protected_daemons\":[\"\"]}", @"{\"protected_daemons\":[\"a\\nb\"]}",
                                 @"{\"protected_daemons\":[\" raft2\"]}", @"{\"protected_daemons\":[\"raft2 \"]}",
                                 @"{\"protected_daemons\":[\"raft2\\u3000\"]}", @"{\"protected_daemons\":null}",
                                 @"{\"protected_daemon\":[\"studio-sync\"]}", @"{\"protected_daemons\":[],\"Alerts\":{}}"];
    for (NSString *text in bad) {
        write_policy(policy, text, 0600);
        REQUIRE(!mp_load_daemons(file, names, sizeof(names)));
    }
    /* Other readers see the same verdict. Files with another name keep their own keys. */
    mp_policy_state_t state = MP_POLICY_LOADED;
    REQUIRE(!MPPolicyDocument(policy, &state) && state == MP_POLICY_REJECTED);
    NSString *other = [folder stringByAppendingPathComponent:@"nodes.json"];
    write_policy(other, @"{\"nodes\":[]}", 0600);
    REQUIRE(MPPolicyDocument(other, &state) && state == MP_POLICY_LOADED);
    REQUIRE(!MPSafetyPolicyDocument(other, &state) && state == MP_POLICY_REJECTED && unlink(other.fileSystemRepresentation) == 0);
    REQUIRE(unlink(file) == 0 && mkfifo(file, 0600) == 0);                  /* must not block */
    REQUIRE(!mp_load_daemons(file, names, sizeof(names)));
    REQUIRE(unlink(file) == 0);

    /* A live child: free, then named by the policy, then under an untrusted policy. */
    NSString *script = [home stringByAppendingPathComponent:@"studio-sync.sh"];
    write_policy(script, @"while :; do /bin/sleep 1; done\n", 0600);
    uint64_t start = 0;
    pid_t pid = launch("/bin/bash", ARGS("bash", script.fileSystemRepresentation), &start);
    mp_proc_detail_t d;
    mp_proc_inspect(pid, start, &d);
    REQUIRE(d.alive && d.actionable && !d.daemon && !d.policy_invalid);
    NSString *texts[] = { @"{\"protected_daemons\":[\"studio-sync\"]}", @"{}", @"{\"protected_deamons\":[]}" };
    for (int i = 0; i < 3; ++i) {
        write_policy(policy, texts[i], i == 1 ? 0666 : 0600);
        mp_proc_inspect(pid, start, &d);
        /* Under a broken policy nothing may be touched, but that makes no process a service. */
        REQUIRE(d.alive && !d.actionable && d.daemon == (i == 0) && d.policy_invalid == (i != 0) && !d.background);
        for (int action = MP_PROC_ACTION_BACKGROUND; action <= MP_PROC_ACTION_TERMINATE; ++action)
            REQUIRE(mp_proc_perform(pid, start, (mp_proc_action_t)action) == MP_PROC_PROTECTED);
        REQUIRE(kill(pid, 0) == 0);
    }
    REQUIRE(unlink(file) == 0);
    REQUIRE(mp_proc_perform(pid, start, MP_PROC_ACTION_TERMINATE) == MP_PROC_DONE);
    REQUIRE(waitpid(pid, NULL, 0) == pid);
    puts("PASS protected services: word boundary, scripts of interpreters, preloads, policy merge and key list, invalid policy refuses every action");
}

/* ---- SMB ---- */
static struct statfs mounted(const char *type, const char *from, const char *on, uint64_t blocks, uint64_t avail) {
    struct statfs m = {0};
    strlcpy(m.f_fstypename, type, sizeof(m.f_fstypename));
    strlcpy(m.f_mntfromname, from, sizeof(m.f_mntfromname));
    strlcpy(m.f_mntonname, on, sizeof(m.f_mntonname));
    m.f_bsize = 4096;
    m.f_blocks = blocks;
    m.f_bavail = avail;
    return m;
}

static void test_smb(void) {
    struct statfs m[] = {
        mounted("apfs", "/dev/disk3s1", "/", 1000, 10),
        mounted("smbfs", "//user@nas/素材", "/Volumes/素材", 1000, 151),
        mounted("smbfs", "//user@nas/a", "/Volumes/a b", 1000, 150),
        mounted("smbfs", "//user@nas/a", "/Volumes/a b-1", 1000, 150),
        mounted("nfs", "host:/x", "/Volumes/nfs", 1000, 1),
        mounted("smbfs", "//user@nas/full", "/Volumes/full", 1000, 80),
        mounted("smbfs", "//user@nas/new", "/Volumes/new", 0, 0),
        mounted("smbfs", "//user@nas/extra", "/Volumes/extra", 1000, 900),
    };
    mp_net_volume_t v[MP_NET_MAX_VOLUMES];
    uint32_t n = mp_net_select(m, 8, v, MP_NET_MAX_VOLUMES);
    REQUIRE(n == 4);
    REQUIRE(!strcmp(v[0].name, "素材") && v[0].status == MP_HEALTH_GOOD && v[0].total_bytes == 4096000 && v[0].available_bytes == 151 * 4096);
    REQUIRE(!strcmp(v[1].name, "a b") && v[1].status == MP_HEALTH_CAUTION);      /* exactly 85% */
    REQUIRE(!strcmp(v[2].name, "full") && v[2].status == MP_HEALTH_CRITICAL);    /* exactly 92% */
    REQUIRE(!strcmp(v[3].name, "new") && v[3].total_bytes == 0 && v[3].used_pct == 0 && v[3].status == MP_HEALTH_GOOD);
    for (uint32_t i = 0; i < n; ++i) REQUIRE(!strstr(v[i].name, "user") && !strstr(v[i].path, "user@"));
    m[1].f_flags |= MNT_DONTBROWSE;
    REQUIRE(mp_net_select(m, 2, v, 4) == 0);
    m[2].f_blocks = UINT64_MAX;                  /* nonsense from a server */
    m[5].f_bavail = 5000;
    n = mp_net_select(m + 2, 4, v, 4);
    REQUIRE(n == 2 && v[0].total_bytes == 0 && v[1].used_pct == 0 && v[1].available_bytes == v[1].total_bytes);

    uint32_t live = UINT32_MAX;
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    REQUIRE(mp_net_collect(v, MP_NET_MAX_VOLUMES, &live) && live <= MP_NET_MAX_VOLUMES);
    double ms = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e6;
    REQUIRE(ms < 1000);
    printf("PASS SMB projection 85%%/92%%, duplicate and hidden mounts, no account name, live=%u in %.2f ms\n", live, ms);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        REQUIRE(argc == 2);
        test_parse();
        test_stream();
        test_families();
        test_script();
        test_actions(argv[1]);
        test_daemons(@(argv[1]));
        test_smb();
    }
    return 0;
}
