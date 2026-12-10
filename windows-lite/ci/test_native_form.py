"""No GUI or secrets needed: exercise the same metadata policy as hosted smoke."""
from dataclasses import replace
import unittest

from native_form import Control, select


class LoginControls(unittest.TestCase):
    # x/y order in the old probe: address, nickname, password. Rust sets the
    # field limits and enables a password character, not unique child IDs.
    top = Control(1, 0, "Other")
    address = Control(2, 1, "Edit", limit=32767, mask=0, addressSet=True)
    nick = Control(3, 1, "Edit", limit=24, mask=0)
    password = Control(4, 1, "Edit", limit=128, mask=1)

    def test_complete_form(self):
        self.assertEqual(select("login", [self.top, self.address, self.nick, self.password]), (3, 4))

    def test_partial_and_mask_not_initialized(self):
        for fields in ([], [self.address], [self.address, self.nick],
                       [self.address, self.nick, replace(self.password, mask=0)]):
            self.assertFalse(select("login", [self.top, *fields]))

    def test_do_not_type_before_preferences_populate_the_address(self):
        self.assertFalse(select("login", [self.top, replace(self.address, addressSet=False), self.nick, self.password]))

    def test_roles_not_positions(self):
        self.assertEqual(select("login", [self.top, self.password, self.address, self.nick]), (3, 4))

    def test_wrong_or_ambiguous_fields(self):
        for bad in (dict(owned=False), dict(parent=99), dict(enabled=False), dict(visible=False),
                    dict(limit=24), dict(style=0x800), dict(mask=-1)):
            with self.subTest(bad=bad):
                self.assertFalse(select("login", [self.top, self.address, self.nick, replace(self.password, **bad)]))
        self.assertFalse(select("login", [self.top, replace(self.address, limit=24), self.nick, self.password]))
        self.assertFalse(select("login", [replace(self.top, owned=False), self.address, self.nick, self.password]))


class PickerControls(unittest.TestCase):
    owner = 50
    top = Control(1, owner, "#32770", ownerOwned=True)
    shell = Control(2, 1, "DirectUIHWND")
    combo = Control(3, 2, "ComboBox", id=0x47c)
    edit = Control(4, 3, "Edit", id=1001)
    search = Control(5, 2, "Edit", id=1001)

    def choose(self, *children, top=None, semantic=0):
        return select("picker", [top or self.top, self.shell, *children], self.owner, semantic)

    def test_legacy_and_nested_filename(self):
        self.assertEqual(self.choose(self.search, replace(self.edit, parent=1, id=0x480)), (4,))
        self.assertEqual(self.choose(self.search, self.combo, self.edit), (4,))

    def test_semantic_edit_in_filename_host_without_legacy_id(self):
        self.assertEqual(self.choose(self.search, replace(self.combo, id=0), self.edit, semantic=4), (4,))
        self.assertFalse(self.choose(self.search, replace(self.combo, id=0), self.edit))

    def test_shell_filename_without_uia_or_classic_id(self):
        # Reduced layout from a real hosted Save dialog; two other branches are
        # the file-type list and the (hidden) address bar edit, not filenames.
        dui = Control(10, 1, 'DUIViewWndClassName')
        shell = Control(11, 10, 'DirectUIHWND')
        sink = Control(12, 11, 'FloatNotifySink')
        combo = Control(13, 12, 'ComboBox', style=0x50010242)
        edit = Control(14, 13, 'Edit', id=1001, style=0x50000380)
        types = Control(15, 11, 'FloatNotifySink')
        type_list = Control(16, 15, 'ComboBox', style=0x50030203)
        addr = Control(17, 1, 'ComboBoxEx32', id=41477, visible=False)
        addr_combo = Control(18, 17, 'ComboBox', id=41477, visible=False)
        addr_edit = Control(19, 18, 'Edit', id=41477, visible=False)
        def probe(chain, *extra, semantic=0):
            return select('picker', [self.top, *chain, types, type_list, addr, addr_combo, addr_edit, *extra], self.owner, semantic)
        chain = [dui, shell, sink, combo, edit]
        self.assertEqual(probe(chain), (14,))
        for pos, changes in [(0, dict(cls='Other')), (1, dict(parent=1)),
                             (2, dict(cls='SearchBox')), (2, dict(owned=False)),
                             (3, dict(id=41477)), (3, dict(style=0x50030203)),
                             (4, dict(id=2)), (4, dict(cls='Button'))]:
            mutated = chain.copy(); mutated[pos] = replace(chain[pos], **changes)
            with self.subTest(pos=pos, changes=changes):
                self.assertFalse(probe(mutated))
        self.assertFalse(probe(chain, replace(edit, hwnd=20)))
        self.assertFalse(probe(chain, replace(self.search, parent=1), semantic=self.search.hwnd))

    def test_class_names_are_case_insensitive(self):
        self.assertEqual(self.choose(replace(self.combo, cls="COMBOBOX"), replace(self.edit, cls="EDIT")), (4,))

    def test_hidden_or_foreign_ancestor_is_not_a_filename_host(self):
        for bad in (dict(owned=False), dict(visible=False), dict(enabled=False)):
            self.assertFalse(self.choose(replace(self.combo, **bad), self.edit, semantic=4))

    def test_never_first_or_arbitrary_edit(self):
        self.assertFalse(self.choose(self.search))
        self.assertFalse(self.choose(replace(self.combo, cls="ToolbarWindow32"), self.edit))
        self.assertFalse(self.choose(self.combo, self.edit, replace(self.edit, hwnd=6)))
        self.assertFalse(self.choose(self.combo, self.edit, self.search, semantic=5))
        self.assertFalse(self.choose(replace(self.edit, parent=1, id=0x480), top=replace(self.top, parent=51)))
        self.assertFalse(self.choose(self.combo, self.edit, top=replace(self.top, cls="Other")))
        self.assertFalse(self.choose(self.combo, self.edit, top=replace(self.top, ownerOwned=False)))
        for bad in (dict(visible=False), dict(enabled=False), dict(owned=False), dict(style=0x800), dict(style=0x20)):
            with self.subTest(bad=bad):
                self.assertFalse(self.choose(self.combo, replace(self.edit, **bad), semantic=4))


