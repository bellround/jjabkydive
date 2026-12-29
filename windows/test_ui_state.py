"""Offline Tk controller tests. No Tk interpreter, native handles, live agent or input."""

import asyncio
import importlib.util
import json
import queue
import sys
import tempfile
import time
import threading
import unittest
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace as NS
from typing import Any
from unittest.mock import MagicMock, Mock, patch


def load(name, filename) -> Any:
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / filename)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


paths = sys.path[:]
with patch.dict(sys.modules, agent=NS(WORKDIR=None, Agent=None, mask=lambda s: s.replace('SECRET', '[masked]'),
                                    clean=lambda text, limit: text[:limit], plain=lambda s: ' '.join(s.split()),
                                    HOTKEYS=('Ctrl+Shift+Space', 'Alt+Shift+Space', 'Ctrl+Alt+Space')), tkinter=Mock()):
    H = load('hands', 'hands.py')
    H.user32, H.kernel32 = Mock(), Mock()
    W = load('offline_ui', 'app.py')
sys.path[:] = paths


class Editor:
    def __init__(self, text):
        self.text, self.caret, self.selection = text, '1.2', ('1.1', '1.3')
        self.scroll, self.modified = 0.25, False

    def state(self):
        return self.text, self.caret, self.selection, self.scroll

    def get(self, *_): return self.text
    def index(self, _): return self.caret
    def tag_ranges(self, _): return self.selection
    def tag_add(self, _, *indices): self.selection = indices
    def mark_set(self, _, index): self.caret = index
    def yview(self): return self.scroll, 1.0
    def yview_moveto(self, position): self.scroll = position
    def see(self, _): pass

    def edit_modified(self, value=None):
        if value is not None:
            self.modified = value
        return self.modified

    def delete(self, *_):
        self.text, self.caret, self.selection, self.scroll, self.modified = '', '1.0', (), 0, True

    def insert(self, _, text):
        self.text, self.modified = text, True


