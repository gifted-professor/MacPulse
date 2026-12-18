/* Inject only kernel and libproc failures. Exercise the production helpers
 * without changing any real descriptors, database contents or devices. */
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../v2/native/mp_locks.h"

static int sync_error, sync_fallback, sync_calls;
// Real descriptors are only allowed inside the staged-archive fixtures.
static bool live;
static int live_syncs, fail_sync_at, rename_error, rename_calls;
static int injected_fcntl(int fd,int command,...) {
    if (live) {
        va_list ap;
        va_start(ap,command);
        void *arg=va_arg(ap,void *);
        va_end(ap);
        if (command==F_FULLFSYNC && ++live_syncs==fail_sync_at) { errno=EIO; return -1; }
        return fcntl(fd,command,arg);
    }
    if (fd!=123 || command!=F_FULLFSYNC) abort();
    errno=sync_error;
    return sync_error ? -1:0;
}
static int injected_rename(int from,const char *a,int to,const char *b,unsigned flags) {
    rename_calls++;
    if (rename_error) { errno=rename_error; return -1; }
    return renameatx_np(from,a,to,b,flags);
}
// A volume that rounds times when the writer closes, as FAT and SMB servers do,
// and the changes that must never pass for such rounding.
enum { CLOSE_PLAIN, CLOSE_ROUND, CLOSE_GROW, CLOSE_SWAP };
static int on_close, rounded;
static int injected_close(int fd) {
    struct stat st;
    int flags=live && on_close ? fcntl(fd,F_GETFL):-1;
    if (flags>=0 && (flags&O_ACCMODE)==O_RDWR && !fstat(fd,&st) && S_ISREG(st.st_mode)) {
        char path[PATH_MAX],other[PATH_MAX];
        struct timespec times[2]={{st.st_mtimespec.tv_sec & ~1L,0},{st.st_mtimespec.tv_sec & ~1L,0}};
        if (on_close==CLOSE_ROUND) { rounded++; if (futimens(fd,times)) abort(); }
        if (on_close==CLOSE_GROW && ftruncate(fd,st.st_size+1)) abort();
        if (on_close==CLOSE_SWAP) {
            if (fcntl(fd,F_GETPATH,path) || snprintf(other,sizeof(other),"%s.other",path)>=PATH_MAX) abort();
            int copy=open(other,O_RDWR|O_CREAT|O_EXCL,0600);
            if (copy<0 || ftruncate(copy,st.st_size) || close(copy) || rename(other,path)) abort();
        }
    }
    return close(fd);
}
// Another client touches the copy while it is being read back.
static bool touch_on_read;
static ssize_t injected_read(int fd,void *buffer,size_t size) {
    char path[PATH_MAX];
    const struct timespec times[2]={{1600000000,0},{1600000000,0}};
    if (live && touch_on_read && !fcntl(fd,F_GETPATH,path) && strstr(path,"/.macpulse") && futimens(fd,times)) abort();
    return read(fd,buffer,size);
}
// VACUUM INTO runs out of space after it wrote part of its output.
static bool fail_vacuum;
static char stray_journal[PATH_MAX];
static int injected_step(sqlite3_stmt *s) {
    int rc=sqlite3_step(s);
    if (!fail_vacuum || strncmp(sqlite3_sql(s),"VACUUM INTO",11)) return rc;
    char *sql=sqlite3_expanded_sql(s),*from=strchr(sql,'\''),*to=strrchr(sql,'\'');
    if (!from || to<=from) abort();
    *to=0;
    snprintf(stray_journal,sizeof(stray_journal),"%s-journal",from+1);
    int fd=open(stray_journal,O_WRONLY|O_CREAT|O_EXCL,0600);
    if (fd<0 || close(fd)) abort();
    sqlite3_free(sql);
    return SQLITE_FULL;
}
static char watched_db[PATH_MAX];
static ino_t db_before,parent_ino;
static int parent_syncs,parent_sync_error;
static void watch_parent_sync(int fd) {
    struct stat st,db;
    if (parent_ino && !fstat(fd,&st) && st.st_ino==parent_ino) {
        // Only a sync after the new file took the name makes that name durable.
        if (stat(watched_db,&db) || db.st_ino==db_before) abort();
        parent_syncs++;
    }
}
static int injected_fsync(int fd) {
    if (live) {
        int before=parent_syncs;
        watch_parent_sync(fd);
        if (parent_syncs>before && parent_sync_error) { errno=parent_sync_error; return -1; }
        return fsync(fd);
    }
    if (fd!=123) abort();
    sync_calls++;
    if (sync_fallback) errno=sync_error;
    return sync_fallback;
}
static int db_holders=-1;
int mp_count_external_db_pids(const char *path) {
    (void)path;
    return db_holders;
}
#define fcntl injected_fcntl
#define fsync injected_fsync
#define close injected_close
#define read injected_read
#define sqlite3_step injected_step
#define renameatx_np injected_rename
#define main transfer_entry
#include "../v2/native/mp_transfer.c"
#undef main
#undef renameatx_np
#undef sqlite3_step
#undef read
#undef close
#undef fsync
#undef fcntl

