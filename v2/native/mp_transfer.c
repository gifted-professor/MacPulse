// MacPulse D9. No source removal. Publication is exclusive and follows a
// successful read-back of every file. SQLite replacement is a separate path.
#define _DARWIN_C_SOURCE
#include "mp_json.h"
#include "mp_locks.h"
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/acl.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#define READ_FLAGS (O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
#define WRITE_FLAGS (O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY)
#define BUFFER_SIZE (1024 * 1024)
#define CHECK(c, why) do { if (!(c)) return fail(why); } while (0)
#define TRY(c, why) do { if (!(c)) { fail(why); goto cleanup; } } while (0)

static const char *error;
static bool fail(const char *why) {
    if (!error) error = why;
    return false;
}

typedef struct {
    const char *name;
    bool fat32, portable, archive, degraded, mapped_source;
} media_t;

typedef struct {
    char *rel, *key;
    struct stat before, copied;
    char digest[65];
} entry_t;

typedef struct {
    entry_t *nodes;
    size_t count, capacity, files, verified;
    uint64_t bytes;
    int fd;
    char identity[65], destination[65], manifest[65], archive_identity[65];
} tree_t;

static const char *boolean(bool b) { return b ? "true" : "false"; }
static void close_fd(int fd) { if (fd >= 0) close(fd); }

static bool mapped_permissions(const char *fs) {
    return !strcasecmp(fs,"msdos") || !strcasecmp(fs,"fat32") ||
           !strcasecmp(fs,"exfat") || !strcasecmp(fs,"smbfs");
}

static bool is_smb(const char *fs) { return fs && !strcasecmp(fs,"smbfs"); }

#define GIB ((uint64_t)1 << 30)
#define NAS_FREE_PCT_FLOOR 10.0
#define NAS_FREE_PCT_DEFAULT 15.0

// Space a shared NAS must keep after the archive lands. A share holds other
// people's work, so small volumes keep 20 GiB and huge ones stop at 250 GiB.
static uint64_t nas_required_free(uint64_t total,double pct) {
    if (!(pct >= NAS_FREE_PCT_FLOOR)) pct=NAS_FREE_PCT_FLOOR;
    if (pct > 100) pct=100;
    double share=(double)total*(pct/100);
    if (share <= (double)(20*GIB)) return 20*GIB;
    return share >= (double)(250*GIB) ? 250*GIB : (uint64_t)share;
}

static bool nas_has_room(uint64_t total,uint64_t avail,uint64_t bytes,double pct) {
    return total && bytes <= avail && avail-bytes >= nas_required_free(total,pct);
}

static bool set_media(media_t *m, const char *name) {
    if (!strcasecmp(name,"fat32")) name = "msdos";
    if (!strcasecmp(name,"msdos")) m->fat32 = true;
    else if (!strcasecmp(name,"smbfs")) m->archive = true;
    else CHECK(!strcasecmp(name,"exfat") || !strcasecmp(name,"apfs") ||
               !strcasecmp(name,"hfs"), "unsupported_filesystem");
    m->name = name;
    m->portable = m->fat32 || m->archive || !strcasecmp(name,"exfat");
    return true;
}

static bool flush_data(int fd, media_t *m) {
    if (fcntl(fd, F_FULLFSYNC) == 0) return true;
    CHECK(errno == EINVAL || errno == ENOTSUP || errno == ENOTTY || errno == ENOSYS,
          "media_sync_failed");
    CHECK(!fsync(fd), "fsync_failed");
    m->degraded = true;
    return true;
}

static bool flush_directory(int fd,media_t *m) {
    if (!fsync(fd)) return true;
    CHECK(errno==EINVAL || errno==ENOTSUP || errno==ENOTTY || errno==ENOSYS,
          "directory_sync_failed");
    m->degraded=true;
    m->archive=true;
    return true;
}

