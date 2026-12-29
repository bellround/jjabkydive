"""jjabkydive for Windows: the bar, the answer box, the hot key and Esc. agent.py talks to Claude, hands.py does the work.

Threads: Tk runs on the main one, the input hooks on a second, agent.py on a third, and everything that touches other apps on a fourth.
"""

import asyncio
import ctypes
import json
import math
import os
import queue
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tkinter as tk
from concurrent.futures import Future, ThreadPoolExecutor, TimeoutError as FutureTimeout
from ctypes import wintypes
from datetime import date
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "agent")]

import agent as core  # noqa: E402
import hands  # noqa: E402
from hands import kernel32, user32  # noqa: E402

PAPER, INK, FAINT, FONT = "#fffaf5", "#2b2724", "#8d8580", "Malgun Gothic"
WIDTH = 360
CAPABILITIES = ("game_input", "focus", "progress")
AT_RECEIPT = object()
SNAPSHOT_ACK_TIMEOUT = 2.0
TIMING_HELLO_TIMEOUT = 0.5
WAITING = "작성 중이라 기다리는 중"
SUBMISSION_LABELS = {
    "dispatch_unknown": "전송 시작 여부 미확인",
    "not_dispatched": "전송하지 않았어",
    "attempted_unconfirmed": "전송 시도 · 결과 미확인",
    "message_observed": "메시지 표시 확인",
    "reply_observed": "답변 확인",
}
SUBMISSION_PROGRESS = {
    "전송 시도": "attempted_unconfirmed",
    "메시지 표시 확인": "message_observed",
    "답변 확인": "reply_observed",
}
# Classify the request, not the answer. Even the first partial word of model output
# is unsafe on this path. Protocol evidence below covers implicit send requests.
SEND_REQUEST = re.compile(
    r"보내\s*(?:줘|주|라|자|줄래|기)|(?:전송|발송|제출|게시|발행)\s*(?:해|하|부탁)"
    r"|(?:^|[.!?;]\s+|\b(?:please|and|then|to|could you|would you|can you)\s+)"
    r"(?:send|resend|submit|deliver|forward|email|text|post|publish)\b",
    re.IGNORECASE,
)
SEND_FOLLOW_UP = re.compile(
    r"^(?:계속|이어서|확인해\s*줘|됐어|답변\s*(?:확인|왔어)|다시|continue\b|resume\b|retry\b|check\b|status\b)"
    r"|^(?:네|응)[.!? ]*$",
    re.IGNORECASE,
)
ACCENT = "#a63b22"


def source_times():
    files = [HERE / "app.py", HERE / "hands.py", HERE / "reflex.py", HERE.parent / "agent" / "agent.py"]
    values = []
    for path in files:
        try:
            info = path.stat()
            values.append(info.st_mtime_ns if stat.S_ISREG(info.st_mode) else None)
        except OSError:
            values.append(None)
    return tuple(values)


LOADED = source_times()


def local_source_status(loaded, current):
    if len(loaded) != 4 or len(current) != 4 or any(v is None for v in (*loaded, *current)):
        return "로컬 소스 4개 수정 시각 비교 불가 · 실행 버전 미확인"
    change = "달라짐" if loaded != current else "변화 없음"
    return f"로컬 소스 4개 수정 시각 {change} · 실행 버전 미확인"


def loaded_timing_profile(native):
    """Verify the installed in-process implementation, not files or an inferred app version.

    No native capability handshake exists yet. Absent an explicit v1 declaration
    from the loaded executor, unknown is safer than guessing from parser symbols.
    """
    try:
        handshake = getattr(type(native), "timing_profile", None)
        if not callable(handshake):
            return None
        profile = handshake(native)
        expected = {"version": 1, "wait": True, "hold": False}
        if (type(profile) is not dict or set(profile) != set(expected)
                or type(profile.get("version")) is not int or profile["version"] != 1
                or profile.get("wait") is not True or profile.get("hold") is not False):
            return None
        return dict(expected)
    except Exception:
        return None
MODES = {"never": "묻지 않기", "once": "위험한 작업만 한 번", "risky": "위험한 동작마다", "every": "모든 동작마다"}
MODELS = {"sonnet": "Sonnet", "opus": "Opus", "haiku": "Haiku", "game": "게임"}
MODEL_COMMANDS = {"/소넷": "sonnet", "/오퍼스": "opus", "/하이쿠": "haiku", "/게임": "game"}
COMMANDS = {"/설정": "설정 메뉴 (승인, 단축키, 자동 실행)", "/기록": "작업 기록 보기", "/다시": "마지막 답변 다시 보기", "/새대화": "새 대화 시작",
            "/위치": "입력창을 처음 자리로", **{name: f"{MODELS[m]} 모델 쓰기" for name, m in MODEL_COMMANDS.items()}, "/종료": "Jjabkydive 끄기"}
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
WM_HOTKEY, WM_REGISTER = 0x0312, 0x8001
SETTINGS_RECOVERY = "설정 파일을 확인할 수 없어. 승인 모드는 ‘모든 동작마다’로 보호하고 있어. 설정 메뉴에서 확인해줘."
SETTINGS_SAVE_FAILED = "설정을 저장하지 못했어. 이전 설정을 유지했어."


def load_settings(path: Path):
    settings = {"mode": "never", "model": "sonnet", "hotkey": core.HOTKEYS[0], "place": None}

    def invalid_constant(_):
        raise ValueError("not a JSON constant")

    def unique_object(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate settings key")
            result[key] = value
        return result

    try:
        info = path.lstat()
    except FileNotFoundError:
        return settings, "", None  # first run only
    except OSError:
        return settings | {"mode": "every"}, SETTINGS_RECOVERY, None
    try:
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("not a regular settings file")
        raw = json.loads(path.read_text("utf-8"), parse_constant=invalid_constant, object_pairs_hook=unique_object)
    except (OSError, ValueError, RecursionError):
        return settings | {"mode": "every"}, SETTINGS_RECOVERY, None
    if not isinstance(raw, dict):
        return settings | {"mode": "every"}, SETTINGS_RECOVERY, None

    notice, saved_hotkey = [], None
    for key, allowed in (("mode", MODES), ("model", MODELS), ("hotkey", core.HOTKEYS)):
        value = raw.get(key)
        if isinstance(value, str) and value in allowed:
            settings[key] = value
            if key == "hotkey":
                saved_hotkey = value
        elif key == "mode":
            settings[key] = "every"
            notice.append(SETTINGS_RECOVERY)
        elif key in raw:
            notice.append(f"{'모델' if key == 'model' else '단축키'} 설정이 올바르지 않아 기본값을 사용해.")
    place = raw.get("place")
    if isinstance(place, list) and len(place) == 2 and all(type(p) is int for p in place):
        settings["place"] = place
    return settings, "\n".join(notice), saved_hotkey


def matching(text: str) -> list[str] | None:
    """The commands that begin like this, or None for text that is meant for Claude, such as a path."""
    if not text.startswith("/") or "/" in text[1:] or len(text.split()) != 1:
        return None
    return [name for name in COMMANDS if name.startswith(text)]


def scoped_app(hwnd):
    # app_of may use the window title for Store apps. A pin needs only local process identity.
    if not hwnd or not user32.IsWindow(hwnd):
        raise ValueError
    pid = hands.pid_of(hwnd)
    path = hands.exe_of(pid)
    exe = os.path.basename(path)
    if not pid or not exe or pid == os.getpid() or exe.lower() == "applicationframehost.exe":
        raise ValueError
    return hands.App(hwnd, pid, exe, hands.product(path) or exe.rsplit(".", 1)[0])


def hwnd_of(window) -> int:
    return user32.GetAncestor(window.winfo_id(), 2)


def style(window, clicks: bool, focus: bool):
    """No taskbar button; not in our own screenshots; optionally without focus or letting clicks through."""
    hwnd = hwnd_of(window)
    value = user32.GetWindowLongW(hwnd, -20) | 0x80 | (0 if focus else 0x08000000) | (0 if clicks else 0x20 | 0x80000)
    user32.SetWindowLongW(hwnd, -20, value)
    user32.SetWindowDisplayAffinity(wintypes.HWND(hwnd), 0x11)
    try:
        ctypes.WinDLL("dwmapi").DwmSetWindowAttribute(wintypes.HWND(hwnd), 33, ctypes.byref(ctypes.c_int(2)), 4)  # round corners, Windows 11
    except OSError:
        pass


class KeyInfo(ctypes.Structure):
    _fields_ = [("vk", wintypes.DWORD), ("scan", wintypes.DWORD), ("flags", wintypes.DWORD), ("time", wintypes.DWORD), ("extra", ctypes.c_size_t)]


class MouseInfo(ctypes.Structure):
    _fields_ = [("point", wintypes.POINT), ("data", wintypes.DWORD), ("flags", wintypes.DWORD), ("time", wintypes.DWORD), ("extra", ctypes.c_size_t)]


class Watcher(threading.Thread):
    """The hot key, and what the user does while Claude works."""

    def __init__(self, app: "App"):
        super().__init__(daemon=True)
        self.app, self.ready = app, threading.Event()
        self.active_hotkey = None  # (native registration ID, shortcut); only this ID may toggle
        self.hotkey_serial = self.request_serial = 0
        self.hotkey_requests = {}

    @property
    def registered(self):
        return self.active_hotkey is not None

    def hotkey_pressed(self, number):
        active = self.active_hotkey
        if active is not None and number == active[0]:
            self.app.toggle()

    def key_down(self, key):
        app, task = self.app, self.app.task
        if key.extra == hands.MARK or not app.busy:
            return False
        ours = app.has_front()
        if ours and (0x30 <= key.vk <= 0x5A or 0x60 <= key.vk <= 0x6F or 0xBA <= key.vk <= 0xE2
                     or key.vk in (0x08, 0x15, 0x20, 0x2E, 0xE5, 0xE7)):
            if app.safety.set_draft(task, True):
                app.later(app.pause, task, False, True)
        if not ours:
            with app.safety.lock:
                if app.safety.physical_typing(task, key.vk):
                    app.typing_serial += 1
                    app.typed_at = time.monotonic()
                    app.later(app.pause, task, True)
        target = app.target_in_front()
        if key.vk == 0x1B and (ours or target):
            approval = app.approval
            if approval is None:
                app.safety.block(task)
            app.later(app.hook_escape, task, approval)
            return True
        app.safety.intervened() if target and not ours and key.vk not in range(0xA0, 0xA6) else app.safety.input_seen()
        return False

    def run(self):
        Proc = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM)
        user32.CallNextHookEx.restype = ctypes.c_ssize_t
        user32.CallNextHookEx.argtypes = [wintypes.HHOOK, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM]
        user32.SetWindowsHookExW.restype = wintypes.HHOOK
        user32.SetWindowsHookExW.argtypes = [ctypes.c_int, Proc, wintypes.HINSTANCE, wintypes.DWORD]
        kernel32.GetModuleHandleW.restype = wintypes.HMODULE
        app = self.app

        def on_key(code, message, data):
            if code == 0 and message in {0x100, 0x104}:
                key = ctypes.cast(data, ctypes.POINTER(KeyInfo)).contents
                if self.key_down(key):
                    return 1
            return user32.CallNextHookEx(None, code, message, data)

        def on_mouse(code, message, data):
            if code == 0 and app.busy:
                mouse = ctypes.cast(data, ctypes.POINTER(MouseInfo)).contents
                if mouse.extra != hands.MARK:
                    under = user32.WindowFromPoint(mouse.point) if message in {0x201, 0x204, 0x207, 0x20A, 0x20E} else None
                    app.safety.intervened() if under and app.is_target(under) else app.safety.input_seen()
            if code == 0 and message in {0x201, 0x204, 0x20A, 0x20E}:
                app.later(app.clear_marks)
            return user32.CallNextHookEx(None, code, message, data)

        self.procs = Proc(on_key), Proc(on_mouse)  # kept, or they would be freed while Windows still calls them
        module = kernel32.GetModuleHandleW(None)
        self.hooks = [user32.SetWindowsHookExW(kind, proc, module, 0) for kind, proc in ((13, self.procs[0]), (14, self.procs[1]))]
        self.thread = kernel32.GetCurrentThreadId()
        message = wintypes.MSG()
        user32.PeekMessageW(ctypes.byref(message), None, 0, 0, 0)  # creates the message queue
        shortcut = app.settings["hotkey"]
        number = self.register(shortcut)
        if number is not None:
            self.active_hotkey = number, shortcut
        self.ready.set()
        while user32.GetMessageW(ctypes.byref(message), None, 0, 0) > 0:
            if message.message == WM_HOTKEY:
                active = self.active_hotkey
                if active is not None and message.wParam == active[0]:
                    app.later(self.hotkey_pressed, message.wParam)
            elif message.message == WM_REGISTER:
                self.handle_hotkey_request(message.wParam)

    def register(self, shortcut):
        """On the watcher thread, stage a separate ID without releasing the active one."""
        self.hotkey_serial += 1
        number = self.hotkey_serial
        if number > 0xBFFF:
            return None  # never reuse IDs while stale WM_HOTKEY messages can still exist
        *mods, _ = shortcut.split("+")
        value = sum({"Alt": 1, "Ctrl": 2, "Shift": 4}[m] for m in mods) | 0x4000  # not again while held down
        return number if user32.RegisterHotKey(None, number, value, 0x20) else None

    def handle_hotkey_request(self, number):
        request = self.hotkey_requests.pop(number, None)
        if request is None:
            return
        future, register, value = request
        if future.set_running_or_notify_cancel():
            try:
                result = self.register(value) if register else bool(user32.UnregisterHotKey(None, value))
            except Exception:
                result = None if register else False
            future.set_result(result)

    def hotkey_request(self, register, value):
        """Marshal the native operation; an expired queued request cannot act later."""
        failed = None if register else False
        if not self.ready.is_set():
            return failed
        self.request_serial += 1
        number = self.request_serial
        future = Future()
        self.hotkey_requests[number] = future, register, value
        try:
            posted = user32.PostThreadMessageW(self.thread, WM_REGISTER, number, 0)
        except OSError:
            posted = False
        if not posted:
            self.hotkey_requests.pop(number, None)
            future.cancel()
            return failed
        try:
            return future.result(timeout=2)
        except FutureTimeout:
            if future.cancel():
                self.hotkey_requests.pop(number, None)
                return failed
            # Already in the native call: wait for its result rather than reporting
            # failure and leaving an unaccounted-for registration.
            return future.result()


