"""uv run --project agent windows/test_windows.py

The first tests run anywhere. The others operate real windows and need Windows with nobody at the keyboard; they do not use Claude.
"""

import asyncio
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "agent")]
import hands as H  # noqa: E402


def node(n, label, role="AXButton", rect=(0, 0, 10, 10)):
    return H.Node((n,), role, label, rect)


def fails(body, *args):
    try:
        body(*args)
    except H.Failure as e:
        return str(e)
    raise AssertionError("should have failed")


def test_versions():
    v = H.Versions()
    rows = [node(i, f"item {i}") for i in range(20)]
    first = v.add(rows)
    v.invalidate()
    assert "out of date" in fails(v.node, first[3])
    second = v.add([*rows[:10], node(99, "new"), *rows[10:]])
    assert second[:7] == first[:7] and second[-5:] == first[-5:] and second[10] > first[-1]
    assert v.in_place(first[2]) and not v.in_place("12345") and not v.in_place("x")
    # A reused row: the same button, but the text beside it is another item now.
    v = H.Versions()
    mail = lambda names: [e for i, name in enumerate(names) for e in (node(100 + i, name, "AXStaticText"), node(200 + i, "delete"))]
    old = v.add(mail(["a", "b", "c", "d"]))
    v.add(mail(["b", "c", "d", "e"]))
    assert not v.in_place(old[1]) and not v.in_place(old[5])


def test_shots():
    big = H.Shot(100, 50, 2560, 1440, 0.5)
    assert big.pixels == (1280, 720) and big.point(640, 360) == (1380, 770)
    part = big.crop(100, 100, 100, 50)
    assert (part.left, part.top, part.width, part.height) == (300, 250, 200, 100) and part.pixels == (640, 320)
    assert part.point(320, 160) == (400, 300)
    fails(big.point, 1280, 0), fails(big.crop, 0, 0, 5, 5)


def test_listing():
    items = [{"node": node(1, "회의 시간 변경 박지훈", "AXCell", (0, 0, 100, 20))}, {"node": node(2, "박지훈", "AXStaticText", (50, 0, 90, 20))},
             {"node": node(3, "박지훈", "AXStaticText", (0, 40, 90, 60))}, {"node": node(4, "", "AXImage")}, {"node": node(5, "비밀번호", "AXTextField"), "password": True},
             {"node": node(6, "이름", "AXTextField"), "value": 'a"b\nc', "focused": True}, {"node": node(7, "켜기", "AXCheckBox"), "value": 1, "disabled": True}]
    nodes, lines, cut = H.listing(items)
    assert lines == ['cell "회의 시간 변경 박지훈"', 'text "박지훈"', 'textfield "비밀번호" (password, hidden)', 'textfield "이름" value="a\'b⏎c" focused',
                     'checkbox "켜기" value=1 disabled'] and not cut and len(nodes) == 5, lines
    # A dialog at the end of a long page is read although the page uses up the budget.
    long = [{"node": node(i, f"mail {i} " + "x" * 100)} for i in range(1000)] + [{"node": node(5000, "제목", "AXTextField"), "focused": True}]
    _, lines, cut = H.listing(long)
    assert cut and lines[-1] == 'textfield "제목" focused' and len(lines) < 300


def test_names():
    apps = {"Google Chrome": 1, "chrome.exe": 1, "Microsoft Teams": 2, "ms-teams.exe": 2, "Visual Studio Code": 3}
    assert H.best_match("google chrome", apps) == 1 and H.best_match("Chrome", apps) == 1 and H.best_match("teams", apps) == 2
    assert H.best_match("notion", apps) is None and H.best_match("", apps) is None
    assert H.is_terminal("WindowsTerminal.exe") and H.is_terminal("Code.exe") and not H.is_terminal("chrome.exe")
    assert H.is_terminal("") and H.is_terminal("python.exe", "ConsoleWindowClass") and not H.is_terminal("chrome.exe", "Chrome_WidgetWin_1")
    assert H.is_private("1Password") and not H.is_private("Google Chrome")
    assert H.key_code("a") == 0x41 and H.key_code("enter") == 13 and "Unknown" in fails(H.key_code, "가")


