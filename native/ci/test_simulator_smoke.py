"""Selection tests only: these do not boot or stand in for a real simulator."""
import importlib.util
import unittest
from pathlib import Path


class SimulatorSelectionTests(unittest.TestCase):
    runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-26-5'
    phone = '10101010-1010-4010-8010-101010101010'
    tablet = '20202020-2020-4020-8020-202020202020'

    def select(self, sets, name):
        path = Path(__file__).with_name('smoke_ios_simulator.py')
        self.assertTrue(path.is_file(), 'missing archive-launch device selector')
        spec = importlib.util.spec_from_file_location('ios_smoke', path)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        return mod.choose_device({'devices': sets}, name)

    def row(self, name, uid, state='Shutdown', available=True):
        return dict(name=name, udid=uid, state=state, isAvailable=available)

    def test_selects_an_exact_phone_or_tablet_on_the_pinned_runtime(self):
        p = self.row('iPhone 17', self.phone, 'Booted')
        t = self.row('iPad (A16)', self.tablet)
        sets = {self.runtime: [p,t], 'com.apple.CoreSimulator.SimRuntime.iOS-26-4': [t]}
        self.assertEqual(self.select(sets, 'iPad (A16)'), (self.tablet,'Shutdown'))
        self.assertEqual(self.select(sets, 'iPhone 17'), (self.phone,'Booted'))
        for rows in ([p], [self.row('iPad (A16)',self.tablet,available=False)], [t,t],
                     [self.row('iPad (A16)','booted')], [self.row('iPad (A16)',self.tablet,'Creating')]):
            with self.subTest(rows=rows), self.assertRaises((ValueError,RuntimeError)):
                self.select({self.runtime:rows,'com.apple.CoreSimulator.SimRuntime.iOS-26-4':[t]},'iPad (A16)')


if __name__ == '__main__':
    unittest.main()
