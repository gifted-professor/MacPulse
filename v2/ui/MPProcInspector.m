#import <Foundation/Foundation.h>
#import "MPProcInspector.h"
#import "MPChildReaper.h"
#import "MPPolicyFile.h"
#include <ctype.h>
#include <fcntl.h>
#include <libproc.h>
#include <poll.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

/* Copies a name for display: no control characters, no split UTF-8. */
static void mp_copy_name(char *out, size_t cap, const char *src) {
    size_t n = 0;
    while (src[n] && n + 1 < cap) {
        out[n] = iscntrl((unsigned char)src[n]) ? '?' : src[n];
        ++n;
    }
    if (src[n]) {
        while (n && ((unsigned char)src[n] & 0xC0) == 0x80) --n;
    }
    out[n] = '\0';
}

/* ------------------------------------------------------------------------ */
/* ps                                                                        */
/* ------------------------------------------------------------------------ */
bool mp_ps_parse_line(const char *line, mp_ps_row_t *out) {
    memset(out, 0, sizeof(*out));
    const char *p = line;
    double values[5];
    for (int i = 0; i < 5; ++i) {
        char *end;
        values[i] = strtod(p, &end);
        /* strtod also takes "nan", "inf" and hexadecimal. None is a column. */
        if (end == p || !isspace((unsigned char)*end) || !(values[i] >= 0 && values[i] < 1e12)) return false;
        p = end;
    }
    if (values[0] < 1 || values[0] > INT32_MAX || values[1] > INT32_MAX || values[2] > UINT32_MAX) return false;
    while (*p == ' ' || *p == '\t') ++p;
    size_t len = strcspn(p, "\r\n");
    while (len && p[len - 1] == ' ') --len;
    if (!len) return false;
    char *to = out->command;
    size_t room = sizeof(out->command) - 1;
    if (len > room && *p == '/') {
        /* Keep the end of an overlong path, it holds the name. It must still start
         * with "/", or it would be read as a rewritten title. */
        *to++ = *p;
        --room;
        const char *tail = p + len - room, *name = tail;
        while (name > p && name[-1] != '/') --name;
        if (memchr(tail, '/', room)) name = tail;
        while (((unsigned char)*name & 0xC0) == 0x80) ++name;
        len = (size_t)(p + len - name);
        p = name;
    }
    if (len > room) {
        len = room;
        while (len && ((unsigned char)p[len] & 0xC0) == 0x80) --len;
    }
    memcpy(to, p, len);
    out->pid = (pid_t)values[0];
    out->ppid = (pid_t)values[1];
    out->uid = (uid_t)values[2];
    out->cpu_pct = (float)values[3];
    out->rss_bytes = (uint64_t)values[4] * 1024;
    return true;
}

void mp_ps_display_name(const char *command, char *out, size_t cap) {
    /* A daemon may overwrite its title with arguments ("ssh: /path [mux]").
     * Only an absolute path is trusted to be nothing but a name. */
    char word[256];
    const char *slash = strrchr(command, '/');
    if (command[0] == '/' && slash[1]) {
        mp_copy_name(out, cap, slash + 1);
        return;
    }
    strlcpy(word, command, sizeof(word));
    word[strcspn(word, " :/")] = '\0';
    mp_copy_name(out, cap, word[0] ? word : "?");
}

typedef struct {
    int      fd;
    uint64_t deadline;
    bool     failed;
} mp_pipe_t;

static uint64_t mp_mono_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

/* stdio refill with a deadline, so fgets below can never block past it. */
static int mp_pipe_read(void *cookie, char *buf, int size) {
    mp_pipe_t *p = cookie;
    for (;;) {
        uint64_t now = mp_mono_ns();
        if (now >= p->deadline) break;
        struct pollfd fd = { p->fd, POLLIN, 0 };
        int ready = poll(&fd, 1, (int)((p->deadline - now) / 1000000) + 1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) break;
        ssize_t n = read(p->fd, buf, (size_t)size);
        if (n >= 0) return (int)n;
        if (errno != EINTR && errno != EAGAIN) break;
    }
    p->failed = true;
    return 0;
}