def test_risks():
    import agent as core
    before, core.WINDOWS = core.WINDOWS, True
    try:
        field = {"element": {"role": "AXTextField", "label": "x"}}
        combo = core.canonical_key("cmd+c")
        assert combo == "ctrl+c" and core.risks("press_key", {"key": combo}, {**field, "terminal": True}) == [("key", "ctrl+c")]
        assert core.risks("type_text", {"text": "a\nb"}, field) == [("enter", "")] and not core.risks("type_text", {"text": "a"}, field)
    finally:
        core.WINDOWS = before


def test_reflex():
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        return print("   (no Pillow here, skipped)")
    import reflex as R

    def frame(x=None):
        image = Image.new("RGB", (100, 50), "white")
        if x is not None:
            ImageDraw.Draw(image).rectangle((x, 20, x + 9, 29), fill="black")
        return image

    near = ["<", ["get", "rock", "left"], 40]
    plan = {"things": [{"name": "rock", "color": (255, 255, 255), "other": True, "tolerance": 40, "area": [10, 0, 90, 50]}],
            "rules": [{"when": near, "press": "space", "ms": 50, "every": 150}, {"when": near, "hold": "left", "ms": 50, "every": 150}],
            "until": ["<", ["get", "rock", "left"], 22]}
    r = R.Reflex(plan, (100, 50))
    assert r.step(frame(), 0) == ([], False) and r.step(frame(60), 0.1) == ([], False)
    assert r.seen["rock"]["n"] == 100 and r.seen["rock"]["right"] == 70
    assert sorted(r.step(frame(30), 0.2)[0]) == [("down", "left"), ("down", "space")]
    assert r.step(frame(28), 0.26)[0] == [("up", "space")] and r.step(frame(20), 0.4) == ([("up", "left")], True) and not r.release()

    # Stopped before the first frame: no picture is taken outside the checks.
    def stop():
        raise ValueError("not in front")
    plan["things"][0] = {"name": "rock", "color": "#ffffff", "tolerance": 40}
    player = R.Player({**plan, "start": []}, frame(), lambda: 1 / 0, None, stop)
    player.run()
    text, picture = player.watch(1, lambda: None)
    assert picture is None and "not in front" in text


def test_safety():
    s = H.Safety()
    s.begin(1)
    s.check(1)
    assert "stopped" in fails(s.check, 2)
    s.menu_open = True
    assert "menu" in fails(s.check, 1)
    s.menu_open = False
    s.intervened()
    assert s.needs_look and not s.quiet
    s.block()
    assert "stopped" in fails(s.check, 1)


# --- real windows ---


def ids(screen: str, *names: str) -> list[str]:
    import agent as core
    found = [core.find_named(screen, name) for name in names]
    assert all(found), (names, screen)
    return found


def wait(check, seconds=15, what="condition"):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.1)
    raise AssertionError(f"timed out: {what}")


def window(name):
    return wait(lambda: next((h for h in H.windows() if name in H.title(h)), None), 40, f"window {name}")


class Driver:
    """Does what agent.py does for an action: describe, then act."""

    def __init__(self):
        self.safety = H.Safety()
        self.marks = []
        self.hands = H.Hands(self.safety, mark=lambda *a: self.marks.append(a))
        self.safety.begin(1)

    def __call__(self, tool, ok=True, **a):
        if tool not in {"look", "screenshot", "show", "colors"}:
            self.hands.run("describe", {"tool": tool, **a}, 1)
        r = self.hands.run(tool, a, 1)
        assert r["ok"] == ok, (tool, a, r)
        return r


