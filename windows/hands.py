"""Reads and operates other apps on Windows, the counterpart of Screen.swift and Actions.swift.

The first part is plain logic and runs anywhere. `Hands` needs Windows and must stay on one thread.
"""

import base64
import ctypes
import io
import json
import os
import subprocess
import sys
import time
from ctypes import wintypes
from dataclasses import dataclass, field, replace

MARK = 0x6A6A6162  # marks our own input, so the hooks can ignore it
EDITABLE = {"AXTextField", "AXTextArea", "AXComboBox"}
CONTAINERS = {"AXCell", "AXRow"}
STALE = "That is out of date. Call look again and use the new ids."
STEPPED_IN = "The user stepped in, so the screen may have changed. Call look first."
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


def short(text: str, limit: int) -> str:
    flat = text.replace("\r\n", "\n").replace("\r", "\n").replace("\n", "⏎").replace('"', "'")
    return flat[:limit] + "…" if len(flat) > limit else flat


def inside(a: tuple, b: tuple) -> bool:
    return a[0] >= b[0] - 1 and a[1] >= b[1] - 1 and a[2] <= b[2] + 1 and a[3] <= b[3] + 1


def listing(items: list[dict], budget: int = 24_000) -> tuple[list[Node], list[str], bool]:
    """The readable elements of a window, one line each, and whether something had to be left out."""
    rows, around = [], []
    for item in items:
        node, text = item["node"], item["node"].label
        if node.role == "AXStaticText" and any(short(text, 160) in label and inside(node.rect, rect) for label, rect in around):
            continue  # already in the name of the button or cell around it
        if not text.strip() and node.role in {"AXImage", "AXStaticText", "AXHeading", *CONTAINERS}:
            continue
        line = "text" if node.role == "AXStaticText" else node.role[2:].lower()
        if text:
            line += f' "{short(text, 600 if node.role == "AXStaticText" else 160)}"'
        if item.get("password"):
            line += " (password, hidden)"
        elif item.get("value") not in (None, ""):
            line += f' value="{short(item["value"], 3000)}"' if node.role in EDITABLE else f' value={item["value"]}'
        line += (" focused" if item.get("focused") else "") + (" disabled" if item.get("disabled") else "")
        rows.append((node, line))
        if text and node.role != "AXStaticText":
            around = [*around[-7:], (short(text, 160), node.rect)]
    size, end = 0, len(rows)
    for i, (_, line) in enumerate(rows):
        size += len(line) + 8
        if size > budget:
            end = i
            break
    kept = list(range(end))
    # Dialogs of web pages come last, after a long list. The part being worked in always gets read.
    focus = next((i for i, (_, line) in enumerate(rows) if line.endswith((" focused", " focused disabled"))), None)
    if end < len(rows) and focus is not None and focus >= end - 5:
        kept += [i for i in range(max(end, focus - 60), min(len(rows), focus + 100))]
    return [rows[i][0] for i in kept], [rows[i][1] for i in kept], end < len(rows)


VK = {"enter": 0x0D, "tab": 0x09, "escape": 0x1B, "space": 0x20, "delete": 0x08, "forward_delete": 0x2E, "up": 0x26, "down": 0x28,
      "left": 0x25, "right": 0x27, "home": 0x24, "end": 0x23, "page_up": 0x21, "page_down": 0x22, "/": 0xBF, ",": 0xBC, ".": 0xBE,
      "-": 0xBD, "=": 0xBB, "[": 0xDB, "]": 0xDD, "ctrl": 0x11, "alt": 0x12, "shift": 0x10}
EXTENDED = {"forward_delete", "up", "down", "left", "right", "home", "end", "page_up", "page_down"}