bool mp_ps_stream(const char *const argv[], unsigned timeout_ms, mp_ps_visitor_t visit, void *context) {
    int fds[2];
    if (pipe(fds) != 0) return false;
    (void)fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(fds[1], F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t files;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&files, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_init(&attr);
    sigset_t defaults, none;
    sigemptyset(&none);
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGPIPE);
    sigaddset(&defaults, SIGTERM);
    posix_spawnattr_setsigdefault(&attr, &defaults);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    /* Fixed locale: a comma decimal separator or translated column would
     * otherwise depend on how MacPulse was started. */
    char *const env[] = { "LC_ALL=C", "PATH=/usr/bin:/bin", NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &files, &attr, (char *const *)argv, env);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attr);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return false;
    }

    mp_pipe_t source = { fds[0], mp_mono_ns() + (uint64_t)timeout_ms * 1000000, false };
    FILE *stream = fropen(&source, mp_pipe_read);
    if (stream) {
        char line[MAXPATHLEN + 128];
        bool inside = false;       /* continuing a line longer than the buffer */
        while (fgets(line, sizeof(line), stream)) {
            bool ends = strchr(line, '\n') != NULL;
            mp_ps_row_t row;
            /* A timeout can cut the last line in half. */
            if (!inside && !source.failed && mp_ps_parse_line(line, &row) && row.pid != pid) visit(&row, context);
            inside = !ends;
        }
        fclose(stream);
    }
    close(fds[0]);
    bool complete = stream && !source.failed;
    mp_reap_child_async(pid, complete ? 1000 : 0, nil);
    return complete;
}

bool mp_ps_snapshot(mp_ps_visitor_t visit, void *context) {
    static const char *const argv[] = { "/bin/ps", "-axo", "pid=,ppid=,uid=,%cpu=,rss=,comm=", NULL };
    return mp_ps_stream(argv, MP_PS_TIMEOUT_MS, visit, context);
}

/* ------------------------------------------------------------------------ */
/* Ranking                                                                   */
/* ------------------------------------------------------------------------ */
void mp_proc_family_name(const char *name, char *out, size_t cap) {
    mp_copy_name(out, cap, name);
    size_t len = strlen(out);
    char *open = NULL;
    for (char *p = strstr(out, " ("); p; p = strstr(p + 1, " (")) open = p;
    /* The kernel cuts names at 32 bytes, possibly inside the bracket. */
    if (open && open != out && (out[len - 1] == ')' || len >= 31)) *open = '\0';
}

#define MP_FAMILY_SLOTS 1024
typedef struct {
    mp_proc_item_t total;      /* pid / start of the heaviest CPU member */
    float    top_cpu;
    uint64_t top_mem, top_mem_start;
    pid_t    top_mem_pid;
} mp_family_t;

struct mp_roster {
    mp_proc_board_t board;
    mp_family_t families[MP_FAMILY_SLOTS];
    uint32_t used;
};

mp_roster_t *mp_roster_create(void) { return calloc(1, sizeof(mp_roster_t)); }
void mp_roster_free(mp_roster_t *r) { free(r); }
void mp_roster_reset(mp_roster_t *r) { memset(r, 0, sizeof(*r)); }

static void mp_rank(mp_proc_item_t *list, uint32_t *count, const mp_proc_item_t *item, bool by_mem) {
    uint32_t pos = *count;
    while (pos && (by_mem ? item->mem_bytes > list[pos - 1].mem_bytes : item->cpu_pct > list[pos - 1].cpu_pct)) --pos;
    if (pos >= MP_TOP_PROCS) return;
    uint32_t last = *count < MP_TOP_PROCS ? (*count)++ : MP_TOP_PROCS - 1;
    for (uint32_t i = last; i > pos; --i) list[i] = list[i - 1];
    list[pos] = *item;
}

