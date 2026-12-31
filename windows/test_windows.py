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
from contextlib import contextmanager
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


def test_pointer_actions():
    from unittest.mock import Mock, patch

    h = H.Hands.__new__(H.Hands)
    h.safety, h.versions = H.Safety(), H.Versions()
    h.safety.begin(1)
    h.away = Mock(return_value=False)
    h.look, h.press_element, h.mouse = Mock(), Mock(), Mock()
    control = Mock()
    control.CurrentBoundingRectangle = H.wintypes.RECT(10, 20, 30, 60)
    element, = h.versions.add([H.Node((1,), "AXButton", "open", (10, 20, 30, 60), control)])
    h.click({"element": element}, False, 1)
    h.press_element.assert_called_once()
    h.click({"element": element, "button": "right"}, False, 1)
    h.press_element.assert_called_once()
    h.mouse.assert_called_once_with((20, 40), False, 1, button="right")
    fails(h.click, {"element": element, "button": "right", "double": True}, False, 1)
    fails(h.click, {"element": element, "button": "middle"}, False, 1)
    fails(h.click, {"element": element, "button": "right"}, True, 1)

    version = h.versions.add_shot(H.Shot(100, 50, 200, 100, 1))
    h.point = Mock(return_value=(110, 70))
    args = dict(version=version, x=10, y=20, direction="left")
    h.scroll(args, 1)
    h.point.assert_called_once_with(args)
    h.mouse.assert_called_with((110, 70), False, 1, (0x1000, -400))
    h.scroll(dict(element=element, direction="up", amount=1), 1)
    h.mouse.assert_called_with((20, 40), False, 1, (0x800, 40))
    with patch.object(H, "frame", return_value=(0, 0, 200, 100)):
        h.require_target = Mock()
        h.scroll(dict(direction="down", amount=100), 1)
        h.mouse.assert_called_with((100, 50), False, 1, (0x800, -4000))
    h.mouse.reset_mock()
    for bad in ({"element": element}, {"direction": "sideways"}, {"amount": 0}, {"amount": 101}, {"amount": True}):
        fails(h.scroll, args | bad, 1)
    for missing in ("x", "y", "version"):
        fails(h.scroll, {k: v for k, v in args.items() if k != missing}, 1)
    h.point.side_effect = H.Failure(H.STALE)
    fails(h.scroll, args, 1)
    h.away.return_value = True
    assert fails(h.scroll, args, 1) == H.NEEDS_FRONT
    h.mouse.assert_not_called()


def test_mouse_events():
    from unittest.mock import Mock, patch

    h = H.Hands.__new__(H.Hands)
    h.safety = H.Safety()
    h.safety.begin(1)
    h.covers = Mock(return_value=False)
    h.require_target = Mock()
    h.require_target.return_value.owns.side_effect = lambda hwnd: hwnd == 1
    with patch.object(H, "user32", create=True) as api, patch.object(H, "send") as send, patch.object(time, "sleep"):
        api.GetAncestor.return_value = api.GetForegroundWindow.return_value = 1
        # Mock GetCursorPos leaves the zero-initialized POINT at (0, 0).
        h.mouse((0, 0), False, 1, button="right")
        assert [e.u.mouse.flags for e in send.call_args.args[0]] == [8, 16]
        send.reset_mock()
        api.GetForegroundWindow.side_effect = [1, 2]
        fails(lambda: h.mouse((0, 0), False, 1, button="right"))
        api.GetForegroundWindow.side_effect = None
        fails(h.mouse, (1, 2), False, 1, (0x1000, 400))
        send.assert_not_called()


def test_listing():
    items = [{"node": node(1, "회의 시간 변경 박지훈", "AXCell", (0, 0, 100, 20))}, {"node": node(2, "박지훈", "AXStaticText", (50, 0, 90, 20))},
             {"node": node(3, "박지훈", "AXStaticText", (0, 40, 90, 60))}, {"node": node(4, "", "AXImage")}, {"node": node(5, "비밀번호", "AXTextField"), "password": True},
             {"node": node(6, "이름", "AXTextField"), "value": 'a"b\nc', "focused": True}, {"node": node(7, "켜기", "AXCheckBox"), "value": 1, "disabled": True}]
    nodes, lines, cut = H.listing(items)
    assert lines == ['textfield "이름" value="a\'b⏎c" focused', 'cell "회의 시간 변경 박지훈"', 'text "박지훈"', 'textfield "비밀번호" (password, hidden)',
                     'checkbox "켜기" value=1 disabled'] and not cut and len(nodes) == 5, lines
    # A dialog at the end of a long page is read although the page uses up the budget.
    long = [{"node": node(i, f"mail {i} " + "x" * 100)} for i in range(1000)] + [{"node": node(5000, "제목", "AXTextField"), "focused": True}]
    _, lines, cut = H.listing(long)
    assert cut and lines[0] == 'textfield "제목" focused' and len(lines) < 300


def test_names():
    apps = {"Google Chrome": 1, "chrome.exe": 1, "Microsoft Teams": 2, "ms-teams.exe": 2, "Visual Studio Code": 3}
    assert H.best_match("google chrome", apps) == 1 and H.best_match("Chrome", apps) == 1 and H.best_match("teams", apps) == 2
    assert H.best_match("notion", apps) is None and H.best_match("", apps) is None
    assert H.is_terminal("WindowsTerminal.exe") and H.is_terminal("Code.exe") and not H.is_terminal("chrome.exe")
    assert H.is_terminal("") and H.is_terminal("python.exe", "ConsoleWindowClass") and not H.is_terminal("chrome.exe", "Chrome_WidgetWin_1")
    assert H.is_private("1Password") and not H.is_private("Google Chrome")
    from types import SimpleNamespace
    vault = SimpleNamespace(focus_only=False, require_target=lambda: SimpleNamespace(name="1Password", exe="1Password.exe"))
    assert H.SCOPE_ERROR in fails(H.Hands.capture, vault, None)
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


def offline_hands():
    import threading
    from unittest.mock import Mock
    h = H.Hands.__new__(H.Hands)
    h._uia_thread = threading.current_thread()
    h.safety, h.versions, h.pictures, h.player = H.Safety(), H.Versions(), {}, None
    h.auto, h.cache, h.com = Mock(), Mock(), OSError
    h.priority_filters = ()
    h.has_draft = lambda: False
    h.safety.begin(7)
    return h


@contextmanager
def pointer_backend(*, front=12):
    from types import SimpleNamespace
    from unittest.mock import Mock, patch

    h = offline_hands()
    h.begin_task(7, H.App(12, 34, 'normal.exe', 'Normal', r'C:\normal.exe'))
    windows = {number: Mock() for number in (12, 13)}
    for number, root in windows.items():
        root.GetRuntimeId.return_value = [number]
    area = Mock(CachedBoundingRectangle=H.wintypes.RECT(0, 0, 40, 40))
    pattern = area.GetCurrentPattern.return_value.QueryInterface.return_value
    windows[12].FindAllBuildCache.return_value = SimpleNamespace(Length=1, GetElement=lambda _: area)
    h.visible, h.uia, h.covers = Mock(), Mock(), Mock(return_value=False)
    h.look = Mock(return_value='app: Normal\nwindow: Test')
    h.auto.ElementFromHandle.side_effect = windows.get
    h.auto.CompareElements.side_effect = lambda a, b: a is b
    s = SimpleNamespace(front=front, under=None, cursor=(0, 0), effects=[], on_sleep=lambda _: None,
                        pattern=pattern, windows=windows, area=area, parent=windows[12])
    h.auto.RawViewWalker.GetParentElement.side_effect = lambda e: s.parent if e is area else None

    def cursor(point):
        point._obj.x, point._obj.y = s.cursor
        return True

    def move(x, y):
        s.cursor = x, y
        return True

    def send(n, block, _):
        s.effects.append((s.front, [(e.u.mouse.flags, e.u.mouse.data) for e in block]))
        return n

    with (patch.object(H, 'user32', create=True) as api, patch.object(H, 'time') as clock,
          patch.object(H, 'pid_of', side_effect=lambda hwnd: {12: 34, 13: 34, 99: 50}.get(hwnd, 0)),
          patch.object(H, 'frame', return_value=(0, 0, 40, 40)), patch.object(H, 'window_class', return_value=''),
          patch.object(H, 'bring_to_front') as visit):
        api.IsWindow.side_effect = api.IsWindowVisible.side_effect = lambda hwnd: hwnd in (12, 13, 99)
        api.GetForegroundWindow.side_effect = lambda: s.front
        api.GetAncestor.side_effect = lambda hwnd, _: hwnd
        api.WindowFromPoint.side_effect = lambda _: s.front if s.under is None else s.under
        api.GetCursorPos.side_effect, api.SetCursorPos.side_effect = cursor, move
        api.SendInput.side_effect = send
        clock.monotonic.return_value = 100
        clock.sleep.side_effect = lambda seconds: s.on_sleep(seconds)
        s.visit = visit
        yield h, s


def test_pointer_approval_recheck_and_dispatch_pin():
    import agent as core
    from unittest.mock import patch

    async def check(tool, change):
        with pointer_backend() as (h, s):
            describes, actions, questions = [], [], []
            version = h.versions.add_shot(H.Shot(0, 0, 40, 40, 1))
            h.point = lambda a: h.versions.shot(a['version']).point(a['x'], a['y'])
            args = (dict(direction='down', amount=3) if tool == 'scroll' else
                    dict(button='right', version=version, x=20, y=20))
            args['then'] = 'nothing'

            def emit(m):
                if m['type'] == 'approve':
                    questions.append(m)
                    if change == 'approval':
                        s.front = 13
                    reply = dict(type='reply', id=m['id'], task=7, text='응')
                elif m['type'] == 'call':
                    if m['tool'] == tool and change == 'dispatch':
                        s.front = 13
                    reply = dict(type='result', id=m['id'], task=7, **h.run(m['tool'], m['args'], 7))
                    (describes if m['tool'] == 'describe' else actions).append(reply)
                else:
                    return
                asyncio.get_running_loop().call_soon(lambda: asyncio.create_task(agent.handle(reply)))

            agent = core.Agent(emit, task=7, mode='every', stopped=False)
            try:
                await agent.act(tool, args)
            except core.Refused as error:
                assert change and 'changed' in str(error), (change, error)
            else:
                assert not change, (change, s.effects)
            assert len(questions) == 1 and len(describes) == 2 and all(r['ok'] for r in describes)
            a, b = (r['info'] for r in describes)
            assert a['app'] == b['app'] and a['terminal'] == b['terminal'] is False
            if change == 'approval':
                assert h.target.hwnd == 13 and a != b and not actions and not s.effects
            elif change == 'dispatch':
                assert h.target.hwnd == 12 and a == b and len(actions) == 1 and not s.effects
            else:
                assert a == b and len(actions) == 1
                expected = [(0x800, (-120) & 0xFFFFFFFF)] if tool == 'scroll' else [(8, 0), (16, 0)]
                assert s.effects == [(12, expected)]

    with patch.object(core, 'WINDOWS', True):
        for tool in ('scroll', 'click'):
            for change in ('approval', 'dispatch', None):
                asyncio.run(check(tool, change))