class App:
    def __setattr__(self, name, value):
        if name in {"agent", "hands"} and name in self.__dict__ and self.__dict__[name] is not value:
            if "timing_generation" in self.__dict__:
                with self.safety.lock:
                    self.invalidate_timing()
                    object.__setattr__(self, name, value)
                return
        object.__setattr__(self, name, value)

    def __init__(self, folder: Path = core.WORKDIR, agent_factory=core.Agent):
        self.folder = folder
        self.settings, self.settings_notice, self.saved_hotkey = load_settings(folder / "settings.json")
        self.preference_notice = ""
        self.shortcut_notice = ""
        self.jobs, self.safety = queue.SimpleQueue(), hands.Safety()
        self.task, self.busy, self.approval, self.answer, self.usage = 0, False, None, "", ""
        self.answering = self.menu_wanted = False
        self.status = self.listing = ""  # listing: commands shown in place of the answer
        self.rows, self.picked = [], None  # the commands in it to pick from
        self.edit_generation = self.list_generation = 0
        self.dismissed = self.list_draft = self.command_press = None
        self.explicit_pick = False
        self.pending_editor = self.admitted_task = None
        self.sent, self.recalled = [text for _, kind, text in read_history(folder / "history") if kind == "ask"], None
        self.last_user, self.hide_at, self.draft, self.windows = 0, 0.0, "", set()
        self.marks, self.history, self.drag = [], None, None
        self.drag_place = None
        self.paused = self.external = self.composing = self.started = self.resuming = False
        self.resume_identity = None  # COM references, accessed only on the worker after initialization
        self.submission_request = self.terminal_submission = None
        self.submission_claimed = False
        self.submission_checkpoint = ""
        self.submission_only = self.model_answer = self.model_status = False
        self.typing_serial = 0
        self.typed_at = 0.0
        self.progress = self.breadcrumb = self.preview = ""
        self.expanded = False
        self.approval_epoch = None

        self.root = tk.Tk()
        self.imm = ctypes.WinDLL("imm32")
        self.imm.ImmGetContext.restype = wintypes.HANDLE
        self.root.withdraw()
        self.bar, self.box = self.bubble(True), self.bubble(False)
        self.focus_only = tk.BooleanVar(value=False)
        self.scope = tk.Checkbutton(self.bar, text="이 영역만 읽기", variable=self.focus_only, bg=PAPER,
                                    activebackground=PAPER, fg=INK, font=(FONT, 9), bd=0, takefocus=False)
        self.scope.pack(side="bottom", anchor="w", padx=14, pady=(0, 6))
        self.entry = tk.Text(self.bar, height=1, wrap="char", bd=0, highlightthickness=0, bg=PAPER, fg=INK, insertbackground=INK, font=(FONT, 11), undo=True, exportselection=False)
        self.entry.pack(fill="both", expand=True, padx=18, pady=14)
        self.hint = tk.Label(self.bar, text="무엇을 도와줄까?", bg=PAPER, fg=FAINT, font=(FONT, 11), cursor="xterm")
        self.hint.place(x=17, y=12)
        self.hint.bind("<Button-1>", lambda e: self.entry.focus_set())
        self.controls = tk.Frame(self.box, bg=PAPER)
        self.path = tk.Label(self.controls, bg=PAPER, fg="#695c52", font=(FONT, 9), anchor="w")
        self.path.pack(fill="x")
        self.stage = tk.Label(self.controls, bg=PAPER, fg=ACCENT, font=(FONT, 10, "bold"), anchor="w")
        self.stage.pack(fill="x")
        self.actions = tk.Frame(self.controls, bg=PAPER)
        self.actions.pack(fill="x", pady=(5, 0))
        self.scroll = tk.Scrollbar(self.box, takefocus=False)
        self.label = tk.Text(self.box, wrap="char", bd=0, highlightthickness=0, bg=PAPER, fg=INK, font=(FONT, 10), spacing2=3, cursor="arrow", state="disabled", yscrollcommand=self.scroll.set)
        self.scroll.configure(command=self.label.yview)
        self.label.pack(fill="both", expand=True, padx=16, pady=13)
        self.label.tag_configure("picked", background="#f3dfd0")
        self.label.bind("<ButtonPress-1>", self.command_down)
        self.label.bind("<ButtonRelease-1>", self.command_up)
        self.entry.bind("<Return>", self.on_return)
        self.entry.bind("<Escape>", lambda e: self.escape())
        self.entry.bind("<Down>", lambda e: self.move(1))
        self.entry.bind("<Up>", lambda e: self.move(-1))
        self.entry.bind("<<Modified>>", self.on_edit)
        self.entry.bind("<KeyPress>", self.before_edit)
        self.entry.bind("<<Paste>>", self.before_edit)
        self.entry.bind("<Control-a>", lambda e: (self.entry.tag_add("sel", "1.0", "end"), "break")[1])
        for window in (self.bar, self.box):
            window.bind("<Button-3>", self.open_menu)
            window.bind("<ButtonPress-1>", self.drag_start)
            window.bind("<B1-Motion>", self.drag_move)
            window.bind("<ButtonRelease-1>", self.drag_end)

        self.worker = ThreadPoolExecutor(1)  # UI Automation objects stay on the thread that made them
        self.hands = self.worker.submit(lambda: hands.Hands(
            self.safety, mark=lambda rect, label: self.later(self.task_mark, self.hands.scope_task, rect, label), covers=lambda h: h in self.windows,
            has_draft=lambda: bool(self.draft or self.composing))).result()
        self.loop = asyncio.new_event_loop()
        threading.Thread(target=self.loop.run_forever, daemon=True).start()
        self.protocol = asyncio.Lock()
        self.timing_generation = 0
        self.timing_pending = None
        self.timing_ack = None
        self.timing_attempted_agent = None
        self.timing_closed = False
        self.agent = self.make_agent(agent_factory)
        self.watcher = Watcher(self)
        self.watcher.start()
        self.watcher.ready.wait(5)
        self.place()
        self.show_window(self.bar)
        self.post({"type": "warm", "model": self.settings["model"]})
        notices = [self.settings_notice]
        if not self.watcher.registered:
            notices.append(f"단축키 {self.settings['hotkey']}를 쓸 수 없어. 입력창을 오른쪽 클릭해서 다른 걸 골라줘.")
        if any(notices):
            self.show("\n".join(filter(None, notices)))
        self.tick()

    # --- threads ---

    def make_agent(self, factory):
        """Bind callbacks to the particular agent instance, not whichever is current later."""
        origin = [None]
        agent = factory(lambda message: self.enqueue(message, origin=origin[0]), history=self.folder / "history")
        origin[0] = agent
        return agent

    def invalidate_timing(self, *, shutdown=False):
        with self.safety.lock:
            self.timing_generation += 1
            self.timing_pending = None
            self.timing_ack = None
            if shutdown:
                self.timing_closed = True

    def later(self, job, *args):
        """Runs on the Tk thread, from any thread."""
        self.jobs.put((job, args))

    def tick(self):
        self.check_ime()
        while not self.jobs.empty():
            job, args = self.jobs.get()
            try:
                job(*args)
            except Exception as e:
                print("failed:", repr(e), file=sys.stderr)
        front = user32.GetForegroundWindow()
        if front and not self.has_front(front) and hands.window_class(front) not in {"Progman", "Shell_TrayWnd"}:
            self.last_user = front
        if self.hide_at and time.monotonic() > self.hide_at and not self.pointer_on_box():
            self.hide_at = 0
            self.box.withdraw()
        self.root.after(25, self.tick)

    def post(self, message: dict, *, epoch=AT_RECEIPT, fresh=False, checked=None, binding=None):
        delivery = self.deliver(message, epoch, fresh, checked=checked, binding=binding)
        try:
            asyncio.run_coroutine_threadsafe(delivery, self.loop)
        except RuntimeError:
            delivery.close()
            raise

    async def deliver(self, message, epoch, fresh, *, checked=None, binding=None):
        # Ask may await teardown of the previous task. Never overtake it with pause/stop.
        async with self.protocol:
            agent, native = self.agent, self.hands
            if message.get("type") == "ask":
                if binding is None:
                    return
                outgoing = await self.timing_ask(message, epoch, *binding)
                if outgoing is not None:
                    capture = outgoing.get("capture")
                    capture_id = capture.get("id") if isinstance(capture, dict) else None

                    async def verify_scope():
                        # Agent.handle invokes this only after halt/disconnect. UIA objects
                        # remain on their owner; the callback never probes COM itself.
                        try:
                            if "screen" in outgoing:
                                valid = await self.initial_snapshot_valid(message["task"], epoch, binding, capture_id)
                            else:
                                valid = self.initial_ask_allowed(message["task"], epoch, binding, None)
                        except asyncio.CancelledError:
                            self.later(self.expired_capture, message["task"])
                            raise
                        if not valid:
                            self.later(self.expired_capture, message["task"])
                        return valid

                    def admission():
                        # Invoked synchronously by Agent.handle after halt/disconnect.
                        # It checks only shared safety/native lifetime state: no COM on this thread.
                        with self.safety.lock:
                            valid = self.initial_ask_allowed(message["task"], epoch, binding, capture_id)
                            if valid:
                                # This is the final synchronous admission, not the earlier preflight.
                                self.admitted_task = message["task"]
                                self.pending_editor = None
                                self.later(self.remember_ask, message["task"], outgoing["text"])
                        if not valid:
                            self.later(self.expired_capture, message["task"])
                        return valid

                    if not self.initial_ask_allowed(message["task"], epoch, binding, capture_id):
                        self.later(self.expired_capture, message["task"])
                        return
                    try:
                        await binding[0].handle(outgoing, admission=admission, verify_scope=verify_scope)
                        if self.admitted_task != message["task"]:
                            self.later(self.expired_capture, message["task"])
                    except Exception as error:
                        # Never fall back to an unchecked ask or retry after halt started.
                        print("ask delivery failed:", type(error).__name__, file=sys.stderr)
                        self.later(self.expired_capture, message["task"])
                return
            if checked is None:
                outgoing = self.for_delivery(message, epoch, fresh)
            else:
                outgoing = self.snapshot_ack(message, epoch, checked)
            if outgoing is not None:
                # Keep this delivery on the captured agent, not a later replacement.
                if agent is self.agent and native is self.hands and not self.timing_closed:
                    await agent.handle(outgoing)

    def initial_ask_allowed(self, task, epoch, binding, capture_id):
        agent, native, generation, target = binding
        with self.safety.lock:
            s = self.safety
            return bool(not self.timing_closed and self.active(task) and not self.paused and not self.resuming
                        and not self.resume_pending and not self.draft and not self.composing
                        and epoch is not None and s.receipt(task) == epoch and not s.needs_look
                        and agent is self.agent and native is self.hands and generation == self.timing_generation
                        and target == s.target and (not target or user32.GetForegroundWindow() == target)
                        and (capture_id is None or capture_id == s.capture_id))

    async def initial_snapshot_valid(self, task, epoch, binding, capture_id):
        """Recheck the exact captured roots and focused element on their COM owner."""
        if not isinstance(capture_id, str) or not capture_id or not self.initial_ask_allowed(task, epoch, binding, capture_id):
            return False
        check = None
        deadline = time.monotonic() + SNAPSHOT_ACK_TIMEOUT
        try:
            check = self.worker.submit(binding[1].run, 'look', {'_checkSnapshot': capture_id}, task, expected_epoch=epoch)
            result = await asyncio.wait_for(asyncio.wrap_future(check), timeout=max(0, deadline - time.monotonic()))
        except Exception:
            if check is not None:
                check.cancel()
            return False
        return (result == {'ok': True} and time.monotonic() <= deadline
                and self.initial_ask_allowed(task, epoch, binding, capture_id))

    async def timing_ask(self, message, epoch, agent, native, generation, target):
        """Negotiate while serialized; never retry or publish a profile on a stale binding."""
        task = message["task"]
        outgoing = dict(message)
        outgoing.pop("timingProfile", None)

        def stale():  # called under the safety lock
            return (self.timing_closed or not self.active(task) or epoch is None or epoch != self.safety.receipt(task)
                    or agent is not self.agent or native is not self.hands or generation != self.timing_generation
                    or target != self.safety.target or target and user32.GetForegroundWindow() != target)

        def abort():
            if self.active(task):
                self.later(self.expired_capture, task)
            return None

        with self.safety.lock:
            if stale():
                return abort()
        # Pure declaration on the UIA owner. Neither Tk nor the agent loop dereferences COM.
        try:
            profile = await asyncio.wait_for(asyncio.wrap_future(self.worker.submit(loaded_timing_profile, native)), TIMING_HELLO_TIMEOUT)
        except Exception:
            profile = None
        nonce = secrets.token_urlsafe(24)
        event = asyncio.Event()
        with self.safety.lock:
            if stale():
                return abort()
            pending = {"generation": generation, "agent": agent, "native": native, "nonce": nonce, "event": event,
                       "deadline": time.monotonic() + TIMING_HELLO_TIMEOUT, "ok": False}
            self.timing_pending = pending
            previous = self.timing_ack
            if previous and previous[0] == generation and previous[1] is agent and previous[2] is native:
                pending["ok"] = True
        try:
            if profile and target and not pending["ok"] and self.timing_attempted_agent is not agent:
                # handle is already on the agent loop and under protocol; no provider call.
                with self.safety.lock:
                    if stale():
                        return abort()
                    self.timing_attempted_agent = agent  # the agent accepts only one hello per instance
                async with asyncio.timeout(TIMING_HELLO_TIMEOUT):
                    await agent.handle({"type": "timing_hello", "handshakeVersion": 1, "nonce": nonce})
                    await event.wait()
        except Exception:
            pending["ok"] = False
            pass  # unsupported, malformed, late, or unavailable => untimed fallback
        finally:
            with self.safety.lock:
                if self.timing_pending is pending:
                    self.timing_pending = None
        with self.safety.lock:
            if stale():
                return abort()
            if pending["ok"] and profile and target:
                self.timing_ack = (generation, agent, native)
                outgoing["timingProfile"] = profile
            delivered = self.for_delivery(outgoing, epoch, False)
            if delivered is None:
                return abort()
            return delivered

    def snapshot_ack(self, message, epoch, capture_id):
        task = message["task"]
        s = self.safety
        denied = self.denied(message)

        def eligible():  # called with s.lock held
            return (epoch is not None and epoch == s.receipt(task) and isinstance(capture_id, str) and
                    capture_id == s.capture_id and not s.needs_look and
                    not (self.resuming or self.resume_pending or self.awaiting_look))

        with s.lock:
            if not self.active(task):
                return None
            if not eligible():
                return denied
        # Only now, after both the Tk queue and the protocol lock, ask the COM owner to
        # recheck. Use a bounded synchronous handoff: awaiting a wrapped future would
        # put the successful proof back in the event loop's ready queue. Neither Tk
        # nor the hooks wait here, and no safety lock is held during the UIA call.
        deadline = time.monotonic() + SNAPSHOT_ACK_TIMEOUT
        check = None
        try:
            check = self.worker.submit(self.hands.run, "look", {"_checkSnapshot": capture_id}, task, expected_epoch=epoch)
            result = check.result(timeout=max(0, deadline - time.monotonic()))
        except Exception:
            result = None  # worker shut down, provider unavailable, or check timed out
            if check is not None:
                check.cancel()
        with s.lock:
            if not self.active(task):
                return None
            if result == {"ok": True} and eligible() and time.monotonic() <= deadline:
                return {**denied, "ok": True}
            return denied

    def for_delivery(self, message, epoch, fresh):
        # The protocol lock can delay delivery even after the Tk callback ran.
        if message["type"] == "resume":
            task = message["task"]
            valid = self.resume_identity_at_delivery(task, epoch)
            with self.safety.lock:
                if not self.active(task) or not self.resume_pending:
                    return None
                self.resume_pending = False
                if not valid or epoch != self.safety.receipt(task):
                    self.safety.set_paused(task, True)
                    self.later(self.resume_refused, task)
                    return None
                self.external = False
                return message
        if epoch is AT_RECEIPT:
            return message
        task = message["task"]
        if fresh and message.get("ok") is True and not self.resume_identity_at_delivery(task, epoch):
            message = self.denied(message)
        with self.safety.lock:
            if not self.active(task):
                return None
            capture = message.get("capture")
            if (epoch is None or epoch != self.safety.receipt(task) or
                    capture is not None and capture.get("id") != self.safety.capture_id):
                if message["type"] == "ask":
                    self.later(self.expired_capture, task)
                    return None
                return self.denied(message, message.get("submissionDispatch"))
            screen = message.get("screen")
            if fresh:
                if (message.get("ok") is not True or not isinstance(screen, str) or not screen.strip()
                        or self.safety.target != self.pause_target or user32.GetForegroundWindow() != self.pause_target
                        or hands.pid_of(self.pause_target) != self.pause_pid
                        or self.pin_path and (message.get("targetPath") != self.pin_path
                                              or not screen.startswith(f"targetPath: {self.pin_path}\n"))
                        or not self.pin_path and not screen.startswith("app: ")):
                    return self.denied(message)
                self.awaiting_look = False
                return {key: message[key] for key in ("type", "task", "id", "ok", "screen", "targetPath", "capture") if key in message}
            return message

    def same_resume_identity(self, task):
        """COM worker only. Compare the original window and leaf focus, not a title or role."""
        identity = self.resume_identity  # set and read only on the COM worker
        if not identity or identity[0] != task:
            return False
        _, hwnd, pid, root, focus = identity
        if (self.safety.target != hwnd or user32.GetForegroundWindow() != hwnd or hands.pid_of(hwnd) != pid
                or not self.hands.same_element(self.hands.auto.ElementFromHandle(hwnd), root)):
            return False
        live = self.hands.auto.GetFocusedElement()
        return (self.hands.same_element(live, focus) and self.hands.within(live, root[0])
                and user32.GetForegroundWindow() == hwnd)

    def resume_identity_at_delivery(self, task, epoch):
        if epoch is None or epoch != self.safety.receipt(task):
            return False
        future = None
        try:
            future = self.worker.submit(self.same_resume_identity, task)
            return future.result(timeout=SNAPSHOT_ACK_TIMEOUT) is True
        except Exception:
            if future is not None:
                future.cancel()
            return False

    def resume_refused(self, task):
        if self.active(task) and self.safety.paused:
            self.paused = True  # the agent never received resume
            self.awaiting_look = False
            self.controls_for_task()
            self.work("대상을 확인하지 못했어. 원래 영역을 확인해 줘")

    @staticmethod
    def denied(message, dispatch=None):
        envelope = {"task": message["task"], "id": message["id"]}
        if message["type"] in {"approve", "reply"}:
            return dict(envelope, type="reply", rejected=True)
        result = dict(envelope, type="result", ok=False)
        if dispatch in ("claimed", "not_dispatched"):
            result["submissionDispatch"] = dispatch
        return result

    @staticmethod
    def is_submission(message):
        args = message.get("args")
        return message.get("type") == "call" and isinstance(args, dict) and "_draftToken" in args

    def admit(self, message, epoch=AT_RECEIPT):
        # Reserve once across both request kinds, before Tk can queue work or display a question.
        task, number = message.get("task"), message.get("id")
        with self.safety.lock:
            if (not self.active(task) or not self.started or type(number) is not int
                    or number in self.request_ids):
                return None
            self.request_ids.add(number)
            if epoch is AT_RECEIPT:
                epoch = self.safety.receipt(task)
            look = message["type"] == "call" and message.get("tool") == "look" and message.get("args", {}) == {}
            blocked = self.resuming or self.resume_pending or (self.awaiting_look and not look)
            if self.is_submission(message):
                self.submission_only = True
                if self.submission_request is None:
                    self.submission_request = number
                else:
                    blocked = True
            return epoch, blocked

    def enqueue(self, message, *, origin=None):
        # Agent thread: before either the Tk queue or the UIA worker queue.
        if message.get("type") == "timing_hello_ack":
            with self.safety.lock:
                pending = self.timing_pending
                if (pending and origin is pending["agent"] is self.agent and pending["native"] is self.hands
                        and pending["generation"] == self.timing_generation and not self.timing_closed
                        and time.monotonic() < pending["deadline"]
                        and message == {"type": "timing_hello_ack", "nonce": pending["nonce"], "handshakeVersion": 1,
                                        "timingProfileVersion": 1}
                        and type(message.get("timingProfileVersion")) is int and type(message.get("handshakeVersion")) is int):
                    pending["ok"] = True
                    self.loop.call_soon_threadsafe(pending["event"].set)
            return
        if origin is not None and origin is not self.agent:
            return
        if message["type"] in {"call", "approve"}:
            admission = self.admit(message)
            if admission is not None:
                self.later(self.dispatch_request, message, *admission)
        else:
            if (message["type"] == "progress" and message.get("text") in SUBMISSION_PROGRESS
                    or message["type"] == "done" and self.submission_state(message)):
                self.fence_submission_output(message.get("task"))
            self.later(self.receive, message)

    # --- what the hooks ask, from their own thread ---

    def has_front(self, front=None) -> bool:
        return hands.pid_of(front or user32.GetForegroundWindow()) == os.getpid()

    def is_target(self, hwnd) -> bool:
        target = self.safety.target
        if not target:
            return False
        shared = hands.window_class(target) == "ApplicationFrameWindow"
        return user32.GetAncestor(hwnd, 3) == target or (not shared and hands.pid_of(hwnd) == hands.pid_of(target))

    def target_in_front(self) -> bool:
        return self.is_target(user32.GetForegroundWindow())

    # --- windows ---

    def bubble(self, focus: bool) -> tk.Toplevel:
        window = tk.Toplevel(self.root, bg=PAPER, highlightthickness=1, highlightbackground="#e6ddd5")
        window.withdraw()
        window.overrideredirect(True)
        window.attributes("-topmost", True)
        window.update_idletasks()
        style(window, clicks=True, focus=focus)
        self.windows.add(hwnd_of(window))
        return window

    def show_window(self, window):
        window.deiconify()
        window.lift()

    def scaled(self, points: int) -> int:
        return round(points * self.root.winfo_fpixels("1i") / 96)

    def place(self):
        """The right top corner of the bar; the box goes below it, or above when there is no room."""
        width, screen_w, screen_h = self.scaled(WIDTH), self.root.winfo_screenwidth(), self.root.winfo_screenheight()
        right, top = self.drag_place or self.settings["place"] or (screen_w - self.scaled(16), self.scaled(16))
        # Kept in reach, also after a monitor was unplugged.
        left_edge, top_edge = self.root.winfo_vrootx(), self.root.winfo_vrooty()
        right = min(max(right, left_edge + width), left_edge + max(screen_w, self.root.winfo_vrootwidth()))
        lines = min(5, max(1, (self.entry.count("1.0", "end", "displaylines") or (1,))[0]))
        self.entry.configure(height=lines)
        height = self.scaled(36) + self.scope.winfo_reqheight() + lines * self.scaled(22)
        top = min(max(top, top_edge), top_edge + max(screen_h, self.root.winfo_vrootheight()) - height)
        self.bar.geometry(f"{width}x{height}+{right - width}+{top}")
        rows = min(20, max(1, (self.label.count("1.0", "end", "displaylines") or (1,))[0]))
        header = self.controls.winfo_reqheight() + 10 if self.busy else 0
        below = top + height + self.scaled(8)
        box = min(self.scaled(28) + rows * self.scaled(24) + header, max(screen_h - below, top - self.scaled(8)))
        self.box.geometry(f"{width}x{box}+{right - width}+{below if below + box <= screen_h else top - box - self.scaled(8)}")

    def pointer_on_box(self) -> bool:
        x, y = self.root.winfo_pointerxy()
        return self.box.winfo_x() <= x < self.box.winfo_x() + self.box.winfo_width() and self.box.winfo_y() <= y < self.box.winfo_y() + self.box.winfo_height()

    def write(self, text: str, status: str = ""):
        self.label.configure(state="normal")
        self.label.delete("1.0", "end")
        self.label.insert("1.0", "\n".join(t for t in (text, status and status + "…") if t))
        self.label.configure(state="disabled")
        if not status and not self.answering:
            self.label.see("1.0")
        else:
            self.label.see("end")
        self.show_window(self.box)
        self.box.update_idletasks()
        self.place()

    def show(self, text: str):
        self.invalidate_list()
        self.model_answer = self.model_status = False
        self.answering, self.answer, self.listing = False, text, ""
        self.write(text)
        self.hide_at = 0 if self.busy else time.monotonic() + min(40, max(5, len(text) / 12))

    def work(self, status: str, *, model=False):
        self.model_status = model
        self.answering, self.hide_at, self.status = False, 0, status
        if not self.listing:
            self.write(self.answer, status)

    def toggle(self):
        self.safety.input_seen()
        if self.check_ime():
            return
        if self.bar.winfo_viewable() and self.has_front():
            if self.rows:
                self.dismissed = self.draft
                self.unlist()
            self.bar.withdraw()
            self.give_back()
        else:
            self.open_bar()

    def open_bar(self):
        if self.busy:
            self.pause(self.task)
        self.show_window(self.bar)
        hands.bring_to_front(hwnd_of(self.bar))
        self.entry.focus_force()

    def give_back(self):
        """The keyboard goes back to the app the user was in."""
        if not self.draft and not self.check_ime() and self.last_user and user32.IsWindow(self.last_user):
            hands.bring_to_front(self.last_user)

    def drag_start(self, event):
        self.drag = None if event.widget in (self.entry, self.scope, self.scroll) or isinstance(event.widget, tk.Button) else (event.x_root, event.y_root, self.bar.winfo_x() + self.bar.winfo_width(), self.bar.winfo_y())
        self.drag_place = None

    def drag_move(self, event):
        if self.drag:
            x, y, right, top = self.drag
            self.drag_place = [right + event.x_root - x, top + event.y_root - y]
            self.place()

    def drag_end(self, _):
        if self.drag:
            place = self.drag_place
            self.drag = self.drag_place = None
            if place is not None:
                self.set("place", place)
                self.place()

    def task_mark(self, task, rect, label):
        if self.active(task) and self.safety.allows(task):
            self.add_mark(rect, label)

    def add_mark(self, rect, label, highlight=False):
        if self.approval is not None:
            return
        pad, clear = 10, "#010203"
        left, top, right, bottom = rect[0] - pad, rect[1] - pad, rect[2] + pad, rect[3] + pad
        window = tk.Toplevel(self.root, bg=clear)
        window.overrideredirect(True)
        window.attributes("-topmost", True, "-transparentcolor", clear)
        width, height = max(right - left, self.scaled(220) if label else 0), bottom - top + (self.scaled(30) if label else 0)
        canvas = tk.Canvas(window, width=width, height=height, bg=clear, highlightthickness=0)
        canvas.pack()
        if highlight:
            canvas.create_rectangle(pad + 2, pad + 2, right - left - pad - 2, bottom - top - pad - 2, outline="#ff5a36", width=3)
        else:
            canvas.create_oval(3, 3, right - left - 3, bottom - top - 3, outline="#ff5a36", width=4)
        if label:
            text = canvas.create_text(8, bottom - top + self.scaled(14), text=label, anchor="w", fill="white", font=(FONT, 11, "bold"))
            box = canvas.bbox(text)
            canvas.tag_lower(canvas.create_rectangle(box[0] - 6, box[1] - 2, box[2] + 6, box[3] + 2, fill="#ff5a36", outline=""), text)
        window.geometry(f"{width}x{height}+{left}+{top}")
        window.update_idletasks()
        style(window, clicks=False, focus=False)
        self.marks.append(window)
        self.root.after(950 if highlight else 30_000, lambda: self.clear_marks(window))

    def clear_marks(self, only=None):
        for window in [w for w in self.marks if only in {None, w}]:
            self.marks.remove(window)
            window.destroy()

    # --- chat ---

    def active(self, task):
        return self.busy and self.task == task

    def controls_for_task(self):
        task, number = self.task, self.approval
        for button in self.actions.winfo_children():
            button.destroy()
        if not self.busy:
            self.controls.pack_forget()
            self.scroll.pack_forget()
            return
        if not self.controls.winfo_manager():
            self.controls.pack(before=self.label, fill="x", padx=16, pady=(10, 0))
            self.scroll.pack(before=self.label, side="right", fill="y", pady=10)
        self.path.configure(text=self.breadcrumb)
        stage = self.progress or "요청 준비 중"
        if self.paused:
            stage = ("이어서 할 수 없어 · 중지 후 다시 요청해 줘" if not self.can_resume else
                     WAITING if self.external or self.draft or self.composing else "일시 정지됨")
        elif number is not None:
            stage = "승인 대기 중"
        self.stage.configure(text=stage)

        def action(text, command, accent=False, enabled=True):
            tk.Button(self.actions, text=text, command=command, bg="#f3dfd0" if accent else PAPER, fg=ACCENT if accent else INK,
                      relief="flat", activebackground="#f3dfd0", font=(FONT, 9), bd=0, padx=5, takefocus=False,
                      state="normal" if enabled else "disabled").pack(side="left")

        if number is not None:
            if self.preview:
                action("접기" if self.expanded else "전체 보기", lambda: self.toggle_preview(task, number))
            action("승인", lambda: self.reply(task, number, True), True)
            action("거절", lambda: self.reply(task, number, False))
        if self.paused:
            action("이어서 하기", lambda: self.resume(task), True,
                   enabled=self.can_resume and self.started and not self.resuming and not self.resume_pending)
        else:
            action("일시 정지", lambda: self.pause(task))
        action("중지", lambda: self.stop(task))
        self.box.update_idletasks()
        self.place()

    def check_ime(self):
        # Query only the length, never copy or commit the Korean composition.
        imm = self.imm
        hwnd = wintypes.HWND(self.entry.winfo_id())
        context = wintypes.HANDLE(imm.ImmGetContext(hwnd))
        if context:
            try:
                active = imm.ImmGetCompositionStringW(context, 8, None, 0) > 0
            finally:
                imm.ImmReleaseContext(hwnd, context)
            if active != self.composing:
                self.composing = active
                if self.busy and active:
                    self.pause(self.task, writing=True)
                elif self.paused:
                    self.controls_for_task()
        return self.composing

    def before_edit(self, event):
        if self.busy and (event.type == tk.EventType.VirtualEvent or event.char or event.keycode in (0x15, 0xE5, 0xE7)):
            self.pause(self.task, writing=True)
            self.stage.configure(text=WAITING)

    def on_edit(self, _=None):
        modified = self.entry.edit_modified()
        self.entry.edit_modified(False)
        draft = self.entry.get("1.0", "end-1c")
        if modified or draft != self.draft:
            self.edit_generation += 1
            self.command_press = None
        if draft != self.draft:
            self.dismissed = None
            self.draft = draft
            if self.busy:
                if draft:
                    self.pause(self.task, writing=True)
                elif self.paused:
                    self.controls_for_task()
            else:
                self.suggest()
        self.hint.place_forget() if self.entry.get("1.0", "end-1c") else self.hint.place(x=17, y=12)
        self.place()

    def on_return(self, event):
        if self.check_ime():
            return "break"
        if event.state & 1:
            return None  # Shift: a line break
        if self.busy:
            return "break"  # never turn an in-progress draft into a reply or a new request
        raw = self.entry.get("1.0", "end-1c")
        text = raw.strip()
        if not text:
            return "break"
        if matching(text) is not None:
            if self.dismissed == raw:
                return "break"
            if self.explicit_pick and self.current_list(raw) and self.picked is not None:
                self.queue_command(self.rows[self.picked], raw, selected=True)
            elif text in COMMANDS:
                self.queue_command(text, raw)
            return "break"
        self.send(raw, from_editor=True)
        return "break"

    def current_list(self, raw):
        return (not self.busy and self.approval is None and bool(self.listing and self.rows) and self.rows == matching(raw)
                and self.list_draft == raw == self.draft == self.entry.get('1.0', 'end-1c') and self.dismissed != raw
                and self.box.winfo_viewable() and self.bar.winfo_viewable())

    def command_row(self, event):
        # Text.index clamps clicks in the padding to the nearest line (possibly /종료).
        index = self.label.index(f"@{event.x},{event.y}")
        line = self.label.dlineinfo(index)
        if not line or not (line[0] <= event.x < line[0] + line[2] and line[1] <= event.y < line[1] + line[3]):
            return None
        row = int(index.split('.')[0]) - 1
        return row if 0 <= row < len(self.rows) else None

    def command_down(self, event):
        self.command_press = None
        if self.current_list(self.draft) and not self.check_ime():
            row = self.command_row(event)
            if row is not None:
                self.command_press = (self.list_generation, self.edit_generation, row)
                return "break"

    def command_up(self, event):
        pressed, self.command_press = self.command_press, None
        if pressed and self.current_list(self.draft) and not self.check_ime():
            row = self.command_row(event)
            if row is not None and pressed == (self.list_generation, self.edit_generation, row):
                self.pick(row)
                self.queue_command(self.rows[row], self.draft, selected=True)
            return "break"

    def queue_command(self, name, raw, selected=False):
        if self.dismissed == raw:
            return
        task, edit, listing = self.task, self.edit_generation, self.list_generation
        visible = bool(self.current_list(raw))

        def commit():
            if (self.dismissed == raw or task != self.task or edit != self.edit_generation or listing != self.list_generation
                    or self.busy or self.approval is not None or self.check_ime()
                    or self.entry.get('1.0', 'end-1c') != raw or self.entry.edit_modified()):
                return
            if (visible or selected) and not self.current_list(raw):
                return
            if selected and (self.picked is None or self.rows[self.picked] != name):
                return
            self.clear_editor()
            self.run_command(name)

        self.root.after(10, commit)

    def clear_editor(self):
        self.unlist()
        self.entry.delete('1.0', 'end')
        self.entry.edit_modified(False)
        self.edit_generation += 1
        self.draft, self.dismissed = '', None
        self.hint.place(x=17, y=12)
        self.place()

    # Commands are handled here, so they cost nothing.

    def commands(self, found: list[str]) -> str:
        """All of them when none matches: a Korean letter that is still being typed matches nothing."""
        return "\n".join(f"{name}  {COMMANDS[name]}{' ✓' if MODEL_COMMANDS.get(name) == self.settings['model'] else ''}" for name in found or COMMANDS)

    def suggest(self):
        if self.dismissed == self.draft or self.busy:
            return
        found = matching(self.draft)
        if self.approval is None and found is not None:
            self.list_generation += 1
            self.list_draft = self.draft
            self.listing, self.hide_at = self.commands(found), 0
            self.write(self.listing)
            self.rows = found or list(COMMANDS)
            self.pick(0 if found else None, explicit=False)
        else:
            self.unlist()

    def pick(self, row: int | None, *, explicit=True):
        self.list_generation += 1
        self.explicit_pick = explicit
        self.picked = row
        self.label.tag_remove("picked", "1.0", "end")
        if row is not None:
            self.label.tag_add("picked", f"{row + 1}.0", f"{row + 2}.0")
        self.label.see(f"{(row or 0) + 1}.0")

    def move(self, step: int):
        """The arrow keys go through the list, around its ends. Without one, through the sent messages."""
        if self.busy or self.check_ime():
            return None
        if not (self.listing and self.rows):
            self.suggest()  # an answer may have taken its place
        if self.dismissed == self.draft:
            return None
        if not (self.listing and self.rows):
            return self.recall(step)
        self.pick((0 if step > 0 else len(self.rows) - 1) if self.picked is None else (self.picked + step) % len(self.rows))
        return "break"

    def recall(self, step: int):
        """The message sent before (-1) or after (1) the one in the field. The cursor moves in a text the user wrote or changed."""
        text = self.entry.get("1.0", "end-1c")
        if self.recalled is not None and self.sent[self.recalled] == text:
            at = max(0, self.recalled + step)
            self.recalled = at if at < len(self.sent) else None
        elif not text and step < 0 and self.sent:
            self.recalled = len(self.sent) - 1
        else:
            return None
        self.entry.delete("1.0", "end")
        self.entry.insert("1.0", "" if self.recalled is None else self.sent[self.recalled])
        self.entry.see("insert")
        return "break"

    def invalidate_list(self):
        self.list_generation += 1
        self.rows, self.picked, self.list_draft, self.command_press = [], None, None, None
        self.explicit_pick = False

    def unlist(self):
        self.invalidate_list()
        if self.listing:
            self.listing = ""
            if self.busy:
                self.write(self.answer, "" if self.answering else self.status)
            else:
                self.hide_at = 0
                self.box.withdraw()

    def note(self, text: str, seconds: float):
        """In place of the answer for a moment, but never of a question."""
        if self.approval is None:
            self.invalidate_list()
            self.listing, self.rows = text, []
            self.write(text)
            if self.busy:
                self.root.after(round(seconds * 1000), lambda: self.unlist() if self.listing == text else None)
            else:
                self.hide_at = time.monotonic() + seconds

    def run_command(self, name: str):
        if name in MODEL_COMMANDS:
            if self.set("model", MODEL_COMMANDS[name]):
                self.note(f"이제 {MODELS[MODEL_COMMANDS[name]]} 모델을 써.", 3)
        elif name == "/다시":
            if self.answer and not self.busy:
                self.show(self.answer)
        else:
            {"/설정": self.open_menu, "/기록": self.open_history, "/새대화": self.new_chat, "/위치": self.reset_place, "/종료": self.quit}[name]()

    def remember_ask(self, task, text):
        if self.admitted_task != task:
            return
        recalled = core.mask(text)
        if self.sent[-1:] != [recalled]:
            self.sent.append(recalled)
            self.recalled = None

    def restore_editor(self, task):
        pending = self.pending_editor
        if not pending or pending[0] != task:
            return
        self.pending_editor = None
        _, edit, raw, caret, selection, scroll = pending
        if (task != self.task or self.admitted_task == task or self.edit_generation != edit
                or self.entry.edit_modified() or self.entry.get('1.0', 'end-1c') or self.check_ime()):
            return
        self.entry.insert('1.0', raw)
        self.entry.edit_modified(False)
        self.edit_generation += 1
        self.draft = raw
        if selection:
            self.entry.tag_add('sel', *selection)
        self.entry.mark_set('insert', caret)
        self.hint.place_forget()
        self.place()
        self.entry.yview_moveto(scroll)

    def send(self, text: str, *, from_editor=False):
        if self.busy or (self.draft and not from_editor) or self.check_ime():
            return
        if from_editor and text != self.entry.get('1.0', 'end-1c'):
            return
        found = matching(text)
        if found is not None:
            if text in found:
                self.queue_command(text, text if from_editor else '')
                return
            if self.approval is None:
                self.note(("" if found else f"{text} 명령은 없어.\n\n") + self.commands(found), 12)
                return
        self.answer = ""
        self.model_answer = self.model_status = False
        self.clear_marks()
        self.safety.block()  # the old task must not act any more, whatever agent.py does
        self.task += 1
        task, window, settings = self.task, self.last_user, dict(self.settings)
        self.pending_editor = None
        if from_editor:
            caret = self.entry.index('insert')
            selection = tuple(map(str, self.entry.tag_ranges('sel')))
            scroll = self.entry.yview()[0]
            self.clear_editor()
            self.pending_editor = (task, self.edit_generation, text, caret, selection, scroll)
        agent, native = self.agent, self.hands
        with self.safety.lock:
            generation = self.timing_generation
        focused = self.focus_only.get()
        self.paused = self.external = self.started = self.resuming = False
        self.request_ids = set()
        self.awaiting_look = self.resume_pending = False
        self.pin_path = ""
        self.can_resume = False
        self.submission_request = self.terminal_submission = None
        self.submission_claimed = False
        self.submission_checkpoint = ""
        plain = core.plain(text)
        self.submission_only = bool(SEND_REQUEST.search(plain) or (self.submission_only and SEND_FOLLOW_UP.search(plain)))
        self.progress, self.breadcrumb = "", "대상 › " + ("선택 영역" if focused else "현재 창")
        self.safety.begin(task)
        self.busy, self.menu_wanted = True, False
        self.scope.configure(state="disabled")
        self.controls_for_task()
        self.work("대상 확인 중")
        epoch = self.safety.receipt(task)
        if not self.watcher.ready.is_set() or not all(self.watcher.hooks):
            return self.capture_failed(task, "입력 보호를 불러오지 못했어. 앱을 다시 시작해 줘.")
        if window and user32.IsWindow(window):
            try:
                if not hands.bring_to_front(window, lambda: self.safety.check(task)):
                    return self.capture_failed(task)
            except hands.Failure:
                return self.capture_failed(task)

        def prepare():
            ask = {"type": "ask", "task": task, "text": text, "approval": settings["mode"], "model": settings["model"],
                   "capabilities": list(CAPABILITIES), "focusOnly": focused}
            try:
                self.safety.check(task)
                self.resume_identity = None
                app = scoped_app(window) if focused else hands.app_of(window)
                if self.agent is not agent or self.hands is not native or generation != self.timing_generation:
                    raise ValueError
                native.begin_task(task, app, focus_only=focused, game=settings["model"] == "game")
                self.safety.check(task)
                if focused:
                    path, frame = native.target_path, native.target_frame
                    if not path or not frame:
                        raise ValueError
                    ask["targetPath"] = path
                    crumb = "대상 › " + path.replace("Focus / ", "선택 영역 › ")
                else:
                    ask.update(app="", window="", targetPath="")
                    crumb, frame = "대상 › 창 없음", None
                    if app:
                        ask.update(app=app.name, window=hands.title(app.hwnd))
                        crumb = core.clean(core.mask(f"대상 › {app.name} › {ask['window']}"), 38)
                        frame = hands.frame(app.hwnd)
                identity = None
                if focused or app and not hands.is_private(app.name + app.exe):
                    result = native.run("look", {}, task, expected_epoch=epoch)
                    if focused and (result.get("targetPath") != ask["targetPath"] or not result.get("screen", "").startswith(f"targetPath: {ask['targetPath']}\n")):
                        raise ValueError
                    if result.get("ok") and result.get("screen"):
                        ask["screen"] = result["screen"]
                        if "capture" in result:
                            ask["capture"] = result["capture"]
                        # Retain the exact COM identities from the original capture, not a later
                        # focus at pause time. Missing identity permits reading but not resuming.
                        snapshot = native._snapshot
                        if snapshot and snapshot.task == task and snapshot.focus and snapshot.roots:
                            hwnd, root, key = snapshot.roots[0]
                            if hwnd == snapshot.foreground and hwnd == snapshot.app.hwnd:
                                identity = task, hwnd, snapshot.app.pid, (root, key), snapshot.focus
                    else:
                        raise ValueError
                self.resume_identity = identity
                self.later(begin, ask, crumb, frame, identity is not None, self.safety.target)
            except Exception:
                self.later(self.capture_failed, task)

        def begin(ask, crumb, frame, can_resume, target):
            if not self.active(task):
                return
            if (epoch is None or self.safety.receipt(task) != epoch or target != self.safety.target
                    or agent is not self.agent or native is not self.hands or generation != self.timing_generation):
                return self.capture_failed(task)
            self.pin_path = ask["targetPath"]
            self.can_resume = can_resume
            self.started, self.breadcrumb = True, crumb
            try:
                self.post(ask, epoch=epoch, binding=(agent, native, generation, target))
            except RuntimeError:
                return self.expired_capture(task)
            self.progress = "요청 전달 중"
            self.controls_for_task()
            self.work("생각 중")
            if frame and frame[2] > frame[0] and frame[3] > frame[1]:
                self.add_mark(frame, "", highlight=True)

        try:
            self.worker.submit(prepare)
        except RuntimeError:
            self.capture_failed(task)

    def capture_failed(self, task, reason="대상을 확인하지 못해 멈췄어. 범위를 넓히거나 화면을 공유하지 않았어."):
        if self.active(task) and not self.started and self.admitted_task != task:
            self.finish(return_focus=False)
            self.show(reason)

    def expired_capture(self, task):
        with self.safety.lock:
            if not self.active(task) or self.admitted_task == task:
                return
            self.safety.block(task)
            self.started = False
        self.capture_failed(task)

    def pause(self, task, external=False, writing=False):
        if not self.active(task):
            return
        if writing:
            self.safety.set_draft(task, True)
        with self.safety.lock:
            if not self.safety.set_paused(task, True):
                return
            pending = self.resume_pending
            self.resume_pending = False
        self.external |= external
        if not self.paused:
            self.pause_target = self.safety.target
            self.pause_pid = hands.pid_of(self.pause_target) if self.pause_target else None
            self.paused = True
            self.clear_approval()
            self.clear_marks()
            if self.started and not pending:
                self.post({"type": "pause", "task": task})
            self.work("원래 창과 초점을 확인할 수 없어. 중지한 뒤 다시 요청해 줘" if not self.can_resume else
                      "작성을 마치고 원래 창으로 돌아가 ‘이어서 하기’를 눌러 줘" if writing or external else
                      "원래 창에서 ‘이어서 하기’를 눌러 줘")
        self.controls_for_task()

    def resume(self, task):
        if not self.active(task) or not self.paused or not self.started or self.resuming or self.resume_pending:
            return
        if not self.can_resume:
            return self.work("원래 창과 초점을 확인할 수 없어. 중지한 뒤 다시 요청해 줘")
        serial, epoch, target = self.typing_serial, self.safety.epoch, self.pause_target

        def same_target():
            return (target and self.safety.target == target and user32.GetForegroundWindow() == target
                    and self.pause_pid and hands.pid_of(target) == self.pause_pid)

        def safe():
            return (self.active(task) and self.paused and not self.check_ime() and not self.draft
                    and not self.entry.get("1.0", "end-1c") and not self.safety.menu_open
                    and same_target()
                    and serial == self.typing_serial and epoch == self.safety.epoch)

        def checked(blocked):
            if not self.active(task) or not self.paused:
                return
            if blocked or not safe():
                self.work("작성한 내용을 정리하고 원래 창의 입력란 밖을 클릭한 뒤 이어서 하기")
                return
            with self.safety.lock:
                if serial != self.typing_serial or epoch != self.safety.epoch:
                    return
                self.resuming = True
                self.safety.set_draft(task, False)
                if not self.safety.set_paused(task, False):
                    self.resuming = False
                    return
                revision = self.safety.receipt(task)
            self.work("대상 다시 확인 중")
            self.worker.submit(refresh, revision)

        def refresh(revision):
            try:
                valid = self.same_resume_identity(task)
                if valid:
                    result = self.hands.run("look", {}, task, expected_epoch=revision, resume_hwnd=target)
                    valid = result.get("ok") and result.get("screen") and self.matches_resume_capture(task)
            except Exception:
                valid = False
            self.later(refreshed, revision, bool(valid))

        def refreshed(revision, valid):
            if not self.active(task) or not self.resuming:
                return
            if (not valid or revision is None or revision != self.safety.receipt(task) or self.check_ime()
                    or self.entry.get("1.0", "end-1c") or not same_target()):
                self.safety.set_paused(task, True)
                self.resuming = False
                self.work("대상을 확인하지 못했어. 원래 영역을 확인해 줘")
                return
            with self.safety.lock:
                if revision != self.safety.receipt(task):
                    self.safety.set_paused(task, True)
                    self.resuming = False
                    return
                # A local observation validates the pin, not the agent's view of the page.
                self.safety.retire_capture()
                self.safety.needs_look = self.awaiting_look = self.resume_pending = True
                self.paused = self.resuming = False
            self.post({"type": "resume", "task": task}, epoch=revision)
            self.controls_for_task()
            self.work("최신 화면 확인 중")

        def probe():
            self.later(checked, self.hands.external_draft(task))

        if not safe() or self.external and time.monotonic() - self.typed_at < 0.7:
            checked(True)
        elif self.external:
            self.worker.submit(probe)
        else:
            checked(False)

    def clear_approval(self):
        if self.approval is not None:
            self.answer = ""
        self.approval = self.approval_epoch = None
        self.preview, self.expanded = "", False

    def toggle_preview(self, task, number):
        if self.active(task) and number == self.approval:
            self.expanded = not self.expanded
            self.controls_for_task()
            self.write(self.answer + ("\n\n전체 내용\n" + self.preview if self.expanded else ""))

    def reply(self, task, number, accept):
        if not self.active(task) or number != self.approval or number is None:
            return
        if accept and (self.check_ime() or self.draft or self.entry.get("1.0", "end-1c") or
                       self.approval_epoch is None or self.safety.receipt(task) != self.approval_epoch):
            return self.pause(task)
        epoch = self.approval_epoch
        self.clear_approval()
        self.post({"type": "reply", "id": number, "task": task, **({"text": "네"} if accept else {"rejected": True})}, epoch=epoch)
        self.controls_for_task()
        self.work("승인했어" if accept else "거절했어")

    def finish(self, *, return_focus=True):
        self.safety.block()
        task = self.task
        self.clear_approval()
        self.busy = self.answering = self.menu_wanted = self.paused = self.started = self.resuming = False
        self.scope.configure(state="normal")
        self.controls_for_task()
        self.restore_editor(task)
        if (return_focus and self.admitted_task == task and not self.safety.paused
                and not self.safety.draft and not self.draft and not self.composing):
            self.worker.submit(lambda: self.hands.return_to_user(task))

    def hook_escape(self, task, approval):
        if self.active(task):
            if approval is None:
                self.stop(task)
            elif approval == self.approval:
                self.escape()

    def outcome(self, text):
        with self.safety.lock:
            state = self.submission_checkpoint
            if self.submission_claimed and state not in ("message_observed", "reply_observed"):
                state = "attempted_unconfirmed"
            elif self.submission_request is not None and not self.submission_claimed:
                state = "not_dispatched"
            label = SUBMISSION_LABELS.get(state)
            return f"{label}\n{text}" if label else text

    @staticmethod
    def submission_state(message):
        state = message.get("submission")
        return state if (type(message.get("submission_task")) is int and message["submission_task"] == message.get("task")
                         and isinstance(state, str) and state in SUBMISSION_LABELS) else None

    def checkpoint(self, message):
        state = self.submission_state(message)
        if state is None:
            return False
        self.submission_only = True
        observed = ("message_observed", "reply_observed")
        if self.submission_checkpoint not in observed or state == "reply_observed":
            self.submission_checkpoint = state
        return True

    def submission_started(self, task):
        if self.active(task) and not self.paused and self.approval is None:
            self.progress = SUBMISSION_LABELS["attempted_unconfirmed"]
            self.stage.configure(text=self.progress)

    def fence_submission_output(self, task):
        # May be called on the agent thread before any queued delta reaches Tk.
        with self.safety.lock:
            if self.active(task):
                self.submission_only = True

    def discard_model_answer(self):
        # Tk thread: avoid replaying text already rendered before a task was
        # identifiable as a submission. Do not clear an approval or its preview.
        if self.model_answer or self.model_status:
            if self.model_answer:
                self.answer = ""
            self.model_answer = False
            self.work("전송 결과 확인 중")

    def stop(self, task):
        if self.active(task):
            self.safety.set_paused(task, True)
            self.finish()
            self.clear_marks()
            self.terminal_submission = (task, "멈췄어.")
            self.show(self.outcome("멈췄어."))
            self.post({"type": "stop", "task": task})
            self.task += 1

    def escape(self):
        self.list_generation += 1
        if self.approval is not None:
            self.reply(self.task, self.approval, False)
        elif self.busy:
            self.stop(self.task)
        elif self.listing or self.rows:
            self.dismissed = self.entry.get('1.0', 'end-1c')
            self.unlist()
        elif self.marks or self.box.winfo_viewable():
            self.clear_marks()
            self.box.withdraw()
        else:
            self.bar.withdraw()
            self.give_back()

    def receive(self, m: dict, epoch=AT_RECEIPT):
        if m.get("task") != self.task or not self.busy:
            terminal = self.terminal_submission
            if (not self.busy and m.get("type") == "done" and terminal is not None and m.get("task") == terminal[0]
                    and self.checkpoint(m)):
                self.terminal_submission = None
                self.show(self.outcome(terminal[1]))
            return
        kind, text = m["type"], m.get("text") or ""
        if kind in {"call", "approve"}:
            admission = self.admit(m, epoch)
            if admission is not None:
                self.dispatch_request(m, *admission)
            return
        if kind == "progress":
            stage = SUBMISSION_PROGRESS.get(text)
            if stage:
                self.fence_submission_output(self.task)
                self.discard_model_answer()
            if stage and not self.submission_claimed:
                return  # the agent's intention/observation must not imply a local claim
            if self.submission_only and not stage and text != "초안 입력":
                return
            if stage in ("message_observed", "reply_observed") and self.submission_checkpoint != "reply_observed":
                self.submission_checkpoint = stage
            if stage and self.submission_checkpoint in ("message_observed", "reply_observed"):
                stage = self.submission_checkpoint
            self.progress = SUBMISSION_LABELS[stage] if stage else core.mask(text)
            if not self.paused and self.approval is None:
                self.stage.configure(text=self.progress)
            return
        if self.submission_only and kind in {"delta", "status"}:
            self.discard_model_answer()
            return
        if (self.paused or self.approval is not None) and kind in {"delta", "status"}:
            return  # nothing may replace or extend a question the user is about to answer
        if kind == "delta":
            if self.answering:
                self.answer += text
                if not self.listing:
                    self.write(self.answer)
            elif text.strip("\n"):
                self.show(text)
                self.model_answer = True
                self.answering = True
        elif kind == "status":
            self.work(text, model=True)
        elif kind == "usage":
            self.usage = text
        elif kind == "error":
            self.finish()
            detail = "오류로 멈췄어."
            if not self.submission_only:
                detail += " " + core.mask(m.get("message") or "알 수 없는 오류")
            self.terminal_submission = (self.task, detail)
            self.show(self.outcome(detail))
        elif kind == "done":
            task, wanted = self.task, self.menu_wanted and not self.paused
            self.checkpoint(m)
            answer = ("최신 화면을 확인하지 못해 멈췄어." if self.awaiting_look else
                      "멈췄어." if self.paused or self.approval is not None else
                      "작업 종료" if self.submission_only else self.answer)
            self.finish()
            self.show(self.outcome(answer or ("작업 종료" if self.submission_claimed or self.submission_checkpoint else "끝났어.")))
            if wanted:
                self.root.after(200, lambda: self.open_menu() if task == self.task and not self.busy and not self.draft and not self.check_ime() else None)

    def dispatch_request(self, m, epoch, blocked):
        if not self.active(m.get("task")):
            return
        if self.is_submission(m):
            self.discard_model_answer()
        if blocked:
            return self.post(self.denied(m, "not_dispatched" if self.is_submission(m) else None))
        if m["type"] == "call":
            return self.run_call(m, epoch)
        if (self.paused or self.awaiting_look or self.approval is not None or epoch is None or epoch != self.safety.receipt(self.task)
                or self.check_ime() or self.draft or self.entry.get("1.0", "end-1c")):
            return self.post(self.denied(m))
        self.approval, self.approval_epoch = m["id"], epoch
        self.clear_marks()
        target = core.mask(m.get("target") or "")
        self.preview = core.mask(m.get("preview") or "")
        question = core.mask(m.get("text") or "")
        if self.preview:
            question = question.removesuffix(f"\n---\n{self.preview}\n---")
            question += "\n\n미리보기 · " + self.preview[:96] + ("…" if len(self.preview) > 96 else "")
        self.controls_for_task()
        self.show((f"대상 · {target}\n" if target else "") + question)

    def run_call(self, m, epoch):
        task, number, tool, args = self.task, m["id"], m["tool"], m.get("args", {})
        sending = self.is_submission(m)
        fresh = tool == "look" and args == {} and self.awaiting_look
        check = not sending and tool == "look" and isinstance(args, dict) and "_checkSnapshot" in args

        def reply(result):
            if self.active(task):
                if epoch is None or self.safety.receipt(task) != epoch:
                    return self.post(self.denied(m, result.get("submissionDispatch")))
                if self.pin_path:
                    result = {k: v for k, v in result.items() if k != "image"}
                if check:
                    capture_id = args["_checkSnapshot"]
                    if result == {"ok": True} and isinstance(capture_id, str):
                        # The early check can veto; only the protocol-boundary check can grant.
                        self.post(self.denied(m), epoch=epoch, checked=capture_id)
                    else:
                        self.post(self.denied(m), epoch=epoch)
                else:
                    self.post({**result, "type": "result", "id": number, "task": task}, epoch=epoch, fresh=fresh)

        if not isinstance(args, dict):
            return reply({"ok": False})
        if sending:
            if not hands.submission_open(args.get("_submitBeforeMs")):
                return reply(self.denied(m, "not_dispatched"))
        if tool == "own" and not sending:
            if epoch is None or self.safety.receipt(task) != epoch or self.focus_only.get():
                return reply({"ok": False, "text": "Request expired or outside scope."})
            self.safety.retire_capture()
            try:
                result = self.own(args.get("do"), args.get("confirmed") is True)
            except Exception:
                result = {"ok": False, "text": "The local operation could not be verified. Check the settings menu."}
            return reply(result)

        claimed_here = False

        def claim():  # Hands calls this with Safety.lock held, after its deadline and epoch checks.
            nonlocal claimed_here
            if not self.active(task) or self.submission_request != number or self.submission_claimed:
                return False
            claimed_here = self.submission_claimed = True
            self.later(self.submission_started, task)
            return True

        def work():
            try:
                if not self.active(task):
                    return
                options = {"resume_hwnd": self.pause_target} if fresh else {}
                if sending:
                    if not hands.submission_open(args.get("_submitBeforeMs")):
                        self.later(reply, self.denied(m, "not_dispatched"))
                        return
                    options["claim_submission"] = claim
                if fresh and not self.same_resume_identity(task):
                    result = {"ok": False}
                else:
                    result = self.hands.run(tool, args, task, expected_epoch=epoch, **options)
                    if fresh and result.get("ok") and not self.matches_resume_capture(task):
                        result = {"ok": False}
            except Exception as e:
                print("tool failed:", tool, repr(e), file=sys.stderr)
                result = {"ok": False, "text": f"This did not work ({type(e).__name__}). Call look before going on."}
                if claimed_here:
                    result["submissionDispatch"] = "claimed"
            self.later(reply, result)

        self.worker.submit(work)

    def matches_resume_capture(self, task):
        # Also compare the focus actually captured; surrounding live checks alone can miss A→B→A.
        snapshot = self.hands._snapshot
        identity = self.resume_identity
        if not identity or not self.same_resume_identity(task) or not snapshot or snapshot.task != task or not snapshot.focus:
            return False
        _, hwnd, _, root, focus = identity
        return (snapshot.foreground == hwnd and bool(snapshot.roots) and snapshot.roots[0][0] == hwnd
                and self.hands.same_element(snapshot.roots[0][1], root)
                and self.hands.same_element(snapshot.focus[0], focus))

    # --- settings ---

    def save(self, candidate):
        temporary = None
        try:
            data = json.dumps(candidate, ensure_ascii=False, allow_nan=False)
            self.folder.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=self.folder, prefix="settings-",
                                             suffix=".new", delete=False) as stream:
                temporary = Path(stream.name)
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            temporary.replace(self.folder / "settings.json")
            temporary = None
        finally:
            if temporary is not None:
                try:
                    temporary.unlink(missing_ok=True)
                except OSError:
                    pass

    def preference_problem(self, text):
        self.preference_notice = text
        self.note(text, 12)

    def active_shortcut(self):
        active = self.watcher.active_hotkey
        return active[1] if active is not None else None

    def set(self, key: str, value) -> bool:
        candidate = self.settings | {key: value}
        previous = staged = None
        if key == "hotkey":
            previous = self.watcher.active_hotkey
            if not previous or previous[1] != value:
                staged = self.watcher.hotkey_request(True, value)
                if staged is None:
                    self.preference_problem(f"단축키 {value}를 등록하지 못했어. 설정은 바꾸지 않았어.")
                    return False
        try:
            self.save(candidate)
        except (OSError, ValueError, TypeError):
            text = SETTINGS_SAVE_FAILED
            if staged is not None and not self.watcher.hotkey_request(False, staged):
                self.shortcut_notice = f"새 단축키 {value}의 등록을 해제하지 못했어. 사용하지는 않지만 Windows에 남아 있을 수 있어."
                text += " " + self.shortcut_notice
            self.preference_problem(text)
            return False
        self.settings = candidate
        hotkey = candidate["hotkey"]
        self.saved_hotkey = hotkey if isinstance(hotkey, str) and hotkey in core.HOTKEYS else None
        self.settings_notice = self.preference_notice = ""
        if staged is not None:
            # The new ID is usable only after persistence; stale IDs cannot toggle.
            self.watcher.active_hotkey = staged, value
            if previous and not self.watcher.hotkey_request(False, previous[0]):
                self.shortcut_notice = f"이전 단축키 {previous[1]} 등록은 Windows에 남아 있을 수 있어."
                self.preference_problem(f"새 단축키 {value}는 사용 중이야. {self.shortcut_notice}")
        return True

    def opens_at_login(self) -> bool | None:
        import winreg
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
                return bool(winreg.QueryValueEx(key, "jjabkydive")[0])
        except FileNotFoundError:
            return False
        except OSError:
            return None

    def set_login(self, on: bool):
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
            if on:
                python = Path(sys.executable).with_name("pythonw.exe")
                winreg.SetValueEx(key, "jjabkydive", 0, winreg.REG_SZ, f'"{python}" "{HERE / "app.py"}"')
            else:
                try:
                    winreg.DeleteValue(key, "jjabkydive")
                except FileNotFoundError:
                    pass

    def own(self, what: str, confirmed: bool) -> dict:
        """What the user asked for about this app itself. The mode may have changed since the task began, so it is checked here again."""
        if not isinstance(what, str):
            return {"ok": False, "text": "Invalid local request."}
        kind, _, value = what.partition(":")
        if value and self.settings["mode"] != "never" and not confirmed:
            return {"ok": False, "text": "The user turned approvals on meanwhile. Ask them to say it again."}
        ok = True
        if kind == "menu":
            self.menu_wanted = True  # opened when the task is over, so nothing Claude still does can land in it
            return {"ok": True, "text": "The menu opens as soon as you have answered."}
        if kind == "history":
            self.open_history()
        elif kind == "place":
            ok = self.reset_place()
        elif kind == "model" and value in MODELS:
            ok = self.set("model", value)
        elif kind == "approval" and value in MODES:
            ok = self.set("mode", value)
        elif kind == "hotkey" and value in core.HOTKEYS:
            ok = self.set("hotkey", value)
        elif kind == "login" and value in {"on", "off"}:
            ok = self.change_login(value == "on")
        else:
            ok = False
        s = self.settings
        active = self.active_shortcut() or "none"
        saved = self.saved_hotkey or "none"
        effective = s["hotkey"] + (" (default fallback)" if self.saved_hotkey is None else "")
        notice = self.preference_notice if not ok or kind == "hotkey" else ""
        login = {True: "on", False: "off", None: "unknown"}[self.opens_at_login()]
        return {"ok": ok, "text": ("Done. " if ok else "That did not work. ") + f"Now: model {s['model']}, approval {s['mode']}, "
                f"active shortcut {active} (saved: {saved}), effective shortcut {effective}, open at login {login}."
                + (f" {notice}" if notice else "")}

    def reset_place(self):
        if self.set("place", None):
            self.place()
            return True
        return False

    def change_login(self, on):
        try:
            self.set_login(on)
            if self.opens_at_login() == on:
                self.preference_notice = ""
                return True
        except OSError:
            pass
        self.preference_problem("로그인 자동 실행 설정을 변경했는지 확인할 수 없어.")
        return False

    def menu_preference(self, chosen, key, value):
        self.set(key, value)
        chosen.set((self.active_shortcut() or "") if key == "hotkey" else self.settings[key])

    def menu_login(self, chosen):
        self.change_login(chosen.get())
        chosen.set(bool(self.opens_at_login()))

    def open_menu(self, event=None):
        menu = tk.Menu(self.root, tearoff=False)
        menu.add_command(label="이 앱의 요청 기능 · 게임 입력 / 영역 읽기 / 진행 상황", state="disabled")
        protected = self.watcher.ready.is_set() and all(self.watcher.hooks)
        menu.add_command(label="입력 감지 훅 설치됨" if protected else "입력 감지 훅 설치 실패", state="disabled")
        menu.add_command(label=local_source_status(LOADED, source_times()), state="disabled")
        for notice in (self.settings_notice, self.preference_notice):
            for line in notice.splitlines():
                menu.add_command(label=line, state="disabled")
        if self.shortcut_notice and self.shortcut_notice not in self.preference_notice:
            menu.add_command(label=self.shortcut_notice, state="disabled")
        active, effective = self.active_shortcut(), self.settings["hotkey"]
        if not self.saved_hotkey or active != effective or self.saved_hotkey != effective:
            fallback = " (기본값)" if self.saved_hotkey is None else ""
            menu.add_command(label=f"저장된 단축키: {self.saved_hotkey or '없음'} · 적용 설정: {effective}{fallback} · 사용 중: {active or '없음'}",
                             state="disabled")
        menu.add_separator()
        if self.answer:
            menu.add_command(label="답변 복사", command=lambda: (self.root.clipboard_clear(), self.root.clipboard_append(self.answer)))
            if not self.busy:
                menu.add_command(label="마지막 답변 다시 보기", command=lambda: self.show(self.answer))
        menu.add_command(label="작업 기록 보기", command=self.open_history)
        menu.add_command(label="위치 처음으로", command=self.reset_place)
        menu.add_command(label="새 대화", command=self.new_chat)
        if self.usage:
            menu.add_command(label=self.usage, state="disabled")
        menu.add_separator()
        kept = []  # the variables must outlive this function while the menu is open
        for name, key, choices in (("승인", "mode", MODES), ("모델", "model", MODELS), ("단축키", "hotkey", {h: h for h in core.HOTKEYS})):
            current = (self.active_shortcut() or "") if key == "hotkey" else self.settings[key]
            sub, chosen = tk.Menu(menu, tearoff=False), tk.StringVar(value=current)
            kept.append(chosen)
            for value, label in choices.items():
                sub.add_radiobutton(label=label, value=value, variable=chosen, command=lambda c=chosen, k=key, v=value: self.menu_preference(c, k, v))
            menu.add_cascade(label=name, menu=sub)
        at_login = self.opens_at_login()
        login = tk.BooleanVar(value=bool(at_login))
        menu.add_separator()
        menu.add_checkbutton(label="로그인할 때 자동 실행" if at_login is not None else "로그인 자동 실행 · 상태 미확인",
                             state="normal" if at_login is not None else "disabled", variable=login, command=lambda: self.menu_login(login))
        menu.add_command(label="종료", command=self.quit)
        x, y = (event.x_root, event.y_root) if event else (self.bar.winfo_x() + self.scaled(20), self.bar.winfo_y() + self.bar.winfo_height())
        if not event:
            self.open_bar()
        with self.safety.lock:
            self.safety.retire_capture()
            self.safety.menu_open = True  # holds approval settings; no agent input may land in it
        try:
            menu.tk_popup(x, y)
        finally:
            menu.grab_release()
            with self.safety.lock:
                self.safety.menu_open = False

    def new_chat(self):
        self.finish()
        self.task += 1
        self.submission_only = False
        self.terminal_submission = None
        self.answer = ""
        self.box.withdraw()
        self.post({"type": "new_chat", "task": self.task})
        self.open_bar()

    def open_history(self):
        if self.history and self.history.winfo_exists():
            return self.history.lift()
        window = self.history = tk.Toplevel(self.root, bg="white")
        window.title("작업 기록")
        window.geometry(f"{self.scaled(440)}x{self.scaled(560)}")
        bar = tk.Scrollbar(window)
        bar.pack(side="right", fill="y")
        text = tk.Text(window, wrap="word", bd=0, padx=14, pady=12, font=(FONT, 10), yscrollcommand=bar.set, state="disabled")
        text.pack(fill="both", expand=True)
        bar.configure(command=text.yview)
        text.tag_configure("ask", foreground="#1f5fbf", spacing1=12, font=(FONT, 10, "bold"))
        text.tag_configure("said", foreground=INK)
        text.tag_configure("other", foreground="#777777", lmargin1=12, lmargin2=12)
        shown = [None]

        def refresh():
            if not window.winfo_exists():
                return
            rows = read_history(self.folder / "history")
            if rows != shown[0]:
                shown[0] = rows
                text.configure(state="normal")
                text.delete("1.0", "end")
                for when, kind, line in rows:
                    sign = {"ask": "나: ", "said": "", "did": "동작 · ", "stopped": "■ ", "submission": "전송 기록 · "}.get(kind, "✕ ")
                    text.insert("end", f"{time.strftime('%m/%d %H:%M', time.localtime(when))}  {sign}{line}\n", kind if kind in {"ask", "said"} else "other")
                if not rows:
                    text.insert("end", "아직 기록이 없어. 명령을 하면 여기에 쌓여.")
                text.configure(state="disabled")
                text.see("end")
            window.after(1000, refresh)

        refresh()

    def quit(self):
        self.invalidate_timing(shutdown=True)
        self.safety.block()

        async def leave():
            await self.agent.halt()
            await self.agent.disconnect()

        try:
            asyncio.run_coroutine_threadsafe(leave(), self.loop).result(4)
        except Exception as e:
            print("quit:", repr(e), file=sys.stderr)
        self.root.destroy()