def live_form(d: Driver):
    process = subprocess.Popen(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(HERE / "form.ps1")])
    other = subprocess.Popen(["mspaint.exe"]) if os.path.exists(r"C:\Windows\System32\mspaint.exe") else None
    try:
        form = window("jj form")
        assert H.bring_to_front(form)
        d.hands.set_target(H.app_of(form))
        screen = d("look")["screen"]
        print(screen)
        name, memo, secret, check, save = ids(screen, "name", "memo", "secret", "private", "save")
        assert "password, hidden" in screen

        # In front.
        d("click", element=name, then="nothing")
        d("type_text", text="봄 캠페인 👋", then="nothing")
        screen = d("look")["screen"]
        assert "봄 캠페인 👋" in screen, screen
        d("click", element=ids(screen, "memo")[0], then="nothing")
        # The form runs in powershell.exe, so it counts as a terminal until the test says otherwise.
        assert "Line breaks" in d("type_text", ok=False, text="a\nb")["text"]
        H.TERMINALS = tuple(t for t in H.TERMINALS if t != "powershell")
        screen = d("type_text", text="첫 줄\n둘째 줄")["screen"]
        d("click", element=ids(screen, "private")[0], then="nothing")
        screen = d("look")["screen"]
        screen = d("click", element=ids(screen, "save")[0])["screen"]
        assert "saved 봄 캠페인 👋 / 첫 줄+둘째 줄 / True" in screen, screen
        d("click", element=ids(screen, "name")[0], then="nothing")
        screen = d("press_keys", keys=["ctrl+a", "delete"])["screen"]
        assert "value" not in [line for line in screen.split("\n") if '"name"' in line][0], screen
        began = time.monotonic()
        screen = d("press_keys", keys=["1", "2"], holds=[300, 0], waits=[0, 200])["screen"]
        assert time.monotonic() - began > 0.5 and 'value="12"' in screen, screen
        screen = d("press_keys", keys=["ctrl+a", "delete"])["screen"]
        d("click", element=ids(screen, "secret")[0], then="nothing")
        assert "password" in d("type_text", ok=False, text="x")["text"]
        print("ok live: click, type, line break, checkbox, keys, password field")

        # Stepping in, stale ids, stopping.
        screen = d("look")["screen"]
        d.safety.intervened()
        assert "stepped in" in d("click", ok=False, element=ids(screen, "save")[0])["text"]
        assert "stepped in" in d("look", ok=False, keep=True)["text"]
        screen = d("look")["screen"]
        old = ids(screen, "save")[0]
        d("click", element=old)
        d.hands.versions.forget()
        assert "out of date" in d("click", ok=False, element=old)["text"]
        d.safety.block()
        assert "stopped" in d("look", ok=False)["text"]
        d.safety.begin(1)
        print("ok live: stepping in, old ids and stopping")

        # Pictures and circles.
        shot = d("screenshot")
        assert shot["image"] and "screenshot version" in shot["text"]
        rect = d.hands.versions.shots[d.hands.versions.last_shot]
        screen = d("look")["screen"]
        place = d.hands.versions.node(ids(screen, "save")[0]).rect
        x, y = ((place[0] + place[2]) / 2 - rect.left) * rect.scale, ((place[1] + place[3]) / 2 - rect.top) * rect.scale
        d("show", element=ids(screen, "save")[0], label="여기")
        assert d.marks[0] == (place, "여기")
        time.sleep(0.8)
        screen = d("click", version=d.hands.versions.last_shot, x=x, y=y)["screen"]
        assert "saved  /" in screen, screen
        print("ok live: screenshot, show and a click by coordinates")

        # Behind another app.
        if other:
            paint = wait(lambda: next((h for h in H.windows() if H.pid_of(h) == other.pid or "Paint" in H.title(h)), None), 30, "paint")
            assert H.bring_to_front(paint)
            time.sleep(0.5)
            screen = d("look")["screen"]
            d("click", element=ids(screen, "name")[0], then="nothing")
            d("type_text", text="뒤에서", then="nothing")
            screen = d("look")["screen"]
            screen = d("click", element=ids(screen, "private")[0])["screen"]
            screen = d("click", element=ids(screen, "save")[0])["screen"]
            assert "saved 뒤에서 / 첫 줄+둘째 줄 / False" in screen, screen
            assert H.user32.GetForegroundWindow() == paint
            assert d("screenshot")["image"]
            screen = d("look")["screen"]
            d("click", element=ids(screen, "memo")[0], then="nothing")
            assert "front=true" in d("press_keys", ok=False, keys=["ctrl+a"])["text"]
            assert H.user32.GetForegroundWindow() == paint
            d("press_keys", keys=["ctrl+a", "delete"], visit=True)
            assert H.user32.GetForegroundWindow() == form
            assert d.hands.require_target().info["bundle"].endswith("powershell.exe")
            d.hands.return_to_user(1)
            assert H.user32.GetForegroundWindow() == paint
            print("ok live: reading, typing and clicking behind another app, a visit and the way back")
            d("open_app", app="paint")
            assert "Paint" in d.hands.target.name or "paint" in d.hands.target.exe.lower(), d.hands.target
    finally:
        process.kill()
        if other:
            subprocess.run(["taskkill", "/f", "/im", "mspaint.exe"], capture_output=True)


