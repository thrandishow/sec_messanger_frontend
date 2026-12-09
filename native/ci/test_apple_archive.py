"""Portable Apple archive format fixtures. These headers are not runnable apps."""
from pathlib import Path
import os
import plistlib
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

import verify_asset as gate


ARM, INTEL = 0x0100000c, 0x01000007
MAC, IOS, SIM = 1, 2, 7
DEVICE, SIMULATOR, MACOS = 'ios-device-unsigned', 'ios-simulator', 'macos'
APP = 'Frameworks/App.framework/App'
ENGINE = 'Frameworks/Flutter.framework/Flutter'
PLUGIN = 'Frameworks/Example.framework/Example'


def signature(flags=2, cms=b''):
    # Header markers only. Native codesign, not this fixture, verifies hashes.
    cd = struct.pack('>11I', 0xfade0c02, 44, 0x20001, flags, 0, 0, 0, 0, 0, 0, 0)
    wrapper = struct.pack('>II', 0xfade0b01, 8 + len(cms)) + cms
    return struct.pack('>7I', 0xfade0cc0, 28 + len(cd) + len(wrapper), 2,
                       0, 28, 0x10000, 28 + len(cd)) + cd + wrapper


def thin(cpu, platform, kind=6, *, legacy=False, sig=None):
    if legacy:
        cmd = struct.pack('<4I', 0x24 if platform == MAC else 0x25, 16, 10 << 16, 10 << 16)
    else:
        cmd = struct.pack('<6I', 0x32, 24, platform, 15 << 16, 15 << 16, 0)
    if sig is None:
        sig = signature() if platform == MAC or (platform == SIM and cpu == ARM) else b''
    if sig:
        cmd += struct.pack('<4I', 0x1d, 16, 32 + len(cmd) + 16, len(sig))
    return struct.pack('<8I', 0xfeedfacf, cpu, 3 if cpu == INTEL else 0, kind,
                       2 if sig else 1, len(cmd), 0, 0) + cmd + sig


