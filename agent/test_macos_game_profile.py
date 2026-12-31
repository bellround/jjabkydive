import asyncio
import json
import unittest
from unittest.mock import AsyncMock, patch

import agent
import httpx
import mathbong
from test_mathbong import call, chunk, stream


class GameProfileTests(unittest.IsolatedAsyncioTestCase):
    async def test_mathbong_fake_provider_rejects_forged_calls(self):
        payloads = []
        def send(request):
            payloads.append(json.loads(request.content))
            if len(payloads) == 1:
                return stream(chunk({'tool_calls': [call(i, name, '{}') for i, name in
                    enumerate(('jjabkydive', 'add_events', 'own', 'events'))]}, 'tool_calls'))
            return stream(chunk({'content': 'ok'}, 'stop'))
        real = httpx.AsyncClient
        a = agent.Agent(lambda _: None)
        with patch.object(agent, 'WINDOWS', False), patch.object(agent, 'MATHBONG', True), \
             patch.object(mathbong, 'settings', return_value=('fake', 'fake')), \
             patch.object(httpx, 'AsyncClient', side_effect=lambda **kw: real(transport=httpx.MockTransport(send), **kw)):
            await a.handle({'type': 'ask', 'task': 1, 'text': 'play', 'model': 'game',
                            'platform': 'darwin', 'capabilities': ['macos_game_only']})
            await asyncio.wait_for(a.running, 5)
            await a.disconnect()
        names = {t['function']['name'] for t in payloads[0]['tools']}
        self.assertFalse({'jjabkydive', 'add_events', 'own', 'events'} & names)
        replies = [m for m in payloads[1]['messages'] if m['role'] == 'tool']
        self.assertEqual(len(replies), 4)
        self.assertTrue(all(m['content'].startswith('Tool error:') for m in replies))
        self.assertFalse(a.pending)

    async def test_profiles_and_forged_calls(self):
        a = agent.Agent(lambda _: self.fail('unexpected native effect'), stopped=False)
        a.own = AsyncMock(side_effect=AssertionError('own invoked'))
        a.add_events = AsyncMock(side_effect=AssertionError('calendar invoked'))
        base = {'text': 'play', 'model': 'game', 'platform': 'darwin'}
        with patch.object(agent, 'WINDOWS', False):
            a.configure(base)
            old = {t.name: t for t in a.screen_tools(claude=True)}
            self.assertTrue({'jjabkydive', 'add_events'} <= old.keys())
            a.configure({**base, 'capabilities': ['macos_game_only']})
            claude = {t.name for t in a.screen_tools(claude=True)}
            functions = a.mathbong_tools()
            self.assertEqual(claude, set(functions))
            self.assertFalse({'jjabkydive', 'add_events'} & claude)
            client = mathbong.MathbongClient('', functions)
            for name in ('jjabkydive', 'add_events', 'own', 'events'):
                result = await asyncio.wait_for(client._tool({'name': name, 'arguments': '{}'}), 1)
                self.assertTrue(result['is_error'])
            for name in ('jjabkydive', 'add_events'):
                result = await asyncio.wait_for(old[name].handler({}), 1)
                self.assertTrue(result['is_error'])
            a.configure({**base, 'model': 'sonnet', 'capabilities': ['macos_game_only']})
            self.assertEqual(set(old), {t.name for t in a.screen_tools(claude=True)})
        with patch.object(agent, 'WINDOWS', True):
            a.configure(base)
            windows = {t.name for t in a.screen_tools(claude=True)}
            a.configure({**base, 'capabilities': ['macos_game_only']})
            self.assertEqual(windows, {t.name for t in a.screen_tools(claude=True)})
        a.own.assert_not_awaited()
        a.add_events.assert_not_awaited()