class ProbeDiagnostics(unittest.TestCase):
    def test_tree_is_metadata_only_bounded_and_uses_parent_indexes(self):
        from native_form import describe
        top = Control(11111, 123456, "private title or untrusted class")
        nodes = [top, Control(22222, 11111, "ComboBox", id=1148),
                 Control(33333, 22222, "Edit", id=1001, limit=128, mask=1)]
        report = describe(nodes, 123456)
        self.assertIn("owner_ok=1", report)
        self.assertIn("2:1:Edit:1001", report)
        self.assertNotIn("11111", report)
        self.assertNotIn("private", report)
        self.assertLess(len(describe(nodes * 300, 0)), 11000)

    def test_driver_wire_format_partial_then_ready_and_denied_picker(self):
        import json
        from dataclasses import asdict
        from pathlib import Path
        import subprocess
        import sys

        def drive(kind, rows, owner=0, semantic=0):
            run = subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("native_form.py")),
                                  kind, str(owner), str(semantic)], input=json.dumps([asdict(c) for c in rows]),
                                 text=True, capture_output=True, check=True)
            self.assertEqual(run.stderr, "")
            return json.loads(run.stdout)

        f = LoginControls
        self.assertEqual(drive("login", [f.top, f.address])["handles"], [])
        self.assertEqual(drive("login", [f.top, f.address, f.nick, f.password])["handles"], [3, 4])
        p = PickerControls
        self.assertEqual(drive("picker", [p.top, p.shell, p.search], p.owner)["handles"], [])
        accepted = drive("picker", [p.top, p.shell, replace(p.combo, id=0), p.search, p.edit], p.owner, 4)
        self.assertEqual(accepted["handles"], [4])
        self.assertIn("owner_client=1", accepted["diagnostic"])

    def test_only_enabled_visible_idok_on_the_right_dialog(self):
        top = Control(9, 8, "#32770", ownerOwned=True)
        ok = Control(10, 9, "Button", id=1)
        for ctrl in (replace(ok, id=2), replace(ok, enabled=False), replace(ok, owned=False),
                     replace(ok, visible=False), replace(ok, cls="Edit")):
            self.assertFalse(select("confirm", [top, ctrl], 8))
        self.assertTrue(select("confirm", [top, ok], 8) == (10,))


if __name__ == "__main__":
    unittest.main()