void mp_roster_add(mp_roster_t *r, const mp_proc_item_t *item) {
    mp_proc_item_t one = *item;
    one.count = 1;
    mp_rank(r->board.cpu, &r->board.cpu_count, &one, false);
    /* Resident size and physical footprint are different measures. Other
     * users' processes are therefore never ranked by memory. */
    if (!one.system) mp_rank(r->board.mem, &r->board.mem_count, &one, true);

    char family[sizeof(one.name)];
    mp_proc_family_name(one.name, family, sizeof(family));
    uint32_t h = one.system ? 2166136261u : 16777619u;
    for (const char *p = family; *p; ++p) h = (h ^ (unsigned char)*p) * 16777619u;
    for (uint32_t probe = 0; probe < MP_FAMILY_SLOTS; ++probe) {
        mp_family_t *f = &r->families[(h + probe) % MP_FAMILY_SLOTS];
        if (!f->total.count) {
            if (r->used >= MP_FAMILY_SLOTS * 3 / 4) return;
            ++r->used;
            f->total = one;
            strlcpy(f->total.name, family, sizeof(f->total.name));
            f->top_cpu = one.cpu_pct;
            f->top_mem = one.mem_bytes;
            f->top_mem_pid = one.pid;
            f->top_mem_start = one.start_abstime;
            return;
        }
        if (f->total.system != one.system || strcmp(f->total.name, family)) continue;
        ++f->total.count;
        f->total.cpu_pct += one.cpu_pct;
        f->total.mem_bytes += one.mem_bytes;
        if (one.cpu_pct > f->top_cpu) {
            f->top_cpu = one.cpu_pct;
            f->total.pid = one.pid;
            f->total.start_abstime = one.start_abstime;
        }
        if (one.mem_bytes > f->top_mem) {
            f->top_mem = one.mem_bytes;
            f->top_mem_pid = one.pid;
            f->top_mem_start = one.start_abstime;
        }
        return;
    }
}

void mp_roster_finish(mp_roster_t *r, mp_proc_board_t *out) {
    for (uint32_t i = 0; i < MP_FAMILY_SLOTS; ++i) {
        const mp_family_t *f = &r->families[i];
        if (!f->total.count) continue;
        mp_proc_item_t item = f->total;
        mp_rank(r->board.cpu_family, &r->board.cpu_family_count, &item, false);
        if (item.system) continue;
        item.pid = f->top_mem_pid;
        item.start_abstime = f->top_mem_start;
        mp_rank(r->board.mem_family, &r->board.mem_family_count, &item, true);
    }
    *out = r->board;
}

static void mp_add_own(const mp_pid_slot_t *p, void *context) {
    mp_proc_item_t item = { .pid = p->pid, .start_abstime = p->start_abstime,
                            .cpu_pct = p->cpu_pct, .mem_bytes = p->footprint };
    mp_copy_name(item.name, sizeof(item.name), p->name);
    mp_roster_add(context, &item);
}

static void mp_add_system(const mp_ps_row_t *row, void *context) {
    mp_roster_t *r = context;
    if (row->uid == getuid()) return;
    mp_proc_item_t item = { .pid = row->pid, .cpu_pct = row->cpu_pct, .mem_bytes = row->rss_bytes, .system = true };
    mp_ps_display_name(row->command, item.name, sizeof(item.name));
    if (!strcmp(item.name, "WindowServer") && item.mem_bytes > r->board.window_server_bytes)
        r->board.window_server_bytes = item.mem_bytes;
    if (item.cpu_pct >= MP_SYSTEM_PROC_MIN_PCT) mp_roster_add(r, &item);
}

void mp_proc_collect(mp_engine_t *e, mp_roster_t *r, bool include_system, mp_proc_board_t *out) {
    mp_roster_reset(r);
    mp_visit_procs(e, mp_add_own, r);
    r->board.self_uid_cpu_pct = e->self_uid_cpu_pct;
    r->board.unaccounted_cpu_pct = e->unaccounted_cpu_pct;
    if (include_system) r->board.system_sampled = mp_ps_snapshot(mp_add_system, r);
    mp_roster_finish(r, out);
}

/* ------------------------------------------------------------------------ */
/* Script name                                                               */
/* ------------------------------------------------------------------------ */
static const char *const mp_sensitive_words[] = { ".ssh", ".aws", ".gnupg", ".env", "keychain", "credential", "secret",
                                                  "passw", "token", "apikey", "api_key", "api-key" };
static bool mp_names_secret(const char *arg) {
    for (size_t i = 0; i < sizeof(mp_sensitive_words) / sizeof(*mp_sensitive_words); ++i)
        if (strcasestr(arg, mp_sensitive_words[i])) return true;
    return false;
}