PAGE = """<!doctype html><meta charset=utf-8><title>jj page</title><h1>jj page</h1>
<input aria-label="이름"><textarea aria-label="메모"></textarea><div contenteditable role=textbox aria-label="편집기" style="border:1px solid">&nbsp;</div>
<button onclick="out.textContent='결과 '+document.querySelector('input').value+' | '+document.querySelector('textarea').value+' | '+document.querySelector('div').innerText.trim()">저장</button>
<p id=out>아직</p>""" + "<p>줄</p>" * 80 + "<p>맨 아래</p>"


def live_browser(d: Driver):
    paths = [Path(os.environ.get(v, "")) / p for v in ("ProgramFiles", "ProgramFiles(x86)") for p in (r"Google\Chrome\Application\chrome.exe", r"Microsoft\Edge\Application\msedge.exe")]
    browser = next((p for p in paths if p.exists()), None)
    assert browser, "no browser"
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        page = Path(folder) / "page.html"
        page.write_text(PAGE, "utf-8")
        process = subprocess.Popen([str(browser), f"--user-data-dir={folder}\\profile", "--no-first-run", "--no-default-browser-check", "--window-size=900,700", str(page)])
        try:
            page_window = window("jj page")
            time.sleep(2)
            assert H.bring_to_front(page_window)
            d.hands.set_target(H.app_of(page_window))
            screen = wait(lambda: (lambda s: s if "편집기" in s else None)(d("look")["screen"]), 20, "the page")
            print(screen[:1500])

            def shows(*texts):
                """Chrome may tell about a change late on a slow machine."""
                return wait(lambda: (lambda s: s if all(t in s for t in texts) else None)(d("look")["screen"]), 10, f"{texts} on the page")

            for name, text in (("이름", "한글 abc"), ("메모", "가\n나"), ("편집기", "편집 👋")):
                d("click", element=ids(screen, name)[0], then="nothing")
                wait(lambda: d.hands.is_on_clicked(d.hands.focused()), 3, f"focus on {name}")
                d("type_text", text=text)
                screen = shows(text.replace("\n", "⏎"))
            d("click", element=ids(screen, "저장")[0])
            screen = shows("결과 한글 abc | 가", "| 편집 👋")
            d("click", element=ids(screen, "이름")[0], then="nothing")
            wait(lambda: d.hands.is_on_clicked(d.hands.focused()), 3, "focus on 이름")
            d("press_keys", keys=["ctrl+a"], then="nothing")
            d("type_text", text="새 이름")
            d("click", element=ids(shows('value="새 이름"'), "저장")[0])
            before = shows("결과 새 이름 | 가")
            d("scroll", direction="down", amount=100)
            wait(lambda: d("look")["screen"] != before, 10, "scrolling")
            print("ok live: browser page")
        finally:
            subprocess.run(["taskkill", "/f", "/t", "/pid", str(process.pid)], capture_output=True)


GAME = """<!doctype html><meta charset=utf-8><title>jj game</title><body style="margin:0;background:#fff"><canvas id=c width=600 height=200></canvas><script>
let g=c.getContext('2d'),y=0,v=0,x=600,on=0,t=0,last=0,score=0
onkeydown=e=>{if(e.key==' '){if(!on){on=1;x=600;y=v=t=0}else if(!y){v=690;y=.1}}}
function f(n){let d=Math.min(.03,(n-last)/1000);last=n;if(on){t+=d;x-=300*d;if(x<-30){x=600;score++}y=Math.max(0,y+v*d);v=y?v-2300*d:0;if(x<84&&x+24>54&&y<28)on=0}
g.fillStyle='#fff';g.fillRect(0,0,600,200);g.fillStyle='#000';g.fillRect(50,150-y,34,40);g.fillStyle='#c00';g.fillRect(x,160,24,30);document.title='jj game '+score+(on?' on':' off');requestAnimationFrame(f)}
requestAnimationFrame(f)</script>"""