def history_object(line: bytes):
    """Decode one row independently of the rest of the file."""
    try:
        row = json.loads(line.decode('utf-8'))
        return row if isinstance(row, dict) else None
    except (ValueError, RecursionError):
        return None


def history_record(row: dict):
    """Validate a display row. Never display a checkpoint's raw JSON."""
    try:
        when, kind, text = row['time'], row['kind'], row['text']
        task = row.get('task')
        if (type(when) not in (int, float) or not math.isfinite(when) or not 0 <= when < 253402300800
                or not isinstance(kind, str) or kind not in {'ask', 'did', 'failed', 'refused', 'said', 'error', 'stopped', 'submission'}
                or not isinstance(text, str) or not text.strip() or '\x00' in text
                or 'task' in row and (type(task) is not int or not 0 < task <= sys.maxsize)):
            return None
        time.strftime('%m/%d %H:%M', time.localtime(when))  # validate with the actual platform formatter
        text.encode('utf-8')  # reject unpaired JSON surrogates before Tk sees them
        source = None
        if kind == 'submission':
            evidence = json.loads(text)
            if not isinstance(evidence, dict):
                return None
            source, state = evidence['submission_task'], evidence['submission']
            if type(source) is not int or not 0 < source <= sys.maxsize or not isinstance(state, str) or state not in SUBMISSION_LABELS:
                return None
            # Legacy records have no task association: never present them as new observations.
            prefix = '' if task == source else '과거 기록 · ' if task is None else '이전 작업 기록 · '
            text = prefix + SUBMISSION_LABELS[state]
        else:
            text = core.mask(text)
        return when, kind, text, task, source
    except (ValueError, KeyError, OverflowError, OSError, RecursionError):
        return None