def test_pointer_dispatch_keeps_foreground_and_stale_target_guards():
    for issue in ('rid', 'version', 'hit test', 'during move', 'root replacement'):
        with pointer_backend() as (h, s):
            if issue == 'rid':
                element, = h.versions.add([node(1, 'synthetic')])
                tool, args = 'click', dict(element=element, button='right')
            elif issue == 'version':
                tool = 'scroll'
                args = dict(direction='right', version=h.versions.add_shot(H.Shot(0, 0, 40, 40, 1)), x=20, y=20)
            else:
                tool, args = 'scroll', dict(direction='right', amount=3)
            assert h.run('describe', dict(tool=tool, **args), 7)['ok']
            if issue in ('rid', 'version'):
                h.versions.invalidate()
            elif issue == 'hit test':
                s.under = 13
            elif issue == 'during move':
                s.on_sleep = lambda seconds: setattr(s, 'front', 13) if seconds == 0.02 else None
            else:
                from unittest.mock import Mock
                s.windows[12] = Mock(GetRuntimeId=lambda: [12])
            reply = h.run(tool, dict(args, then='nothing'), 7)
            assert not reply['ok'] and not s.effects and h.target.hwnd == 12, (issue, reply)
            if issue in ('rid', 'version'):
                assert reply['text'] == H.STALE, reply
            s.visit.assert_not_called()


def test_background_scroll_axes_count_and_cancellation():
    from unittest.mock import call

    for direction, axis, pair in (('left', H.SCROLL_X, (1, 2)), ('right', H.SCROLL_X, (4, 2)),
                                  ('up', H.SCROLL_Y, (2, 1)), ('down', H.SCROLL_Y, (2, 4))):
        for stop in (None, 'cancel', 'same-process switch'):
            with pointer_backend(front=99) as (h, s):
                args = dict(direction=direction, amount=3)
                assert h.run('describe', dict(tool='scroll', **args), 7)['ok']
                if stop == 'cancel':
                    s.pattern.Scroll.side_effect = lambda *_: h.safety.block(7)
                elif stop:
                    s.pattern.Scroll.side_effect = lambda *_: setattr(s, 'front', 13)
                reply = h.run('scroll', dict(args, visit=True, then='nothing'), 7)
                assert reply['ok'] == (stop is None), reply
                h.auto.CreatePropertyCondition.assert_called_once_with(axis, True)
                assert s.pattern.Scroll.call_args_list == [call(*pair)] * (1 if stop else 3)
                assert not s.effects and h.target.hwnd == 12
                s.visit.assert_not_called()


def test_background_scroll_rechecks_area_under_live_root_each_tick():
    from unittest.mock import call

    for change in ('reparent', 'probe failure', 'cancel in probe', 'epoch in probe', 'cycle'):
        with pointer_backend(front=99) as (h, s):
            args = dict(direction='down', amount=3)
            assert h.run('describe', dict(tool='scroll', **args), 7)['ok']
            root, epoch = s.windows[12], h.safety.epoch

            def parent(e):
                if not s.pattern.Scroll.called:
                    return root
                if change == 'reparent':
                    return s.windows[13] if e is s.area else None
                if change == 'probe failure':
                    raise OSError('live ancestry unavailable')
                if change == 'cancel in probe':
                    h.safety.block(7)
                if change == 'epoch in probe':
                    h.safety.intervened()
                    h.safety.needs_look = False
                return s.area if change == 'cycle' else root

            walker = h.auto.RawViewWalker.GetParentElement
            walker.side_effect = parent
            reply = h.run('scroll', dict(args, visit=True, then='nothing'), 7)
            assert s.pattern.Scroll.call_args_list == [call(2, 4)], (change, reply)
            assert not reply['ok'] and not s.effects and s.front == 99 and s.windows[12] is root
            if change in ('reparent', 'probe failure', 'cycle'):
                assert h.safety.epoch == epoch
            if change == 'cycle':
                assert walker.call_count == 81  # first hop, then 80 bounded probes
            root.FindAllBuildCache.assert_called_once()
            s.visit.assert_not_called()


def test_background_scroll_foreground_change_without_visit_does_not_restore():
    for preexisting in (None, (99, 7)):
        with pointer_backend(front=99) as (h, s):
            h.visit = preexisting
            args = dict(direction='down', amount=3)
            assert h.run('describe', dict(tool='scroll', **args), 7)['ok']
            s.pattern.Scroll.side_effect = lambda *_: setattr(s, 'front', 12)
            reply = h.run('scroll', dict(args, visit=True, then='nothing'), 7)
            assert reply['ok'] and s.pattern.Scroll.call_count == 3 and not s.effects, reply
            assert h.visit is preexisting and s.front == 12
            s.visit.assert_not_called()


def test_pointer_temporary_visit_restores_only_while_still_owned():
    for change in (None, 'cancel', 'other foreground'):
        with pointer_backend(front=99) as (h, s):
            h.visit = (98, 7)  # a longer task-owned visit already exists
            s.windows[12].FindAllBuildCache.return_value.Length = 0
            args = dict(direction='down', amount=3)
            assert h.run('describe', dict(tool='scroll', **args), 7)['ok']

            def bring(hwnd, guard):
                guard()
                s.front = hwnd
                return True

            def sleep(seconds):
                if seconds == 0.03 and s.effects:
                    if change == 'cancel':
                        h.safety.block(7)
                    elif change == 'other foreground':
                        s.front = 13

            s.visit.side_effect, s.on_sleep = bring, sleep
            reply = h.run('scroll', dict(args, visit=True, then='nothing'), 7)
            assert reply['ok'] == (change != 'cancel') and len(s.effects) == 1, (change, reply)
            assert [c.args[0] for c in s.visit.call_args_list] == ([12] if change else [12, 99])
            assert h.visit == (98, 7)


def test_pointer_deferred_visit_requires_verified_activation():
    from unittest.mock import Mock

    for outcome in ('failed', 'wrong window', 'reused hwnd', 'epoch changed', 'success'):
        for prior in (None, (98, 7)) if outcome != 'success' else (None,):
            with pointer_backend(front=99) as (h, s):
                h.visit = prior
                s.windows[12].FindAllBuildCache.return_value.Length = 0
                args = dict(direction='down', amount=3)
                assert h.run('describe', dict(tool='scroll', **args), 7)['ok']
                observed_records = []

                def activate(hwnd, guard):
                    guard()
                    observed_records.append(h.visit)
                    if hwnd == 12:
                        if outcome == 'failed':
                            return False
                        s.front = 13 if outcome == 'wrong window' else 12
                        if outcome == 'reused hwnd':
                            s.windows[12] = Mock(GetRuntimeId=lambda: [12])
                        if outcome == 'epoch changed':
                            h.safety.intervened()
                            h.safety.needs_look = False
                    else:
                        s.front = hwnd
                    return True

                s.visit.side_effect = activate
                reply = h.run('scroll', dict(args, visit=True, then='nothing'), 7)
                assert observed_records == [prior], (outcome, observed_records)
                assert [c.args[0] for c in s.visit.call_args_list] == [12]
                if outcome == 'success':
                    assert reply['ok'] and len(s.effects) == 1 and h.visit == (99, 7), reply
                else:
                    assert not reply['ok'] and not s.effects and h.visit is prior, (outcome, reply, h.visit)
                if prior is not None:
                    continue  # the earlier verified visit is still owned by the task
                s.front = 12  # even a later, independent foreground change must not revive a failed visit
                h.safety.block(7)  # normal task completion blocks new effects before restoration
                h.return_to_user(7)
                assert [c.args[0] for c in s.visit.call_args_list] == ([12, 99] if outcome == 'success' else [12])
                assert h.visit is None


def test_open_stages_restore_for_existing_and_new_windows():
    from unittest.mock import Mock, patch

    for launch in (False, True):
        for outcome in ('failed', 'unverified', 'success'):
            with pointer_backend(front=99) as (h, s):
                app = h.target
                h.find = Mock(return_value=(app.info, None if launch else app, 'offline'))

                def activate(hwnd, guard=lambda: None):
                    guard()
                    assert h.visit is None
                    if outcome == 'success':
                        s.front = 12
                    return outcome != 'failed'

                if launch:
                    def start(_):
                        if not activate(12):
                            raise OSError('mock launch failed')

                    with (patch.object(H.subprocess, 'Popen', side_effect=start),
                          patch.object(H, 'windows', side_effect=[[], [12]]),
                          patch.object(H, 'app_of', return_value=app)):
                        if outcome == 'failed':
                            try:
                                h.open('Normal', True, 7)
                            except OSError:
                                pass
                            else:
                                raise AssertionError('mock launch failure was not propagated')
                        else:
                            h.open('Normal', True, 7)
                else:
                    s.visit.side_effect = activate
                    if outcome == 'success':
                        h.open('Normal', True, 7)
                    else:
                        fails(h.open, 'Normal', True, 7)
                assert h.visit == ((99, 7) if outcome == 'success' else None), (launch, outcome)