static void rm_tree_path(const char *path) {
    DIR *d = opendir(path);
    if (!d) { unlink(path); return; }
    for (struct dirent *e; (e = readdir(d));) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char child[PATH_MAX];
        if (snprintf(child, sizeof(child), "%s/%s", path, e->d_name) >= (int)sizeof(child)) continue;
        struct stat st;
        if (!lstat(child, &st) && S_ISDIR(st.st_mode)) rm_tree_path(child);
        else unlink(child);
    }
    closedir(d);
    rmdir(path);
}

static bool test_return_permissions(void) {
    const char *root=getenv("MP_TEST_OUT");
    char path[PATH_MAX];
    if (snprintf(path,sizeof(path),"%s/portable-XXXXXXXX",root ? root:"build")>=PATH_MAX ||
        !mkdtemp(path)) return false;
    int dir=open(path,READ_FLAGS|O_DIRECTORY);
    int file=openat(dir,"restored",WRITE_FLAGS,0777);
    media_t media={.mapped_source=mapped_permissions("exfat")};
    struct stat source={.st_mode=S_IFREG|0777},saved;
    // A sentinel source fd ensures no untrusted ACL/xattr can be imported.
    bool ok=dir>=0 && file>=0 && mapped_permissions("msdos") && mapped_permissions("smbfs") &&
        !mapped_permissions("apfs") && !mapped_permissions("hfs") &&
        copy_metadata(-1,file,&source,&media) && !fstat(file,&saved) && (saved.st_mode&0777)==0600;
    source.st_mode=S_IFDIR|0777;
    ok=ok && copy_metadata(-1,dir,&source,&media) && !fstat(dir,&saved) && (saved.st_mode&0777)==0700;
    close_fd(file);
    close_fd(dir);
    rm_tree_path(path);
    return ok;
}

static int put(const char *dir,const char *name,const char *text) {
    char path[PATH_MAX];
    snprintf(path,sizeof(path),"%s/%s",dir,name);
    FILE *f=fopen(path,"wx");
    return f && fputs(text,f)>=0 && !fclose(f) ? 0 : -1;
}

// Names left in the archive folder, and whether any stage survived.
static int listing(const char *dir,bool *stage) {
    DIR *d=opendir(dir);
    if (!d) return -1;
    int count=0;
    *stage=false;
    for (struct dirent *e;(e=readdir(d));) {
        if (!strcmp(e->d_name,".") || !strcmp(e->d_name,"..")) continue;
        count++;
        if (!strncmp(e->d_name,".macpulse",9)) *stage=true;
    }
    closedir(d);
    return count;
}