static bool mp_script_argument(const char *arg, char *out, size_t cap) {
    static const char *const suffixes[] = { ".py", ".mjs", ".cjs", ".js", ".mts", ".ts", ".sh", ".zsh", ".rb", ".pl" };
    const char *slash = strrchr(arg, '/');
    const char *name = slash ? slash + 1 : arg;
    size_t len = strlen(name);
    bool script = false;
    for (size_t i = 0; i < sizeof(suffixes) / sizeof(*suffixes) && !script; ++i) {
        size_t n = strlen(suffixes[i]);
        script = len > n && !strcasecmp(name + len - n, suffixes[i]);
    }
    if (!script || len >= cap || strstr(arg, "://")) return false;
    /* An inline program or URL can also end in ".py". Accept only what a plain
     * file name looks like, never a fragment of something longer. */
    for (size_t i = 0; i < len; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (c < 0x80 && !isalnum(c) && !strchr("._-+@", c)) return false;
    }
    if (mp_names_secret(arg)) return false;
    memcpy(out, name, len + 1);
    return true;
}

static bool mp_module_argument(const char *arg, char *out, size_t cap) {
    size_t len = strlen(arg);
    if (!len || len >= cap || mp_names_secret(arg)) return false;
    for (size_t i = 0; i < len; ++i) {
        unsigned char c = (unsigned char)arg[i];
        if (c < 0x80 && !isalnum(c) && !strchr("._-", c)) return false;
    }
    memcpy(out, arg, len + 1);
    return true;
}

/* What a program does with its single-letter options. The same letter differs:
 * "bash -e deploy.sh" runs a file, "node -e ..." runs its argument. */
typedef struct {
    const char *name;
    const char *code;      /* program text or stdin: nothing after it is a script */
    const char *value;     /* takes a value, attached or as the next argument */
    const char *attached;  /* takes the rest of the same argument */
    const char *module;
} mp_runtime_t;

static const mp_runtime_t *mp_runtime(const char *path) {
    static const mp_runtime_t runtimes[] = {
        { "python", "c", "WX", "", "m" },
        { "node", "cep", "rC", "", "" }, { "bun", "ep", "r", "", "" }, { "tsx", "ep", "rC", "", "" },
        { "deno", "", "cL", "", "" },
        { "bash", "cs", "oO", "", "" }, { "zsh", "cs", "oO", "", "" }, { "sh", "cs", "oO", "", "" }, { "dash", "cs", "oO", "", "" },
        { "ruby", "e", "rIC", "EFKTWxi0", "" }, { "perl", "eE", "I", "MmCDFVxil0", "" },
        { "uv", "c", "", "", "m" }, { "uvx", "c", "", "", "" }, { "npm", "c", "", "", "" }, { "npx", "c", "", "", "" },
        { "java", "", "", "", "" },
    };
    const char *slash = strrchr(path, '/'), *name = slash ? slash + 1 : path;
    for (size_t i = 0; i < sizeof(runtimes) / sizeof(*runtimes); ++i) {
        size_t n = strlen(runtimes[i].name);
        if (!strncasecmp(name, runtimes[i].name, n) && strspn(name + n, "0123456789.-") == strlen(name + n)) return &runtimes[i];
    }
    return NULL;
}

typedef struct {
    const char *p, *end;
    int  left;
    bool literal;          /* after "--" */
} mp_args_t;

/* Starts behind argv[0]. argc bounds the walk: the environment follows immediately. */
static bool mp_args_begin(mp_args_t *it, const char *block, size_t length) {
    int argc = 0;
    if (!block || length <= sizeof(argc)) return false;
    memcpy(&argc, block, sizeof(argc));
    const char *p = block + sizeof(argc), *end = block + length;
    /* Executable path, then NUL padding, then the program name. */
    p = memchr(p, '\0', (size_t)(end - p));
    if (!p || argc < 1) return false;
    while (p < end && !*p) ++p;
    p = p < end ? memchr(p, '\0', (size_t)(end - p)) : NULL;
    if (!p) return false;
    *it = (mp_args_t){ p + 1, end, argc - 1, false };
    return true;
}