static bool same_inode(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static bool same_node(const struct stat *a, const struct stat *b) {
    return same_inode(a,b) && a->st_mode == b->st_mode &&
        a->st_nlink == b->st_nlink && a->st_uid == b->st_uid && a->st_gid == b->st_gid &&
        a->st_size == b->st_size && a->st_flags == b->st_flags &&
        a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec && a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec &&
        a->st_ctimespec.tv_sec == b->st_ctimespec.tv_sec && a->st_ctimespec.tv_nsec == b->st_ctimespec.tv_nsec;
}

static bool same_fd(int fd, const struct stat *expected) {
    struct stat now;
    return fd>=0 && !fstat(fd, &now) && same_node(&now, expected);
}

static bool same_at(int fd, const char *name, const struct stat *expected) {
    struct stat now;
    return !fstatat(fd, name, &now, AT_SYMLINK_NOFOLLOW_ANY) && same_node(&now, expected);
}

static bool package_component(const char *s, size_t n) {
    static const char *const suffix[] = {".app",".photoslibrary",".musiclibrary",".tvlibrary",
        ".fcpbundle",".logicx",".xcodeproj",".xcworkspace",".sparsebundle",".framework",
        ".appex",".prefpane",".qlgenerator",".bundle",".xpc",".plugin",".component",".kext"};
    for (size_t i=0; i<sizeof(suffix)/sizeof(*suffix); ++i) {
        size_t len = strlen(suffix[i]);
        if (n >= len && !strncasecmp(s+n-len, suffix[i], len)) return true;
    }
    return false;
}

static bool normalize_darwin_alias(const char *path, char out[PATH_MAX]) {
    if (!path) return false;
    size_t len = strlen(path);
    const char *canon = NULL;
    if (len >= 4 && (len == 4 || path[4] == '/')) {
        if (!strncasecmp(path, "/tmp", 4)) canon = "/private/tmp";
        else if (!strncasecmp(path, "/var", 4)) canon = "/private/var";
        else if (!strncasecmp(path, "/etc", 4)) canon = "/private/etc";
    }
    if (canon) return snprintf(out, PATH_MAX, "%s%s", canon, path + 4) < PATH_MAX;
    return strlcpy(out, path, PATH_MAX) < PATH_MAX;
}

static const char *strip_data_root(const char *path) {
    static const char prefix[] = "/System/Volumes/Data";
    size_t n = sizeof(prefix) - 1;
    if (!strncmp(path, prefix, n)) {
        if (path[n] == '/') return path + n;
        if (!path[n]) return "/";
    }
    return path;
}

static bool destination_inside_source(const char *from, const char *to) {
    from = strip_data_root(from);
    to = strip_data_root(to);
    size_t n = strlen(from);
    if (n == 1 && from[0] == '/') return to[0] == '/';
    return !strncmp(from, to, n) && (!to[n] || to[n] == '/');
}

static bool safe_path(const char *path) {
    CHECK(path && *path == '/' && path[1] && strlen(path) < PATH_MAX, "invalid_absolute_path");
    for (const char *p = path+1; ; ) {
        size_t n = strcspn(p, "/");
        CHECK(n && !(n == 1 && *p == '.') && !(n == 2 && !strncmp(p, "..",2)), "invalid_path_component");
        CHECK(!package_component(p,n), "package_locked");
        if (!p[n]) return true;
        p += n+1;
    }
}

static bool safe_name(const char *name, const media_t *m) {
    size_t n = strlen(name);
    CHECK(n && !strchr(name,'/') && strcmp(name,".") && strcmp(name,".."), "invalid_filename");
    CHECK(strncmp(name,"._",2), "appledouble");
    CHECK(!package_component(name,n), "package_locked");
    if (m->portable) {
        CHECK(!strpbrk(name,":*?\"<>|\\") && name[n-1] != '.' && name[n-1] != ' ', "invalid_portable_name");
        for (size_t i=0;i<n;i++) CHECK((unsigned char)name[i] >= 32, "invalid_portable_name");
    }
    return true;
}

// CFSet gives expected O(1) membership per directory entry. Keep original
// bytes for openat, NFC keys for comparisons across APFS/HFS/ExFAT.
static bool register_name(CFMutableSetRef names, const char *rel, bool fold, char **out) {
    CFMutableStringRef key = CFStringCreateMutable(NULL,0);
    CHECK(key,"out_of_memory");
    CFStringRef value = CFStringCreateWithCString(NULL, rel, kCFStringEncodingUTF8);
    if (!value) { CFRelease(key); return fail("invalid_utf8"); }
    CFStringAppend(key,value);
    CFRelease(value);
    CFStringNormalize(key,kCFStringNormalizationFormC);
    if (out) {
        CFIndex cap = CFStringGetMaximumSizeForEncoding(CFStringGetLength(key),kCFStringEncodingUTF8)+1;
        char *allocation = malloc(sizeof(size_t)+(size_t)cap);
        *out = allocation ? allocation+sizeof(size_t) : NULL;
        if (!*out || !CFStringGetCString(key,*out,cap,kCFStringEncodingUTF8)) {
            CFRelease(key);
            return fail("normalization_failed");
        }
    }
    if (fold) {
        CFStringFold(key,kCFCompareCaseInsensitive,NULL);
        CFStringNormalize(key,kCFStringNormalizationFormC);
    }
    bool collision = CFSetContainsValue(names,key);
    if (!collision) CFSetAddValue(names,key);
    CFRelease(key);
    return !collision || fail("name_collision");
}

static void free_tree(tree_t *tree) {
    close_fd(tree->fd);
    for (size_t i=0;i<tree->count;i++) {
        free(tree->nodes[i].rel);
        if (tree->nodes[i].key) free(tree->nodes[i].key-sizeof(size_t));
    }
    free(tree->nodes);
}

// Sort NUL-terminated UTF-8 keys by bytes with the Darwin radix primitive.
// Store the old index immediately before the key, valid across reallocations.
static bool sort_entries(tree_t *tree) {
    CHECK(tree->count <= INT_MAX,"too_many_entries");
    const unsigned char **keys=calloc(tree->count,sizeof(*keys));
    entry_t *sorted=calloc(tree->count,sizeof(*sorted));
    if (!keys || !sorted) { free(keys); free(sorted); return fail("out_of_memory"); }
    for (size_t i=0;i<tree->count;i++) {
        keys[i]=(unsigned char *)tree->nodes[i].key;
        memcpy(tree->nodes[i].key-sizeof(i),&i,sizeof(i));
    }
    if (radixsort(keys,(int)tree->count,NULL,0)) {
        free(keys); free(sorted);
        return fail("key_sort_failed");
    }
    for (size_t i=0;i<tree->count;i++) {
        size_t old;
        memcpy(&old,keys[i]-sizeof(old),sizeof(old));
        sorted[i]=tree->nodes[old];
    }
    free(keys); free(tree->nodes);
    tree->nodes=sorted;
    return true;
}

static bool add_entry(tree_t *tree, CFMutableSetRef names, const char *rel,
                      const struct stat *st, media_t *m) {
    CHECK(!S_ISLNK(st->st_mode),"symlink");
    CHECK(S_ISDIR(st->st_mode) || S_ISREG(st->st_mode),"special_file");
    CHECK(!tree->count || st->st_dev == tree->nodes[0].before.st_dev,"cross_device");
    CHECK(!(st->st_mode & (S_ISUID|S_ISGID)), "privileged_mode");
    CHECK(!(st->st_flags & (UF_IMMUTABLE | SF_IMMUTABLE)), "immutable_source");
    if (S_ISREG(st->st_mode)) {
        CHECK(st->st_nlink == 1, "hardlink");
        CHECK(!m->fat32 || st->st_size <= UINT32_MAX,"fat32_file_too_large");
        CHECK(st->st_size>=0 && (uint64_t)st->st_size <= UINT64_MAX-tree->bytes, "size_overflow");
        tree->bytes += (uint64_t)st->st_size;
        tree->files++;
    }
    if (tree->count == tree->capacity) {
        size_t cap = tree->count ? tree->count*2 : 32;
        CHECK(cap <= SIZE_MAX/sizeof(*tree->nodes),"too_many_entries");
        entry_t *nodes = realloc(tree->nodes,cap*sizeof(*nodes));
        CHECK(nodes,"out_of_memory");
        tree->nodes = nodes;
        tree->capacity = cap;
    }
    entry_t *node = &tree->nodes[tree->count++];
    *node = (entry_t){.rel=strdup(rel),.before=*st};
    CHECK(node->rel,"out_of_memory");
    return register_name(names,rel,true,&node->key);
}

static int open_entry(int fd, const entry_t *entry) {
    return *entry->rel ? openat(fd,entry->rel,READ_FLAGS) : dup(fd);
}

static void final_hex(CC_SHA256_CTX *ctx, char result[65]) {
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes,ctx);
    for (size_t i=0;i<sizeof(bytes);++i) snprintf(result+2*i,3,"%02x",bytes[i]);
}

static void field(CC_SHA256_CTX *ctx, const char *text) {
    size_t n = strlen(text);
    uint64_t len = CFSwapInt64HostToBig((uint64_t)n);
    CC_SHA256_Update(ctx,&len,sizeof(len));
    CC_SHA256_Update(ctx,text,(CC_LONG)n);
}

