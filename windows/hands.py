"""Reads and operates other apps on Windows, the counterpart of Screen.swift and Actions.swift.

The first part is plain logic and runs anywhere. `Hands` needs Windows and must stay on one thread.
"""

import base64
import ctypes
import io
import json
import os
import secrets
import subprocess
import sys
import threading
import time
from ctypes import wintypes
from dataclasses import dataclass, field, replace

MARK = 0x6A6A6162  # marks our own input, so the hooks can ignore it
EDITABLE = {"AXTextField", "AXTextArea", "AXComboBox"}
CONTAINERS = {"AXCell", "AXRow"}
STALE = "That is out of date. Call look again and use the new ids."
STEPPED_IN = "The user stepped in, so the screen may have changed. Call look first."
TYPING_CHANGED = "Cannot verify the approved typing window or field. Call look and check where typing stopped."
POINTER_CHANGED = "The approved pointer window changed or cannot be verified. Call look before going on."
NEEDS_FRONT = ("This only works with the app in front, and the user is in another app. Call open_app with front=true for a short visit, "
               "then look and go on; the user gets their app back when you are done.")
# IDEs count as terminals everywhere, since their editor and built-in terminal can't be told apart reliably.
TERMINALS = ("windowsterminal", "cmd.", "powershell", "pwsh", "conhost", "openconsole", "alacritty", "wezterm", "putty", "mintty", "warp", "code",
             "cursor", "windsurf", "vscodium", "devenv", "idea", "pycharm", "webstorm", "clion", "goland", "rider", "studio64", "zed", "phpstorm", "rubymine",
             "rustrover", "datagrip", "dataspell", "fleet", "positron", "trae", "kiro", "antigravity", "tabby", "hyper", "kitty", "mobaxterm", "conemu",
             "securecrt", "xshell", "rio", "ghostty", "bash", "wsl", "ubuntu", "debian")
# A console window belongs to the program running in it, such as python.exe, so the kind of window counts too.
TERMINAL_WINDOWS = {"consolewindowclass", "cascadia_hosting_window_class", "pseudoconsolewindow", "virtualconsoleclass", "mintty", "putty"}
PRIVATE = ("password", "keychain", "bitwarden", "lastpass", "dashlane", "keepass", "enpass", "authenticator", "authy")


class Failure(Exception):
    """Goes back to Claude as text."""


class Moved(Failure):
    """The window or its focus changed while it was read."""


# --- plain logic ---


@dataclass(frozen=True)
class Node:
    key: tuple  # what Windows calls the element, stable while it exists
    role: str
    label: str
    rect: tuple = field(compare=False, default=(0, 0, 0, 0))
    element: object = field(compare=False, default=None, repr=False)
    kind: int = field(compare=False, default=0)

    @property
    def name(self) -> str:
        return f"{self.role} {self.label}"


@dataclass(frozen=True)
class Shot:
    """Which part of the screen a picture shows, and how much it was scaled."""
    left: float
    top: float
    width: float
    height: float
    scale: float

    @property
    def pixels(self) -> tuple[int, int]:
        return max(1, round(self.width * self.scale)), max(1, round(self.height * self.scale))

    def point(self, x: float, y: float) -> tuple[int, int]:
        w, h = self.pixels
        if not (0 <= x < w and 0 <= y < h):
            raise Failure("That point is outside the screenshot.")
        return round(self.left + x / self.scale), round(self.top + y / self.scale)

    def crop(self, x: float, y: float, width: float, height: float) -> "Shot":
        w, h = self.pixels
        left, top, right, bottom = max(0, x), max(0, y), min(w, x + width), min(h, y + height)
        if right - left < 20 or bottom - top < 20:
            raise Failure("That region is empty or too small.")
        area = (right - left) / self.scale, (bottom - top) / self.scale
        return Shot(self.left + left / self.scale, self.top + top / self.scale, *area, max(self.scale, 640 / max(area)))


class Versions:
    """What Claude may still refer to; the same rules as `Versions` in Screen.swift. Numbers are never reused."""

    def __init__(self):
        self.nodes, self.shots, self.known, self.ambiguous = {}, {}, [], set()
        self.last_node = self.last_shot = 0

    def add(self, now: list[Node]) -> list[int]:
        old = [n for _, n in self.known]
        places = {}
        for i, n in enumerate(old):
            places.setdefault(n, i)
        # A reused list row can keep its button while the text beside it becomes another item, so the surroundings must match too.
        before, after, last = {}, {}, {}
        for i, n in enumerate(now):
            if n.name in last:
                before[i] = after[last[n.name]] = i - last[n.name]
            last[n.name] = i

        def at(rows, i):
            return rows[i] if 0 <= i < len(rows) else None

        ids = []
        for i, n in enumerate(now):
            back, ahead = max(3, before.get(i, after.get(i, 0))), max(3, after.get(i, before.get(i, 0)))
            place = places.get(n)
            if place is not None and all(at(old, place + d) == at(now, i + d) for d in range(-back, ahead + 1)):
                ids.append(self.known[place][0])
            else:
                self.last_node += 1
                ids.append(self.last_node)
        self.known = list(zip(ids, now))
        self.nodes.update(self.known)
        self.ambiguous |= {ids[i] for i in before.keys() | after.keys()}
        return ids

    def add_shot(self, shot: Shot) -> int:
        self.last_shot += 1
        self.shots[self.last_shot] = shot
        return self.last_shot

    def in_place(self, number: str) -> bool:
        """Whether the last reading still has this element in the same place among its neighbours."""
        n = self.nodes.get(int(number)) if str(number).isdigit() else None
        if n is None:
            return False
        if any(i == int(number) for i, _ in self.known):
            return True
        return int(number) not in self.ambiguous and any(k == n for _, k in self.known) and sum(k.name == n.name for _, k in self.known) == 1

    def node(self, number: str) -> Node:
        if not str(number).isdigit():
            raise Failure("Element ids are numbers such as 127.")
        if (found := self.nodes.get(int(number))) is None:
            raise Failure(STALE)
        return found

    def shot(self, version: float) -> Shot:
        if (found := self.shots.get(int(version))) is None:
            raise Failure(STALE)
        return found

    def invalidate(self):
        """After an action nothing is usable until the next reading confirms it."""
        self.nodes, self.shots = {}, {}

    def forget(self):
        self.invalidate()
        self.known, self.ambiguous = [], set()


SCREEN_BYTES, FIELD_BYTES, TREE_VISITS = 24_000, 12_000, 5_000
ROOT_VISITS, ROOT_LIMIT, PRIORITY_VISITS = 512, 6, 64
TRANSCRIPT_ROWS = 5_000  # retained native row identities per task/scope, not a history of captures
TRANSCRIPT_ID_PARTS = 64
TEXT_LIMIT = 3001
FIELD_FORMAT = str.maketrans({c: '⏎' for c in '\r\n\v\f\x1c\x1d\x1e\x85\u2028\u2029'} | {'"': "'"})


def whole_field(text: str, limit: int, cuts: set[str]) -> str:
    """Keep a complete field or omit it; no Python code-point prefix is a safe grapheme prefix."""
    if len(text) <= limit:
        try:
            flat = text.replace('\r\n', '\n').translate(FIELD_FORMAT)
            if len(flat.encode("utf-8")) <= limit:
                return flat
        except UnicodeEncodeError:
            cuts.add("invalidUnicodeField")
            return ""
    cuts.add("fieldByteLimit")
    return ""


def inside(a: tuple, b: tuple) -> bool:
    return a[0] >= b[0] - 1 and a[1] >= b[1] - 1 and a[2] <= b[2] + 1 and a[3] <= b[3] + 1


def listing(items: list[dict], budget: int = SCREEN_BYTES, *, cuts=None, id_bytes=7) -> tuple[list[Node], list[str], bool]:
    """Admit whole UTF-8 rows, reserving bytes for IDs and newlines, in priority order."""
    cuts = set() if cuts is None else cuts
    nodes, lines, around, seen = [], [], [], set()
    for item in sorted(items, key=lambda i: i.get("priority", 0 if i.get("focused") else 3)):
        node, text = item["node"], item["node"].label
        if node.key in seen:
            continue
        seen.add(node.key)
        label = whole_field(text, 2400 if node.role == "AXStaticText" else 640, cuts)
        if node.role == "AXStaticText" and not item.get("focused") and label and any(label in parent and inside(node.rect, rect) for parent, rect in around):
            continue  # already in a visible label; never dedup against an omitted field
        if not text.strip() and not item.get("focused") and node.role in {"AXImage", "AXStaticText", "AXHeading", *CONTAINERS}:
            continue
        line = "text" if node.role == "AXStaticText" else node.role[2:].lower()
        if label:
            line += f' "{label}"'
        optional = ''
        if item.get("password"):
            line += " (password, hidden)"
        elif item.get("value") not in (None, ""):
            value = whole_field(str(item["value"]), FIELD_BYTES, cuts)
            if value:
                optional = f' value="{value}"' if node.role in EDITABLE else f' value={value}'
        flags = (" focused" if item.get("focused") else "") + (" disabled" if item.get("disabled") else "")
        if optional and len((line + optional + flags).encode('utf-8')) + id_bytes + 2 > budget:
            cuts.add('screenByteLimit')
            optional = ''
        line += optional + flags
        cost = len(line.encode("utf-8")) + id_bytes + 2
        if cost > budget:
            cuts.add("screenByteLimit")
            continue
        budget -= cost
        nodes.append(node)
        lines.append(line)
        if label and node.role != "AXStaticText":
            around = [*around[-7:], (label, node.rect)]
    return nodes, lines, bool(cuts)


VK = {"enter": 0x0D, "tab": 0x09, "escape": 0x1B, "space": 0x20, "delete": 0x08, "forward_delete": 0x2E, "up": 0x26, "down": 0x28,
      "left": 0x25, "right": 0x27, "home": 0x24, "end": 0x23, "page_up": 0x21, "page_down": 0x22, "/": 0xBF, ",": 0xBC, ".": 0xBE,
      "-": 0xBD, "=": 0xBB, "[": 0xDB, "]": 0xDD, "ctrl": 0x11, "alt": 0x12, "shift": 0x10}
EXTENDED = {"forward_delete", "up", "down", "left", "right", "home", "end", "page_up", "page_down"}
KEY_MODIFIERS = ('ctrl', 'alt', 'shift')
KEY_TIME_LIMIT = 10_000
KEY_TIMING_FIELDS = {'leadingWaitMs', 'holds', 'waits'}
KEY_HOLD_UNAVAILABLE = ('Timed key holds are unavailable on Windows: safe independent release cannot be guaranteed. '
                        'Use zero-hold taps and waits instead.')


def key_code(key: str) -> int:
    if len(key) == 1 and key.isalnum() and key.isascii():
        return ord(key.upper())
    if key not in VK:
        raise Failure(f"Unknown key {key}.")
    return VK[key]


@dataclass(frozen=True)
class _KeyPlan:
    combos: tuple[str, ...]
    leading: int
    holds: tuple[int, ...]
    waits: tuple[int, ...]
    total: int

    @classmethod
    def parse(cls, tool, args):
        keys = [args.get('key')] if tool == 'press_key' else args.get('keys')
        if not isinstance(keys, list) or len(keys) > 60:
            raise Failure('Give at most 60 canonical keys in a list.')
        for combo in keys:
            if not isinstance(combo, str) or len(combo) > 32:
                raise Failure('Invalid canonical key.')
            *mods, key = combo.split('+')
            if (mods != [m for m in KEY_MODIFIERS if m in mods] or
                    not (key in VK and key not in KEY_MODIFIERS or len(key) == 1 and key in 'abcdefghijklmnopqrstuvwxyz0123456789')):
                raise Failure('Invalid canonical key.')

        leading = args.get('leadingWaitMs', 0)
        if 'leadingWaitMs' in args and (type(leading) is not int or not 1 <= leading <= KEY_TIME_LIMIT):
            raise Failure('Leading wait must be a positive whole number of milliseconds.')
        if not keys and not leading:
            raise Failure('Give keys or a leading wait.')

        def parallel(name, limit):
            if name not in args:
                return (0,) * len(keys)
            values = args[name]
            if (not isinstance(values, list) or len(values) != len(keys) or
                    any(type(n) is not int or not 0 <= n <= limit for n in values)):
                raise Failure(f'{name} must have one whole number (0 to {limit} ms) per key.')
            return tuple(values)

        holds, waits = parallel('holds', 3000), parallel('waits', KEY_TIME_LIMIT)
        total = leading + sum(holds) + sum(waits)
        if total > KEY_TIME_LIMIT:
            raise Failure('Hold and wait at most 10 seconds in one call.')
        plan = cls(tuple(keys), leading, holds, waits, total)
        plan.require_safe_holds()
        return plan

    def require_safe_holds(self):
        if any(self.holds):
            raise Failure(KEY_HOLD_UNAVAILABLE)


def is_terminal(exe: str, kind: str = "") -> bool:
    """A program Windows does not name counts as one."""
    return not exe or exe.lower().startswith(TERMINALS) or kind.lower() in TERMINAL_WINDOWS


def is_private(name: str) -> bool:
    return any(word in name.lower().replace(" ", "") for word in PRIVATE)


def best_match(wanted: str, names: dict[str, object]) -> object | None:
    """An app by name: the exact one, else the shortest one that contains it."""
    key = "".join(wanted.lower().removesuffix(".exe").split())
    flat = {"".join(name.lower().removesuffix(".exe").split()): value for name, value in names.items() if name}
    if key in flat:
        return flat[key]
    found = sorted((n for n in flat if key and key in n), key=len)
    return flat[found[0]] if found else None


class Safety:
    """UI/hooks never wait for COM or input. Epoch invalidates even a very short pause."""

    def __init__(self):
        self.task, self.running, self.needs_look, self.last_input, self.menu_open, self.target = 0, False, False, 0.0, False, 0
        self.lock = threading.RLock()
        self.epoch, self.paused, self.draft = 0, False, False
        self.capture_revision, self.capture_id = 0, None
        self.local = threading.local()

    def retire_capture(self):
        with self.lock:
            self.capture_revision += 1
            self.capture_id = None
            return self.capture_revision

    def begin(self, task: int):
        with self.lock:
            self.task, self.running = task, True
            self.epoch += 1
            self.retire_capture()
            self.paused = self.draft = self.needs_look = False

    def block(self, task=None):
        with self.lock:
            if task is None or task == self.task:
                self.running = False
                self.epoch += 1
                self.retire_capture()

    def set_paused(self, task: int, paused: bool) -> bool:
        with self.lock:
            if not self.running or task != self.task or (not paused and self.draft):
                return False
            if self.paused != paused:
                self.paused = paused
                self.epoch += 1
                self.retire_capture()
                self.needs_look = True
            return True

    def set_draft(self, task: int, active: bool) -> bool:
        with self.lock:
            if not self.running or task != self.task:
                return False
            self.draft = active
            if active:
                self.set_paused(task, True)
            return True  # clearing a draft never resumes automation

    def physical_typing(self, task: int, vk: int) -> bool:
        """Low-level keydown hook, non-MARK events only. Latch before any UIA probe."""
        if not (0x30 <= vk <= 0x5A or 0x60 <= vk <= 0x6F or 0xBA <= vk <= 0xE2 or
                vk in (0x08, 0x20, 0x2E, 0xE5, 0xE7)):
            return False
        return self.set_draft(task, True)

    def allows(self, task: int) -> bool:
        with self.lock:
            return self.running and self.task == task and not self.paused and not self.draft

    def receipt(self, task: int) -> int | None:
        """Capture on receipt, before enqueue. None is a denial, never a fresh epoch."""
        with self.lock:
            return self.epoch if self.allows(task) and not self.menu_open else None

    def intervened(self):
        with self.lock:
            self.needs_look, self.last_input = True, time.monotonic()
            self.epoch += 1
            self.retire_capture()

    def input_seen(self):
        self.last_input = time.monotonic()

    @property
    def quiet(self) -> bool:
        return time.monotonic() - self.last_input > 0.7

    def check(self, task: int):
        with self.lock:
            if not self.running or self.task != task:
                raise Failure("The user stopped this task.")
            if self.paused or self.draft:
                raise Failure("The user paused this task.")
            if getattr(self.local, 'epoch', self.epoch) != self.epoch:
                raise Failure(STEPPED_IN)
            if self.menu_open:
                raise Failure("The user has the menu of jjabkydive open. Stop here and tell them what is left.")