def key_code(key: str) -> int:
    if len(key) == 1 and key.isalnum() and key.isascii():
        return ord(key.upper())
    if key not in VK:
        raise Failure(f"Unknown key {key}.")
    return VK[key]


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
    """What the input hooks and the action thread both need to know. Single values, so plain attributes are enough."""

    def __init__(self):
        self.task, self.running, self.needs_look, self.last_input, self.menu_open, self.target = 0, False, False, 0.0, False, 0

    def begin(self, task: int):
        self.task, self.running = task, True

    def block(self):
        self.running = False

    def allows(self, task: int) -> bool:
        return self.running and self.task == task

    def intervened(self):
        self.needs_look, self.last_input = True, time.monotonic()

    def input_seen(self):
        self.last_input = time.monotonic()

    @property
    def quiet(self) -> bool:
        return time.monotonic() - self.last_input > 0.7

    def check(self, task: int):
        if not self.allows(task):
            raise Failure("The user stopped this task.")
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
        ("GetWindowRect", wintypes.BOOL, [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]),
        ("EnumWindows", wintypes.BOOL, [EnumProc, wintypes.LPARAM]), ("GetWindowDC", wintypes.HDC, [wintypes.HWND]),
        ("ReleaseDC", ctypes.c_int, [wintypes.HWND, wintypes.HDC]), ("PrintWindow", wintypes.BOOL, [wintypes.HWND, wintypes.HDC, wintypes.UINT]),
        ("GetDC", wintypes.HDC, [wintypes.HWND]), ("PostMessageW", wintypes.BOOL, [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]),
        ("AttachThreadInput", wintypes.BOOL, [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]),
        ("MapVirtualKeyW", wintypes.UINT, [wintypes.UINT, wintypes.UINT]),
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


def title(hwnd) -> str:
    text = ctypes.create_unicode_buffer(400)
    user32.GetWindowTextW(hwnd, text, 400)
    return text.value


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


def bring_to_front(hwnd) -> bool:
    if user32.IsIconic(hwnd):
        user32.ShowWindow(hwnd, 9)
    for attempt in range(12):
        if user32.GetAncestor(user32.GetForegroundWindow(), 3) == user32.GetAncestor(hwnd, 3):
            return True
        # Windows only lets the app the user is working in hand over the front, so borrow that right for a moment.
        front = user32.GetWindowThreadProcessId(user32.GetForegroundWindow(), None)
        me = kernel32.GetCurrentThreadId()
        joined = attempt and front and front != me and user32.AttachThreadInput(me, front, True)
        user32.BringWindowToTop(hwnd)
        user32.SetForegroundWindow(hwnd)
        if joined:
            user32.AttachThreadInput(me, front, False)
        time.sleep(0.05)
    return False


# Control types and properties of UI Automation, by their fixed numbers.
ROLES = {50000: "AXButton", 50002: "AXCheckBox", 50003: "AXComboBox", 50004: "AXTextField", 50005: "AXLink", 50006: "AXImage", 50007: "AXCell",
         50011: "AXMenuItem", 50013: "AXRadioButton", 50015: "AXSlider", 50019: "AXTab", 50020: "AXStaticText", 50024: "AXRow", 50029: "AXCell",
         50031: "AXMenuButton", 50035: "AXButton"}
RUNTIME_ID, RECT, KIND, NAME, FOCUS, ENABLED, CLASS, PASSWORD, OFFSCREEN = 30000, 30001, 30003, 30005, 30008, 30010, 30012, 30019, 30022
HAS_VALUE, HAS_TOGGLE, VALUE, READ_ONLY, SCROLL_X, SCROLL_Y, TOGGLED = 30043, 30041, 30045, 30046, 30057, 30058, 30086
INVOKE, VALUE_PATTERN, SCROLL_PATTERN, EXPAND, SELECT, TEXT_PATTERN, TOGGLE = 10000, 10002, 10004, 10005, 10010, 10014, 10015


