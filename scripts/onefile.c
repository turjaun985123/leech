/* Leech onefile launcher.
 *
 * The release binary is this statically linked stub with a gzipped tar
 * payload (the real Leech binary, its dynamic loader, its libraries and
 * data files) appended, plus a 32-byte footer:
 *   char magic[16] = "LEECH-ONEFILE-1\0"
 *   uint64 payload_offset, uint64 payload_size   (little-endian)
 *
 * On first run the payload is extracted to a versioned cache directory
 * (atomically, via rename) and the real binary is exec'ed through its
 * bundled loader. Later runs exec directly. No Nix, no FUSE, no tar or
 * gzip needed on the target machine.
 *
 * Build-time defines: LEECH_VERSION, LEECH_ARCH, LEECH_PAYLOAD_ID,
 * LEECH_LOADER (file name of the bundled dynamic loader).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

#ifndef LEECH_VERSION
#define LEECH_VERSION "dev"
#endif
#ifndef LEECH_ARCH
#define LEECH_ARCH "unknown"
#endif
#ifndef LEECH_PAYLOAD_ID
#define LEECH_PAYLOAD_ID "dev"
#endif
#ifndef LEECH_LOADER
#define LEECH_LOADER "ld-linux-x86-64.so.2"
#endif

static void die(const char *what) {
    fprintf(stderr, "leech: %s: %s\n", what, strerror(errno));
    exit(1);
}

static int mkdir_p(const char *path) {
    char tmp[4096];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
            tmp[i] = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
    return 0;
}

static int rm_cb(const char *path, const struct stat *st, int type,
                 struct FTW *ftw) {
    (void)st; (void)type; (void)ftw;
    return remove(path);
}

static void rm_rf(const char *path) {
    nftw(path, rm_cb, 16, FTW_DEPTH | FTW_PHYS);
}

/* ---- streaming gzip reader over the payload region ---- */
typedef struct {
    int fd;
    uint64_t remaining;
    z_stream zs;
    unsigned char in[65536];
    unsigned char out[65536];
    size_t out_pos, out_len;
    int done;
} Reader;

static int reader_fill(Reader *r) {
    if (r->done) return 0;
    r->zs.next_out = r->out;
    r->zs.avail_out = sizeof(r->out);
    while (r->zs.avail_out == sizeof(r->out)) {
        if (r->zs.avail_in == 0) {
            if (r->remaining == 0) { r->done = 1; return 0; }
            size_t want = r->remaining < sizeof(r->in)
                              ? (size_t)r->remaining : sizeof(r->in);
            ssize_t n = read(r->fd, r->in, want);
            if (n < 0) die("reading payload");
            if (n == 0) { r->done = 1; return 0; }
            r->remaining -= (uint64_t)n;
            r->zs.next_in = r->in;
            r->zs.avail_in = (uInt)n;
        }
        int rc = inflate(&r->zs, Z_NO_FLUSH);
        if (rc == Z_STREAM_END) { r->done = 1; break; }
        if (rc != Z_OK && rc != Z_BUF_ERROR) {
            fprintf(stderr, "leech: corrupt payload (inflate %d)\n", rc);
            exit(1);
        }
        if (rc == Z_BUF_ERROR && r->remaining == 0 && r->zs.avail_in == 0) {
            r->done = 1;
            break;
        }
    }
    r->out_pos = 0;
    r->out_len = sizeof(r->out) - r->zs.avail_out;
    return r->out_len > 0;
}

/* Read exactly n bytes; returns bytes read (short only at end). */
static size_t reader_read(Reader *r, unsigned char *buf, size_t n) {
    size_t got = 0;
    while (got < n) {
        if (r->out_pos >= r->out_len && !reader_fill(r)) break;
        size_t avail = r->out_len - r->out_pos;
        size_t take = avail < n - got ? avail : n - got;
        memcpy(buf + got, r->out + r->out_pos, take);
        r->out_pos += take;
        got += take;
    }
    return got;
}