def read_history(folder: Path) -> list[tuple]:
    """Keep the last 500 display rows, after resolving each request's terminal evidence."""
    rows, hidden, pending = [], set(), {}
    previous_day = ask_task = None
    try:
        files = sorted(folder.glob('*.jsonl'))
    except OSError:
        return []
    for file in files:
        day = None
        if re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', file.stem):
            try:
                day = date.fromisoformat(file.stem)
            except ValueError:
                pass
        if day is None or previous_day is None or (day - previous_day).days != 1:
            pending.clear()
            ask_task = None

        # Stage the file's rows and suppressions until it can be read in full.
        found, suppressed = [], set()
        try:
            if not stat.S_ISREG(file.lstat().st_mode):
                raise OSError('not a regular history file')
            with file.open('rb') as stream:
                for line in stream:
                    row = history_object(line)
                    if row is None:
                        continue
                    if row.get('kind') == 'ask':
                        # A request boundary is meaningful even if the row cannot be displayed.
                        pending.clear()
                        ask_task = None
                    record = history_record(row)
                    if record is None:
                        continue
                    when, kind, text, task, source = record
                    if kind == 'ask':
                        ask_task = task
                    elif kind == 'said':
                        key = task if task is not None else ask_task
                        # The writer has one terminal reply per request. Multiple
                        # candidates for a key are ambiguous; leave them visible.
                        pending[key] = None if key in pending else len(rows) + len(found)
                    elif kind == 'submission':
                        # On a continuation the enclosing task wins over the older
                        # submission_task. A legacy checkpoint only supplies its
                        # origin. Fall back to order only for a lone untagged reply.
                        key = task if task is not None else source
                        index = pending.get(key)
                        if pending.keys() == {None}:
                            index = pending.pop(None)
                        if index is not None:
                            suppressed.add(index)
                        pending[key] = None  # don't rematch repeated checkpoints
                    elif kind in {'did', 'failed', 'refused'}:
                        pending.pop(task if task is not None else ask_task, None)
                    found.append((when, kind, text))
        except OSError:
            previous_day = ask_task = None
            pending.clear()
            continue
        rows.extend(found)
        hidden.update(suppressed)
        previous_day = day
    return [row for index, row in enumerate(rows) if index not in hidden][-500:]


def without_consoles():
    """Claude Code is a console program. Started from an app without a console it would open a black window."""
    start = subprocess.Popen.__init__

    def quiet(self, *args, creationflags=0, **more):
        start(self, *args, creationflags=creationflags | 0x08000000, **more)

    subprocess.Popen.__init__ = quiet


def main():
    ctypes.WinDLL("user32").SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))  # every coordinate in real pixels
    kernel32.CreateMutexW(None, False, "Local\\jjabkydive")
    if ctypes.get_last_error() == 183:
        return  # already running
    core.WORKDIR.mkdir(parents=True, exist_ok=True)
    if sys.stderr is None:  # pythonw has none
        sys.stdout = sys.stderr = open(core.WORKDIR / "agent.log", "w", buffering=1, encoding="utf-8")
    core.drop_other_credentials(os.environ)
    without_consoles()
    app = App()
    app.root.mainloop()


if __name__ == "__main__":
    main()