def live_game(d: Driver):
    """The reflexes in a real page: jump over what comes, for ten seconds, without pause."""
    import agent as core
    browser = next(p for v in ("ProgramFiles", "ProgramFiles(x86)") for q in (r"Google\Chrome\Application\chrome.exe", r"Microsoft\Edge\Application\msedge.exe")
                   if (p := Path(os.environ.get(v, "")) / q).exists())
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        page = Path(folder) / "game.html"
        page.write_text(GAME, "utf-8")
        process = subprocess.Popen([str(browser), f"--user-data-dir={folder}\\profile", "--no-first-run", "--no-default-browser-check", "--window-size=700,500", str(page)])
        try:
            game = window("jj game")
            time.sleep(2)
            assert H.bring_to_front(game)
            d.hands.set_target(H.app_of(game))
            d("screenshot")
            version = d.hands.versions.last_shot
            picture = d.hands.pictures[version]
            # The player is the only big black thing on the white page.
            left = next(x for x in range(picture.width) if sum(max(picture.getpixel((x, y))) < 20 for y in range(120, picture.height)) > 30)
            top = next(y for y in range(120, picture.height) if max(picture.getpixel((left + 5, y))) < 20)
            args = core.check_play({"version": version, "seconds": 10, "start": ["space"],
                                    "things": [{"name": "rock", "color": "#cc0000", "area": [left, top - 20, 560, 70]}],
                                    "rules": [{"when": f"rock.left < {left + 110} and rock.left > {left}", "press": "space"}]})
            result = d("play", **args)
            print(result["text"], H.title(game))
            assert "Still playing" in result["text"] and " on" in H.title(game), H.title(game)
            assert int(H.title(game).split()[2]) >= 3
            first = d("colors", version=version, points=[[left + 5, 125]])
            assert len(first["colors"]) == 1
            d("press_keys", keys=["a"], then="nothing")
            assert d.hands.player is None
            print("ok live: a game without pause")
        finally:
            subprocess.run(["taskkill", "/f", "/t", "/pid", str(process.pid)], capture_output=True)