@contextmanager
def typing_backend(*, away=False):
    from types import SimpleNamespace
    from unittest.mock import Mock, patch

    h = offline_hands()
    app = H.App(12, 34, 'normal.exe', 'Normal')
    h.begin_task(7, app)
    h.uia = Mock()

    def element(key, kind):
        e = Mock(CurrentControlType=kind, CurrentClassName='', CurrentIsPassword=False, CachedIsPassword=False,
                 CurrentIsEnabled=True, CurrentIsOffscreen=False, CurrentHasKeyboardFocus=True)
        e.GetRuntimeId.return_value = [key]
        e.GetCurrentPropertyValue.side_effect = lambda prop: prop == H.HAS_VALUE
        return e

    window, other_window = element(1, 50032), element(4, 50032)
    first, second = element(2, 50004), element(3, 50004)
    state = SimpleNamespace(front=99 if away else 12, focus=first, window=window, first=first,
                            second=second, value='original', reads=0, on_read=lambda: None,
                            on_send=lambda: None, batches=[], writes=[], visits=[],
                            send_counts=[], requested=[], accepted=[], held=set())
    h.auto.ElementFromHandle.side_effect = lambda hwnd: state.window if hwnd == 12 else other_window
    h.auto.GetFocusedElement.side_effect = lambda: state.focus
    h.auto.CompareElements.side_effect = lambda a, b: a is b
    h.auto.RawViewWalker.GetParentElement.side_effect = lambda e: state.window if e in (first, second) else None
    def focused():
        e = h.auto.GetFocusedElement()
        return H.Node(tuple(e.GetRuntimeId()), 'AXTextField', 'Field', element=e)

    h.focused = focused
    h.clicked = H.Node((2,), 'AXTextField', 'Field', element=first)

    class Value:
        CurrentIsReadOnly = False

        @property
        def CurrentValue(self):
            state.reads += 1
            before = state.value
            state.on_read()
            return before

        def SetValue(self, text):
            state.writes.append(text)
            state.value = text

    first.GetCurrentPattern.return_value.QueryInterface.return_value = Value()
    first.SetFocus.side_effect = lambda: setattr(state, 'focus', first)

    def visit(hwnd, guard):
        guard()
        state.visits.append(hwnd)
        state.front, state.focus = hwnd, second  # a visit may initially focus a different field
        return True

    def send(n, block, _):
        events = [(e.u.key.vk, e.u.key.scan, e.u.key.flags) for e in block]
        assert all(e.u.key.extra == H.MARK for e in block)
        state.requested.append(events)
        state.batches.append((state.front, state.focus, [(e.u.key.scan, e.u.key.flags) for e in block]))
        count = state.send_counts.pop(0) if state.send_counts else n
        if isinstance(count, Exception):
            raise count
        state.accepted.append(events[:count])
        state.on_send()
        return count

    with (patch.object(H, 'time') as clock, patch.object(H, 'user32', create=True) as api,
          patch.object(H, 'pid_of', side_effect=lambda hwnd: {12: 34, 13: 34, 99: 80}.get(hwnd, 0)),
          patch.object(H, 'window_class', return_value=''), patch.object(H, 'bring_to_front', side_effect=visit)):
        clock.monotonic.return_value = 100
        api.GetForegroundWindow.side_effect = lambda: state.front
        api.GetAncestor.side_effect = lambda hwnd, _: hwnd
        api.IsWindow.return_value = api.IsWindowVisible.return_value = True
        api.MapVirtualKeyW.return_value = 0
        api.GetAsyncKeyState.side_effect = lambda vk: 0x8000 if vk in state.held else 0
        api.SendInput.side_effect = send
        state.clock = clock
        yield h, state


def approve_typing(h):
    result = h.run('describe', {'tool': 'type_text'}, 7)
    assert result['ok'], result
    return result['info']


def run_typing(h, text='x' * 41, **args):
    return h.run('type_text', {'text': text, 'then': 'nothing', **args}, 7)


def test_typing_field_switch_before_first_batch():
    from unittest.mock import patch

    with typing_backend() as (h, s):
        approve_typing(h)

        def switch_after_sampling_focus():
            previous, s.focus = s.focus, s.second
            return previous

        h.auto.GetFocusedElement.side_effect = switch_after_sampling_focus
        result = run_typing(h)
        assert not result['ok'] and not s.batches and not s.visits and not s.writes, result

    with typing_backend() as (h, s):
        approve_typing(h)
        char_event = H.char_event

        def switch(*args):
            s.focus = s.second
            return char_event(*args)

        with patch.object(H, 'char_event', side_effect=switch):
            result = run_typing(h)
        assert not result['ok'] and not s.batches and not s.visits and not s.writes, result
        assert h.described == (2,)


def test_typing_does_not_adopt_second_same_app_hwnd():
    from unittest.mock import patch

    for away in (False, True):
        with typing_backend(away=away) as (h, s):
            approve_typing(h)
            s.front = 13
            result = run_typing(h, visit=True)
            assert not result['ok'] and h.target.hwnd == h.safety.target == 12, result
            assert not s.batches and not s.visits and not s.writes
    with typing_backend(away=True) as (h, s):
        approve_typing(h)

        def wrong_window(hwnd, guard):
            guard()
            s.visits.append(hwnd)
            s.front = 13
            return True

        with patch.object(H, 'bring_to_front', side_effect=wrong_window):
            result = run_typing(h, 'a\nb', visit=True)
        assert not result['ok'] and s.visits == [12] and not s.batches and not s.writes, result
        s.first.SetFocus.assert_not_called()


def test_typing_approval_identity_survives_only_unchanged_descriptions():
    with typing_backend() as (h, s):
        info = approve_typing(h)
        assert approve_typing(h) == info
        s.second.GetRuntimeId.return_value = [2]  # same key and label do not prove identity
        s.focus = s.second
        assert approve_typing(h) != info


def test_typing_stops_between_batches_on_change():
    for change in ('cancel', 'epoch', 'focus', 'password', 'window', 'draft'):
        with typing_backend() as (h, s):
            approve_typing(h)

            def after_batch():
                if change == 'cancel':
                    h.safety.block(7)
                elif change == 'epoch':
                    h.safety.intervened()
                    h.safety.needs_look = False
                elif change == 'focus':
                    s.focus = s.second
                elif change == 'password':
                    s.first.CurrentIsPassword = True
                elif change == 'window':
                    s.front = 13
                else:
                    h.has_draft = lambda: True

            s.on_send = after_batch
            result = run_typing(h)
            assert not result['ok'] and len(s.batches) == 1, (change, result)
            assert_partial_typing(result, 80)
            hwnd, field, events = s.batches[0]
            assert hwnd == 12 and field is s.first and len(events) == 80


def assert_partial_typing(result, count):
    assert not result['ok'] and f'accepted {count} typing events' in result['text'], result
    assert 'Possible partial input' in result['text'] and 'Do not retry or replay' in result['text'], result
    assert 'inspection' in result['text'], result


def test_typing_short_unicode_prefix_and_zero_counts():
    for counts, expected, batches in (([0], 0, 1), ([2], 2, 1), ([80, 0], 80, 2), ([80, 2], 82, 2)):
        with typing_backend() as (h, s):
            approve_typing(h)
            s.send_counts = counts.copy()
            result = run_typing(h, 'abc' * 40, visit=True)
            if expected:
                assert_partial_typing(result, expected)
            else:
                assert not result['ok'] and 'did not accept any' in result['text'], result
                assert 'partial' not in result['text']
            assert len(s.requested) == batches and sum(map(len, s.accepted)) == expected
            assert not s.visits and not s.writes and not s.send_counts

    with typing_backend() as (h, s):
        approve_typing(h)
        s.send_counts = [1]
        assert_partial_typing(run_typing(h, 'ab'), 1)
        assert s.accepted == [[(0, ord('a'), 4)], [(0, ord('a'), 6)]]


def test_typing_shift_enter_prefix_cleanup():
    shift, enter = H.VK['shift'], H.VK['enter']
    chord = [(shift, 0, 0), (enter, 0, 0), (enter, 0, 2), (shift, 0, 2)]
    for count, cleanup in enumerate(([], [[chord[3]]], [[chord[2]], [chord[3]]], [[chord[3]]], [])):
        with typing_backend() as (h, s):
            approve_typing(h)
            s.send_counts = [count]
            # Cleanup must not depend on continued focus or permission to type.
            if count in (1, 2, 3):
                s.on_send = lambda: h.safety.block(7)
            result = run_typing(h, '\n')
            if count == 4:
                assert result['ok'], result
            elif count:
                assert_partial_typing(result, count)
            else:
                assert not result['ok'] and 'did not accept any' in result['text'], result
            assert s.requested == [chord, *cleanup] and s.accepted == [chord[:count], *cleanup]

    for key in (shift, enter):
        with typing_backend() as (h, s):
            approve_typing(h)
            s.held.add(key)
            result = run_typing(h, '\n', visit=True)
            assert not result['ok'] and 'holding Shift or Enter' in result['text'], result
            assert not s.requested and not s.visits


def test_typing_rechecks_shift_and_enter_after_final_field_probe():
    for key in (H.VK['shift'], H.VK['enter']):
        with typing_backend() as (h, s):
            approve_typing(h)
            epoch = h.safety.epoch
            s.send_counts = [1]  # if called, the batch would accept only Shift down
            probes = 0

            def focused():
                nonlocal probes
                probes += 1
                if probes == 4:  # last live focus read of the batch's final UIA guard
                    s.held.add(key)
                return s.first

            h.auto.GetFocusedElement.side_effect = focused
            result = run_typing(h, '\n', visit=True)
            assert probes == 4 and h.safety.epoch == epoch and s.focus is s.first
            assert not result['ok'] and 'holding Shift or Enter' in result['text'], result
            assert not s.requested and not s.accepted and s.send_counts == [1]
            assert not s.visits and not s.writes


def test_typing_cleanup_failure_still_attempts_other_owned_release():
    shift_up, enter_up = (H.VK['shift'], 0, 2), (H.VK['enter'], 0, 2)
    with typing_backend() as (h, s):
        approve_typing(h)
        s.send_counts = [2, 0, 1, OSError('release failed')]
        result = run_typing(h, '\n' + 'x' * 45, visit=True)
        assert_partial_typing(result, 2)
        assert 'a synthetic key may still be down' in result['text'], result
        assert s.requested[1:] == [[enter_up], [shift_up], [enter_up]]
        assert not s.send_counts and not s.writes and not s.visits


def test_typing_late_error_keeps_accepted_count():
    with typing_backend() as (h, s):
        approve_typing(h)
        s.send_counts = [80, OSError('second batch failed')]
        assert_partial_typing(run_typing(h, 'x' * 90), 80)
        assert len(s.requested) == 2 and len(s.accepted) == 1
    with typing_backend() as (h, s):
        approve_typing(h)
        s.clock.sleep.side_effect = lambda seconds: h.safety.block(7) if seconds == 0.03 else None
        assert_partial_typing(run_typing(h, 'x'), 2)
        assert len(s.requested) == 1


def test_typing_background_preserves_newer_value():
    with typing_backend(away=True) as (h, s):
        approve_typing(h)
        s.on_read = lambda: setattr(s, 'value', 'newer edit')
        result = run_typing(h, 'append', visit=True)
        assert not result['ok'] and 'value changed' in result['text'], result
        assert s.reads == 2 and s.value == 'newer edit' and not s.writes and not s.batches and not s.visits


def test_typing_background_does_not_fall_back_on_stale_identity():
    from unittest.mock import Mock

    for replaced in ('field', 'window'):
        with typing_backend(away=True) as (h, s):
            approve_typing(h)

            def stale():
                if replaced == 'field':
                    s.first.GetRuntimeId.side_effect = OSError('element unavailable')
                else:
                    s.window = Mock()
                    s.window.GetRuntimeId.return_value = [1]  # reused HWND and runtime ID

            s.on_read = stale
            result = run_typing(h, 'append', visit=True)
            assert not result['ok'] and s.reads == 1, result
            assert not s.writes and not s.batches and not s.visits


def test_typing_background_rechecks_safety_after_final_read():
    with typing_backend(away=True) as (h, s):
        approve_typing(h)

        def stop():
            if s.reads == 2:
                h.safety.block(7)

        s.on_read = stop
        result = run_typing(h, 'append', visit=True)
        assert not result['ok'] and 'stopped' in result['text'], result
        assert s.reads == 2 and s.value == 'original' and not s.writes and not s.batches and not s.visits