static void identity(tree_t *tree, bool destination, bool portable, char result[65]) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    for (size_t i=0;i<tree->count;i++) {
        const entry_t *item = tree->nodes+i;
        const struct stat *s = destination ? &item->copied : &item->before;
        const uint64_t values[] = {(uint64_t)s->st_dev,s->st_ino,s->st_mode,s->st_nlink,s->st_uid,
            s->st_gid,s->st_flags,(uint64_t)s->st_size,(uint64_t)s->st_mtimespec.tv_sec,
            (uint64_t)s->st_mtimespec.tv_nsec,(uint64_t)s->st_ctimespec.tv_sec,(uint64_t)s->st_ctimespec.tv_nsec};
        field(&ctx,item->key);
        size_t start = portable ? 1 : 0;
        size_t end = sizeof(values)/sizeof(*values) - (portable ? 2 : 0);
        for (size_t j=start; j<end; j++) {
            uint64_t n = CFSwapInt64HostToBig(values[j]);
            CC_SHA256_Update(&ctx,&n,sizeof(n));
        }
    }
    final_hex(&ctx,result);
}

static void manifest(tree_t *tree) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    for (size_t i=0;i<tree->count;++i) {
        entry_t *item = tree->nodes+i;
        bool file = S_ISREG(item->before.st_mode);
        char size[32];
        snprintf(size,sizeof(size),"%" PRId64,file ? (int64_t)item->before.st_size : (int64_t)0);
        field(&ctx,item->key);
        field(&ctx,file ? "file":"dir");
        field(&ctx,size);
        field(&ctx,"");
        field(&ctx,item->digest);
    }
    final_hex(&ctx,tree->manifest);
}

static bool scan_tree(tree_t *tree, media_t *m, const char *src) {
    bool ok=false;
    DIR *dir=NULL;
    int fd=-1;
    struct stat st;
    CFMutableSetRef names = CFSetCreateMutable(NULL,0,&kCFTypeSetCallBacks);
    CHECK(names,"out_of_memory");
    tree->fd = open(src,READ_FLAGS);
    TRY(tree->fd>=0 && !fstat(tree->fd,&st),"open_source_failed");
    TRY(add_entry(tree,names,"",&st,m),"source_rejected");
    for (size_t i=0; i<tree->count; i++) {
        if (!S_ISDIR(tree->nodes[i].before.st_mode)) continue;
        fd = open_entry(tree->fd,tree->nodes+i);
        TRY(fd>=0 && same_fd(fd,&tree->nodes[i].before),"directory_changed");
        dir = fdopendir(fd);
        TRY(dir,"open_directory_failed");
        fd = -1; // owned by dir
        for (;;) {
            errno=0;
            struct dirent *de = readdir(dir);
            if (!de) { TRY(!errno,"directory_read_failed"); break; }
            const char *name = de->d_name;
            if (!strcmp(name,".") || !strcmp(name,"..")) continue;
            TRY(safe_name(name,m),"invalid_filename");
            const char *base = tree->nodes[i].rel;
            char rel[PATH_MAX];
            TRY(snprintf(rel,sizeof(rel),"%s%s%s",base,*base ? "/" : "",name)<PATH_MAX,"path_too_long");
            TRY(!fstatat(dirfd(dir),name,&st,AT_SYMLINK_NOFOLLOW),"stat_failed");
            TRY(add_entry(tree,names,rel,&st,m),"invalid_entry");
        }
        TRY(same_fd(dirfd(dir), &tree->nodes[i].before),"directory_changed");
        closedir(dir); dir=NULL;
    }
    TRY(sort_entries(tree),"sort_failed");
    identity(tree,false,false,tree->identity);
    ok=true;
cleanup:
    if (dir) closedir(dir);
    close_fd(fd);
    CFRelease(names);
    return ok;
}

static bool recheck(const tree_t *tree, const char *src, int to) {
    CHECK(same_at(AT_FDCWD,src,&tree->nodes[0].before),"source_changed");
    for (size_t i=1;i<tree->count;i++) {
        const entry_t *item = tree->nodes+i;
        CHECK(same_at(tree->fd,item->rel,&item->before),"source_changed");
        CHECK(to<0 || same_at(to,item->rel,&item->copied),"destination_changed");
    }
    return true;
}

// A portable volume cannot represent resource forks, per-user ACLs and
// arbitrary xattrs. Never synthesize AppleDouble or authorize source removal
// for files whose original metadata could not be preserved.
static bool portable_metadata(int fd, const struct stat *s) {
    if ((S_ISREG(s->st_mode) && (s->st_mode & 0111)) || s->st_flags) return false;
    char names[1024];
    ssize_t n = flistxattr(fd,names,sizeof(names),0);
    if (n<0) return false;
    for (const char *p=names; p<names+n; p+=strlen(p)+1)
        if (strcmp(p,"com.apple.provenance")) return false;
    errno=0;
    acl_t acl = acl_get_fd_np(fd,ACL_TYPE_EXTENDED);
    if (!acl) return errno == ENOENT || errno == ENOTSUP || !errno;
    acl_entry_t entry;
    bool empty = acl_get_entry(acl,ACL_FIRST_ENTRY,&entry) != 0;
    acl_free(acl);
    return empty;
}

static bool copy_metadata(int src, int target, const struct stat *st, media_t *media) {
    struct timespec times[2] = {st->st_atimespec,st->st_mtimespec};
    if (media->portable) {
        if (!portable_metadata(src,st)) media->archive=true;
        if (futimens(target,times)) media->archive=true;
        return true;
    }
    mode_t mode=st->st_mode & 0777;
    if (media->mapped_source) {
        // FAT and network filesystems may synthesize execute bits and ACLs.
        // Only trust the data stream and timestamps on the return journey.
        mode=S_ISDIR(st->st_mode) ? 0700 : 0600;
        acl_t acl=acl_init(0);
        CHECK(acl,"acl_init_failed");
        int status=acl_set_fd_np(target,acl,ACL_TYPE_EXTENDED);
        acl_free(acl);
        CHECK(!status,"acl_clear_failed");
        CHECK(!fchmod(target,mode) && !futimens(target,times),"metadata_set_failed");
    } else {
        CHECK(!fcopyfile(src,target,NULL,COPYFILE_XATTR),"metadata_copy_failed");
        CHECK(!fchmod(target,mode) && !futimens(target,times),"metadata_set_failed");
        CHECK(!fcopyfile(src,target,NULL,COPYFILE_ACL),"metadata_copy_failed");
    }
    struct stat saved;
    CHECK(!fstat(target,&saved) && (saved.st_mode & 0777) == mode,"metadata_verification_failed");
    return true;
}

static bool stream_file(int from, int to, void *buffer, const struct stat *st, char digest[65]) {
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    off_t total=0;
    while (true) {
        ssize_t n = read(from,buffer,BUFFER_SIZE);
        if (n<0 && errno==EINTR) continue;
        CHECK(n>=0 && n<=st->st_size-total,"size_changed");
        if (!n) break;
        CC_SHA256_Update(&hash,buffer,(CC_LONG)n);
        total+=n;
        if (to<0) continue;
        for (ssize_t offset=0;offset<n;) {
            ssize_t written = write(to,(char *)buffer+offset,(size_t)(n-offset));
            if (written<0 && errno==EINTR) continue;
            CHECK(written>0,"write_failed");
            offset+=written;
        }
    }
    CHECK(total==st->st_size && same_fd(from,st),"file_changed");
    final_hex(&hash,digest);
    return true;
}