static const char *mp_args_next(mp_args_t *it) {
    if (it->left <= 0 || it->p >= it->end) return NULL;
    const char *arg = it->p, *stop = memchr(arg, '\0', (size_t)(it->end - arg));
    if (!stop) return NULL;
    it->p = stop + 1;
    --it->left;
    return arg;
}

/* The next argument that is neither an option nor the value of one. NULL at the end
 * and as soon as the program text is inline: whatever follows belongs to it. */
static const char *mp_next_operand(mp_args_t *it, const mp_runtime_t *rt, bool *module) {
    static const char *const valued[] = { "--require", "--loader", "--experimental-loader", "--import", "--preload",
                                          "--rcfile", "--init-file" };
    *module = false;
    for (const char *arg; (arg = mp_args_next(it));) {
        if (it->literal || arg[0] != '-') return arg;
        if (!arg[1]) return NULL;                  /* "-" reads the program from stdin */
        if (arg[1] == '-') {
            if (!arg[2]) it->literal = true;
            if (!strcmp(arg, "--eval") || !strcmp(arg, "--print") || !strncmp(arg, "--eval=", 7) || !strncmp(arg, "--print=", 8))
                return NULL;
            for (size_t i = 0; i < sizeof(valued) / sizeof(*valued); ++i)
                if (!strcmp(arg, valued[i])) { (void)mp_args_next(it); break; }
            continue;
        }
        for (const char *c = arg + 1; *c; ++c) {   /* "-uc", "-euo pipefail" */
            if (strchr(rt->code, *c)) return NULL;
            if (strchr(rt->module, *c)) {
                *module = true;
                return c[1] ? c + 1 : mp_args_next(it);
            }
            if (strchr(rt->value, *c)) {
                if (!c[1]) (void)mp_args_next(it);
                break;
            }
            if (strchr(rt->attached, *c)) break;
        }
    }
    return NULL;
}

static bool mp_script_of(const mp_runtime_t *rt, const char *block, size_t length, char *out, size_t cap) {
    mp_args_t it;
    if (cap) out[0] = '\0';
    if (!rt || !cap || !mp_args_begin(&it, block, length)) return false;
    bool module;
    for (const char *arg; (arg = mp_next_operand(&it, rt, &module));) {
        if (module) return mp_module_argument(arg, out, cap);
        if (mp_script_argument(arg, out, cap)) return true;
    }
    return false;
}

bool mp_script_from_procargs(const char *block, size_t length, char *out, size_t cap) {
    if (cap) out[0] = '\0';
    if (!block || length <= sizeof(int) || !memchr(block + sizeof(int), '\0', length - sizeof(int))) return false;
    return mp_script_of(mp_runtime(block + sizeof(int)), block, length, out, cap);
}

/* The reader sees the block only during the call. False when it is unavailable. */
static bool mp_with_procargs(pid_t pid, void (^reader)(const char *block, size_t length)) {
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    int max_mib[2] = { CTL_KERN, KERN_ARGMAX }, max = 0;
    size_t size = sizeof(max);
    if (sysctl(max_mib, 2, &max, &size, NULL, 0) != 0 || max < 4096 || max > 16 * 1024 * 1024) return false;
    char *block = malloc((size_t)max);
    if (!block) return false;
    size = (size_t)max;
    bool ok = sysctl(mib, 3, block, &size, NULL, 0) == 0;
    if (ok) reader(block, size);
    /* The kernel copied the environment too. Do not leave it on the heap. */
    memset_s(block, (size_t)max, 0, size <= (size_t)max ? size : (size_t)max);
    free(block);
    return ok;
}

bool mp_proc_script_name(pid_t pid, char *out, size_t cap) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (cap) out[0] = '\0';
    const mp_runtime_t *rt = proc_pidpath(pid, path, sizeof(path)) > 0 ? mp_runtime(path) : NULL;
    if (!rt) return false;
    __block bool found = false;
    (void)mp_with_procargs(pid, ^(const char *block, size_t length) {
        found = mp_script_of(rt, block, length, out, cap);
    });
    return found;
}

/* ------------------------------------------------------------------------ */
/* Protected services                                                        */
/* ------------------------------------------------------------------------ */
/* Keep in sync with _PROTECTED_DAEMONS in scan_safety.py. */
static const char mp_default_daemons[] =
    "tailscaled\ntailscale\nclash\nmihomo\nuuremote\nraft\nphone-publish\nsession-bridge\n";
