/* Exercise the private packed-record decoder under ASan/UBSan without
 * exposing binary XNU layouts in the indexer's public API. */
#include "../v2/native/mp_bulk.c"

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "test_bulk:%d: %s (errno=%d)\n", __LINE__, #expr, errno); \
    exit(1); \
} } while (0)

static void test_decoder(void) {
    /* Intentionally unaligned. Field order is the wire contract. */
    unsigned char bytes[161] = {0};
    unsigned char *data = bytes + 1;
    size_t len = sizeof(uint32_t);
#define APPEND(field) do { memcpy(data + len, &(field), sizeof(field)); len += sizeof(field); } while (0)
    attribute_set_t attrs = { .commonattr = COMMON_FIELDS, .fileattr = FILE_FIELDS };
    attrreference_t ref = { .attr_length = 6 };
    dev_t dev = 123;
    fsobj_type_t type = VREG;
    struct timespec mt = { 123456789, 0 };
    uint32_t flags = 0;
    uint64_t ino = 0x1234567812345678;
    uint32_t links = 3;
    off_t physical = 4096, logical = 123456789012;
    APPEND(attrs);
    size_t ref_pos = len;
    APPEND(ref);
    APPEND(dev);
    APPEND(type);
    APPEND(mt);
    APPEND(flags);
    APPEND(ino);
    APPEND(links);
    APPEND(physical);
    APPEND(logical);
    ref.attr_dataoffset = (int32_t)(len - ref_pos);
    memcpy(data + ref_pos, &ref, sizeof(ref));
    const char name[] = "proof";
    APPEND(name);
    uint32_t record_len = (uint32_t)len;
    memcpy(data, &record_len, sizeof(record_len));
#undef APPEND
    bulk_record_t r;
    CHECK(decode_record(data, len, &r) == 1);
    CHECK(!r.item.is_dir && r.item.dev == dev && r.item.ino == (int64_t)ino);
    CHECK(r.item.mtime == mt.tv_sec && r.item.nlink == links && !strcmp(r.name, name));
    CHECK(r.item.physical_bytes == physical && r.item.logical_bytes == logical);
    for (size_t n = 0; n < len; n++) CHECK(decode_record(data, n, &r) < 0);
    data[len-1] = 'x';
    CHECK(decode_record(data, len, &r) < 0);
    data[len-1] = 0;
    data[len-3] = '/';
    CHECK(decode_record(data, len, &r) < 0);
    data[len-3] = 0;
    CHECK(decode_record(data, len, &r) < 0);
    data[len-3] = 'o';
    const attrreference_t bad[] = {
        {-1, 6}, {0, 6}, {8, 6}, {INT32_MAX, 6},
        {ref.attr_dataoffset, 0}, {ref.attr_dataoffset, UINT32_MAX}
    };
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        memcpy(data + ref_pos, bad+i, sizeof(ref));
        CHECK(decode_record(data, len, &r) < 0);
    }

    /* No NAME follows an error record. The error immediately follows the
     * returned mask and must be consumed before inspecting any other bit. */
    attrs.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR;
    attrs.fileattr = 0;
    uint32_t error = EACCES;
    memcpy(data + sizeof(uint32_t), &attrs, sizeof(attrs));
    memcpy(data + ref_pos, &error, sizeof(error));
    CHECK(decode_record(data, ref_pos + 3, &r) < 0);
    errno = 0;
    CHECK(decode_record(data, ref_pos + 4, &r) < 0 && errno == EACCES);
}

static size_t build_record(unsigned char *data, attribute_set_t attrs, dev_t dev,
                           fsobj_type_t type, struct timespec mt, uint32_t flags,
                           uint64_t ino, uint32_t links, off_t physical, off_t logical,
                           uint32_t mntstatus, const char *name) {
    size_t len = sizeof(uint32_t);
#define APPEND(field) do { memcpy(data + len, &(field), sizeof(field)); len += sizeof(field); } while (0)
    APPEND(attrs);
    size_t ref_pos = len;
    attrreference_t ref = { .attr_length = (uint32_t)(strlen(name) + 1) };
    APPEND(ref);
    APPEND(dev);
    APPEND(type);
    APPEND(mt);
    if (attrs.commonattr & ATTR_CMN_FLAGS) APPEND(flags);
    APPEND(ino);
    if (type == VDIR) {
        if (attrs.dirattr & ATTR_DIR_MOUNTSTATUS) APPEND(mntstatus);
    } else if (type == VREG) {
        if (attrs.fileattr & ATTR_FILE_LINKCOUNT) APPEND(links);
        if (attrs.fileattr & ATTR_FILE_ALLOCSIZE) APPEND(physical);
        if (attrs.fileattr & ATTR_FILE_DATALENGTH) APPEND(logical);
    }
    ref.attr_dataoffset = (int32_t)(len - ref_pos);
    memcpy(data + ref_pos, &ref, sizeof(ref));
    memcpy(data + len, name, ref.attr_length);
    len += ref.attr_length;
    uint32_t record_len = (uint32_t)len;
    memcpy(data, &record_len, sizeof(record_len));
#undef APPEND
    return len;
}

