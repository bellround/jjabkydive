"""Offline tests for the macOS-private resume permit."""
import asyncio
import json
import unittest

import agent


class ResumeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = []
        self.a = agent.Agent(self.events.append, task=7, stopped=False)
        self.a.resume_target = ('App', 'Window')
        self.adapter = agent.MacOSAskAdapter(self.a)
        self.adapter.versioned = True

    async def pause(self):
        await self.a.handle({'type': 'pause', 'task': 7})

    async def resume(self, token='nonce', task=7):
        await self.adapter.resume({'type': 'resume', 'task': task, 'resume_id': token})

    async def call_event(self):
        for _ in range(20):
            await asyncio.sleep(0)
            calls = [e for e in self.events if e['type'] == 'call']
            if calls:
                return calls[-1]
        self.fail('no call emitted')

    async def reply(self, call):
        await self.a.handle({'type': 'result', 'task': 7, 'id': call['id'], 'ok': True,
                             'screen': 'app: App\nwindow: Window\n1 text "fresh"'})

    async def test_old_pending_call_and_provider_refresh(self):
        for claude in (True, False):
            with self.subTest(claude=claude):
                self.a.needs_look = False
                old = asyncio.create_task(self.a.read('look'))
                old_call = await self.call_event()
                self.assertNotIn('resume_id', old_call)
                await self.pause()
                await self.resume('nonce-' + str(claude))
                await self.reply(old_call)  # delayed old response cannot become a fresh observation
                with self.assertRaises(agent.Refused):
                    await old
                self.events.clear()
                handler = next(t.handler for t in self.a.screen_tools(claude=claude) if t.name == 'look')
                fresh = asyncio.create_task(handler({}))
                call = await self.call_event()
                self.assertEqual({k: v for k, v in call.items() if k != 'id'},
                                 {'type': 'call', 'task': 7, 'tool': 'look', 'args': {},
                                  'resume_id': 'nonce-' + str(claude)})
                await self.reply(call)
                result = await fresh
                self.assertNotIn('is_error', result)
                self.assertNotIn('nonce-', str(result))
                self.assertEqual(bool(result.get('end_batch')), not claude)
                self.assertFalse(self.a.needs_look)
                self.events.clear()

    async def test_invalid_duplicate_stale_and_cancellation(self):
        await self.pause()
        for msg in ({'type': 'resume', 'task': 8, 'resume_id': 'x'},
                    {'type': 'resume', 'task': True, 'resume_id': 'x'},
                    {'type': 'resume', 'task': 7, 'resume_id': ''},
                    {'type': 'resume', 'task': 7, 'resume_id': 'x', 'extra': 1}):
            await self.adapter.resume(msg)
            self.assertIsNotNone(self.a.paused)
        await self.resume()
        await self.resume('duplicate')
        self.assertEqual(self.a.macos_resume[2], 'nonce')
        await self.pause()
        self.assertIsNone(self.a.macos_resume)
        await self.resume('nonce')
        self.assertIsNotNone(self.a.paused)
        await self.resume('new')
        job = asyncio.create_task(self.a.read('look'))
        call = await self.call_event()
        self.assertEqual(call['resume_id'], 'new')
        job.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await job
        self.assertIsNone(self.a.macos_resume)
        await self.a.handle({'type': 'stop', 'task': 7})
        await self.resume('late')
        self.assertIsNone(self.a.macos_resume)

    async def test_legacy_resume_has_no_private_tag(self):
        await self.pause()
        await self.a.handle({'type': 'resume', 'task': 7})
        job = asyncio.create_task(self.a.read('look'))
        call = await self.call_event()
        self.assertNotIn('resume_id', call)
        await self.reply(call)
        await job

    async def test_versioned_reader_and_replacement(self):
        await self.pause()
        reader = asyncio.StreamReader()
        reader.feed_data((json.dumps({'type': 'resume', 'task': 7, 'resume_id': 'wire'}) + '\n').encode())
        loop = asyncio.create_task(self.adapter.read(reader))
        for _ in range(20):
            await asyncio.sleep(0)
            if self.a.paused is None:
                break
        self.assertEqual(self.a.macos_resume, (7, self.a.epoch, 'wire'))
        # Replacement tears down the old epoch before admitting another task.
        await self.a.halt()
        self.a.configure({'text': 'new'})
        self.assertIsNone(self.a.macos_resume)
        reader.feed_eof()
        await loop


if __name__ == '__main__':
    unittest.main()