def test_typing_unchanged_foreground_background_and_visit():
    with typing_backend() as (h, s):
        approve_typing(h)
        assert run_typing(h, 'x' * 40 + '👋\r\nx')['ok']
        assert all(hwnd == 12 and field is s.first for hwnd, field, _ in s.batches)
        assert len(s.batches) == 2 and len(s.batches[0][2]) == 80
        assert s.batches[1][2][:4] == [(0xD83D, 4), (0xDC4B, 4), (0xD83D, 6), (0xDC4B, 6)]
        assert not s.writes and not s.visits
    with typing_backend(away=True) as (h, s):
        approve_typing(h)
        assert run_typing(h, 'append')['ok']
        assert s.writes == ['originalappend'] and s.reads == 3 and not s.visits and not s.batches
    for refocused in (True, False):
        with typing_backend(away=True) as (h, s):
            approve_typing(h)
            if not refocused:
                s.first.SetFocus.side_effect = None
            result = run_typing(h, 'a\nb', visit=True)
            assert result['ok'] == refocused and s.visits == [12] and not s.writes, (refocused, result)
            s.first.SetFocus.assert_called_once()
            assert len(s.batches) == int(refocused)
            if refocused:
                assert s.batches[0][:2] == (12, s.first)


@contextmanager
def key_backend(*, front=12, with_target=True):
    from types import SimpleNamespace
    from unittest.mock import Mock, patch

    h = offline_hands()
    app = H.App(12, 34, 'normal.exe', 'Normal')
    window = Mock()
    focus = Mock(CurrentClassName='Normal', CurrentIsPassword=False, CachedIsPassword=False)
    window.GetRuntimeId.return_value, focus.GetRuntimeId.return_value = [1], [2]
    h.auto.ElementFromHandle.return_value = window
    h.auto.GetFocusedElement.return_value = focus
    h.auto.CompareElements.side_effect = lambda a, b: a is b
    h.auto.RawViewWalker.GetParentElement.side_effect = lambda e: window if e is focus else None
    h.focused = Mock(return_value=H.Node((2,), 'AXButton', '', element=focus))
    h.look, h.shoot, h.come_forward = Mock(), Mock(), Mock()
    h.begin_task(7, app if with_target else None)
    h.described = (2,)
    state = SimpleNamespace(now=100.0, on_sleep=lambda: None, on_send=lambda *_: None, events=[], focus=focus, window=window)

    def sleep(seconds):
        assert seconds > 0
        state.now += seconds
        state.on_sleep()

    def send(n, block, _):
        events = [(e.u.key.vk, e.u.key.flags) for e in block]
        state.events.append((round((state.now - 100) * 1000), events))
        state.on_send(events)
        return n

    with (patch.object(H, 'time') as clock, patch.object(H, 'user32', create=True) as api,
          patch.object(H, 'pid_of', return_value=34), patch.object(H, 'window_class', return_value='Normal')):
        clock.monotonic.side_effect = lambda: state.now
        clock.sleep.side_effect = sleep
        api.GetForegroundWindow.return_value = front
        api.GetAncestor.side_effect = lambda hwnd, _: hwnd
        api.IsWindow.return_value = api.IsWindowVisible.return_value = True
        api.GetAsyncKeyState.return_value = api.MapVirtualKeyW.return_value = 0
        api.SendInput.side_effect = send
        yield h, state, api


def test_wait_only_keys():
    from unittest.mock import Mock, patch

    args = {'keys': [], 'leadingWaitMs': 10_000, 'visit': True, 'then': 'screenshot'}
    for with_target in (False, True):
        with key_backend(front=99, with_target=with_target) as (h, clock, api), patch.object(H, 'OwnedInput') as owned:
            h.player = Mock()
            assert h.run('describe', {'tool': 'press_keys', **args}, 7)['ok']
            assert h.run('press_keys', args, 7)['ok']
            assert round((clock.now - 100) * 1000) == 10_000 and not clock.events
            assert not api.mock_calls and not h.auto.mock_calls
            for untouched in (owned, h.player.stop, h.focused, h.come_forward, h.shoot, h.look):
                untouched.assert_not_called()

            clock.on_sleep = lambda: h.safety.set_draft(7, True)
            result = h.run('press_keys', args, 7)
            assert not result['ok'] and h.safety.paused and not api.mock_calls and not h.auto.mock_calls


def test_key_timing_preflight():
    from unittest.mock import Mock

    args = {'keys': ['a', 'b'], 'then': 'nothing'}
    invalid = [
        {'keys': wrong} for wrong in (None, 'a', [], [True], ['a', 'wait@100'], ['a', 'CTRL+b'],
                                    ['alt+ctrl+b'], ['ctrl+ctrl+b'], ['a'] * 61)
    ] + [
        {'leadingWaitMs': n} for n in (None, True, False, -1, 0, 1.0, '1', 10_001)
    ] + [
        {field: bad} for field, limit in (('holds', 3000), ('waits', 10_000))
        for bad in (None, '00', (0, 0), [], [0], [0, 0, 0], [0, True], [0, 1.0], [0, '1'], [0, -1], [0, limit + 1])
    ] + [
        {'leadingWaitMs': 1, 'holds': [3000, 0], 'waits': [0, 7000]},
        {'waits': [5000, 5001]}, {'keys': [], 'leadingWaitMs': 5, 'holds': [0]},
    ]
    with key_backend() as (h, clock, api):
        h.player = Mock()
        for bad in invalid:
            for tool, payload in [('press_keys', args | bad), ('describe', args | bad | {'tool': 'press_keys'})]:
                result = h.run(tool, payload, 7)
                assert not result['ok'], (payload, result)
        assert not h.run('press_keys', {}, 7)['ok']
        assert not h.run('press_key', {'key': 'a', 'holds': [1, 2]}, 7)['ok']
        assert not api.mock_calls and not h.auto.mock_calls and clock.now == 100
        h.player.stop.assert_not_called()


def test_loaded_timing_declaration():
    h = H.Hands.__new__(H.Hands)  # declaration is pure; no COM or input is opened
    assert h.timing_profile() == {'version': 1, 'wait': True, 'hold': False}
    h.timing_profile()['hold'] = True
    assert h.timing_profile()['hold'] is False
    plan = H._KeyPlan.parse('press_keys', {'keys': [], 'leadingWaitMs': 500})
    assert plan.leading == 500 and not plan.combos
    assert fails(H._KeyPlan.parse, 'press_keys', {'keys': ['right'], 'holds': [500]}) == H.KEY_HOLD_UNAVAILABLE


def test_positive_key_holds_rejected_before_effects():
    from unittest.mock import Mock

    with key_backend(front=99) as (h, clock, api):
        h.player = Mock()
        for tool, args in (
                ('press_keys', {'keys': ['right'], 'holds': [3000], 'visit': True}),
                ('press_keys', {'keys': ['a', 'right'], 'holds': [0, 1], 'waits': [20, 0]}),
                ('press_key', {'key': 'right', 'holds': [1]})):
            for op, payload in ((tool, args), ('describe', {'tool': tool, **args})):
                result = h.run(op, payload, 7)
                assert not result['ok'] and result['text'] == H.KEY_HOLD_UNAVAILABLE

        # Direct native calls and fabricated internal plans cannot bypass wire preflight.
        plan = H._KeyPlan(('right',), 0, (3000,), (0,), 3000)
        assert fails(h.act, 'press_keys', {'keys': ['right'], 'holds': [3000]}, 7) == H.KEY_HOLD_UNAVAILABLE
        assert fails(h.timed_keys, plan, 7) == H.KEY_HOLD_UNAVAILABLE
        try:
            h.act('press_keys', {'keys': ['right']}, 7, key_plan=plan)
            raise AssertionError('fabricated plan should fail')
        except H.Failure as e:
            assert str(e) == H.KEY_HOLD_UNAVAILABLE
        assert clock.now == 100 and not clock.events and not api.mock_calls and not h.auto.mock_calls
        h.come_forward.assert_not_called()
        h.player.stop.assert_not_called()


def test_key_timing_dispatch():
    with key_backend() as (h, clock, api):
        args = {'keys': ['ctrl+a', 'right', 'b'], 'leadingWaitMs': 75,
                'holds': [0, 0, 0], 'waits': [60, 0, 90], 'then': 'nothing'}
        result = h.run('press_keys', args, 7)
        assert result['ok'], result
        assert clock.events == [(75, [(17, 0), (65, 0), (65, 2), (17, 2)]),
                                (185, [(39, 1), (39, 3)]), (235, [(66, 0), (66, 2)])]
        assert round((clock.now - 100) * 1000) == 405
        h.come_forward.assert_not_called()
        api.SetForegroundWindow.assert_not_called()

    with key_backend() as (h, clock, _):
        # Untimed (including explicit zeros) keeps old pacing and can follow the
        # expected focus change between keys instead of using the timed pin.
        def move(events):
            if events == [(9, 2)]:
                h.focused.return_value = H.Node((3,), 'AXButton', '', element=clock.focus)

        clock.on_send = move
        assert h.run('press_keys', {'keys': ['tab', 'a'], 'holds': [0, 0], 'then': 'nothing'}, 7)['ok']
        assert clock.events == [(0, [(9, 0)]), (20, [(9, 2)]), (50, [(65, 0)]), (70, [(65, 2)])]

    with key_backend() as (h, clock, _):
        clock.focus.CurrentClassName = 'Edit'
        assert h.run('press_keys', {'keys': ['ctrl+a'], 'waits': [100], 'then': 'nothing'}, 7)['ok']
        assert (50, [(17, 0), (16, 0), (35, 1), (35, 3), (16, 2), (17, 2)]) in clock.events
        assert round((clock.now - 100) * 1000) == 230

    with key_backend() as (h, clock, _):
        args = {'key': 'a', 'leadingWaitMs': 1000, 'holds': [0], 'waits': [9000], 'then': 'nothing'}
        assert h.run('press_key', args, 7)['ok']  # the cap is explicit timing, not stroke overhead
        assert clock.events == [(1000, [(65, 0), (65, 2)])]
        assert round((clock.now - 100) * 1000) == 10_080


def test_timed_tap_batch_before_blocking_guard():
    import threading
    from concurrent.futures import ThreadPoolExecutor

    for combo, expected in (('a', [(65, 0), (65, 2)]),
                            ('ctrl+a', [(17, 0), (65, 0), (65, 2), (17, 2)])):
        with key_backend() as (h, clock, api), ThreadPoolExecutor(1) as worker:
            blocked, resume = threading.Event(), threading.Event()
            original = h.auto.ElementFromHandle.side_effect
            def window(hwnd):
                if clock.events:
                    blocked.set()
                    assert resume.wait(2)
                return original(hwnd) if original else clock.window

            h.auto.ElementFromHandle.side_effect = window

            def run():
                h._uia_thread = threading.current_thread()
                return h.run('press_keys', {'keys': [combo, 'b'], 'waits': [20, 0]}, 7)

            result = worker.submit(run)
            try:
                assert blocked.wait(2), 'guard did not block after the tap'
                assert [events for _, events in clock.events] == [expected]
                assert all(event.u.key.extra == H.MARK for event in api.SendInput.call_args.args[1])
                h.safety.block(7)
            finally:
                resume.set()
            assert not result.result(timeout=2)['ok']
            assert [events for _, events in clock.events] == [expected]