static bool archive_once(const char *src,const char *out,const char *name,const char *fs,const char *expected) {
    error=NULL;
    live_syncs=0;
    tree_t tree={.fd=-1};
    media_t media={0};
    int parent=open(out,READ_FLAGS|O_DIRECTORY);
    bool ok=parent>=0 && set_media(&media,fs) && scan_tree(&tree,&media,src) &&
        publish(&tree,src,parent,name,&media,expected);
    close_fd(parent);
    free_tree(&tree);
    return ok;
}

#define NEED(c) do { if (!(c)) { fprintf(stderr,"FAIL line %d: %s (%s)\n",__LINE__,#c,error ? error : "-"); \
    return false; } } while (0)

static bool test_smb_stage(void) {
    const char *root=getenv("MP_TEST_OUT");
    char raw[PATH_MAX],base[PATH_MAX],src[PATH_MAX],sub[PATH_MAX],out[PATH_MAX],path[PATH_MAX];
    struct stat st;
    bool stage;
    snprintf(raw,sizeof(raw),"%s/smb-stage-XXXXXXXX",root ? root:"build");
    NEED(mkdtemp(raw) && realpath(raw,base));
    snprintf(src,sizeof(src),"%s/source",base);
    snprintf(sub,sizeof(sub),"%s/source/sub",base);
    snprintf(out,sizeof(out),"%s/out",base);
    NEED(!mkdir(src,0700) && !mkdir(sub,0700) && !mkdir(out,0700));
    NEED(!put(src,"a.txt","first") && !put(src,"b.txt","second") && !put(sub,"c.txt","third"));
    char one[PATH_MAX];
    snprintf(one,sizeof(one),"%s/a.txt",src);
    live=true;

    // A read-back, sync or digest failure removes the stage and publishes nothing.
    NEED(!archive_once(src,out,"copy","smbfs","0000"));
    NEED(!strcmp(error,"manifest_mismatch") && listing(out,&stage)==0);
    fail_sync_at=2;
    NEED(!archive_once(src,out,"copy","smbfs",NULL) && listing(out,&stage)==0);
    fail_sync_at=1;
    NEED(!archive_once(one,out,"a.txt","smbfs",NULL) && listing(out,&stage)==0);
    fail_sync_at=0;

    // Servers without an exclusive rename still never replace an existing name.
    rename_error=ENOTSUP;
    NEED(archive_once(one,out,"a.txt","smbfs",NULL) && listing(out,&stage)==1 && !stage);
    snprintf(path,sizeof(path),"%s/a.txt",out);
    NEED(!stat(path,&st) && st.st_size==5);
    ino_t before=st.st_ino;
    NEED(!archive_once(one,out,"a.txt","smbfs",NULL) && !strcmp(error,"publish_failed"));
    NEED(!stat(path,&st) && st.st_ino==before && listing(out,&stage)==1 && !stage);
    // Only missing support may fall back. A real error never does.
    rename_error=EIO;
    NEED(!archive_once(src,out,"copy","smbfs",NULL) && listing(out,&stage)==1 && !stage);
    // The fallback is limited to SMB.
    rename_error=ENOTSUP;
    NEED(!archive_once(one,out,"local","exfat",NULL) && !strcmp(error,"publish_failed"));
    NEED(listing(out,&stage)==1 && !stage);
    rename_error=0;
    NEED(archive_once(src,out,"copy","smbfs",NULL) && listing(out,&stage)==2 && !stage);
    snprintf(path,sizeof(path),"%s/copy/sub/c.txt",out);
    NEED(!stat(path,&st) && st.st_size==5);

    // A stage whose identity changed belongs to someone else and stays.
    tree_t tree={.fd=-1};
    media_t media={0};
    NEED(set_media(&media,"smbfs") && scan_tree(&tree,&media,one));
    int parent=open(out,READ_FLAGS|O_DIRECTORY);
    int made=openat(parent,"stage",WRITE_FLAGS,0600);
    NEED(made>=0 && !renameat(parent,"stage",parent,"moved") && !put(out,"stage","other"));
    discard_stage(&tree,parent,"stage",made);
    NEED(!fstatat(parent,"stage",&st,0) && st.st_size==5);
    discard_stage(&tree,parent,"moved",made);
    NEED(fstatat(parent,"moved",&st,0)<0 && errno==ENOENT);
    close_fd(made);
    close_fd(parent);
    free_tree(&tree);
    live=false;
    error=NULL;
    rm_tree_path(base);
    return true;
}

