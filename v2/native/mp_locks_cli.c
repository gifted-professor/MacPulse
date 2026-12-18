#include "mp_locks.h"
#include <libproc.h>
#include <string.h>
#include "mp_json.h"

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--db") == 0) {
        int count = mp_count_external_db_pids(argv[2]);
        printf("{\"ok\":%s,\"external_pids\":%d,\"is_actively_held\":%s,\"cross_uid_unknown\":%s}\n",
               count >= 0 ? "true" : "false", count, count ? "true" : "false", count < 0 ? "true" : "false");
        return count < 0 ? 1 : 0;
    }
    bool tree = argc == 3 && !strcmp(argv[1],"--tree");
    if (!tree && (argc != 2 || !*argv[1])) { fprintf(stderr, "usage: mp_locks [--db|--tree] PATH\n"); return 2; }
    mp_lock_report_t out;
    int rc = tree ? mp_check_tree_locks(argv[2], &out) : mp_check_active_locks(argv[1], &out);
    printf("{\"ok\":%s,\"cross_uid_unknown\":%s,\"is_actively_held\":%s,"
           "\"pids_listed\":%u,\"eperm_pids\":%u,\"foreign_uid_uninspected\":%u,\"fds_checked\":%u,"
           "\"matched_pids\":%u,\"matched_fds\":%u,\"cwd_hits\":%u,\"executable_hits\":%u,"
           "\"exact_pids\":%u,\"reason\":",
           rc == 0 ? "true" : "false", out.cross_uid_unknown ? "true" : "false",
           rc || out.matched_pids || out.exact_pids ? "true" : "false", out.pids_listed, out.eperm_pids,
           out.foreign_uid_uninspected, out.fds_checked, out.matched_pids, out.matched_fds, out.cwd_hits, out.executable_hits, out.exact_pids);
    mp_json_string(out.reason);
    printf(",\"open_file_processes\":[");
    for (unsigned i = 0; i < out.names_count; ++i) {
        if (i) putchar(',');
        mp_json_string(out.names[i]);
    }
    printf("],\"holders\":[");
    for (unsigned i = 0; i < out.holders_count; ++i) {
        char name[128] = {0}, exe[PROC_PIDPATHINFO_MAXSIZE] = {0};
        (void)proc_name(out.holders[i], name, sizeof(name) - 1);
        (void)proc_pidpath(out.holders[i], exe, sizeof(exe));
        printf("%s{\"pid\":%d,\"name\":", i ? "," : "", out.holders[i]);
        mp_json_string(name);
        printf(",\"path\":");
        mp_json_string(exe);
        putchar('}');
    }
    puts("]}");
    return rc ? 1 : 0;
}