def test_timed_tap_partial_batch_cleanup():
    # A partial prefix of the ordered batch owns only downs not followed by an up.
    batch = [(17, 0), (65, 0), (65, 2), (17, 2)]
    for accepted in range(4):
        with key_backend() as (h, clock, api):
            actual = []

            def send(n, block, _):
                events = [(e.u.key.vk, e.u.key.flags) for e in block]
                assert all(e.u.key.extra == H.MARK for e in block)
                if not actual:
                    actual.append(events[:accepted])
                    h.safety.block(7)  # cancellation while the down batch is being published
                    return accepted
                actual.append(events)
                return n

            api.SendInput.side_effect = send
            result = h.run('press_keys', {'keys': ['ctrl+a', 'b'], 'waits': [1, 0]}, 7)
            assert not result['ok']
            cleanup = {0: [], 1: [[(17, 2)]], 2: [[(65, 2)], [(17, 2)]], 3: [[(17, 2)]]}[accepted]
            assert actual == [batch[:accepted], *cleanup]
            assert not clock.events

    with key_backend() as (h, _, api):
        api.GetAsyncKeyState.side_effect = lambda vk: 0x8000 if vk == 65 else 0
        result = h.run('press_keys', {'keys': ['ctrl+a'], 'waits': [1]}, 7)
        assert not result['ok'] and 'holding' in result['text']
        api.SendInput.assert_not_called()


def test_timed_keys_drop_tail_and_release():
    from unittest.mock import Mock

    arms = [
        lambda h, *_: h.safety.block(7),
        lambda h, *_: h.safety.intervened(),
        lambda h, *_: setattr(h, 'has_draft', lambda: True),
        lambda h, *_: h.safety.begin(8),
        lambda h, *_: (h.safety.set_paused(7, True), h.safety.set_paused(7, False), setattr(h.safety, 'needs_look', False)),
        lambda h, _, api: setattr(api.GetForegroundWindow, 'return_value', 13),  # same process is not enough
        lambda h, *_: h.set_target(H.App(13, 34, 'normal.exe', 'Normal')),
        lambda h, *_: setattr(h.auto.ElementFromHandle, 'return_value', Mock(GetRuntimeId=lambda: [1])),
        lambda h, *_: setattr(h.auto.GetFocusedElement, 'return_value', Mock(GetRuntimeId=lambda: [2])),
    ]
    for stop in arms:
        for threshold in (1, 90, 145, 220):  # leading, post-tap settle, between keys, trailing
            with key_backend() as (h, clock, api):
                def interrupt():
                    if (clock.now - 100) * 1000 >= threshold:
                        clock.on_sleep = lambda: None
                        stop(h, clock, api)

                clock.on_sleep = interrupt
                args = {'keys': ['ctrl+a', 'b'], 'leadingWaitMs': 75,
                        'holds': [0, 0], 'waits': [60, 100], 'then': 'nothing'}
                result = h.run('press_keys', args, 7)
                assert not result['ok'], (threshold, result)
                events = [events for _, events in clock.events]
                first = [[(17, 0), (65, 0), (65, 2), (17, 2)]]
                assert events == ([] if threshold == 1 else first if threshold != 220 else first + [[(66, 0), (66, 2)]]), events
                h.come_forward.assert_not_called()

    with key_backend(front=13) as (h, clock, _):
        assert not h.run('press_keys', {'keys': ['a'], 'waits': [10], 'visit': True}, 7)['ok']
        h.come_forward.assert_not_called()
        assert not clock.events

    with key_backend() as (h, clock, api):
        changed_focus = Mock(GetRuntimeId=lambda: [2])

        def move_during_preflight(vk):
            if vk == 66:
                h.auto.GetFocusedElement.return_value = changed_focus
            return 0

        api.GetAsyncKeyState.side_effect = move_during_preflight
        h.pictures[1] = 'stale after the first key'
        result = h.run('press_keys', {'keys': ['a', 'b'], 'waits': [10, 0]}, 7)
        assert not result['ok'] and not h.pictures
        assert [events for _, events in clock.events] == [[(65, 0), (65, 2)]]


def test_timed_keys_elapsed_bound():
    for jump_after_send in (False, True):
        with key_backend() as (h, clock, _):
            def oversleep():
                if not jump_after_send or clock.events:
                    clock.now += 30

            clock.on_sleep = oversleep
            result = h.run('press_keys', {'keys': ['a', 'b'], 'leadingWaitMs': 10, 'waits': [100, 0]}, 7)
            assert not result['ok'] and 'too long' in result['text']
            assert [events for _, events in clock.events] == ([[(65, 0), (65, 2)]] if jump_after_send else [])

    with key_backend() as (h, clock, api):
        def slow_preflight(vk):
            if vk == 66:  # native call blocks before the second down's final guard
                clock.now += 30
            return 0

        api.GetAsyncKeyState.side_effect = slow_preflight
        result = h.run('press_keys', {'keys': ['a', 'b'], 'waits': [10, 0]}, 7)
        assert not result['ok'] and 'too long' in result['text']
        assert [events for _, events in clock.events] == [[(65, 0), (65, 2)]]


def test_game_input():
    from unittest.mock import Mock, patch
    h = offline_hands()
    app = H.App(12, 34, 'game.exe', 'Game')
    h.focused = Mock(return_value=Mock(role='', element=Mock(CachedIsPassword=False)))
    args = dict(dx=-5, dy=9, keys=['w', 'shift'], button='right', duration_ms=1)
    with (patch.object(H, 'user32', create=True) as api, patch.object(H, 'pid_of', return_value=34),
          patch.object(H, 'window_class', return_value='game')):
        api.GetForegroundWindow.return_value = api.GetAncestor.return_value = 12
        api.GetAsyncKeyState.return_value = api.MapVirtualKeyW.return_value = 0
        events = []

        def receive(n, block, size):
            events.append([(e.u.key.vk, e.u.key.flags) if e.type else (e.u.mouse.flags, e.u.mouse.dx, e.u.mouse.dy) for e in block])
            return n

        api.SendInput.side_effect = receive
        run = lambda: h.run('game_input', args, 7)['ok']
        h.begin_task(7, app)
        assert not run()
        h.begin_task(7, app, game=True)
        for bad in [dict(dx=True), dict(dy=-1001), dict(duration_ms=2001), dict(keys=['w', 'w']), dict(keys=['ctrl'])]:
            assert not h.run('game_input', args | bad, 7)['ok']
        api.GetForegroundWindow.return_value = 13
        assert not run()
        api.GetForegroundWindow.return_value = 12
        for held in (2, 87, 16):
            api.GetAsyncKeyState.side_effect = lambda vk: 0x8000 if vk == held else 0
            assert not run()
        assert not events
        api.GetAsyncKeyState.side_effect = None
        assert run()
        assert events == [[(16, 0), (87, 0), (8, 0, 0), (1, -5, 9)], [(16, 0, 0)], [(87, 2)], [(16, 2)]]
        for stop in (lambda: h.safety.set_paused(7, True), h.safety.intervened, lambda: h.safety.block(7),
                     lambda: setattr(api.GetForegroundWindow, 'return_value', 13)):
            h.safety.begin(7)
            events.clear()
            with patch.object(time, 'sleep', side_effect=lambda _: stop()):
                assert not run()
            assert events[1:] == [[(16, 0, 0)], [(87, 2)], [(16, 2)]]
        api.GetForegroundWindow.return_value = 12
        events.clear()
        api.SendInput.side_effect = lambda n, block, size: 1 if n > 1 else receive(n, block, size)
        assert not run() and events == [[(16, 2)]]


def test_task_pause():
    h = offline_hands()
    s = h.safety
    assert not s.set_draft(6, True) and s.allows(7)
    assert s.set_draft(7, True) and not s.set_paused(7, False)
    assert s.set_draft(7, False) and not s.allows(7)
    assert s.set_paused(7, False) and s.needs_look
    fails(h.input_guard, 7)
    h.forget_after_intervention()
    h.input_guard(7)
    h.has_draft = lambda: True
    fails(h.input_guard, 7)
    assert s.paused
    s.begin(8)
    assert not s.set_paused(7, True) and s.allows(8)
    assert not s.physical_typing(7, 65) and not s.physical_typing(8, 16)
    assert s.physical_typing(8, 65) and not s.allows(8)


def test_queued_receipt():
    from unittest.mock import Mock
    h = offline_hands()
    h.begin_task(7, None)
    h.act = Mock(return_value={})
    h._snapshot = Mock()
    h._snapshot.wire.return_value = {'id': 'fresh'}
    h.observe = Mock(return_value='fresh')
    s = h.safety
    queued = s.receipt(7)
    assert queued is not None and s.receipt(6) is None
    assert s.set_paused(7, True)
    denied = s.receipt(7)
    assert denied is None and s.set_paused(7, False)
    h.pictures[1] = 'untouched'
    for epoch in (queued, denied):
        for tool in ('look', 'click'):
            assert not h.run(tool, {}, 7, expected_epoch=epoch)['ok']
            assert s.needs_look and h.pictures[1] == 'untouched'
    h.observe.assert_not_called()
    assert h.run('look', {}, 7, s.receipt(7))['ok'] and not s.needs_look
    assert not h.run('click', {}, 7, queued)['ok']
    h.act.assert_not_called()
    assert h.run('click', {}, 7, s.receipt(7))['ok']