#define MP_DAEMONS_CAP 16384

/* Letter case and the choice between space, "_" and "-" carry no meaning. */
static char mp_fold_char(char c) {
    return c == '_' || c == ' ' ? '-' : (char)tolower((unsigned char)c);
}

bool mp_daemon_name_matches(const char *component, const char *daemons) {
    for (const char *line = daemons ?: mp_default_daemons; *line;) {
        size_t n = strcspn(line, "\n");
        for (const char *p = component; n && *p; ++p) {
            /* A name starts at a word boundary. It may go on: UURemoteServer. */
            if (p != component && (isalnum((unsigned char)p[-1]) || (unsigned char)p[-1] >= 0x80)) continue;
            size_t i = 0;
            while (i < n && p[i] && mp_fold_char(p[i]) == mp_fold_char(line[i])) ++i;
            if (i == n) return true;
        }
        line += n + (line[n] == '\n');
    }
    return false;
}

static bool mp_path_names_daemon(const char *path, bool every_folder, const char *daemons) {
    char part[256];
    while (*path) {
        size_t n = strcspn(path, "/");
        bool last = path[n] == '\0';
        if (n && n < sizeof(part)) {
            memcpy(part, path, n);
            part[n] = '\0';
            bool bundle = n > 4 && !strcasecmp(part + n - 4, ".app");
            if ((last || bundle || every_folder) && mp_daemon_name_matches(part, daemons)) return true;
        }
        path += n + !last;
    }
    return false;
}

bool mp_proc_is_daemon(const char *path, const char *block, size_t length, const char *daemons) {
    if (mp_path_names_daemon(path, false, daemons)) return true;
    const mp_runtime_t *rt = mp_runtime(path);
    mp_args_t it;
    if (!rt || !mp_args_begin(&it, block, length)) return false;
    bool module;
    for (const char *arg; (arg = mp_next_operand(&it, rt, &module));) {
        char script[256];
        /* The folder often carries the name: phone-publish/server.mjs. */
        if (mp_path_names_daemon(arg, true, daemons)) return true;
        /* Later arguments are data the script works on. A module or a program without
         * suffix may be a launcher: "python -m uvicorn phone_publish.app:app". */
        if (!module && mp_script_argument(arg, script, sizeof(script))) return false;
    }
    return false;
}