class Controller(unittest.TestCase):
    def setUp(self):
        self.a = a = W.App.__new__(W.App)
        a.settings = dict(mode='once', model='game')
        a.safety = H.Safety()
        a.timing_generation = 0
        a.timing_pending = None
        a.timing_ack = None
        a.timing_attempted_agent = None
        a.timing_closed = False
        a.agent = NS()
        a.box, a.bar, a.root, a.label = Mock(), Mock(), Mock(), Mock()
        a.box.winfo_viewable.return_value = a.bar.winfo_viewable.return_value = True
        a.box.withdraw.side_effect = lambda: setattr(a.box.winfo_viewable, 'return_value', False)
        a.rows, a.picked, a.marks, a.recalled = [], None, [], None
        a.list_generation = a.edit_generation = 0
        a.dismissed = a.list_draft = a.command_press = None
        a.explicit_pick = False
        a.pending_editor = a.admitted_task = None
        a.run_command = Mock()
        self.callbacks = []
        a.root.after.side_effect = lambda _, fn: self.callbacks.append(fn)
        a.safety.begin = Mock(wraps=a.safety.begin)
        a.sent, a.task, a.last_user = [], 0, 12
        a.jobs = queue.SimpleQueue()
        self.messages, self.work = [], []
        a.post = self.deliver
        a.worker = NS(submit=self.submit)
        a.approval = a.approval_epoch = None
        a.draft = a.answer = a.listing = a.progress = a.preview = ''
        a.busy = a.composing = a.expanded = a.answering = a.paused = False
        a.submission_only = a.model_answer = a.model_status = False
        a.typing_serial = a.typed_at = 0
        for name in ('scope', 'focus_only', 'entry', 'hint', 'place', 'write', 'clear_marks', 'add_mark', 'stage',
                     'controls_for_task', 'has_front', 'target_in_front', 'check_ime'):
            setattr(a, name, Mock())
        a.focus_only.get.return_value = True
        a.entry.get.return_value = ''
        a.check_ime.return_value = a.has_front.return_value = False
        a.watcher = W.Watcher(a)
        a.watcher.ready.set()
        a.watcher.hooks = [1, 2]
        a.hands = Mock(target_path='Focus / Group', target_frame=(2, 3, 200, 90))
        a.hands.external_draft.return_value = False
        a.hands.begin_task.side_effect = self.pin
        a.hands.run.return_value = dict(ok=True, screen='targetPath: Focus / Group\n안녕',
                                        targetPath='Focus / Group', image='NOT FOR EXPORT')
        a.hands.run.side_effect = self.native_run
        a.hands._snapshot = NS(task=1, app=NS(hwnd=12, pid=42), foreground=12,
                               roots=((12, 'root-A', (1,)),), focus=('focus-A', (2,)))
        a.hands.auto.ElementFromHandle.return_value = 'root-A'
        a.hands.auto.GetFocusedElement.return_value = 'focus-A'
        a.hands.same_element.side_effect = lambda element, identity: element == identity[0]
        a.hands.within.return_value = True
        W.user32.GetForegroundWindow.return_value = 12
        H.bring_to_front = Mock(return_value=True)
        H.pid_of, H.exe_of = Mock(return_value=42), Mock(return_value='hidden.exe')
        H.product = Mock(return_value='hidden')
        H.app_of = Mock(return_value=H.App(12, 42, 'hidden.exe', 'hidden'))
        H.title, H.frame = Mock(return_value='PRIVATE'), Mock(return_value=(1, 1, 22, 22))

    def pin(self, task, app, **options):
        self.a.safety.check(task)
        self.a.safety.target = app.hwnd
        if self.a.hands._snapshot is not None:
            self.a.hands._snapshot.task = task

    def native_run(self, tool, args, task, **options):
        if '_draftToken' not in args:
            return self.a.hands.run.return_value
        s = self.a.safety
        with s.lock:
            if options['expected_epoch'] != s.receipt(task) or not H.submission_open(args['_submitBeforeMs']):
                return dict(ok=False, submissionDispatch='not_dispatched')
            if options['claim_submission']():
                return dict(ok=True, submissionDispatch='claimed')
        return dict(ok=False, submissionDispatch='not_dispatched')

    @staticmethod
    def submit_message(number=1, **args) -> dict[str, Any]:
        return dict(type='call', task=1, id=number, tool='press_key', args={
            'key': 'enter', '_draftToken': 'proof', '_submitBeforeMs': time.time_ns() // 1_000_000 + 5000, **args})

    def submit(self, fn, *args):
        self.work.append(lambda: fn(*args))

    def deliver(self, message, *, epoch=W.AT_RECEIPT, fresh=False, checked=None, binding=None):
        with patch.object(self.a.worker, 'submit', self.complete_worker):
            if checked is not None:
                outgoing = self.a.snapshot_ack(message, epoch, checked)
            else:
                outgoing = self.a.for_delivery(message, epoch, fresh)
        if outgoing is not None:
            self.messages.append(outgoing)

    @staticmethod
    def complete_worker(fn, *args, **kwargs):
        future = Future()
        try:
            future.set_result(fn(*args, **kwargs))
        except Exception as e:
            future.set_exception(e)
        return future

    def drain(self):
        while self.work or not self.a.jobs.empty():
            if self.work:
                self.work.pop(0)()
            while not self.a.jobs.empty():
                fn, args = self.a.jobs.get()
                fn(*args)

    def start(self):
        self.a.send('요청')
        self.drain()
        self.assertTrue(self.a.started)
        return self.a

    def types(self):
        return [m['type'] for m in self.messages]

    def preferences(self, folder):
        a = self.a
        a.folder = Path(folder)
        settings = dict(mode='risky', model='sonnet', hotkey=W.core.HOTKEYS[0], place=[80, 30])
        a.settings_notice = a.preference_notice = a.shortcut_notice = ''
        a.note = Mock()
        a.opens_at_login = Mock(return_value=False)
        path = a.folder / 'settings.json'
        path.write_text(json.dumps(settings, indent=2), 'utf-8')
        a.settings, a.settings_notice, a.saved_hotkey = W.load_settings(path)
        return a, path

    def test_settings_first_run_and_existing_corruption_are_distinct(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'settings.json'
            settings, notice, saved = W.load_settings(path)
            self.assertEqual((settings['mode'], notice, saved), ('never', '', None))
            for data in (b'{', b'null', b'[]', b'1', b'"never"', b'\xff', b'{"mode":"never","x":NaN}', b'{}',
                         b'{"mode":[]}', b'{"mode":null}', b'{"mode":"unattended"}'):
                with self.subTest(data=data):
                    path.write_bytes(data)
                    settings, notice, saved = W.load_settings(path)
                    self.assertEqual(settings['mode'], 'every')
                    self.assertIn(W.SETTINGS_RECOVERY, notice)
                    self.assertIsNone(saved)
                    self.assertEqual(path.read_bytes(), data)
            for error in (PermissionError, FileNotFoundError):
                with patch.object(Path, 'read_text', side_effect=error):
                    settings, notice, saved = W.load_settings(path)
                    self.assertEqual((settings['mode'], notice, saved), ('every', W.SETTINGS_RECOVERY, None))
            path.unlink()
            path.mkdir()
            self.assertEqual(W.load_settings(path)[0]['mode'], 'every')

    def test_settings_duplicate_object_keys_fail_closed_without_rewriting(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'settings.json'
            for data in (b'{"mode":"risky","mode":"never","hotkey":"Ctrl+Alt+Space"}\n',
                         br'{"mode":"never","\u006dode":"never"}',
                         b'{"mode":"never","extra":{"x":1,"x":1}}'):
                with self.subTest(data=data):
                    path.write_bytes(data)
                    settings, notice, saved = W.load_settings(path)
                    self.assertEqual((settings['mode'], notice, saved), ('every', W.SETTINGS_RECOVERY, None))
                    self.assertEqual(path.read_bytes(), data)

    def test_settings_validation_preserves_each_valid_field(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'settings.json'
            cases = [
                (dict(mode='once', model=[], hotkey=W.core.HOTKEYS[1], place=[1, 2]),
                 ('once', 'sonnet', W.core.HOTKEYS[1], [1, 2])),
                (dict(mode='risky', model='opus', hotkey={}, place=[True, '2']),
                 ('risky', 'opus', W.core.HOTKEYS[0], None)),
                (dict(model='game', hotkey=W.core.HOTKEYS[2]), ('every', 'game', W.core.HOTKEYS[2], None)),
            ]
            for raw, expected in cases:
                path.write_text(json.dumps(raw), 'utf-8')
                settings, notice, saved = W.load_settings(path)
                self.assertEqual(tuple(settings[k] for k in ('mode', 'model', 'hotkey', 'place')), expected)
                self.assertTrue(notice)
                self.assertEqual(saved, raw['hotkey'] if isinstance(raw['hotkey'], str) else None)

    def test_settings_recovery_is_visible_in_menu_until_successful_save(self):
        with tempfile.TemporaryDirectory() as folder:
            a, path = self.preferences(folder)
            path.write_text('null', 'utf-8')
            a.settings, a.settings_notice, a.saved_hotkey = W.load_settings(path)
            a.usage = ''
            menu = Mock()
            with patch.object(W.tk, 'Menu', return_value=menu), patch.object(W.tk, 'StringVar') as variables:
                a.open_menu(NS(x_root=1, y_root=2))
            labels = [call.kwargs['label'] for call in menu.add_command.call_args_list]
            self.assertIn(W.SETTINGS_RECOVERY, labels)
            self.assertIn(f"저장된 단축키: 없음 · 적용 설정: {a.settings['hotkey']} (기본값) · 사용 중: 없음", labels)
            self.assertEqual([call.kwargs['value'] for call in variables.call_args_list], ['every', 'sonnet', ''])
            a.run_command = W.App.run_command.__get__(a)
            a.run_command('/오퍼스')
            a.note.assert_called_once_with('이제 Opus 모델을 써.', 3)
            self.assertEqual(a.settings_notice, '')
            self.assertEqual(json.loads(path.read_text('utf-8')), a.settings)
            self.assertEqual((a.settings['mode'], a.settings['model']), ('every', 'opus'))
            self.assertEqual(a.saved_hotkey, a.settings['hotkey'])
            self.assertIsNone(a.active_shortcut())

    def test_shortcut_status_separates_saved_fallback_and_registration(self):
        default, other = W.core.HOTKEYS[:2]
        for data, saved, registers in ((None, None, False), (None, None, True), ('null', None, False),
                                       ('{"mode":"risky"}', None, False), ('{"mode":"risky","hotkey":[]}', None, False),
                                       (json.dumps(dict(mode='risky', hotkey=other)), other, False)):
            with self.subTest(data=data, registers=registers), tempfile.TemporaryDirectory() as folder:
                a, path = self.preferences(folder)
                if data is None:
                    path.unlink()
                else:
                    path.write_text(data, 'utf-8')
                a.settings, a.settings_notice, a.saved_hotkey = W.load_settings(path)
                effective = saved or default
                with patch.object(W, 'user32') as native:
                    native.RegisterHotKey.return_value = registers
                    number = a.watcher.register(a.settings['hotkey'])
                a.watcher.active_hotkey = (number, effective) if number is not None else None
                active = effective if registers else None
                self.assertEqual((a.saved_hotkey, a.settings['hotkey'], a.active_shortcut()), (saved, effective, active))
                a.usage = ''
                menu = Mock()
                with patch.object(W.tk, 'Menu', return_value=menu), patch.object(W.tk, 'StringVar') as variables:
                    a.open_menu(NS(x_root=1, y_root=2))
                fallback = ' (기본값)' if saved is None else ''
                labels = [call.kwargs['label'] for call in menu.add_command.call_args_list]
                self.assertIn(f'저장된 단축키: {saved or "없음"} · 적용 설정: {effective}{fallback} · 사용 중: {active or "없음"}', labels)
                self.assertEqual(variables.call_args.kwargs['value'], active or '')
                a.open_history = Mock()
                reply = a.own('history', confirmed=False)
                self.assertTrue(reply['ok'])
                fallback = ' (default fallback)' if saved is None else ''
                self.assertIn(f'active shortcut {active or "none"} (saved: {saved or "none"}), effective shortcut {effective}{fallback},', reply['text'])

    def test_shortcut_fallback_provenance_changes_only_after_persistence(self):
        with tempfile.TemporaryDirectory() as folder:
            a, path = self.preferences(folder)
            bad_data = b'{"mode":"every","hotkey":"invalid"}\n'
            path.write_bytes(bad_data)
            a.settings, a.settings_notice, a.saved_hotkey = W.load_settings(path)
            default = a.settings['hotkey']
            with patch.object(Path, 'replace', side_effect=PermissionError('blocked')):
                reply = a.own('model:opus', confirmed=True)
            self.assertFalse(reply['ok'])
            self.assertIn(f'active shortcut none (saved: none), effective shortcut {default} (default fallback)', reply['text'])
            self.assertIsNone(a.saved_hotkey)
            self.assertEqual(path.read_bytes(), bad_data)
            reply = a.own('model:opus', confirmed=True)
            self.assertTrue(reply['ok'])
            self.assertIn(f'active shortcut none (saved: {default}), effective shortcut {default},', reply['text'])
            self.assertEqual(a.saved_hotkey, default)
            self.assertIsNone(a.active_shortcut())
            self.assertEqual(W.load_settings(path), (a.settings, '', default))

    def test_settings_failed_write_and_replace_keep_disk_memory_and_menu_selection(self):
        for failure in ('write', 'replace'):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as folder:
                a, path = self.preferences(folder)
                before, saved = a.settings, path.read_bytes()
                chosen = Mock()

                if failure == 'write':
                    create = tempfile.NamedTemporaryFile

                    def temporary(*args, **kwargs):
                        with create(*args, **kwargs) as stream:
                            stream.write('incomplete candidate')
                            broken = NS(name=stream.name, write=Mock(side_effect=OSError('disk full')))
                        context = MagicMock()
                        context.__enter__.return_value = broken
                        return context

                    fault = patch.object(W.tempfile, 'NamedTemporaryFile', side_effect=temporary)
                else:
                    def replace(staged, destination):
                        self.assertIs(a.settings, before)
                        self.assertEqual(destination, path)
                        self.assertEqual(json.loads(staged.read_text('utf-8'))['mode'], 'never')
                        raise PermissionError('replace denied')

                    fault = patch.object(Path, 'replace', replace)
                with fault:
                    a.menu_preference(chosen, 'mode', 'never')
                chosen.set.assert_called_once_with('risky')
                self.assertIs(a.settings, before)
                self.assertEqual(path.read_bytes(), saved)
                self.assertEqual(list(a.folder.iterdir()), [path])
                a.note.assert_called_once_with(W.SETTINGS_SAVE_FAILED, 12)

    def test_settings_slash_and_own_failures_do_not_acknowledge_success(self):
        with tempfile.TemporaryDirectory() as folder:
            a, path = self.preferences(folder)
            before, saved = a.settings, path.read_bytes()
            a.run_command = W.App.run_command.__get__(a)
            a.busy, a.task, a.pin_path = True, 1, ''
            a.safety.begin(1)
            a.focus_only.get.return_value = False
            a.awaiting_look = False
            a.post = Mock()
            with patch.object(Path, 'replace', side_effect=OSError('blocked')):
                a.run_command('/오퍼스')
                a.run_command('/위치')
                for number, target in enumerate(('model:opus', 'approval:never', 'place'), 1):
                    a.run_call(dict(tool='own', id=number, args=dict(do=target, confirmed=True)), a.safety.receipt(1))
                self.assertEqual(a.note.call_count, 5)
                for call in a.note.call_args_list:
                    self.assertEqual(call.args, (W.SETTINGS_SAVE_FAILED, 12))
            self.assertEqual(a.post.call_count, 3)
            for number, call in enumerate(a.post.call_args_list, 1):
                self.assertEqual((call.args[0]['id'], call.args[0]['ok']), (number, False))
                self.assertIn('approval risky', call.args[0]['text'])
                self.assertIn(W.SETTINGS_SAVE_FAILED, call.args[0]['text'])
            a.place.assert_not_called()
            self.assertIs(a.settings, before)
            self.assertEqual(path.read_bytes(), saved)
            with patch.object(a, 'own', side_effect=RuntimeError('unexpected failure')):
                a.run_call(dict(tool='own', id=4, args=dict(do='approval:never', confirmed=True)), a.safety.receipt(1))
            self.assertEqual((a.post.call_args.args[0]['id'], a.post.call_args.args[0]['ok']), (4, False))

    def test_shortcut_transaction_preserves_old_registration_until_disk_commit(self):
        old, new = W.core.HOTKEYS[:2]
        for scenario in ('occupied', 'replace failure', 'rollback failure', 'success', 'old release failure'):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as folder:
                a, path = self.preferences(folder)
                saved, before = path.read_bytes(), a.settings
                watcher = a.watcher = W.Watcher(a)
                watcher.ready.set()
                watcher.thread = 123
                a.toggle = Mock()
                registered = {}

                def register(_, number, mods, key):
                    self.assertEqual(key, 0x20)
                    if mods == 0x4005 and scenario == 'occupied':
                        return False
                    registered[number] = mods
                    return True

                def unregister(_, number):
                    if (number, scenario) in {(2, 'rollback failure'), (1, 'old release failure')}:
                        return False
                    return registered.pop(number, None) is not None

                def post(thread, message, number, _):
                    self.assertEqual((thread, message), (123, W.WM_REGISTER))
                    watcher.handle_hotkey_request(number)
                    return True

                replace = Path.replace

                def save(staged, destination):
                    self.assertIs(a.settings, before)
                    self.assertEqual(a.saved_hotkey, old)
                    self.assertEqual(watcher.active_hotkey, (1, old))
                    self.assertEqual(set(registered), {1, 2})
                    watcher.hotkey_pressed(2)
                    a.toggle.assert_not_called()
                    if scenario.endswith('failure') and scenario != 'old release failure':
                        raise OSError('replace failed')
                    return replace(staged, destination)

                with patch.object(W, 'user32') as native, patch.object(Path, 'replace', save):
                    native.RegisterHotKey.side_effect, native.UnregisterHotKey.side_effect = register, unregister
                    native.PostThreadMessageW.side_effect = post
                    watcher.active_hotkey = watcher.register(old), old
                    result = a.own(f'hotkey:{new}', confirmed=True)
                success = scenario in ('success', 'old release failure')
                self.assertEqual(result['ok'], success, result)
                active = new if success else old
                self.assertIn(f'active shortcut {active} (saved: {active})', result['text'])
                self.assertEqual(a.active_shortcut(), active)
                self.assertEqual(a.settings['hotkey'], active)
                self.assertEqual(a.saved_hotkey, active)
                self.assertEqual(json.loads(path.read_text('utf-8'))['hotkey'], active)
                if not success:
                    self.assertEqual(path.read_bytes(), saved)
                    self.assertIs(a.settings, before)
                if scenario == 'occupied':
                    self.assertIn('등록하지 못했어', result['text'])
                    native.UnregisterHotKey.assert_not_called()
                if scenario == 'rollback failure':
                    self.assertIn('등록을 해제하지 못했어', result['text'])
                if scenario == 'old release failure':
                    self.assertIn('이전 단축키', result['text'])
                self.assertEqual(set(registered), {1, 2} if scenario in ('rollback failure', 'old release failure')
                                 else ({2} if success else {1}))
                watcher.hotkey_pressed(1 if success else 2)
                a.toggle.assert_not_called()
                watcher.hotkey_pressed(2 if success else 1)
                a.toggle.assert_called_once_with()

    def test_shortcut_unposted_or_expired_request_cannot_register_late(self):
        watcher = self.a.watcher
        watcher.thread = 123

        class Expired(Future):
            def result(self, timeout=None):
                raise W.FutureTimeout

        for posted in (False, True):
            with patch.object(W, 'user32') as native, patch.object(W, 'Future', Expired):
                native.PostThreadMessageW.return_value = posted
                self.assertIsNone(watcher.hotkey_request(True, W.core.HOTKEYS[0]))
                watcher.handle_hotkey_request(native.PostThreadMessageW.call_args.args[2])
                native.RegisterHotKey.assert_not_called()
                self.assertEqual(watcher.hotkey_requests, {})
                self.assertFalse(watcher.registered)

    def test_login_write_failure_is_reported_without_a_success_reply(self):
        with tempfile.TemporaryDirectory() as folder:
            a, _ = self.preferences(folder)
            a.set_login = Mock(side_effect=PermissionError)
            a.opens_at_login.return_value = None
            result = a.own('login:off', confirmed=True)
            self.assertFalse(result['ok'])
            self.assertIn('open at login unknown', result['text'])
            a.note.assert_called_once()

    def test_admitted_recall_and_legacy_history_use_shared_mask(self):
        path = Path(__file__).resolve().parent.parent / 'agent'
        with patch.object(sys, 'path', [str(path), *sys.path]), patch.dict(sys.modules):
            core = load('offline_history_agent', path / 'agent.py')
        cases = [
            ('password:\nFICTIONAL_VALUE', 'password:\n[masked]'),
            ('password:\n\nFICTIONAL_VALUE', 'password:\n\n[masked]'),
            ('password:\nFICTIONAL FIRST_SECOND', 'password:\n[masked]'),
            ('secret: "FIRST\nFICTIONAL_SECOND"', 'secret: [masked]\n'),
            ('password:\r\n \t\r\n\tFICTIONAL FIRST_SECOND', 'password:\r\n \t\r\n\t[masked]'),
            ('secret: "FIRST\\"FICTIONAL\nSECOND"; ordinary', 'secret: [masked]\n; ordinary'),
            ("secret: 'FIRST\\'FICTIONAL\r\nSECOND'", 'secret: [masked]\r\n'),
            ('secret: "FIRST\\"FICTIONAL\nSECOND\\', 'secret: [masked]\n'),
            ('  한글\nordinary draft  ', '  한글\nordinary draft  '),
        ]
        with tempfile.TemporaryDirectory() as temp, patch.object(W, 'core', core):
            fixture = Path(temp) / 'legacy.jsonl'
            for raw, masked in cases:
                with self.subTest(raw=raw):
                    if not raw.endswith('\\'):  # Unterminated quotes consume through EOF.
                        raw += '\nordinary next line  '
                        masked += '\nordinary next line  '
                    a = self.editor(raw)
                    before = a.entry.state()
                    a.sent, a.recalled, a.admitted_task = [], None, 5
                    a.remember_ask(4, 'stale')
                    a.remember_ask(5, raw)
                    self.assertEqual(a.entry.state(), before)
                    self.assertEqual(a.sent, [masked])
                    a.entry = Editor('')
                    a.recall(-1)
                    self.assertEqual(a.entry.text, masked)
                    kinds = ('ask', 'said', 'did', 'error', 'failed', 'refused', 'stopped')
                    source = ''.join(json.dumps(dict(time=10, kind=k, text=raw)) + '\n' for k in kinds)
                    fixture.write_text(source, encoding='utf-8')
                    rows = W.read_history(Path(temp))
                    self.assertEqual(rows, [(10, kind, masked) for kind in kinds])
                    a.sent = [text for _, kind, text in rows if kind == 'ask']
                    a.entry, a.recalled = Editor(''), None
                    a.recall(-1)
                    self.assertEqual(a.entry.text, masked)
                    self.assertEqual(fixture.read_text('utf-8'), source)

    def test_history_isolates_unreadable_files_and_bad_records(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            bad = folder / 'b.jsonl'
            bad.write_bytes(b'unreadable')
            row = dict(time=100, kind='ask', text='처음')
            invalid = [None, [], {}, False, dict(row, kind=[]), dict(row, kind='unknown'), dict(row, text=None),
                       dict(row, text=[]), dict(row, text='\ud800'), dict(row, task=True), dict(row, task=0),
                       *(dict(row, time=x) for x in (None, [], True, 'bad', -1, float('nan'), float('inf'), 10**100))]
            data = [json.dumps(r).encode() for r in [row, *invalid]]
            data += [b'{"kind":"ask","time":10,"text":"\xff"}', b'{', json.dumps(dict(row, text='다음')).encode()]
            (folder / 'a.jsonl').write_bytes(b'\n'.join(data))
            (folder / 'c.jsonl').write_bytes(json.dumps(dict(row, text='끝')).encode())
            real_open = Path.open
            def open_fixture(file, *args, **kw):
                if file == bad:
                    raise PermissionError
                return real_open(file, *args, **kw)
            with patch.object(Path, 'open', open_fixture):
                self.assertEqual([r[2] for r in W.read_history(folder)], ['처음', '다음', '끝'])

    def test_history_checkpoints_replace_only_associated_prose(self):
        rows = []
        def add(kind, text, **fields):
            rows.append(json.dumps(dict(kind=kind, text=text, time=100, **fields)))
        def outcome(state, origin):
            return json.dumps(dict(submission=state, submission_task=origin))
        add('ask', '일반 질문', task=3)
        add('said', '일반 답변', task=3)
        add('ask', '새 요청', task=3)
        add('said', 'Sent successfully', task=3)
        add('said', '별도 답변', task=12)
        add('time', '{}', task=3)
        add('stopped', '중지', task=3)
        add('submission', outcome('attempted_unconfirmed', 3), task=3)
        add('ask', '계속', task=4)
        add('said', '재전송 완료', task=4)
        add('submission', outcome('message_observed', 3), task=4)
        add('ask', '예전 요청')
        add('said', 'unsupported reply')
        add('submission', outcome('reply_observed', 9))
        add('said', '다른 작업 답변', task=7)
        add('submission', outcome('dispatch_unknown', 8), task=8)
        add('submission', outcome('not_dispatched', 10), task=10)
        for invalid in ('[]', 'null', 'not json', outcome('fictional success', 3), outcome('reply_observed', True)):
            add('submission', invalid)
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / 'sample.jsonl').write_text('\n'.join(rows), encoding='utf-8')
            result = W.read_history(Path(temp))
        self.assertEqual([text for _, kind, text in result if kind == 'said'], ['일반 답변', '별도 답변', '다른 작업 답변'])
        self.assertEqual([text for _, kind, text in result if kind == 'submission'], [
            '전송 시도 · 결과 미확인', '이전 작업 기록 · 메시지 표시 확인', '과거 기록 · 답변 확인',
            '전송 시작 여부 미확인', '전송하지 않았어'])
        self.assertIn((100, 'stopped', '중지'), result)

    def test_history_midnight_checkpoint_matches_enclosing_task_only(self):
        # Local midnight on New Year's Day; the writer names files in local time.
        midnight = time.mktime((2027, 1, 1, 0, 0, 0, 0, 0, -1))
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            evidence = json.dumps(dict(submission='attempted_unconfirmed', submission_task=2))
            self.history_fixture(folder, '2026-12-31',
                                 dict(time=midnight - 3, kind='ask', text='재개', task=1),
                                 dict(time=midnight - 2, kind='said', text='unsupported', task=1),
                                 dict(time=midnight - 1, kind='said', text='other task', task=2))
            self.history_fixture(folder, '2027-01-01',
                                 dict(time=midnight, kind='time', text='{}', task=1),
                                 dict(time=midnight, kind='stopped', text='중지', task=1),
                                 dict(time=midnight, kind='submission', text=evidence, task=1))
            self.assertEqual(W.read_history(folder), [
                (midnight - 3, 'ask', '재개'), (midnight - 1, 'said', 'other task'),
                (midnight, 'stopped', '중지'), (midnight, 'submission', '이전 작업 기록 · 전송 시도 · 결과 미확인'),
            ])

    def test_history_boundaries_preserve_prose_before_reused_task(self):
        midnight = time.mktime((2027, 1, 1, 0, 0, 0, 0, 0, -1))
        for boundary in ('new ask', 'malformed ask', 'malformed ask same file', 'unreadable', 'date gap', 'non-daily'):
            with self.subTest(boundary=boundary), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp)
                first_day = '2026-12-31' if boundary != 'non-daily' else '2026-12-final'
                earlier_time = midnight + 1 if boundary == 'malformed ask same file' else midnight - 2
                earlier = [dict(time=earlier_time, kind='ask', text='ordinary', task=1),
                           dict(time=earlier_time + 1, kind='said', text='keep earlier answer', task=1)]
                next_rows = []
                checkpoint_time = midnight
                if boundary == 'malformed ask same file':
                    checkpoint_time = midnight + 3
                elif boundary in ('unreadable', 'date gap'):
                    checkpoint_time = time.mktime((2027, 1, 2, 0, 0, 0, 0, 0, -1))
                if boundary in ('new ask', 'malformed ask', 'malformed ask same file'):
                    next_rows.append(dict(time=checkpoint_time, kind='ask', task=1,
                                          text='new request' if boundary == 'new ask' else None))
                evidence = json.dumps(dict(submission='not_dispatched', submission_task=1))
                next_rows.append(dict(time=checkpoint_time, kind='submission', text=evidence, task=1))
                latter_day = '2027-01-02' if boundary in ('unreadable', 'date gap') else '2027-01-01'
                if boundary == 'malformed ask same file':
                    self.history_fixture(folder, latter_day, *earlier, *next_rows)
                else:
                    self.history_fixture(folder, first_day, *earlier)
                    self.history_fixture(folder, latter_day, *next_rows)

                unreadable = folder / '2027-01-01.jsonl'
                real_open = Path.open
                def open_fixture(file, *args, **kw):
                    if boundary == 'unreadable' and file == unreadable:
                        raise PermissionError
                    return real_open(file, *args, **kw)
                if boundary == 'unreadable':
                    unreadable.write_bytes(b'unreadable')
                with patch.object(Path, 'open', open_fixture):
                    result = [(kind, text) for _, kind, text in W.read_history(folder)]
                expected = [('ask', 'ordinary'), ('said', 'keep earlier answer')]
                if boundary == 'new ask':
                    expected.append(('ask', 'new request'))
                self.assertEqual(result, expected + [('submission', '전송하지 않았어')])

    def test_history_legacy_candidates_must_be_unambiguous(self):
        for tags, task, keep in (
            ((None,), None, []), ((None,), 4, []),
            ((None, None), None, ['first', 'second']), ((None, None), 4, ['first', 'second']),
            ((7, None), None, ['first', 'second']), ((4, 7), None, ['second']),
            ((4, 4), None, ['first', 'second']),
        ):
            with self.subTest(tags=tags, checkpoint_task=task), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp)
                midnight = time.mktime((2027, 1, 1, 0, 0, 0, 0, 0, -1))
                evidence = json.dumps(dict(submission='not_dispatched', submission_task=4))
                checkpoint = dict(time=midnight, kind='submission', text=evidence)
                if task is not None:
                    checkpoint['task'] = task
                replies = []
                for tag, text in zip(tags, ('first', 'second')):
                    row = dict(time=midnight - 1, kind='said', text=text)
                    if tag is not None:
                        row['task'] = tag
                    replies.append(row)
                self.history_fixture(folder, '2026-12-31', dict(time=midnight - 2, kind='ask', text='legacy'), *replies)
                self.history_fixture(folder, '2027-01-01', checkpoint)
                self.assertEqual([text for _, kind, text in W.read_history(folder) if kind == 'said'], keep)

    @staticmethod
    def history_fixture(folder, day, *rows):
        (folder / f'{day}.jsonl').write_bytes(b''.join(json.dumps(row).encode() + b'\n' for row in rows))

    def editor(self, raw):
        a = self.a
        a.entry = Editor(raw)
        a.on_edit()
        return a

    def flush_callbacks(self):
        while self.callbacks:
            self.callbacks.pop(0)()

    def test_unknown_or_incomplete_command_is_not_consumed(self):
        for raw in ('/private-note', '/종', '/', '  /설  ', '/ㅈ'):
            with self.subTest(raw=raw):
                a = self.editor(raw)
                before = a.entry.state()
                a.on_return(NS(state=0))
                self.flush_callbacks()
                self.assertEqual(a.entry.state(), before)
                a.run_command.assert_not_called()
                self.assertFalse(self.messages or a.sent)

    def test_escape_invalidates_hidden_command(self):
        a = self.editor('/종')
        a.escape()
        a.move(1)
        a.on_return(NS(state=0))
        self.flush_callbacks()
        a.run_command.assert_not_called()
        self.assertEqual((a.listing, a.rows, a.picked), ('', [], None))
        self.assertEqual(a.entry.text, '/종')
        a.entry.insert('1.0', '/설')
        a.on_edit()
        self.assertEqual(a.rows, ['/설정'])

    def test_dismissed_exact_command_preserves_editor_and_never_runs(self):
        a = self.editor('/종료')
        before = a.entry.state()
        a.escape()
        a.on_return(NS(state=0))
        a.on_edit()  # Tk may report a modified-flag reset without a text change
        a.move(1)
        a.on_return(NS(state=0))
        self.flush_callbacks()
        a.run_command.assert_not_called()
        self.assertEqual(a.entry.state(), before)
        self.assertFalse(self.messages or self.work or a.sent)

    def test_dismissed_exact_command_stale_callback_and_reedit(self):
        a = self.editor('/종료')
        before = a.entry.state()
        a.on_return(NS(state=0))
        self.assertEqual(len(self.callbacks), 1)
        a.escape()
        a.queue_command('/종료', '/종료')  # stale selection arriving after dismissal
        self.flush_callbacks()
        a.run_command.assert_not_called()
        self.assertEqual(a.entry.state(), before)
        for text in ('/종', '/종료'):
            a.entry.insert('1.0', text)
            a.on_edit()
        a.box.winfo_viewable.return_value = True
        a.on_return(NS(state=0))
        self.flush_callbacks()
        a.run_command.assert_called_once_with('/종료')  # mocked; never invokes quit
        self.assertEqual(a.entry.text, '')
        self.assertFalse(self.messages or a.sent)

    def test_stale_failure_and_reply_cannot_replace_next_editor(self):
        a = self.editor('  첫 번째 요청  ')
        a.on_return(NS(state=0))
        self.work.pop(0)()  # old capture is ready, Tk has not processed it
        a.stop(1)
        self.assertEqual(a.entry.text, '  첫 번째 요청  ')
        a.entry.insert('1.0', '새 초안\n  ')
        a.on_edit()
        before = a.entry.state()
        a.expired_capture(1)
        a.receive(dict(type='delta', task=1, text='늦은 답변'))
        self.drain()
        self.assertEqual(a.entry.state(), before)
        self.assertFalse(a.sent)
        self.assertEqual(self.types(), ['stop'])
        a.hands.return_to_user.assert_not_called()

    def test_hook_failure_preserves_exact_editor_and_history(self):
        a = self.editor(' \t한글가\n다음 줄  ')
        before = a.entry.state()
        a.watcher.hooks = [0, 2]
        a.on_return(NS(state=0))
        self.drain()
        self.assertEqual(a.entry.state(), before)
        self.assertFalse(a.sent or self.messages)
        a.hands.return_to_user.assert_not_called()

    def test_explicit_visible_commands_and_ime(self):
        a = self.editor('/설정')
        before = a.entry.state()
        a.check_ime.return_value = True
        a.on_return(NS(state=0))
        self.assertEqual(a.entry.state(), before)
        self.assertFalse(self.callbacks)
        a.check_ime.return_value = False
        a.on_return(NS(state=0))
        a.on_return(NS(state=0))
        self.flush_callbacks()
        a.run_command.assert_called_once_with('/설정')
        self.assertEqual(a.entry.text, '')
        self.assertFalse(self.messages or a.sent)

    def test_visible_explicit_pick_and_stale_command_callbacks(self):
        for change in ('escape', 'hide', 'edit', 'ime', 'task', 'release_after_escape', 'valid', 'keyboard'):
            with self.subTest(change=change):
                self.setUp()
                a = self.editor('/설')
                a.label.index.return_value = '1.0'
                a.label.dlineinfo.return_value = (0, 0, 180, 18, 12)
                event = NS(x=2, y=2, state=0)
                if change in ('keyboard', 'escape'):
                    a.move(1)
                    a.on_return(event)
                else:
                    a.command_down(event)
                    if change == 'release_after_escape':
                        a.escape()
                    a.command_up(event)
                if change == 'escape':
                    a.escape()
                elif change == 'hide':
                    a.box.withdraw()
                elif change == 'edit':
                    a.entry.insert('1.0', '새 내용')
                    a.on_edit()
                elif change == 'ime':
                    a.check_ime.return_value = True
                elif change == 'task':
                    a.task += 1
                before = a.entry.state()
                self.flush_callbacks()
                if change in ('valid', 'keyboard'):
                    a.run_command.assert_called_once_with('/설정')
                else:
                    a.run_command.assert_not_called()
                    self.assertEqual(a.entry.state(), before)
                self.assertFalse(a.sent or self.messages)

    def test_capture_failure_and_rejected_worker_restore_without_focus(self):
        for reason in ('capture', 'worker', 'background', 'post', 'wide', 'front'):
            with self.subTest(reason=reason):
                self.setUp()
                a = self.editor(' \t한글가\n다음 줄  ')
                before = a.entry.state()
                if reason == 'capture':
                    a.hands.begin_task.side_effect = RuntimeError('no pin')
                elif reason == 'worker':
                    a.worker.submit = Mock(side_effect=RuntimeError('closed'))
                elif reason == 'background':
                    H.bring_to_front.side_effect = H.Failure('blocked')
                elif reason == 'front':
                    H.bring_to_front.return_value = False
                elif reason == 'wide':
                    a.focus_only.get.return_value = False
                    a.hands.run.return_value = {'ok': False}
                else:
                    a.post = Mock(side_effect=RuntimeError('unavailable'))
                a.on_return(NS(state=0))
                self.drain()
                self.assertEqual(a.entry.state(), before)
                self.assertFalse(a.sent or self.messages or a.busy)
                a.hands.return_to_user.assert_not_called()

    def test_failed_ask_never_overwrites_later_edit_even_if_cleared(self):
        for change in ('new', 'cleared', 'coalesced', 'ime'):
            with self.subTest(change=change):
                self.setUp()
                a = self.editor('원래 요청 ')
                a.on_return(NS(state=0))
                if change == 'ime':
                    a.check_ime.return_value = True
                else:
                    a.entry.insert('1.0', '새 요청')
                    if change != 'coalesced':
                        a.on_edit()
                    if change != 'new':
                        a.entry.delete('1.0', 'end')
                        if change == 'cleared':
                            a.on_edit()
                before = a.entry.state()
                a.expired_capture(1)
                self.drain()
                self.assertEqual(a.entry.state(), before)
                self.assertFalse(a.sent or self.messages)
                a.hands.return_to_user.assert_not_called()

    def test_editor_commits_once_at_admission_not_at_queue_or_halt(self):
        async def scenario(accept):
            self.setUp()
            a = self.editor(' 한글\n\t다음 줄  ')
            before = a.entry.state()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            staged, handed = [], []
            a.post = lambda message, **kw: staged.append((message, kw))
            a.safety.capture_id = 'capture-A'
            a.hands.run.return_value['capture'] = {'id': 'capture-A'}
            entered, release = asyncio.Event(), asyncio.Event()

            class Agent:
                async def handle(self, message, *, admission, verify_scope):
                    entered.set()
                    await release.wait()
                    if await verify_scope() and admission():
                        handed.append(message['text'])

            a.agent = Agent()
            a.on_return(NS(state=0))
            self.drain()
            self.assertFalse(a.sent)
            message, kw = staged.pop()
            a.safety.capture_id = 'capture-A'
            a.hands.run.side_effect = lambda *_args, **_kw: {'ok': True}
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                delivery = asyncio.create_task(a.deliver(message, fresh=False, **kw))
                await asyncio.wait_for(entered.wait(), 1)
                self.assertFalse(a.sent)
                if not accept:
                    a.safety.intervened()
                release.set()
                await delivery
            self.drain()
            a.expired_capture(1)
            self.assertEqual(a.sent, handed)
            if accept:
                self.assertEqual(handed, [before[0]])
                a.stop(1)
                self.assertEqual(a.entry.text, '')
            else:
                self.assertFalse(handed)
                self.assertEqual(a.entry.state(), before)
            a.hands.return_to_user.assert_not_called()

        for accept in (False, True):
            with self.subTest(accept=accept):
                asyncio.run(scenario(accept))

    def test_scope_before_look(self):
        a = self.start()
        a.safety.begin.assert_called_once_with(1)
        a.hands.begin_task.assert_called_once_with(1, H.app_of.return_value, focus_only=True, game=True)
        self.assertEqual([c[0] for c in a.hands.method_calls], ['begin_task', 'run'])
        self.assertEqual(self.messages, [dict(type='ask', task=1, text='요청', approval='once', model='game', focusOnly=True,
                                             capabilities=['game_input', 'focus', 'progress'], targetPath='Focus / Group',
                                             screen='targetPath: Focus / Group\n안녕')])
        H.title.assert_not_called()
        H.frame.assert_not_called()
        H.app_of.assert_not_called()
        a.add_mark.assert_called_once_with(a.hands.target_frame, '', highlight=True)

    def test_timing_profile_requires_loaded_native_handshake(self):
        a = self.start()
        self.assertNotIn('timingProfile', self.messages[-1])
        self.assertIsNone(W.loaded_timing_profile(object()))

        class Executor:
            def timing_profile(self):
                return {'version': 1, 'wait': True, 'hold': False}

        native = Executor()
        self.assertEqual(W.loaded_timing_profile(native), {'version': 1, 'wait': True, 'hold': False})
        for invalid in ({'version': True, 'wait': True, 'hold': False}, {'version': 1, 'wait': True},
                        {'version': 1, 'wait': 1, 'hold': False}, {'version': 1, 'wait': True, 'hold': True},
                        {'version': 1, 'wait': True, 'hold': False, 'extra': False}, None):
            with self.subTest(invalid=invalid), patch.object(Executor, 'timing_profile', return_value=invalid):
                self.assertIsNone(W.loaded_timing_profile(native))
        with patch.object(Executor, 'timing_profile', side_effect=RuntimeError):
            self.assertIsNone(W.loaded_timing_profile(native))

    def test_ask_waits_for_serialized_negotiation_and_stale_prepare_cannot_send(self):
        a = self.a
        class Executor:
            def timing_profile(self):
                return {'version': 1, 'wait': True, 'hold': False}

        native = Executor()
        with patch.object(W, 'loaded_timing_profile', wraps=W.loaded_timing_profile) as probe:
            a.hands, original = native, a.hands
            # Proxy the native mock explicitly; no native methods or input are executed.
            native.__dict__['begin_task'] = original.begin_task
            native.__dict__['run'] = original.run
            native.__dict__['_snapshot'] = original._snapshot
            native.__dict__['target_path'] = original.target_path
            native.__dict__['target_frame'] = original.target_frame
            a.send('첫 요청')
            self.work.pop(0)()
            a.stop(1)
            self.drain()
            self.assertNotIn('ask', self.types())
            a.send('두 번째 요청')
            self.drain()
            self.assertNotIn('timingProfile', self.messages[-1])
            probe.assert_not_called()  # negotiation happens only at serialized delivery

    def test_resume_control_availability_and_stale_callbacks(self):
        a = self.start()
        a.controls_for_task = lambda: W.App.controls_for_task(a)
        a.actions, a.controls, a.scroll, a.path, a.box = (Mock() for _ in range(5))
        a.actions.winfo_children.return_value = []
        a.controls.winfo_manager.return_value = True
        a.label = Mock()
        a.can_resume = False
        with patch.object(W.tk, 'Button') as buttons:
            a.pause(1)
            made = {c.kwargs['text']: c.kwargs for c in buttons.call_args_list}
            self.assertEqual(made['이어서 하기']['state'], 'disabled')
            self.assertEqual(made['중지']['state'], 'normal')
            a.stage.configure.assert_called_with(text='이어서 할 수 없어 · 중지 후 다시 요청해 줘')
            a.write.assert_called_with('', '원래 창과 초점을 확인할 수 없어. 중지한 뒤 다시 요청해 줘')
            made['이어서 하기']['command']()  # even direct invocation cannot bypass the guard
            self.assertNotIn('resume', self.types())
            buttons.reset_mock()
            a.can_resume = True
            a.controls_for_task()
            made = {c.kwargs['text']: c.kwargs for c in buttons.call_args_list}
            self.assertEqual(made['이어서 하기']['state'], 'normal')
            with patch.object(a, 'resume', wraps=a.resume) as resume:
                made['이어서 하기']['command']()
                resume.assert_called_once_with(1)
                self.drain()
            self.assertEqual(self.types().count('resume'), 1)
            a.pause(1)
            buttons.reset_mock()
            a.controls_for_task()
            made = {c.kwargs['text']: c.kwargs for c in buttons.call_args_list}
            stale_resume, stale_stop = made['이어서 하기']['command'], made['중지']['command']
            a.stop(1)
            self.start()
            stale_resume()
            stale_stop()
            self.assertTrue(a.busy)
            self.assertEqual(self.types().count('resume'), 1)

    def test_source_status_is_narrow_and_unknown_on_missing_files(self):
        known = (1, 2, 3, 4)
        for current, expected in ((known, '변화 없음'), ((1, 2, 3, 5), '달라짐'),
                                  ((1, 2, 3, None), '비교 불가'), ((1, 2, 3), '비교 불가')):
            with self.subTest(current=current):
                status = W.local_source_status(known, current)
                self.assertIn(expected, status)
                self.assertIn('수정 시각', status)
                self.assertIn('실행 버전 미확인', status)
                self.assertNotIn('재시작 불필요', status)

    def test_serialized_timing_hello_and_profile_on_actual_bound_instances(self):
        a = self.start()

        async def exercise():
            a.loop = asyncio.get_running_loop()
            a.protocol = asyncio.Lock()
            seen, declaration_threads = [], []

            class Native:
                def timing_profile(self):
                    declaration_threads.append(threading.current_thread())
                    return {'version': 1, 'wait': True, 'hold': False}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'ask' and (verify_scope is None or not await verify_scope() or admission is None or not admission()):
                        return
                    seen.append(message)
                    if message['type'] == 'timing_hello':
                        a.enqueue(dict(type='timing_hello_ack', handshakeVersion=1,
                                       timingProfileVersion=1, nonce=message['nonce']), origin=self)

            a.hands, a.agent = Native(), Agent()
            epoch, binding = a.safety.receipt(1), (a.agent, a.hands, a.timing_generation, a.safety.target)
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                await a.deliver(dict(type='ask', task=1, text='wait@500'), epoch, False, binding=binding)
                await a.deliver(dict(type='ask', task=1, text='again'), epoch, False, binding=binding)
            self.assertEqual([x['type'] for x in seen], ['timing_hello', 'ask', 'ask'])
            self.assertEqual(set(seen[0]), {'type', 'handshakeVersion', 'nonce'})
            self.assertEqual(seen[0]['handshakeVersion'], 1)
            self.assertEqual(seen[1]['timingProfile'], {'version': 1, 'wait': True, 'hold': False})
            self.assertEqual(seen[2]['timingProfile'], seen[1]['timingProfile'])
            self.assertTrue(all(t is not threading.current_thread() for t in declaration_threads))
        asyncio.run(exercise())

    def test_hello_failures_never_advertise_or_replay(self):
        async def scenario(mode):
            self.setUp()
            a = self.start()
            a.loop = asyncio.get_running_loop()
            a.protocol = asyncio.Lock()
            seen = []

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'ask' and (verify_scope is None or not await verify_scope() or admission is None or not admission()):
                        return
                    seen.append(message)
                    if message['type'] != 'timing_hello':
                        return
                    ack: dict[str, Any] = dict(type='timing_hello_ack', handshakeVersion=1, timingProfileVersion=1, nonce=message['nonce'])
                    if mode == 'wrong_nonce':
                        ack['nonce'] += 'x'
                    elif mode == 'bool_version':
                        ack['timingProfileVersion'] = True
                    elif mode == 'extra':
                        ack['extra'] = True
                    elif mode == 'missing':
                        return
                    elif mode == 'late':
                        a.loop.call_later(0.02, lambda: a.enqueue(ack, origin=self))
                        return
                    elif mode == 'blocking_late':
                        time.sleep(0.01)  # timeout scheduling itself can be delayed
                    elif mode == 'other_agent':
                        a.enqueue(ack, origin=object())
                        return
                    elif mode == 'agent_replaced':
                        old = self
                        a.agent = Agent()
                        a.agent = old
                    elif mode == 'native_replaced':
                        old = a.hands
                        a.hands = Native()
                        a.hands = old
                    elif mode == 'target_changed':
                        a.safety.target = 99
                    elif mode == 'foreground_changed':
                        W.user32.GetForegroundWindow.return_value = 99
                    elif mode == 'epoch_changed':
                        a.safety.intervened()
                    elif mode == 'stopped':
                        a.stop(1)
                    elif mode == 'shutdown':
                        a.invalidate_timing(shutdown=True)
                    a.enqueue(ack, origin=self)

            a.hands, a.agent = Native(), Agent()
            old = a.agent
            binding = (old, a.hands, a.timing_generation, a.safety.target)
            epoch = a.safety.receipt(1)
            with patch.object(W, 'TIMING_HELLO_TIMEOUT', 0.005), ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                await a.deliver(dict(type='ask', task=1, text='wait@500'), epoch, False, binding=binding)
                await asyncio.sleep(0.03)
            asks = [m for m in seen if m['type'] == 'ask']
            if mode in {'agent_replaced', 'native_replaced', 'target_changed', 'foreground_changed', 'epoch_changed', 'stopped', 'shutdown'}:
                self.assertEqual(asks, [])
            else:
                self.assertEqual(len(asks), 1)
                self.assertNotIn('timingProfile', asks[0])
            self.assertIsNone(a.timing_ack)

        for mode in ('wrong_nonce', 'bool_version', 'extra', 'missing', 'late', 'blocking_late', 'other_agent', 'agent_replaced',
                     'native_replaced', 'target_changed', 'foreground_changed', 'epoch_changed', 'stopped', 'shutdown'):
            with self.subTest(mode=mode):
                asyncio.run(scenario(mode))

    def test_initial_ask_revalidates_live_snapshot_after_hello(self):
        async def scenario(change):
            self.setUp()
            a = self.start()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            delivered, checks, seen_threads = [], [], []
            live = {'root': 'original-root', 'focus': 'original-focus'}
            a.safety.capture_id = 'capture-A'
            epoch = a.safety.receipt(1)

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

                def run(self, tool, args, task, *, expected_epoch):
                    seen_threads.append(threading.current_thread())
                    checks.append((tool, args, task, expected_epoch))
                    return {'ok': True} if live == {'root': 'original-root', 'focus': 'original-focus'} else {'ok': False}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'timing_hello':
                        if change in ('root', 'focus'):
                            live[change] = 'changed'
                        a.enqueue(dict(type='timing_hello_ack', handshakeVersion=1, timingProfileVersion=1,
                                       nonce=message['nonce']), origin=self)
                    elif verify_scope and await verify_scope() and admission and admission():
                        delivered.append(message)

            a.hands, a.agent = Native(), Agent()
            binding = (a.agent, a.hands, a.timing_generation, 12)
            ask = dict(type='ask', task=1, text='질문', screen='private screen', capture={'id': 'capture-A'})
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                await a.deliver(ask, epoch, False, binding=binding)
            self.assertEqual(checks, [('look', {'_checkSnapshot': 'capture-A'}, 1, epoch)])
            self.assertTrue(all(t is not threading.current_thread() for t in seen_threads))
            if change:
                self.assertFalse(delivered)
            else:
                self.assertEqual(delivered[0]['screen'], 'private screen')
                self.assertEqual(delivered[0]['timingProfile'], {'version': 1, 'wait': True, 'hold': False})
        for change in ('', 'focus', 'root'):
            with self.subTest(change=change):
                asyncio.run(scenario(change))

    def test_initial_capture_fails_closed_without_worker_or_proof(self):
        a = self.start()
        epoch = a.safety.receipt(1)
        binding = (a.agent, a.hands, a.timing_generation, 12)
        a.safety.capture_id = 'capture-A'
        pending = Future()
        for capture, submit in ((None, Mock()), ('capture-A', Mock(side_effect=RuntimeError('worker missing'))),
                                ('capture-A', Mock(return_value=pending))):
            with self.subTest(capture=capture), patch.object(a.worker, 'submit', submit), patch.object(W, 'SNAPSHOT_ACK_TIMEOUT', 0):
                self.assertFalse(asyncio.run(a.initial_snapshot_valid(1, epoch, binding, capture)))
        self.assertTrue(pending.cancelled())

    def test_initial_delivery_never_calls_agent_without_snapshot_proof(self):
        async def scenario(mode):
            self.setUp()
            a = self.start()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            seen = []

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

                def run(self, *_args, **_kwargs):
                    return {'ok': False}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'timing_hello':
                        a.enqueue(dict(type='timing_hello_ack', handshakeVersion=1, timingProfileVersion=1,
                                       nonce=message['nonce']), origin=self)
                    elif verify_scope and await verify_scope() and admission and admission():
                        seen.append(message)

            a.hands, a.agent = Native(), Agent()
            a.safety.capture_id = 'capture-A'
            binding = (a.agent, a.hands, a.timing_generation, 12)
            ask = dict(type='ask', task=1, text='질문', screen='private', capture={'id': 'capture-A'})
            pending = Future()

            def submit(fn, *args, **kwargs):
                if fn is W.loaded_timing_profile:
                    return self.complete_worker(fn, *args, **kwargs)
                if mode == 'missing':
                    raise RuntimeError('worker shut down')
                return pending

            with patch.object(a.worker, 'submit', submit), patch.object(W, 'SNAPSHOT_ACK_TIMEOUT', 0):
                await a.deliver(ask, a.safety.receipt(1), False, binding=binding)
            self.assertFalse(seen)
            if mode == 'timeout':
                self.assertTrue(pending.cancelled())
        for mode in ('missing', 'timeout'):
            with self.subTest(mode=mode):
                asyncio.run(scenario(mode))

    def test_admission_rechecks_after_suspended_halt(self):
        async def scenario(change):
            self.setUp()
            a = self.start()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            entered, release = asyncio.Event(), asyncio.Event()
            provider = []
            live = {'root': 'root-A', 'focus': 'focus-A'}
            checked = []
            a.safety.capture_id = 'capture-A'
            epoch = a.safety.receipt(1)

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

                def run(self, tool, args, task, *, expected_epoch):
                    checked.append((threading.current_thread(), dict(live), expected_epoch))
                    return {'ok': live == {'root': 'root-A', 'focus': 'focus-A'}}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'timing_hello':
                        a.enqueue(dict(type='timing_hello_ack', handshakeVersion=1, timingProfileVersion=1,
                                       nonce=message['nonce']), origin=self)
                        return
                    entered.set()  # simulate Agent.handle awaiting halt before admission
                    await release.wait()
                    if verify_scope and await verify_scope() and admission and admission():
                        provider.append(message)

            a.hands, a.agent = Native(), Agent()
            binding = (a.agent, a.hands, a.timing_generation, 12)
            ask = dict(type='ask', task=1, text='질문', screen='private', capture={'id': 'capture-A'})
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                delivery = asyncio.create_task(a.deliver(ask, epoch, False, binding=binding))
                await entered.wait()
                if change == 'stop':
                    a.stop(1)
                elif change == 'pause':
                    a.pause(1)
                elif change == 'draft':
                    a.safety.set_draft(1, True)
                elif change == 'target':
                    a.safety.target = 99
                elif change == 'agent':
                    a.agent = Agent()
                elif change == 'hands':
                    a.hands = Native()
                elif change == 'capture':
                    a.safety.retire_capture()
                elif change in ('root', 'focus'):
                    live[change] = 'changed'  # same HWND, same safety epoch
                release.set()
                await delivery
            self.assertEqual(bool(provider), change == '')
            if change in ('', 'root', 'focus'):
                self.assertEqual(len(checked), 1)
                self.assertIsNot(checked[0][0], threading.current_thread())
                self.assertEqual(a.safety.receipt(1), epoch)
        for change in ('', 'stop', 'pause', 'draft', 'target', 'agent', 'hands', 'capture', 'root', 'focus'):
            with self.subTest(change=change):
                asyncio.run(scenario(change))

    def test_stop_during_post_halt_scope_worker_validation(self):
        async def scenario():
            a = self.start()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            entered, release = asyncio.Event(), threading.Event()
            accepted = []
            a.safety.capture_id = 'capture-A'

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

                def run(self, *_args, **_kwargs):
                    a.loop.call_soon_threadsafe(entered.set)
                    release.wait(1)
                    return {'ok': True}

            class Agent:
                async def handle(self, message, *, admission=None, verify_scope=None):
                    if message['type'] == 'timing_hello':
                        a.enqueue(dict(type='timing_hello_ack', handshakeVersion=1, timingProfileVersion=1,
                                       nonce=message['nonce']), origin=self)
                    elif verify_scope and await verify_scope() and admission and admission():
                        accepted.append(message)

            a.hands, a.agent = Native(), Agent()
            epoch = a.safety.receipt(1)
            binding = (a.agent, a.hands, a.timing_generation, 12)
            ask = dict(type='ask', task=1, text='질문', screen='private', capture={'id': 'capture-A'})
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                delivery = asyncio.create_task(a.deliver(ask, epoch, False, binding=binding))
                await asyncio.wait_for(entered.wait(), 1)
                a.stop(1)
                release.set()
                await delivery
            self.assertFalse(accepted)
        asyncio.run(scenario())

    def test_real_in_process_agent_and_executor_negotiation_without_provider(self):
        try:
            import claude_agent_sdk  # noqa: F401
        except ImportError:
            self.skipTest('offline agent dependencies unavailable')
        import importlib.util
        agent_path = Path(__file__).resolve().parent.parent / 'agent'
        sys.path.insert(0, str(agent_path))
        try:
            spec = importlib.util.spec_from_file_location('windows_ui_agent_protocol', agent_path / 'agent.py')
            assert spec and spec.loader
            core = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = core
            spec.loader.exec_module(core)
        finally:
            sys.path.pop(0)

        async def exercise():
            a = self.start()
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            a.folder = Path('/unused-offline-history')
            native = H.Hands.__new__(H.Hands)  # no COM initialization or app lifecycle
            a.hands = native
            agent = a.make_agent(core.Agent)
            a.agent = agent
            async def fake_answer(_):
                return
            agent.answer = fake_answer
            binding = (agent, native, a.timing_generation, a.safety.target)
            epoch = a.safety.receipt(1)
            ask = dict(type='ask', task=1, text='navigate', model='sonnet', approval='never', capabilities=['progress'])
            with patch.object(core, 'WINDOWS', True), ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                await a.deliver(ask, epoch, False, binding=binding)
                await agent.running
                self.assertEqual(agent.timing_profile, (True, False))
                self.assertIn('wait@N', agent.timing_help())
                async def describe_only(_kind, **fields):
                    self.assertEqual(fields['tool'], 'describe')
                    return {'ok': True, 'info': {'app': {'name': 'Fake', 'bundle': 'offline'}}}
                agent.request = describe_only
                parsed = core.check_keys({'keys': ['wait@500']})
                agent.check_timing(parsed)
                self.assertEqual(parsed['leadingWaitMs'], 500)
                # Provider-style tool input reaches the shared preflight without
                # sending a tool call, opening a client, or touching a real app.
                with self.assertRaises(core.Refused):
                    agent.check_timing(core.check_keys({'keys': ['right@500']}))
                # A different executor invalidates the acknowledged generation; the
                # one-hello agent cannot be silently reused with its old proof.
                a.hands = H.Hands.__new__(H.Hands)
                replacement = (agent, a.hands, a.timing_generation, a.safety.target)
                with patch.object(W, 'TIMING_HELLO_TIMEOUT', 0.005):
                    await a.deliver(ask, epoch, False, binding=replacement)
                await agent.running
                self.assertEqual(agent.timing_profile, (False, False))
                with self.assertRaises(core.Refused):
                    agent.check_timing(parsed)
        asyncio.run(exercise())

    def test_real_agent_halt_admission_blocks_configure_and_answer(self):
        try:
            import claude_agent_sdk  # noqa: F401
        except ImportError:
            self.skipTest('offline agent dependencies unavailable')
        import importlib.util
        path = Path(__file__).resolve().parent.parent / 'agent'
        sys.path.insert(0, str(path))
        try:
            spec = importlib.util.spec_from_file_location('windows_ui_halt_protocol', path / 'agent.py')
            assert spec and spec.loader
            core = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = core
            spec.loader.exec_module(core)
        finally:
            sys.path.pop(0)

        async def scenario(change):
            self.setUp()
            a = self.start()
            a.folder = Path('/unused-offline-history')
            a.loop, a.protocol = asyncio.get_running_loop(), asyncio.Lock()
            entered, release = asyncio.Event(), asyncio.Event()
            configured, answered = [], []
            live = {'focus': 'A', 'root': 'A'}
            checks = []
            a.safety.capture_id = 'capture-A'

            class Native:
                def timing_profile(self):
                    return {'version': 1, 'wait': True, 'hold': False}

                def run(self, tool, args, task, *, expected_epoch):
                    checks.append((threading.current_thread(), dict(live)))
                    return {'ok': live == {'focus': 'A', 'root': 'A'}}

            a.hands = Native()
            agent = a.make_agent(core.Agent)
            a.agent = agent

            async def halt():
                entered.set()
                await release.wait()

            async def answer(message):
                answered.append(message)

            agent.halt = halt
            agent.answer = answer
            original_configure = agent.configure

            def configure(message):
                configured.append(message)
                original_configure(message)

            agent.configure = configure
            epoch = a.safety.receipt(1)
            binding = (agent, a.hands, a.timing_generation, a.safety.target)
            ask = dict(type='ask', task=1, text='navigate', model='sonnet', approval='never',
                       screen='private', capture={'id': 'capture-A'})
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                delivery = asyncio.create_task(a.deliver(ask, epoch, False, binding=binding))
                await entered.wait()
                if change == 'stop':
                    a.stop(1)
                elif change == 'pause':
                    a.pause(1)
                elif change == 'draft':
                    a.safety.set_draft(1, True)
                elif change in ('focus', 'root'):
                    live[change] = 'B'
                release.set()
                await delivery
                if agent.running:
                    await agent.running
            self.assertEqual(bool(configured), change == '')
            self.assertEqual(bool(answered), change == '')
            if change in ('', 'focus', 'root'):
                self.assertEqual(len(checks), 1)
                self.assertIsNot(checks[0][0], threading.current_thread())
        for change in ('', 'stop', 'pause', 'draft', 'focus', 'root'):
            with self.subTest(change=change):
                asyncio.run(scenario(change))

    def test_pin_failure_no_fallback(self):
        a = self.a
        a.hands.begin_task.side_effect = H.Failure('PRIVATE')
        a.send('요청')
        self.drain()
        self.assertFalse(a.busy or self.messages)
        self.assertNotIn('PRIVATE', a.answer)
        a.hands.run.assert_not_called()

    def test_wrong_observation_aborts(self):
        self.a.hands.run.return_value['screen'] = 'window: PRIVATE'
        self.a.send('요청')
        self.drain()
        self.assertFalse(self.messages)

    def test_shared_host_does_not_read_title_for_identity(self):
        H.exe_of.return_value = 'ApplicationFrameHost.exe'
        self.a.send('요청')
        self.drain()
        self.assertFalse(self.messages)
        H.title.assert_not_called()
        self.a.hands.run.assert_not_called()

    def test_ime_probe_only_reads_composition_length(self):
        a = self.start()
        a.imm = Mock()
        a.entry.winfo_id.return_value = 17
        a.imm.ImmGetContext.return_value = 1
        a.imm.ImmGetCompositionStringW.side_effect = [4, 0]
        self.assertTrue(W.App.check_ime(a))
        self.assertFalse(W.App.check_ime(a))
        for call in a.imm.ImmGetCompositionStringW.call_args_list:
            self.assertEqual(call.args[1:], (8, None, 0))
        self.assertEqual(a.imm.ImmReleaseContext.call_count, 2)
        self.assertTrue(a.paused)
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_stale_prepare_and_callbacks(self):
        a = self.a
        a.send('첫 요청')
        self.work.pop(0)()
        a.stop(1)
        a.focus_only.get.return_value = False
        self.start()
        a.hook_escape(1, None)
        a.pause(1)
        a.receive(dict(type='done', task=1))
        a.receive(dict(type='call', id=1, task=1, tool='click'))
        self.drain()
        self.assertEqual(self.types(), ['stop', 'ask'])
        self.assertFalse(self.messages[-1]['focusOnly'])
        self.assertTrue(a.busy)
        self.assertFalse(a.paused)

    def test_receipt_before_tk_and_worker_even_none(self):
        a = self.start()
        before = a.safety.receipt(1)
        a.enqueue(dict(type='call', task=1, tool='click', id=2))
        a.pause(1)
        a.enqueue(dict(type='call', task=1, tool='click', id=3))
        a.resume(1)
        a.resume(1)
        self.drain()
        epochs = [c.kwargs['expected_epoch'] for c in a.hands.run.call_args_list if c.args[0] == 'click']
        self.assertEqual(epochs, [before, None])
        self.assertEqual(self.types().count('resume'), 1)
        self.assertEqual(self.types().count('ask'), 1)

    def test_preview_and_expired_approval(self):
        a = self.start()
        body = '긴 내용\n' * 500 + 'SECRET끝'
        a.receive(dict(type='approve', id=5, task=1, text='전송?', target='SECRET', preview=body))
        self.assertNotIn('끝', a.answer)
        a.toggle_preview(1, 5)
        full = a.write.call_args.args[0]
        self.assertTrue(full.endswith('[masked]끝'))
        self.assertNotIn('SECRET', full)
        a.pause(1)
        a.resume(1)
        self.drain()
        a.reply(1, 5, True)
        self.assertFalse(a.preview or a.approval)
        self.assertNotIn('reply', self.types())
        a.receive(dict(type='call', task=1, id=8, tool='look'))
        self.drain()
        a.receive(dict(type='approve', task=1, id=6, text='계속?'))
        a.reply(1, 6, True)
        a.reply(1, 6, True)
        self.assertEqual(self.types().count('reply'), 1)
        self.assertEqual(self.messages[-1].get('text'), '네')

    def test_one_id_for_click_and_approval_across_resume(self):
        a = self.start()
        click = dict(type='call', task=1, id=11, tool='click', args={'element': 42})
        approve = dict(type='approve', task=1, id=12, text='승인?', preview='첫 내용')
        a.enqueue(click)
        a.enqueue(click.copy())
        a.enqueue(dict(approve, id=11))
        self.assertEqual(a.jobs.qsize(), 1)
        self.drain()
        a.enqueue(approve)
        a.enqueue(dict(approve, preview='바뀐 내용'))
        a.enqueue(dict(click, id=12))
        self.assertEqual(a.jobs.qsize(), 1)
        self.drain()
        self.assertEqual(a.preview, '첫 내용')
        a.reply(1, 12, True)
        a.pause(1)
        a.resume(1)
        self.drain()
        a.receive(dict(type='call', task=1, id=13, tool='look'))
        self.drain()
        for message in (click, approve, dict(click, id=12), dict(approve, id=11)):
            a.receive(message)
        self.drain()
        self.assertIsNone(a.approval)
        self.assertEqual(self.types().count('reply'), 1)
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list].count('click'), 1)
        a.stop(1)
        self.start()
        a.receive(dict(approve, task=a.task))
        self.assertEqual(a.approval, 12)

    def test_stale_worker_results_drop_all_payloads(self):
        self.a.focus_only.get.return_value = False
        a = self.start()
        a.hands.run.return_value = dict(ok=True, text='secret', screen='secret', image='pixels', draftToken='proof',
                                        targetPath='private', info={'app': 'private'})
        for number, tool in enumerate(('look', 'screenshot', 'type_text', 'describe'), 1):
            a.receive(dict(type='call', task=1, id=number, tool=tool))
            self.work.pop(0)()
            a.safety.intervened()
            self.drain()
            self.assertEqual(self.messages[-1], dict(type='result', task=1, id=number, ok=False))

    def test_stale_after_tk_before_protocol_delivery(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.drain()
        delayed = []
        a.post = lambda m, **kw: delayed.append(lambda: self.deliver(m, **kw))
        a.receive(dict(type='call', task=1, id=1, tool='look'))
        self.drain()
        self.assertTrue(a.awaiting_look)
        a.safety.intervened()
        delayed.pop()()
        self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False))
        self.assertTrue(a.awaiting_look)

    def test_look_received_before_resume_delivery_does_not_count(self):
        a = self.start()
        a.pause(1)
        delayed = []
        a.post = lambda m, **kw: delayed.append(lambda: self.deliver(m, **kw))
        a.resume(1)
        self.drain()
        self.assertTrue(a.resume_pending)
        a.enqueue(dict(type='call', task=1, id=1, tool='look'))
        delayed.pop(0)()
        self.drain()
        delayed.pop(0)()
        self.assertTrue(a.awaiting_look)
        self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False))
        self.assertEqual(a.hands.run.call_count, 2)  # initial and local validation only

    def test_initial_capture_expiring_in_protocol_queue_is_not_shared(self):
        a = self.a
        delayed = []
        a.post = lambda m, **kw: delayed.append(lambda: self.deliver(m, **kw))
        a.send('요청')
        self.drain()
        a.safety.intervened()
        delayed.pop(0)()
        self.drain()
        self.assertFalse(self.messages or a.busy)

    def test_failed_look_and_repeated_resume_never_enable_actions(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        a.resume(1)
        self.drain()
        self.assertTrue(a.awaiting_look and a.safety.needs_look)
        a.own = Mock()
        for number, result in enumerate(({'ok': False}, {'ok': True, 'screen': ''},
                                         dict(ok=True, screen='targetPath: Focus / Other\n내용', targetPath='Focus / Other')), 1):
            a.hands.run.return_value = result
            a.receive(dict(type='call', task=1, tool='look', id=number))
            self.drain()
            self.assertEqual(self.messages[-1], dict(type='result', task=1, id=number, ok=False))
            a.resume(1)
            self.assertTrue(a.awaiting_look)
        for i, tool in enumerate(('own', 'click', 'type_text', 'screenshot', 'look'), 10):
            a.receive(dict(type='call', task=1, id=i, tool=tool, args={'keep': True}))
        a.receive(dict(type='approve', task=1, id=15, text='이전 내용'))
        self.drain()
        self.assertIsNone(a.approval)
        self.assertTrue(self.messages[-1]['rejected'])
        self.assertEqual(self.types().count('resume'), 1)
        a.own.assert_not_called()
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list], ['look'] * 5)

    def test_changed_content_must_reach_agent_before_new_requests(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.drain()
        screen = 'targetPath: Focus / Group\n변경된 내용'
        a.hands.run.return_value = dict(ok=True, screen=screen, targetPath='Focus / Group', draftToken='old', image='old')
        a.receive(dict(type='call', task=1, id=1, tool='look'))
        self.work.pop(0)()
        # Even if Tk delivers the look first, requests received before it remain blocked.
        a.enqueue(dict(type='call', task=1, id=2, tool='click'))
        a.enqueue(dict(type='approve', task=1, id=3, text='지난 내용'))
        self.drain()
        self.assertEqual(self.messages[-3:], [dict(type='result', task=1, id=1, ok=True, screen=screen, targetPath='Focus / Group'),
                                              dict(type='result', task=1, id=2, ok=False),
                                              dict(type='reply', task=1, id=3, rejected=True)])
        self.assertFalse(a.awaiting_look)
        self.assertIsNone(a.approval)
        a.receive(dict(type='approve', task=1, id=4, text='새 내용'))
        self.assertEqual(a.approval, 4)

    def test_title_is_not_resume_identity(self):
        self.a.focus_only.get.return_value = False
        self.a.hands.run.return_value = dict(ok=True, screen='app: Chat\nwindow: A\nold')
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.drain()
        a.hands.run.return_value = dict(ok=True, screen='app: Chat\nwindow: B\nnew')
        a.receive(dict(type='call', task=1, id=1, tool='look'))
        self.drain()
        self.assertFalse(a.awaiting_look)
        self.assertEqual(self.messages[-1]['screen'], 'app: Chat\nwindow: B\nnew')
        self.assertEqual(a.hands.run.call_args.kwargs['resume_hwnd'], 12)

    def test_capture_initial_and_fresh_and_validation_ipc(self):
        a = self.a
        for focused in (True, False):
            with self.subTest(focused=focused):
                a.focus_only.get.return_value = focused
                screen = 'targetPath: Focus / Group\nhello' if focused else 'app: Chat\nwindow: A\nhello'
                capture = dict(id='test-capture', acquisitionComplete=False, cutReasons=['uiaVisitLimit'])

                def run(tool, args, task, **options):
                    if '_checkSnapshot' in args:
                        return {'ok': True}
                    a.safety.capture_id = capture['id']
                    return dict(ok=True, screen=screen, targetPath='Focus / Group' if focused else '', capture=capture)

                a.hands.run.side_effect = run
                self.start()
                task = a.task
                self.assertEqual(self.messages[-1]['capture'], capture)
                check = dict(type='call', task=task, tool='look', args={'_checkSnapshot': capture['id']})
                a.receive(dict(check, id=1))
                self.drain()
                self.assertEqual(self.messages[-1], dict(type='result', task=task, id=1, ok=True))
                a.receive(dict(check, id=2))
                self.work.pop(0)()
                a.safety.retire_capture()
                self.drain()
                self.assertEqual(self.messages[-1], dict(type='result', task=task, id=2, ok=False))
                a.pause(task)
                a.resume(task)
                self.drain()
                calls = a.hands.run.call_count
                a.receive(dict(check, id=3))
                self.drain()
                self.assertTrue(a.awaiting_look)
                self.assertEqual(a.hands.run.call_count, calls)
                self.assertEqual(self.messages[-1], dict(type='result', task=task, id=3, ok=False))
                a.receive(dict(type='call', task=task, id=4, tool='look'))
                self.drain()
                self.assertFalse(a.awaiting_look)
                self.assertEqual(self.messages[-1]['capture'], capture)
                a.finish()

    def test_snapshot_rechecks_after_tk_and_protocol_delays(self):
        a = self.start()
        expected = dict(type='result', task=1, id=1, ok=False)

        async def exercise(stage, change):
            scheduled, delivered, checked, threads = [], [], [], []
            a.protocol = asyncio.Lock()
            a.post = lambda m, **kw: scheduled.append((m, kw))
            a.request_ids.clear()
            a.safety.capture_id = 'capture-A'
            epoch = a.safety.receipt(1)
            W.user32.GetForegroundWindow.return_value = 12
            focus = 'A'

            def run(tool, args, task, **options):
                checked.append((W.user32.GetForegroundWindow(), focus))
                threads.append(threading.current_thread())
                self.assertEqual((tool, args, task, options),
                                 ('look', {'_checkSnapshot': 'capture-A'}, 1, {'expected_epoch': epoch}))
                return {'ok': True} if checked[-1] == (12, 'A') else {'ok': False, 'screen': 'NOT FOR EXPORT'}

            def move():
                nonlocal focus
                if change == 'window':
                    W.user32.GetForegroundWindow.return_value = 13
                elif change == 'focus':
                    focus = 'B'
                elif change == 'resume':
                    a.awaiting_look = a.safety.needs_look = True

            async def handle(outgoing):
                delivered.append(outgoing)

            a.hands.run.side_effect = run
            a.agent = NS(handle=handle)
            a.receive(dict(type='call', task=1, id=1, tool='look', args={'_checkSnapshot': 'capture-A'}))
            self.work.pop(0)()
            self.assertEqual(checked, [(12, 'A')])
            if stage == 'tk':
                move()
            self.drain()
            self.assertEqual(scheduled[0][0], expected)  # no cached success or payload crosses the Tk queue
            message, options = scheduled.pop(0)
            with ThreadPoolExecutor(1) as worker, patch.object(a.worker, 'submit', worker.submit):
                async with a.protocol:
                    reply = asyncio.create_task(a.deliver(message, options['epoch'], False, checked=options['checked']))
                    await asyncio.sleep(0)
                    self.assertFalse(delivered)
                    self.assertEqual(len(checked), 1)
                    if stage == 'protocol':
                        move()
                await reply
            self.assertEqual(a.safety.receipt(1), epoch)  # no physical input or epoch change
            self.assertEqual(delivered, [dict(expected, ok=change == 'none')])
            self.assertEqual(len(checked), 1 if change == 'resume' else 2)
            if change == 'resume':
                self.assertTrue(a.awaiting_look and a.safety.needs_look)
            else:
                self.assertIsNot(threads[-1], threading.current_thread())

        for stage, change in (('tk', 'window'), ('tk', 'focus'), ('protocol', 'window'),
                              ('protocol', 'focus'), ('protocol', 'none'), ('protocol', 'resume')):
            with self.subTest(stage=stage, change=change):
                asyncio.run(exercise(stage, change))

    def test_snapshot_ack_fails_closed_when_worker_unavailable(self):
        a = self.start()
        a.safety.capture_id = 'capture-A'
        epoch = a.safety.receipt(1)
        expected = dict(type='result', task=1, id=1, ok=False)
        future = Future()
        for submit in (Mock(side_effect=RuntimeError('worker gone')), Mock(return_value=future)):
            with patch.object(a.worker, 'submit', submit), patch.object(W, 'SNAPSHOT_ACK_TIMEOUT', 0):
                self.assertEqual(a.snapshot_ack(dict(expected, screen='stale'), epoch, 'capture-A'), expected)
        self.assertTrue(future.cancelled())

    def test_draft_and_composition_never_rewritten(self):
        a = self.start()
        a.entry.get.return_value = '  한글\n '
        a.on_edit()
        self.assertEqual(a.draft, '  한글\n ')
        self.assertIsNone(a.safety.receipt(1))
        a.on_return(NS(state=0))
        a.resume(1)
        a.entry.get.return_value = ''
        a.on_edit()
        a.check_ime.return_value = True
        a.resume(1)
        self.assertTrue(a.paused)
        for method in ('delete', 'insert', 'tag_remove', 'mark_set', 'see', 'yview', 'focus_force'):
            getattr(a.entry, method).assert_not_called()
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_hook_exclusions_and_external_guard(self):
        a = self.start()
        key = NS(extra=H.MARK, vk=65)
        a.watcher.key_down(key)
        key.extra = 0
        a.has_front.return_value = True
        physical = a.safety.physical_typing = Mock(wraps=a.safety.physical_typing)
        a.watcher.key_down(key)
        physical.assert_not_called()
        self.assertFalse(a.safety.allows(1))
        a.has_front.return_value = False
        a.watcher.key_down(key)
        physical.assert_called_once_with(1, 65)
        self.assertFalse(a.safety.allows(1))
        self.drain()
        a.typed_at = 0
        a.hands.external_draft.return_value = True
        a.resume(1)
        self.drain()
        self.assertTrue(a.paused)
        a.hands.external_draft.return_value = False
        a.resume(1)
        a.watcher.key_down(key)
        self.drain()
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_changed_target_or_failed_refresh_stays_paused(self):
        a = self.start()
        a.pause(1)
        W.user32.GetForegroundWindow.return_value = 42
        a.resume(1)
        self.drain()
        self.assertTrue(a.paused)
        W.user32.GetForegroundWindow.return_value = 12
        a.hands.run.return_value = {'ok': False}
        a.resume(1)
        self.drain()
        self.assertFalse(a.safety.allows(1))
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_reused_window_handle_does_not_resume(self):
        a = self.start()
        a.pause(1)
        H.pid_of.return_value = 43
        a.resume(1)
        self.drain()
        self.assertFalse(a.safety.allows(1))
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_queued_approval_cannot_cross_pause(self):
        a = self.start()
        a.enqueue(dict(type='approve', task=1, id=7, text='보낼까?'))
        a.pause(1)
        self.drain()
        self.assertIsNone(a.approval)
        self.assertTrue(self.messages[-1]['rejected'])

    def test_stop_while_refreshing(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.work.pop(0)()
        a.stop(1)
        self.drain()
        self.assertEqual(self.types(), ['ask', 'pause', 'stop'])

    def test_attempt_is_not_confirmation(self):
        a = self.start()
        a.receive(self.submit_message())
        self.drain()
        a.receive(dict(type='progress', task=1, text='전송 시도'))
        a.stop(1)
        a.receive(dict(type='progress', task=1, text='답변 확인'))
        self.assertIn('미확인', a.answer)
        self.assertIn('멈췄어', a.answer)

    def test_verified_outcome(self):
        a = self.start()
        a.receive(self.submit_message())
        self.drain()
        for stage in ('전송 시도', '메시지 표시 확인', '답변 확인'):
            a.receive(dict(type='progress', task=1, text=stage))
        a.receive(dict(type='done', task=1))
        self.assertIn('답변 확인', a.answer)
        self.assertNotIn('미확인', a.answer)

    def test_stop_before_send_worker_dispatch(self):
        a = self.start()
        a.receive(dict(type='progress', task=1, text='전송 시도'))
        a.receive(self.submit_message())
        a.stop(1)
        self.drain()
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list], ['look'])
        self.assertEqual(a.answer, '전송하지 않았어\n멈췄어.')

    def test_stop_after_send_worker_dispatch_before_ack(self):
        a = self.start()
        a.receive(self.submit_message())
        self.work.pop(0)()
        a.stop(1)
        self.drain()
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list], ['look', 'press_key'])
        self.assertIn('미확인', a.answer)
        self.assertEqual(self.types(), ['ask', 'stop'])

    def test_focus_changed_before_resume_and_missing_identity(self):
        for change in ('focus', 'missing'):
            with self.subTest(change=change):
                self.setUp()
                if change == 'missing':
                    self.a.hands._snapshot = None
                a = self.start()
                a.pause(1)
                if change == 'focus':
                    a.hands.auto.GetFocusedElement.return_value = 'focus-B'
                a.resume(1)
                self.drain()
                self.assertTrue(a.paused)
                self.assertNotIn('resume', self.types())
                self.assertEqual(a.hands.run.call_count, 1)

    def test_same_window_focus_change_after_local_validation(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.drain()
        a.hands.auto.GetFocusedElement.return_value = 'focus-B'
        a.receive(dict(type='call', task=1, id=1, tool='look'))
        self.drain()
        self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False))
        self.assertEqual(a.hands.run.call_count, 2)
        self.assertTrue(a.awaiting_look)

    def test_pending_resume_denied_after_local_validation_before_agent(self):
        a = self.start()
        a.pause(1)
        queue = []
        a.post = lambda message, **kwargs: queue.append((message, kwargs))
        a.resume(1)
        self.drain()
        self.assertTrue(a.resume_pending)
        a.resume(1)
        self.assertEqual(len(queue), 1)
        a.hands.auto.GetFocusedElement.return_value = 'focus-B'
        message, kwargs = queue.pop()
        self.deliver(message, **kwargs)
        self.drain()
        self.assertTrue(a.paused and a.safety.paused)
        self.assertEqual(self.types(), ['ask', 'pause'])

    def test_changed_identity_at_fresh_look_delivery(self):
        for change in ('focus', 'hwnd', 'root'):
            with self.subTest(change=change):
                self.setUp()
                a = self.start()
                a.pause(1)
                a.resume(1)
                self.drain()
                a.receive(dict(type='call', task=1, id=1, tool='look'))
                self.work.pop(0)()
                if change == 'focus':
                    a.hands.auto.GetFocusedElement.return_value = 'focus-B'
                elif change == 'hwnd':
                    W.user32.GetForegroundWindow.return_value = 13
                else:
                    a.hands.auto.ElementFromHandle.return_value = 'root-B'
                self.drain()
                self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False))
                self.assertTrue(a.awaiting_look)

    def test_captured_focus_cannot_differ_even_if_live_focus_returns(self):
        a = self.start()
        a.pause(1)
        a.resume(1)
        self.drain()
        a.hands._snapshot.focus = ('focus-B', (3,))
        a.receive(dict(type='call', task=1, id=1, tool='look'))
        self.drain()
        self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False))
        self.assertTrue(a.awaiting_look)

    def test_late_ack_does_not_replay_on_repeated_resume_or_new_task(self):
        a = self.start()
        send = self.submit_message()
        a.receive(send)
        self.work.pop(0)()
        a.pause(1)
        a.resume(1)
        a.resume(1)
        self.drain()
        a.receive(dict(type='call', task=1, id=2, tool='look'))
        self.drain()
        a.receive(send)
        a.receive(dict(send, id=3))
        self.drain()
        self.assertEqual(self.types().count('resume'), 1)
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list].count('press_key'), 1)
        self.assertIn('미확인', a.outcome(''))
        a.stop(1)
        self.start()
        a.enqueue(dict(type='progress', task=1, text='답변 확인'))
        a.enqueue(dict(type='done', task=1))
        a.enqueue(dict(send, id=4))
        self.drain()
        self.assertTrue(a.busy)
        self.assertFalse(a.submission_claimed or a.submission_checkpoint)
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list].count('press_key'), 1)

    def test_send_ack_delayed_past_stop_and_next_task(self):
        a = self.start()
        pending = []
        a.post = lambda message, **kwargs: pending.append((message, kwargs))
        a.receive(self.submit_message())
        self.drain()
        self.assertEqual(len(pending), 1)
        a.post = self.deliver
        a.stop(1)
        self.assertIn('미확인', a.answer)
        self.start()
        message, kwargs = pending.pop()
        self.deliver(message, **kwargs)
        self.assertEqual(self.types(), ['ask', 'stop', 'ask'])

    def test_queued_submission_expires_without_claim_or_retry(self):
        a = self.start()
        now = 1_800_000_000_000
        with patch.object(H.time, 'time_ns', return_value=now * 1_000_000) as clock:
            call = self.submit_message(_submitBeforeMs=now + 50)
            a.receive(call)
            self.assertEqual(len(self.work), 1)
            clock.return_value = (now + 50) * 1_000_000
            self.drain()
            self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False,
                                                    submissionDispatch='not_dispatched'))
            a.receive(call)
            a.receive(self.submit_message(2))  # even a new ID/deadline cannot authorize a retry
            self.drain()
            self.assertEqual(self.messages[-1], dict(type='result', task=1, id=2, ok=False,
                                                    submissionDispatch='not_dispatched'))
        self.assertFalse(a.submission_claimed)
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list], ['look'])

    def test_missing_and_invalid_submission_deadline_never_queue(self):
        for invalid in (None, True, '1800000000050', 1.8e12):
            with self.subTest(deadline=invalid):
                self.setUp()
                a = self.start()
                call = self.submit_message(_submitBeforeMs=invalid)
                if invalid is None:
                    del call['args']['_submitBeforeMs']
                a.receive(call)
                self.assertFalse(self.work)
                self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False,
                                                        submissionDispatch='not_dispatched'))

    def test_preclaim_progress_and_delayed_stop_checkpoint(self):
        a = self.start()
        a.stage.reset_mock()
        a.receive(dict(type='progress', task=1, text='전송 시도'))
        a.stage.configure.assert_not_called()
        call = self.submit_message()
        a.enqueue(call)
        a.stop(1)  # even the Tk dispatch callback is still queued
        self.drain()
        a.receive(dict(type='done', task=1, submission='dispatch_unknown', submission_task=1))
        self.assertEqual(a.answer, '전송하지 않았어\n멈췄어.')
        self.assertEqual(self.types(), ['ask', 'stop'])

    def test_done_checkpoints_and_local_evidence(self):
        cases = [
            ('dispatch_unknown', False, '전송 시작 여부 미확인'),
            ('not_dispatched', False, '전송하지 않았어'),
            ('not_dispatched', True, '전송 시도 · 결과 미확인'),
            ('dispatch_unknown', True, '전송 시도 · 결과 미확인'),
            ('attempted_unconfirmed', True, '전송 시도 · 결과 미확인'),
            ('message_observed', True, '메시지 표시 확인'),
            ('reply_observed', True, '답변 확인'),
        ]
        for state, claimed, label in cases:
            with self.subTest(state=state, claimed=claimed):
                self.setUp()
                a = self.start()
                if claimed:
                    a.receive(self.submit_message())
                    self.work.pop(0)()  # claim happened; acknowledgment is still queued
                a.stop(1)
                a.receive(dict(type='done', task=1, submission=state, submission_task=0))
                if claimed:
                    self.assertIn('결과 미확인', a.answer)
                else:
                    self.assertEqual(a.answer, '멈췄어.')
                a.receive(dict(type='done', task=1, submission=state, submission_task=1))
                self.assertEqual(a.answer, f'{label}\n멈췄어.')
                self.drain()
                self.assertEqual(self.types(), ['ask', 'stop'])
                self.start()
                a.receive(dict(type='done', task=a.task, submission='reply_observed', submission_task=1))
                self.assertNotIn('답변 확인', a.answer)

    def test_stale_claim_ack_carries_only_dispatch_metadata(self):
        a = self.start()
        a.receive(self.submit_message())
        self.work.pop(0)()
        a.pause(1)
        self.drain()
        self.assertEqual(self.messages[-1], dict(type='result', task=1, id=1, ok=False, submissionDispatch='claimed'))
        a.resume(1)
        self.drain()
        a.receive(dict(type='call', task=1, id=2, tool='look'))
        self.drain()
        a.receive(self.submit_message(3))
        self.drain()
        self.assertEqual(self.messages[-1]['submissionDispatch'], 'not_dispatched')
        self.assertEqual([c.args[0] for c in a.hands.run.call_args_list].count('press_key'), 1)

    def test_expired_send_never_renders_model_success_even_before_claim(self):
        a = self.a
        a.send('Send this message to Mina.')
        self.drain()
        a.write.reset_mock()
        for chunk in ('Sent suc', 'cessfully!', '\n민아에게 전달을 완료했어요.'):
            a.receive(dict(type='delta', task=1, text=chunk))
        a.write.assert_not_called()
        now = 1_800_000_000_000
        with patch.object(H.time, 'time_ns', return_value=now * 1_000_000) as clock:
            a.receive(self.submit_message(_submitBeforeMs=now + 50))
            clock.return_value = (now + 50) * 1_000_000
            self.drain()
        self.assertEqual(self.messages[-1]['submissionDispatch'], 'not_dispatched')
        a.receive(dict(type='delta', task=1, text='It reached the recipient.'))
        a.receive(dict(type='done', task=1, text='Sent successfully', submission='not_dispatched', submission_task=1))
        self.assertIn('전송하지 않았어', a.answer)
        self.assertNotIn('success', str(a.write.call_args_list))
        self.assertNotIn('recipient', str(a.write.call_args_list))

    def test_bound_call_suppresses_queued_and_post_claim_prose_with_lost_ack(self):
        a = self.start()
        a.write.reset_mock()
        a.enqueue(dict(type='delta', task=1, text='It is in their inbox.'))
        a.enqueue(self.submit_message())
        a.post = lambda *_args, **_kwargs: None  # ACK is lost
        self.drain()
        self.assertTrue(a.submission_claimed)
        a.enqueue(dict(type='delta', task=1, text='Sent successfully.'))
        a.enqueue(dict(type='status', task=1, text='전송 완료!'))
        a.enqueue(dict(type='done', task=1, submission='dispatch_unknown', submission_task=1))
        self.drain()
        self.assertIn('전송 시도 · 결과 미확인', a.answer)
        for prose in ('inbox', 'Sent successfully', '전송 완료!'):
            self.assertNotIn(prose, str(a.write.call_args_list))

    def test_bound_submission_replaces_existing_model_text_and_status(self):
        a = self.start()
        a.receive(dict(type='delta', task=1, text='Opening the composer.'))
        a.receive(dict(type='status', task=1, text='Finishing up.'))
        a.receive(self.submit_message(_submitBeforeMs=0))
        a.write.assert_called_with('', '전송 결과 확인 중')
        self.assertEqual(a.answer, '')
        a.receive(dict(type='error', task=1, message='Sent successfully, but the receipt is missing.'))
        self.assertEqual(a.answer, '전송하지 않았어\n오류로 멈췄어.')

    def test_structured_observation_and_ordinary_stream_after_stop(self):
        a = self.a
        a.send('민아에게 보내 줘')
        self.drain()
        a.receive(dict(type='delta', task=1, text='Sent successfully.'))
        a.stop(1)
        a.receive(dict(type='done', task=1, submission_task=1, submission='message_observed', text='Sent successfully.'))
        self.assertEqual(a.answer, '메시지 표시 확인\n멈췄어.')
        a.send('확인해 줘')
        self.drain()
        a.receive(dict(type='delta', task=a.task, text='Definitely delivered.'))
        a.receive(dict(type='done', task=a.task, submission_task=a.task, submission='dispatch_unknown'))
        self.assertEqual(a.answer, '전송 시작 여부 미확인\n작업 종료')
        a.send('Summarize this window.')
        self.drain()
        a.enqueue(dict(type='progress', task=1, text='답변 확인'))
        a.enqueue(dict(type='done', task=1, submission_task=1, submission='reply_observed'))
        a.enqueue(dict(type='delta', task=a.task, text='Ordinary '))
        a.enqueue(dict(type='delta', task=a.task, text='answer.'))
        self.drain()
        self.assertEqual(a.answer, 'Ordinary answer.')
        a.receive(dict(type='done', task=a.task))
        self.assertEqual(a.answer, 'Ordinary answer.')

    def test_done_checkpoint_fences_earlier_unrendered_delta(self):
        a = self.start()
        a.write.reset_mock()
        a.enqueue(dict(type='delta', task=1, text='Sent successfully!'))
        a.enqueue(dict(type='done', task=1, submission_task=1, submission='dispatch_unknown'))
        self.drain()
        self.assertEqual(a.answer, '전송 시작 여부 미확인\n작업 종료')
        self.assertNotIn('Sent successfully', str(a.write.call_args_list))

    def test_verified_reply_does_not_release_model_prose(self):
        a = self.start()
        a.receive(self.submit_message())
        self.drain()
        a.receive(dict(type='progress', task=1, text='답변 확인'))
        a.receive(dict(type='progress', task=1, text='전송 시도'))
        a.stage.configure.assert_called_with(text='답변 확인')
        a.write.reset_mock()
        a.receive(dict(type='delta', task=1, text='Successfully delivered to every recipient.'))
        a.receive(dict(type='done', task=1, submission_task=1, submission='reply_observed'))
        a.write.assert_called_once_with('답변 확인\n작업 종료')


if __name__ == '__main__':
    unittest.main()