def live_app():
    """The whole app with a scripted Claude: send, tool, answer, menu settings, and a real Esc."""
    import app as W

    class Script:
        def __init__(self, emit, history):
            self.emit, self.history, self.got, self.waiting = emit, history, [], None

        async def handle(self, m):
            self.got.append(m)
            if m["type"] == "result" and self.waiting and not self.waiting.done():
                self.waiting.set_result(m)
            if m["type"] == "ask":
                asyncio.ensure_future(self.play(m["task"], m["text"]))

        async def play(self, task, text):
            if text == "오래":
                return self.emit({"type": "status", "task": task, "text": "일하는 중"})
            self.waiting = asyncio.get_running_loop().create_future()
            self.emit({"type": "call", "id": 1, "task": task, "tool": "look", "args": {}})
            seen = await self.waiting
            self.waiting = asyncio.get_running_loop().create_future()
            self.emit({"type": "call", "id": 2, "task": task, "tool": "own", "args": {"do": "model:opus"}})
            own = await self.waiting
            self.emit({"type": "delta", "task": task, "text": f"봤어: {'jj form' in seen.get('screen', '')} {own['ok']}"})
            self.emit({"type": "done", "task": task})

        async def halt(self): ...
        async def disconnect(self): ...

    process = subprocess.Popen(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(HERE / "form.ps1")])
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        app = W.App(Path(folder), Script)

        def pump(check, seconds=15, what=""):
            def step():
                app.root.update()
                return check()
            return wait(step, seconds, what)

        try:
            form = window("jj form")
            H.bring_to_front(form)
            pump(lambda: app.last_user == form, 5, "noticing the user's app")
            app.open_bar()
            pump(app.has_front, 5, "the bar getting the keyboard")
            app.entry.insert("1.0", "이거 봐줘")
            app.entry.event_generate("<Return>")
            pump(lambda: not app.busy, 15, "the answer")
            assert app.answer == "봤어: True True", app.answer
            ask = next(m for m in app.agent.got if m["type"] == "ask")
            assert ask["text"] == "이거 봐줘" and "jj form" in ask["screen"] and ask["approval"] == "never", ask
            assert json.loads((Path(folder) / "settings.json").read_text("utf-8"))["model"] == "opus"
            assert H.user32.GetForegroundWindow() == form and app.watcher.registered
            app.root.update()
            H.user32.SetWindowDisplayAffinity(W.hwnd_of(app.bar), 0), H.user32.SetWindowDisplayAffinity(W.hwnd_of(app.box), 0)
            app.add_mark((300, 300, 380, 330), "여기")
            H.user32.SetWindowDisplayAffinity(W.hwnd_of(app.marks[0]), 0)
            app.open_history()
            [(app.root.update(), time.sleep(0.02)) for _ in range(60)]
            from PIL import ImageGrab
            ImageGrab.grab().save("windows-app.png")
            app.history.destroy()

            # Esc in the app Claude works in, as a real key without our mark.
            H.bring_to_front(form)
            app.last_user = form
            app.send("오래")
            pump(lambda: app.safety.running, 10, "the second task")
            H.user32.keybd_event(0x1B, 1, 0, 0), H.user32.keybd_event(0x1B, 1, 2, 0)
            pump(lambda: not app.busy, 5, "Esc")
            assert app.answer == "멈췄어." and any(m["type"] == "stop" for m in app.agent.got)

            # The settings open without Claude.
            opened, menu, before = [], app.open_menu, (app.task, len(app.agent.got))
            app.open_menu = lambda: opened.append(1)
            app.send("/설정")
            pump(lambda: opened, 5, "the settings")
            app.open_menu = menu
            assert (app.task, len(app.agent.got)) == before and not app.busy

            # "/" lists the commands, also without Claude, and leaves the last answer as it was.
            shown, last = lambda: app.label.get("1.0", "end-1c"), app.answer
            app.entry.insert("1.0", "/")
            pump(lambda: all(name in shown() for name in W.COMMANDS), 5, "the list of commands")
            picked = lambda: app.label.get(*app.label.tag_ranges("picked")).split()[0]
            names = list(W.COMMANDS)
            assert picked() == names[0]
            app.entry.focus_force()  # keys go to what has the focus
            app.entry.event_generate("<Down>")
            pump(lambda: picked() == names[1], 5, "the arrow key")
            app.entry.event_generate("<Up>")
            app.entry.event_generate("<Up>")
            pump(lambda: picked() == names[-1], 5, "the arrow key going around")
            app.entry.insert("end", "설")
            pump(lambda: shown().startswith("/설정") and "/기록" not in shown(), 5, "the shorter list")
            app.entry.delete("1.0", "end")
            pump(lambda: not app.box.winfo_viewable(), 5, "the list going away")

            # Without a list the arrow keys go through the sent messages, but leave a changed one alone.
            typed = lambda: app.entry.get("1.0", "end-1c")
            assert app.sent[-1] == "오래" and len(app.sent) > 1
            app.entry.event_generate("<Up>")
            pump(lambda: typed() == "오래", 5, "the last message")
            app.entry.event_generate("<Up>")
            pump(lambda: typed() == app.sent[-2], 5, "the message before it")
            app.entry.event_generate("<Down>")
            app.entry.event_generate("<Down>")
            pump(lambda: typed() == "", 5, "the empty field again")
            app.entry.insert("1.0", "mine")
            app.entry.event_generate("<Up>")
            pump(lambda: app.draft == "mine", 5, "the draft")
            assert typed() == "mine"
            app.entry.delete("1.0", "end")
            pump(lambda: app.draft == "", 5, "the empty draft")
            app.send("/소넷")
            pump(lambda: app.settings["model"] == "sonnet" and "Sonnet" in shown(), 5, "the model command")
            app.send("/없음")
            assert "없어" in shown() and "/종료" in shown()
            app.approval = 7
            app.write("question")
            app.entry.insert("1.0", "/")
            pump(lambda: app.draft == "/", 5, "the draft")
            assert shown() == "question"
            app.approval = None
            app.entry.delete("1.0", "end")
            pump(lambda: not app.draft, 5, "the empty draft")
            assert (app.task, len(app.agent.got), app.answer) == (*before, last) and not app.busy
            assert W.matching("/Users/me") is None and W.matching("/설정 열어") is None and W.matching("안녕") is None

            # The hot key.
            for vk, flags in ((0x11, 0), (0x10, 0), (0x20, 0), (0x20, 2), (0x10, 2), (0x11, 2)):
                H.user32.keybd_event(vk, 1, flags, 0)
            pump(app.has_front, 5, "the hot key")
            print("ok live: the whole app, Esc and the hot key")
        finally:
            process.kill()
            app.quit()


if __name__ == "__main__":
    for name, test in list(globals().items()):
        if name.startswith("test_"):
            test()
            print("ok", name)
    if sys.platform == "win32":
        import ctypes
        sys.stdout.reconfigure(encoding="utf-8")
        ctypes.WinDLL("user32").SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        parts = {"form": lambda: live_form(Driver()), "browser": lambda: live_browser(Driver()), "game": lambda: live_game(Driver()), "app": live_app}
        for part in sys.argv[1:] or parts:
            parts[part]()