// FAT, ExFAT and SMB may round mtime or move ctime when the writer closes. Accept
// only that. The reopened file must be the very object just written, and its
// fresh attributes are the baseline for the cold read and every later check.
static bool rebase_portable(int fd,entry_t *item) {
    struct stat now;
    if (fstat(fd,&now) || !S_ISREG(now.st_mode) || !same_inode(&now,&item->copied) ||
        now.st_size!=item->before.st_size) return false;
    item->copied=now;
    return true;
}

static bool data_pass(tree_t *tree, int target, int parent, const char *stage, media_t *media) {
    int src=-1,dst=-1,verify=-1;
    bool ok=false;
    void *buffer=malloc(BUFFER_SIZE);
    CHECK(buffer,"out_of_memory");
    for (size_t i=0;i<tree->count;++i) {
        entry_t *item=tree->nodes+i;
        if (S_ISDIR(item->before.st_mode)) continue;
        src=open_entry(tree->fd,item);
        TRY(src>=0 && same_fd(src,&item->before),"source_changed");
        if (target>=0) {
            dst=*item->rel ? openat(target,item->rel,WRITE_FLAGS,0600) : dup(target);
            TRY(dst>=0 && !fstat(dst,&item->copied),"create_file_failed");
            // Disable UBC *before* any data or metadata write to this fd.
            TRY(!fcntl(dst,F_NOCACHE,1),"write_nocache_failed");
        } else {
            TRY(!fcntl(src,F_NOCACHE,1),"read_nocache_failed");
        }
        TRY(stream_file(src,dst,buffer,&item->before,item->digest),"stream_failed");
        if (dst>=0) {
            TRY(copy_metadata(src,dst,&item->before,media),"metadata_failed");
            TRY(flush_data(dst,media),"sync_failed");
            TRY(!fstat(dst,&item->copied) && item->copied.st_size==item->before.st_size,"size_mismatch");
            int status=close(dst); dst=-1;
            TRY(!status,"close_failed");
            verify=*item->rel ? open_entry(target,item) : openat(parent,stage,READ_FLAGS);
            TRY(verify>=0 && (!media->portable || rebase_portable(verify,item)) &&
                same_fd(verify,&item->copied),"destination_changed");
            TRY(!fcntl(verify,F_NOCACHE,1),"read_nocache_failed");
            char cold[65];
            TRY(stream_file(verify,-1,buffer,&item->copied,cold) && !strcmp(cold,item->digest),"sha256_mismatch");
            close(verify); verify=-1;
            tree->verified++;
        }
        close(src); src=-1;
    }
    manifest(tree);
    ok=true;
cleanup:
    close_fd(src); close_fd(dst); close_fd(verify);
    free(buffer);
    return ok;
}

static int parent_at(int root, const char *path, const char **name) {
    const char *slash=strrchr(path,'/');
    if (!slash) { *name=path; return root>=0 ? dup(root) : -1; }
    char parent[PATH_MAX];
    size_t n=(size_t)(slash-path);
    if (n>=sizeof(parent)) return -1;
    if (!n) n=1;
    memcpy(parent,path,n);
    parent[n]=0;
    *name=slash+1;
    return openat(root,parent,READ_FLAGS|O_DIRECTORY);
}

// Build in a newly created private tree. Never merge with old destinations.
// Creating each directory via a pinned parent avoids following substituted
// parent symlinks, including during a long copy to removable media.
static bool count_children(int fd,size_t *count) {
    int copy=dup(fd);
    CHECK(copy>=0,"directory_open_failed");
    DIR *dir=fdopendir(copy);
    if (!dir) { close(copy); return fail("directory_open_failed"); }
    bool ok=false;
    for (;;) {
        errno=0;
        struct dirent *de=readdir(dir);
        if (!de) { ok=!errno; break; }
        if (strcmp(de->d_name,".") && strcmp(de->d_name,"..")) (*count)++;
    }
    closedir(dir);
    return ok;
}

static bool directories(tree_t *tree,int target,media_t *media,bool finish) {
    size_t actual=1;
    for (size_t j=0;j<tree->count;++j) {
        entry_t *item=tree->nodes+(finish ? tree->count-1-j : j);
        if (!S_ISDIR(item->before.st_mode)) continue;
        if (!finish) {
            if (*item->rel) {
                const char *name;
                int parent=parent_at(target,item->rel,&name);
                CHECK(parent>=0,"parent_changed");
                int result=mkdirat(parent,name,0700);
                close(parent);
                CHECK(!result,"mkdir_failed");
            }
            int fd=open_entry(target,item);
            bool ok=fd>=0 && !fstat(fd,&item->copied) && S_ISDIR(item->copied.st_mode);
            close_fd(fd);
            CHECK(ok,"destination_changed");
        } else {
            int src=open_entry(tree->fd,item);
            int dst=open_entry(target,item);
            struct stat st;
            bool ok=src>=0 && dst>=0 && same_fd(src,&item->before) && !fstat(dst,&st) &&
                st.st_dev==item->copied.st_dev && st.st_ino==item->copied.st_ino &&
                count_children(dst,&actual) && copy_metadata(src,dst,&item->before,media) &&
                flush_directory(dst,media) && !fstat(dst,&item->copied);
            close_fd(src); close_fd(dst);
            CHECK(ok,"directory_changed");
        }
    }
    CHECK(!finish || actual==tree->count,"destination_keyset_mismatch");
    return true;
}

static bool same_object_at(int fd,const char *name,const struct stat *made) {
    struct stat now;
    return made->st_ino && !fstatat(fd,name,&now,AT_SYMLINK_NOFOLLOW_ANY) &&
        now.st_dev==made->st_dev && now.st_ino==made->st_ino &&
        (now.st_mode & S_IFMT)==(made->st_mode & S_IFMT);
}

// A copied 0555 mode or "deny delete" ACL would also protect the failed copy.
static void unlock_directory(int fd,const struct stat *made) {
    struct stat now;
    if (fd<0 || fstat(fd,&now) || !S_ISDIR(now.st_mode) || !same_inode(&now,made)) return;
    acl_t acl=acl_init(0);
    if (acl) {
        (void)acl_set_fd_np(fd,acl,ACL_TYPE_EXTENDED);
        acl_free(acl);
    }
    (void)fchmod(fd,0700);
}