static void test_optional_attributes(void) {
    unsigned char bytes[256] = {0};
    unsigned char *data = bytes + 1; /* intentionally unaligned */
    bulk_record_t r;
    struct timespec mt = { 1700000000, 0 };

    /* ExFAT/FAT32/FUSE VREG omitting both ATTR_CMN_FLAGS and ATTR_FILE_LINKCOUNT. */
    attribute_set_t vreg_min = { .commonattr = COMMON_REQUIRED, .fileattr = FILE_REQUIRED };
    size_t len = build_record(data, vreg_min, 42, VREG, mt, UF_HIDDEN, 9001, 7, 8192, 5000, 0, "clip.mov");
    r.flags = 0xdeadbeefu;
    r.mntstatus = 0xdeadbeefu;
    CHECK(decode_record(data, len, &r) == 1);
    CHECK(!r.item.is_dir && r.item.dev == 42 && r.item.ino == 9001 && r.item.mtime == 1700000000);
    CHECK(r.flags == 0 && r.mntstatus == 0 && r.item.nlink == 1);
    CHECK(r.item.physical_bytes == 8192 && r.item.logical_bytes == 5000 && !strcmp(r.name, "clip.mov"));
    for (size_t n = 0; n < len; n++) CHECK(decode_record(data, n, &r) < 0);

    /* VREG with ATTR_CMN_FLAGS present, ATTR_FILE_LINKCOUNT omitted. */
    attribute_set_t vreg_flags = { .commonattr = COMMON_FIELDS, .fileattr = FILE_REQUIRED };
    len = build_record(data, vreg_flags, 42, VREG, mt, UF_HIDDEN, 9002, 7, 4096, 123, 0, "hidden.bin");
    CHECK(decode_record(data, len, &r) == 1);
    CHECK(r.flags == UF_HIDDEN && r.item.nlink == 1 && r.item.ino == 9002 && !strcmp(r.name, "hidden.bin"));

    /* ExFAT/FAT32/FUSE VDIR omitting both ATTR_CMN_FLAGS and ATTR_DIR_MOUNTSTATUS. */
    attribute_set_t vdir_min = { .commonattr = COMMON_REQUIRED, .dirattr = 0 };
    len = build_record(data, vdir_min, 42, VDIR, mt, SF_FIRMLINK, 9003, 1, 0, 0, DIR_MNTSTATUS_MNTPOINT, "Folder");
    r.flags = 0xdeadbeefu;
    r.mntstatus = 0xdeadbeefu;
    CHECK(decode_record(data, len, &r) == 1);
    CHECK(r.item.is_dir && r.item.dev == 42 && r.item.ino == 9003 && r.item.mtime == 1700000000);
    CHECK(r.flags == 0 && r.mntstatus == 0 && r.item.nlink == 1 && !strcmp(r.name, "Folder"));
    for (size_t n = 0; n < len; n++) CHECK(decode_record(data, n, &r) < 0);

    /* VDIR with ATTR_DIR_MOUNTSTATUS present, ATTR_CMN_FLAGS omitted. */
    attribute_set_t vdir_mnt = { .commonattr = COMMON_REQUIRED, .dirattr = ATTR_DIR_MOUNTSTATUS };
    len = build_record(data, vdir_mnt, 42, VDIR, mt, SF_FIRMLINK, 9004, 1, 0, 0, DIR_MNTSTATUS_MNTPOINT, "SubMount");
    CHECK(decode_record(data, len, &r) == 1);
    CHECK(r.item.is_dir && r.flags == 0 && r.mntstatus == DIR_MNTSTATUS_MNTPOINT && !strcmp(r.name, "SubMount"));

    /* Mandatory identity/type/size fields must remain strict. */
    const uint32_t mandatory_common[] = {
        ATTR_CMN_RETURNED_ATTRS, ATTR_CMN_NAME, ATTR_CMN_DEVID,
        ATTR_CMN_OBJTYPE, ATTR_CMN_MODTIME, ATTR_CMN_FILEID
    };
    for (size_t i = 0; i < sizeof(mandatory_common) / sizeof(*mandatory_common); i++) {
        attribute_set_t bad = vreg_min;
        bad.commonattr &= ~mandatory_common[i];
        len = build_record(data, vreg_min, 42, VREG, mt, 0, 9005, 1, 4096, 10, 0, "strict");
        memcpy(data + sizeof(uint32_t), &bad, sizeof(bad));
        CHECK(decode_record(data, len, &r) < 0);
    }
    const uint32_t mandatory_file[] = { ATTR_FILE_ALLOCSIZE, ATTR_FILE_DATALENGTH };
    for (size_t i = 0; i < sizeof(mandatory_file) / sizeof(*mandatory_file); i++) {
        attribute_set_t bad = vreg_min;
        bad.fileattr &= ~mandatory_file[i];
        len = build_record(data, bad, 42, VREG, mt, 0, 9006, 1, 4096, 10, 0, "strict");
        CHECK(decode_record(data, len, &r) < 0);
    }
    /* Unexpected extra bits must be rejected. */
    attribute_set_t extra_cmn = { .commonattr = COMMON_FIELDS | ATTR_CMN_OWNERID, .fileattr = FILE_FIELDS };
    len = build_record(data, vreg_min, 42, VREG, mt, 0, 9007, 1, 4096, 10, 0, "extra");
    memcpy(data + sizeof(uint32_t), &extra_cmn, sizeof(extra_cmn));
    CHECK(decode_record(data, len, &r) < 0);
    attribute_set_t extra_dir = { .commonattr = COMMON_REQUIRED, .dirattr = ATTR_DIR_LINKCOUNT };
    len = build_record(data, vdir_min, 42, VDIR, mt, 0, 9008, 1, 0, 0, 0, "extra");
    memcpy(data + sizeof(uint32_t), &extra_dir, sizeof(extra_dir));
    CHECK(decode_record(data, len, &r) < 0);
    attribute_set_t extra_file = { .commonattr = COMMON_REQUIRED, .fileattr = FILE_REQUIRED | ATTR_FILE_TOTALSIZE };
    len = build_record(data, vreg_min, 42, VREG, mt, 0, 9009, 1, 4096, 10, 0, "extra");
    memcpy(data + sizeof(uint32_t), &extra_file, sizeof(extra_file));
    CHECK(decode_record(data, len, &r) < 0);
}

