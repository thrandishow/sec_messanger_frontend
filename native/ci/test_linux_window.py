"""Exercise the Linux package's actual Bash launch gate, not a Flutter build.

This portable regression supplies a synthetic display and a disposable runner.
The Linux package jobs run the same gate with the extracted app and real Xvfb.
"""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).with_name('package-linux.sh').resolve()
TITLE = 'Шифр-связь'
FIRST_MISS = 85  # Instead of waiting 45 seconds for a deliberately nonexistent window.


def display(argv):
    owner = Path(os.environ['QA_OWNER'])
    deadline = time.monotonic() + 2
    while not owner.is_file() or not owner.read_text().strip():
        if time.monotonic() >= deadline:
            raise RuntimeError('the extracted fixture executable did not start')
        time.sleep(.005)
    pid = int(owner.read_text()); other = pid + 1000000
    mode = os.environ['QA_WINDOWS']
    windows = {'11': (pid, 'Служебное окно', True), '22': (other, TITLE, True)}
    if mode in ('match', 'broken-any'):
        windows['33'] = (pid, TITLE, True)
    if mode in ('prefix', 'suffix'):
        windows['33'] = (pid, 'Копия: ' + TITLE if mode == 'prefix' else TITLE + ' — отчёт', True)
    if mode == 'hidden':
        windows['33'] = (pid, TITLE, False)
    if mode == 'case':
        windows['33'] = (pid, TITLE.upper(), True)
    with open(os.environ['QA_CALLS'], 'a', encoding='utf-8') as out:
        out.write(json.dumps(argv, ensure_ascii=False) + '\n')
    if argv[0] in ('getwindowname', 'getwindowpid'):
        w = windows[argv[1]]
        print(w[1] if argv[0] == 'getwindowname' else w[0]); return 0
    if argv[0] != 'search':
        raise ValueError(argv)
    requested = int(argv[argv.index('--pid') + 1]); pattern = argv[argv.index('--name') + 1]
    # xdotool search uses OR unless --all is requested. Visibility is a prefilter.
    predicate = all if '--all' in argv and mode != 'broken-any' else any
    matches = [wid for wid, (p, name, mapped) in windows.items()
               if (mapped or '--onlyvisible' not in argv)
               and predicate((requested == p, re.search(pattern, name, re.I) is not None))]
    if matches:
        print('\n'.join(matches))
    return 0 if matches else 1


@unittest.skipUnless(os.name == 'posix' and shutil.which('bash'), 'The Linux packager runs under Bash')
class LinuxWindow(unittest.TestCase):
    def run_package(self, mode):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td); tools = root / 'tools'; tools.mkdir()
            bundle = root / 'build/linux/x64/release/bundle'; bundle.mkdir(parents=True)
            def tool(path, command):
                path.write_text('#!/bin/sh\n' + command + '\n', encoding='utf-8'); path.chmod(0o700)
            tool(bundle/'shifr_client', 'printf "%s\\n" "$$" > "$QA_OWNER"; exec ' + shlex.quote(shutil.which('sleep')) + ' 15')
            tool(tools/'uname', 'printf "x86_64\\n"')
            tool(tools/'ldd', 'exit 0')
            tool(tools/'dbus-run-session', '[ "$1" = -- ] || exit 2; shift; exec "$@"')
            tool(tools/'xvfb-run', '[ "$1" = -a ] || exit 2; shift; exec "$@"')
            tool(tools/'sleep', 'exit ' + str(FIRST_MISS))
            tool(tools/'xdotool', 'exec ' + shlex.quote(sys.executable) + ' -B ' +
                 shlex.quote(str(Path(__file__).resolve())) + ' --display-fixture "$@"')
            env = dict(PATH=str(tools) + os.pathsep + os.defpath, HOME=td, TMPDIR=td,
                       QA_WINDOWS=mode, QA_OWNER=str(root/'pid'), QA_CALLS=str(root/'calls'),
                       PYTHONIOENCODING='utf-8', PYTHONUTF8='1')
            result = subprocess.run([shutil.which('bash'), str(SCRIPT), 'linux-x64'], cwd=td,
                                    env=env, capture_output=True, encoding='utf-8', timeout=10)
            self.assertTrue((root/'calls').is_file(), result.stderr)
            calls = [json.loads(v) for v in (root/'calls').read_text(encoding='utf-8').splitlines()]
            return result, calls, (root/'pid').read_text().strip()

    def test_owner_title_and_visibility_must_belong_to_one_window(self):
        for mode in ('split', 'prefix', 'suffix', 'hidden', 'case'):
            with self.subTest(mode=mode):
                result, _, _ = self.run_package(mode)
                self.assertEqual(result.returncode, FIRST_MISS, (mode, result.stdout, result.stderr))

    def test_accepts_real_match_only_after_testing_the_two_mismatches(self):
        result, calls, pid = self.run_package('match')
        self.assertEqual(result.returncode, 0, result.stderr)
        queries = [(v[v.index('--pid') + 1], v[v.index('--name') + 1]) for v in calls if v[0] == 'search']
        self.assertIn((pid, '^' + TITLE + '$'), queries)
        self.assertTrue(any(p != pid and title == '^' + TITLE + '$' for p, title in queries), queries)
        self.assertTrue(any(p == pid and title != '^' + TITLE + '$' for p, title in queries), queries)

    def test_rejects_a_broken_matcher_even_when_a_real_match_exists(self):
        result, _, _ = self.run_package('broken-any')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('window identity control failed', result.stderr.lower())


if __name__ == '__main__':
    if sys.argv[1:2] == ['--display-fixture']:
        sys.exit(display(sys.argv[2:]))
    unittest.main()