class Hands:
    """Everything Claude can see and do. Create and use it on one thread."""

    def __init__(self, safety: Safety, mark=lambda rect, label: None, covers=lambda hwnd: False, has_draft=lambda: False):
        sys.coinit_flags = 0  # multithreaded, as UI Automation wants from a client without windows
        import comtypes.client
        self.com = comtypes.COMError
        self.uia = comtypes.client.GetModule("UIAutomationCore.dll")
        self.auto = comtypes.client.CreateObject("{ff48dba4-60ef-4201-aa87-54103eef594e}", interface=self.uia.IUIAutomation)
        self.cache = self.auto.CreateCacheRequest()
        for prop in (RUNTIME_ID, RECT, KIND, NAME, FOCUS, ENABLED, CLASS, PASSWORD, HAS_VALUE, HAS_TOGGLE, VALUE, READ_ONLY, TOGGLED):
            self.cache.AddProperty(prop)
        self.visible = self.auto.CreateAndCondition(self.auto.ControlViewCondition, self.auto.CreatePropertyCondition(OFFSCREEN, False))
        self.safety, self.mark, self.covers, self.has_draft = safety, mark, covers, has_draft
        self.versions, self.pictures = Versions(), {}
        self.target: App | None = None
        self.last_text, self.last_crop = "", None
        self.clicked: Node | None = None
        self.described = None  # what the approval check was told about the keyboard focus
        self.visit = None  # (window of the user, task)
        self.player = self.view = None

    # --- target ---

    def set_target(self, app: App | None):
        self.target = app
        self.safety.target = app.hwnd if app else 0
        self.clicked = None

    def require_target(self) -> App:
        """The app, with the window of it that is in front now."""
        app = self.target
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
        self.target, self.safety.target = app, app.hwnd
        return app

    def away(self) -> bool:
        """The user is in another app than the one Claude works in, or is writing in the bar."""
        return not self.require_target().owns(user32.GetForegroundWindow()) or self.has_draft()

    # --- seeing ---

    def node(self, element) -> tuple[Node, dict]:
        kind, get = element.CachedControlType, element.GetCachedPropertyValue
        role, name = ROLES.get(kind, ""), element.CachedName or ""
        editable = kind in {50004, 50030} and bool(get(HAS_VALUE)) and not get(READ_ONLY) or (get(CLASS) or "").startswith("RichEdit")
        if kind == 50030 and editable:
            role = "AXTextArea"
        elif kind == 50004 and not editable:
            role = "AXStaticText"
            name = name or str(get(VALUE) or "")
        r = element.CachedBoundingRectangle
        node = Node(tuple(get(RUNTIME_ID) or ()), role, name, (r.left, r.top, r.right, r.bottom), element, kind)
        item = {"node": node, "focused": bool(element.CachedHasKeyboardFocus), "disabled": not element.CachedIsEnabled, "password": bool(element.CachedIsPassword)}
        if role in EDITABLE and not item["password"]:
            item["value"] = str(get(VALUE) or "") or (self.document_text(element) if kind != 50003 else "")
        elif get(HAS_TOGGLE):
            item["value"] = int(get(TOGGLED) or 0)
        return node, item

    def pattern(self, element, number: int, name: str):
        try:
            found = element.GetCurrentPattern(number)
            return found.QueryInterface(getattr(self.uia, f"IUIAutomation{name}Pattern")) if found else None
        except (self.com, ValueError):
            return None

    def document_text(self, element) -> str:
        text = self.pattern(element, TEXT_PATTERN, "Text")
        try:
            return text.DocumentRange.GetText(3001) if text else ""
        except self.com:
            return ""

    def roots(self, app: App) -> list[int]:
        """The window, then its dialogs and open menus, which are windows of their own."""
        found = [app.hwnd]

        def visit(hwnd, _):
            if hwnd != app.hwnd and user32.IsWindowVisible(hwnd) and pid_of(hwnd) == pid_of(app.hwnd) and (
                    user32.GetWindow(hwnd, 4) == app.hwnd or window_class(hwnd) == "#32768"):
                found.append(hwnd)
            return True

        user32.EnumWindows(EnumProc(visit), 0)
        return found[:6]

    def read(self, app: App) -> tuple[list[dict], bool]:
        items, has_page = [], False
        for hwnd in self.roots(app):
            try:
                found = self.auto.ElementFromHandle(hwnd).FindAllBuildCache(7, self.visible, self.cache)
                for i in range(min(found.Length, 5000)):
                    try:
                        node, item = self.node(found.GetElement(i))
                    except self.com:
                        continue
                    has_page |= node.kind == 50030
                    if node.role:
                        items.append(item)
            except self.com:
                continue
        return items, has_page

    def look(self) -> str:
        app = self.require_target()
        if user32.IsIconic(app.hwnd):
            user32.ShowWindow(app.hwnd, 4)  # a minimized window has nothing to read; this does not take the front
            time.sleep(0.4)
        items, has_page = self.read(app)
        if window_class(app.hwnd).startswith("Chrome_WidgetWin"):
            for _ in range(6):  # Chromium builds its page for us only once somebody asks
                if has_page:
                    break
                time.sleep(0.4)
                items, has_page = self.read(app)
        nodes, lines, cut = listing(items)
        ids = self.versions.add(nodes)
        text = f"app: {short(app.name, 100)}\nwindow: {short(title(app.hwnd), 200)}\n" + "\n".join(f"{i} {line}" for i, line in zip(ids, lines))
        if cut:
            text += "\n(cut: more on screen than fits; scroll or take a screenshot)"
        if len(nodes) < 5:
            text += "\n(This app exposes little text. A screenshot may help.)"
        self.last_text = text
        return text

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
        from PIL import Image, ImageGrab
        app = self.require_target()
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
        self.safety.check(task)
        if self.safety.needs_look:
            raise Failure(STEPPED_IN)
        if not self.require_target().owns(user32.GetForegroundWindow()):
            raise Failure("The user went to another app just now. Call look and go on.")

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

    # --- the only entry ---

    def run(self, tool: str, a: dict, task: int) -> dict:
        try:
            if not self.safety.allows(task):
                raise Failure("The user stopped this task.")
            if tool == "look":
                if a.get("keep") and self.safety.needs_look:
                    raise Failure(STEPPED_IN)
                self.forget_after_intervention()
                return {"ok": True, "screen": self.look()}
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
            return {"ok": True, **self.act(tool, a, task)}
        except Failure as e:
            return {"ok": False, "text": str(e)}
        except self.com as e:
            return {"ok": False, "text": f"Windows could not do this ({e.hresult & 0xFFFFFFFF:#x}). Call look before going on."}

    def forget_after_intervention(self):
        if self.safety.needs_look:
            self.versions.forget()
            self.pictures.clear()
        self.safety.needs_look = False

    def describe(self, a: dict) -> dict:
        if a["tool"] == "open_app":
            return {"app": self.find(a["app"])[0]}
        app = self.require_target()
        info = {"app": app.info, "terminal": app.terminal}
        if a["tool"] == "click" and "element" in a:
            node = self.versions.node(a["element"])
            info["element"] = {"role": node.role, "label": node.label}
        elif a["tool"] in {"press_key", "press_keys", "type_text"}:
            away = self.away()
            # Behind the user's app nothing has the focus; what was clicked there is where the text goes.
            focus = (self.clicked if self.clicked and self.clicked.role in EDITABLE else None) if away else self.focused()
            self.described = focus.key if focus else None
            info |= {"away": away, "focus": str(self.described), "on_clicked": bool(focus) if away else self.is_on_clicked(focus)}
            if focus:
                info["element"] = {"role": focus.role, "label": focus.label}
        return info

    def act(self, tool: str, a: dict, task: int) -> dict:
        self.safety.check(task)
        if self.player and tool != "play":
            self.player.stop()  # two would fight over the keys
            self.player = None
        if tool == "open_app":
            note = self.open(a["app"], bool(a.get("front")), task)
            self.forget_after_intervention()
            if a.get("stay"):
                self.visit = None
        else:
            if self.safety.needs_look:
                raise Failure(STEPPED_IN)
            away = self.away()
            while not away and not self.safety.quiet:
                self.safety.check(task)
                time.sleep(0.1)
                away = self.away()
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
                self.type_text(a, away, task)
            elif tool in {"press_key", "press_keys"}:
                if away:
                    self.come_forward(a, task, refocus=True)
                self.press([a["key"]] if tool == "press_key" else a["keys"], task, a.get("holds"), a.get("waits"))
            else:
                raise Failure(f"Unknown tool {tool}.")
        self.versions.invalidate()
        self.pictures.clear()
        then = a.get("then", "text")
        time.sleep({"text": 0.35, "screenshot": 0.12}.get(then, 0.03))
        self.safety.check(task)
        if tool != "open_app" and away and self.visit is visit and not self.safety.needs_look and self.target.owns(user32.GetForegroundWindow()):
            bring_to_front(front)  # the app came up by itself, for example with a new dialog; the user was elsewhere
        if self.safety.needs_look:
            return {"text": note + " The user stepped in; call look before the next action."}
        if then == "nothing":
            return {"text": note}
        if then == "screenshot":
            shot = self.shoot()
            return {"text": note + "\n" + shot["text"], "image": shot["image"]}
        return {"text": note, "screen": self.settled() if then == "quick" else self.look()}

    # --- playing ---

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
            if away:
                self.come_forward(a, task)
            shot, seen = self.versions.shot(a["version"]), self.pictures.get(int(a["version"]))
            if seen is None:
                raise Failure(STALE)
            self.require_front(task)
            width, height = round(shot.width), round(shot.height)
            hwnd = self.require_target().hwnd
            place = left, top, right, bottom = frame(hwnd)
            if not (left <= shot.left and top <= shot.top and shot.left + shot.width <= right + 1 and shot.top + shot.height <= bottom + 1):
                raise Failure("The window has moved. Take a new screenshot.")

            def guard():
                self.require_front(task)
                if self.require_target().hwnd != hwnd or frame(hwnd) != place:
                    raise Failure("The window has moved. Take a new screenshot.")

            def grab():
                image = self.print_window(None, width, height, (round(shot.left), round(shot.top)))
                return image if image.size == shot.pixels else image.resize(shot.pixels)

            joined = []

            def do(what, key):
                if what == "click":
                    guard()
                    self.mouse(shot.point(*key), False, task)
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
                    send([key_event(key_code(key), False, key in EXTENDED)])
                else:
                    send([key_event(key_code(key), True, key in EXTENDED)])

            if self.player:
                self.player.stop()
            try:
                self.player = reflex.Player(a, seen, grab, do, guard)
            except ValueError as e:
                self.player = None
                raise Failure(str(e)) from None
            self.player.start()
        elif not self.player:
            raise Failure("Nothing is being played. Send rules.")
        text, picture = self.player.watch(a["seconds"], lambda: self.safety.check(task))
        if self.player.ended:
            self.player = None
        if picture is None:
            return {"text": text}
        out = io.BytesIO()
        picture.save(out, "JPEG", quality=75)
        return {"text": text, "image": base64.b64encode(out.getvalue()).decode()}

    # --- clicking ---

    def click(self, a: dict, away: bool, task: int):
        double, self.clicked = bool(a.get("double")), None
        if "element" not in a:
            if away:
                self.come_forward(a, task)
                raise Failure("The app is in front now for a short visit. Take a new screenshot and click there.")
            return self.mouse(self.point(a), double, task)
        node = self.versions.node(a["element"])
        if node.role in EDITABLE:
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
            if not double and self.press_element(node, away):
                self.clicked = node
                return
        if away:
            self.come_forward(a, task)
        r = node.element.CurrentBoundingRectangle
        if r.right <= r.left or r.bottom <= r.top:
            raise Failure(STALE)
        self.mouse(((r.left + r.right) // 2, (r.top + r.bottom) // 2), double, task)
        self.clicked = node

    def press_element(self, node: Node, away: bool) -> bool:
        """Without the pointer, so it also works behind other windows. False if the element has no such action."""
        e = node.element
        # Windows would bring the app to the front for a button of the old kind.
        if away and "BUTTON" in (e.GetCachedPropertyValue(CLASS) or "").upper() and (handle := e.CurrentNativeWindowHandle):
            return bool(user32.PostMessageW(handle, 0xF5, 0, 0))  # BM_CLICK
        if node.role in {"AXCheckBox"} and (p := self.pattern(e, TOGGLE, "Toggle")):
            p.Toggle()
        elif node.role in {"AXRadioButton", "AXTab"} and (p := self.pattern(e, SELECT, "SelectionItem")):
            p.Select()
        elif node.role in {"AXButton", "AXLink", "AXMenuItem", "AXMenuButton"} and (p := self.pattern(e, INVOKE, "Invoke")):
            p.Invoke()
        elif node.role in {"AXButton", "AXMenuItem", "AXMenuButton", "AXComboBox"} and (p := self.pattern(e, EXPAND, "ExpandCollapse")):
            p.Collapse() if p.CurrentExpandCollapseState == 1 else p.Expand()
        elif node.role == "AXButton" and (p := self.pattern(e, TOGGLE, "Toggle")):
            p.Toggle()
        else:
            return False
        return True

    def mouse(self, place: tuple[int, int], double: bool, task: int, wheel: tuple[int, int] | None = None):
        spot = wintypes.POINT(*place)
        top = user32.GetAncestor(user32.WindowFromPoint(spot), 2)
        ours = bool(top) and self.covers(top)
        if ours:
            user32.ShowWindow(top, 0)
            time.sleep(0.05)
        try:
            if not self.require_target().owns(user32.GetAncestor(user32.WindowFromPoint(spot), 2)):
                raise Failure("Another window covers that spot, or it is outside the app.")
            self.require_front(task)
            before = wintypes.POINT()
            user32.GetCursorPos(ctypes.byref(before))
            user32.SetCursorPos(*place)
            time.sleep(0.02)
            if wheel:
                send([mouse_event(*wheel)])
            else:
                send([mouse_event(2), mouse_event(4)] * (2 if double else 1))
            time.sleep(0.03)
            user32.SetCursorPos(before.x, before.y)
        finally:
            if ours:
                user32.ShowWindow(top, 4)

    def scroll(self, a: dict, task: int):
        """By pages through UI Automation, which needs neither the pointer nor the front; the wheel is the second choice."""
        direction, amount = a["direction"], a.get("amount") or 10
        across = direction in {"left", "right"}
        app = self.require_target()
        found = self.auto.ElementFromHandle(app.hwnd).FindAllBuildCache(
            7, self.auto.CreateAndCondition(self.visible, self.auto.CreatePropertyCondition(SCROLL_X if across else SCROLL_Y, True)), self.cache)
        areas = [found.GetElement(i) for i in range(found.Length)]
        size = lambda e: (lambda r: (r.right - r.left) * (r.bottom - r.top))(e.CachedBoundingRectangle)
        if "element" in a:
            spot = self.versions.node(a["element"]).rect
            r = lambda e: (lambda b: (b.left, b.top, b.right, b.bottom))(e.CachedBoundingRectangle)
            areas = sorted((e for e in areas if inside(spot, r(e))), key=size)
        else:
            areas.sort(key=size, reverse=True)
        for area in areas[:3]:
            if p := self.pattern(area, SCROLL_PATTERN, "Scroll"):
                step = 0 if direction in {"up", "left"} else 3
                for _ in range(max(1, min(5, round(amount / 20)))):
                    self.safety.check(task)
                    p.Scroll(step if across else 2, 2 if across else step)
                    time.sleep(0.05)
                return
        if self.away():
            self.come_forward(a, task)
        left, top, right, bottom = self.versions.node(a["element"]).rect if "element" in a else frame(app.hwnd)
        turn = int(amount * 40) * (1 if direction in {"up", "right"} else -1)
        self.mouse(((left + right) // 2, (top + bottom) // 2), False, task, (0x1000 if across else 0x800, turn))

    # --- typing ---

    def type_text(self, a: dict, away: bool, task: int):
        text = a["text"].replace("\r\n", "\n").replace("\r", "\n")
        if "\n" in text and self.require_target().terminal:
            raise Failure("Line breaks would run commands in a terminal or code editor. Type one line at a time without them.")
        if away:
            if self.set_value(text, task):
                return
            self.come_forward(a, task, refocus=True)
        else:
            self.require_focus(task, same=True)
        # As characters, not keys: the input language does not matter and the clipboard stays the user's.
        for start in range(0, len(text), 40):
            self.require_focus(task, same=start > 0)
            events = []
            for character in text[start:start + 40]:
                if character == "\n":  # Enter alone would send a message in many apps
                    events += [key_event(VK["shift"], False), key_event(VK["enter"], False), key_event(VK["enter"], True), key_event(VK["shift"], True)]
                else:
                    raw = character.encode("utf-16-le")
                    units = [int.from_bytes(raw[i:i + 2], "little") for i in range(0, len(raw), 2)]
                    events += [char_event(u, False) for u in units] + [char_event(u, True) for u in units]
            send(events)
            time.sleep(0.01)

    def set_value(self, text: str, task: int) -> bool:
        """Adds text to a plain field behind the user's app. False where that is not possible or did not work."""
        node = self.clicked
        if not node or node.key != self.described or node.role != "AXTextField" or "\n" in text:
            return False
        if node.element.CurrentIsPassword:
            raise Failure("This is a password field. The user has to type it.")
        p = self.pattern(node.element, VALUE_PATTERN, "Value")
        if not p or p.CurrentIsReadOnly:
            return False
        self.safety.check(task)
        wanted = (p.CurrentValue or "") + text
        p.SetValue(wanted)
        for _ in range(5):
            if p.CurrentValue == wanted:
                return True
            time.sleep(0.04)
        raise Failure("The text may not have arrived. Call look and check the field.")

    def press(self, combos: list[str], task: int, holds: list[int] | None = None, waits: list[int] | None = None):
        """`holds` and `waits` are milliseconds per key: how long it stays down, and how long nothing happens after it."""
        for index, combo in enumerate(combos):
            *mods, key = combo.split("+")
            try:
                self.require_focus(task, same=index == 0, secret_allowed=key in {"tab", "enter", "escape"})
            except Failure as e:
                raise Failure(f"Stopped after {index} keys. {e}") from None
            focus = self.focused() if combo == "ctrl+a" else None
            if focus and "EDIT" in (focus.element.GetCachedPropertyValue(CLASS) or "").upper():
                self.stroke(["ctrl"], "home")  # old Windows fields do not know ctrl+a, and new text would be added to the old
                self.stroke(["ctrl", "shift"], "end")
            else:
                self.stroke(mods, key, (lambda: self.pause(holds[index], task)) if holds else lambda: None)
            if waits:
                self.pause(waits[index], task)

    def pause(self, ms: int, task: int):
        """Ends early when the user stops the task, steps in or goes to another app."""
        end = time.monotonic() + ms / 1000
        while (left := end - time.monotonic()) > 0:
            self.require_front(task)
            time.sleep(min(0.03, left))

    def stroke(self, mods: list[str], key: str, held_down=lambda: None):
        held, code, wide = [key_code(m) for m in mods], key_code(key), key in EXTENDED
        # ponytail: with Korean input on, a bare letter types Hangul; switch the layout if games ever need it
        send([key_event(m, False) for m in held] + [key_event(code, False, wide)])
        try:
            time.sleep(0.02)
            held_down()
        finally:  # whatever happens, no key stays down
            send([key_event(code, True, wide)] + [key_event(m, True) for m in reversed(held)])
        time.sleep(0.03)

    # --- coming to the front ---

    def come_forward(self, a: dict, task: int, refocus: bool = False):
        """For what the background cannot do. With approvals on, this is asked first instead."""
        if not a.get("visit"):
            raise Failure(NEEDS_FRONT)
        app, clicked = self.require_target(), self.clicked
        self.prepare_visit(app.hwnd, task)
        if not bring_to_front(app.hwnd):
            raise Failure("Windows did not let the app come to the front. Ask the user to click its window.")
        time.sleep(0.15)
        self.require_front(task)
        if refocus:
            if clicked:
                clicked.element.SetFocus()
                time.sleep(0.05)
            focus = self.focused()
            if clicked and not self.is_on_clicked(focus):
                raise Failure("The cursor is not in the field after coming to the front. Call look and click it again.")
            self.described = focus.key if focus else None

    def prepare_visit(self, hwnd: int, task: int):
        for _ in range(300):
            self.safety.check(task)
            if self.safety.quiet and not self.has_draft():
                if not self.visit or self.visit[1] != task:
                    self.visit = (user32.GetForegroundWindow(), task)
                self.safety.target = hwnd  # from now on, what the user does there counts as stepping in
                return
            time.sleep(0.1)
        raise Failure("The user is typing all the time. Tell them what is left.")

    def return_to_user(self, task: int):
        visit, self.visit = self.visit, None
        if visit and visit[1] == task and not self.safety.needs_look and user32.IsWindow(visit[0]) and self.target and self.target.owns(
                user32.GetForegroundWindow()):
            bring_to_front(visit[0])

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
            self.prepare_visit(0, task)
            before = set(windows())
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
            self.set_target(app)
        else:
            if front and not app.owns(user32.GetForegroundWindow()):
                self.prepare_visit(app.hwnd, task)
                if not bring_to_front(app.hwnd):
                    raise Failure("Windows did not let the app come to the front. Ask the user to click its window.")
                time.sleep(0.2)
            self.safety.check(task)
            self.set_target(app)
        self.versions.forget()
        return f"{app.name} is now the target."