// A failed copy must not leave bulk data on any volume. Remove only
// nodes this process created, children first. Anything unexpected stays.
static void discard_stage(const tree_t *tree,int parent,const char *partial,int target) {
    struct stat stage;
    if (target<0 || fstat(target,&stage) || !same_object_at(parent,partial,&stage)) return;
    unlock_directory(target,&stage);
    for (size_t i=1;i<tree->count;i++) {
        const entry_t *item=tree->nodes+i;
        if (!S_ISDIR(item->before.st_mode) || !item->copied.st_ino) continue;
        int fd=openat(target,item->rel,READ_FLAGS|O_DIRECTORY);
        unlock_directory(fd,&item->copied);
        close_fd(fd);
    }
    for (size_t i=tree->count;i-- > 1;) {
        const entry_t *item=tree->nodes+i;
        if (same_object_at(target,item->rel,&item->copied))
            (void)unlinkat(target,item->rel,S_ISDIR(item->copied.st_mode) ? AT_REMOVEDIR : 0);
    }
    (void)unlinkat(parent,partial,S_ISDIR(stage.st_mode) ? AT_REMOVEDIR : 0);
}

// Servers without an exclusive rename still get one that never replaces a
// name seen a moment ago. The caller owns this freshly created folder.
static bool rename_exclusive(int parent,const char *from,const char *to,bool smb) {
    if (!renameatx_np(parent,from,parent,to,RENAME_EXCL)) return true;
    if (!smb || (errno!=ENOTSUP && errno!=EINVAL && errno!=ENOSYS)) return false;
    struct stat existing;
    if (!fstatat(parent,to,&existing,AT_SYMLINK_NOFOLLOW) || errno!=ENOENT) return false;
    return !renameat(parent,from,parent,to);
}

static bool publish(tree_t *tree,const char *src,int parent,const char *name,
                    media_t *media,const char *expected) {
    char partial[64];
    const bool smb=is_smb(media->name);
    if (smb) snprintf(partial,sizeof(partial),".macpulse_part_%d_%" PRIu64,
                      getpid(),clock_gettime_nsec_np(CLOCK_REALTIME));
    else snprintf(partial,sizeof(partial),".macpulse-partial-%08x%08x%08x%08x",
                  arc4random(),arc4random(),arc4random(),arc4random());
    int target=-1;
    bool ok=false,published=false;
    if (S_ISDIR(tree->nodes[0].before.st_mode)) {
        CHECK(!mkdirat(parent,partial,0700),"create_stage_failed");
        target=openat(parent,partial,READ_FLAGS|O_DIRECTORY);
    } else {
        target=openat(parent,partial,WRITE_FLAGS,0600);
    }
    TRY(target>=0,"open_stage_failed");
    TRY(directories(tree,target,media,false) && data_pass(tree,target,parent,partial,media) &&
        directories(tree,target,media,true),"copy_failed");
    TRY(!expected || !strcmp(expected,tree->manifest),"manifest_mismatch");
    TRY(recheck(tree,src,target) && same_at(parent,partial,&tree->nodes[0].copied),"stage_changed");
    TRY(rename_exclusive(parent,partial,name,smb),"publish_failed");
    published=true;
    TRY(flush_directory(parent,media),"publish_sync_failed");
    TRY(!fstat(target,&tree->nodes[0].copied) && same_at(parent,name,&tree->nodes[0].copied),"publish_changed");
    identity(tree,true,false,tree->destination);
    ok=true;
cleanup:
    if (!published) discard_stage(tree,parent,partial,target);
    close_fd(target);
    return ok;
}

static bool clone_backup(const char *raw_src,const char *raw_dst) {
    char src[PATH_MAX],dst[PATH_MAX];
    CHECK(normalize_darwin_alias(raw_src,src) && normalize_darwin_alias(raw_dst,dst) &&
          safe_path(src) && safe_path(dst),"invalid_path");
    struct stat st,before;
    CHECK(!fstatat(AT_FDCWD,src,&before,AT_SYMLINK_NOFOLLOW_ANY) &&
          S_ISREG(before.st_mode) && before.st_uid==getuid(),"unsafe_source");
    uint64_t start=clock_gettime_nsec_np(CLOCK_MONOTONIC);
    int rc=clonefile(src,dst,CLONE_NOFOLLOW|CLONE_NOFOLLOW_ANY|CLONE_ACL);
    uint64_t elapsed=clock_gettime_nsec_np(CLOCK_MONOTONIC)-start;
    if (rc) return fail(errno==EXDEV ? "cross_volume_clone_unsupported" :
                        errno==EEXIST ? "already_exists" : "clone_unsupported_or_failed");
    CHECK(!fstatat(AT_FDCWD,dst,&st,AT_SYMLINK_NOFOLLOW_ANY) && st.st_dev==before.st_dev &&
          st.st_ino!=before.st_ino && st.st_size==before.st_size &&
          same_at(AT_FDCWD,src,&before),"clone_changed");
    printf("{\"ok\":true,\"clonefile\":true,\"bytes\":%" PRId64 ",\"clone_us\":%.3f}\n",
           (int64_t)st.st_size,(double)elapsed/1000);
    return true;
}

static void print_result(tree_t *tree,const media_t *media,bool copy) {
    printf("{\"ok\":true,\"bytes\":%" PRIu64 ",\"file_count\":%zu,\"dir_count\":%zu,"
           "\"archive_only\":%s,\"fs_type\":",tree->bytes,tree->files,tree->count-tree->files,
           boolean(media->archive));
    mp_json_string(media->name);
    printf(",\"permissions_restricted\":%s",boolean(copy && media->mapped_source && !media->portable));
    printf(",\"archive_identity_sha256\":\"%s\"",tree->archive_identity);
    printf(",\"media_sync\":");
    mp_json_string(copy ? (media->degraded ? "degraded" : "full") : NULL);
    printf(",\"source_identity_sha256\":\"%s\",\"destination_identity_sha256\":",tree->identity);
    mp_json_string(*tree->destination ? tree->destination : NULL);
    printf(",\"manifest_sha256\":");
    mp_json_string(*tree->manifest ? tree->manifest : NULL);
    printf(",\"verified_sha256_count\":%zu,\"write_nocache\":%s,\"read_nocache\":%s,\"verified_hashes\":[",
           tree->verified,boolean(copy && tree->verified),boolean(*tree->manifest && tree->files));
    for (size_t i=0,n=0;i<tree->count && n<3;i++) {
        entry_t *e=tree->nodes+i;
        if (!*e->digest) continue;
        if (n++) putchar(',');
        printf("{\"file\":");
        mp_json_string(e->rel);
        printf(",\"sha256\":\"%s\"}",e->digest);
    }
    puts("]}");
}

static bool check_names(const char *fs,int n,char **names) {
    media_t media={0};
    CHECK(set_media(&media,fs),"unsupported_filesystem");
    CFMutableSetRef set=CFSetCreateMutable(NULL,0,&kCFTypeSetCallBacks);
    CHECK(set,"out_of_memory");
    bool ok=true;
    for (int i=0;i<n && ok;i++)
        ok=safe_name(names[i],&media) && register_name(set,names[i],true,NULL);
    CFRelease(set);
    if (ok) puts("{\"ok\":true}");
    return ok;
}