static int verify_root(const mp_entry_t *e, void *ctx) {
    CHECK(!strstr(e->path, "//"));
    CHECK(strcmp(e->path, "/dev"));
    if (!strcmp(e->path, "/Users") || !strcmp(e->path, "/Applications") ||
        !strcmp(e->path, "/Library")) {
        struct stat st;
        CHECK(!lstat(e->path, &st));
        CHECK(e->is_dir && st.st_dev == e->dev && (int64_t)st.st_ino == e->ino);
        ++*(int *)ctx;
    }
    return 0;
}

static void test_routes(void) {
    struct statfs device_fs = { .f_fstypename = "DeviceFS" };
    CHECK(fskit(&device_fs));
#ifdef MNT_EXT_FSKIT
    struct statfs custom_fs = { .f_fstypename = "custom", .f_flags_ext = MNT_EXT_FSKIT };
    CHECK(fskit(&custom_fs));
#endif
    char path[PATH_MAX];
    CHECK(!mp_bulk_normalize("//tmp/./a//b/", path) && !strcmp(path, "/private/tmp/a/b"));
    CHECK(mp_bulk_normalize("/a/../b", path) < 0);
    CHECK(mp_bulk_normalize("relative", path) < 0);
    mp_bulk_t *scan = mp_bulk_create("/");
    CHECK(scan && !strcmp(mp_bulk_root(scan), "/"));
    CHECK(!mp_bulk_canonical(scan, DATA_ROOT "/Users/Example", path));
    CHECK(!strcmp(path, "/Users/Example"));
    CHECK(!mp_bulk_canonical(scan, DATA_ROOT "/UsersExtra", path));
    CHECK(!strcmp(path, DATA_ROOT "/UsersExtra"));
    mp_entry_t entry;
    CHECK(mp_bulk_stat(scan, DATA_ROOT "/Users", &entry) < 0 && errno == EXDEV);
    CHECK(mp_bulk_stat(scan, "/dev", &entry) < 0 && errno == EXDEV);
    for (size_t i = 0; i < scan->mount_count; i++) {
        CHECK(check_path(scan, scan->mounts[i]) < 0 && errno == EXDEV);
    }
    mp_bulk_counts_t counts = {0};
    bulk_record_t r = { .item = { .path = "/synthetic" }, .name = "synthetic", .name_len = 9 };
    r.mntstatus = DIR_MNTSTATUS_TRIGGER;
    CHECK(!admit_directory(scan, &r, &counts));
    r.mntstatus = DIR_MNTSTATUS_MNTPOINT;
    CHECK(!admit_directory(scan, &r, &counts));
    CHECK(counts.skipped_mounts == 2);
    r.item.path = DATA_ROOT;
    CHECK(admit_directory(scan, &r, &counts));
    struct stat st;
    CHECK(!lstat(DATA_ROOT, &st));
    CHECK(r.item.dev == st.st_dev && r.item.ino == (int64_t)st.st_ino);
    int found = 0;
    CHECK(!mp_bulk_read(scan, "/", verify_root, &found, &counts));
    CHECK(found == 3 && !counts.errors && counts.skipped_mounts);
    mp_bulk_destroy(scan);
    scan = mp_bulk_create("/System");
    CHECK(scan);
    CHECK(!admit_directory(scan, &r, &counts));
    mp_bulk_destroy(scan);
}

