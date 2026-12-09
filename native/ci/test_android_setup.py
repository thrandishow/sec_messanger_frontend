"""Exercise the Android setup step with an SDK tool that is NOT on PATH.

Test only path discovery, pinned package arguments and wrapper checks; do not
install an SDK or imply that an APK was built. The native test job runs on Ubuntu.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest


NATIVE = Path(__file__).resolve().parents[1]
FLOW = NATIVE.parent / '.github/workflows/native-devices.yml'
PACKAGES = ['platforms;android-35', 'platforms;android-36', 'build-tools;36.0.0',
            'ndk;28.2.13676358', 'cmake;3.22.1']


def android_step():
    marker = '      - name: Install pinned Android SDK components and verify the Gradle distribution pin\n'
    yml = FLOW.read_text(encoding='utf-8')
    block = yml.split(marker, 1)[1].split('\n      - ', 1)[0]
    return textwrap.dedent(block.split('        run: |\n', 1)[1])


@unittest.skipUnless(os.name == 'posix' and shutil.which('bash'), 'Android build job uses Bash on Ubuntu')
class AndroidSetupTests(unittest.TestCase):
    def test_selects_manager_from_runner_sdk_not_search_path(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            sdk = root / 'selected Android SDK'
            manager = sdk / 'cmdline-tools/latest/bin/sdkmanager'
            manager.parent.mkdir(parents=True)
            manager.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$RECORDED_PACKAGES"\n', encoding='utf-8')
            manager.chmod(0o700)
            # Run the workflow command verbatim. Expose grep for checking the real
            # wrapper, but no sdkmanager on PATH, regardless of the developer host.
            tools = root / 'tools'
            tools.mkdir()
            (tools / 'grep').symlink_to(shutil.which('grep'))
            record = root / 'packages'
            env = {'PATH': str(tools), 'HOME': str(root), 'ANDROID_HOME': str(sdk),
                   'RECORDED_PACKAGES': str(record), 'LC_ALL': 'C'}
            result = subprocess.run([shutil.which('bash'), '-eo', 'pipefail', '-c', android_step()],
                                    cwd=NATIVE, env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(record.read_text(encoding='utf-8').splitlines(), PACKAGES)


if __name__ == '__main__':
    unittest.main()