def test_bound_draft():
    from unittest.mock import Mock, call, patch
    h = offline_hands()
    app = H.App(12, 34, 'chat.exe', 'Chat')
    h.begin_task(7, app)
    window, editor, button, other = Mock(), Mock(), Mock(), Mock()
    for i, e in enumerate((window, editor, button, other), 1):
        e.GetRuntimeId.return_value = [i]
        e.CurrentIsOffscreen = e.CurrentIsPassword = False
        e.CurrentHasKeyboardFocus = e.CurrentIsEnabled = True
    editor.CurrentControlType, editor.CurrentNativeWindowHandle = 50004, 13
    button.CurrentControlType = 50000
    h.auto.CompareElements.side_effect = lambda a, b: a is b
    h.auto.ElementFromHandle.side_effect = {12: window, 13: editor}.get
    h.auto.RawViewWalker.GetParentElement.return_value = window
    value, invoke = Mock(CurrentIsReadOnly=False), Mock()
    h.pattern = Mock(side_effect=lambda e, n, name: value if e is editor else invoke)
    send = H.Node((3,), 'AXButton', 'Send', element=button)
    h.look = Mock(side_effect=lambda: h.versions.add([send]))
    body = 'private message'
    now_ms = 1_800_000_000_000

    def bind(effect=None):
        h.described = (2,)
        h.auto.GetFocusedElement.return_value = editor
        value.CurrentValue = ''
        value.SetValue.side_effect = effect or (lambda text: setattr(value, 'CurrentValue', text))
        result = h.run('type_text', {'text': body, '_bindDraft': True}, 7)
        assert body not in str(result)
        if effect:
            assert not result['ok'] and 'draftToken' not in result
            return
        token = result['draftToken']
        assert result['ok'] and isinstance(token, str) and token
        return token

    def submit_enter(token):
        result = h.run('press_key', {'key': 'enter', '_draftToken': token, '_submitBeforeMs': now_ms + 50}, 7)
        assert body not in str(result)
        assert result['submissionDispatch'] == 'claimed'
        return result

    def enter(token):
        return submit_enter(token)['ok']

    def click(token):
        return h.run('click', {'element': h.look()[0], '_draftToken': token, '_submitBeforeMs': now_ms + 50}, 7)['ok']

    with (patch.object(H, 'time') as clock, patch.object(H, 'user32', create=True) as api, patch.object(H, 'pid_of', return_value=34),
          patch.object(H, 'window_class', return_value='')):
        clock.time_ns.return_value = now_ms * 1_000_000
        clock.monotonic.side_effect = time.monotonic
        api.GetForegroundWindow.return_value = api.GetAncestor.return_value = 12
        api.GetAsyncKeyState.return_value = 0
        properties = {}

        def set_prop(hwnd, name, prop):
            properties[hwnd, name] = prop
            return 1

        api.SetPropW.side_effect = set_prop
        api.GetPropW.side_effect = lambda hwnd, name: properties.get((hwnd, name))
        api.RemovePropW.side_effect = lambda hwnd, name: properties.pop((hwnd, name), None)
        bind(lambda text: setattr(value, 'CurrentValue', text + ' '))

        def switch(text):
            value.CurrentValue = text
            h.auto.GetFocusedElement.return_value = other

        bind(switch)
        for submit in (enter, click):
            token = bind()
            value.CurrentValue += ' '
            assert not submit(token)
            value.CurrentValue = body
            assert not submit(token)
            token = bind()
            h.auto.GetFocusedElement.return_value = other
            assert not submit(token)
            token = bind()
            api.GetForegroundWindow.return_value = 14
            assert not submit(token)
            api.GetForegroundWindow.return_value = 12
        # Two composers share a window. The only Send button belongs to the other pane.
        pane = Mock()
        other.CurrentControlType, other.CurrentHasKeyboardFocus = 50004, False
        h.auto.RawViewWalker.GetParentElement.side_effect = lambda e: pane if e in (other, button) else window
        token = bind()
        assert h.within(editor, window) and h.within(other, window) and h.within(button, window)
        assert not click(token)
        assert not enter(token)  # rejection consumed proof even with the original focus and body
        assert not click(token)
        token = bind()
        h.begin_task(7, app)
        assert not enter(token)
        token = bind()
        assert bind() != token and not enter(token)
        token = bind()
        assert not h.run('press_keys', {'keys': ['tab', 'enter'], '_draftToken': token, '_submitBeforeMs': now_ms + 50}, 7)['ok']
        claim = Mock(return_value=True)
        for tool, keys in [('press_key', {'key': 'enter'}), ('press_keys', {'keys': ['enter']})]:
            for timing in ({'leadingWaitMs': 1}, {'holds': [1]}, {'waits': [1]}, {'waits': [True]}):
                token = bind()
                arg = {**keys, **timing, '_draftToken': token, '_submitBeforeMs': now_ms + 50}
                before = list(api.mock_calls)
                result = h.run(tool, arg, 7, claim_submission=claim)
                assert not result['ok'] and result['submissionDispatch'] == 'not_dispatched'
                assert api.mock_calls == before and not properties
                assert not enter(token)  # invalid timing also consumes the bound proof
        claim.assert_not_called()
        api.SendMessageTimeoutW.assert_not_called()
        for deadline in ({}, {'_submitBeforeMs': True}, {'_submitBeforeMs': float(now_ms + 50)},
                         {'_submitBeforeMs': str(now_ms + 50)}, {'_submitBeforeMs': now_ms}):
            args = {'key': 'enter', '_draftToken': bind(), **deadline}
            result = h.run('press_key', args, 7, claim_submission=claim)
            assert result['ok'] is False and result['submissionDispatch'] == 'not_dispatched'
        claim.assert_not_called()

        args = {'key': 'enter', '_draftToken': bind(), '_submitBeforeMs': now_ms + 50}
        denied = h.run('press_key', args, 7, expected_epoch=None, claim_submission=claim)
        assert denied['submissionDispatch'] == 'not_dispatched' and not denied['ok']
        claim.assert_not_called()
        verify = h._verify_composer

        def expire_at_effect(*arguments):
            verified = verify(*arguments)
            clock.time_ns.return_value = (now_ms + 50) * 1_000_000
            return verified

        with patch.object(h, '_verify_composer', side_effect=expire_at_effect):
            result = h.run('press_key', args, 7, claim_submission=claim)
        assert result == {'ok': False, 'text': H.SUBMISSION_EXPIRED, 'submissionDispatch': 'claimed'}
        claim.assert_called_once_with()
        api.SendMessageTimeoutW.assert_not_called()
        assert not properties
        clock.time_ns.return_value = now_ms * 1_000_000
        assert not enter(args['_draftToken'])  # no retry even though the key never went out

        def stop_at_effect(*arguments):
            verified = verify(*arguments)
            h.safety.block(7)
            return verified

        args = {'key': 'enter', '_draftToken': bind(), '_submitBeforeMs': now_ms + 50}
        with patch.object(h, '_verify_composer', side_effect=stop_at_effect):
            result = h.run('press_key', args, 7)
        assert result['submissionDispatch'] == 'claimed' and not result['ok']
        h.safety.begin(7)
        api.SendMessageTimeoutW.assert_not_called()
        assert not properties
        invoke.Invoke.assert_not_called()

        token = bind()
        with patch.object(api, 'SetPropW', return_value=0):
            assert submit_enter(token) == {'ok': False, 'text': H.DRAFT_ERROR, 'submissionDispatch': 'claimed'}
        assert not enter(token)
        api.SendMessageTimeoutW.assert_not_called()

        down = call(13, 0x100, 13, 0x1C0001, 2, 500, None)
        up = call(13, 0x101, 13, 0xC01C0001, 2, 500, None)

        def interrupted(effect, restore, expected, *, down_result=1, up_result=1, cleanup=True):
            def message(hwnd, msg, *_):
                if msg == 0x100:
                    effect()
                    return down_result
                return up_result

            api.SendMessageTimeoutW.reset_mock()
            api.SendMessageTimeoutW.side_effect = message
            token = bind()
            try:
                assert submit_enter(token) == {'ok': False, 'text': expected, 'submissionDispatch': 'claimed'}
            finally:
                restore()
            assert not enter(token)
            assert api.SendMessageTimeoutW.call_args_list == ([down, up] if cleanup else [down])
            assert not properties

        interrupted(lambda: setattr(clock.time_ns, 'return_value', (now_ms + 50) * 1_000_000),
                    lambda: setattr(clock.time_ns, 'return_value', now_ms * 1_000_000), H.SUBMISSION_EXPIRED)

        def cancel_after_down():
            h.safety.block(7)
            api.GetForegroundWindow.return_value = 14
            h.auto.GetFocusedElement.return_value = other
            value.CurrentValue = ''

        def resume():
            api.GetForegroundWindow.return_value = 12
            h.safety.begin(7)

        # Losing focus or clearing the body does not change the original native control.
        interrupted(cancel_after_down, resume, 'The user stopped this task.')

        # Same HWND/PID/root, but the control identity changed. Neither UIA identity check alone is enough.
        other.CurrentNativeWindowHandle = 13
        for runtime_id in ([4], [2]):
            other.GetRuntimeId.return_value = runtime_id
            interrupted(lambda: setattr(h.auto.ElementFromHandle, 'side_effect', {12: window, 13: other}.get),
                        lambda: setattr(h.auto.ElementFromHandle, 'side_effect', {12: window, 13: editor}.get),
                        H.DRAFT_ERROR, cleanup=False)
        interrupted(lambda: setattr(editor.GetRuntimeId, 'return_value', [5]),
                    lambda: setattr(editor.GetRuntimeId, 'return_value', [2]), H.DRAFT_ERROR, cleanup=False)
        # Native lifetime changed even though HWND and both UIA identity checks still match.
        interrupted(properties.clear, lambda: None, H.DRAFT_ERROR, cleanup=False)

        # A zero/timeout on down is ambiguous, so release once if identity still matches.
        interrupted(lambda: None, lambda: None, H.DRAFT_ERROR, down_result=0)
        interrupted(lambda: setattr(api.GetAncestor, 'return_value', 14),
                    lambda: setattr(api.GetAncestor, 'return_value', 12), H.DRAFT_ERROR, down_result=0, cleanup=False)
        interrupted(lambda: None, lambda: None, H.DRAFT_ERROR, up_result=0)

        api.SendMessageTimeoutW.reset_mock(side_effect=True)
        api.SendMessageTimeoutW.return_value = 1
        token = bind()
        assert enter(token) and not enter(token)
        assert api.SendMessageTimeoutW.call_args_list == [down, up]
        assert not properties
        invoke.Invoke.assert_not_called()
        # An ordinary click without proof still follows the normal UIA path.
        assert h.run('click', {'element': h.look()[0], 'then': 'nothing'}, 7)['ok']
        invoke.Invoke.assert_called_once()
        api.SendInput.assert_not_called()
        api.SetForegroundWindow.assert_not_called()


def test_reflex_ownership():
    from unittest.mock import Mock, patch
    import importlib.util
    spec = importlib.util.spec_from_file_location('offline_reflex', HERE / 'reflex.py')
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {'PIL': Mock(Image=Mock(Image=object))}):
        spec.loader.exec_module(module)
    events = []

    def act(what, key):
        if key == 'a':
            raise ValueError('preheld')
        events.append((what, key))

    player = module.Player({'start': [], 'things': [], 'rules': []}, Mock(size=(20, 20)), lambda: None, act, lambda: None)
    player.engine.step = lambda *_: ([('down', 'w'), ('down', 'a')], False)
    player.run()
    assert events == [('down', 'w'), ('up', 'w')] and 'preheld' in player.ended
    events.clear()
    player = module.Player({'start': ['w'], 'things': [], 'rules': []}, Mock(size=(20, 20)), lambda: None, act, lambda: None)
    player.cancel.wait = Mock(side_effect=lambda _: player.cancel.set())
    player.run()
    assert events == [('down', 'w'), ('up', 'w')]