bool mp_load_daemons(const char *policy_path, char *out, size_t cap) {
    if (strlcpy(out, mp_default_daemons, cap) >= cap) return false;
    @autoreleasepool {
        mp_policy_state_t state;
        NSDictionary *policy = MPSafetyPolicyDocument(@(policy_path ?: ""), &state);
        if (state == MP_POLICY_ABSENT) return true;
        if (!policy) return false;
        id names = policy[@"protected_daemons"];
        if (!names) return true;
        if (![names isKindOfClass:NSArray.class]) return false;
        for (id name in names) {
            if (![name isKindOfClass:NSString.class] || ![name length] || [name length] > 64 ||
                ![[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] isEqualToString:name] ||
                [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
                [name rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].location == NSNotFound ||
                [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/*?[]"]].location != NSNotFound)
                return false;
            if (strlcat(out, [name UTF8String], cap) >= cap || strlcat(out, "\n", cap) >= cap) return false;
        }
        return true;
    }
}

typedef enum { MP_GUARD_FREE, MP_GUARD_DAEMON, MP_GUARD_POLICY_INVALID } mp_guard_t;

static mp_guard_t mp_pid_guard(pid_t pid, const char *path) {
    char daemons[MP_DAEMONS_CAP];
    NSString *policy = [NSHomeDirectory() stringByAppendingPathComponent:@".config/macpulse/safety_policy.json"];
    if (!mp_load_daemons(policy.fileSystemRepresentation, daemons, sizeof(daemons))) return MP_GUARD_POLICY_INVALID;
    if (mp_proc_is_daemon(path, NULL, 0, daemons)) return MP_GUARD_DAEMON;
    if (!mp_runtime(path)) return MP_GUARD_FREE;
    __block bool found = true;       /* unreadable arguments prove nothing */
    const char *names = daemons;
    (void)mp_with_procargs(pid, ^(const char *block, size_t length) {
        found = mp_proc_is_daemon(path, block, length, names);
    });
    return found ? MP_GUARD_DAEMON : MP_GUARD_FREE;
}

/* ------------------------------------------------------------------------ */
/* Actions                                                                   */
/* ------------------------------------------------------------------------ */
bool mp_proc_path_protected(const char *path) {
    static const char *const prefixes[] = { "/System/Library/", "/System/DriverKit/", "/System/Cryptexes/",
                                            "/System/Volumes/Preboot/", "/usr/libexec/", "/usr/sbin/", "/sbin/" };
    static const char *const names[] = { "Finder", "Dock", "loginwindow", "cfprefsd", "bird", "WindowServer",
                                         "SystemUIServer", "ControlCenter", "launchd", "MacPulse" };
    if (!path || path[0] != '/') return true;
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(*prefixes); ++i)
        if (!strncmp(path, prefixes[i], strlen(prefixes[i]))) return true;
    if (strstr(path, "/MacPulse.app/")) return true;
    const char *name = strrchr(path, '/') + 1;
    if (!*name) return true;
    for (size_t i = 0; i < sizeof(names) / sizeof(*names); ++i)
        if (!strcasecmp(name, names[i])) return true;
    return false;
}

static bool mp_proc_same(pid_t pid, uint64_t start) {
    struct rusage_info_v6 usage;
    return pid > 1 && start && proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&usage) == 0 &&
           usage.ri_proc_start_abstime == start;
}

static bool mp_proc_actionable(pid_t pid, mp_proc_detail_t *detail) {
    struct proc_bsdinfo info;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    const uid_t me = getuid();
    if (pid <= 1 || pid == getpid() || pid == getppid() || me == 0) return false;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info) ||
        info.pbi_uid != me || info.pbi_ruid != me || info.pbi_svuid != me) return false;
    /* getpriority(PRIO_DARWIN_PROCESS) does not report a demotion that came
     * from another process. The flags do. */
    if (detail) detail->background = (info.pbi_flags & (PROC_FLAG_DARWINBG | PROC_FLAG_EXT_DARWINBG)) != 0;
    if (proc_pidpath(pid, path, sizeof(path)) <= 0 || mp_proc_path_protected(path)) return false;
    mp_guard_t guard = mp_pid_guard(pid, path);
    if (detail) {
        detail->daemon = guard == MP_GUARD_DAEMON;
        detail->policy_invalid = guard == MP_GUARD_POLICY_INVALID;
    }
    return guard == MP_GUARD_FREE;
}

void mp_proc_inspect(pid_t pid, uint64_t start_abstime, mp_proc_detail_t *out) {
    memset(out, 0, sizeof(*out));
    out->pid = pid;
    out->start_abstime = start_abstime;
    if (!mp_proc_same(pid, start_abstime)) return;
    out->actionable = mp_proc_actionable(pid, out);
    (void)mp_proc_script_name(pid, out->script, sizeof(out->script));
    out->alive = mp_proc_same(pid, start_abstime);
    if (!out->alive) {
        out->actionable = false;
        out->script[0] = '\0';
    }
}

mp_proc_result_t mp_proc_perform(pid_t pid, uint64_t start_abstime, mp_proc_action_t action) {
    if (!mp_proc_same(pid, start_abstime)) return MP_PROC_GONE;
    if (!mp_proc_actionable(pid, NULL)) return MP_PROC_PROTECTED;
    if (!mp_proc_same(pid, start_abstime)) return MP_PROC_GONE;
    int rc = -1;
    switch (action) {
    case MP_PROC_ACTION_BACKGROUND: rc = setpriority(PRIO_DARWIN_PROCESS, (id_t)pid, PRIO_DARWIN_BG); break;
    case MP_PROC_ACTION_RESTORE:    rc = setpriority(PRIO_DARWIN_PROCESS, (id_t)pid, 0); break;
    case MP_PROC_ACTION_TERMINATE:  rc = kill(pid, SIGTERM); break;
    }
    if (rc == 0) return MP_PROC_DONE;
    return errno == ESRCH ? MP_PROC_GONE : MP_PROC_FAILED;
}