def fat(*slices, wide=False):
    # Real lipo output commonly places even the FIRST slice past the 8 KiB preview.
    raw = bytearray(struct.pack('>II', 0xcafebabf if wide else 0xcafebabe, len(slices)))
    out = bytearray()
    for blob in slices:
        cpu, subtype = struct.unpack_from('<II', blob, 4)
        off = (len(out) // 16384 + 1) * 16384
        out.extend(bytes(off - len(out)))
        out.extend(blob)
        raw.extend(struct.pack('>IIQQII', cpu, subtype, off, len(blob), 14, 0) if wide else
                   struct.pack('>IIIII', cpu, subtype, off, len(blob), 14))
    out[:len(raw)] = raw
    return bytes(out)


class AppleArchiveTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def run_packager(self, target):
        # Skip only Flutter; use the actual package script, archives and host tools.
        ci = Path(__file__).resolve().parent
        if not (self.root / 'ci').exists():
            (self.root / 'ci').symlink_to(ci, target_is_directory=True)
            (self.root / 'pubspec.yaml').write_text('version: 1.0.0+1\n')
            tool = self.root / 'flutter'
            tool.write_text('#!/bin/sh\nexit 0\n')
            tool.chmod(0o755)
        env = {**os.environ, 'PATH': str(self.root) + os.pathsep + os.environ['PATH'], 'TMPDIR': str(self.root)}
        return subprocess.run(['bash', str(ci / 'package-apple.sh'), target], cwd=self.root, env=env,
                              capture_output=True, text=True)

    def archive(self, target, overrides=(), families=(1, 2), fw_version='A', drop=()):
        mac, dev = target == MACOS, target == DEVICE
        plat = MAC if mac else IOS if dev else SIM
        base = 'shifr_client.app/Contents/' if mac else 'Payload/Runner.app/' if dev else 'Runner.app/'
        exe = 'shifr_client' if mac else 'Runner'
        info = dict(CFBundleIdentifier='ru.shifrsvyaz.shifrClient', CFBundleExecutable=exe,
                    CFBundleSupportedPlatforms=[{MAC: 'MacOSX', IOS: 'iPhoneOS', SIM: 'iPhoneSimulator'}[plat]],
                    UIDeviceFamily=list(families), CFBundleShortVersionString='1.0.0', CFBundleVersion='1')

        def image(kind):
            arm = thin(ARM, plat, kind)
            return arm if dev else fat(arm, thin(INTEL, plat, kind))

        files = {'Info.plist': plistlib.dumps(info), ('MacOS/' if mac else '') + exe: image(2)}
        if mac:
            files['_CodeSignature/CodeResources'] = plistlib.dumps({'files2': {}})
        links = {}
        for name in ('App', 'FlutterMacOS' if mac else 'Flutter'):
            fw = f'Frameworks/{name}.framework/'
            physical = fw + (f'Versions/{fw_version}/' if mac else '')
            files[physical + name] = image(6)
            if mac:
                links.update({fw + name: 'Versions/Current/' + name, fw + 'Versions/Current': fw_version,
                              fw + 'Resources': 'Versions/Current/Resources'})
            if name == 'App':
                assets = physical + ('Resources/' if mac else '') + 'flutter_assets/'
                files[assets + 'AssetManifest.bin'] = b'fixture'
                if plat == SIM:
                    files[assets + 'kernel_blob.bin'] = b'fixture'
        files.update(overrides)
        for name in drop:
            del files[name]
        path = self.root / gate.ASSETS[target]
        with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as z:
            for name, blob in files.items():
                z.writestr(base + name, blob)
            for name, dest in links.items():
                entry = zipfile.ZipInfo(base + name)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(entry, dest)
        return path

    @unittest.skipUnless(sys.platform == 'darwin', 'optional Apple linker product check')
    def test_linked_runner_and_framework_bytes_in_final_ipa_and_zip(self):
        # No iOS SDK, signing key, Flutter engine or launch needed. The text stub
        # supplies just the install name the Apple linker requires for libSystem.
        lib = self.root / 'usr/lib'
        lib.mkdir(parents=True)
        (lib / 'libSystem.tbd').write_text('--- !tapi-tbd\ntbd-version: 4\n'
            'targets: [ arm64-ios, arm64-ios-simulator, x86_64-ios-simulator, x86_64-macos ]\n'
            'install-name: /usr/lib/libSystem.B.dylib\n...\n')

        def build(triple, dylib):
            dst = self.root / (triple + ('.dylib' if dylib else '.exe'))
            args = ['xcrun', 'clang', '-target', triple, '-isysroot', str(self.root), '-nostdlib',
                    '-lSystem', '-fno-modules', '-x', 'c', '-', '-o', str(dst)]
            subprocess.run(args + (['-dynamiclib'] if dylib else []), input=b'int main(void){return 0;}', check=True)
            return dst

        def universal(arm, intel):
            dst = self.root / 'universal'
            subprocess.run(['xcrun', 'lipo', '-create', arm, intel, '-output', dst], check=True)
            return dst.read_bytes()

        ios, sim, intel, mac = ('arm64-apple-ios15.0', 'arm64-apple-ios15.0-simulator',
                                'x86_64-apple-ios15.0-simulator', 'x86_64-apple-macos12.0')
        device_lib = build(ios, True).read_bytes()
        sim_lib, intel_lib = build(sim, True), build(intel, True)
        device = {'Runner': build(ios, False).read_bytes(), APP: device_lib, ENGINE: device_lib}
        sim_dylib = universal(sim_lib, intel_lib)
        simulator = {'Runner': universal(build(sim, False), build(intel, False)), APP: sim_dylib, ENGINE: sim_dylib}
        gate.verify(DEVICE, self.archive(DEVICE, device))
        gate.verify(SIMULATOR, self.archive(SIMULATOR, simulator))
        for target, files, member, wrong in [
            (DEVICE, device, APP, sim_lib.read_bytes()),
            (SIMULATOR, simulator, PLUGIN, universal(sim_lib, build(mac, True))),
        ]:
            with self.subTest(target=target), self.assertRaisesRegex(ValueError, 'platform.*' + member):
                gate.verify(target, self.archive(target, {**files, member: wrong}))

        # A real ad-hoc signature, not a certificate and not a CodeResources file.
        device_plugin = build(ios, True)
        subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', device_plugin], check=True)
        with self.assertRaisesRegex(ValueError, 'signed.*Example.framework'):
            gate.verify(DEVICE, self.archive(DEVICE, {**device, PLUGIN: device_plugin.read_bytes()}))

        # Linker-signed arm64 and unsigned Intel are valid simulator code. A
        # framework signed as a bundle also has resources which must match its seal.
        out = self.root / 'build/ios/iphonesimulator'
        with zipfile.ZipFile(self.archive(SIMULATOR, simulator)) as z:
            z.extractall(out)  # Only paths generated by this fixture.
        app_fw = out / 'Runner.app/Frameworks/App.framework'
        (app_fw / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='App', CFBundlePackageType='FMWK',
            CFBundleSupportedPlatforms=['iPhoneSimulator'], CFBundleIdentifier='test.fixture.App', CFBundleVersion='1')))
        subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', app_fw], check=True, capture_output=True)
        result = self.run_packager(SIMULATOR)
        self.assertEqual(result.returncode, 0, result.stderr)
        dist = self.root / 'dist'
        (dist / gate.ASSETS[SIMULATOR]).unlink()
        dist.rmdir()
        (app_fw / 'flutter_assets/kernel_blob.bin').write_bytes(b'changed after signing')
        result = self.run_packager(SIMULATOR)
        self.assertNotEqual(result.returncode, 0, 'damaged simulator framework seal was accepted')
        self.assertRegex(result.stderr, 'sealed resource|modified|invalid')

    def test_device_ipa_rejects_simulator_app_framework_despite_matching_arm64(self):
        gate.verify(DEVICE, self.archive(DEVICE))
        path = self.archive(DEVICE, {APP: thin(ARM, SIM)})
        with self.assertRaisesRegex(ValueError, 'platform.*App.framework'):
            gate.verify(DEVICE, path)

    def test_device_ipa_must_support_both_phone_and_tablet(self):
        with self.assertRaisesRegex(ValueError, 'iPad|family'):
            gate.verify(DEVICE, self.archive(DEVICE, families=(1,)))
        gate.verify(DEVICE, self.archive(DEVICE))

    def test_versioned_macos_frameworks_follow_current_in_archive(self):
        gate.verify(MACOS, self.archive(MACOS, fw_version='B'))
        intel = thin(INTEL, MAC)
        wrong = {'Frameworks/App.framework/Versions/B/App': fat(thin(ARM, SIM), intel)}
        with self.assertRaisesRegex(ValueError, 'platform.*Versions/B/App'):
            gate.verify(MACOS, self.archive(MACOS, wrong, fw_version='B'))

    def test_legacy_minimum_os_commands_have_platform_specific_meaning(self):
        gate.verify(DEVICE, self.archive(DEVICE, {APP: thin(ARM, IOS, legacy=True)}))
        for target, platform in [(SIMULATOR, SIM), (MACOS, MAC)]:
            intel = thin(INTEL, platform, legacy=True)
            gate.verify(target, self.archive(target, {PLUGIN: fat(thin(ARM, platform), intel)}))
        for a, i in [(thin(ARM, IOS, legacy=True), thin(INTEL, SIM)),
                     (thin(ARM, SIM), thin(INTEL, MAC, legacy=True))]:
            with self.assertRaisesRegex(ValueError, 'platform'):
                gate.verify(SIMULATOR, self.archive(SIMULATOR, {ENGINE: fat(a, i)}))

    def test_slice_table_must_describe_actual_images(self):
        good = fat(thin(ARM, SIM), thin(INTEL, SIM))
        wrong_cpu = bytearray(good)
        struct.pack_into('>I', wrong_cpu, 8, INTEL)
        for data in [thin(ARM, SIM), good[:8192], wrong_cpu, fat(thin(ARM, SIM), thin(ARM, SIM))]:
            with self.assertRaisesRegex(ValueError, 'architectures|slice range'):
                gate.verify(SIMULATOR, self.archive(SIMULATOR, {PLUGIN: data}))

    def test_runner_and_unnamed_helper_are_checked_independently_of_frameworks(self):
        names = {DEVICE: 'Runner', SIMULATOR: 'Runner', MACOS: 'MacOS/shifr_client'}
        for target, name in names.items():
            for member in [name, 'Helpers/worker']:
                img = thin(ARM, SIM, 2) if target == DEVICE else fat(thin(ARM, IOS, 2), thin(INTEL, MAC, 2))
                with self.subTest(target=target, member=member), self.assertRaisesRegex(ValueError, 'platform'):
                    gate.verify(target, self.archive(target, {member: img}))

    def test_platform_command_required_and_bounded_by_its_own_slice(self):
        header = thin(ARM, IOS)[:32]
        none = bytearray(header)
        struct.pack_into('<II', none, 16, 0, 0)
        truncated = thin(ARM, IOS)[:-1]
        extra = bytearray(thin(ARM, IOS) + thin(ARM, SIM)[32:56])
        struct.pack_into('<II', extra, 16, 2, 48)
        for blob in (none, truncated, extra):
            with self.assertRaisesRegex(ValueError, 'platform|load command'):
                gate.verify(DEVICE, self.archive(DEVICE, {APP: blob}))

    def test_rejects_plugin_framework_without_a_macho_executable(self):
        with self.assertRaisesRegex(ValueError, 'Mach-O.*Example.framework'):
            gate.verify(DEVICE, self.archive(DEVICE, {PLUGIN: b'not executable code'}))

    def test_device_ipa_rejects_embedded_signatures_and_nested_seals(self):
        for path, data in [('Runner', thin(ARM, IOS, 2, sig=signature())),
                           (PLUGIN, thin(ARM, IOS, sig=signature())),
                           ('Frameworks/App.framework/_CodeSignature/CodeResources', b'fixture'),
                           ('Frameworks/App.framework/embedded.mobileprovision', b'fixture')]:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'signed|signing'):
                gate.verify(DEVICE, self.archive(DEVICE, {path: data}))

    def test_simulator_and_macos_distinguish_adhoc_linkage_from_unsigned_device(self):
        # The linker can leave Intel simulator code unsigned. ARM64 simulated
        # code and both slices of the advertised ad-hoc macOS bundle need seals.
        for target, plat in [(SIMULATOR, SIM), (MACOS, MAC)]:
            gate.verify(target, self.archive(target))
            for arm, intel in [(thin(ARM, plat, sig=b''), thin(INTEL, plat)),
                               (thin(ARM, plat), thin(INTEL, plat, sig=signature(flags=0))),
                               (thin(ARM, plat, sig=signature(cms=b'marker')), thin(INTEL, plat))]:
                with self.subTest(target=target), self.assertRaisesRegex(ValueError, 'signature|ad.hoc'):
                    gate.verify(target, self.archive(target, {PLUGIN: fat(arm, intel)}))
        with self.assertRaisesRegex(ValueError, 'signature|CodeResources'):
            gate.verify(MACOS, self.archive(MACOS, drop=('_CodeSignature/CodeResources',)))
        with self.assertRaisesRegex(ValueError, 'signature'):
            gate.verify(MACOS, self.archive(MACOS, {PLUGIN: fat(thin(ARM, MAC), thin(INTEL, MAC, sig=b''))}))

    def test_universal_simulator_checks_nested_intel_slice_not_just_fat_table(self):
        right = thin(ARM, SIM)
        gate.verify(SIMULATOR, self.archive(SIMULATOR, {PLUGIN: fat(right, thin(INTEL, SIM))}))
        for wide in (False, True):
            with self.subTest(fat64=wide):
                path = self.archive(SIMULATOR, {PLUGIN: fat(right, thin(INTEL, MAC), wide=wide)})
                with self.assertRaisesRegex(ValueError, 'platform.*Example.framework'):
                    gate.verify(SIMULATOR, path)

    @unittest.skipUnless(sys.platform == 'darwin', 'requires Apple packaging tools')
    def test_device_packager_verifies_final_bytes_not_just_build_directory(self):
        lib = self.root / 'usr/lib'
        lib.mkdir(parents=True)
        (lib / 'libSystem.tbd').write_text('--- !tapi-tbd\ntbd-version: 4\n'
            'targets: [ arm64-ios, arm64-ios-simulator ]\ninstall-name: /usr/lib/libSystem.B.dylib\n...\n')
        source = b'int main(void){return 0;}'
        app = self.root / 'build/ios/iphoneos/Runner.app'
        app.mkdir(parents=True)
        info = dict(CFBundleIdentifier='ru.shifrsvyaz.shifrClient', CFBundleSupportedPlatforms=['iPhoneOS'],
                    UIDeviceFamily=[1, 2], CFBundleExecutable='Runner', CFBundleVersion='1', CFBundleShortVersionString='1.0.0')
        (app / 'Info.plist').write_bytes(plistlib.dumps(info))
        for member in ['Runner', APP, ENGINE]:
            dst = app / member
            dst.parent.mkdir(parents=True, exist_ok=True)
            triple = 'arm64-apple-ios15.0' + ('-simulator' if member == APP else '')
            subprocess.run(['xcrun', 'clang', '-target', triple, '-isysroot', self.root, '-nostdlib', '-lSystem',
                            '-x', 'c', '-', '-o', dst] + ([] if member == 'Runner' else ['-dynamiclib']),
                           input=source, check=True)
        assets = (app / APP).parent / 'flutter_assets'
        assets.mkdir()
        (assets / 'AssetManifest.bin').write_bytes(b'fixture')
        result = self.run_packager(DEVICE)
        self.assertNotEqual(result.returncode, 0, 'packager accepted simulator framework in device IPA')
        self.assertIn('platform', result.stderr)
        archive = self.root / 'dist' / gate.ASSETS[DEVICE]
        with zipfile.ZipFile(archive) as z:
            self.assertEqual(z.read('Payload/Runner.app/Runner'), (app / 'Runner').read_bytes())
        with self.assertRaisesRegex(ValueError, 'platform.*App.framework'):
            gate.verify(DEVICE, archive)
        archive.unlink()
        archive.parent.rmdir()
        (app / APP).write_bytes((app / ENGINE).read_bytes())
        # Flutter may ad-hoc sign embedded frameworks despite --no-codesign.
        # Only the disposable device copy should lose those seals, never the build inputs.
        for member in [APP, ENGINE]:
            subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', app / member], check=True)
        signed = (app / APP).read_bytes()
        result = self.run_packager(DEVICE)
        self.assertEqual(result.returncode, 0, result.stderr)
        gate.verify(DEVICE, archive, ('1.0.0', '1'))
        self.assertEqual((app / APP).read_bytes(), signed)
        with zipfile.ZipFile(archive) as z:
            self.assertNotEqual(z.read('Payload/Runner.app/' + APP), signed)

    @unittest.skipUnless(sys.platform == 'darwin', 'requires Apple packaging tools')
    def test_macos_packager_checks_extracted_adhoc_bundle_seal(self):
        app = self.root / 'build/macos/Build/Products/Release/shifr_client.app'
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        runner = contents / 'MacOS/shifr_client'

        def link(path, source, *opts):
            src = self.root / 'fixture.c'  # clang reopens the input for the second architecture.
            src.write_bytes(source)
            subprocess.run(['xcrun', 'clang', '-arch', 'arm64', '-arch', 'x86_64', '-mmacosx-version-min=12.0',
                            src, '-o', path, *opts], check=True)

        # A local, no-network sleeping process for the pre-existing liveness check, not a Flutter launch.
        link(runner, b'extern unsigned int sleep(unsigned int); int main(void){sleep(12); return 0;}')
        info = dict(CFBundleIdentifier='ru.shifrsvyaz.shifrClient', CFBundleSupportedPlatforms=['MacOSX'],
                    CFBundlePackageType='APPL', CFBundleExecutable='shifr_client', CFBundleVersion='1',
                    CFBundleShortVersionString='1.0.0', CFBundleInfoDictionaryVersion='6.0')
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        for name in ['App', 'FlutterMacOS']:
            fw = contents / 'Frameworks' / (name + '.framework')
            version = fw / 'Versions/A'
            resources = version / 'Resources'
            resources.mkdir(parents=True)
            (fw / 'Versions/Current').symlink_to('A')
            (fw / name).symlink_to('Versions/Current/' + name)
            (fw / 'Resources').symlink_to('Versions/Current/Resources')
            (resources / 'Info.plist').write_bytes(plistlib.dumps({**info, 'CFBundlePackageType': 'FMWK',
                'CFBundleIdentifier': 'test.fixture.' + name, 'CFBundleExecutable': name}))
            link(version / name, b'int fixture(void){return 1;}', '-dynamiclib')
            if name == 'App':
                manifest = resources / 'flutter_assets/AssetManifest.bin'
                manifest.parent.mkdir()
                manifest.write_bytes(b'correct fixture')
            subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', fw], check=True, capture_output=True)
        subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', app], check=True, capture_output=True)
        result = self.run_packager(MACOS)
        self.assertEqual(result.returncode, 0, result.stderr)
        archive = self.root / 'dist' / gate.ASSETS[MACOS]
        gate.verify(MACOS, archive, ('1.0.0', '1'))
        archive.unlink()
        archive.parent.rmdir()
        manifest.write_bytes(b'changed after signing')
        result = self.run_packager(MACOS)
        self.assertNotEqual(result.returncode, 0, 'damaged macOS resource seal was accepted')
        self.assertRegex(result.stderr, 'sealed resource|modified|invalid')