static bool deny_delete(const char *path) {
    acl_t acl=acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete,delete_child\n");
    bool ok=acl && !acl_set_file(path,ACL_TYPE_EXTENDED,acl);
    if (acl) acl_free(acl);
    return ok;
}

// No filesystem keeps the stage of a failed copy, even when the copied modes
// and ACLs would protect it.
static bool test_stage_discard(void) {
    const char *root=getenv("MP_TEST_OUT");
    char raw[PATH_MAX],base[PATH_MAX],src[PATH_MAX],sub[PATH_MAX],guarded[PATH_MAX],out[PATH_MAX];
    bool stage;
    snprintf(raw,sizeof(raw),"%s/stage-XXXXXXXX",root ? root:"build");
    NEED(mkdtemp(raw) && realpath(raw,base));
    snprintf(src,sizeof(src),"%s/source",base);
    snprintf(sub,sizeof(sub),"%s/read only",src);
    snprintf(guarded,sizeof(guarded),"%s/guarded",src);
    snprintf(out,sizeof(out),"%s/out",base);
    NEED(!mkdir(src,0700) && !mkdir(sub,0700) && !mkdir(guarded,0700) && !mkdir(out,0700));
    NEED(!put(src,"a","first") && !put(sub,"b","second") && !put(guarded,"c","third"));
    NEED(!chmod(sub,0555) && deny_delete(guarded));
    live=true;
    const char *const fs[]={"apfs","hfs","exfat","msdos","smbfs"};
    for (size_t i=0;i<sizeof(fs)/sizeof(*fs);i++) {
        fail_sync_at=0;
        NEED(!archive_once(src,out,"copy",fs[i],"0000") && !strcmp(error,"manifest_mismatch"));
        NEED(listing(out,&stage)==0);
        fail_sync_at=2;
        NEED(!archive_once(src,out,"copy",fs[i],NULL) && listing(out,&stage)==0);
    }
    fail_sync_at=0;
    // A successful copy keeps the protection it was given.
    NEED(archive_once(src,out,"copy","apfs",NULL) && listing(out,&stage)==1 && !stage);
    struct stat st;
    char kept[PATH_MAX];
    snprintf(kept,sizeof(kept),"%s/copy/read only",out);
    NEED(!stat(kept,&st) && (st.st_mode&0777)==0555);
    NEED(!chmod(kept,0700) && !chmod(sub,0700));
    live=false;
    error=NULL;
    snprintf(kept,sizeof(kept),"%s/copy/guarded",out);
    acl_t none=acl_init(0);
    NEED(none && !acl_set_file(kept,ACL_TYPE_EXTENDED,none) && !acl_set_file(guarded,ACL_TYPE_EXTENDED,none));
    acl_free(none);
    rm_tree_path(base);
    return true;
}

