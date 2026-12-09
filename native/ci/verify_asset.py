"""Check the actual downloadable archive, not build-directory names. Stdlib only."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import posixpath
import re
import stat
import struct
import subprocess
import tarfile
import zipfile

if __package__:
    from . import apple_macho  # Imported by the Android packager as ci.verify_asset.
else:
    import apple_macho  # Direct script execution and standalone release staging.

ASSETS = {
    'android-arm64-test-apk': 'shifr-android-arm64-test-debug.apk',
    'android-unsigned': 'shifr-android-arm64-release-unsigned.apk',
    'ios-device-unsigned': 'shifr-ios-device-arm64-unsigned.ipa',
    'ios-simulator': 'shifr-ios-simulator-universal-debug.zip',
    'macos': 'shifr-macos-universal.zip',
    'windows-full-x64': 'shifr-windows-full-x64.zip',
    'linux-arm64': 'shifr-linux-arm64.tar.gz',
    'linux-x64': 'shifr-linux-x64.tar.gz',
    'windows-lite-x86': 'shifr-windows-lite-x86.exe',
    'windows-lite-x64': 'shifr-windows-lite-x64.exe',
}
PEM = re.compile(rb'-----BEGIN (?:[A-Z0-9 ]{1,40} )?PRIVATE KEY-----[\r\n]+[A-Za-z0-9+/=\r\n]{48,}')
KEYFILE = re.compile(r'(?:\.(?:jks|keystore|p12|pfx|p8|pk8|key|pem|mobileprovision|provisionprofile)|^(?:key\.properties|\.env(?:\..*)?|id_(?:rsa|dsa|ecdsa|ed25519)))$', re.I)


def need(ok, message):
    if not ok:
        raise ValueError(message)


def version(spec):
    m = re.search(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)[ \t]*$', Path(spec).read_text(encoding='utf-8'), re.M)
    if not m:
        raise ValueError('expected explicit pubspec version X.Y.Z+N')
    return m.groups()


def check_name(name):
    parts = name.rstrip('/').split('/')
    need(all(p not in ('', '.', '..') for p in parts) and '\\' not in name and ':' not in name, f'unsafe path: {name}')
    need(not KEYFILE.search(parts[-1]), f'signing/private file: {name}')


def read_bundle(path, apple_target=None):
    # Inspect uncompressed bytes (including CRC verification for ZIP); retain just
    # the headers we need, not multiple copies of the large Flutter engine.
    headers, links, images = {}, {}, {}

    def add(name, data):
        need(name not in headers and name not in links, f'duplicate file: {name}')
        need(not PEM.search(data) and not data.startswith(b'\xfe\xed\xfe\xed'), f'private key/keystore content: {name}')
        if apple_target and data[:4] in apple_macho.MAGICS:
            images[name] = apple_macho.inspect_macho(data, apple_target, name)
        headers[name] = data if name.endswith('/Info.plist') else data[:8192]

    def link(name, dest):
        need(name not in headers and name not in links, f'duplicate link: {name}')
        resolved = posixpath.normpath(posixpath.join(posixpath.dirname(name), dest))
        need(not dest.startswith(('/', '\\')) and ':' not in dest and '\\' not in dest and
             resolved.split('/')[0] == name.split('/')[0], f'unsafe link: {name}')
        links[name] = dest

    if path.name.endswith('.tar.gz'):
        with tarfile.open(path, 'r:gz') as arc:
            for entry in arc:
                check_name(entry.name)
                if entry.isfile():
                    member = arc.extractfile(entry)
                    if member is None:
                        raise ValueError(f'unreadable: {entry.name}')
                    add(entry.name, member.read())
                elif entry.issym():
                    link(entry.name, entry.linkname)
                else:
                    need(entry.isdir(), f'unsupported TAR member: {entry.name}')
    else:
        with zipfile.ZipFile(path) as arc:
            for item in arc.infolist():
                name = item.filename
                check_name(name)
                if apple_target == 'ios-device-unsigned':
                    need('_CodeSignature' not in name.split('/'), f'signed bundle in unsigned device IPA: {name}')
                if item.is_dir():
                    continue
                data = arc.read(item)
                if stat.S_ISLNK(item.external_attr >> 16):
                    link(name, data.decode('utf-8'))
                else:
                    add(name, data)
    return headers, links, images


def apple_member(name, links):
    """Resolve an archive-local path, including Versions/Current directory links."""
    root = name.split('/')[0]
    todo, path, hops = name.split('/')[::-1], [], 0
    while todo:
        part = todo.pop()
        if part in ('', '.'):
            continue
        if part == '..':
            need(len(path) > 1, f'link outside {root}: {name}')
            path.pop()
            continue
        path.append(part)
        dest = links.get('/'.join(path))
        if dest is not None:
            hops += 1
            need(hops <= 40, f'too many archive links: {name}')
            path.pop()
            todo.extend(reversed(dest.split('/')))
    need(path and path[0] == root, f'link outside {root}: {name}')
    return '/'.join(path)


def elf(data, machine, name):
    need(data[:6] == b'\x7fELF\x02\x01' and int.from_bytes(data[18:20], 'little') == machine, f'wrong ELF architecture: {name}')


def pe_x64(data, name):
    off = int.from_bytes(data[60:64], 'little')
    need(data[:2] == b'MZ' and data[off:off+6] == b'PE\x00\x00\x64\x86', f'not PE x64: {name}')


def verify_lite(target, data):
    # Inspect the actual GUI EXE after smoke; file extensions do not identify its ABI.
    abi = {'windows-lite-x86': (0x14c, 0x10b), 'windows-lite-x64': (0x8664, 0x20b)}[target]
    need(len(data) >= 64 and data[:2] == b'MZ', 'missing DOS executable header')
    pe = struct.unpack_from('<I', data, 60)[0]
    need(64 <= pe <= len(data) - 24 and data[pe:pe+4] == b'PE\x00\x00', 'missing PE image header')
    machine, sections = struct.unpack_from('<HH', data, pe+4)
    opts, flags = struct.unpack_from('<HH', data, pe+20)
    opt = pe+24
    need(0 < sections <= 96 and opts >= 70 and opt+opts+40*sections <= len(data), 'truncated PE section table')
    magic = struct.unpack_from('<H', data, opt)[0]
    subsystem = struct.unpack_from('<H', data, opt+68)[0]
    need((machine, magic) == abi, 'wrong Windows Lite architecture')
    need(flags & 0x0002 and not flags & 0x2000 and subsystem == 2, 'not a standalone Windows GUI executable')
    need(not PEM.search(data), 'private key in executable')


def verify(target, path, expected_version=None):
    if target in ('windows-lite-x86', 'windows-lite-x64'):
        verify_lite(target, path.read_bytes())
        return
    files, links, images = read_bundle(path, target if target in apple_macho.TARGETS else None)

    def require(*names):
        for name in names:
            need(files.get(name), f'missing or empty: {name}')

    if target.startswith('android-'):
        release = target == 'android-unsigned'
        require('AndroidManifest.xml', 'classes.dex', 'assets/flutter_assets/AssetManifest.bin', 'lib/arm64-v8a/libflutter.so')
        for name in files:
            if name.startswith('lib/') and name.endswith('.so'):
                need(name.startswith('lib/arm64-v8a/'), f'not exclusively ARM64: {name}')
                elf(files[name], 183, name)
        kernel = 'assets/flutter_assets/kernel_blob.bin'
        if release:
            require('lib/arm64-v8a/libapp.so')
            need(kernel not in files, 'release APK contains debug kernel')
            need(not any(re.match(r'^META-INF/[^/]+\.(?:SF|RSA|DSA|EC)$', n, re.I) for n in files), 'v1 signature in unsigned APK')
            with zipfile.ZipFile(path) as arc, path.open('rb') as raw:
                # v2/v3 signature footer immediately precedes the central directory.
                raw.seek(arc.start_dir - 16)
                need(raw.read(16) != b'APK Sig Block 42', 'APK Signing Block in unsigned APK')
        else:
            require(kernel)
    elif target.startswith('linux-'):
        require('bundle/shifr_client', 'bundle/lib/libapp.so', 'bundle/lib/libflutter_linux_gtk.so',
                'bundle/lib/libflutter_secure_storage_linux_plugin.so', 'bundle/lib/liburl_launcher_linux_plugin.so',
                'bundle/data/icudtl.dat', 'bundle/data/flutter_assets/AssetManifest.bin')
        for name, data in files.items():
            if name == 'bundle/shifr_client' or name.startswith('bundle/lib/') and '.so' in name:
                elf(data, 183 if target == 'linux-arm64' else 62, name)
    elif target == 'windows-full-x64':
        require('shifr_client.exe', 'flutter_windows.dll', 'vcruntime140.dll', 'msvcp140.dll',
                'flutter_secure_storage_windows_plugin.dll', 'url_launcher_windows_plugin.dll',
                'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/AssetManifest.bin')
        for name, data in files.items():
            if name.lower().endswith(('.exe', '.dll')):
                pe_x64(data, name)
        elf(files['data/app.so'], 62, 'data/app.so')
    else:
        mac, device = target == 'macos', target == 'ios-device-unsigned'
        need(mac or device or target == 'ios-simulator', f'unknown target: {target}')
        base = 'shifr_client.app/Contents/' if mac else ('Payload/Runner.app/' if device else 'Runner.app/')
        require(base + 'Info.plist')
        info = plistlib.loads(files[base + 'Info.plist'])
        need(info['CFBundleIdentifier'] == 'ru.shifrsvyaz.shifrClient', 'unexpected bundle identifier')
        plat = 'MacOSX' if mac else ('iPhoneOS' if device else 'iPhoneSimulator')
        need(info['CFBundleSupportedPlatforms'] == [plat], 'wrong Apple platform')
        if not mac:
            families = info.get('UIDeviceFamily')
            need(isinstance(families, list) and all(type(n) is int for n in families) and
                 set(families) == {1, 2}, 'expected iPhone and iPad device families')
        if expected_version:
            need((info['CFBundleShortVersionString'], info['CFBundleVersion']) == expected_version, 'wrong application version')
        def member(name):
            return apple_member(name, links)

        runner = member(base + ('MacOS/' if mac else '') + info['CFBundleExecutable'])
        framework = base + 'Frameworks/'
        app = framework + 'App.framework/'
        eng = 'FlutterMacOS' if mac else 'Flutter'
        assets = app + ('Resources/' if mac else '') + 'flutter_assets/'
        require(runner, member(assets + 'AssetManifest.bin'))
        need((member(assets + 'kernel_blob.bin') in files) == (not mac and not device), 'unexpected Flutter build mode')
        need(images.get(runner) == apple_macho.EXECUTE, f'not a Mach-O executable: {runner}')
        frameworks = {app.rstrip('/'), framework + eng + '.framework'}
        for name in (*files, *links):
            parts = name.split('/')
            frameworks.update('/'.join(parts[:i+1]) for i, part in enumerate(parts) if part.endswith('.framework'))
            if name.endswith('.dylib'):
                need(images.get(member(name)) == apple_macho.DYLIB, f'not a Mach-O dylib: {name}')
        for fw in sorted(frameworks):
            binary = fw.rsplit('/', 1)[-1][:-len('.framework')]
            name = member(fw + '/' + binary)
            need(images.get(name) == apple_macho.DYLIB, f'not a Mach-O framework: {name}')
        if mac:
            require(base + '_CodeSignature/CodeResources')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=ASSETS)
    parser.add_argument('--check-only', action='store_true', help='verify the final package without writing an inventory')
    args = parser.parse_args()
    name = ASSETS[args.target]
    path = Path('dist') / name
    # Each job owns a fresh staging directory; never upload stray files.
    need(list(path.parent.iterdir()) == [path], 'dist must contain exactly the expected asset')
    if args.check_only:
        verify(args.target, path, None if args.target.startswith('windows-lite-') else version('pubspec.yaml'))
        return
    sha = os.environ.get('GITHUB_SHA', '')
    head = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], text=True).strip()
    need(re.fullmatch(r'[0-9a-f]{40}', sha) and head == sha, 'build checkout does not match the source commit')
    run, attempt = (os.environ.get(k, '') for k in ('GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT'))
    need(all(re.fullmatch(r'[1-9][0-9]*', v) for v in (run, attempt)), 'invalid build run/attempt identity')
    if args.target.startswith('windows-lite-'):
        # CI runs in windows-lite; do not infer the Rust crate version from the directory or tag.
        semver, _ = version(Path(__file__).resolve().parents[1] / 'pubspec.yaml')
        crate = Path('Cargo.toml').read_text(encoding='utf-8').split('[package]', 1)[1].split('\n[', 1)[0]
        match = re.search(r'^version\s*=\s*"([^"]+)"\s*$', crate, re.M)
        need(match and match[1] == semver, 'Windows Lite and Flutter package versions differ')
        verify(args.target, path)
    else:
        verify(args.target, path, version('pubspec.yaml'))
    record = dict(target=args.target, name=name, source=sha, runId=int(run), runAttempt=int(attempt), size=path.stat().st_size, sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    print(json.dumps(record))
    (path.parent / 'inventory.json').write_text(json.dumps([record], indent=2)+'\n', encoding='utf-8')


if __name__ == '__main__':
    main()
