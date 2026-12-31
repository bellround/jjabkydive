"""Private pipe peer for ResumeWireRegression; never starts agent.main()."""
import asyncio
import json
import sys

from agent import Agent, MacOSAskAdapter


async def main():
    events = []

    def emit(message):
        events.append(message)
        print(json.dumps(message), flush=True)

    class FakeProviderAgent(Agent):
        async def disconnect(self):
            pass

        async def handle(self, msg, **kwargs):
            if msg.get('type') == 'fixture_state':
                self.emit({'type': 'fixture_state', 'task': self.task,
                           'paused': self.paused is not None, 'needs_look': self.needs_look,
                           'stopped': self.stopped, 'permit': self.macos_resume[2] if self.macos_resume else None})
            elif msg.get('type') == 'fixture_look':
                async def provider():
                    try:
                        answer = await self.read('look')
                        self.emit({'type': 'fixture_done', 'task': self.task, 'answer': answer})
                    except Exception as exc:
                        self.emit({'type': 'fixture_error', 'task': self.task, 'error': str(exc)})
                self.running = asyncio.create_task(provider())
                await asyncio.sleep(0)
            else:
                await super().handle(msg, **kwargs)

    agent = FakeProviderAgent(emit, task=7, stopped=False)
    agent.resume_target = ('App', 'Window')
    adapter = MacOSAskAdapter(agent)
    adapter.versioned = True
    reader = asyncio.StreamReader(limit=64 * 1024 * 1024)
    transport, _ = await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    try:
        await asyncio.wait_for(adapter.read(reader), 9)
    finally:
        transport.close()
    calls = [e for e in events if e['type'] == 'call']
    assert len(calls) == 1 and calls[0]['resume_id'] == 'nonce-one', calls


if __name__ == '__main__':
    asyncio.run(main())