static bool test_portable_rebase(void) {
    const char *root=getenv("MP_TEST_OUT");
    char raw[PATH_MAX],base[PATH_MAX],src[PATH_MAX],sub[PATH_MAX],out[PATH_MAX],path[PATH_MAX];
    struct stat st;
    bool stage;
    snprintf(raw,sizeof(raw),"%s/rebase-XXXXXXXX",root ? root:"build");
    NEED(mkdtemp(raw) && realpath(raw,base));
    snprintf(src,sizeof(src),"%s/source",base);
    snprintf(sub,sizeof(sub),"%s/source/sub",base);
    snprintf(out,sizeof(out),"%s/out",base);
    NEED(!mkdir(src,0700) && !mkdir(sub,0700) && !mkdir(out,0700));
    NEED(!put(src,"a","first") && !put(sub,"b","second"));
    snprintf(path,sizeof(path),"%s/a",src);
    const struct timespec times[2]={{1700000001,123456789},{1700000001,123456789}};
    NEED(!utimensat(AT_FDCWD,path,times,0));
    live=true;
    const char *const fs[]={"exfat","msdos","smbfs"};
    for (size_t i=0;i<sizeof(fs)/sizeof(*fs);i++) {
        // Rounded times on close are this volume's normal behavior.
        on_close=CLOSE_ROUND;
        rounded=0;
        NEED(archive_once(src,out,fs[i],fs[i],NULL) && rounded>=2);
        snprintf(path,sizeof(path),"%s/%s/a",out,fs[i]);
        NEED(!stat(path,&st) && st.st_mtimespec.tv_sec==1700000000 && !st.st_mtimespec.tv_nsec && st.st_size==5);
        // Another size or another object is not.
        for (on_close=CLOSE_GROW;on_close<=CLOSE_SWAP;on_close++)
            NEED(!archive_once(src,out,"bad",fs[i],NULL) && !strcmp(error,"destination_changed"));
        // Nor is any change after the new baseline.
        on_close=CLOSE_ROUND;
        touch_on_read=true;
        NEED(!archive_once(src,out,"bad",fs[i],NULL) && !strcmp(error,"file_changed"));
        touch_on_read=false;
    }
    // Native volumes keep the strict rule.
    on_close=CLOSE_ROUND;
    NEED(!archive_once(src,out,"bad","apfs",NULL) && !strcmp(error,"destination_changed"));
    on_close=CLOSE_PLAIN;
    NEED(archive_once(src,out,"native","apfs",NULL));
    // A swapped file is not ours to delete, so one stage per portable volume stays.
    NEED(listing(out,&stage)==3+1+3 && stage);
    live=false;
    error=NULL;
    rm_tree_path(base);
    return true;
}

static bool test_vacuum_stage(void) {
    const char *root=getenv("MP_TEST_OUT");
    char raw[PATH_MAX],home[PATH_MAX],docs[PATH_MAX],cache[PATH_MAX],saved[PATH_MAX]="";
    struct stat st;
    bool stage;
    snprintf(raw,sizeof(raw),"%s/vacuum-home-XXXXXXXX",root ? root:"build");
    NEED(mkdtemp(raw) && realpath(raw,home));
    snprintf(docs,sizeof(docs),"%s/Documents",home);
    snprintf(cache,sizeof(cache),"%s/.cache/macpulse",home);
    snprintf(watched_db,sizeof(watched_db),"%s/data.sqlite",docs);
    NEED(!mkdir(docs,0700) && !stat(docs,&st));
    parent_ino=st.st_ino;
    sqlite3 *db=NULL;
    NEED(sqlite3_open(watched_db,&db)==SQLITE_OK &&
         sql_ok(db,"CREATE TABLE t(x); INSERT INTO t VALUES(zeroblob(400000)); DELETE FROM t; INSERT INTO t VALUES(7);") &&
         sqlite3_close(db)==SQLITE_OK);
    NEED(!stat(watched_db,&st));
    db_before=st.st_ino;
    const off_t size=st.st_size;
    if (getenv("HOME")) strlcpy(saved,getenv("HOME"),sizeof(saved));
    NEED(!setenv("HOME",home,1));
    live=true;
    db_holders=0;

    // The output exists but was never opened.
    error=NULL;
    fail_vacuum=true;
    NEED(!vacuum_db(watched_db) && !strcmp(error,"vacuum_into_failed") && *stray_journal);
    fail_vacuum=false;
    NEED(listing(cache,&stage)==0 && !parent_syncs);
    NEED(!stat(watched_db,&st) && st.st_ino==db_before && st.st_size==size);
    // The same after it was opened, when flushing it fails.
    error=NULL;
    fail_sync_at=1;
    live_syncs=0;
    NEED(!vacuum_db(watched_db) && listing(cache,&stage)==0 && !parent_syncs);
    NEED(!stat(watched_db,&st) && st.st_ino==db_before);
    fail_sync_at=0;

    // The folder is synced once, after the new file took the name.
    error=NULL;
    NEED(vacuum_db(watched_db) && parent_syncs==1 && listing(cache,&stage)==0);
    NEED(!stat(watched_db,&st) && st.st_ino!=db_before && st.st_size<size);
    // A folder that cannot be synced is reported, and the database stays usable.
    db_before=st.st_ino;
    parent_sync_error=EIO;
    error=NULL;
    NEED(!vacuum_db(watched_db) && !strcmp(error,"directory_sync_failed") && parent_syncs==2 && listing(cache,&stage)==0);
    parent_sync_error=0;
    NEED(sqlite3_open(watched_db,&db)==SQLITE_OK && query_text(db,"PRAGMA integrity_check;","ok") &&
         query_text(db,"SELECT x FROM t;","7") && sqlite3_close(db)==SQLITE_OK);

    live=false;
    db_holders=-1;
    external_pids=-1;
    parent_ino=0;
    error=NULL;
    NEED(*saved ? !setenv("HOME",saved,1) : !unsetenv("HOME"));
    rm_tree_path(home);
    return true;
}