# --- Windows ---

if sys.platform == "win32":
    user32, kernel32 = ctypes.WinDLL("user32", use_last_error=True), ctypes.WinDLL("kernel32", use_last_error=True)
    version, gdi32 = ctypes.WinDLL("version"), ctypes.WinDLL("gdi32")
    EnumProc = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    for name, result, args in (
        ("GetForegroundWindow", wintypes.HWND, []), ("GetAncestor", wintypes.HWND, [wintypes.HWND, wintypes.UINT]),
        ("GetWindow", wintypes.HWND, [wintypes.HWND, wintypes.UINT]), ("WindowFromPoint", wintypes.HWND, [wintypes.POINT]),
        ("SetForegroundWindow", wintypes.BOOL, [wintypes.HWND]), ("ShowWindow", wintypes.BOOL, [wintypes.HWND, ctypes.c_int]),
        ("IsWindow", wintypes.BOOL, [wintypes.HWND]), ("IsWindowVisible", wintypes.BOOL, [wintypes.HWND]),
        ("IsIconic", wintypes.BOOL, [wintypes.HWND]), ("BringWindowToTop", wintypes.BOOL, [wintypes.HWND]),
        ("GetWindowTextW", ctypes.c_int, [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]),
        ("GetClassNameW", ctypes.c_int, [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]),
        ("GetWindowThreadProcessId", wintypes.DWORD, [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]),
        ("SetPropW", wintypes.BOOL, [wintypes.HWND, wintypes.LPCWSTR, wintypes.HANDLE]),
        ("GetPropW", wintypes.HANDLE, [wintypes.HWND, wintypes.LPCWSTR]),
        ("RemovePropW", wintypes.HANDLE, [wintypes.HWND, wintypes.LPCWSTR]),
        ("GetWindowRect", wintypes.BOOL, [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]),
        ("EnumWindows", wintypes.BOOL, [EnumProc, wintypes.LPARAM]), ("GetWindowDC", wintypes.HDC, [wintypes.HWND]),
        ("ReleaseDC", ctypes.c_int, [wintypes.HWND, wintypes.HDC]), ("PrintWindow", wintypes.BOOL, [wintypes.HWND, wintypes.HDC, wintypes.UINT]),
        ("GetDC", wintypes.HDC, [wintypes.HWND]), ("PostMessageW", wintypes.BOOL, [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]),
        ("AttachThreadInput", wintypes.BOOL, [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]),
        ("MapVirtualKeyW", wintypes.UINT, [wintypes.UINT, wintypes.UINT]),
        ("GetAsyncKeyState", ctypes.c_short, [ctypes.c_int]),
        ("SendMessageTimeoutW", ctypes.c_ssize_t, [wintypes.HWND, wintypes.UINT, wintypes.WPARAM,
                                                 wintypes.LPARAM, wintypes.UINT, wintypes.UINT, ctypes.c_void_p]),
    ):
        function = getattr(user32, name)
        function.restype, function.argtypes = result, args
    kernel32.OpenProcess.restype, kernel32.OpenProcess.argtypes = wintypes.HANDLE, [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]
    for name in ("CreateCompatibleDC", "CreateCompatibleBitmap", "SelectObject"):
        getattr(gdi32, name).restype = wintypes.HANDLE
    gdi32.CreateCompatibleDC.argtypes = [wintypes.HDC]
    gdi32.CreateCompatibleBitmap.argtypes = [wintypes.HDC, ctypes.c_int, ctypes.c_int]
    gdi32.BitBlt.argtypes = [wintypes.HDC, *[ctypes.c_int] * 4, wintypes.HDC, ctypes.c_int, ctypes.c_int, wintypes.DWORD]
    gdi32.SelectObject.argtypes = [wintypes.HDC, wintypes.HGDIOBJ]
    gdi32.DeleteObject.argtypes, gdi32.DeleteDC.argtypes = [wintypes.HGDIOBJ], [wintypes.HDC]
    gdi32.GetDIBits.argtypes = [wintypes.HDC, wintypes.HBITMAP, wintypes.UINT, wintypes.UINT, ctypes.c_void_p, ctypes.c_void_p, wintypes.UINT]

ULONG_PTR = ctypes.c_size_t


class MouseInput(ctypes.Structure):
    _fields_ = [("dx", wintypes.LONG), ("dy", wintypes.LONG), ("data", wintypes.DWORD), ("flags", wintypes.DWORD),
                ("time", wintypes.DWORD), ("extra", ULONG_PTR)]


class KeyInput(ctypes.Structure):
    _fields_ = [("vk", wintypes.WORD), ("scan", wintypes.WORD), ("flags", wintypes.DWORD), ("time", wintypes.DWORD), ("extra", ULONG_PTR)]


class InputUnion(ctypes.Union):
    _fields_ = [("mouse", MouseInput), ("key", KeyInput)]


class Input(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("u", InputUnion)]


def send(events: list[Input]):
    block = (Input * len(events))(*events)
    if user32.SendInput(len(events), block, ctypes.sizeof(Input)) != len(events):
        raise Failure("Windows did not let the input through. The app may run as administrator; the user has to do this step.")


def key_event(vk: int, up: bool, extended: bool = False) -> Input:
    flags = (2 if up else 0) | (1 if extended else 0)
    return Input(1, InputUnion(key=KeyInput(vk, user32.MapVirtualKeyW(vk, 0), flags, 0, MARK)))


def char_event(unit: int, up: bool) -> Input:
    return Input(1, InputUnion(key=KeyInput(0, unit, 4 | (2 if up else 0), 0, MARK)))


def mouse_event(flags: int, data: int = 0) -> Input:
    return Input(0, InputUnion(mouse=MouseInput(0, 0, data & 0xFFFFFFFF, flags, 0, MARK)))


def title(hwnd, cuts=None) -> str:
    text = ctypes.create_unicode_buffer(400)
    if user32.GetWindowTextW(hwnd, text, 400) >= 399:
        if cuts is not None:
            cuts.add("windowTitleLimit")
        return ""
    value = text.value
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        if cuts is not None:
            cuts.add("invalidUnicodeField")
        return ""
    return value


def window_class(hwnd) -> str:
    text = ctypes.create_unicode_buffer(200)
    user32.GetClassNameW(hwnd, text, 200)
    return text.value


def pid_of(hwnd) -> int:
    pid = wintypes.DWORD()
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return pid.value


def frame(hwnd) -> tuple[int, int, int, int]:
    rect = wintypes.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(rect))
    return rect.left, rect.top, rect.right, rect.bottom


def exe_of(pid: int) -> str:
    handle = kernel32.OpenProcess(0x1000, False, pid)
    if not handle:
        return ""
    try:
        path, size = ctypes.create_unicode_buffer(1024), wintypes.DWORD(1024)
        return path.value if kernel32.QueryFullProcessImageNameW(handle, 0, path, ctypes.byref(size)) else ""
    finally:
        kernel32.CloseHandle(handle)


def product(path: str) -> str:
    """The name a program gives itself, such as "Google Chrome" for chrome.exe."""
    size = version.GetFileVersionInfoSizeW(path, None)
    data = ctypes.create_string_buffer(size or 1)
    if not size or not version.GetFileVersionInfoW(path, 0, size, data):
        return ""
    found, length = ctypes.c_void_p(), wintypes.UINT()
    if not version.VerQueryValueW(data, "\\VarFileInfo\\Translation", ctypes.byref(found), ctypes.byref(length)) or length.value < 4:
        return ""
    language, page = (ctypes.c_ushort * 2).from_address(found.value)
    if not version.VerQueryValueW(data, f"\\StringFileInfo\\{language:04x}{page:04x}\\FileDescription", ctypes.byref(found), ctypes.byref(length)):
        return ""
    return ctypes.wstring_at(found.value).strip()


@dataclass(frozen=True)
class App:
    hwnd: int
    pid: int
    exe: str  # file name
    name: str
    path: str = ""

    @property
    def shared(self) -> bool:
        """Store apps all sit in windows of one process, so there the window counts instead."""
        return self.exe.lower() == "applicationframehost.exe"

    def owns(self, hwnd) -> bool:
        return bool(hwnd) and (user32.GetAncestor(hwnd, 3) == self.hwnd or (not self.shared and pid_of(hwnd) == self.pid))

    @property
    def info(self) -> dict:
        """An approval is for one `bundle`: the full path, or the window where that says nothing about the app."""
        return {"name": self.name, "bundle": f"window:{self.hwnd}" if self.shared or not self.path else self.path.lower()}

    @property
    def terminal(self) -> bool:
        return is_terminal(self.exe, window_class(self.hwnd))


def app_of(hwnd) -> App | None:
    if not hwnd or not user32.IsWindow(hwnd):
        return None
    pid = pid_of(hwnd)
    path = exe_of(pid)
    exe = os.path.basename(path)
    name = title(hwnd) if exe.lower() == "applicationframehost.exe" else product(path) or exe.rsplit(".", 1)[0]
    return App(hwnd, pid, exe, name or "?", path)


def windows() -> list[int]:
    """Visible top-level windows with a title, front to back."""
    found = []

    def visit(hwnd, _):
        if user32.IsWindowVisible(hwnd) and title(hwnd) and pid_of(hwnd) != os.getpid() and window_class(hwnd) not in {"Progman", "Shell_TrayWnd"}:
            found.append(hwnd)
        return True

    user32.EnumWindows(EnumProc(visit), 0)
    return found


def bring_to_front(hwnd, guard=lambda: None) -> bool:
    guard()
    if user32.IsIconic(hwnd):
        user32.ShowWindow(hwnd, 9)
    for attempt in range(12):
        if user32.GetAncestor(user32.GetForegroundWindow(), 3) == user32.GetAncestor(hwnd, 3):
            return True
        # Windows only lets the app the user is working in hand over the front, so borrow that right for a moment.
        front = user32.GetWindowThreadProcessId(user32.GetForegroundWindow(), None)
        me = kernel32.GetCurrentThreadId()
        joined = attempt and front and front != me and user32.AttachThreadInput(me, front, True)
        try:
            guard()
            user32.BringWindowToTop(hwnd)
            guard()
            user32.SetForegroundWindow(hwnd)
        finally:
            if joined:
                user32.AttachThreadInput(me, front, False)
        time.sleep(0.05)
    return False


# Control types and properties of UI Automation, by their fixed numbers.
ROLES = {50000: "AXButton", 50002: "AXCheckBox", 50003: "AXComboBox", 50004: "AXTextField", 50005: "AXLink", 50006: "AXImage", 50007: "AXCell",
         50011: "AXMenuItem", 50013: "AXRadioButton", 50015: "AXSlider", 50019: "AXTab", 50020: "AXStaticText", 50024: "AXRow", 50029: "AXCell",
         50031: "AXMenuButton", 50035: "AXButton"}
RUNTIME_ID, RECT, KIND, NAME, FOCUS, ENABLED, CLASS, PASSWORD, OFFSCREEN = 30000, 30001, 30003, 30005, 30008, 30010, 30012, 30019, 30022
ARIA_ROLE, FORM_VALID, LIVE, DIALOG = 30101, 30103, 30135, 30174
HAS_ITEM_CONTAINER, HAS_VIRTUALIZED_ITEM = 30108, 30109
HAS_VALUE, HAS_TOGGLE, VALUE, READ_ONLY, SCROLL_X, SCROLL_Y, TOGGLED = 30043, 30041, 30045, 30046, 30057, 30058, 30086
INVOKE, VALUE_PATTERN, SCROLL_PATTERN, EXPAND, SELECT, TEXT_PATTERN, TOGGLE = 10000, 10002, 10004, 10005, 10010, 10014, 10015


class OwnedInput:
    """Only a down confirmed by SendInput grants the right to send its up."""

    def __init__(self):
        self.ups = {}
        self.lock = threading.RLock()

    def start(self, keys, guard, button=None, dx=0, dy=0):
        pairs = [(key_code(k), key_event(key_code(k), False, k in EXTENDED), key_event(key_code(k), True, k in EXTENDED)) for k in keys]
        if button:
            vk, down = (1, 2) if button == 'left' else (2, 8)
            pairs.append((vk, mouse_event(down), mouse_event(down * 2)))
        events = [down for _, down, _ in pairs]
        if dx or dy:
            events.append(Input(0, InputUnion(mouse=MouseInput(dx, dy, 0, 1, 0, MARK))))
        with self.lock:
            codes = {vk for vk, _, _ in pairs}
            if len(codes) != len(pairs) or codes.intersection(self.ups):
                raise Failure('Duplicate input.')
            for vk in (codes | {1, 2, 0x10, 0x11, 0x12, 0x5B, 0x5C}) - self.ups.keys():
                if user32.GetAsyncKeyState(vk) & 0x8000:
                    raise Failure('The user is holding a key or mouse button.')
            guard()
            count = user32.SendInput(len(events), (Input * len(events))(*events), ctypes.sizeof(Input))
            self.ups.update((vk, up) for vk, _, up in pairs[:count])
            if count != len(events):
                raise Failure('Windows blocked some or all of the input.')

    def tap(self, keys, guard):
        """One ordered SendInput batch; a partial prefix owns only its unmatched downs."""
        pairs = [(key_code(k), key_event(key_code(k), False, k in EXTENDED), key_event(key_code(k), True, k in EXTENDED)) for k in keys]
        with self.lock:
            codes = {vk for vk, _, _ in pairs}
            if len(codes) != len(pairs) or codes.intersection(self.ups):
                raise Failure('Duplicate input.')
            for vk in (codes | {1, 2, 0x10, 0x11, 0x12, 0x5B, 0x5C}) - self.ups.keys():
                if user32.GetAsyncKeyState(vk) & 0x8000:
                    raise Failure('The user is holding a key or mouse button.')
            guard()
            ordered = [(vk, down, up, False) for vk, down, up in pairs]
            ordered += [(vk, up, up, True) for vk, _, up in reversed(pairs)]
            events = [event for _, event, _, _ in ordered]
            count = user32.SendInput(len(events), (Input * len(events))(*events), ctypes.sizeof(Input))
            for vk, _, up, released in ordered[:count]:
                if released:
                    self.ups.pop(vk, None)
                else:
                    self.ups[vk] = up
            if count != len(events):
                raise Failure('Windows blocked some or all of the input.')

    def release(self, key=None):
        with self.lock:
            codes = [key if isinstance(key, int) else key_code(key)] if key else list(reversed(self.ups))
            for _ in range(2):
                for vk in codes:
                    if vk in self.ups:
                        try:
                            send([self.ups[vk]])
                        except Exception:
                            continue  # still try every other up
                        del self.ups[vk]
            if any(vk in self.ups for vk in codes):
                raise Failure('Windows blocked an input release.')


def release_typing_prefix(events, count):
    """Release only unmatched downs in the confirmed prefix, in reverse order."""
    owned = OwnedInput()
    for event in events[:count]:
        key = event.u.key
        # VK events pair by VK; Unicode packets pair by UTF-16 unit.
        identity = (key.vk, key.scan if key.flags & 4 else 0, key.flags & ~2)
        if key.flags & 2:
            owned.ups.pop(identity, None)
        else:
            owned.ups[identity] = Input(1, InputUnion(key=KeyInput(key.vk, key.scan, key.flags | 2, 0, MARK)))
    owned.release()


