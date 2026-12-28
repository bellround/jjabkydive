"""jjabkydive for Windows: the bar, the answer box, the hot key and Esc. agent.py talks to Claude, hands.py does the work.

Threads: Tk runs on the main one, the input hooks on a second, agent.py on a third, and everything that touches other apps on a fourth.
"""

import asyncio
import ctypes
import json
import os
import queue
import subprocess
import sys
import threading
import time
import tkinter as tk
from concurrent.futures import ThreadPoolExecutor
from ctypes import wintypes
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "agent")]

import agent as core  # noqa: E402
import hands  # noqa: E402
from hands import kernel32, user32  # noqa: E402

PAPER, INK, FAINT, FONT = "#fffaf5", "#2b2724", "#8d8580", "Malgun Gothic"
WIDTH = 360
MODES = {"never": "묻지 않기", "once": "위험한 작업만 한 번", "risky": "위험한 동작마다", "every": "모든 동작마다"}
MODELS = {"sonnet": "Sonnet", "opus": "Opus", "haiku": "Haiku", "game": "게임"}
MODEL_COMMANDS = {"/소넷": "sonnet", "/오퍼스": "opus", "/하이쿠": "haiku", "/게임": "game"}
COMMANDS = {"/설정": "설정 메뉴 (승인, 단축키, 자동 실행)", "/기록": "작업 기록 보기", "/다시": "마지막 답변 다시 보기", "/새대화": "새 대화 시작",
            "/위치": "입력창을 처음 자리로", **{name: f"{MODELS[m]} 모델 쓰기" for name, m in MODEL_COMMANDS.items()}, "/종료": "Jjabkydive 끄기"}
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
WM_HOTKEY, WM_REGISTER = 0x0312, 0x8001


def matching(text: str) -> list[str] | None:
    """The commands that begin like this, or None for text that is meant for Claude, such as a path."""
    if not text.startswith("/") or "/" in text[1:] or len(text.split()) != 1:
        return None
    return [name for name in COMMANDS if name.startswith(text)]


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
        self.app, self.ready, self.registered = app, threading.Event(), False
        self.answered = threading.Event()

    def run(self):
        Proc = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM)
        user32.CallNextHookEx.restype = ctypes.c_ssize_t
        user32.CallNextHookEx.argtypes = [wintypes.HHOOK, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM]
        user32.SetWindowsHookExW.restype = wintypes.HHOOK
        user32.SetWindowsHookExW.argtypes = [ctypes.c_int, Proc, wintypes.HINSTANCE, wintypes.DWORD]
        kernel32.GetModuleHandleW.restype = wintypes.HMODULE
        app = self.app

        def on_key(code, message, data):
            if code == 0 and app.busy:
                key = ctypes.cast(data, ctypes.POINTER(KeyInfo)).contents
                if key.extra != hands.MARK and message in {0x100, 0x104}:
                    ours, target = app.has_front(), app.target_in_front()
                    if key.vk == 0x1B and (ours or target):
                        if app.approval is None:
                            app.safety.block()  # at once, whatever the other threads are doing
                        app.later(app.escape)
                        return 1
                    # Holding a modifier alone changes nothing on the screen.
                    app.safety.intervened() if target and not ours and key.vk not in range(0xA0, 0xA6) else app.safety.input_seen()
            return user32.CallNextHookEx(None, code, message, data)

        def on_mouse(code, message, data):
            if code == 0 and app.busy:
                mouse = ctypes.cast(data, ctypes.POINTER(MouseInfo)).contents
                if mouse.extra != hands.MARK:
                    under = user32.WindowFromPoint(mouse.point) if message in {0x201, 0x204, 0x207, 0x20A} else None
                    app.safety.intervened() if under and app.is_target(under) else app.safety.input_seen()
            if code == 0 and message in {0x201, 0x204, 0x20A}:
                app.later(app.clear_marks)
            return user32.CallNextHookEx(None, code, message, data)

        self.procs = Proc(on_key), Proc(on_mouse)  # kept, or they would be freed while Windows still calls them
        module = kernel32.GetModuleHandleW(None)
        self.hooks = [user32.SetWindowsHookExW(kind, proc, module, 0) for kind, proc in ((13, self.procs[0]), (14, self.procs[1]))]
        self.thread = kernel32.GetCurrentThreadId()
        message = wintypes.MSG()
        user32.PeekMessageW(ctypes.byref(message), None, 0, 0, 0)  # creates the message queue
        self.register()
        self.ready.set()
        while user32.GetMessageW(ctypes.byref(message), None, 0, 0) > 0:
            if message.message == WM_HOTKEY:
                app.later(app.toggle)
            elif message.message == WM_REGISTER:
                self.register()
                self.answered.set()

    def register(self):
        user32.UnregisterHotKey(None, 1)
        *mods, _ = self.app.settings["hotkey"].split("+")
        value = sum({"Alt": 1, "Ctrl": 2, "Shift": 4}[m] for m in mods) | 0x4000  # not again while held down
        self.registered = bool(user32.RegisterHotKey(None, 1, value, 0x20))

    def change(self) -> bool:
        self.answered.clear()
        user32.PostThreadMessageW(self.thread, WM_REGISTER, 0, 0)
        return self.answered.wait(2) and self.registered


