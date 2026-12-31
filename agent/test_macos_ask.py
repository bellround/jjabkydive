"""Offline JSONL admission fixtures. No child process, account, files or provider."""

import asyncio
import json
import unittest

from agent import Agent, MacOSAskAdapter


def frame(kind, request_id='request-a', task=7, **fields):
    return {'type': kind, 'version': 1, 'requestId': request_id, 'task': task, **fields}


def prepare(request_id='request-a', task=7):
    return frame('ask_prepare', request_id, task)


def payload(request_id='request-a', task=7, text='fixture'):
    return frame('ask_payload', request_id, task, ask={'type': 'ask', 'task': task, 'text': text, 'approval': 'once'})


class AdapterTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events, self.effects = [], []
        self.reader = asyncio.StreamReader()
        self.teardown = asyncio.Event()
        self.agent = Agent(self.emit)
        self.agent.halt = self.halt
        self.agent.answer = self.answer
        self.agent.disconnect = self.disconnect
        configure = self.agent.configure

        def record_configure(msg):
            self.effects.append(('configure', msg['task']))
            configure(msg)

        self.agent.configure = record_configure
        self.adapter = MacOSAskAdapter(self.agent)
        self.reading = asyncio.create_task(self.adapter.read(self.reader))

    async def asyncTearDown(self):
        self.teardown.set()
        self.reader.feed_eof()
        await asyncio.wait_for(self.reading, 2)

    def emit(self, event):
        self.events.append(event)

    async def halt(self):
        self.effects.append(('halt', self.agent.task))
        self.agent.stopped = True
        await self.teardown.wait()

    async def disconnect(self):
        self.effects.append(('disconnect', self.agent.task))

    async def answer(self, msg):
        task = msg['task']
        self.effects.extend([('history', task), ('provider', task)])
        self.emit({'type': 'delta', 'task': task, 'text': 'fake callback'})

    def send(self, msg, *, newline=True):
        self.reader.feed_data(json.dumps(msg).encode() + (b'\n' if newline else b''))

    async def until(self, condition):
        async with asyncio.timeout(1):
            while not condition():
                await asyncio.sleep(0)

    async def barrier(self):
        nonce = 'barrier'
        self.send({'type': 'timing_hello', 'nonce': nonce, 'handshakeVersion': 1})
        await self.until(lambda: any(e['type'] == 'timing_hello_ack' for e in self.events))
        self.events[:] = [e for e in self.events if e['type'] != 'timing_hello_ack']
        self.agent.timing_hello_nonce = None

    def no_admission(self):
        self.assertFalse([e for e in self.effects if e[0] in ('configure', 'history', 'provider')], self.effects)
        self.assertFalse([e for e in self.events if e['type'] == 'ask_accepted'], self.events)

    async def ready(self):
        self.send(prepare())
        self.teardown.set()
        await self.until(lambda: bool(self.events))
        self.assertEqual(self.events, [frame('ask_ready')])

    async def test_abort_while_teardown_is_suspended(self):
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        self.send(frame('ask_abort'))
        await self.barrier()  # the reader answers while teardown is still blocked
        self.assertIsNone(self.adapter.stage)
        self.teardown.set()
        await self.until(lambda: not self.adapter.jobs)
        self.send(prepare())  # exact replay stays revoked
        self.send(frame('ask_commit'))
        await self.barrier()
        self.no_admission()
        self.assertEqual(self.events, [])

    async def test_stop_while_teardown_is_suspended(self):
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        self.send({'type': 'stop', 'task': 7})
        self.send(prepare('replacement', 7))
        self.send(frame('ask_commit', 'replacement', 7))
        await self.barrier()
        self.assertIsNone(self.adapter.stage)
        self.teardown.set()
        await self.until(lambda: not self.adapter.jobs)
        self.no_admission()
        self.assertEqual(self.events, [])

    async def test_eof_revokes_ready_and_discards_parseable_commit_fragment(self):
        await self.ready()
        self.send(frame('ask_commit'), newline=False)
        self.reader.feed_eof()
        await asyncio.wait_for(self.reading, 2)
        self.assertIsNone(self.adapter.stage)
        self.assertEqual(self.events, [frame('ask_ready')])
        self.no_admission()

    async def test_eof_during_teardown_does_not_emit_late_ready(self):
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        self.reader.feed_eof()
        await self.until(lambda: self.adapter.stage is None)
        self.teardown.set()
        await asyncio.wait_for(self.reading, 2)
        self.assertEqual(self.events, [])
        self.no_admission()

    async def test_timeout_revokes_pending_teardown_and_ready_stage(self):
        self.adapter.timeout = 0.03
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        await self.until(lambda: self.adapter.stage is None)
        self.teardown.set()
        await self.until(lambda: not self.adapter.jobs)
        self.assertEqual(self.events, [])
        self.send(prepare('later', 8))
        await self.until(lambda: bool(self.events))
        self.assertEqual(self.events, [frame('ask_ready', 'later', 8)])
        await self.until(lambda: self.adapter.stage is None)
        self.send(frame('ask_commit', 'later', 8))
        await self.barrier()
        self.no_admission()

    async def test_malformed_frames_wrong_keys_and_early_commit_are_rejected(self):
        for bad in ({**prepare(), 'version': True}, {**prepare(), 'version': 2},
                    prepare('', 7), prepare('a' * 129, 7), prepare('한' * 43, 7),
                    prepare('request-a', 0), {**prepare(), 'task': True},
                    {**prepare(), 'ask': payload()['ask']},
                    {**prepare(), 'extra': True}):
            self.send(bad)
        await self.barrier()
        self.assertEqual(self.effects, [])
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        self.send(payload())  # before ready cannot be staged
        self.send(frame('ask_commit'))
        await self.barrier()
        self.no_admission()
        self.teardown.set()
        await self.until(lambda: bool(self.events))
        for bad in (frame('ask_commit', 'wrong'), frame('ask_commit', task=8),
                    {**frame('ask_commit'), 'version': 2}, frame('ask_abort', 'wrong'),
                    frame('ask_abort', task=8), {**frame('ask_abort'), 'version': 2}):
            self.send(bad)
        self.send(payload()['ask'])  # a versioned peer cannot bypass commit
        self.send({'type': 'stop', 'task': 100})  # unrelated stop does not revoke staging
        await self.barrier()
        self.assertEqual(self.events, [frame('ask_ready')])
        self.assertEqual(self.effects, [('halt', 0)])
        stage = self.adapter.stage
        assert stage is not None
        self.assertTrue(stage.ready)
        self.assertIsNone(stage.ask)

    async def test_teardown_failure_cannot_authorize_commit(self):
        original = self.agent.halt

        async def fail():
            self.effects.append(('halt failed', 0))
            self.agent.halt = original
            raise RuntimeError('fake teardown error')

        self.agent.halt = fail
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt failed', 0)])
        self.send(frame('ask_commit'))
        await self.barrier()
        self.assertIsNone(self.adapter.stage)
        self.assertEqual(self.events, [])
        self.no_admission()

    async def test_replacement_serializes_teardown_and_invalidates_old_frames(self):
        self.send(prepare())
        await self.until(lambda: self.effects == [('halt', 0)])
        self.send(prepare('replacement', 8))
        self.send(prepare())  # stale task cannot replace the newer one
        self.send(frame('ask_abort'))
        self.send(frame('ask_commit'))
        await self.barrier()
        self.assertEqual(self.effects, [('halt', 0)])  # no overlapping teardowns
        self.teardown.set()
        await self.until(lambda: bool(self.events))
        self.assertEqual(self.events, [frame('ask_ready', 'replacement', 8)])
        self.send(payload('replacement', 8))
        self.send(frame('ask_commit', 'replacement', 8))
        await self.until(lambda: any(e['type'] == 'delta' for e in self.events))
        self.assertEqual(self.effects, [('halt', 0)] * 2 + [('configure', 8), ('history', 8), ('provider', 8)])

    async def test_commit_ack_precedes_callbacks_and_admits_only_once(self):
        self.agent.focus_only = True  # teardown includes disconnect, before ready
        await self.ready()
        self.assertEqual(self.effects, [('halt', 0), ('disconnect', 0)])
        self.send(prepare())  # duplicate prepare leaves the ready stage intact
        self.send(payload())
        self.send(payload(text='replacement must not win'))
        self.send(frame('ask_commit'))
        self.send(frame('ask_commit'))
        self.send(prepare('new-id', 7))  # same task cannot be admitted again
        self.send(frame('ask_commit', 'new-id', 7))
        self.send(frame('ask_abort'))  # abort cannot revoke committed work
        await self.until(lambda: any(e['type'] == 'delta' for e in self.events))
        self.assertEqual(self.events[:2], [frame('ask_ready'), frame('ask_accepted')])
        self.assertEqual([e['type'] for e in self.events], ['ask_ready', 'ask_accepted', 'delta'])
        self.assertEqual(self.effects, [('halt', 0), ('disconnect', 0), ('configure', 7), ('history', 7), ('provider', 7)])
        pending = self.agent.pending[5] = asyncio.get_running_loop().create_future()
        self.send({'type': 'result', 'id': 5, 'task': 7, 'ok': True})
        self.assertTrue((await asyncio.wait_for(pending, 1))['ok'])
        self.send({'type': 'stop', 'task': 7})
        await self.until(lambda: self.effects[-1] == ('halt', 7))
        self.assertTrue(self.agent.stopped)

    async def test_legacy_raw_ask_keeps_existing_callbacks(self):
        self.teardown.set()
        self.send(payload()['ask'])
        await self.until(lambda: bool(self.events))
        self.assertEqual(self.events, [{'type': 'delta', 'task': 7, 'text': 'fake callback'}])
        self.assertEqual(self.effects, [('halt', 0), ('configure', 7), ('history', 7), ('provider', 7)])

    async def test_payload_matching_validation_and_no_effects_until_commit(self):
        await self.ready()
        for bad in (payload('wrong'), payload(task=8),
                    {**payload(), 'version': 2}, {**payload(), 'extra': True},
                    {**payload(), 'ask': {'type': 'warm', 'task': 7, 'text': 'x'}},
                    {**payload(), 'ask': {'type': 'ask', 'task': 8, 'text': 'x'}},
                    {**payload(), 'ask': {'type': 'ask', 'task': 7, 'text': 1}}):
            self.send(bad)
        self.send(frame('ask_commit'))
        await self.barrier()
        self.assertIsNone(self.adapter.stage.ask)
        self.send(payload())
        await self.barrier()
        self.assertEqual(self.adapter.stage.ask['text'], 'fixture')
        self.no_admission()
        self.send(frame('ask_commit'))
        await self.until(lambda: any(e['type'] == 'delta' for e in self.events))
        self.assertEqual([e['type'] for e in self.events], ['ask_ready', 'ask_accepted', 'delta'])

    async def test_abort_after_payload_discards_it(self):
        await self.ready()
        self.send(payload())
        await self.barrier()
        stage = self.adapter.stage
        self.send(frame('ask_abort'))
        self.send(frame('ask_commit'))
        await self.barrier()
        self.assertIsNone(self.adapter.stage)
        self.assertIsNone(stage.ask)
        self.no_admission()

    async def test_eof_after_payload_and_partial_payload(self):
        await self.ready()
        self.send(payload())
        await self.barrier()
        stage = self.adapter.stage
        self.send(frame('ask_commit'), newline=False)
        self.reader.feed_eof()
        await asyncio.wait_for(self.reading, 2)
        self.assertIsNone(stage.ask)
        self.no_admission()

    async def test_eof_partial_payload_never_stages(self):
        await self.ready()
        stage = self.adapter.stage
        self.send(payload(), newline=False)
        self.reader.feed_eof()
        await asyncio.wait_for(self.reading, 2)
        self.assertIsNone(stage.ask)
        self.no_admission()

    async def test_stop_replacement_and_expiry_discard_payload(self):
        await self.ready()
        self.send(payload())
        await self.barrier()
        old = self.adapter.stage
        self.send(prepare('replacement', 8))
        await self.until(lambda: any(e == frame('ask_ready', 'replacement', 8) for e in self.events))
        self.assertIsNone(old.ask)
        self.send(payload('replacement', 8))
        await self.barrier()
        old = self.adapter.stage
        self.send({'type': 'stop', 'task': 8})
        await self.barrier()
        self.assertIsNone(old.ask)
        self.adapter.timeout = 0.03
        self.send(prepare('expiry', 9))
        await self.until(lambda: any(e == frame('ask_ready', 'expiry', 9) for e in self.events))
        self.send(payload('expiry', 9))
        await self.barrier()
        old = self.adapter.stage
        self.assertIsNotNone(old.ask)
        await self.until(lambda: self.adapter.stage is None)
        self.assertIsNone(old.ask)
        self.no_admission()