static uint64_t tar_octal(const char *s, size_t n) {
    uint64_t v = 0;
    size_t i = 0;
    while (i < n && (s[i] == ' ' || s[i] == '\0')) i++;
    while (i < n && s[i] >= '0' && s[i] <= '7') {
        v = v * 8 + (uint64_t)(s[i] - '0');
        i++;
    }
    return v;
}

static int path_is_safe(const char *p) {
    if (p[0] == '/' || p[0] == '\0') return 0;
    const char *s = p;
    while (*s) {
        if ((s[0] == '.' && s[1] == '.' &&
             (s[2] == '/' || s[2] == '\0')) &&
            (s == p || s[-1] == '/'))
            return 0;
        s++;
    }
    return 1;
}

static void extract_payload(int fd, uint64_t offset, uint64_t size,
                            const char *dest) {
    if (lseek(fd, (off_t)offset, SEEK_SET) < 0) die("seeking payload");
    Reader r;
    memset(&r, 0, sizeof(r));
    r.fd = fd;
    r.remaining = size;
    if (inflateInit2(&r.zs, 15 + 16) != Z_OK) {
        fprintf(stderr, "leech: cannot initialise inflate\n");
        exit(1);
    }

    unsigned char header[512];
    for (;;) {
        if (reader_read(&r, header, 512) < 512) break;
        if (header[0] == '\0') break; /* end-of-archive blocks */

        char name[512];
        char prefix[156];
        memcpy(name, header, 100); name[100] = '\0';
        memcpy(prefix, header + 345, 155); prefix[155] = '\0';
        char path[1024];
        if (prefix[0])
            snprintf(path, sizeof(path), "%s/%s", prefix, name);
        else
            snprintf(path, sizeof(path), "%s", name);

        uint64_t fsize = tar_octal((char *)header + 124, 12);
        mode_t mode = (mode_t)tar_octal((char *)header + 100, 8) & 0777;
        char type = (char)header[156];
        char linkname[101];
        memcpy(linkname, header + 157, 100); linkname[100] = '\0';

        /* Strip leading ./ */
        char *rel = path;
        while (rel[0] == '.' && rel[1] == '/') rel += 2;
        if (rel[0] == '\0' || strcmp(rel, ".") == 0) {
            /* skip, but still consume data below */
            type = 'x';
        } else if (!path_is_safe(rel)) {
            fprintf(stderr, "leech: unsafe path in payload: %s\n", rel);
            exit(1);
        }

        char full[4096];
        snprintf(full, sizeof(full), "%s/%s", dest, rel);
        /* Bytes of tar data still to consume after handling this entry. */
        uint64_t skip = (fsize + 511) / 512 * 512;

        if (type == '5') { /* directory */
            if (mkdir_p(full) != 0) die(full);
            chmod(full, mode ? mode : 0755);
        } else if (type == '2') { /* symlink */
            char parent[4096];
            snprintf(parent, sizeof(parent), "%s", full);
            char *slash = strrchr(parent, '/');
            if (slash) { *slash = '\0'; mkdir_p(parent); }
            unlink(full);
            if (symlink(linkname, full) != 0) die(full);
        } else if (type == '1') { /* hard link */
            char target[4096];
            snprintf(target, sizeof(target), "%s/%s", dest, linkname);
            char parent[4096];
            snprintf(parent, sizeof(parent), "%s", full);
            char *slash = strrchr(parent, '/');
            if (slash) { *slash = '\0'; mkdir_p(parent); }
            unlink(full);
            if (link(target, full) != 0) die(full);
        } else if (type == '0' || type == '\0') { /* regular file */
            char parent[4096];
            snprintf(parent, sizeof(parent), "%s", full);
            char *slash = strrchr(parent, '/');
            if (slash) { *slash = '\0'; mkdir_p(parent); }
            int out = open(full, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (out < 0) die(full);
            uint64_t left = fsize;
            unsigned char buf[65536];
            while (left > 0) {
                size_t want = left < sizeof(buf) ? (size_t)left : sizeof(buf);
                size_t got = reader_read(&r, buf, want);
                if (got == 0) {
                    fprintf(stderr, "leech: truncated payload\n");
                    exit(1);
                }
                size_t written = 0;
                while (written < got) {
                    ssize_t w = write(out, buf + written, got - written);
                    if (w < 0) die(full);
                    written += (size_t)w;
                }
                left -= got;
            }
            fchmod(out, mode ? mode : 0644);
            close(out);
            skip = (512 - (fsize % 512)) % 512; /* only padding remains */
        }
        /* Consume any remaining data blocks (padding to 512). */
        unsigned char sink[8192];
        while (skip > 0) {
            size_t want = skip < sizeof(sink) ? (size_t)skip : sizeof(sink);
            if (reader_read(&r, sink, want) == 0) break;
            skip -= want;
        }
    }
    inflateEnd(&r.zs);
}

static uint64_t le64(const unsigned char *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

static void set_env_if_unset(const char *name, const char *value) {
    if (!getenv(name)) setenv(name, value, 1);
}

static void collect_vulkan_icds(void) {
    if (getenv("VK_DRIVER_FILES") || getenv("VK_ICD_FILENAMES")) return;
    const char *dirs[] = {"/etc/vulkan/icd.d", "/usr/share/vulkan/icd.d",
                          "/usr/local/share/vulkan/icd.d", NULL};
    char list[8192] = "";
    for (int i = 0; dirs[i]; i++) {
        DIR *d = opendir(dirs[i]);
        if (!d) continue;
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            size_t n = strlen(e->d_name);
            if (n < 6 || strcmp(e->d_name + n - 5, ".json") != 0) continue;
            char item[1024];
            snprintf(item, sizeof(item), "%s%s/%s", list[0] ? ":" : "",
                     dirs[i], e->d_name);
            strncat(list, item, sizeof(list) - strlen(list) - 1);
        }
        closedir(d);
    }
    const char *home = getenv("HOME");
    if (home) {
        char dir[1024];
        snprintf(dir, sizeof(dir), "%s/.local/share/vulkan/icd.d", home);
        DIR *d = opendir(dir);
        if (d) {
            struct dirent *e;
            while ((e = readdir(d)) != NULL) {
                size_t n = strlen(e->d_name);
                if (n < 6 || strcmp(e->d_name + n - 5, ".json") != 0) continue;
                char item[1200];
                snprintf(item, sizeof(item), "%s%s/%s", list[0] ? ":" : "",
                         dir, e->d_name);
                strncat(list, item, sizeof(list) - strlen(list) - 1);
            }
            closedir(d);
        }
    }
    if (list[0]) setenv("VK_DRIVER_FILES", list, 1);
}

/* The bundled loader's default search path does not include the system
 * library directories, so dlopen by bare name (Vulkan ICD drivers such as
 * libvulkan_lvp.so, and their dependencies) would fail. Add the usual
 * system directories to LD_LIBRARY_PATH. Bundled libraries still win:
 * they are found through DT_RPATH, which is searched first. Child
 * processes inherit only system directories, which is harmless. */
static void add_system_library_path(void) {
    const char *dirs[] = {"/run/opengl-driver/lib",
                          "/usr/lib/x86_64-linux-gnu",
                          "/lib/x86_64-linux-gnu",
                          "/usr/lib/aarch64-linux-gnu",
                          "/lib/aarch64-linux-gnu",
                          "/usr/lib64", "/lib64", "/usr/local/lib",
                          "/usr/lib", "/lib", NULL};
    char list[4096] = "";
    const char *existing = getenv("LD_LIBRARY_PATH");
    if (existing && existing[0]) {
        strncat(list, existing, sizeof(list) - 1);
    }
    for (int i = 0; dirs[i]; i++) {
        struct stat st;
        if (stat(dirs[i], &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (strstr(list, dirs[i])) continue;
        if (list[0]) strncat(list, ":", sizeof(list) - strlen(list) - 1);
        strncat(list, dirs[i], sizeof(list) - strlen(list) - 1);
    }
    if (list[0]) setenv("LD_LIBRARY_PATH", list, 1);
}

int main(int argc, char **argv) {
    int fd = open("/proc/self/exe", O_RDONLY);
    if (fd < 0) die("opening self");
    struct stat st;
    if (fstat(fd, &st) != 0) die("stat self");
    if (st.st_size < 32) {
        fprintf(stderr, "leech: no payload appended\n");
        return 1;
    }
    unsigned char footer[32];
    if (pread(fd, footer, 32, st.st_size - 32) != 32) die("reading footer");
    if (memcmp(footer, "LEECH-ONEFILE-1\0", 16) != 0) {
        fprintf(stderr, "leech: no payload appended\n");
        return 1;
    }
    uint64_t offset = le64(footer + 16);
    uint64_t size = le64(footer + 24);
    if (offset + size != (uint64_t)st.st_size - 32) {
        fprintf(stderr, "leech: corrupt payload footer\n");
        return 1;
    }

    char base[4096];
    const char *cache = getenv("LEECH_CACHE_DIR");
    const char *xdg = getenv("XDG_CACHE_HOME");
    const char *home = getenv("HOME");
    if (cache && cache[0])
        snprintf(base, sizeof(base), "%s", cache);
    else if (xdg && xdg[0])
        snprintf(base, sizeof(base), "%s/leech", xdg);
    else if (home && home[0])
        snprintf(base, sizeof(base), "%s/.cache/leech", home);
    else
        snprintf(base, sizeof(base), "/tmp/leech-cache-%ld", (long)getuid());

    char dest[4096], marker[4096];
    snprintf(dest, sizeof(dest), "%s/leech-%s-%s-%s", base, LEECH_VERSION,
             LEECH_ARCH, LEECH_PAYLOAD_ID);
    snprintf(marker, sizeof(marker), "%s/.complete", dest);

    if (access(marker, F_OK) != 0) {
        if (mkdir_p(base) != 0) die(base);
        char tmp[4096];
        snprintf(tmp, sizeof(tmp), "%s/.extract-XXXXXX", base);
        if (!mkdtemp(tmp)) die("creating extraction directory");
        extract_payload(fd, offset, size, tmp);
        char tmp_marker[4096];
        snprintf(tmp_marker, sizeof(tmp_marker), "%s/.complete", tmp);
        int m = open(tmp_marker, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (m >= 0) close(m);
        if (rename(tmp, dest) != 0) {
            /* Another process may have published first. */
            rm_rf(tmp);
            if (access(marker, F_OK) != 0) die("publishing extraction");
        }
    }
    close(fd);

    char loader[4096], program[4096], path[4096];
    snprintf(loader, sizeof(loader), "%s/lib/%s", dest, LEECH_LOADER);
    snprintf(program, sizeof(program), "%s/bin/leech.bin", dest);

    snprintf(path, sizeof(path), "%s/share/X11/xkb", dest);
    if (access(path, F_OK) == 0) set_env_if_unset("XKB_CONFIG_ROOT", path);
    snprintf(path, sizeof(path), "%s/share/fontconfig/fonts.conf", dest);
    set_env_if_unset("FONTCONFIG_FILE", path);
    if (access("/usr/lib/locale/locale-archive", F_OK) == 0)
        set_env_if_unset("LOCALE_ARCHIVE", "/usr/lib/locale/locale-archive");
    collect_vulkan_icds();
    add_system_library_path();

    char **args = malloc(sizeof(char *) * (size_t)(argc + 2));
    if (!args) die("allocating arguments");
    args[0] = loader;
    args[1] = program;
    for (int i = 1; i < argc; i++) args[i + 1] = argv[i];
    args[argc + 1] = NULL;
    execv(loader, args);
    die(loader);
    return 1;
}