class App:
    def __init__(self, folder: Path = core.WORKDIR, agent_factory=core.Agent):
        self.folder = folder
        folder.mkdir(parents=True, exist_ok=True)
        self.settings = {"mode": "never", "model": "sonnet", "hotkey": core.HOTKEYS[0], "place": None}
        try:
            self.settings |= json.loads((folder / "settings.json").read_text("utf-8"))
        except (OSError, ValueError):
            pass
        if self.settings["hotkey"] not in core.HOTKEYS or self.settings["mode"] not in MODES or self.settings["model"] not in MODELS:
            self.settings |= {"mode": "never", "model": "sonnet", "hotkey": core.HOTKEYS[0]}
        self.jobs, self.safety = queue.SimpleQueue(), hands.Safety()
        self.task, self.busy, self.approval, self.answer, self.usage = 0, False, None, "", ""
        self.answering = self.menu_wanted = False
        self.status = self.listing = ""  # listing: commands shown in place of the answer
        self.rows, self.picked = [], None  # the commands in it to pick from
        self.sent, self.recalled = [text for _, kind, text in read_history(folder / "history") if kind == "ask"], None
        self.last_user, self.hide_at, self.draft, self.windows = 0, 0.0, "", set()
        self.marks, self.history, self.drag = [], None, None

        self.root = tk.Tk()
        self.root.withdraw()
        self.bar, self.box = self.bubble(True), self.bubble(False)
        self.entry = tk.Text(self.bar, height=1, wrap="char", bd=0, highlightthickness=0, bg=PAPER, fg=INK, insertbackground=INK, font=(FONT, 11), undo=True)
        self.entry.pack(fill="both", expand=True, padx=18, pady=14)
        self.hint = tk.Label(self.bar, text="무엇을 도와줄까?", bg=PAPER, fg=FAINT, font=(FONT, 11), cursor="xterm")
        self.hint.place(x=17, y=12)
        self.hint.bind("<Button-1>", lambda e: self.entry.focus_set())
        self.label = tk.Text(self.box, wrap="char", bd=0, highlightthickness=0, bg=PAPER, fg=INK, font=(FONT, 10), spacing2=3, cursor="arrow", state="disabled")
        self.label.pack(fill="both", expand=True, padx=16, pady=13)
        self.label.tag_configure("picked", background="#f3dfd0")
        self.entry.bind("<Return>", self.on_return)
        self.entry.bind("<Escape>", lambda e: self.escape())
        self.entry.bind("<Down>", lambda e: self.move(1))
        self.entry.bind("<Up>", lambda e: self.move(-1))
        self.entry.bind("<<Modified>>", self.on_edit)
        self.entry.bind("<Control-a>", lambda e: (self.entry.tag_add("sel", "1.0", "end"), "break")[1])
        for window in (self.bar, self.box):
            window.bind("<Button-3>", self.open_menu)
            window.bind("<ButtonPress-1>", self.drag_start)
            window.bind("<B1-Motion>", self.drag_move)
            window.bind("<ButtonRelease-1>", self.drag_end)

        self.worker = ThreadPoolExecutor(1)  # UI Automation objects stay on the thread that made them
        self.hands = self.worker.submit(lambda: hands.Hands(
            self.safety, mark=lambda rect, label: self.later(self.add_mark, rect, label), covers=lambda h: h in self.windows,
            has_draft=lambda: bool(self.draft) and self.has_front())).result()
        self.loop = asyncio.new_event_loop()
        threading.Thread(target=self.loop.run_forever, daemon=True).start()
        self.agent = agent_factory(lambda m: self.later(self.receive, m), history=folder / "history")
        self.watcher = Watcher(self)
        self.watcher.start()
        self.watcher.ready.wait(5)
        self.place()
        self.show_window(self.bar)
        self.post({"type": "warm", "model": self.settings["model"]})
        if not self.watcher.registered:
            self.show(f"단축키 {self.settings['hotkey']}를 쓸 수 없어. 입력창을 오른쪽 클릭해서 다른 걸 골라줘.")
        self.tick()

    # --- threads ---

    def later(self, job, *args):
        """Runs on the Tk thread, from any thread."""
        self.jobs.put((job, args))

    def tick(self):
        while not self.jobs.empty():
            job, args = self.jobs.get()
            try:
                job(*args)
            except Exception as e:
                print("failed:", repr(e), file=sys.stderr)
        front = user32.GetForegroundWindow()
        if front and not self.has_front(front) and hands.title(front) and hands.window_class(front) not in {"Progman", "Shell_TrayWnd"}:
            self.last_user = front
        if self.hide_at and time.monotonic() > self.hide_at and not self.pointer_on_box():
            self.hide_at = 0
            self.box.withdraw()
        self.root.after(25, self.tick)

    def post(self, message: dict):
        asyncio.run_coroutine_threadsafe(self.agent.handle(message), self.loop)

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
        right, top = self.settings["place"] or (screen_w - self.scaled(16), self.scaled(16))
        # Kept in reach, also after a monitor was unplugged.
        left_edge, top_edge = self.root.winfo_vrootx(), self.root.winfo_vrooty()
        right = min(max(right, left_edge + width), left_edge + max(screen_w, self.root.winfo_vrootwidth()))
        top = min(max(top, top_edge), top_edge + max(screen_h, self.root.winfo_vrootheight()) - self.scaled(60))
        lines = min(5, max(1, (self.entry.count("1.0", "end", "displaylines") or (1,))[0]))
        self.entry.configure(height=lines)
        height = self.scaled(28) + lines * self.scaled(22)
        self.bar.geometry(f"{width}x{height}+{right - width}+{top}")
        rows = min(20, max(1, (self.label.count("1.0", "end", "displaylines") or (1,))[0]))
        box = self.scaled(28) + rows * self.scaled(24)
        below = top + height + self.scaled(8)
        self.box.geometry(f"{width}x{box}+{right - width}+{below if below + box < screen_h or top < box else top - box - self.scaled(8)}")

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
        self.answering, self.answer, self.listing = False, text, ""
        self.write(text)
        self.hide_at = 0 if self.busy else time.monotonic() + min(40, max(5, len(text) / 12))

    def work(self, status: str):
        self.answering, self.hide_at, self.status = False, 0, status
        if not self.listing:
            self.write(self.answer, status)

    def toggle(self):
        self.safety.input_seen()
        if self.bar.winfo_viewable() and self.has_front():
            self.bar.withdraw()
            self.give_back()
        else:
            self.open_bar()

    def open_bar(self):
        self.show_window(self.bar)
        hands.bring_to_front(hwnd_of(self.bar))
        self.entry.focus_force()

    def give_back(self):
        """The keyboard goes back to the app the user was in."""
        if self.last_user and user32.IsWindow(self.last_user):
            hands.bring_to_front(self.last_user)

    def drag_start(self, event):
        self.drag = None if event.widget is self.entry else (event.x_root, event.y_root, self.bar.winfo_x() + self.bar.winfo_width(), self.bar.winfo_y())

    def drag_move(self, event):
        if self.drag:
            x, y, right, top = self.drag
            self.settings["place"] = [right + event.x_root - x, top + event.y_root - y]
            self.place()

    def drag_end(self, _):
        if self.drag:
            self.drag = None
            self.save()

    def add_mark(self, rect, label):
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
        canvas.create_oval(3, 3, right - left - 3, bottom - top - 3, outline="#ff5a36", width=4)
        if label:
            text = canvas.create_text(8, bottom - top + self.scaled(14), text=label, anchor="w", fill="white", font=(FONT, 11, "bold"))
            box = canvas.bbox(text)
            canvas.tag_lower(canvas.create_rectangle(box[0] - 6, box[1] - 2, box[2] + 6, box[3] + 2, fill="#ff5a36", outline=""), text)
        window.geometry(f"{width}x{height}+{left}+{top}")
        window.update_idletasks()
        style(window, clicks=False, focus=False)
        self.marks.append(window)
        self.root.after(30_000, lambda: self.clear_marks(window))

    def clear_marks(self, only=None):
        for window in [w for w in self.marks if only in {None, w}]:
            self.marks.remove(window)
            window.destroy()

    # --- chat ---

    def on_edit(self, _=None):
        self.entry.edit_modified(False)
        draft = self.entry.get("1.0", "end-1c").strip()
        if draft != self.draft:
            self.draft = draft
            self.suggest()
        self.hint.place_forget() if self.entry.get("1.0", "end-1c") else self.hint.place(x=17, y=12)
        self.place()

    def on_return(self, event):
        if event.state & 1:
            return None  # Shift: a line break
        text = self.entry.get("1.0", "end-1c").strip()
        if self.listing and self.rows and self.picked is not None:
            text = self.rows[self.picked]
        if text:
            self.entry.delete("1.0", "end")
            self.draft = ""
            self.suggest()
            self.send(text)
        return "break"

    # Commands are handled here, so they cost nothing.

    def commands(self, found: list[str]) -> str:
        """All of them when none matches: a Korean letter that is still being typed matches nothing."""
        return "\n".join(f"{name}  {COMMANDS[name]}{' ✓' if MODEL_COMMANDS.get(name) == self.settings['model'] else ''}" for name in found or COMMANDS)

    def suggest(self):
        found = matching(self.draft)
        if self.approval is None and found is not None:
            self.listing, self.hide_at = self.commands(found), 0
            self.write(self.listing)
            self.rows = found or list(COMMANDS)
            self.pick(0 if found else None)  # Enter must not run something that was not typed
        else:
            self.unlist()

    def pick(self, row: int | None):
        self.picked = row
        self.label.tag_remove("picked", "1.0", "end")
        if row is not None:
            self.label.tag_add("picked", f"{row + 1}.0", f"{row + 2}.0")
        self.label.see(f"{(row or 0) + 1}.0")

    def move(self, step: int):
        """The arrow keys go through the list, around its ends. Without one, through the sent messages."""
        if not (self.listing and self.rows):
            self.suggest()  # an answer may have taken its place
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

    def unlist(self):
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
            self.listing, self.rows = text, []
            self.write(text)
            if self.busy:
                self.root.after(round(seconds * 1000), lambda: self.unlist() if self.listing == text else None)
            else:
                self.hide_at = time.monotonic() + seconds

    def run_command(self, name: str):
        if name in MODEL_COMMANDS:
            self.set("model", MODEL_COMMANDS[name])
            self.note(f"이제 {MODELS[MODEL_COMMANDS[name]]} 모델을 써.", 3)
        elif name == "/다시":
            if self.answer and not self.busy:
                self.show(self.answer)
        else:
            {"/설정": self.open_menu, "/기록": self.open_history, "/새대화": self.new_chat, "/위치": self.reset_place, "/종료": self.quit}[name]()

    def send(self, text: str):
        found = matching(text)
        if found is not None:
            if text in found:
                self.root.after(10, lambda: self.run_command(text))
                return
            if self.approval is None:
                self.note(("" if found else f"{text} 명령은 없어.\n\n") + self.commands(found), 12)
                return
        self.answer = ""
        self.clear_marks()
        if self.approval is not None:
            number, self.approval = self.approval, None
            self.work("확인했어")
            self.give_back()
            self.post({"type": "reply", "id": number, "task": self.task, "text": text})
            return
        if self.sent[-1:] != [text]:  # replies are left out: an old "yes" must not be two keys away from the next question
            self.sent.append(text)
        self.recalled = None
        self.safety.block()  # the old task must not act any more, whatever agent.py does
        self.task += 1
        self.busy, self.menu_wanted, self.safety.needs_look, task = True, False, False, self.task
        self.give_back()
        self.work("생각 중")
        window, settings = self.last_user, dict(self.settings)

        def prepare():
            ask = {"type": "ask", "task": task, "text": text, "app": "", "window": "", "approval": settings["mode"], "model": settings["model"]}
            app = hands.app_of(window)
            self.hands.set_target(app)
            self.hands.versions.forget()
            if app:
                ask |= {"app": app.name, "window": hands.title(app.hwnd)}
                if not hands.is_private(app.name + app.exe):
                    try:
                        ask["screen"] = self.hands.look()  # saves Claude from asking for it
                    except Exception as e:
                        print("no screen:", repr(e), file=sys.stderr)
            self.later(begin, ask)

        def begin(ask):
            if task == self.task and self.busy:
                self.safety.begin(task)
                self.post(ask)

        self.worker.submit(prepare)

    def finish(self):
        self.safety.block()
        task = self.task
        self.busy, self.approval, self.answering, self.menu_wanted = False, None, False, False
        self.worker.submit(lambda: self.hands.return_to_user(task))

    def escape(self):
        if self.approval is not None:
            number, self.approval = self.approval, None
            self.show("거절했어.")
            self.post({"type": "reply", "id": number, "task": self.task, "rejected": True})
        elif self.busy:
            self.finish()
            self.clear_marks()
            self.show("멈췄어.")
            self.post({"type": "stop", "task": self.task})
            self.task += 1  # whatever still arrives belongs to the past
        elif self.marks or self.box.winfo_viewable():
            self.clear_marks()
            self.box.withdraw()
        else:
            self.bar.withdraw()
            self.give_back()

    def receive(self, m: dict):
        if m.get("task") != self.task or not self.busy:
            return
        kind, text = m["type"], m.get("text") or ""
        if self.approval is not None and kind in {"delta", "status"}:
            return  # nothing may replace or extend a question the user is about to answer
        if kind == "delta":
            if self.answering:
                self.answer += text
                if not self.listing:
                    self.write(self.answer)
            elif text.strip("\n"):
                self.show(text)
                self.answering = True
        elif kind == "status":
            self.work(text)
        elif kind == "usage":
            self.usage = text
        elif kind == "approve":
            self.approval = m["id"]
            self.clear_marks()  # Claude's labels must not cover the question
            self.show(text)
            self.show_window(self.bar)
        elif kind == "call":
            self.call(m)
        elif kind == "error":
            self.finish()
            self.show(m.get("message") or "알 수 없는 오류")
        elif kind == "done":
            wanted, answer = self.menu_wanted, self.answer
            self.finish()
            self.show(answer or "끝났어.")
            if wanted:
                self.root.after(200, self.open_menu)

    def call(self, m: dict):
        task, number, tool, args = self.task, m["id"], m["tool"], m.get("args") or {}
        reply = lambda result: self.post({**result, "type": "result", "id": number, "task": task})
        if tool == "own":
            return reply(self.own(args.get("do") or "", bool(args.get("confirmed"))))

        def work():
            try:
                result = self.hands.run(tool, args, task)
            except Exception as e:
                print("tool failed:", tool, repr(e), file=sys.stderr)
                result = {"ok": False, "text": f"This did not work ({type(e).__name__}). Call look before going on."}
            reply(result)

        self.worker.submit(work)

    # --- settings ---

    def save(self):
        temporary = self.folder / "settings.new"
        temporary.write_text(json.dumps(self.settings, ensure_ascii=False), "utf-8")
        temporary.replace(self.folder / "settings.json")

    def set(self, key: str, value) -> bool:
        self.settings[key] = value
        self.save()
        if key == "hotkey" and not self.watcher.change():
            self.show(f"단축키 {value}를 쓸 수 없어. 다른 걸 골라줘.")
            return False
        return True

    def opens_at_login(self) -> bool:
        import winreg
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
                return bool(winreg.QueryValueEx(key, "jjabkydive")[0])
        except OSError:
            return False

    def set_login(self, on: bool):
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
            if on:
                python = Path(sys.executable).with_name("pythonw.exe")
                winreg.SetValueEx(key, "jjabkydive", 0, winreg.REG_SZ, f'"{python}" "{HERE / "app.py"}"')
            elif self.opens_at_login():
                winreg.DeleteValue(key, "jjabkydive")

    def own(self, what: str, confirmed: bool) -> dict:
        """What the user asked for about this app itself. The mode may have changed since the task began, so it is checked here again."""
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
            self.reset_place()
        elif kind == "model" and value in MODELS:
            self.set("model", value)
        elif kind == "approval" and value in MODES:
            self.set("mode", value)
        elif kind == "hotkey" and value in core.HOTKEYS:
            ok = self.set("hotkey", value)
        elif kind == "login" and value in {"on", "off"}:
            self.set_login(value == "on")
            ok = self.opens_at_login() == (value == "on")
        else:
            ok = False
        s = self.settings
        return {"ok": ok, "text": ("Done. " if ok else "That did not work. ") + f"Now: model {s['model']}, approval {s['mode']}, shortcut {s['hotkey']}, "
                f"open at login {'on' if self.opens_at_login() else 'off'}."}

    def reset_place(self):
        self.settings["place"] = None
        self.save()
        self.place()

    def open_menu(self, event=None):
        menu = tk.Menu(self.root, tearoff=False)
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
            sub, chosen = tk.Menu(menu, tearoff=False), tk.StringVar(value=self.settings[key])
            kept.append(chosen)
            for value, label in choices.items():
                sub.add_radiobutton(label=label, value=value, variable=chosen, command=lambda k=key, v=value: self.set(k, v))
            menu.add_cascade(label=name, menu=sub)
        login = tk.BooleanVar(value=self.opens_at_login())
        menu.add_separator()
        menu.add_checkbutton(label="로그인할 때 자동 실행", variable=login, command=lambda: self.set_login(login.get()))
        menu.add_command(label="종료", command=self.quit)
        x, y = (event.x_root, event.y_root) if event else (self.bar.winfo_x() + self.scaled(20), self.bar.winfo_y() + self.bar.winfo_height())
        if not event:
            self.open_bar()
        self.safety.menu_open = True  # it holds the approval setting, so no key or click of Claude may land in it
        try:
            menu.tk_popup(x, y)
        finally:
            menu.grab_release()
            self.safety.menu_open = False

    def new_chat(self):
        self.finish()
        self.task += 1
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
                    sign = {"ask": "나: ", "said": "", "did": "✓ ", "stopped": "■ "}.get(kind, "✕ ")
                    text.insert("end", f"{time.strftime('%m/%d %H:%M', time.localtime(when))}  {sign}{line}\n", kind if kind in {"ask", "said"} else "other")
                if not rows:
                    text.insert("end", "아직 기록이 없어. 명령을 하면 여기에 쌓여.")
                text.configure(state="disabled")
                text.see("end")
            window.after(1000, refresh)

        refresh()

    def quit(self):
        self.safety.block()

        async def leave():
            await self.agent.halt()
            await self.agent.disconnect()

        try:
            asyncio.run_coroutine_threadsafe(leave(), self.loop).result(4)
        except Exception as e:
            print("quit:", repr(e), file=sys.stderr)
        self.root.destroy()


def read_history(folder: Path) -> list[tuple]:
    """The last 500 lines the user should see."""
    rows = []
    for file in sorted(folder.glob("*.jsonl"), reverse=True):
        found = []
        for line in file.read_text("utf-8", "replace").splitlines():
            try:
                e = json.loads(line)
                if e["kind"] in {"ask", "did", "failed", "refused", "said", "error", "stopped"}:
                    found.append((e["time"], e["kind"], e["text"]))
            except (ValueError, KeyError):
                continue  # a half-written line
        rows = found + rows
        if len(rows) >= 500:
            break
    return rows[-500:]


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
