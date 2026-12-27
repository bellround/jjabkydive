import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

import httpx

import agent
import mathbong
from test_mathbong import chunk, stream


class MathbongAgentTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.payloads = []

        def send(request):
            self.payloads.append(json.loads(request.content))
            return stream(chunk({"content": "ok"}, "stop"))

        real_client = httpx.AsyncClient
        self.enterContext(patch.object(agent, "MATHBONG", True))
        self.enterContext(patch.object(mathbong, "settings", return_value=("fake", "configured")))
        self.enterContext(patch.object(httpx, "AsyncClient", side_effect=lambda **kw: real_client(
            transport=httpx.MockTransport(send), **kw)))
        self.events = []
        self.session = agent.Agent(self.events.append)
        self.addAsyncCleanup(self.session.disconnect)

    async def dispatch(self, **fields):
        msg = agent.parse(json.dumps(fields).encode())
        self.assertEqual(msg, fields)
        await self.session.handle(msg)
        if fields["type"] == "warm":
            await self.session.warming
        else:
            await self.session.running
        self.assertEqual([e for e in self.events if e["type"] == "error"], [])

    async def test_warm_and_switch_on_reused_session(self):
        await self.dispatch(type="warm", model="sonnet", mathbong_model="first-1.0")
        client = self.session.client
        self.assertEqual(client.model, "first-1.0")
        self.assertFalse(self.payloads)
        await self.dispatch(type="ask", task=1, text="hello", model="sonnet")
        await self.dispatch(type="ask", task=2, text="play", model="game", mathbong_model="second")
        self.assertIs(self.session.client, client)
        self.assertEqual([p["model"] for p in self.payloads], ["first-1.0", "second"])
        self.assertNotIn(agent.GAME_PROMPT, self.payloads[0]["messages"][-1]["content"])
        self.assertIn(agent.GAME_PROMPT, self.payloads[1]["messages"][-1]["content"])
        await self.dispatch(type="warm", model="game", mathbong_model="third")
        self.assertEqual(client.model, "third")

    async def test_cold_ask_overrides_config(self):
        await self.dispatch(type="ask", task=1, text="hello", mathbong_model="selected")
        self.assertEqual(self.payloads[0]["model"], "selected")


class WorkdirTests(unittest.TestCase):
    def test_marker_isolates_history(self):
        marker = Path(agent.__file__).with_name("mathbong.enabled")
        exists = Path.exists
        for enabled, folder in [(False, "jjabkydive"), (True, "jjabkydive-mathbong")]:
            with patch.object(Path, "exists", lambda path: enabled if path == marker else exists(path)):
                module = runpy.run_path(agent.__file__)
            self.assertEqual(module["WORKDIR"], Path.home() / "Library/Application Support" / folder)