static bool test_nas_red_line(void) {
    const uint64_t T=1024*GIB;
    NEED(nas_required_free(100*GIB,15)==20*GIB);       // floor
    NEED(nas_required_free(1000*GIB,15)==150*GIB);     // share of the volume
    NEED(nas_required_free(20*T,15)==250*GIB);         // ceiling
    NEED(nas_required_free(1000*GIB,3)==100*GIB);      // never below 10 percent
    NEED(nas_required_free(1000*GIB,0.0/0.0)==100*GIB);
    NEED(nas_has_room(1000*GIB,200*GIB,50*GIB,15) && !nas_has_room(1000*GIB,200*GIB,50*GIB+1,15));
    NEED(!nas_has_room(1000*GIB,10*GIB,11*GIB,15) && !nas_has_room(0,0,0,15));
    double pct=15;
    NEED(parse_pct("12.5",&pct) && pct==12.5);
    for (int i=0;i<5;i++) NEED(!parse_pct((const char *[]){"","x","12x","-1","nan"}[i],&pct) && pct==12.5);
    return true;
}

static bool test_w2_guards_and_identity(void) {
    /* 1. destination_inside_source strips /System/Volumes/Data on both sides. */
    NEED(destination_inside_source("/Users/a/src", "/System/Volumes/Data/Users/a/src/sub"));
    NEED(destination_inside_source("/System/Volumes/Data/Users/a/src", "/Users/a/src"));
    NEED(destination_inside_source("/System/Volumes/Data/Users/a/src", "/System/Volumes/Data/Users/a/src/deep"));
    NEED(!destination_inside_source("/Users/a/src", "/System/Volumes/Data/Users/a/src2"));
    NEED(!destination_inside_source("/Users/a/src", "/Users/b/src"));

    /* 2. Darwin root alias normalization (/tmp, /var, /etc, case-insensitive). */
    char buf[PATH_MAX];
    NEED(normalize_darwin_alias("/tmp/x", buf) && !strcmp(buf, "/private/tmp/x"));
    NEED(normalize_darwin_alias("/TMP/x", buf) && !strcmp(buf, "/private/tmp/x"));
    NEED(normalize_darwin_alias("/var/folders/a/b", buf) && !strcmp(buf, "/private/var/folders/a/b"));
    NEED(normalize_darwin_alias("/ETC/hosts", buf) && !strcmp(buf, "/private/etc/hosts"));
    NEED(normalize_darwin_alias("/tmp", buf) && !strcmp(buf, "/private/tmp"));
    NEED(normalize_darwin_alias("/tmp2/x", buf) && !strcmp(buf, "/tmp2/x"));
    NEED(normalize_darwin_alias("/a", buf) && !strcmp(buf, "/a"));
    NEED(normalize_darwin_alias("/private/tmp/x", buf) && !strcmp(buf, "/private/tmp/x"));

    /* 3. add_entry rejects UF_IMMUTABLE and SF_IMMUTABLE upfront. */
    {
        tree_t t = {.fd = -1};
        media_t m = {0};
        CFMutableSetRef names = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
        NEED(names != NULL);
        struct stat st = {.st_mode = S_IFREG | 0600, .st_nlink = 1, .st_flags = UF_IMMUTABLE};
        error = NULL;
        NEED(!add_entry(&t, names, "locked", &st, &m) && error && !strcmp(error, "immutable_source"));
        st.st_flags = SF_IMMUTABLE;
        error = NULL;
        NEED(!add_entry(&t, names, "syslocked", &st, &m) && error && !strcmp(error, "immutable_source"));
        CFRelease(names);
        free_tree(&t);
    }

    /* 4. Portable identity excludes volatile st_ctimespec, keeps mode/mtime/size/flags/etc. */
    {
        entry_t item = {
            .rel = "f", .key = "f",
            .before = {
                .st_dev = 10, .st_ino = 42, .st_mode = S_IFREG | 0640, .st_nlink = 1,
                .st_uid = 501, .st_gid = 20, .st_flags = 0, .st_size = 1234,
                .st_mtimespec = {1700000000, 123}, .st_ctimespec = {1700000001, 456}
            }
        };
        tree_t t = {.nodes = &item, .count = 1, .fd = -1};
        char p1[65], p2[65], s1[65], s2[65];
        identity(&t, false, true, p1);
        identity(&t, false, false, s1);
        /* Changing ONLY ctime leaves portable hash identical, changes strict hash. */
        item.before.st_ctimespec.tv_sec += 99;
        identity(&t, false, true, p2);
        identity(&t, false, false, s2);
        NEED(!strcmp(p1, p2) && strcmp(s1, s2));
        /* Changing mode, mtime, size, flags, nlink, uid, gid MUST change portable hash. */
        item.before.st_mode = S_IFREG | 0600;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_mode = S_IFREG | 0640;
        item.before.st_mtimespec.tv_sec += 1;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_mtimespec.tv_sec -= 1;
        item.before.st_size += 1;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_size -= 1;
        item.before.st_flags = UF_HIDDEN;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_flags = 0;
        item.before.st_nlink = 2;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_nlink = 1;
        item.before.st_uid = 502;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
        item.before.st_uid = 501;
        item.before.st_gid = 80;
        identity(&t, false, true, p2); NEED(strcmp(p1, p2));
    }

    /* 5. Live UF_IMMUTABLE file rejection via scan_tree and APFS copy_metadata xattr+mode+mtime. */
    {
        const char *root = getenv("MP_TEST_OUT");
        char raw[PATH_MAX], base[PATH_MAX], locked[PATH_MAX], srcf[PATH_MAX], dstf[PATH_MAX];
        snprintf(raw, sizeof(raw), "%s/w2-guard-XXXXXXXX", root ? root : "build");
        NEED(mkdtemp(raw) && realpath(raw, base));
        snprintf(locked, sizeof(locked), "%s/locked.bin", base);
        snprintf(srcf, sizeof(srcf), "%s/src.bin", base);
        snprintf(dstf, sizeof(dstf), "%s/dst.bin", base);
        NEED(!put(base, "locked.bin", "imm") && !put(base, "src.bin", "data") && !put(base, "dst.bin", "data"));
        NEED(!chflags(locked, UF_IMMUTABLE));
        tree_t t = {.fd = -1};
        media_t m = {0};
        error = NULL;
        bool scanned = scan_tree(&t, &m, locked);
        (void)chflags(locked, 0);
        free_tree(&t);
        NEED(!scanned && error && !strcmp(error, "immutable_source"));

        int sfd = open(srcf, O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC);
        int dfd = open(dstf, O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC);
        NEED(sfd >= 0 && dfd >= 0);
        const char val[] = "v1";
        NEED(!fsetxattr(sfd, "com.macpulse.w2", val, sizeof(val) - 1, 0, 0));
        NEED(!fchmod(sfd, 0640));
        struct timespec ts[2] = {{1700000123, 456000}, {1700000123, 456000}};
        NEED(!futimens(sfd, ts));
        struct stat sst, dst_st;
        NEED(!fstat(sfd, &sst));
        media_t apfs = {.name = "apfs"};
        error = NULL;
        NEED(copy_metadata(sfd, dfd, &sst, &apfs));
        NEED(!fstat(dfd, &dst_st) && (dst_st.st_mode & 0777) == 0640 &&
             dst_st.st_mtimespec.tv_sec == 1700000123 && dst_st.st_mtimespec.tv_nsec == 456000);
        char got[8] = {0};
        NEED(fgetxattr(dfd, "com.macpulse.w2", got, sizeof(got), 0, 0) == 2 && !strcmp(got, "v1"));
        close_fd(sfd);
        close_fd(dfd);
        rm_tree_path(base);
    }
    error = NULL;
    return true;
}

