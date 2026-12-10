"""Read-only metadata observed at the native GUI boundary."""
from dataclasses import dataclass


@dataclass(frozen=True)
class Control:
    hwnd: int
    parent: int
    cls: str
    id: int = 0
    owned: bool = True
    visible: bool = True
    enabled: bool = True
    style: int = 0
    limit: int = -1
    mask: int = -1
    ownerOwned: bool = False
    addressSet: bool = False

    def __post_init__(self):
        object.__setattr__(self, "cls", CLASS_NAMES.get(self.cls.lower(), "Other"))


def select(kind, controls, owner=0, semantic=0):
    top, *children = controls
    if not (top.hwnd and top.owned and top.visible and top.enabled):
        return ()

    def usable(c):
        return c.owned and c.visible and c.enabled and c.cls == "Edit" and not c.style & (0x800 | 4)  # ES_READONLY | ES_MULTILINE

    if kind == "login":
        fields = [c for c in children if c.parent == top.hwnd and c.cls == "Edit" and c.visible]
        if len(fields) != 3 or not all(usable(c) and c.limit > 0 for c in fields):
            return ()
        plain = [c for c in fields if c.mask == 0 and not c.style & 0x20]  # ES_PASSWORD
        nick = [c for c in plain if c.limit == 24]
        password = [c for c in fields if c.mask == 1 and c.limit == 128]
        address = [c for c in plain if c.limit != 24 and c.addressSet]
        if len(plain) == 2 and len(address) == len(nick) == len(password) == 1:
            return nick[0].hwnd, password[0].hwnd
        return ()

    if kind not in ("picker", "confirm") or top.cls != "#32770" or not owner or top.parent != owner or not top.ownerOwned:
        return ()
    if kind == "confirm":
        buttons = [c.hwnd for c in children if c.parent == top.hwnd and c.id == 1 and c.cls == "Button"
                   and c.owned and c.visible and c.enabled]
        return tuple(buttons) if len(buttons) == 1 else ()
    by_handle = {c.hwnd: c for c in controls}
    def shell_filename(c):
        # The hosted shell uses an unnamed editable dropdown rather than cmb13.
        # Require its exact branch under the dialog's main view, never a search
        # or breadcrumb field. The traversal below also checks each ancestor.
        if c.id != 1001:
            return False
        combo = by_handle.get(c.parent)
        if not combo or combo.cls != 'ComboBox' or combo.id != 0 or (combo.style & 3) != 2:
            return False
        parent = combo
        for cls in ('FloatNotifySink', 'DirectUIHWND', 'DUIViewWndClassName'):
            parent = by_handle.get(parent.parent)
            if not parent or parent.cls != cls:
                return False
        return parent.parent == top.hwnd

    hits = []
    for c in children:
        if not usable(c) or c.style & 0x20:
            continue
        # edt1 (classic), an EDIT under cmb13, or the unique EDIT supplied
        # by UI Automation's FileNameControlHost. Never trust edit ID 1001 alone.
        named = c.hwnd == semantic or (c.id == 0x480 and c.parent == top.hwnd) or shell_filename(c)
        p = c
        seen = set()
        while p.parent != top.hwnd:
            p = by_handle.get(p.parent)
            if not p or not (p.owned and p.visible and p.enabled) or p.hwnd in seen:
                break
            seen.add(p.hwnd)
            if p.id == 0x47c and p.cls in ("ComboBox", "ComboBoxEx32"):
                named = True
        else:
            if named:
                hits.append(c.hwnd)
    return tuple(hits) if len(hits) == 1 else ()


# Only known class names, never HWNDs, captions, UIA names, control contents or paths.
CLASSES = set("#32770 Edit Button Static ComboBox ComboBoxEx32 DirectUIHWND DUIViewWndClassName "
              "FloatNotifySink ToolbarWindow32 SHELLDLL_DefView SysListView32 SearchBox "
              "UniversalSearchBand SearchEditBoxWrapperClass BreadcrumbParent Root Other".split())

CLASS_NAMES = {name.lower(): name for name in CLASSES}


def describe(nodes, owner):
    index = {c.hwnd: i for i, c in enumerate(nodes)}
    # Retain filename candidates and their ancestors even in a large shell tree.
    important = {0}
    for i, c in enumerate(nodes):
        if c.cls in ("Edit", "ComboBox", "ComboBoxEx32") or c.id in (1, 0x47c, 0x480):
            while i not in important:
                important.add(i)
                i = index.get(nodes[i].parent, 0)
    chosen = sorted(sorted(range(len(nodes)), key=lambda i: i not in important)[:96])
    rows = []
    for i in chosen:
        c = nodes[i]
        cls = c.cls if c.cls in CLASSES else "Other"
        rows.append(f"{i}:{index.get(c.parent, -1)}:{cls}:{c.id}:"
                    f"{int(c.owned)}{int(c.visible)}{int(c.enabled)}:{c.style:08x}:{c.limit}:{c.mask}")
    top = nodes[0]
    return (f"nodes={len(nodes)} owner_ok={int(bool(owner) and top.parent == owner)} "
            f"owner_present={int(bool(top.parent))} owner_client={int(top.ownerOwned)} "
            f"address_set={int(any(c.addressSet for c in nodes))} "
            "tree=index:parent:class:id:ownedVisibleEnabled:style:limit:masked " + ";".join(rows))


if __name__ == "__main__":
    import json
    import sys
    kind, owner, semantic = sys.argv[1:]
    nodes = [Control(**row) for row in json.load(sys.stdin)]
    result = select(kind, nodes, int(owner), int(semantic))
    print(json.dumps({"handles": result, "diagnostic": describe(nodes, int(owner))}))
