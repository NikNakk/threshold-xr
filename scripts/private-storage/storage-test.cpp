// Exercise the generated Unix ABI without starting Wine or Steam.
#include <assert.h>
#define STORAGE(name) ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_##name
int main(int argc, char **argv)
{
    struct ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_FileWrite_params w = {};
    w.pchFile = "PlayerProfile.dat";
    w.pvData = "sample";
    w.cubData = 6;
    STORAGE(FileWrite)(&w);
    if (argc > 1) { assert(!w._ret); return 0; }
    assert(w._ret);
    char buf[10] = {};
    struct ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_FileRead_params r = {};
    r.pchFile = w.pchFile;
    r.pvData = buf;
    r.cubDataToRead = sizeof(buf);
    STORAGE(FileRead)(&r);
    assert(r._ret == 6 && strcmp(buf,"sample")==0);
    assert(!storage_write("../escape",buf,6));
    assert(!storage_write("/tmp/escape",buf,6));
    assert(!storage_write("a\\b",buf,6));
    assert(!storage_write("a/b",buf,6));
    assert(storage_size("PlayerProfile.dat")==6);
    assert(storage_delete(w.pchFile));
    assert(!storage_delete(w.pchFile));
    struct ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_FileWriteAsync_params async = {};
    async._ret = 1;
    STORAGE(FileWriteAsync)(&async);
    assert(!async._ret);
    struct wow64_ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_IsCloudEnabledForApp_params cloud = {};
    cloud._ret = true;
    wow64_ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION016_IsCloudEnabledForApp(&cloud);
    assert(!cloud._ret);
    return 0;
}