static bool parse_pct(const char *text,double *pct) {
    char *end;
    double value=strtod(text,&end);
    if (end==text || *end || !(value>=0 && value<=100)) return false;
    *pct=value;
    return true;
}

static bool transfer(int argc,char **argv) {
    const char *op=argv[1];
    char src_buf[PATH_MAX], dst_buf[PATH_MAX];
    const bool copy=!strcmp(op,"copy"), preflight=!strcmp(op,"preflight"), hash=!strcmp(op,"hash");
    const char *name=NULL,*expected_id=NULL,*expected_hash=NULL,*fs=NULL;
    int parent=-1;
    bool ok=false;
    media_t media={0};
    tree_t tree={.fd=-1};
    struct statfs volume;
    double min_free=NAS_FREE_PCT_DEFAULT;
    CHECK(normalize_darwin_alias(argv[2],src_buf) && safe_path(src_buf),"bad_source");
    const char *src=src_buf;
    CHECK(copy || preflight || hash || !strcmp(op,"inspect"),"usage");
    CHECK(argc>=(copy || preflight ? 4:3),"usage");
    for (int i=copy||preflight ? 4:3;i<argc;i+=2) {
        CHECK(i+1<argc,"usage");
        if (preflight && !strcmp(argv[i],"--fs") && !fs) fs=argv[i+1];
        else if (copy && !strcmp(argv[i],"--expect-identity") && !expected_id) expected_id=argv[i+1];
        else if (copy && !strcmp(argv[i],"--expect-sha256") && !expected_hash) expected_hash=argv[i+1];
        else if ((copy || preflight) && !strcmp(argv[i],"--min-free-pct"))
            CHECK(parse_pct(argv[i+1],&min_free),"usage");
        else return fail("usage");
    }
    if (copy || preflight) {
        CHECK(normalize_darwin_alias(argv[3],dst_buf) && safe_path(dst_buf),"bad_target");
        parent=copy ? parent_at(AT_FDCWD,dst_buf,&name) : open(dst_buf,READ_FLAGS|O_DIRECTORY);
        TRY(parent>=0 && !fstatfs(parent,&volume),"open_target_parent_failed");
        TRY(set_media(&media,fs ? fs:volume.f_fstypename),"unsupported_filesystem");
        if (copy) {
            struct stat existing;
            TRY(fstatat(parent,name,&existing,AT_SYMLINK_NOFOLLOW)<0 && errno==ENOENT,"already_exists");
            TRY(safe_name(name,&media),"bad_target_name");
            char from[PATH_MAX],to[PATH_MAX];
            TRY(realpath(src,from) && !fcntl(parent,F_GETPATH,to),"invalid_path");
            TRY(!destination_inside_source(from,to),"destination_inside_source");
        }
    }
    TRY(safe_name(strrchr(src,'/')+1,&media),"bad_source_name");
    TRY(scan_tree(&tree,&media,src),"scan_failed");
    TRY(!expected_id || !strcmp(expected_id,tree.identity),"identity_mismatch");
    if ((copy || preflight) && is_smb(volume.f_fstypename))
        TRY(nas_has_room(volume.f_blocks*(uint64_t)volume.f_bsize,
                         volume.f_bavail*(uint64_t)volume.f_bsize,tree.bytes,min_free),"nas_min_free_space");
    if (copy) {
        struct statfs source_volume;
        TRY(!fstatfs(tree.fd,&source_volume),"source_volume_failed");
        media.mapped_source=mapped_permissions(source_volume.f_fstypename);
        TRY(publish(&tree,src,parent,name,&media,expected_hash),"copy_failed");
    } else if (hash) {
        TRY(data_pass(&tree,-1,-1,NULL,&media) && recheck(&tree,src,-1),"hash_failed");
    }
    identity(&tree,copy,true,tree.archive_identity);
    print_result(&tree,&media,copy);
    ok=true;
cleanup:
    close_fd(parent);
    free_tree(&tree);
    return ok;
}

static bool vacuum_db(const char *src);
static int external_pids=-1;

int main(int argc,char **argv) {
    umask(077);
    bool ok=false;
    if (argc==4 && !strcmp(argv[1],"clone")) ok=clone_backup(argv[2],argv[3]);
    else if (argc>=4 && !strcmp(argv[1],"check-names")) ok=check_names(argv[2],argc-3,argv+3);
    else if (argc==3 && (!strcmp(argv[1],"vacuum") || !strcmp(argv[1],"sqlite-vacuum")))
        ok=vacuum_db(argv[2]);
    else if (argc>=3) ok=transfer(argc,argv);
    if (!ok) {
        printf("{\"ok\":false,\"error\":");
        mp_json_string(error ? error : "usage");
        printf(",\"external_pids\":%d}\n",external_pids);
    }
    return ok ? 0:1;
}

// VACUUM INTO cannot run in a transaction. An exclusive connection retains
// the pager lock across ROLLBACK. A second exclusive connection pins the new
// file through publication and retirement of the old WAL/SHM names.
static bool sql_ok(sqlite3 *db,const char *query) {
    return sqlite3_exec(db,query,NULL,NULL,NULL)==SQLITE_OK;
}

static bool query_text(sqlite3 *db,const char *query,const char *expected) {
    sqlite3_stmt *s=NULL;
    const unsigned char *value;
    bool ok=sqlite3_prepare_v2(db,query,-1,&s,NULL)==SQLITE_OK &&
        sqlite3_step(s)==SQLITE_ROW && (value=sqlite3_column_text(s,0)) &&
        !strcasecmp((const char *)value,expected) && sqlite3_step(s)==SQLITE_DONE;
    return sqlite3_finalize(s)==SQLITE_OK && ok;
}

static bool open_private(sqlite3 **db,const char *path) {
    return sqlite3_open_v2(path,db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_NOFOLLOW,NULL)==SQLITE_OK &&
        sqlite3_busy_timeout(*db,3000)==SQLITE_OK &&
        sqlite3_db_config(*db,SQLITE_DBCONFIG_DEFENSIVE,1,NULL)==SQLITE_OK &&
        query_text(*db,"PRAGMA locking_mode=EXCLUSIVE;","exclusive") &&
        sql_ok(*db,"PRAGMA temp_store=MEMORY; PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL;");
}

static bool compact(sqlite3 *db,const char *output) {
    sqlite3_stmt *s=NULL;
    bool ok=sqlite3_prepare_v2(db,"VACUUM INTO ?1;",-1,&s,NULL)==SQLITE_OK &&
        sqlite3_bind_text(s,1,output,-1,SQLITE_TRANSIENT)==SQLITE_OK && sqlite3_step(s)==SQLITE_DONE;
    return sqlite3_finalize(s)==SQLITE_OK && ok;
}

