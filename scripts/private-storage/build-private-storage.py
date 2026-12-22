#!/usr/bin/env python3
"""Build a replay-only arm64 lsteamclient from a previously built NotProton checkout."""
from pathlib import Path
import os, argparse, hashlib, json, re, subprocess, tempfile

def generate(src):
    # Drop every generated Steam Remote Storage dispatch body, including wow64.
    # Unsupported asynchronous, UGC and publication operations never reach Steam.
    methods = {
        'FileWrite':'storage_write(params->pchFile, params->pvData, params->cubData)',
        'FileRead':'storage_read(params->pchFile, params->pvData, params->cubDataToRead)',
        'FileExists':'storage_size(params->pchFile) >= 0',
        'GetFileSize':'storage_length(params->pchFile)',
        'FileDelete':'storage_delete(params->pchFile)',
        'BeginFileWriteBatch':'true', 'EndFileWriteBatch':'true',
    }
    functions = []
    origins = set()
    for source in sorted(src.glob('cppISteamRemoteStorage_*.cpp')):
        text = source.read_text()
        names = re.findall(r'^NTSTATUS (\w+)\( void \*args \)\n\{(.*?)^\}', text, re.M|re.S)
        if not names or len(names) != text.count('NTSTATUS '):
            raise ValueError(f'Unrecognized generated code in {source}')
        for name,body in names:
            origins.add(name)
            method = name.split('_')[-1]
            if method == 'SetCloudEnabledForApp':
                line = ''
            else:
                if 'params->_ret =' not in body:
                    raise ValueError(name)
                line = 'params->_ret = ' + methods.get(method, '{}') + ';'
            functions.append(f'NTSTATUS {name}(void *args) {{ auto *params = (struct {name}_params *)args; {line} return 0; }}')
    dispatch = (src/'unixlib_generated.cpp').read_text()
    required = set(re.findall(r'^\s*((?:wow64_)?ISteamRemoteStorage_\w+),', dispatch, re.M))
    for prefix in ('','wow64_'):
        name = prefix+'ISteamRemoteStorage_STEAMREMOTESTORAGE_INTERFACE_VERSION005_UpdatePublishedFile'
        origins.add(name)
        functions.append(f'NTSTATUS {name}(void *args) {{ ((struct {name}_params *)args)->_ret = 0; return 0; }}')
    if not required or origins != required:
        raise ValueError(f'Storage dispatch mismatch: {len(origins)} vs {len(required)}')
    return '\n'.join(functions)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output',type=Path)
    parser.add_argument('--notproton',type=Path,default=Path.home()/'Code/NotProton')
    parser.add_argument('--arch',choices=('arm64','x86_64'),default='arm64')
    args=parser.parse_args()
    build=args.notproton.resolve()/'scratch'/('wine-build-arm64' if args.arch=='arm64' else 'wine-build-dual')
    src=build.parent/'wine/dlls/lsteamclient'
    obj=build/'dlls/lsteamclient'
    out=args.output.resolve()
    out.mkdir(mode=0o700,parents=True)
    code=generate(src)
    objects=[obj/Path(c).with_suffix('.o') for c in re.findall(r'^\s*(\w+\.cpp)\b',(src/'Makefile.in').read_text(),re.M)
             if not c.startswith('cppISteamRemoteStorage_') and c != 'unix_steam_remote_storage_manual.cpp']
    if not objects or any(not o.is_file() for o in objects):
        raise ValueError('Build the pinned NotProton arm64 bridge first.')
    with tempfile.TemporaryDirectory() as t:
        d=Path(t)
        source=d/'storage.cpp'
        source.write_text(Path(__file__).with_name('private-storage.cpp').read_text()+'\n'+code+'\n')
        flags=['clang++','-arch',args.arch,'-mmacosx-version-min=15.0','-O2']
        subprocess.run(flags+['-I'+str(obj),'-I'+str(src),'-Iinclude','-I../wine/include',
              '-D__WINESRC__','-DSTEAM_API_EXPORTS','-Dprivate=public','-Dprotected=public','-DWINE_UNIX_LIB',
              '-fPIC','-c',source,'-o',d/'storage.o'],cwd=build,check=True)
        tests=d/'test.cpp'
        tests.write_text(source.read_text()+Path(__file__).with_name('storage-test.cpp').read_text())
        subprocess.run(flags+['-I'+str(obj),'-I'+str(src),'-Iinclude','-I../wine/include',
              '-D__WINESRC__','-DSTEAM_API_EXPORTS','-Dprivate=public','-Dprotected=public','-DWINE_UNIX_LIB',
              tests,'-o',d/'test'],cwd=build,check=True)
        with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='txrp-') as root:
            store=Path(root)/'steam-storage'
            store.mkdir(mode=0o700)
            subprocess.run([d/'test','disabled'],env={},check=True)
            subprocess.run([d/'test'],env={'TXR_STORAGE_DIR':str(store)},check=True)
        lib=out/'lsteamclient.so'
        subprocess.run(flags+['-dynamiclib','-install_name','@rpath/lsteamclient.so','-Wl,-rpath,@loader_path/',
            '-o',lib,d/'storage.o',*objects,'dlls/ntdll/ntdll.so','-Wl,-undefined,dynamic_lookup'],cwd=build,check=True)
        subprocess.run(['codesign','-fs','-',lib],check=True)
        pe=build.parent/'wine-build-dual/dlls/lsteamclient'
        files={'unix':lib, 'x86_64':pe/'x86_64-windows/lsteamclient.dll','i386':pe/'i386-windows/lsteamclient.dll'}
        manifest={name:hashlib.sha256(path.read_bytes()).hexdigest() for name,path in files.items()}
        manifest['arch']=args.arch
        manifest['methods']=len(code.splitlines())
        (out/'verified.json').write_text(json.dumps(manifest,indent=2)+'\n')
        print(len(code.splitlines()),'storage entry points replaced')
        print(hashlib.sha256(lib.read_bytes()).hexdigest(),lib)

if __name__=='__main__':
    main()
