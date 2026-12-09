"""Regression tests for the publication gate; these fixtures are not clients."""

from pathlib import Path
import struct
import tempfile
import unittest
import zipfile

import verify_asset as gate


class AssetGateTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.apk = Path(self.work.name) / 'test.apk'

    def write_apk(self, *extra, release=False, machine=183):
        elf = b'\x7fELF\x02\x01' + bytes(12) + struct.pack('<H', machine) + bytes(100)
        content = {'AndroidManifest.xml': b'fixture', 'classes.dex': b'fixture',
                   'assets/flutter_assets/AssetManifest.bin': b'fixture',
                   'lib/arm64-v8a/libflutter.so': elf}
        if release:
            content['lib/arm64-v8a/libapp.so'] = elf
        else:
            content['assets/flutter_assets/kernel_blob.bin'] = b'fixture'
        content.update(extra)
        with zipfile.ZipFile(self.apk, 'w', compression=zipfile.ZIP_DEFLATED) as z:
            for name, data in content.items():
                z.writestr(name, data)

    def test_test_and_release_are_distinct(self):
        self.write_apk()
        gate.verify('android-arm64-test-apk', self.apk)
        with self.assertRaises(ValueError):
            gate.verify('android-unsigned', self.apk)
        self.write_apk(release=True)
        gate.verify('android-unsigned', self.apk)
        with self.assertRaises(ValueError):
            gate.verify('android-arm64-test-apk', self.apk)

    def test_wrong_architecture_even_with_correct_filename(self):
        self.write_apk(machine=62)
        with self.assertRaisesRegex(ValueError, 'ELF'):
            gate.verify('android-arm64-test-apk', self.apk)

    def test_key_material_and_unsafe_paths_block_upload(self):
        for path, content in [('res/raw/debug.keystore', b'fixture'),
                              ('assets/material', b'-----BEGIN ' + b'PRIVATE KEY-----\n' + b'A'*80),
                              ('assets/../escape', b'fixture')]:
            with self.subTest(path=path):
                self.write_apk((path, content))
                with self.assertRaises(ValueError):
                    gate.verify('android-arm64-test-apk', self.apk)

    def test_unsigned_apk_rejects_v1_signature(self):
        self.write_apk(('META-INF/CERT.RSA', b'fixture'), release=True)
        with self.assertRaises(ValueError):
            gate.verify('android-unsigned', self.apk)

    def test_windows_rejects_x86_executable_named_x64(self):
        pe = bytearray(256)
        pe[:2] = b'MZ'
        pe[60:64] = struct.pack('<I', 128)
        pe[128:134] = b'PE\x00\x00\x64\x86'
        gate.pe_x64(pe, 'runner.exe')
        pe[132:134] = b'\x4c\x01'
        with self.assertRaisesRegex(ValueError, 'not PE x64'):
            gate.pe_x64(pe, 'runner.exe')

    def test_standalone_lite_exe_is_the_claimed_windows_gui_architecture(self):
        def image(machine, magic, subsystem=2, dll=False):
            header = bytearray(1024)
            header[:2] = b'MZ'
            struct.pack_into('<I', header, 60, 128)
            header[128:132] = b'PE\x00\x00'
            opt = 224 if magic == 0x10b else 240
            struct.pack_into('<HHIIIHH', header, 132, machine, 1, 0, 0, 0, opt,
                             0x0002 | (0x2000 if dll else 0))
            struct.pack_into('<H', header, 152, magic)
            struct.pack_into('<H', header, 152 + 68, subsystem)
            return header

        exe = Path(self.work.name) / 'shifr-windows-lite-x86.exe'
        for target, machine, magic in [('windows-lite-x86', 0x14c, 0x10b),
                                       ('windows-lite-x64', 0x8664, 0x20b)]:
            with self.subTest(target=target):
                exe.write_bytes(image(machine, magic))
                gate.verify(target, exe)
                for invalid in [image(machine, magic, subsystem=3), image(machine, magic, dll=True),
                                image(machine, 0x10b if magic == 0x20b else 0x20b),
                                image(0x14c if machine == 0x8664 else 0x8664, magic),
                                image(machine, magic)[:280]]:
                    exe.write_bytes(invalid)
                    with self.assertRaises(ValueError):
                        gate.verify(target, exe)

    def test_inventory_binds_artifact_to_checked_out_commit_and_run_attempt(self):
        import contextlib
        import io
        import json
        import os
        import subprocess
        from unittest.mock import patch

        root = Path(self.work.name) / 'checkout'
        root.mkdir()
        subprocess.run(['git', 'init', '-q', str(root)], check=True)
        subprocess.run(['git', '-C', str(root), '-c', 'user.name=Build QA', '-c', 'user.email=test@example.invalid',
                        'commit', '--allow-empty', '--no-gpg-sign', '-qm', 'packaging fixture'], check=True)
        sha = subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip()
        (root / 'dist').mkdir()
        (root / 'pubspec.yaml').write_text('version: 0.1.1+2\n')
        self.write_apk()
        (root / 'dist' / gate.ASSETS['android-arm64-test-apk']).write_bytes(self.apk.read_bytes())
        old = Path.cwd()
        os.chdir(root)
        self.addCleanup(os.chdir, old)
        env = {'GITHUB_SHA': sha, 'GITHUB_RUN_ID': '123', 'GITHUB_RUN_ATTEMPT': '2'}
        with patch('sys.argv', ['verify_asset.py', 'android-arm64-test-apk']), contextlib.redirect_stdout(io.StringIO()):
            with patch.dict(os.environ, {**env, 'GITHUB_SHA': 'f'*40}):
                with self.assertRaisesRegex(ValueError, 'commit|checkout'):
                    gate.main()
            self.assertFalse(Path('dist/inventory.json').exists())
            with patch.dict(os.environ, {**env, 'GITHUB_RUN_ATTEMPT': '0'}):
                with self.assertRaisesRegex(ValueError, 'attempt|identity'):
                    gate.main()
            with patch.dict(os.environ, env):
                gate.main()
            row, = json.loads(Path('dist/inventory.json').read_text())
            self.assertEqual((row['source'],row['runId'],row['runAttempt']), (sha,123,2))

    def test_packager_version_query_and_verifier_cli_from_native_root(self):
        import subprocess
        import sys

        native = Path(__file__).resolve().parents[1]
        # Discovery puts ci/ on sys.path; the real APK packaging shell does not.
        # Isolate both entry points from the caller's PYTHONPATH and installed site packages.
        python = [sys.executable, '-B', '-E', '-S']
        query = 'from ci.verify_asset import version;print(*version("pubspec.yaml"))'
        result = subprocess.run([*python, '-c', query], cwd=native, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split(), list(gate.version(native / 'pubspec.yaml')))
        cli = subprocess.run([*python, 'ci/verify_asset.py', '--help'], cwd=native,
                             text=True, capture_output=True)
        self.assertEqual(cli.returncode, 0, cli.stderr)
        self.assertIn('android-unsigned', cli.stdout)

    def test_version_is_read_from_project_not_filename(self):
        spec = Path(self.work.name) / 'pubspec.yaml'
        spec.write_text('name: test\nversion: 1.2.3+45\n')
        self.assertEqual(gate.version(spec), ('1.2.3', '45'))
        spec.write_text('name: test\nversion: 1.2.3\n')
        with self.assertRaises(ValueError):
            gate.version(spec)


if __name__ == '__main__':
    unittest.main()