static int verify_fixture(const mp_entry_t *e, void *ctx) {
    CHECK(!e->is_dir);
    struct stat st;
    CHECK(!lstat(e->path, &st));
    CHECK(e->physical_bytes == st.st_blocks * 512 && e->logical_bytes == st.st_size);
    CHECK(e->physical_bytes < e->logical_bytes && e->nlink == 1);
    ++*(int *)ctx;
    return 0;
}

static void test_fixture(const char *directory) {
    char base[PATH_MAX], path[PATH_MAX];
    CHECK(realpath(directory, base));
    CHECK(snprintf(path, sizeof(path), "%s/sample.data", base) < PATH_MAX);
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    CHECK(fd >= 0);
    CHECK(ftruncate(fd, 1024 * 1024 + 1) == 0);
    CHECK(close(fd) == 0);
    CHECK(snprintf(path, sizeof(path), "%s/skip.code_sign_clone", base) < PATH_MAX);
    CHECK(!mkdir(path, 0700));
    CHECK(snprintf(path, sizeof(path), "%s/link", base) < PATH_MAX);
    CHECK(!symlink("/", path));
    mp_bulk_t *scan = mp_bulk_create(base);
    CHECK(scan);
    int found = 0;
    mp_bulk_counts_t counts;
    CHECK(!mp_bulk_read(scan, base, verify_fixture, &found, &counts));
    CHECK(found == 1 && counts.skipped_clones == 1 && !counts.errors);
    mp_entry_t entry;
    CHECK(mp_bulk_stat(scan, path, &entry) < 0);
    CHECK(strlcat(path, "/Users", sizeof(path)) < sizeof(path));
    CHECK(mp_bulk_read(scan, path, verify_fixture, &found, &counts) < 0);
    CHECK(mp_bulk_stat(scan, "/Users", &entry) < 0);

    char moved[PATH_MAX];
    CHECK(snprintf(path, sizeof(path), "%s/queued", base) < PATH_MAX);
    CHECK(snprintf(moved, sizeof(moved), "%s/moved", base) < PATH_MAX);
    CHECK(!mkdir(path, 0700));
    CHECK(!mp_bulk_stat(scan, path, &entry));
    CHECK(!mp_bulk_read_checked(scan, path, entry.dev, entry.ino, verify_fixture, &found, &counts));
    CHECK(!rename(path, moved) && !mkdir(path, 0700));
    CHECK(mp_bulk_read_checked(scan, path, entry.dev, entry.ino, verify_fixture, &found, &counts) < 0);
    CHECK(errno == ESTALE && found == 1);
    mp_bulk_destroy(scan);

    /* A case-insensitive APFS lookup succeeds for both spellings. Keep
     * the FSEvents spelling for storage and accept CLI dirty paths. */
    char alternate[PATH_MAX], dirty[PATH_MAX], canonical[PATH_MAX];
    CHECK(snprintf(alternate, sizeof(alternate), "%s/QUEUED", base) < PATH_MAX);
    struct stat st;
    if (!lstat(alternate, &st)) {
        scan = mp_bulk_create(alternate);
        CHECK(scan && !strcmp(mp_bulk_root(scan), path));
        CHECK(snprintf(dirty, sizeof(dirty), "%s/child", alternate) < PATH_MAX);
        CHECK(!mp_bulk_canonical(scan, dirty, canonical));
        CHECK(strlcat(path, "/child", sizeof(path)) < sizeof(path));
        CHECK(!strcmp(canonical, path));
        CHECK(snprintf(dirty, sizeof(dirty), "%sElse/child", alternate) < PATH_MAX);
        CHECK(!mp_bulk_canonical(scan, dirty, canonical) && !strcmp(dirty, canonical));
        mp_bulk_destroy(scan);
    } else CHECK(errno == ENOENT);
}

int main(int argc, char **argv) {
    test_decoder();
    test_optional_attributes();
    test_routes();
    if (argc == 2) test_fixture(argv[1]);
    printf("mp_bulk: packed bounds, optional attrs, ATTR_CMN_ERROR, trigger, mount, firmlink identity%s OK\n",
           argc == 2 ? ", sparse file, clone, symlink, directory swap ESTALE" : "");
    return 0;
}