int main(void) {
    if (!test_nas_red_line()) return 1;
    puts("PASS NAS red line max(20 GiB, min(250 GiB, total * pct)), pct floor 10, no unsigned underflow");
    if (!test_w2_guards_and_identity()) return 1;
    puts("PASS W2 transfer guards: immutable_source, Data firmlink prefix, /tmp alias, portable identity, APFS metadata order");
    if (!test_smb_stage()) return 1;
    puts("PASS SMB stage .macpulse_part_<pid>_<ts>, removed on failure, rename fallback never replaces a name");
    if (!test_stage_discard()) return 1;
    puts("PASS failed copies leave no stage on APFS, HFS+, ExFAT, FAT32 or SMB, also with 0555 folders and deny ACLs");
    if (!test_portable_rebase()) return 1;
    puts("PASS portable times rounded on close are accepted, another size, object or later change is not, APFS stays strict");
    if (!test_vacuum_stage()) return 1;
    puts("PASS vacuum removes a partial output and its journal, syncs the folder after the switch, reports EIO");
    if (!test_return_permissions()) {
        fprintf(stderr,"portable mode policy failed %s, %s\n",error ? error:"mode",strerror(errno));
        return 1;
    }
    puts("PASS simulated FAT/ExFAT/SMB source permissions on real target files, 0600 files / 0700 directories");
    media_t disk={0};
    if (!flush_data(123,&disk) || disk.degraded || sync_calls) return 1;
    sync_error=ENOTSUP;
    if (!flush_data(123,&disk) || !disk.degraded || sync_calls!=1) return 1;
    sync_error=EIO;
    if (flush_data(123,&disk) || sync_calls!=1) return 1;
    sync_error=EINVAL;
    sync_fallback=-1;
    if (flush_data(123,&disk) || sync_calls!=2) return 1;
    media_t portable={0};
    if (!flush_directory(123,&portable) || !portable.archive || !portable.degraded) return 1;
    sync_error=EIO;
    if (flush_directory(123,&portable)) return 1;
    error=NULL;
    if (idle_db("fixture") || external_pids!=-1 || !error || strcmp(error,"external_pids_unknown")) return 1;
    puts("PASS mp_transfer F_FULLFSYNC unsupported -> degraded, directory fsync unsupported -> archive only, EIO/fsync failure and external_pids=-1 fail closed");
    return 0;
}