def test_focus_only():
    from unittest.mock import Mock, patch
    h = offline_hands()
    window, root, sibling = Mock(), Mock(), Mock()
    window.GetRuntimeId.return_value = [100]
    window.CurrentIsPassword = False
    root.CurrentIsControlElement = True
    root.BuildUpdatedCache.return_value = root
    root.CurrentControlType = 50000
    root.CurrentIsPassword = root.CurrentIsOffscreen = root.CachedIsPassword = False
    root.GetRuntimeId.return_value = [1]
    root.CurrentBoundingRectangle = H.wintypes.RECT(1, 2, 3, 4)
    h.auto.CompareElements.side_effect = lambda a, b: a is b
    h.auto.ElementFromHandle.return_value = window
    h.auto.GetFocusedElement.return_value = root
    h.auto.RawViewWalker.GetParentElement.side_effect = lambda e: window if e in (root, sibling) else None
    h.priority_filters = ('outside-scope',)
    sibling.CurrentIsPassword = False
    root.FindFirst.return_value = sibling
    for child in ('GetFirstChildElement', 'GetLastChildElement'):
        getattr(h.auto.RawViewWalker, child).return_value = None
    n = H.Node((1,), 'AXButton', 'Inside', (1, 2, 3, 4), root)
    h.node = Mock(return_value=(n, {'node': n}))
    app = H.App(12, 34, 'secret.exe', 'secret title', 'secret path')
    with patch.object(H, 'user32', create=True) as api, patch.object(H, 'pid_of', return_value=34), patch.object(H, 'window_class', return_value=''):
        api.GetForegroundWindow.return_value = 12
        api.IsWindow.return_value = api.IsWindowVisible.return_value = True
        api.IsIconic.return_value = False
        h.begin_task(7, app, focus_only=True)
        assert h.target_frame == (1, 2, 3, 4)
        for _ in range(2):
            result = h.run('look', {}, 7)
            assert result['screen'].splitlines()[0] == 'targetPath: ' + result['targetPath']
            assert 'Inside' in result['screen'] and result['targetPath'] and 'secret' not in str(result)
            assert h.run('look', {'_checkSnapshot': result['capture']['id']}, 7) == {'ok': True}
        args = {'element': 1}
        info = h.run('describe', dict(tool='click', **args), 7)
        assert info['ok'] and 'secret' not in str(info)
        for tool in ('screenshot', 'colors', 'open_app', 'resolve_app', 'game_input', 'play', 'show', 'press_keys'):
            assert not h.run(tool, {}, 7)['ok']
            assert not h.run('describe', {'tool': tool}, 7)['ok']
        assert not h.run('click', dict(element=1, then='screenshot'), 7)['ok']
        assert not h.run('click', dict(element=2), 7)['ok']
        h.press_element = Mock(return_value=True)
        assert h.run('click', args, 7)['ok']
        current = h.run('look', {}, 7)
        check = {'_checkSnapshot': current['capture']['id']}
        root.CurrentIsPassword = True
        assert not h.run('look', check, 7)['ok'] and not h.run('look', {}, 7)['ok']
        root.CurrentIsPassword = False
        h.auto.GetFocusedElement.return_value = sibling
        assert not h.run('look', {}, 7)['ok']
        assert not h.run('click', args, 7)['ok']
        h.press_element.assert_called_once()
        window.FindAllBuildCache.assert_not_called()
        sibling.BuildUpdatedCache.assert_not_called()
        api.SendInput.assert_not_called()
        h.auto.GetFocusedElement.return_value = window
        fails(lambda: h.begin_task(7, app, focus_only=True))
        assert not h.run('look', {}, 7)['ok']


def test_capture_unicode_and_provider_prefix():
    from unittest.mock import Mock

    h = offline_hands()
    span = Mock()
    h.pattern = Mock(return_value=Mock(DocumentRange=span))
    for cluster in ('한', 'e\u0301', '🇰🇷', '👨‍👩‍👧‍👦'):
        cuts = set()
        assert H.whole_field(cluster, len(cluster.encode('utf-8')), cuts) == cluster and not cuts
        assert H.whole_field(cluster, len(cluster.encode('utf-8')) - 1, cuts) == '' and cuts == {'fieldByteLimit'}
        row = {'node': node(1, cluster)}
        width = len(f'button "{cluster}"'.encode('utf-8')) + 3
        assert H.listing([row], width, id_bytes=1)[1] == [f'button "{cluster}"']
        assert H.listing([row], width - 1, id_bytes=1) == ([], [], True)
        span.GetText.return_value = 'x' * (H.TEXT_LIMIT - 2) + cluster[0]
        cuts.clear()
        assert h.document_text(None, cuts) == '' and cuts == {'uiaTextLimit'}
        span.GetText.return_value = cluster[0]
        span.CompareEndpoints.side_effect = [0, 1]
        cuts.clear()
        assert h.document_text(None, cuts) == '' and cuts == {'uiaTextExtentUnknown'}
        span.GetText.return_value = cluster
        span.CompareEndpoints.side_effect = [0, 0]
        cuts.clear()
        assert h.document_text(None, cuts) == cluster and not cuts
    cuts = set()
    assert H.whole_field('bad\ud800', 20, cuts) == '' and cuts == {'invalidUnicodeField'}


def fake_uia_tree(h, visits):
    from types import SimpleNamespace as NS
    from unittest.mock import Mock

    def element(i, name='', *, kind=50000, password=False, properties=None):
        props = {H.RUNTIME_ID: [i], **(properties or {})}
        e = NS(GetRuntimeId=lambda: [i], CachedName=name, CachedControlType=kind, CurrentControlType=kind,
               CurrentIsPassword=password, CachedIsPassword=password, CurrentIsOffscreen=False,
               CachedIsEnabled=True, CachedHasKeyboardFocus=False, CurrentIsControlElement=True,
               CachedBoundingRectangle=H.wintypes.RECT(1, 2, 10, 12), CurrentBoundingRectangle=H.wintypes.RECT(1, 2, 10, 12),
               children=[], parent=None,
               GetCurrentPropertyValue=props.get, GetCachedPropertyValue=props.get, GetCurrentPattern=lambda _: None)
        e.BuildUpdatedCache = Mock(return_value=e)
        e.FindFirst = Mock(return_value=None)
        return e

    def children(parent, *elements):
        parent.children = elements
        for i, e in enumerate(elements):
            e.parent, e.index = parent, i

    h.auto.CompareElements.side_effect = lambda a, b: a is b
    walker = h.auto.RawViewWalker
    walker.GetParentElement.side_effect = lambda e: e.parent

    def near(e, offset):
        i = e.index + offset if e.parent else -1
        return e.parent.children[i] if e.parent and 0 <= i < len(e.parent.children) else None

    def walk(f):
        def call(e):
            visits.append(e)
            return f(e)
        return call

    walker.GetFirstChildElement.side_effect = walk(lambda e: e.children[0] if e.children else None)
    walker.GetLastChildElement.side_effect = walk(lambda e: e.children[-1] if e.children else None)
    walker.GetNextSiblingElement.side_effect = walk(lambda e: near(e, 1))
    walker.GetPreviousSiblingElement.side_effect = walk(lambda e: near(e, -1))
    return element, children


def test_snapshot_priority_and_live_identity():
    from concurrent.futures import ThreadPoolExecutor
    from unittest.mock import Mock, patch

    h, visits = offline_hands(), []
    element, children = fake_uia_tree(h, visits)
    main, modal = element(900, kind=50032), element(901, kind=50032)
    focus, dialog, confirm = element(902, 'Late focus'), element(903, kind=50026, properties={H.DIALOG: True}), element(904, 'Modal confirm')
    focus.CachedHasKeyboardFocus = True
    error = element(905, 'Required input', properties={H.FORM_VALID: False})
    secure = element(906, 'Untrusted secret name', kind=50004, password=True, properties={H.VALUE: 'SecretValue'})
    modal_button = element(907, 'Owned dialog action')
    rows = [element(i, '한e\u0301🇰🇷👨‍👩‍👧‍👦' * 10) for i in range(1, 700)]
    children(main, secure, *rows[:350], dialog, error, *rows[350:], focus)
    children(dialog, confirm)
    children(modal, modal_button)
    h.priority_filters = ('dialog', 'error')
    main.FindFirst.side_effect = lambda _, condition: {'dialog': dialog, 'error': error}[condition]
    roots = {12: main, 13: modal}
    h.auto.ElementFromHandle.side_effect = roots.get
    h.auto.GetFocusedElement.return_value = focus
    app = H.App(12, 34, 'normal.exe', 'Normal')
    with (patch.object(H, 'user32', create=True) as api, patch.object(H, 'pid_of', return_value=34),
          patch.object(H, 'title', return_value='Same title') as title, patch.object(H, 'EnumProc', lambda fn: fn, create=True),
          patch.object(H, 'TREE_VISITS', 470), patch.object(H, 'SCREEN_BYTES', 2000)):
        api.GetForegroundWindow.return_value = api.GetAncestor.return_value = 12
        api.IsWindow.return_value = api.IsWindowVisible.return_value = True
        api.IsIconic.return_value = False
        api.EnumWindows.side_effect = lambda fn, ctx: all(fn(n, ctx) for n in roots)
        h.begin_task(7, app)
        first = h.run('look', {}, 7)
        assert first['ok'], first
        assert len(visits) <= H.TREE_VISITS
        screen, capture = first['screen'], first['capture']
        assert len(screen.encode('utf-8')) <= H.SCREEN_BYTES
        assert not capture['acquisitionComplete'] and {'uiaVisitLimit', 'screenByteLimit'} <= set(capture['cutReasons'])
        assert 'transcriptIdentity' not in capture
        for name in ('Late focus', 'Owned dialog action', 'Modal confirm', 'Required input'):
            assert screen.count(name) == 1 and name in '\n'.join(screen.splitlines()[:7]), screen
        assert 'Secret' not in screen and 'Untrusted' not in screen
        check = {'_checkSnapshot': capture['id']}
        visits.clear()
        title.reset_mock()
        assert h.run('look', check, 7) == {'ok': True}
        assert not visits
        title.assert_not_called()
        h.auto.GetFocusedElement.reset_mock()
        with ThreadPoolExecutor(1) as wrong_thread:
            assert not wrong_thread.submit(h.run, 'look', check, 7).result()['ok']
        h.auto.GetFocusedElement.assert_not_called()  # do not dereference UIA objects off their owner
        assert h.run('look', check, 7) == {'ok': True}
        h.auto.GetFocusedElement.return_value = error  # programmatic same-window focus, no epoch change
        assert not h.run('look', check, 7)['ok'] and not visits
        h.auto.GetFocusedElement.return_value = focus
        assert not h.run('look', check, 7)['ok']  # live mismatch retires the old proof
        first = h.run('look', {}, 7)
        capture = first['capture']
        check = {'_checkSnapshot': capture['id']}
        assert not h.run('look', {**check, 'keep': True}, 7)['ok']
        assert h.run('look', check, 7) == {'ok': True}
        second = h.run('look', {}, 7)
        assert second['screen'] == screen and second['capture']['id'] != capture['id']
        assert not h.run('look', check, 7)['ok']
        check = {'_checkSnapshot': second['capture']['id']}
        h.safety.needs_look = True
        assert not h.run('look', check, 7)['ok'] and h.safety.needs_look
        h.safety.intervened()
        assert not h.run('look', check, 7)['ok']
        current = h.run('look', {}, 7)
        check = {'_checkSnapshot': current['capture']['id']}
        h.act = Mock(return_value={'text': 'Done'})
        assert h.run('click', {}, 7)['ok'] and not h.run('look', check, 7)['ok']
        current = h.run('look', {}, 7)
        check = {'_checkSnapshot': current['capture']['id']}
        roots[13] = element(901, kind=50032)  # same handle, PID and runtime ID; not the captured UIA object
        assert not h.run('look', check, 7)['ok']
        roots[13] = modal
        assert not h.run('look', check, 7)['ok']  # a failed live identity check retires it
        current = h.run('look', {}, 7)
        check = {'_checkSnapshot': current['capture']['id']}
        roots[12] = element(900, kind=50032)
        assert not h.run('look', check, 7)['ok']
        assert not h.run('look', {}, 7, resume_hwnd=12)['ok']  # same title is not identity
        roots[12] = main
        current = h.run('look', {}, 7)
        check = {'_checkSnapshot': current['capture']['id']}
        h.safety.begin(8)
        h.begin_task(8, app)
        assert not h.run('look', check, 8)['ok']