static bool in_user_data(const char *home,const char *src) {
    size_t n=strlen(home);
    if (strncmp(home,src,n) || src[n]!='/') return false;
    const char *rel=src+n+1;
    static const char *const roots[]={"Documents/","Downloads/","Desktop/","Pictures/","Movies/",".cache/macpulse/"};
    bool allowed=false;
    for (size_t i=0;i<sizeof(roots)/sizeof(*roots);i++) {
        if (!strncmp(rel,roots[i],strlen(roots[i]))) {
            rel+=strlen(roots[i]);
            allowed=true;
            break;
        }
    }
    if (!allowed || *rel=='.' || strstr(rel,"/.")) return false;
    const char *name=strrchr(src,'/')+1, *ext=strrchr(name,'.');
    return ext && (!strcasecmp(ext,".sqlite") || !strcasecmp(ext,".sqlite3") || !strcasecmp(ext,".db")) &&
           strncasecmp(name,"disk_index",10) && strncasecmp(name,"app_graph",9);
}

static bool private_cache(const char *home,char cache[PATH_MAX]) {
    CHECK(strlcpy(cache,home,PATH_MAX)<PATH_MAX &&
          strlcat(cache,"/.cache",PATH_MAX)<PATH_MAX,"cache_path_failed");
    struct stat st;
    CHECK(!fstatat(AT_FDCWD,home,&st,AT_SYMLINK_NOFOLLOW_ANY) &&
          S_ISDIR(st.st_mode) && st.st_uid==getuid(),"unsafe_home");
    for (int i=0;i<2;i++) {
        if (i) CHECK(strlcat(cache,"/macpulse",PATH_MAX)<PATH_MAX,"cache_path_failed");
        CHECK(!mkdir(cache,0700) || errno==EEXIST,"cache_mkdir_failed");
        int fd=open(cache,READ_FLAGS|O_DIRECTORY);
        bool ok=fd>=0 && !fstat(fd,&st) && st.st_uid==getuid() && (!i || !fchmod(fd,0700));
        close_fd(fd);
        CHECK(ok,"unsafe_cache");
    }
    return true;
}

static bool owned_regular(const struct stat *st) {
    return S_ISREG(st->st_mode) && st->st_uid==getuid() && st->st_nlink==1;
}

typedef struct {
    char name[PATH_MAX];
    bool present;
    struct stat st;
} sidecar_t;

static bool sidecar(sidecar_t *s,const char *src,const char *suffix) {
    CHECK(snprintf(s->name,sizeof(s->name),"%s%s",src,suffix)<PATH_MAX,"path_too_long");
    s->present = !fstatat(AT_FDCWD,s->name,&s->st,AT_SYMLINK_NOFOLLOW_ANY);
    CHECK(s->present ? owned_regular(&s->st) : errno==ENOENT,"unsafe_sidecar");
    return true;
}

// SQLite may retire stale sidecars when opening/closing a database. Do not
// treat arbitrary user files with a matching suffix as disposable journals.
static bool sidecar_header(const sidecar_t *s,void *bytes,size_t n) {
    int fd=open(s->name,READ_FLAGS);
    bool ok=fd>=0 && same_fd(fd,&s->st) && read(fd,bytes,n)==(ssize_t)n && same_fd(fd,&s->st);
    close_fd(fd);
    return ok;
}

static bool valid_journal_pair(const sidecar_t *wal,const sidecar_t *shm) {
    uint32_t h[8]={0};
    // WAL header and complete frames. Reject torn or foreign journals
    // before sqlite3_open_v2 can attempt recovery or unlink their names.
    if (wal->present && wal->st.st_size) {
        if (!sidecar_header(wal,h,sizeof(h))) return false;
        uint32_t magic=ntohl(h[0]), page=ntohl(h[2]);
        if ((magic!=0x377f0682 && magic!=0x377f0683) || ntohl(h[1])!=3007000 ||
            page<512 || page>65536 || (page & (page-1)) ||
            (wal->st.st_size-32)%(page+24)) return false;
        uint32_t a=0,b=0;
        for (int i=0;i<6;i+=2) {
            a+=(magic & 1 ? ntohl(h[i]):CFSwapInt32LittleToHost(h[i]))+b;
            b+=(magic & 1 ? ntohl(h[i+1]):CFSwapInt32LittleToHost(h[i+1]))+a;
        }
        if (a!=ntohl(h[6]) || b!=ntohl(h[7])) return false;
    }
    if (shm->present) {
        // Two matching native-endian, initialized WAL-index headers.
        uint32_t index[24];
        if (!wal->present || shm->st.st_size<32768 || shm->st.st_size%32768 ||
            !sidecar_header(shm,index,sizeof(index)) || index[0]!=3007000 ||
            ((unsigned char *)index)[12]!=1 || memcmp(index,index+12,48)) return false;
        if (wal->st.st_size && memcmp(index+8,h+4,8)) return false;
        uint32_t a=0,b=0;
        for (int i=0;i<10;i+=2) { a+=index[i]+b; b+=index[i+1]+a; }
        if (index[10]!=a || index[11]!=b) return false;
    }
    return true;
}

static bool unchanged_sidecar(const sidecar_t *s) {
    if (s->present) return same_at(AT_FDCWD,s->name,&s->st);
    struct stat st;
    return fstatat(AT_FDCWD,s->name,&st,AT_SYMLINK_NOFOLLOW_ANY) && errno==ENOENT;
}

static bool same_object(const char *path,const struct stat *st) {
    struct stat now;
    return !fstatat(AT_FDCWD,path,&now,AT_SYMLINK_NOFOLLOW_ANY) &&
        owned_regular(&now) && now.st_dev==st->st_dev && now.st_ino==st->st_ino;
}

static bool retire_sidecar(const sidecar_t *s) {
    // Only a checkpointed, identity-checked SQLite sidecar may be retired.
    if (!s->present) return true;
    struct stat now;
    if (fstatat(AT_FDCWD,s->name,&now,AT_SYMLINK_NOFOLLOW_ANY)) return errno==ENOENT;
    return same_node(&now,&s->st) && !unlink(s->name);
}

// The stage is a fresh 0700 directory with a random name, so on failure these four
// names can only be ours. VACUUM INTO may stop before we ever open its output.
static void discard_compact(const char *path) {
    static const char *const suffix[]={"","-journal","-wal","-shm"};
    for (size_t i=0;i<sizeof(suffix)/sizeof(*suffix);i++) {
        char name[PATH_MAX];
        struct stat st;
        if (snprintf(name,sizeof(name),"%s%s",path,suffix[i])<PATH_MAX &&
            !fstatat(AT_FDCWD,name,&st,AT_SYMLINK_NOFOLLOW_ANY) && owned_regular(&st)) (void)unlink(name);
    }
}

