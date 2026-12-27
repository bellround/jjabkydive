import asyncio
import json
import unittest
from unittest.mock import patch

import httpx
from claude_agent_sdk.types import StreamEvent

from agent import SYSTEM_PROMPT, watched, with_circle
import mathbong


def chunk(delta, finish=None):
    choice = {"delta": delta, "finish_reason": finish}
    return "data: " + json.dumps({"choices": [choice]}, ensure_ascii=False) + "\r\n\r\n"


def call(index, name, arguments):
    return {"index": index, "id": f"id{index}", "type": "function",
            "function": {"name": name, "arguments": arguments}}


def stream(*chunks):
    async def fragments():
        data = (": ping\r\n\r\n" + "".join(chunks) + "data: [DONE]\r\n\r\n").encode()
        for i in range(0, len(data), 7):
            yield data[i:i + 7]
    return httpx.Response(200, content=fragments())


class MathbongTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.requests, self.responses, self.calls = [], [], []

        async def send(request):
            self.requests.append(request)
            return self.responses.pop(0)

        real_client = httpx.AsyncClient
        self.enterContext(patch.object(mathbong, "settings", return_value=("secret", "test-model")))
        self.enterContext(patch.object(httpx, "AsyncClient", side_effect=lambda **kw: real_client(
            transport=httpx.MockTransport(send), **kw)))

        async def handler(args):
            self.calls.append(args)
            await asyncio.sleep(0)
            if args.get("deny"):
                return {"is_error": True, "content": [{"type": "text", "text": "Denied"}]}
            return {"content": [{"type": "text", "text": "Screen"},
                                {"type": "image", "mimeType": "image/jpeg", "data": "YWJj"}]}

        tools = {"look": ("Read", {"type": "object"}, handler)}
        self.client = mathbong.MathbongClient(SYSTEM_PROMPT, tools)
        self.addAsyncCleanup(self.client.disconnect)

    async def ask(self, prompt: object = "hello"):
        await self.client.query(prompt)
        return [m async for m in watched(self.client.receive_response(), lambda: False)]

    async def test_roundtrip(self):
        self.responses.extend([
            stream(chunk({"content": "확인"}),
                   chunk({"tool_calls": [call(0, "lo", '{"x":'), call(1, "look", '{"deny":true}')]}),
                   chunk({"tool_calls": [{"index": 0, "function": {"name": "ok", "arguments": "1}"}}]}),
                   chunk({}, "tool_calls")),
            stream(chunk({"content": "완"}), chunk({"content": "료"}, "stop")),
            stream(chunk({"content": "yes"}, "stop")),
        ])
        events = await self.ask(with_circle({"image": "ZGVm", "text": "here"}, "hello"))
        self.assertTrue(all(isinstance(m, StreamEvent) for m in events))
        blocks = [m.event for m in events if m.event["type"] != "ping"]
        self.assertEqual([b.get("delta", {}).get("text") for b in blocks], [None, "확인", None, "완", "료"])
        self.assertEqual(self.calls, [{"x": 1}, {"deny": True}])
        first, second = self.requests
        self.assertEqual(str(first.url), "https://llm.mathbong.com/v1/chat/completions")
        self.assertEqual(first.method, "POST")
        self.assertEqual(first.headers["authorization"], "Bearer secret")
        body = json.loads(second.content)
        self.assertTrue(body["stream"])
        self.assertEqual(body["model"], "test-model")
        self.assertEqual(body["tools"][0]["function"]["name"], "look")
        system, prompt, assistant, tool, denied, picture = body["messages"]
        self.assertNotIn("start with WebSearch", system["content"])
        self.assertIn("data:image/jpeg;base64,ZGVm", str(prompt))
        self.assertEqual(assistant["tool_calls"][0]["function"], {"name": "look", "arguments": '{"x":1}'})
        self.assertEqual(tool, {"role": "tool", "tool_call_id": "id0", "content": "Screen"})
        self.assertIn("Denied", denied["content"])
        self.assertIn("data:image/jpeg;base64,YWJj", str(picture))
        await self.ask("again")
        history = json.loads(self.requests[-1].content)["messages"]
        self.assertEqual(history[-2]["content"], "완료")
        self.assertNotIn("base64,", str(history))

    async def test_bad_calls_never_dispatch(self):
        calls = [call(0, "WebSearch", "{}"), call(1, "look", "[]"), call(2, "look", "{"),
                 call(3, "look", '{"x":NaN}'), call(4, "look", '{"x":1,"x":2}')]
        self.responses.extend([stream(chunk({"tool_calls": calls}, "tool_calls")), stream(chunk({"content": "ok"}, "stop"))])
        await self.ask()
        self.assertFalse(self.calls)
        replies = json.loads(self.requests[-1].content)["messages"][-len(calls):]
        self.assertTrue(all("error" in m["content"] for m in replies))

    async def test_errors_are_sanitized_and_no_redirect_or_partial_execution(self):
        incomplete = chunk({"tool_calls": [call(0, "look", "{}")]}, "tool_calls")
        for response in (httpx.Response(307, headers={"location": "https://example.invalid/secret"}),
                         httpx.Response(401, text="secret"), stream('data: {"error":"secret"}\n\n'),
                         stream("data: secret\n\n"), httpx.Response(200, text=incomplete)):
            self.responses.append(response)
            before = len(self.requests)
            with self.assertRaises(RuntimeError) as error:
                await self.ask()
            self.assertNotIn("secret", str(error.exception))
            self.assertEqual(len(self.requests), before + 1)
            self.assertFalse(self.calls)

    async def test_interrupt_pending_read(self):
        started = asyncio.Event()

        async def blocked():
            started.set()
            await asyncio.Event().wait()
            yield b""

        self.responses.append(httpx.Response(200, content=blocked()))
        task = asyncio.create_task(self.ask())
        await asyncio.wait_for(started.wait(), 2)
        await self.client.interrupt()
        self.assertEqual(await asyncio.wait_for(task, 2), [])
        self.assertFalse(self.calls)