def test_transcript_identity():
    from unittest.mock import Mock, patch

    h = offline_hands()
    element, children = fake_uia_tree(h, [])
    main = element(9001, kind=50032)
    focus = element(9002, 'Composer', kind=50004, properties={H.HAS_VALUE: True, H.VALUE: 'Draft to send'})
    tail = element(9003, 'Tail row', kind=50020)
    new = element(9004, 'New row', kind=50020)
    log = element(9005, 'Conversation', kind=50026, properties={H.ARIA_ROLE: 'log'})
    branch = element(9006, kind=50026)
    outside = element(9007, 'New row', kind=50020)
    views = {12: main}
    children(main, focus, log, outside)
    children(log, branch)
    children(branch, tail)
    log.CurrentIsControlElement = False  # No rendered row for the native container itself.
    focus.CachedHasKeyboardFocus = True
    h.auto.GetFocusedElement.return_value = focus
    h.auto.ElementFromHandle.side_effect = views.get
    app = H.App(12, 34, 'normal.exe', 'Normal')

    def look(task=7):
        result = h.run('look', {}, task)
        assert result['ok'], result
        return result

    def identity(result):
        capture = result['capture']
        assert capture['acquisitionComplete']
        proof = capture['transcriptIdentity']
        assert set(proof) == {'window', 'rows', 'scope', 'scopeRows'}
        lines = dict(line.split(' ', 1) for line in result['screen'].splitlines() if line.split(' ', 1)[0].isdigit())
        assert proof['rows'].keys() == lines.keys()
        opaque = [proof['window'], proof['scope'], *proof['rows'].values()]
        assert len(set(opaque)) == len(opaque) and all(len(token) == 32 for token in opaque)
        scoped = proof['scopeRows']
        assert all(type(action) is str for action in scoped)
        assert scoped == [action for action in lines if action in scoped]
        rows = {h.versions.node(action).key: (action, proof['rows'][action]) for action in lines}
        return proof['window'], proof['scope'], rows, [h.versions.node(action).element for action in scoped]

    with (patch.object(H, 'user32', create=True) as api, patch.object(H, 'pid_of', return_value=34),
          patch.object(H, 'title', return_value='Same title') as title,
          patch.object(H, 'EnumProc', lambda fn: fn, create=True)):
        api.GetForegroundWindow.return_value = api.GetAncestor.return_value = 12
        api.IsWindow.return_value = api.IsWindowVisible.return_value = True
        api.IsIconic.return_value = False
        api.EnumWindows.side_effect = lambda fn, ctx: all(fn(hwnd, ctx) for hwnd in views)
        h.begin_task(7, app)
        before = look()
        window, scope, rows, scoped = identity(before)
        original_id, original_token = rows[(9003,)]
        assert scoped == [tail] and identity(look()) == (window, scope, rows, scoped)
        assert 'Draft to send' in before['screen']
        h.act = Mock(side_effect=lambda *_: h.versions.invalidate() or {'text': 'Done.'})
        assert h.run('click', {}, 7)['ok']
        assert not h.run('look', {'_checkSnapshot': before['capture']['id']}, 7)['ok']
        cached = focus.GetCachedPropertyValue
        focus.GetCachedPropertyValue = lambda prop: '' if prop == H.VALUE else cached(prop)
        children(main, log, outside, focus)
        children(branch, tail, new)
        title.return_value = 'Renamed window'
        after = look()
        after_window, after_scope, after_rows, scoped = identity(after)
        new_id, same_token = after_rows[(9003,)]
        assert (after_window, after_scope) == (window, scope) and scoped == [tail, new]
        assert new_id != original_id and same_token == original_token
        assert 'Draft to send' not in after['screen'] and after['screen'].count('text "New row"') == 2
        assert h.versions.node(new_id).element is tail  # the display IDs came from actual Versions.add

        with patch.object(H, 'SCREEN_BYTES', 75):
            partial = look()['capture']
        assert not partial['acquisitionComplete'] and 'transcriptIdentity' not in partial
        with patch.object(H, 'TRANSCRIPT_ROWS', 1):
            assert 'transcriptIdentity' not in look()['capture']
        assert identity(look())[2][(9003,)][1] == original_token

        # A hidden/non-display/nested log still makes native semantics ambiguous.
        second_log = element(9008, kind=50026, properties={H.ARIA_ROLE: 'log'})
        second_log.CurrentIsOffscreen = True
        children(log, branch, second_log)
        assert 'transcriptIdentity' not in look()['capture']
        children(log, branch)
        original_role = log.GetCurrentPropertyValue
        for role in (None, 'list', 'group', 'log list'):
            with patch.object(log, 'GetCurrentPropertyValue', lambda prop: role if prop == H.ARIA_ROLE else original_role(prop)):
                assert 'transcriptIdentity' not in look()['capture']
        log.CachedName = 'log'  # A name is not native semantics.
        with patch.object(log, 'GetCurrentPropertyValue', return_value=None):
            assert 'transcriptIdentity' not in look()['capture']
        with patch.object(outside, 'GetCurrentPropertyValue', side_effect=OSError):
            assert 'transcriptIdentity' not in look()['capture']  # Cannot rule out another log.

        # Broken native ancestry must not be interpreted as proof of inclusion OR exclusion.
        for unknown in (tail, outside):
            with patch.object(h.auto.RawViewWalker, 'GetParentElement', lambda e: None if e is unknown else e.parent):
                assert 'transcriptIdentity' not in look()['capture']
        with patch.object(new, 'CurrentIsOffscreen', True):
            assert 'transcriptIdentity' not in look()['capture']
        with patch.object(log, 'GetCurrentPropertyValue', lambda prop: True if prop == H.HAS_ITEM_CONTAINER else original_role(prop)):
            assert 'transcriptIdentity' not in look()['capture']
        with patch.object(log, 'GetRuntimeId', side_effect=OSError):
            assert 'transcriptIdentity' not in look()['capture']

        views[13] = element(9009, kind=50032)
        capture = look()['capture']
        assert capture['acquisitionComplete'] and 'transcriptIdentity' not in capture
        del views[13]
        # A window appearing mid-capture was not included in the forward walk.
        with patch.object(h, 'roots', side_effect=[[12], [12, 13]]):
            assert 'transcriptIdentity' not in look()['capture']

        # A duplicated runtime identity and a missing runtime identity both withhold the optional proof.
        duplicate = element(9003, 'Another row', kind=50020)
        children(branch, tail, duplicate)
        assert 'transcriptIdentity' not in look()['capture']
        duplicate.GetRuntimeId = lambda: []
        assert 'transcriptIdentity' not in look()['capture']

        # Same text, slot, and runtime ID, but a different UIA element: no reuse of the baseline row token.
        replacement = element(9003, 'Tail row', kind=50020)
        children(branch, replacement, new)
        with patch.object(H.secrets, 'token_hex', return_value=scope):
            assert 'transcriptIdentity' not in look()['capture']
        replaced_window, replaced_scope, replaced_rows, _ = identity(look())
        assert (replaced_window, replaced_scope) == (window, scope) and replaced_rows[(9003,)][1] != original_token

        # The same native runtime ID on a replacement scope does not carry its old token.
        other_log = element(9005, kind=50026, properties={H.ARIA_ROLE: 'log'})
        children(main, other_log, outside, focus)
        children(other_log, branch)
        replaced_window, replaced_scope, _, scoped = identity(look())
        assert replaced_window == window and replaced_scope != scope and scoped == [replacement, new]

        # Membership follows the provider, even when priority changes the actual display order.
        with patch.object(h.auto, 'GetFocusedElement') as get_focus:
            get_focus.return_value = new
            new.CachedHasKeyboardFocus = True
            focus.CachedHasKeyboardFocus = False
            assert identity(look())[3] == [new, replacement]
            new.CachedHasKeyboardFocus = False
            focus.CachedHasKeyboardFocus = True

        # Replacing the window at the same HWND with the same title/runtime ID cannot match the old window.
        current = look()
        other_window = element(9001, kind=50032)
        children(other_window, other_log, outside, focus)
        views[12] = other_window
        assert not h.run('look', {'_checkSnapshot': current['capture']['id']}, 7)['ok']
        other_token, other_scope, other_rows, _ = identity(look())
        assert other_token != window and other_scope != replaced_scope and other_rows[(9003,)][1] != replaced_rows[(9003,)][1]

        # Explicit target, task, and focus scope changes each rotate the token, even on return.
        h.set_target(None)
        h.set_target(app)
        renewed = identity(look())[0]
        assert renewed != other_token
        h.safety.begin(8)
        h.begin_task(8, app)
        next_task = identity(look(8))[0]
        assert next_task != renewed
        h.begin_task(8, app, focus_only=True)
        pinned = look(8)
        assert 'transcriptIdentity' not in pinned['capture'] and 'Composer' in pinned['screen']
        api.SendInput.assert_not_called()
        api.SendMessageTimeoutW.assert_not_called()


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
        name = ids(screen, "name", "memo", "private", "save")[0]
        hidden = lambda screen: next(line.split()[0] for line in screen.split("\n") if "(password, hidden)" in line)
        assert hidden(screen) and "secret" not in screen  # not even its name is told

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
        assert "holds are unavailable" in d("press_keys", ok=False, keys=["1", "2"], holds=[300, 0])["text"]
        began = time.monotonic()
        screen = d("press_keys", keys=["1", "2"], waits=[300, 200])["screen"]
        assert time.monotonic() - began > 0.5 and 'value="12"' in screen, screen
        screen = d("press_keys", keys=["ctrl+a", "delete"])["screen"]
        d("click", element=hidden(screen), then="nothing")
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

        async def handle(self, m, *, admission=None, verify_scope=None):
            if verify_scope and await verify_scope() is not True or admission and admission() is not True:
                return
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
            pump(lambda: app.sent[-1:] == ["오래"] and any(m.get("text") == "오래" for m in app.agent.got), 10, "the second task")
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