def partial_typing(accepted, error):
    reason = str(error) if isinstance(error, Failure) else 'Windows could not finish the typing action.'
    return Failure(f'Possible partial input: Windows accepted {accepted} typing events. {reason} '
                   'Inspect the field before doing anything else. Do not retry or replay the typing before inspection.')


SCOPE_ERROR = 'Only the original focused control is available. Start a new task to change targets.'


def scroll_args(a):
    direction, amount = a.get("direction"), a.get("amount", 10)
    if direction not in ("up", "down", "left", "right"):
        raise Failure("Scroll up, down, left or right.")
    if type(amount) not in (int, float) or not (1 <= amount <= 100 and amount == int(amount)):
        raise Failure("Scroll amount must be 1 to 100 whole lines.")
    return direction, int(amount)


_DIRECT = object()
DRAFT_ERROR = 'Cannot verify the draft and its destination. Check the composer before continuing.'
SUBMISSION_EXPIRED = 'Submission deadline is missing, invalid, or expired. Do not retry.'


def submission_open(deadline):
    # bool is an int subclass, but is not a wire timestamp. Equality is already expired.
    return type(deadline) is int and deadline > time.time_ns() // 1_000_000


@dataclass(frozen=True, repr=False)
class _Draft:
    token: str
    epoch: int
    app: App
    window: object
    window_id: tuple
    composer: object
    key: tuple
    body: str


@dataclass(frozen=True, repr=False)
class _Snapshot:
    id: str
    revision: int
    task: int
    epoch: int
    app: App
    focus_only: bool
    roots: tuple  # (HWND, UIA element, runtime ID) for the roots actually used
    pin: tuple | None
    foreground: int
    focus: tuple | None
    windows_complete: bool
    cut_reasons: tuple[str, ...]
    transcript_identity: dict | None = None

    def wire(self):
        info = {'id': self.id, 'acquisitionComplete': not self.cut_reasons, 'cutReasons': list(self.cut_reasons)}
        if self.transcript_identity is not None:
            info['transcriptIdentity'] = self.transcript_identity
        return info


@dataclass(repr=False)
class _Transcript:
    task: int
    focused: bool
    pin: tuple | None
    hwnd: int
    element: object
    key: tuple
    token: str = field(default_factory=lambda: secrets.token_hex(16))
    rows: dict = field(default_factory=dict)
    scope: tuple | None = None  # (UIA element, runtime ID, opaque token) from the last accepted proof


@dataclass(frozen=True, repr=False)
class _Typing:
    task: int
    epoch: int
    app: App
    window: tuple
    field: tuple
    role: str
    away: bool
    token: str


def approved_pointer(tool, args):
    return tool == 'scroll' or tool == 'click' and args.get('button') == 'right'


@dataclass(frozen=True, repr=False)
class _Pointer:
    task: int
    epoch: int
    app: App
    window: tuple
    tool: str
    args: dict
    token: str


