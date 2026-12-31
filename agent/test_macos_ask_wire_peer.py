"""Private stdio peer for AskWireRegression.swift; never runs agent.main()."""

import asyncio
from collections import Counter
import json
import sys

from agent import Agent, MacOSAskAdapter


async def main():
    trace = []

    def emit(message):
        trace.append((message['type'], message['task']))
        print(json.dumps(message, ensure_ascii=False), flush=True)

    class FakeAgent(Agent):
        # Use real prepare_ask/admit_ask orchestration, only fake their effects.
        async def halt(self):
            self.stopped = True
            trace.append(('halt', self.task))

        async def disconnect(self):
            trace.append(('disconnect', self.task))

        def configure(self, msg):
            trace.append(('configure', msg['task']))

        async def answer(self, msg):
            task = msg['task']
            trace.extend([('history', task), ('provider', task)])
            self.emit({'type': 'fixture_answered', 'task': task, 'text': msg['text']})

        async def handle(self, msg, *, admission=None, verify_scope=None):
            raise AssertionError(f'unexpected nontransaction dispatch: {msg}')

    adapter = MacOSAskAdapter(FakeAgent(emit, focus_only=True))
    received = []
    staged_at_eof = True
    matching_commit = False

    class ObservedReader(asyncio.StreamReader):
        async def readline(self):
            nonlocal staged_at_eof, matching_commit
            line = await super().readline()
            if line:
                msg = json.loads(line)
                effects = [item for item in trace if item[0] in ('configure', 'history', 'provider')]
                if not matching_commit:
                    assert not effects, ('effects before matching commit', msg, trace)
                stage = adapter.stage
                if (msg.get('type') == 'ask_commit' and stage is not None and stage.ready
                        and stage.ask is not None and msg.get('requestId') == stage.request_id
                        and msg.get('task') == stage.task):
                    assert msg['task'] == 41 and not matching_commit, msg
                    matching_commit = True
                received.append(msg)
            else:
                staged_at_eof = adapter.stage is not None  # before adapter EOF cleanup
            return line

    reader = ObservedReader(limit=64 * 1024 * 1024)
    transport, _ = await asyncio.get_running_loop().connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    try:
        await asyncio.wait_for(adapter.read(reader), 9)
    finally:
        transport.close()

    assert [(m['type'], m['task']) for m in received] == [
        ('ask_prepare', 41), ('ask_payload', 41), ('ask_commit', 41), ('ask_commit', 41),
        ('ask_prepare', 42), ('ask_abort', 42), ('ask_prepare', 42), ('ask_commit', 42), ('ask', 42),
        ('ask_prepare', 43), ('ask_payload', 43), ('ask_abort', 43), ('ask_prepare', 43),
        ('ask_commit', 43), ('ask', 43),
    ], received
    for msg in received:
        if msg['type'] in ('ask_prepare', 'ask_commit', 'ask_abort'):
            assert set(msg) == {'type', 'version', 'requestId', 'task'}, msg
    for task in (41, 42, 43):
        frames = [m for m in received if m['task'] == task and 'requestId' in m]
        ids = {m['requestId'] for m in frames if m['requestId'] != 'wrong-request'}
        assert len(ids) == 1, frames
    assert received[2]['requestId'] == 'wrong-request'
    assert received[8] == {**received[1]['ask'], 'task': 42}
    assert received[14] == received[10]['ask']
    assert not staged_at_eof, 'abort did not clear ready stage before EOF'
    assert matching_commit
    counts = Counter(trace)
    assert counts == Counter({('halt', 0): 1, ('disconnect', 0): 1,
                              ('halt', 41): 3, ('disconnect', 41): 3,
                              ('ask_ready', 41): 1, ('ask_ready', 42): 1, ('ask_ready', 43): 1,
                              ('configure', 41): 1, ('ask_accepted', 41): 1,
                              ('history', 41): 1, ('provider', 41): 1,
                              ('fixture_answered', 41): 1}), trace
    print('Mock effects: configure=1 history=1 provider=1; halt=4 disconnect=4; all admission effects task=41', file=sys.stderr)


if __name__ == '__main__':
    asyncio.run(main())