static bool idle_db(const char *path) {
    external_pids=mp_count_external_db_pids(path);
    CHECK(external_pids>=0,"external_pids_unknown");
    CHECK(external_pids==0,"external_pids");
    return true;
}

static bool vacuum_db(const char *raw_src) {
    bool ok=false,staged=false;
    sqlite3 *db=NULL,*checked=NULL;
    int input=-1,output=-1,parent=-1;
    const char *raw_home=getenv("HOME");
    struct stat orig,dest;
    struct statfs fs;
    sidecar_t wal={0},shm={0},journal={0};
    unsigned char header[100];
    char home_buf[PATH_MAX],src_buf[PATH_MAX],cache[PATH_MAX],work[PATH_MAX],path[PATH_MAX];
    media_t media={0};
    CHECK(raw_home && normalize_darwin_alias(raw_home,home_buf) &&
          normalize_darwin_alias(raw_src,src_buf) &&
          safe_path(src_buf) && safe_path(home_buf) && in_user_data(home_buf,src_buf),"unreviewed_db");
    const char *home=home_buf, *src=src_buf;
    CHECK(private_cache(home,cache),"cache_failed");
    input=open(src,READ_FLAGS);
    TRY(input>=0 && !fstat(input,&orig) && owned_regular(&orig) && !fstatfs(input,&fs) &&
        (fs.f_flags & MNT_LOCAL) && !strcasecmp(fs.f_fstypename,"apfs"),"unsafe_database");
    TRY(pread(input,header,sizeof(header),0)==sizeof(header) &&
        !memcmp(header,"SQLite format 3",16),"not_sqlite");
    bool was_wal=header[18]==2 && header[19]==2;
    TRY(sidecar(&wal,src,"-wal") && sidecar(&shm,src,"-shm") && sidecar(&journal,src,"-journal") &&
        !journal.present && (was_wal || (!wal.present && !shm.present)) &&
        valid_journal_pair(&wal,&shm),"unexpected_sidecar");
    sidecar_t initial_wal=wal,initial_shm=shm;
    int64_t before=orig.st_size+(wal.present ? wal.st.st_size : 0);
    TRY(idle_db(src),"external_pids");
    TRY(!stat(cache,&dest) && orig.st_dev==dest.st_dev,"cross_volume_cache");
    TRY(snprintf(work,sizeof(work),"%s/vacuum-XXXXXXXX",cache)<PATH_MAX && mkdtemp(work) &&
        snprintf(path,sizeof(path),"%s/%s",work,strrchr(src,'/')+1)<PATH_MAX,"private_stage_failed");
    staged=true;
    // Keep the descriptor for the original open through sqlite3_close.
    // Closing a second fd on the same vnode could release POSIX locks.
    TRY(same_at(AT_FDCWD,src,&orig) && unchanged_sidecar(&wal) && unchanged_sidecar(&shm) &&
        unchanged_sidecar(&journal) && open_private(&db,src),"sqlite_open_failed");
    TRY(sqlite3_db_config(db,SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE,1,NULL)==SQLITE_OK,"checkpoint_guard_failed");
    TRY(sql_ok(db,"BEGIN IMMEDIATE;"),"database_busy");
    TRY(query_text(db,"PRAGMA quick_check;","ok"),"quick_check_failed");
    TRY(sql_ok(db,"ROLLBACK;"),"quick_check_rollback_failed");
    TRY(compact(db,path),"vacuum_into_failed");
    output=open(path,O_RDWR|O_NOFOLLOW_ANY|O_CLOEXEC);
    TRY(output>=0 && !fstat(output,&dest) && owned_regular(&dest) && dest.st_dev==orig.st_dev &&
        open_private(&checked,path),"compact_open_failed");
    TRY(query_text(checked,was_wal ? "PRAGMA journal_mode=WAL;" : "PRAGMA journal_mode=DELETE;",
                   was_wal ? "wal":"delete"),"journal_mode_failed");
    TRY(query_text(checked,"PRAGMA integrity_check;","ok"),"integrity_check_failed");
    TRY(sql_ok(checked,"BEGIN EXCLUSIVE;"),"compact_lock_failed");
    if (was_wal) {
        int frames=-1,done=-1;
        TRY(sqlite3_wal_checkpoint_v2(db,"main",SQLITE_CHECKPOINT_TRUNCATE,&frames,&done)==SQLITE_OK &&
            frames==0 && done==0,"checkpoint_failed");
    }
    TRY(sql_ok(db,"PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE;"),"exclusive_lock_failed");
    TRY(sidecar(&wal,src,"-wal") && sidecar(&shm,src,"-shm") &&
        (!wal.present || wal.st.st_size==0) && (was_wal || (!wal.present && !shm.present)) &&
        (!initial_wal.present || same_object(wal.name,&initial_wal.st)) &&
        unchanged_sidecar(&initial_shm) && unchanged_sidecar(&journal),
        "stale_sidecar");
    struct stat locked;
    TRY(!fstat(input,&locked) && same_object(src,&orig),"source_changed");
    TRY(!fcopyfile(input,output,NULL,COPYFILE_ACL|COPYFILE_XATTR) &&
        !fchmod(output,orig.st_mode & 0777) && flush_data(output,&media),"compact_sync_failed");
    TRY(idle_db(src),"external_pids");
    TRY(!fstat(output,&dest) && dest.st_size>0 && same_at(AT_FDCWD,path,&dest) &&
        unchanged_sidecar(&wal) && unchanged_sidecar(&shm) && unchanged_sidecar(&journal) &&
        same_at(AT_FDCWD,src,&locked),"database_replaced");
    const char *leaf;
    TRY((parent=parent_at(AT_FDCWD,src,&leaf))>=0,"parent_changed");
    // Both old and new pagers stay locked through the atomic switch. Do not
    // let closing the old connection checkpoint into a new name.
    TRY(!rename(path,src),"atomic_replace_failed");
    bool retired=retire_sidecar(&wal) && retire_sidecar(&shm);
    TRY(flush_directory(parent,&media),"publish_sync_failed");
    printf("{\"ok\":true,\"quick_check\":true,\"integrity_check\":true,\"external_pids\":0,"
           "\"bytes_before\":%" PRId64 ",\"bytes_after\":%" PRId64 ",\"sidecars_clean\":%s,"
           "\"media_sync\":\"%s\"}\n",before,(int64_t)dest.st_size,boolean(retired),
           media.degraded?"degraded":"full");
    ok=true;
cleanup:
    if (db) sqlite3_close(db);
    if (checked) sqlite3_close(checked);
    close_fd(input); close_fd(output); close_fd(parent);
    if (staged) {
        // Never recurse. Anything unexpected in the stage stays.
        if (!ok) discard_compact(path);
        (void)rmdir(work);
    }
    return ok;
}