class Hands:
    def timing_profile(self):
        """Declaration by this loaded executor; positive timed holds remain forbidden."""
        return {'version': 1, 'wait': True, 'hold': False}

    """Everything Claude can see and do. Create and use it on one thread."""

    def __init__(self, safety: Safety, mark=lambda rect, label: None, covers=lambda hwnd: False, has_draft=lambda: False):
        self._uia_thread = threading.current_thread()
        sys.coinit_flags = 0  # multithreaded, as UI Automation wants from a client without windows
        import comtypes.client
        self.com = comtypes.COMError
        self.uia = comtypes.client.GetModule("UIAutomationCore.dll")
        self.auto = comtypes.client.CreateObject("{ff48dba4-60ef-4201-aa87-54103eef594e}", interface=self.uia.IUIAutomation)
        self.cache = self.auto.CreateCacheRequest()
        for prop in (RUNTIME_ID, RECT, KIND, NAME, FOCUS, ENABLED, CLASS, PASSWORD, HAS_VALUE, HAS_TOGGLE, VALUE,
                     READ_ONLY, TOGGLED, DIALOG, ARIA_ROLE, FORM_VALID, LIVE):
            self.cache.AddProperty(prop)
        self.visible = self.auto.CreateAndCondition(self.auto.ControlViewCondition, self.auto.CreatePropertyCondition(OFFSCREEN, False))
        self.priority_filters = tuple(self.auto.CreateAndCondition(self.visible, self.auto.CreatePropertyCondition(prop, value))
                                      for prop, value in ((DIALOG, True), (ARIA_ROLE, 'dialog'), (ARIA_ROLE, 'alertdialog'),
                                                          (ARIA_ROLE, 'alert'), (FORM_VALID, False), (LIVE, 2)))
        self.safety, self.mark, self.covers, self.has_draft = safety, mark, covers, has_draft
        self.versions, self.pictures = Versions(), {}
        self.target: App | None = None
        self._draft = self._snapshot = self._last_window = None
        self._transcript = None
        self.last_text, self.last_crop = "", None
        self.clicked: Node | None = None
        self.described = None  # what the approval check was told about the keyboard focus
        self._typing = None
        self._pointer = self._pointer_dispatch = self._pointer_return = None
        self.visit = None  # (window of the user, task)
        self.player = self.view = None
        self.scope_task = self.pin = self.game_target = None
        self.focus_only = False
        self.target_path, self.target_frame = '', None

    # --- target ---

    def begin_task(self, task: int, app: App | None, *, focus_only=False, game=False):
        """Worker only, after Safety.begin. Never fall back to a window read if pinning fails."""
        self.safety.check(task)
        self.scope_task, self.focus_only = task, focus_only
        self.pin, self.target_path, self.target_frame = None, '', None
        self.game_target = app if game and not focus_only else None
        self.visit = self.described = self.view = self.last_crop = None
        self.last_text = ''
        self._last_window = None
        self._transcript = None
        self.versions.forget()
        self.pictures.clear()
        if self.player:
            self.player.stop()
            self.player = None
        self.set_target(app)
        if focus_only:
            try:
                if not app or is_private(app.name + app.exe) or user32.GetForegroundWindow() != app.hwnd:
                    raise Failure(SCOPE_ERROR)
                root = self.auto.GetFocusedElement()
                window = self.auto.ElementFromHandle(app.hwnd)
                if (not root or not root.GetRuntimeId() or root.CurrentControlType in (50032, 50033) or
                        self.auto.CompareElements(root, window) or not self.within(root, window)):
                    raise Failure(SCOPE_ERROR)
                window_id = self.element_identity(window)
                self.pin = (app, root, self.element_identity(root), window_id)
                self.check_pin()
                self.target_path = 'Focus / ' + ROLES.get(root.CurrentControlType, 'AXControl')[2:]
            except Exception:
                self.pin = None
                raise Failure(SCOPE_ERROR) from None

    def within(self, element, root):
        for _ in range(80):
            if not element:
                return False
            if self.auto.CompareElements(element, root):
                return True
            element = self.auto.RawViewWalker.GetParentElement(element)
        return False

    def check_pin(self, element=None, *, update_frame=True):
        self.safety.check(self.scope_task)
        if not self.pin:
            raise Failure(SCOPE_ERROR)
        app, root, identity, window_id = self.pin
        window = self.auto.ElementFromHandle(app.hwnd)
        if (self.target != app or user32.GetForegroundWindow() != app.hwnd or pid_of(app.hwnd) != app.pid or
                not self.same_element(window, window_id) or not self.same_element(root, identity) or root.CurrentIsOffscreen or
                not self.in_read_scope(root, window) or self.auto.CompareElements(root, window) or
                not self.in_read_scope(self.auto.GetFocusedElement(), root) or
                (element is not None and not self.in_read_scope(element, root))):
            raise Failure(SCOPE_ERROR)
        r = root.CurrentBoundingRectangle
        if r.right <= r.left or r.bottom <= r.top:
            raise Failure(SCOPE_ERROR)
        if update_frame:
            self.target_frame = (r.left, r.top, r.right, r.bottom)
        self.safety.check(self.scope_task)
        if user32.GetForegroundWindow() != app.hwnd:
            raise Failure(SCOPE_ERROR)
        return root

    def focused_look(self):
        return self.observe(focused=True)

    def set_target(self, app: App | None):
        self.retire_snapshot()
        self._draft = None
        self._typing = None
        self._pointer = None
        old = getattr(self, 'target', None)
        if not app or not old or (app.hwnd, app.pid) != (old.hwnd, old.pid):
            self._transcript = None
        self.target = app
        self.safety.target = app.hwnd if app else 0
        self.clicked = None

    def require_target(self) -> App:
        """The app, with the window of it that is in front now."""
        if pin := getattr(self, '_pointer_dispatch', None):
            self.pointer_window(pin)
            return pin.app
        app = self.target
        if self.focus_only:
            self.check_pin()
            return app
        if app is None:
            raise Failure("There is no target app. Open one with open_app.")
        front = user32.GetAncestor(user32.GetForegroundWindow(), 2)
        if front != app.hwnd and app.owns(front) and user32.IsWindowVisible(front):
            app = replace(app, hwnd=front)
        elif not user32.IsWindow(app.hwnd):
            other = next((h for h in windows() if not app.shared and pid_of(h) == app.pid), None)
            if other is None:
                raise Failure("The target app is not running, or has no open window.")
            app = replace(app, hwnd=other)
        if app != self.target:
            self.retire_snapshot()
            self._draft = None
            self._transcript = None
        self.target, self.safety.target = app, app.hwnd
        return app

    def away(self) -> bool:
        """The user is in another app than the one Claude works in, or is writing in the bar."""
        if pin := getattr(self, '_pointer_dispatch', None):
            return self.pointer_front(pin.app) != pin.app.hwnd
        return not self.require_target().owns(user32.GetForegroundWindow()) or self.has_draft()

    # --- seeing ---

    def node(self, element, cuts=None) -> tuple[Node, dict]:
        kind, get = element.CachedControlType, element.GetCachedPropertyValue
        role, name = ROLES.get(kind, ""), element.CachedName or ""
        editable = kind in {50004, 50030} and bool(get(HAS_VALUE)) and not get(READ_ONLY) or (get(CLASS) or "").startswith("RichEdit")
        password = bool(element.CachedIsPassword or (cuts is not None and element.CurrentIsPassword))
        if kind == 50030 and editable:
            role = "AXTextArea"
        elif kind == 50004 and not editable:
            role = "AXStaticText"
            if not password:
                name = name or str(get(VALUE) or "")
        if password and cuts is not None:
            name = ""  # do not trust a provider to keep the value out of its Name property
            cuts.add('secureContentExcluded')
        if cuts is not None and len(name) > FIELD_BYTES:
            cuts.add('fieldByteLimit')
            # Do not give an actionable ID to a row whose identity label we cannot retain.
            name = role = ''
        r = element.CachedBoundingRectangle
        node = Node(tuple(get(RUNTIME_ID) or ()), role, name, (r.left, r.top, r.right, r.bottom), element, kind)
        item = {"node": node, "focused": bool(element.CachedHasKeyboardFocus), "disabled": not element.CachedIsEnabled, "password": password}
        if role in EDITABLE and not item["password"]:
            value = str(get(VALUE) or "") or (self.document_text(element, cuts) if kind != 50003 else "")
            if cuts is not None and len(value) > FIELD_BYTES:
                cuts.add('fieldByteLimit')
            else:
                item['value'] = value
        elif not password and get(HAS_TOGGLE):
            item["value"] = int(get(TOGGLED) or 0)
        return node, item

    def pattern(self, element, number: int, name: str):
        try:
            found = element.GetCurrentPattern(number)
            return found.QueryInterface(getattr(self.uia, f"IUIAutomation{name}Pattern")) if found else None
        except (self.com, ValueError):
            return None

    def document_text(self, element, cuts=None) -> str:
        text = self.pattern(element, TEXT_PATTERN, "Text")
        try:
            if not text:
                return ''
            span = text.DocumentRange
            value = span.GetText(TEXT_LIMIT) or ''
            # BSTR length is in UTF-16 units. Even one unit short of the limit can
            # indicate a provider stopped before returning half a surrogate pair.
            if len(value) >= TEXT_LIMIT - 1 or len(value.encode('utf-16-le')) // 2 >= TEXT_LIMIT - 1:
                if cuts is not None:
                    cuts.add('uiaTextLimit')
                return ''
            if cuts is not None:
                # Some providers can return a shorter prefix. Accept it only if
                # UIA can prove it spans the whole document, not part of a cluster.
                if value:
                    match = span.FindText(value, False, False)
                    complete = match and all(span.CompareEndpoints(end, match, end) == 0 for end in (0, 1))
                else:
                    complete = span.CompareEndpoints(0, span, 1) == 0
                if not complete:
                    cuts.add('uiaTextExtentUnknown')
                    return ''
            return value
        except UnicodeEncodeError:
            if cuts is not None:
                cuts.add('invalidUnicodeField')
            return ''
        except self.com:
            if cuts is not None:
                cuts.add('uiaReadFailed')
            return ""

    def roots(self, app: App, cuts: set[str]) -> list[int]:
        """Bounded enumeration of the window and its own popups, never other app windows."""
        found = [app.hwnd]
        visits = 0

        if app.shared:
            return found

        foreground = user32.GetForegroundWindow()
        if (foreground and foreground != app.hwnd and pid_of(foreground) == app.pid and
                user32.IsWindowVisible(foreground) and self.owned_root(foreground, app.hwnd)):
            found.append(foreground)

        def visit(hwnd, _):
            nonlocal visits
            if visits >= ROOT_VISITS:
                cuts.add('windowVisitLimit')
                return False
            visits += 1
            if (hwnd not in found and user32.IsWindowVisible(hwnd) and pid_of(hwnd) == app.pid and
                    self.owned_root(hwnd, app.hwnd)):
                if len(found) == ROOT_LIMIT:
                    cuts.add('windowLimit')
                    return False
                found.append(hwnd)
            return True

        if not user32.EnumWindows(EnumProc(visit), 0) and not cuts & {'windowLimit', 'windowVisitLimit'}:
            cuts.add('windowEnumerationFailed')
        return found

    @staticmethod
    def element_identity(element):
        key = tuple(element.GetRuntimeId() or ()) if element else ()
        if not key:
            raise Failure(STALE)
        return element, key

    def same_element(self, element, identity):
        known, key = identity
        return bool(element and tuple(element.GetRuntimeId() or ()) == key and self.auto.CompareElements(element, known))

    def in_read_scope(self, element, root, *, include_password=False):
        for _ in range(80):
            if not element:
                return False
            same = self.auto.CompareElements(element, root)
            if element.CurrentIsPassword and (same or not include_password):
                return False
            if same:
                return True
            element = self.auto.RawViewWalker.GetParentElement(element)
            include_password = False  # only a normal read may show a password row, never its children
        return False

    def window_element(self, app, hwnd):
        if (not user32.IsWindow(hwnd) or pid_of(hwnd) != app.pid or
                (hwnd != app.hwnd and (not user32.IsWindowVisible(hwnd) or not self.owned_root(hwnd, app.hwnd)))):
            raise Failure(STALE)
        return self.auto.ElementFromHandle(hwnd)

    @staticmethod
    def owned_root(hwnd, owner):
        return user32.GetWindow(hwnd, 4) == owner or user32.GetAncestor(hwnd, 3) == owner

    def capture_focus(self, roots, foreground):
        # No focus query into an unrelated foreground window.
        if not any(hwnd == foreground for hwnd, _, _ in roots):
            return None
        e = self.auto.GetFocusedElement()
        if not e or not any(self.within(e, root) for _, root, _ in roots):
            return None
        return self.element_identity(e)

    def read(self, scopes, focus, focused, cuts):
        """Probe focus and the tail/owned dialogs before the forward walk spends its visit budget."""
        walker = self.auto.RawViewWalker
        items, sampled, forward_order, seen = {}, {}, {}, {}
        exact_identity = True
        visits = 0

        def walk_call(name, e, limit):
            nonlocal visits
            if visits >= limit:
                raise StopIteration
            if visits % 64 == 0:
                self.safety.check(self.safety.task)
            visits += 1
            return getattr(walker, name)(e)

        def candidate(e, root, priority, *, require_scope=False, forward=False, parent=None):
            nonlocal exact_identity
            live_password = e.CurrentIsPassword
            if live_password:
                cuts.add('secureContentExcluded')
                if focused:
                    items.pop(tuple(e.GetRuntimeId() or ()), None)
                    return False, False
            if require_scope and not self.in_read_scope(e, root, include_password=not focused):
                cuts.add('uiaScopeUnverified')
                return False, False
            _, key = self.element_identity(e)
            known = seen.setdefault(key, e)
            if exact_identity and known is not e:
                try:
                    exact_identity = bool(self.auto.CompareElements(e, known))
                except self.com:
                    exact_identity = False
            if forward:
                if key in forward_order:
                    exact_identity = False
                forward_order[key] = e, parent
            sample_key = (key, live_password)
            if sample_key in sampled:
                item, semantic, container = sampled[sample_key]
            elif e.CurrentIsControlElement and not e.CurrentIsOffscreen:
                cached = e.BuildUpdatedCache(self.cache)
                if focused and cached.CachedIsPassword:
                    cuts.add('secureContentExcluded')
                    items.pop(key, None)
                    return False, False
                node, item = self.node(cached, cuts)
                if exact_identity and cached is not e:
                    try:
                        exact_identity = bool(self.auto.CompareElements(cached, e))
                    except self.com:
                        exact_identity = False
                get = cached.GetCachedPropertyValue
                container = (get(DIALOG) is True or get(ARIA_ROLE) in ('dialog', 'alertdialog', 'alert') or
                             node.kind == 50032 and not self.auto.CompareElements(e, root))
                semantic = container or get(FORM_VALID) is False or get(LIVE) in (1, 2)
                sampled[sample_key] = item, semantic, container
            else:
                return not live_password, False
            priority = 0 if item.get('focused') else min(priority, 1) if semantic else priority
            node = item['node']
            if node.key != key:
                cuts.add('uiaIdentityChanged')
                return False, False
            if item.get('password'):
                items.pop(key, None)
            if node.role and (key not in items or items[key]['priority'] > priority):
                items[key] = dict(item, priority=priority)
            return not (live_password or item.get('password')), container

        def scan(start, root, limit, reverse=False, priority=3, forward=False):
            # Iterative DFS, retrieving at most one next sibling at a time.
            stack, e = [], start
            child = 'GetLastChildElement' if reverse else 'GetFirstChildElement'
            sibling = 'GetPreviousSiblingElement' if reverse else 'GetNextSiblingElement'
            while e:
                try:
                    descend, semantic = candidate(e, root, priority, require_scope=focused, forward=forward,
                                                  parent=stack[-1][0] if stack else None)
                except (self.com, Failure):
                    cuts.add('uiaReadFailed')
                    descend = semantic = False
                next_child = walk_call(child, e, limit) if descend else None
                if next_child:
                    stack.append((e, priority))
                    e, priority = next_child, min(priority, 1) if semantic else priority
                    continue
                while not self.auto.CompareElements(e, start):
                    other = walk_call(sibling, e, limit)
                    if other:
                        e = other
                        break
                    e, priority = stack.pop()
                else:
                    break

        if focus:
            e = focus[0]
            for root in scopes:
                if not self.within(e, root):
                    continue
                try:
                    candidate(e, root, 0, require_scope=True)
                    # Nearby controls in the focused dialog/region, without the scope's siblings.
                    parent = walk_call('GetParentElement', e, PRIORITY_VISITS)
                    if parent and not self.auto.CompareElements(parent, root) and self.in_read_scope(parent, root):
                        scan(parent, root, PRIORITY_VISITS, reverse=True, priority=2)
                except StopIteration:
                    pass  # the normal walk below still covers this range if it fits
                except (self.com, Failure):
                    cuts.add('uiaReadFailed')
                break
        for root in scopes:
            owned = root is not scopes[-1]
            if owned:
                try:
                    scan(root, root, visits + PRIORITY_VISITS, priority=1)
                except StopIteration:
                    pass
                except self.com:
                    cuts.add('uiaReadFailed')
            # One result per native condition, not an unbounded COM element array.
            # The provider's work inside FindFirst (as inside TreeWalker) is opaque.
            for condition in self.priority_filters:
                try:
                    e = root.FindFirst(4, condition)
                    if e:
                        if self.in_read_scope(e, root, include_password=not focused):
                            scan(e, root, visits + PRIORITY_VISITS // 4, reverse=True, priority=1)
                        else:
                            cuts.add('uiaScopeUnverified')
                except StopIteration:
                    pass
                except (self.com, Failure):
                    cuts.add('uiaPriorityProbeFailed')
            try:
                scan(root, root, visits + PRIORITY_VISITS, reverse=True, priority=1 if owned else 3)
            except StopIteration:
                pass
            except self.com:
                cuts.add('uiaReadFailed')
        for i, root in enumerate(scopes):
            try:
                scan(root, root, TREE_VISITS, priority=1 if not focused and i < len(scopes) - 1 else 3, forward=True)
            except StopIteration:
                cuts.add('uiaVisitLimit')
                break
            except self.com:
                cuts.add('uiaReadFailed')
        # Keep the regular tree order within each priority when reachable in the forward walk.
        ordered = [items[k] for k in forward_order if k in items] + [item for k, item in items.items() if k not in forward_order]
        return ordered, exact_identity and seen.keys() <= forward_order.keys(), forward_order

    @staticmethod
    def _transcript_id(key):
        return 0 < len(key) <= TRANSCRIPT_ID_PARTS and all(type(part) is int for part in key)

    def _transcript_scope(self, task, window, window_key, walked):
        """Recognize only an explicit UIA ARIA log, including candidates with no display row."""
        scope = None
        for i, (key, (element, parent)) in enumerate(walked.items()):
            if i % 64 == 0:
                self.safety.check(task)
            if element.GetCurrentPropertyValue(ARIA_ROLE) == 'log':
                if scope is not None or parent is None or element.CurrentIsOffscreen:
                    return None
                scope = element, key
        if scope is None:
            return None

        walker, checked, members = self.auto.RawViewWalker, {}, set()
        for i, (key, (element, parent)) in enumerate(walked.items()):
            if i % 64 == 0:
                self.safety.check(task)
            if (not self._transcript_id(key) or self.element_identity(element)[1] != key or
                    element.CurrentIsPassword):
                return None
            parent_key = checked.get(id(parent))
            if parent is None:
                if i != 0 or key != window_key or not self.auto.CompareElements(element, window):
                    return None
            elif parent_key is None or not self.same_element(walker.GetParentElement(element), (parent, parent_key)):
                return None  # Verify even outside rows: a failed ancestry check is not proof of exclusion.
            if parent_key == scope[1] or parent_key in members:
                members.add(key)
            if key == scope[1] or key in members:
                get = element.GetCurrentPropertyValue
                if (element.CurrentIsOffscreen or any(get(prop) is True for prop in
                        (HAS_ITEM_CONTAINER, HAS_VIRTUALIZED_ITEM, SCROLL_X, SCROLL_Y))):
                    return None  # UIA may expose only a viewport of the transcript.
            checked[id(element)] = key
        if scope[0].GetCurrentPropertyValue(ARIA_ROLE) != 'log':
            return None
        return scope, members

    def _transcript_tokens(self, task, focused, roots, items, nodes, walked, complete):
        """Supplementary identity only; never used to continue a snapshot or resolve an action."""
        # A pin does not prove uniqueness across the window; mixed-window captures have no single scope.
        if not complete or focused or len(roots) != 1 or len(nodes) > TRANSCRIPT_ROWS:
            return None
        hwnd, window, key = roots[0]
        state = getattr(self, '_transcript', None)
        try:
            proof = self._transcript_scope(task, window, key, walked)
            if proof is None:
                return None
            (scope, scope_key), members = proof
            displayed = {node.key for node in nodes if node.key in members}
            if not displayed or any(
                    item['node'].key in members and item['node'].key not in displayed and item['node'].label.strip()
                    for item in items):
                return None  # A display deduplication is not evidence that the omitted row is redundant.
            reserved = set()
            if state is not None:
                reserved.update(token for _, token in state.rows.values())
                reserved.add(state.token)
                if state.scope is not None:
                    reserved.add(state.scope[2])
            if (state is None or state.task != task or state.focused != focused or state.pin is not self.pin or
                    state.hwnd != hwnd or state.key != key or not self.same_element(window, (state.element, state.key))):
                state = _Transcript(task, focused, self.pin, hwnd, window, key)
                if state.token in reserved:
                    return None
                reserved.add(state.token)

            def fresh():
                token = secrets.token_hex(16)
                if token in reserved:
                    raise Failure(STALE)  # Never publish a colliding proof.
                reserved.add(token)
                return token

            scope_token = (state.scope[2] if state.scope and scope_key == state.scope[1] and
                           self.same_element(scope, state.scope[:2]) else fresh())
            current, tokens = {}, []
            for node in nodes:
                entry = walked.get(node.key)
                if not entry or node.key in current or not self.same_element(node.element, (entry[0], node.key)):
                    return None
                old = state.rows.get(node.key)
                token = old[1] if old and self.auto.CompareElements(node.element, old[0]) else fresh()
                current[node.key] = node.element, token
                tokens.append(token)
        except (self.com, Failure):
            return None
        return state, current, tokens, (scope, scope_key, scope_token), members

    def retire_snapshot(self):
        self._snapshot = None
        return self.safety.retire_capture()

    def same_scope(self, snapshot):
        if (self.target is not snapshot.app or self.safety.target != snapshot.app.hwnd or
                self.focus_only != snapshot.focus_only or self.pin is not snapshot.pin):
            return False
        if user32.GetForegroundWindow() != snapshot.foreground:
            return False
        roots = snapshot.roots
        if snapshot.focus_only:
            self.check_pin(update_frame=False)
        else:
            cuts = set()
            handles = self.roots(snapshot.app, cuts)
            if not snapshot.windows_complete or cuts or set(handles) != {h for h, _, _ in roots}:
                return False
        for hwnd, e, key in roots:
            if not user32.IsWindowVisible(hwnd) or user32.IsIconic(hwnd):
                return False
            live = self.window_element(snapshot.app, hwnd)
            if not self.same_element(live, (e, key)) or live.CurrentIsPassword:
                return False
        if snapshot.focus is None and any(hwnd == snapshot.foreground for hwnd, _, _ in roots):
            return False  # a foreground capture with no provable focus can be read, not continued
        if snapshot.focus and snapshot.focus[0].CurrentIsPassword:
            return False  # never continue through a secure focused control
        return self.same_focus(roots, snapshot.foreground, snapshot.focus)

    def same_focus(self, roots, foreground, known):
        focus = self.capture_focus(roots, foreground)
        return (user32.GetForegroundWindow() == foreground and
                (focus is None if known is None else bool(focus and self.same_element(focus[0], known))))

    def check_snapshot(self, args, task):
        """Pure identity check: no require_target, observation, or needs_look reset."""
        if threading.current_thread() is not self._uia_thread:
            raise Failure(STALE)  # never dereference the captured COM elements on Tk or the agent loop
        s, snapshot = self.safety, self._snapshot
        with s.lock:
            if (set(args) != {'_checkSnapshot'} or not isinstance(args['_checkSnapshot'], str) or snapshot is None or
                    args['_checkSnapshot'] != snapshot.id or self.player or
                    snapshot.id != s.capture_id or snapshot.revision != s.capture_revision or task != snapshot.task or
                    s.receipt(task) != snapshot.epoch or s.needs_look):
                raise Failure(STALE)
        try:
            valid = self.same_scope(snapshot)
        except (self.com, Failure):
            valid = False
        with s.lock:
            if not valid and s.capture_id == snapshot.id:
                self.retire_snapshot()
            if not valid or s.capture_id != snapshot.id or s.receipt(task) != snapshot.epoch or s.needs_look:
                raise Failure(STALE)
        return {'ok': True}

    def observe(self, *, focused=False, resume_hwnd=None):
        """A page that is loading moves its focus while it is read. Read a whole new snapshot then, never a part of the old one."""
        for _ in range(4):
            try:
                return self._observe(focused=focused, resume_hwnd=resume_hwnd)
            except Moved:
                if focused or resume_hwnd is not None:
                    raise
                time.sleep(0.15)
        return self._observe()

    def _observe(self, *, focused=False, resume_hwnd=None):
        self.retire_snapshot()
        root = self.check_pin() if focused else None
        app = self.target if focused or resume_hwnd is not None else self.require_target()
        s = self.safety
        task, epoch, revision = s.task, s.receipt(s.task), s.capture_revision
        s.check(task)
        if not app or is_private(app.name + app.exe):
            raise Failure(SCOPE_ERROR)
        if resume_hwnd is not None and (app.hwnd != resume_hwnd or user32.GetForegroundWindow() != resume_hwnd or
                                        not self._last_window or self._last_window[0] != resume_hwnd):
            raise Failure(STALE)
        if not focused and user32.IsIconic(app.hwnd):
            user32.ShowWindow(app.hwnd, 4)
            time.sleep(0.4)
        cuts = set()
        handles = [app.hwnd] if focused else self.roots(app, cuts)
        windows_complete = not cuts
        roots = []
        for hwnd in handles:
            try:
                roots.append((hwnd, *self.element_identity(self.window_element(app, hwnd))))
            except (self.com, Failure):
                if hwnd == app.hwnd:
                    raise Failure(STALE) from None
                cuts.add('uiaRootUnavailable')
                windows_complete = False
        foreground = user32.GetForegroundWindow()
        if resume_hwnd is not None and (foreground != resume_hwnd or not self.same_element(roots[0][1], self._last_window[1:])):
            raise Failure(STALE)
        focus = self.capture_focus(roots, foreground)
        if focus is None and any(hwnd == foreground for hwnd, _, _ in roots):
            cuts.add('uiaFocusUnavailable')
        if focused:
            scopes = [root]
        else:
            # Owned popups (foreground first), followed by the exact main root.
            scopes = [e for _, e, _ in sorted(roots[1:], key=lambda r: r[0] != foreground)] + [roots[0][1]]
        items, exact_identity, walked = self.read(scopes, focus, focused, cuts)
        if focused:
            self.check_pin()
            header = 'targetPath: ' + self.target_path + '\n'
        else:
            name = whole_field(app.name, 400, cuts)
            label = whole_field(title(app.hwnd, cuts), 800, cuts)
            header = f'app: {name}\nwindow: {label}\n'
        nodes, lines, _ = listing(items, SCREEN_BYTES - len(header.encode('utf-8')), cuts=cuts,
                                  id_bytes=len(str(self.versions.last_node + len(items))))
        if not nodes:
            cuts.add('noReadableUIAElements')
        identity = self._transcript_tokens(task, focused, roots, items, nodes, walked, windows_complete and exact_identity and not cuts)
        if identity is not None:
            window_cuts = set()
            if self.roots(app, window_cuts) != handles or window_cuts:
                identity = None
        # Recheck exact roots used before releasing rows, even if some other roots were omitted.
        for hwnd, e, key in roots:
            if not self.same_element(self.window_element(app, hwnd), (e, key)):
                raise Moved(STALE)
        if not self.same_focus(roots, foreground, focus):
            raise Moved(STALE)
        with s.lock:
            s.check(task)
            if s.capture_revision != revision or s.receipt(task) != epoch:
                raise Failure(STALE)
            ids = self.versions.add(nodes)
            transcript = None
            if identity is not None and len(set(ids)) == len(ids):
                state, rows, tokens, scope, members = identity
                display_ids = list(map(str, ids))
                # Retain only the rows from the last accepted exact capture.
                # A later incarnation of a disappeared row must get a new token.
                state.rows, state.scope = rows, scope
                self._transcript = state
                transcript = {'window': state.token, 'rows': dict(zip(display_ids, tokens)), 'scope': scope[2],
                              'scopeRows': [action for action, node in zip(display_ids, nodes) if node.key in members]}
            snapshot = _Snapshot(secrets.token_hex(16), revision, task, epoch, app, focused, tuple(roots), self.pin,
                                 foreground, focus, windows_complete, tuple(sorted(cuts)), transcript)
            if focused:
                self.versions.nodes = dict(zip(ids, nodes))
            self.last_text = header + '\n'.join(f'{i} {line}' for i, line in zip(ids, lines))
            self._snapshot = snapshot
            self._last_window = roots[0]
            s.capture_id = snapshot.id
        return self.last_text

    def look(self) -> str:
        return self.focused_look() if self.focus_only else self.observe()

    def settled(self) -> str:
        """The screen as soon as it has changed and stopped changing, or after as long as a fixed wait would take."""
        plain = lambda text: text.replace(" focused", "")
        before, deadline = plain(self.last_text), time.monotonic() + 0.32
        now = self.look()
        while time.monotonic() < deadline:
            time.sleep(0.06)
            following = self.look()
            if following == now and plain(now) != before:
                break
            now = following
        return now

    def capture(self, shot: Shot | None):
        if self.focus_only:
            raise Failure(SCOPE_ERROR)
        from PIL import Image, ImageGrab
        app = self.require_target()
        if is_private(app.name + app.exe):
            raise Failure(SCOPE_ERROR)
        left, top, right, bottom = frame(app.hwnd)
        if right - left < 2 or bottom - top < 2 or user32.IsIconic(app.hwnd):
            raise Failure("The window is not visible.")
        if shot is None:
            shot = Shot(left, top, right - left, bottom - top, min(1, 1280 / max(right - left, bottom - top)))
        if app.owns(user32.GetForegroundWindow()):
            image = ImageGrab.grab((left, top, right, bottom), all_screens=True)
        else:
            image = self.print_window(app.hwnd, right - left, bottom - top)
        box = (round(shot.left - left), round(shot.top - top), round(shot.left - left + shot.width), round(shot.top - top + shot.height))
        if box[0] < 0 or box[1] < 0 or box[2] > image.width + 1 or box[3] > image.height + 1:
            raise Failure("That part of the window is not visible any more.")
        return shot, image.convert("RGB").crop(box).resize(shot.pixels, Image.LANCZOS)

    @staticmethod
    def print_window(hwnd, width: int, height: int, place: tuple[int, int] | None = None):
        """A picture of a window behind others, or with `place` of that part of the screen, which is quicker than ImageGrab."""
        from PIL import Image
        source = user32.GetDC(None) if place else user32.GetWindowDC(hwnd)
        memory, bitmap = gdi32.CreateCompatibleDC(source), gdi32.CreateCompatibleBitmap(source, width, height)
        old = gdi32.SelectObject(memory, bitmap)
        try:
            if not (gdi32.BitBlt(memory, 0, 0, width, height, source, *place, 0x00CC0020) if place else user32.PrintWindow(hwnd, memory, 2)):
                raise Failure("The window could not be pictured.")
            header = ctypes.create_string_buffer(
                (40).to_bytes(4, "little") + width.to_bytes(4, "little") + (-height).to_bytes(4, "little", signed=True)
                + (1).to_bytes(2, "little") + (32).to_bytes(2, "little") + bytes(24), 40)
            data = ctypes.create_string_buffer(width * height * 4)
            gdi32.SelectObject(memory, old)
            gdi32.GetDIBits(memory, bitmap, 0, height, data, header, 0)
            return Image.frombuffer("RGB", (width, height), data, "raw", "BGRX", 0, 1)
        finally:
            gdi32.DeleteObject(bitmap)
            gdi32.DeleteDC(memory)
            user32.ReleaseDC(hwnd, source)

    def shoot(self) -> dict:
        shot, image = self.capture(self.last_crop)
        number = self.versions.add_shot(shot)
        self.pictures[number] = image
        out = io.BytesIO()
        image.save(out, "JPEG", quality=70)
        return {"text": f"screenshot version: {number}, {image.width}x{image.height} pixels", "image": base64.b64encode(out.getvalue()).decode()}

    def point(self, a: dict) -> tuple[int, int]:
        """A coordinate means "what was drawn there". Refuses when something else is there now."""
        from PIL import ImageChops
        shot = self.versions.shot(a["version"])
        place = shot.point(a["x"], a["y"])
        _, now = self.capture(shot)
        before = self.pictures.get(int(a["version"]))
        box = tuple(max(0, round(v)) for v in (a["x"] - 12, a["y"] - 12, a["x"] + 12, a["y"] + 12))
        if before is None or before.size != now.size:
            raise Failure("The picture around that point has changed. Take a new screenshot.")
        difference = ImageChops.difference(before.crop(box), now.crop(box)).convert("L").point(lambda v: 255 if v > 16 else 0)
        changed = difference.getbbox()
        if changed and changed[2] - changed[0] > 2:  # a text cursor is up to 2 columns wide
            raise Failure("The picture around that point has changed. Take a new screenshot.")
        return place

    # --- focus ---

    def focused(self) -> Node | None:
        try:
            element = self.auto.GetFocusedElementBuildCache(self.cache)
            return self.node(element)[0] if element else None
        except (self.com, ValueError):
            return None

    def is_on_clicked(self, focus: Node | None) -> bool:
        """The focus is the element clicked last, inside it, or around it."""
        if not focus or not self.clicked:
            return False

        def within(inner: Node, outer: Node) -> bool:
            element = inner.element
            for _ in range(8):
                if tuple(element.GetRuntimeId() or ()) == outer.key:
                    return True
                element = self.auto.ControlViewWalker.GetParentElement(element)
                if not element:
                    return False
            return False

        try:
            return within(focus, self.clicked) or (focus.role in EDITABLE and within(self.clicked, focus))
        except (self.com, ValueError):
            return False

    def require_front(self, task: int):
        if pin := getattr(self, '_pointer_dispatch', None):
            self.pointer_window(pin, foreground=True)
            return
        self.input_guard(task)
        if not self.require_target().owns(user32.GetForegroundWindow()):
            raise Failure("The user went to another app just now. Call look and go on.")

    def input_guard(self, task):
        self.safety.check(task)
        if getattr(self, 'has_draft', lambda: False)():
            self.safety.set_draft(task, True)
            raise Failure('The user has a draft. Resume explicitly when ready.')
        if self.safety.needs_look:
            raise Failure(STEPPED_IN)
        self.safety.check(task)

    def external_draft(self, task: int) -> bool:
        """Worker-only probe for UI after a physical typing event. Never return field contents."""
        if self.safety.task != task or not self.safety.running:
            return False
        try:
            e = self.auto.GetFocusedElement()
            if self.focus_only and (not self.pin or not self.within(e, self.pin[1])):
                return True
            return not e or bool(e.CurrentIsPassword or e.CurrentControlType in (50004, 50003, 50030) or
                                 e.GetCurrentPropertyValue(HAS_VALUE) and not e.GetCurrentPropertyValue(READ_ONLY))
        except Exception:
            return True

    def require_focus(self, task: int, same: bool, secret_allowed: bool = False):
        """The keyboard goes where the approval check looked, and not into a password field."""
        self.require_front(task)
        focus = self.focused()
        if same and (focus.key if focus else None) != self.described:
            raise Failure("The keyboard focus moved just now. Nothing was typed. Call look and try again.")
        if not secret_allowed:
            if not focus:
                raise Failure("Windows does not say where the keyboard is, so it could be a password field. Click the field first.")
            if focus.element.CachedIsPassword:
                raise Failure("This is a password field. The user has to type it.")
        self.described = focus.key if focus else None

    def _verify_composer(self, draft, task, expected):
        """Live ValuePattern only. Never infer a body from a label or a cached screen."""
        self.input_guard(task)
        app = draft.app
        if (self.target is not app or draft.epoch != self.safety.epoch or
                user32.GetForegroundWindow() != app.hwnd or pid_of(app.hwnd) != app.pid):
            raise Failure(DRAFT_ERROR)
        window = self.auto.ElementFromHandle(app.hwnd)
        e = self.auto.GetFocusedElement()
        if self.focus_only:
            self.check_pin(e)
        if (not draft.window_id or not draft.key or not e or not window or
                tuple(window.GetRuntimeId()) != draft.window_id or not self.auto.CompareElements(window, draft.window) or
                tuple(e.GetRuntimeId()) != draft.key or not self.auto.CompareElements(e, draft.composer) or
                not self.within(e, window) or self.auto.CompareElements(e, window) or
                e.CurrentControlType not in (50004, 50030) or e.CurrentIsPassword or
                e.CurrentIsOffscreen or not e.CurrentIsEnabled or not e.CurrentHasKeyboardFocus):
            raise Failure(DRAFT_ERROR)
        value = self.pattern(e, VALUE_PATTERN, 'Value')
        if (not value or value.CurrentIsReadOnly or value.CurrentValue != expected or
                not self.auto.CompareElements(self.auto.GetFocusedElement(), e) or
                user32.GetForegroundWindow() != app.hwnd):
            raise Failure(DRAFT_ERROR)
        self.input_guard(task)
        return value

    def _same_native_composer(self, draft, hwnd):
        """Re-resolve the native target without relying on focus or draft contents."""
        root = draft.app.hwnd
        if (not hwnd or hwnd == root or draft.composer.CurrentNativeWindowHandle != hwnd or
                pid_of(hwnd) != draft.app.pid or
                user32.GetAncestor(hwnd, 2) != root or pid_of(root) != draft.app.pid):
            return False
        window = self.auto.ElementFromHandle(root)
        if (not window or not draft.window_id or tuple(window.GetRuntimeId() or ()) != draft.window_id or
                not self.auto.CompareElements(window, draft.window)):
            return False
        e = self.auto.ElementFromHandle(hwnd)
        return (bool(e) and e.CurrentNativeWindowHandle == hwnd and bool(draft.key) and
                tuple(e.GetRuntimeId() or ()) == draft.key and self.auto.CompareElements(e, draft.composer))

    def _draft_enter(self, draft, hwnd, task, deadline):
        # A per-window property disappears with the window. UIA IDs alone can be
        # recycled along with an HWND, even in the same process and root.
        marker = 'jjabkydive.Enter.' + secrets.token_hex(16)
        if not user32.SetPropW(hwnd, marker, 1):
            raise Failure(DRAFT_ERROR)
        try:
            self._verify_composer(draft, task, draft.body)
            if user32.GetPropW(hwnd, marker) != 1:
                raise Failure(DRAFT_ERROR)
            self.safety.check(task)
            if not submission_open(deadline):
                raise Failure(SUBMISSION_EXPIRED)
            up_ok = False
            try:
                if not user32.SendMessageTimeoutW(hwnd, 0x100, 13, 0x1C0001, 2, 500, None):
                    raise Failure(DRAFT_ERROR)
                self.safety.check(task)
                if not submission_open(deadline):
                    raise Failure(SUBMISSION_EXPIRED)
            finally:
                # Timeout does not prove the down was unhandled. Try one owned
                # release only on the original control, even after expiry or stop.
                try:
                    if self._same_native_composer(draft, hwnd) and user32.GetPropW(hwnd, marker) == 1:
                        up_ok = user32.SendMessageTimeoutW(hwnd, 0x101, 13, 0xC01C0001, 2, 500, None)
                except Exception:
                    pass  # Cannot verify or release; never fall back or retry.
            if not up_ok:
                raise Failure(DRAFT_ERROR)
        finally:
            user32.RemovePropW(hwnd, marker)

    def _draft_action(self, tool, a, task):
        # Consume before even attempting verification. No visits, retries or global input.
        draft, self._draft = self._draft, None
        self.input_guard(task)
        if self.focus_only:
            self.check_pin()
            if 'x' in a or 'y' in a or a.get('double') or a.get('button', 'left') != 'left':
                raise Failure(DRAFT_ERROR)
        if self.player or (self.focus_only and a.get('then') not in (None, 'nothing', 'quick', 'text')):
            raise Failure(DRAFT_ERROR)
        if '_bindDraft' in a:
            body = a.get('text')
            if (tool != 'type_text' or a['_bindDraft'] is not True or '_draftToken' in a or
                    'element' in a or 'x' in a or 'y' in a or not isinstance(body, str) or not body or
                    not self.target or self.target.terminal or (self.focus_only and ('\n' in body or '\r' in body))):
                raise Failure(DRAFT_ERROR)
            window = self.auto.ElementFromHandle(self.target.hwnd)
            e = self.auto.GetFocusedElement()
            if self.focus_only:
                self.check_pin(e)
            draft = _Draft(secrets.token_urlsafe(32), self.safety.epoch, self.target, window,
                           tuple(window.GetRuntimeId()), e, tuple(e.GetRuntimeId()), body)
            if draft.key != self.described:
                raise Failure(DRAFT_ERROR)
            # Preserve append semantics: never overwrite a pre-existing draft.
            value = self._verify_composer(draft, task, '')
            self.versions.invalidate()
            self.pictures.clear()
            value.SetValue(body)
            self._verify_composer(draft, task, body)
            self._draft = draft
            return {'text': 'Done.', 'draftToken': draft.token}

        token = a['_draftToken']
        deadline = a['_submitBeforeMs']
        if not draft or not isinstance(token, str) or not secrets.compare_digest(token, draft.token):
            raise Failure(DRAFT_ERROR)
        # A same-window UIA button may submit a different composer. Never accept clicks.
        if (not self.focus_only and ((tool == 'press_key' and a.get('key') == 'enter') or
                                    (tool == 'press_keys' and a.get('keys') == ['enter']))):
            # Only an independently addressable native composer can receive a targeted Enter.
            hwnd = draft.composer.CurrentNativeWindowHandle
            if (not self._same_native_composer(draft, hwnd) or
                    any(user32.GetAsyncKeyState(k) & 0x8000 for k in (13, 16, 17, 18, 91, 92))):
                raise Failure(DRAFT_ERROR)
            self._draft_enter(draft, hwnd, task, deadline)
        else:
            raise Failure(DRAFT_ERROR)
        self.versions.invalidate()
        self.pictures.clear()
        return {'text': 'Done.'}

    # --- the only entry ---

    def run(self, tool: str, a: dict, task: int, expected_epoch=_DIRECT, *, resume_hwnd=None, claim_submission=None) -> dict:
        self.safety.local.epoch = self.safety.epoch if expected_epoch is _DIRECT else expected_epoch
        action = False
        submitting = '_draftToken' in a
        pointer = approved_pointer(tool, a) and not submitting and '_bindDraft' not in a
        dispatch = {'submissionDispatch': 'not_dispatched'} if submitting else {}
        key_plan = None
        try:
            with self.safety.lock:
                self.safety.check(task)
                if self.scope_task is not None and task != self.scope_task:
                    raise Failure('The user stopped this task.')
                if submitting and not submission_open(a.get('_submitBeforeMs')):
                    self._draft = None
                    raise Failure(SUBMISSION_EXPIRED)
                if tool in ('press_key', 'press_keys'):
                    try:
                        key_plan = _KeyPlan.parse(tool, a)
                        if submitting and key_plan.total:
                            raise Failure('Bound submissions cannot use holds or waits. Do not retry.')
                    except Failure:
                        if submitting:
                            self._draft = None
                        raise
                elif submitting and KEY_TIMING_FIELDS & a.keys():
                    self._draft = None
                    raise Failure(DRAFT_ERROR)
                if submitting:
                    if claim_submission is not None and not claim_submission():
                        raise Failure(DRAFT_ERROR)
                    dispatch['submissionDispatch'] = 'claimed'
            if not submitting and tool == 'look' and '_checkSnapshot' in a:
                return self.check_snapshot(a, task)
            action = ('_bindDraft' in a or '_draftToken' in a or
                      tool not in ('look', 'describe', 'resolve_app'))
            if action:
                self.retire_snapshot()
                if tool != 'type_text':
                    self._typing = None
                if not pointer:
                    self._pointer = None
            if '_bindDraft' in a or '_draftToken' in a:
                try:
                    result = self._draft_action(tool, a, task)
                    if self.focus_only:
                        self.check_pin()
                        result['targetPath'] = self.target_path
                    self.safety.check(task)
                    return {'ok': True, **result, **dispatch}
                except Failure:
                    self._draft = None
                    raise
                except Exception:
                    self._draft = None
                    raise Failure(DRAFT_ERROR) from None
            if tool not in ('look', 'describe', 'screenshot', 'colors', 'resolve_app'):
                self._draft = None
            if tool == 'look':
                if set(a) - {'keep'} or resume_hwnd is not None and a:
                    raise Failure(STALE)
                if self.safety.needs_look:
                    if a:
                        raise Failure(STEPPED_IN)
                    self.forget_after_intervention(clear=False)
                screen = self.observe(focused=self.focus_only, resume_hwnd=resume_hwnd)
                with self.safety.lock:
                    self.safety.check(task)
                    capture = self._snapshot.wire()
                    self.safety.needs_look = False
                result = {'ok': True, 'screen': screen, 'capture': capture}
                if self.focus_only:
                    result['targetPath'] = self.target_path
                return result
            if self.focus_only:
                try:
                    if key_plan is not None or tool == 'describe' and a.get('tool') in ('press_key', 'press_keys'):
                        raise Failure(SCOPE_ERROR)
                    result = self.scoped(tool, a, task)
                    self.check_pin()
                    return {"ok": True, "targetPath": self.target_path, **result}
                except Exception:
                    self.target_frame = None
                    raise Failure(SCOPE_ERROR) from None
            if tool == 'game_input' or (tool == 'describe' and a.get('tool') == 'game_input'):
                self.game_guard(task)
                if tool == 'describe':
                    return {'ok': True, 'info': {'app': self.game_target.info, 'terminal': self.game_target.terminal}}
            if tool == "screenshot":
                self.forget_after_intervention()
                self.last_crop = self.versions.shot(a["version"]).crop(a["x"], a["y"], a["width"], a["height"]) if a else None
                return {"ok": True, **self.shoot()}
            if tool == "show":
                rect = self.versions.node(a["element"]).rect if "element" in a else None
                if rect is None:
                    x, y = self.point(a)
                    rect = (x - 22, y - 22, x + 22, y + 22)
                if self.away():
                    raise Failure("The window is behind the app the user is in, so a circle would mark the wrong thing.")
                self.mark(rect, a.get("label") or "")
                return {"ok": True, "text": "The circle is on the screen. It goes away when the user clicks or scrolls."}
            if tool == "colors":
                if self.safety.needs_look:
                    raise Failure(STEPPED_IN)
                return {"ok": True, **self.colors(a)}
            if tool == "describe":
                return {"ok": True, "info": self.describe(a)}
            if tool == "resolve_app":
                return {"ok": True, "info": {"app": self.find(a["app"])[0]}}
            if pointer:
                pin, self._pointer = self._pointer, None
                if not pin or pin.task != task or pin.tool != tool or pin.args != self.pointer_args(a):
                    raise Failure(POINTER_CHANGED)
                self.pointer_window(pin)
                self._pointer_dispatch = pin
                self._pointer_return = None
            if key_plan is not None:
                return {"ok": True, **self.act(tool, a, task, key_plan=key_plan)}
            return {"ok": True, **self.act(tool, a, task)}
        except Failure as e:
            return {"ok": False, "text": str(e), **dispatch}
        except self.com as e:
            return {"ok": False, "text": f"Windows could not do this ({e.hresult & 0xFFFFFFFF:#x}). Call look before going on.", **dispatch}
        finally:
            if pointer:
                self._pointer = self._pointer_dispatch = self._pointer_return = None
            if tool == 'type_text':
                self._typing = None
            if action and self._snapshot:
                self.retire_snapshot()  # private action rechecks/after-reads are never published as continuations
            del self.safety.local.epoch

    def scoped(self, tool, a, task):
        """No global pointer, keyboard, window, launch or image paths in this mode."""
        self.check_pin()
        action = a.get('tool') if tool == 'describe' else tool
        if (action not in ('click', 'type_text', 'scroll') or 'x' in a or 'y' in a or
                a.get('then') not in (None, 'nothing', 'quick', 'text') or a.get('double') or a.get('button', 'left') != 'left'):
            raise Failure(SCOPE_ERROR)
        self.input_guard(task)
        if action == 'type_text':
            e = self.auto.GetFocusedElementBuildCache(self.cache)
            self.check_pin(e)
            if not e or e.CachedIsPassword or 'element' in a:
                raise Failure(SCOPE_ERROR)
            node = self.node(e)[0]
        elif action == 'scroll' and 'element' not in a:
            node = None
            e = self.check_pin()
        else:
            node = self.versions.node(a['element'])
            e = node.element
            self.check_pin(e)
        if e.CurrentIsPassword:
            raise Failure(SCOPE_ERROR)
        if tool == 'describe':
            info = {'app': {'name': 'Focus', 'bundle': f'focus:{task}'}, 'terminal': self.target.terminal, 'targetPath': self.target_path}
            if node:
                info['element'] = {'role': node.role, 'label': node.label}
            if action == 'type_text':
                self.described = node.key
                info.update(away=False, on_clicked=node == self.clicked, focus='focused control')
            return {'info': info}

        def guard():
            self.check_pin(e)
            if e.CurrentIsPassword or (node and tuple(e.GetRuntimeId()) != node.key):
                raise Failure(SCOPE_ERROR)
            self.input_guard(task)

        if action == 'click':
            self.focused_look()
            if not self.versions.in_place(a['element']):
                raise Failure(STALE)
            guard()
            if node.role in EDITABLE:
                e.SetFocus()
            elif not self.press_element(node, False, guard):
                raise Failure(SCOPE_ERROR)
            self.clicked = node
        elif action == 'type_text':
            p = self.pattern(e, VALUE_PATTERN, 'Value')
            if (not node.key or node.key != self.described or node.role not in EDITABLE or self.target.terminal or
                    not p or p.CurrentIsReadOnly or '\n' in a['text'] or '\r' in a['text']):
                raise Failure(SCOPE_ERROR)
            wanted = (p.CurrentValue or '') + a['text']
            if not self.auto.CompareElements(self.auto.GetFocusedElement(), e):
                raise Failure(SCOPE_ERROR)
            guard()
            p.SetValue(wanted)
        else:
            direction, amount = scroll_args(a)
            p = self.pattern(e, SCROLL_PATTERN, 'Scroll')
            if not p:
                raise Failure(SCOPE_ERROR)
            step = 1 if direction in ('left', 'up') else 4
            for _ in range(amount):
                guard()
                p.Scroll(*((step, 2) if direction in ('left', 'right') else (2, step)))
        self.versions.invalidate()
        return {'text': 'Done.'} if a.get('then') == 'nothing' else {'screen': self.focused_look(), 'text': 'Done.'}

    def forget_after_intervention(self, *, clear=True):
        with self.safety.lock:
            self.safety.check(self.safety.task)
            if self.safety.needs_look:
                self.versions.forget()
                self.pictures.clear()
                self.clicked = self.described = self.view = None
                self._typing = None
                self._pointer = None
            if clear:
                self.safety.needs_look = False

    def describe(self, a: dict) -> dict:
        if a["tool"] == "open_app":
            return {"app": self.find(a["app"])[0]}
        if a['tool'] == 'type_text':
            return self.describe_typing()
        pointer = approved_pointer(a['tool'], a)
        if pointer:
            prior, self._pointer = self._pointer, None
            self.input_guard(self.safety.task)
        key_plan = _KeyPlan.parse(a['tool'], a) if a['tool'] in ('press_key', 'press_keys') else None
        if key_plan is not None and not key_plan.combos:
            # No keyboard focus is involved, including in the approval description.
            return {'app': self.target.info if self.target else {'name': 'Wait', 'bundle': 'wait'}, 'terminal': False}
        timed = key_plan is not None and key_plan.total > 0
        if timed:
            app = self.target
            if not app or user32.GetForegroundWindow() != app.hwnd or pid_of(app.hwnd) != app.pid:
                raise Failure(NEEDS_FRONT)
        else:
            app = self.require_target()
        info = {"app": app.info, "terminal": app.terminal}
        if a["tool"] == "click" and "element" in a:
            node = self.versions.node(a["element"])
            info["element"] = {"role": node.role, "label": node.label}
        elif a["tool"] in {"press_key", "press_keys"}:
            away = False if timed else self.away()
            # Behind the user's app nothing has the focus; what was clicked there is where the text goes.
            focus = (self.clicked if self.clicked and self.clicked.role in EDITABLE else None) if away else self.focused()
            self.described = focus.key if focus else None
            info |= {"away": away, "focus": str(self.described), "on_clicked": bool(focus) if away else self.is_on_clicked(focus)}
            if focus:
                info["element"] = {"role": focus.role, "label": focus.label}
        if pointer:
            task, epoch = self.safety.task, self.safety.epoch
            window = self.element_identity(self.window_element(app, app.hwnd))
            same = (prior and prior.task == task and prior.epoch == epoch and prior.app == app and
                    self.same_element(window[0], prior.window))
            token = prior.token if same else secrets.token_hex(16)
            pin = _Pointer(task, epoch, app, window, a['tool'], self.pointer_args(a), token)
            self.pointer_window(pin)
            self._pointer = pin
            info['pointerWindow'] = token  # compared by the existing approval recheck; not a title or bundle ID
        return info

    def act(self, tool: str, a: dict, task: int, *, key_plan=None) -> dict:
        if key_plan is None and tool in ('press_key', 'press_keys'):
            key_plan = _KeyPlan.parse(tool, a)
        if key_plan is not None:
            key_plan.require_safe_holds()
        self.input_guard(task)
        if key_plan is not None and not key_plan.combos:
            # Do not enter the generic action path: it can stop a player, visit a
            # window, or acquire focus for an after-read, none of which is a wait.
            within_time = self.key_deadline(key_plan)

            def guard():
                self.input_guard(task)
                within_time()

            self.key_wait(key_plan.leading, guard)
            return {'text': 'Done.'}
        timed = key_plan is not None and key_plan.total > 0
        timed_guard = None
        pointer = getattr(self, '_pointer_dispatch', None)
        typed_events = 0
        if self.player and tool != "play" and not timed:
            self.player.stop()  # two would fight over the keys
            self.player = None
        if tool == 'game_input':
            self.game_input(a, task)
            self.versions.invalidate()
            self.pictures.clear()
            return {'text': 'Done.'}
        if tool == "open_app":
            note = self.open(a["app"], bool(a.get("front")), task)
            self.forget_after_intervention()
            if a.get("stay"):
                self.visit = None
        elif timed:
            note, away = 'Done.', False  # a timed plan never visits or restores a window
            try:
                timed_guard = self.timed_keys(key_plan, task)
            except (self.com, ValueError):
                raise Failure('Cannot verify the timed key target. Call look before going on.') from None
            finally:
                # A failed plan may already have sent a prefix.
                self.versions.invalidate()
                self.pictures.clear()
        else:
            if self.safety.needs_look:
                raise Failure(STEPPED_IN)
            away_now = (lambda: self.typing_away(self._typing, task)) if tool == 'type_text' else self.away
            away = away_now()
            while not away and not self.safety.quiet:
                self.safety.check(task)
                time.sleep(0.1)
                away = away_now()
            if self.safety.needs_look:
                raise Failure(STEPPED_IN)
            if tool == "play":
                return self.play(a, away, task)
            note, front, visit = "Done.", user32.GetForegroundWindow(), self.visit
            if tool == "click":
                self.click(a, away, task)
            elif tool == "scroll":
                self.scroll(a, task)
            elif tool == "type_text":
                typed_events = self.type_text(a, away, task)
            elif tool in {"press_key", "press_keys"}:
                if away:
                    self.come_forward(a, task, refocus=True)
                self.press(key_plan.combos, task)
            else:
                raise Failure(f"Unknown tool {tool}.")
            if pointer:
                self._pointer_dispatch = None  # optional after-read may observe the results, including a new popup
        try:
            if not timed:
                self.versions.invalidate()
                self.pictures.clear()
            then = a.get("then", "text")
            time.sleep({"text": 0.35, "screenshot": 0.12}.get(then, 0.03))
            self.safety.check(task)
            if timed_guard:
                timed_guard()  # don't follow a new target for the optional after-read
            if pointer:
                restore = self._pointer_return
                # A new task visit is restored by return_to_user; only an explicit
                # successful temporary visit by this dispatch can restore here.
                if (restore is not None and away and self.visit is visit and not self.safety.needs_look and
                        user32.GetForegroundWindow() == pointer.app.hwnd):
                    def restore_guard():
                        self.pointer_window(pointer)
                        if user32.GetForegroundWindow() not in (pointer.app.hwnd, restore):
                            raise Failure(POINTER_CHANGED)

                    bring_to_front(restore, restore_guard)
            elif (tool != "open_app" and away and self.visit is visit and not self.safety.needs_look and
                  self.target.owns(user32.GetForegroundWindow())):
                bring_to_front(front, lambda: self.input_guard(task))
            if self.safety.needs_look:
                return {"text": note + " The user stepped in; call look before the next action."}
            if then == "nothing":
                return {"text": note}
            if then == "screenshot":
                shot = self.shoot()
                return {"text": note + "\n" + shot["text"], "image": shot["image"]}
            return {"text": note, "screen": self.settled() if then == "quick" else self.look()}
        except Exception as error:
            if typed_events:
                raise partial_typing(typed_events, error) from None
            raise

    # --- playing ---

    def game_guard(self, task):
        self.input_guard(task)
        app = self.game_target
        if (self.scope_task != task or self.focus_only or not app or app != self.target or
                user32.GetForegroundWindow() != app.hwnd or pid_of(app.hwnd) != app.pid):
            raise Failure('Game input requires the original game window in front.')

    def game_input(self, a, task):
        dx, dy, ms = a.get('dx', 0), a.get('dy', 0), a.get('duration_ms', 100)
        keys, button = a.get('keys', []), a.get('button')
        if (set(a) - {'dx', 'dy', 'duration_ms', 'button', 'keys'} or
                any(type(n) is not int or abs(n) > 1000 for n in (dx, dy)) or
                type(ms) is not int or not 1 <= ms <= 2000 or
                ('button' in a and button not in ('left', 'right')) or
                not isinstance(keys, list) or len(keys) > 6 or
                any(k not in ('w', 'a', 's', 'd', 'shift', 'space') for k in keys) or
                len(keys) != len(set(keys)) or not (dx or dy or keys or button)):
            raise Failure('Invalid game input.')
        self.game_guard(task)
        focus = self.focused()
        if not focus or focus.element.CachedIsPassword or focus.role in EDITABLE or self.game_target.terminal:
            raise Failure('Cannot safely send game input here.')
        epoch = self.safety.epoch

        def guard():
            self.game_guard(task)
            if self.safety.epoch != epoch:
                raise Failure(STEPPED_IN)

            if button:
                point = wintypes.POINT()
                if not user32.GetCursorPos(ctypes.byref(point)) or user32.GetAncestor(user32.WindowFromPoint(point), 2) != self.game_target.hwnd:
                    raise Failure('The pointer is outside the game.')
        owned = OwnedInput()
        try:
            owned.start(sorted(keys, key=lambda k: k != 'shift'), guard, button, dx, dy)
            end = time.monotonic() + ms / 1000
            while True:
                guard()
                left = end - time.monotonic()
                if left <= 0 or not (keys or button):
                    break
                time.sleep(min(0.005, left))
        finally:
            owned.release()

    def colors(self, a: dict) -> dict:
        """The colours at points of a screenshot, as they are now. Without `version`: of the same view as before."""
        if "version" in a:
            self.view = self.versions.shot(a["version"])
        if not self.view:
            raise Failure(STALE)
        shot, image = self.capture(self.view)
        if any(not (0 <= x < image.width and 0 <= y < image.height) for x, y in a["points"]):
            raise Failure("A point is outside the screenshot.")
        out = {"colors": [image.getpixel((int(x), int(y))) for x, y in a["points"]]}
        if a.get("picture"):
            data = io.BytesIO()
            image.save(data, "JPEG", quality=70)
            out |= {"image": base64.b64encode(data.getvalue()).decode(), "text": ""}
        return out

    def play(self, a: dict, away: bool, task: int) -> dict:
        """Starts new rules, or goes on with the ones it has, and tells after a while how it went."""
        import reflex
        if "rules" in a:
            if away or not self.target or user32.GetForegroundWindow() != self.target.hwnd:
                raise Failure('Play requires the exact target window in front.')
            shot, seen = self.versions.shot(a["version"]), self.pictures.get(int(a["version"]))
            if seen is None:
                raise Failure(STALE)
            self.require_front(task)
            width, height = round(shot.width), round(shot.height)
            hwnd = self.require_target().hwnd
            place = left, top, right, bottom = frame(hwnd)
            if not (left <= shot.left and top <= shot.top and shot.left + shot.width <= right + 1 and shot.top + shot.height <= bottom + 1):
                raise Failure("The window has moved. Take a new screenshot.")

            epoch = self.safety.epoch
            owned = OwnedInput()

            def guard():
                self.input_guard(task)
                if (player.cancel.is_set() or time.monotonic() - player.watched > 60 or
                        self.safety.epoch != epoch or user32.GetForegroundWindow() != hwnd or
                        self.target.hwnd != hwnd or frame(hwnd) != place):
                    raise Failure("The window has moved. Take a new screenshot.")

            def grab():
                image = self.print_window(None, width, height, (round(shot.left), round(shot.top)))
                return image if image.size == shot.pixels else image.resize(shot.pixels)

            joined = []

            def do(what, key):
                if what == "click":
                    guard()
                    self.mouse(shot.point(*key), False, task, guard=guard, owned=owned)
                elif what == "down":
                    if not joined:  # UI Automation, on the player's own thread
                        import comtypes
                        comtypes.CoInitializeEx(0)
                        joined.append(True)
                    focus = self.focused() or self.focused()  # once more, as a single miss must not end a round
                    if not focus:
                        raise Failure("Windows does not say where the keyboard is, so it could be a password field. Click the game first.")
                    if focus.element.CachedIsPassword:
                        raise Failure("This is a password field. The user has to type it.")
                    guard()  # last, as asking for the focus takes a moment
                    owned.start([key], guard)
                else:
                    owned.release(key)

            if self.player:
                self.player.stop()
            try:
                player = self.player = reflex.Player(a, seen, grab, do, guard, owned.release)
            except ValueError as e:
                self.player = None
                raise Failure(str(e)) from None
            self.player.start()
        elif not self.player:
            raise Failure("Nothing is being played. Send rules.")
        try:
            text, picture = self.player.watch(a["seconds"], lambda: self.input_guard(task))
        except Exception:
            self.player.stop()
            self.player = None
            raise
        if self.player.ended:
            self.player.stop()
            self.player = None
        if picture is None:
            return {"text": text}
        out = io.BytesIO()
        picture.save(out, "JPEG", quality=75)
        return {"text": text, "image": base64.b64encode(out.getvalue()).decode()}

    # --- clicking ---

    @staticmethod
    def pointer_args(a):
        # Agent adds visit at dispatch and may choose a different after-read.
        return {k: a[k] for k in ('element', 'x', 'y', 'version', 'button', 'double', 'direction', 'amount') if k in a}

    @staticmethod
    def pointer_front(app):
        front = user32.GetAncestor(user32.GetForegroundWindow(), 2)
        if not front or (front != app.hwnd and (pid_of(front) in (0, app.pid) or
                                               user32.GetAncestor(front, 3) == app.hwnd)):
            raise Failure(POINTER_CHANGED)
        return front

    def pointer_window(self, pin, *, foreground=False, area=None):
        self.input_guard(pin.task)
        if self.safety.epoch != pin.epoch:
            raise Failure(STEPPED_IN)
        app = pin.app
        if self.target != app or self.safety.target != app.hwnd:
            raise Failure(POINTER_CHANGED)
        try:
            live = self.window_element(app, app.hwnd)
            if not self.same_element(live, pin.window):
                raise Failure(POINTER_CHANGED)
            if area is not None and not self.within(area, live):
                raise Failure(POINTER_CHANGED)
        except (self.com, ValueError):
            raise Failure(POINTER_CHANGED) from None
        if self.pointer_front(app) != app.hwnd and foreground:
            raise Failure(POINTER_CHANGED)
        self.input_guard(pin.task)
        if self.safety.epoch != pin.epoch:
            raise Failure(STEPPED_IN)
        return live

    def pointer_place(self, a: dict, away: bool, task: int) -> tuple[int, int]:
        if "element" in a or any(type(a.get(k)) not in (int, float) for k in ("x", "y")):
            raise Failure("Use both screenshot coordinates x and y, without an element.")
        version = a.get("version")
        if type(version) not in (int, float) or version not in self.versions.shots:
            raise Failure(STALE)
        if away:
            self.versions.shot(version).point(a["x"], a["y"])
            self.come_forward(a, task)
            raise Failure("The app is in front now for a short visit. Take a new screenshot and try again.")
        return self.point(a)

    def click(self, a: dict, away: bool, task: int):
        button, double = a.get("button", "left"), bool(a.get("double"))
        if button not in ("left", "right") or (button == "right" and double):
            raise Failure("Use left or right. Only left clicks can be double.")
        self.clicked = None
        if "element" not in a or "x" in a or "y" in a:
            return self.mouse(self.pointer_place(a, away, task), double, task, button=button)
        node = self.versions.node(a["element"])
        if button == "left" and node.role in EDITABLE:
            if away:  # the text can often be set without the focus, so nothing has to happen yet
                self.clicked = node
                return
        else:
            self.look()
            if not self.versions.in_place(a["element"]):
                raise Failure(STALE)
            self.safety.check(task)
            if self.safety.needs_look:
                raise Failure(STEPPED_IN)
            if button == "left" and not double and self.press_element(node, away, lambda: self.input_guard(task)):
                self.clicked = node
                return
        if away:
            self.come_forward(a, task)
        r = node.element.CurrentBoundingRectangle
        if r.right <= r.left or r.bottom <= r.top:
            raise Failure(STALE)
        self.mouse(((r.left + r.right) // 2, (r.top + r.bottom) // 2), double, task, button=button)
        if button == "left":
            self.clicked = node

    def press_element(self, node: Node, away: bool, guard) -> bool:
        """Without the pointer, so it also works behind other windows. False if the element has no such action."""
        e = node.element
        # Windows would bring the app to the front for a button of the old kind.
        if away and "BUTTON" in (e.GetCachedPropertyValue(CLASS) or "").upper() and (handle := e.CurrentNativeWindowHandle):
            guard()
            return bool(user32.PostMessageW(handle, 0xF5, 0, 0))  # BM_CLICK
        if node.role in {"AXCheckBox"} and (p := self.pattern(e, TOGGLE, "Toggle")):
            guard()
            p.Toggle()
        elif node.role in {"AXRadioButton", "AXTab"} and (p := self.pattern(e, SELECT, "SelectionItem")):
            guard()
            p.Select()
        elif node.role in {"AXButton", "AXLink", "AXMenuItem", "AXMenuButton"} and (p := self.pattern(e, INVOKE, "Invoke")):
            guard()
            p.Invoke()
        elif node.role in {"AXButton", "AXMenuItem", "AXMenuButton", "AXComboBox"} and (p := self.pattern(e, EXPAND, "ExpandCollapse")):
            collapse = p.CurrentExpandCollapseState == 1
            guard()
            p.Collapse() if collapse else p.Expand()
        elif node.role == "AXButton" and (p := self.pattern(e, TOGGLE, "Toggle")):
            guard()
            p.Toggle()
        else:
            return False
        return True

    def mouse(self, place: tuple[int, int], double: bool, task: int, wheel: tuple[int, int] | None = None, *, button="left", guard=lambda: None, owned=None):
        spot = wintypes.POINT(*place)
        pin = getattr(self, '_pointer_dispatch', None)

        def on_target():
            if not pin:
                return self.require_target().owns(user32.GetAncestor(user32.WindowFromPoint(spot), 2))
            return user32.GetAncestor(user32.WindowFromPoint(spot), 2) == pin.app.hwnd

        if pin:
            self.pointer_window(pin, foreground=True)
        top = user32.GetAncestor(user32.WindowFromPoint(spot), 2)
        ours = bool(top) and self.covers(top)
        if ours:
            user32.ShowWindow(top, 0)
            time.sleep(0.05)
        try:
            if not on_target():
                raise Failure("Another window covers that spot, or it is outside the app.")
            self.require_front(task)
            guard()
            before = wintypes.POINT()
            if not user32.GetCursorPos(ctypes.byref(before)) or not user32.SetCursorPos(*place):
                raise Failure("Windows could not position the pointer.")
            current = wintypes.POINT()
            try:
                time.sleep(0.02)
                self.require_front(task)
                if not user32.GetCursorPos(ctypes.byref(current)) or (current.x, current.y) != place:
                    raise Failure("The pointer moved. Call look and try again.")
                if not on_target():
                    raise Failure("Another window covers that spot, or it is outside the app.")
                self.input_guard(task)
                guard()
                if pin:
                    if self.pointer_front(pin.app) != pin.app.hwnd:
                        raise Failure(POINTER_CHANGED)
                    self.safety.check(task)
                if wheel:
                    send([mouse_event(*wheel)])
                elif owned is not None:
                    owned.start([], guard, 'left')
                    owned.release(1)
                else:
                    down, up = (8, 16) if button == "right" else (2, 4)
                    send([mouse_event(down), mouse_event(up)] * (2 if double else 1))
                time.sleep(0.03)
            finally:
                if user32.GetCursorPos(ctypes.byref(current)) and (current.x, current.y) == place:
                    user32.SetCursorPos(before.x, before.y)
        finally:
            if ours:
                user32.ShowWindow(top, 4)

    def scroll(self, a: dict, task: int):
        """Wheel in front; only UI Automation may scroll behind another app."""
        direction, amount = scroll_args(a)
        across = direction in {"left", "right"}
        away = self.away()
        if "x" in a or "y" in a:
            place = self.pointer_place(a, away, task)
        else:
            rect = self.versions.node(a["element"]).rect if "element" in a else None
            if away:
                if self.background_scroll(rect, across, direction, amount, task):
                    return
                self.come_forward(a, task)
            left, top, right, bottom = rect or frame(self.require_target().hwnd)
            if right <= left or bottom <= top:
                raise Failure(STALE)
            place = ((left + right) // 2, (top + bottom) // 2)
        # One Windows wheel notch is 120 units, normally three lines.
        turn = amount * (40 if direction in {"up", "right"} else -40)
        self.mouse(place, False, task, (0x1000 if across else 0x800, turn))

    def background_scroll(self, spot, across: bool, direction: str, amount: int, task: int) -> bool:
        pin = getattr(self, '_pointer_dispatch', None)
        root = self.pointer_window(pin) if pin else self.auto.ElementFromHandle(self.require_target().hwnd)
        found = root.FindAllBuildCache(
            7, self.auto.CreateAndCondition(self.visible, self.auto.CreatePropertyCondition(SCROLL_X if across else SCROLL_Y, True)), self.cache)
        areas = [found.GetElement(i) for i in range(found.Length)]
        size = lambda e: (lambda r: (r.right - r.left) * (r.bottom - r.top))(e.CachedBoundingRectangle)
        if spot is not None:
            r = lambda e: (lambda b: (b.left, b.top, b.right, b.bottom))(e.CachedBoundingRectangle)
            areas = sorted((e for e in areas if inside(spot, r(e))), key=size)
        else:
            areas.sort(key=size, reverse=True)
        for area in areas[:3]:
            if p := self.pattern(area, SCROLL_PATTERN, "Scroll"):
                step = 1 if direction in {"up", "left"} else 4  # small decrement/increment
                for _ in range(amount):
                    if pin:
                        self.pointer_window(pin, area=area)  # live, bounded ancestry before every tick
                    else:
                        self.input_guard(task)
                    p.Scroll(step if across else 2, 2 if across else step)
                return True
        return False

    # --- typing ---

    def typing_front(self, app):
        front = user32.GetForegroundWindow()
        if not front or (front != app.hwnd and (pid_of(front) in (0, app.pid) or
                                               user32.GetAncestor(front, 3) == app.hwnd)):
            raise Failure(TYPING_CHANGED)
        return front

    def typing_away(self, pin, task):
        self.input_guard(task)
        if not pin or pin.task != task or self.target is not pin.app or self.safety.target != pin.app.hwnd:
            raise Failure(TYPING_CHANGED)
        if self.safety.epoch != pin.epoch:
            raise Failure(STEPPED_IN)
        away = self.typing_front(pin.app) != pin.app.hwnd
        if away and not pin.away:
            raise Failure(TYPING_CHANGED)  # never replace foreground insertion with SetValue or a visit
        self.safety.check(task)
        if self.safety.epoch != pin.epoch:
            raise Failure(STEPPED_IN)
        return away

    def describe_typing(self):
        prior, self._typing = self._typing, None
        self.described = None
        app, task, epoch = self.target, self.safety.task, self.safety.epoch
        self.input_guard(task)
        if not app or self.safety.target != app.hwnd:
            raise Failure(TYPING_CHANGED)
        away = self.typing_front(app) != app.hwnd
        focus = self.clicked if away else self.focused()
        if not focus:
            raise Failure(TYPING_CHANGED)
        window = self.element_identity(self.window_element(app, app.hwnd))
        identity = self.element_identity(focus.element)
        if (identity[1] != focus.key or not self.within(focus.element, window[0]) or
                self.auto.CompareElements(focus.element, window[0]) or
                (not away and not self.same_element(self.auto.GetFocusedElement(), identity))):
            raise Failure(TYPING_CHANGED)
        terminal = app.terminal
        same = (prior and (prior.task, prior.epoch, prior.away) == (task, epoch, away) and prior.app is app and
                self.same_element(window[0], prior.window) and self.same_element(focus.element, prior.field))
        token = prior.token if same else secrets.token_hex(16)
        pin = _Typing(task, epoch, app, window, identity, focus.role, away, token)
        if self.typing_away(pin, task) != away:
            raise Failure(TYPING_CHANGED)
        self.described = focus.key  # also used by the separate bound draft path
        self._typing = pin
        return {'app': app.info, 'terminal': terminal, 'away': away, 'focus': token,
                'on_clicked': focus.role in EDITABLE if away else self.is_on_clicked(focus),
                'element': {'role': focus.role, 'label': focus.label}}

    def typing_field(self, pin, task, *, foreground=None, focused=False):
        away = self.typing_away(pin, task)
        if foreground is not None and (not away) != foreground:
            raise Failure(TYPING_CHANGED)
        window = self.window_element(pin.app, pin.app.hwnd)
        e = self.auto.GetFocusedElement() if focused else pin.field[0]
        if not self.same_element(window, pin.window) or not self.same_element(e, pin.field):
            raise Failure(TYPING_CHANGED)
        if e.CurrentIsPassword:
            raise Failure('This is a password field. The user has to type it.')
        kind = e.CurrentControlType
        editable = (kind in (50003, 50004, 50030) and e.GetCurrentPropertyValue(HAS_VALUE) or
                    (e.CurrentClassName or '').startswith('RichEdit')) and not e.GetCurrentPropertyValue(READ_ONLY)
        if (pin.role not in EDITABLE or not e.CurrentIsEnabled or e.CurrentIsOffscreen or
                not editable or not self.in_read_scope(e, window) or
                (focused and (not e.CurrentHasKeyboardFocus or
                              not self.same_element(self.auto.GetFocusedElement(), pin.field)))):
            raise Failure(TYPING_CHANGED)
        if self.typing_away(pin, task) != away:
            raise Failure(TYPING_CHANGED)
        return e

    def visit_typing_field(self, a, pin, task):
        if not a.get('visit'):
            raise Failure(NEEDS_FRONT)

        def guard():
            self.typing_field(pin, task)

        self.typing_field(pin, task, foreground=False)
        visit = self.prepare_visit(pin.app.hwnd, task)
        self.typing_field(pin, task, foreground=False)
        if not bring_to_front(pin.app.hwnd, guard):
            raise Failure('Windows did not let the app come to the front. Ask the user to click its window.')
        time.sleep(0.15)
        field = self.typing_field(pin, task, foreground=True)
        self.confirm_visit(pin.app, task, visit)
        field.SetFocus()
        time.sleep(0.05)

    def type_text(self, a: dict, away: bool, task: int) -> int:
        text = a["text"].replace("\r\n", "\n").replace("\r", "\n")
        pin, self._typing = self._typing, None  # consume; never learn a different field during execution
        if self.typing_away(pin, task) != away or away != pin.away:
            raise Failure(TYPING_CHANGED)
        if "\n" in text and pin.app.terminal:
            raise Failure("Line breaks would run commands in a terminal or code editor. Type one line at a time without them.")
        accepted = 0
        try:
            if away:
                if self.set_value(text, task, pin):
                    return 0  # no SendInput events
                self.visit_typing_field(a, pin, task)
            self.typing_field(pin, task, foreground=True, focused=True)
            # As characters, not keys: the input language does not matter and the clipboard stays the user's.
            for start in range(0, len(text), 40):
                batch = text[start:start + 40]
                events = []
                for character in batch:
                    if character == "\n":  # Enter alone would send a message in many apps
                        events += [key_event(VK["shift"], False), key_event(VK["enter"], False), key_event(VK["enter"], True), key_event(VK["shift"], True)]
                    else:
                        raw = character.encode("utf-16-le")
                        units = [int.from_bytes(raw[i:i + 2], "little") for i in range(0, len(raw), 2)]
                        events += [char_event(u, False) for u in units] + [char_event(u, True) for u in units]
                block = (Input * len(events))(*events)
                self.typing_field(pin, task, foreground=True, focused=True)
                if '\n' in batch:
                    # Sample after UIA: an already-held VK cannot safely be paired with our up.
                    enter = user32.GetAsyncKeyState(VK['enter'])
                    shift = user32.GetAsyncKeyState(VK['shift'])
                    if (enter | shift) & 0x8000:
                        raise Failure('The user is holding Shift or Enter.')
                count = user32.SendInput(len(events), block, ctypes.sizeof(Input))
                accepted += count
                if count != len(events):
                    try:
                        release_typing_prefix(events, count)
                    except Failure:
                        raise Failure('Windows blocked an input release; a synthetic key may still be down.') from None
                    raise Failure('Windows stopped accepting typing input.' if accepted else
                                  'Windows did not accept any typing input.')
                time.sleep(0.01)
        except Exception as error:
            if isinstance(error, (self.com, ValueError)):
                error = Failure(TYPING_CHANGED)
            if accepted:
                self.versions.invalidate()
                self.pictures.clear()
                raise partial_typing(accepted, error) from None
            raise error from None
        return accepted

    def set_value(self, text: str, task: int, pin: _Typing) -> bool:
        """Append to a verified background field; only known unsupported cases can visit instead."""
        e = self.typing_field(pin, task, foreground=False)
        if pin.role != 'AXTextField' or '\n' in text:
            return False

        def live_pattern(element):
            # Unlike pattern(), don't turn provider errors into permission to fall back.
            raw = element.GetCurrentPattern(VALUE_PATTERN)
            return raw.QueryInterface(self.uia.IUIAutomationValuePattern) if raw else None

        p = live_pattern(e)
        if not p:
            return False
        if p.CurrentIsReadOnly:
            raise Failure(TYPING_CHANGED)
        original = p.CurrentValue
        if not isinstance(original, str):
            raise Failure(TYPING_CHANGED)
        wanted = original + text
        p = live_pattern(self.typing_field(pin, task, foreground=False))
        if not p or p.CurrentIsReadOnly or p.CurrentValue != original:
            raise Failure('The field value changed before typing. Nothing was written. Call look and check the field.')
        if not self.typing_away(pin, task):
            raise Failure(TYPING_CHANGED)
        # UIA has no conditional SetValue. A provider edit after the final read
        # can still race the write; do not retry, merge, or fall back on conflict.
        p.SetValue(wanted)
        for _ in range(5):
            if p.CurrentValue == wanted:
                return True
            time.sleep(0.04)
        raise Failure("The text may not have arrived. Call look and check the field.")

    @staticmethod
    def key_deadline(plan):
        # The wire cap is for explicit timing. Allow for normal 20/30 ms strokes
        # (two for legacy Edit select-all), initial quiet time and scheduler jitter.
        deadline = time.monotonic() + (plan.total + 100 * len(plan.combos)) / 1000 + 1.5

        def check():
            if time.monotonic() > deadline:
                raise Failure('The timed key plan ran too long. Call look before going on.')

        return check

    @staticmethod
    def key_wait(ms, guard):
        end = time.monotonic() + ms / 1000
        while True:
            guard()
            left = end - time.monotonic()
            if left <= 0:
                if left < -0.5:
                    raise Failure('The timed key plan ran too long. Call look before going on.')
                return
            time.sleep(min(0.03, left))

    def timed_keys(self, plan, task):
        """Pin the exact foreground window and focus. Never call a retargeting helper."""
        plan.require_safe_holds()
        within_time = self.key_deadline(plan)
        epoch, app = self.safety.epoch, self.target

        def check_front():
            self.input_guard(task)
            if (pid_of(app.hwnd) != app.pid or user32.GetForegroundWindow() != app.hwnd or
                    self.target is not app or self.safety.target != app.hwnd):
                raise Failure('The timed key target changed. Call look before going on.')
            self.safety.check(task)
            if self.safety.epoch != epoch:
                raise Failure(STEPPED_IN)
            within_time()

        if not app or user32.GetForegroundWindow() != app.hwnd:
            raise Failure(NEEDS_FRONT)
        check_front()
        window = self.element_identity(self.window_element(app, app.hwnd))
        focus = self.element_identity(self.auto.GetFocusedElement())
        if focus[1] != self.described:
            raise Failure('The keyboard focus moved just now. Nothing was typed. Call look and try again.')

        def guard(key=None):
            check_front()
            live_window = self.window_element(app, app.hwnd)
            live_focus = self.auto.GetFocusedElement()
            if (not self.same_element(live_window, window) or not self.same_element(live_focus, focus) or
                    not self.within(live_focus, live_window)):
                raise Failure('The timed key target changed. Call look before going on.')
            if key is not None:
                if key not in {'tab', 'enter', 'escape'} and live_focus.CurrentIsPassword:
                    raise Failure('This is a password field. The user has to type it.')
                if not self.same_element(self.auto.GetFocusedElement(), focus):
                    raise Failure('The timed key target changed. Call look before going on.')
            check_front()  # UIA may have taken time; recheck at the effect boundary.
            return live_focus

        guard()
        if self.player:
            self.player.stop()
            self.player = None
        while not self.safety.quiet:
            self.key_wait(30, guard)
        if plan.leading:
            self.key_wait(plan.leading, guard)

        for combo, wait in zip(plan.combos, plan.waits):
            *mods, key = combo.split('+')
            if combo == 'ctrl+a' and 'EDIT' in (guard().CurrentClassName or '').upper():
                self.stroke(task, ['ctrl'], 'home', guard=guard)
                self.stroke(task, ['ctrl', 'shift'], 'end', guard=guard)
            else:
                self.stroke(task, mods, key, guard=guard)
            if wait:
                self.key_wait(wait, guard)
        return guard

    def press(self, combos, task: int):
        for index, combo in enumerate(combos):
            *mods, key = combo.split("+")
            try:
                self.require_focus(task, same=index == 0, secret_allowed=key in {"tab", "enter", "escape"})
            except Failure as e:
                raise Failure(f"Stopped after {index} keys. {e}") from None
            focus = self.focused() if combo == "ctrl+a" else None
            if focus and "EDIT" in (focus.element.GetCachedPropertyValue(CLASS) or "").upper():
                self.stroke(task, ["ctrl"], "home")  # old Windows fields do not know ctrl+a, and new text would be added to the old
                self.stroke(task, ["ctrl", "shift"], "end")
            else:
                self.stroke(task, mods, key)

    def pause(self, ms: int, task: int):
        """Ends early when the user stops the task, steps in or goes to another app."""
        end = time.monotonic() + ms / 1000
        while (left := end - time.monotonic()) > 0:
            self.require_front(task)
            time.sleep(min(0.03, left))

    def stroke(self, task: int, mods: list[str], key: str, *, guard=None):
        owned = OwnedInput()
        try:
            if guard is None:
                owned.start([*mods, key], lambda: self.require_front(task))
                self.pause(20, task)
            else:
                owned.tap([*mods, key], lambda: guard(key))
        finally:
            owned.release()
        if guard is None:
            time.sleep(0.03)
        else:
            # Preserve the legacy 20 ms down plus 30 ms inter-key pacing without
            # holding anything while a guard or the scheduler can block.
            self.key_wait(50, guard)

    # --- coming to the front ---

    def come_forward(self, a: dict, task: int, refocus: bool = False):
        """For what the background cannot do. With approvals on, this is asked first instead."""
        if not a.get("visit"):
            raise Failure(NEEDS_FRONT)
        app, clicked = self.require_target(), self.clicked
        pin = getattr(self, '_pointer_dispatch', None)
        visit = self.prepare_visit(app.hwnd, task)
        guard = (lambda: self.pointer_window(pin)) if pin else (lambda: self.input_guard(task))
        if not bring_to_front(app.hwnd, guard):
            raise Failure("Windows did not let the app come to the front. Ask the user to click its window.")
        time.sleep(0.15)
        if pin:
            self.pointer_window(pin, foreground=True)
        self.confirm_visit(app, task, visit)
        if pin and visit[0] and visit[0] != app.hwnd:
            self._pointer_return = visit[0]
        if refocus:
            if clicked:
                self.require_front(task)
                clicked.element.SetFocus()
                time.sleep(0.05)
            focus = self.focused()
            if clicked and not self.is_on_clicked(focus):
                raise Failure("The cursor is not in the field after coming to the front. Call look and click it again.")
            self.described = focus.key if focus else None

    def prepare_visit(self, hwnd: int, task: int):
        """Arm intervention tracking now, but do not publish an unverified restore."""
        epoch = self.safety.epoch
        for _ in range(300):
            self.input_guard(task)
            if self.safety.epoch != epoch:
                raise Failure(STEPPED_IN)
            if self.safety.quiet and not self.has_draft():
                previous = user32.GetForegroundWindow()
                self.safety.target = hwnd  # from now on, what the user does there counts as stepping in
                return previous, epoch
            time.sleep(0.1)
        raise Failure("The user is typing all the time. Tell them what is left.")

    def confirm_visit(self, app: App, task: int, staged):
        previous, epoch = staged
        self.input_guard(task)
        if (not user32.IsWindow(app.hwnd) or pid_of(app.hwnd) != app.pid or
                user32.GetForegroundWindow() != app.hwnd):
            raise Failure("The requested window did not stay in front. Call look before going on.")
        with self.safety.lock:
            self.input_guard(task)
            if self.safety.epoch != epoch:
                raise Failure(STEPPED_IN)
            if previous and previous != app.hwnd and (not self.visit or self.visit[1] != task):
                self.visit = previous, task

    def return_to_user(self, task: int):
        visit = self.visit
        if not visit or visit[1] != task:
            return
        self.visit = None

        def guard():
            # Normal completion blocks calls before queuing restoration.
            s = self.safety
            with s.lock:
                if (s.task != task or s.needs_look or s.draft or s.paused or s.menu_open or
                        not s.quiet or self.has_draft()):
                    raise Failure(STEPPED_IN)

        if user32.IsWindow(visit[0]) and self.target and self.target.owns(user32.GetForegroundWindow()):
            try:
                bring_to_front(visit[0], guard)
            except Failure:
                pass

    # --- apps ---

    def find(self, wanted: str) -> tuple[dict, App | None, str]:
        """A running app if there is one, else one from the Start menu."""
        running = {}
        for hwnd in windows():
            if app := app_of(hwnd):
                for name in (app.name, app.exe):
                    running.setdefault(name, app)
                if app.shared:
                    running.setdefault(title(hwnd), app)
        if app := best_match(wanted, running):
            return app.info, app, ""
        listed = subprocess.run(["powershell", "-NoProfile", "-Command", "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-StartApps | ConvertTo-Json -Compress"],
                                capture_output=True, timeout=20, stdin=subprocess.DEVNULL, creationflags=0x08000000).stdout
        try:
            entries = json.loads(listed.decode("utf-8", "replace") or "[]")
        except ValueError:
            entries = []
        entries = entries if isinstance(entries, list) else [entries]
        entry = best_match(wanted, {e["Name"]: e for e in entries})
        if not entry:
            raise Failure(f"No app named {wanted}.")
        return {"name": entry["Name"], "bundle": entry["AppID"].lower()}, None, entry["AppID"]

    def open(self, wanted: str, front: bool, task: int) -> str:
        info, app, start_id = self.find(wanted)
        if app is None:
            # Windows always puts a new app in front, so the user gets their window back afterwards.
            visit = self.prepare_visit(0, task)
            before = set(windows())
            self.input_guard(task)
            subprocess.Popen(["explorer.exe", "shell:AppsFolder\\" + start_id])
            for _ in range(100):
                time.sleep(0.1)
                self.safety.check(task)
                if new := next((h for h in windows() if h not in before and window_class(h) != "CabinetWClass" or h not in before and "explorer" in start_id.lower()), None):
                    time.sleep(0.6)
                    app = app_of(new)
                    break
            if app is None:
                raise Failure(f"{info['name']} did not open a window. The target did not change.")
            if user32.GetForegroundWindow() == app.hwnd:
                self.confirm_visit(app, task, visit)
            self.safety.check(task)
            self.set_target(app)
        else:
            if front and not app.owns(user32.GetForegroundWindow()):
                visit = self.prepare_visit(app.hwnd, task)
                if not bring_to_front(app.hwnd, lambda: self.input_guard(task)):
                    raise Failure("Windows did not let the app come to the front. Ask the user to click its window.")
                time.sleep(0.2)
                self.confirm_visit(app, task, visit)
            self.safety.check(task)
            self.set_target(app)
        self.versions.forget()
        return f"{app.name} is now the target."
