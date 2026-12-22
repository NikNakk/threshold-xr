// Replay-only Wine bridge. No calls into the Steam Remote Storage interface.
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

static int storage_root()
{
    static int fd = [] {
        const char *path = getenv("TXR_STORAGE_DIR");
        if (!path || strncmp(path, "/private/tmp/txrp-", 18)) return -1;
        const char *suffix = strchr(path + 18, '/');
        if (!suffix || strcmp(suffix, "/steam-storage")) return -1;
        int dir = open(path, O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        struct stat st;
        if (dir < 0 || fstat(dir, &st) || st.st_uid != getuid() || (st.st_mode & 077)) {
            if (dir >= 0) close(dir);
            return -1;
        }
        return dir;
    }();
    return fd;
}

static bool valid(const char *name)
{
    return name && *name && *name != '.' && !strpbrk(name, "/\\:") && strlen(name) <= 200 && storage_root() >= 0;
}

static int storage_size(const char *name)
{
    struct stat st;
    if (!valid(name) || fstatat(storage_root(),name,&st,AT_SYMLINK_NOFOLLOW) ||
        !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_size > 64*1024*1024) return -1;
    return (int)st.st_size;
}
static int storage_length(const char *name) { int n = storage_size(name); return n < 0 ? 0 : n; }
static int storage_read(const char *name, void *data, int n)
{
    if (n <= 0 || !data || storage_size(name) < 0) return 0;
    int fd = openat(storage_root(),name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t count = read(fd,data,n);
    close(fd);
    return count < 0 ? 0 : (int)count;
}
static bool storage_delete(const char *name)
{
    return storage_size(name) >= 0 && !unlinkat(storage_root(), name, 0);
}
static bool storage_write(const char *name, const void *data, int n)
{
    if (!valid(name) || n < 0 || n > 64*1024*1024 || (!data && n)) return false;
    int root = storage_root();
    char temp[64];
    snprintf(temp,sizeof(temp),".txr-%08x-%08x",arc4random(),arc4random());
    int fd = openat(root,temp,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC,0600);
    if (fd < 0) return false;
    bool ok = !n || write(fd,data,n) == n;
    if (close(fd) || !ok || renameat(root,temp,root,name)) {
        unlinkat(root,temp,0);
        return false;
    }
    return true;
}

#include "unix_private.h"
