"""Compares agent versions on a simulated app with a crowded window. Uses real Claude, so it costs quota.

Run: uv run bench.py 2 agent.py /path/to/older_agent.py
The older one gets what the app sent back then: every element, with new ids, after each action.
"""

import asyncio
import importlib.util
import os
import sys
import time

APP = {"name": "Works", "bundle": "test.works"}
CHANNELS = [f"{team}-{topic}" for team in ("디자인", "백엔드", "프론트", "마케팅", "운영", "채용", "인프라", "데이터")
            for topic in ("공지", "잡담", "회의록", "질문", "배포", "버그", "일정", "자료", "리뷰", "온콜", "주간보고", "아이디어")]


class Window:
    """Elements are (key, role, label). A key stands for the identity of a real accessibility element."""

    def __init__(self, stable: bool):
        self.stable, self.version, self.last, self.live, self.known = stable, 0, 0, {}, []
        self.title = f"Works {time.time_ns()}"  # otherwise a repeated run is answered from the cache of the one before
        self.values, self.focus, self.selected = {}, None, False
        self.setup()

    def setup(self): ...
    def body(self): ...
    def pressed(self, key): ...

    def side(self):
        return [("tb%d" % i, "button", t) for i, t in enumerate(["뒤로", "앞으로", "새로 고침", "검색", "알림 3개", "도움말", "프로필"])] + [
            ("ch" + c, "link", f"# {c} 읽지 않음 {len(c) * 7 % 9}개") for c in CHANNELS] + [
            (f"m{i}", "button", t) for i, t in enumerate(f"{n} 온라인" for n in ("김민수", "이서연", "박지훈", "최유진", "정하늘", "강도윤", "윤서아", "임재현"))]

    def look(self) -> str:
        now = self.side() + self.body()
        self.version += 1
        if self.stable:  # the same rule as Versions.add in Screen.swift
            place = {e: i for i, (_, e) in enumerate(self.known)}
            at = lambda list, i: list[i] if 0 <= i < len(list) else None
            old, ids = [e for _, e in self.known], []
            before, after, seen = {}, {}, {}
            for i, e in enumerate(now):
                if e[1:] in seen:
                    before[i] = after[seen[e[1:]]] = i - seen[e[1:]]
                seen[e[1:]] = i
            for i, e in enumerate(now):
                back, ahead = max(3, before.get(i, after.get(i, 0))), max(3, after.get(i, before.get(i, 0)))
                p = place.get(e)
                if p is not None and all(at(old, p + d) == at(now, i + d) for d in range(-back, ahead + 1)):
                    ids.append(self.known[p][0])
                else:
                    self.last += 1
                    ids.append(str(self.last))
            self.known = list(zip(ids, now))
        else:
            ids = [f"{self.version}:{i + 1}" for i in range(len(now))]
        self.live = dict(zip(ids, now))
        lines = []
        for id, (key, role, label) in self.live.items():
            role = "statictext" if role == "text" and not self.stable else role
            value = f' value="{self.values[key]}"' if self.values.get(key, "") != "" else ""
            lines.append(f'{id} {role} "{label}"{value}' + (" focused" if key == self.focus else ""))
        head = f"app: Works\nwindow: {self.title}\n" + ("" if self.stable else f"screen version: {self.version}\n")
        return head + "\n".join(lines)

    def act(self, tool, a) -> str | None:
        """Returns what went wrong, if anything."""
        fields = [k for k, role, _ in self.body() if role in {"textfield", "textarea"}]
        if tool == "click":
            if a.get("element") not in self.live:
                return "That is out of date. Call look again and use the new ids."
            key, role, _ = self.live[a["element"]]
            if key in fields:
                self.focus, self.selected = key, False
            else:
                self.pressed(key)
        elif tool == "type_text" and self.focus:
            self.values[self.focus] = ("" if self.selected else self.values.get(self.focus, "")) + a["text"].replace("\n", "⏎")
            self.selected = False
        for key in [a["key"]] if tool == "press_key" else a["keys"] if tool == "press_keys" else []:
            if key == "tab" and fields:
                self.focus = fields[(fields.index(self.focus) + 1) % len(fields)] if self.focus in fields else fields[0]
                self.selected = True
            elif key == "cmd+a":
                self.selected = True
            elif key.endswith("enter") and fields and dict((k, r) for k, r, _ in self.body()).get(self.focus) == "textarea":
                self.values[self.focus] = ("" if self.selected else self.values.get(self.focus, "")) + "⏎"
                self.selected = False
            elif key in {"cmd+down", "cmd+right", "right", "down", "end"}:
                self.selected = False
            elif key == "delete" and self.focus:
                self.values[self.focus] = "" if self.selected else self.values.get(self.focus, "")[:-1]
        self.live = {}


class Form(Window):
    ask = "새 프로젝트 만들기 양식 채워줘. 이름 '봄 캠페인', 담당자 '이서연', 예산 300, 설명 '3월 출시 준비'. 비공개랑 알림 받기 켜고, 우선순위는 높음으로 하고 저장까지 눌러줘"

    def setup(self):
        self.values = {"private": 0, "notify": 0, "weekly": 0}
        self.menu, self.level, self.saved = False, "보통", False

    def body(self):
        if self.saved:
            return [("ok", "text", "프로젝트를 저장했어요"), ("new", "button", "새 프로젝트")]
        menu = [("lv" + t, "menuitem", t) for t in ("낮음", "보통", "높음", "긴급")] if self.menu else []
        return [("h", "heading", "새 프로젝트"), ("name", "textfield", "이름"), ("owner", "textfield", "담당자"), ("budget", "textfield", "예산(만원)"),
                ("desc", "textarea", "설명"), ("private", "checkbox", "비공개"), ("notify", "checkbox", "알림 받기"), ("weekly", "checkbox", "주간 요약"),
                ("level", "popupbutton", f"우선순위: {self.level}"), *menu, ("cancel", "button", "취소"), ("save", "button", "저장")]

    def pressed(self, key):
        if key in {"private", "notify", "weekly"}:
            self.values[key] = 1 - self.values[key]
        elif key == "level":
            self.menu = not self.menu
        elif key.startswith("lv"):
            self.level, self.menu = key[2:], False
        elif key == "save":
            self.saved = True

    def done(self):
        v = self.values
        return self.saved and self.level == "높음" and [v.get(k) for k in ("name", "owner", "budget", "desc", "private", "notify", "weekly")] == \
            ["봄 캠페인", "이서연", "300", "3월 출시 준비", 1, 1, 0]


class Mail(Window):
    """Rows are reused: row 3 stays row 3 when the mail in it changes, like in long lists of real apps."""
    ask = "쇼핑몰 광고 메일 3개만 하나씩 보관 처리해줘. 나머지는 건드리지 마"

    def setup(self):
        self.mails = [("한빛마트", "광고: 주말 특가"), ("박지훈", "회의 시간 변경"), ("새벽장터", "광고: 딸기 할인"), ("인사팀", "연차 안내"),
                      ("김민수", "리뷰 부탁해"), ("옷장닷컴", "광고: 봄 신상"), ("은행", "이체 내역"), ("이서연", "점심 뭐 먹지"), ("학교", "졸업 증명서"), ("정하늘", "사진 공유")]
        self.archived = []

    def body(self):
        return [("h", "heading", "받은편지함")] + [e for i, (who, title) in enumerate(self.mails) for e in (
            (f"r{i}c", "checkbox", "선택"), (f"r{i}w", "text", who), (f"r{i}t", "text", title), (f"r{i}a", "button", "보관"), (f"r{i}d", "button", "삭제"))]

    def pressed(self, key):
        if key.startswith("r") and key[-1] in "ad" and key[1:-1].isdigit():
            self.archived.append(self.mails.pop(int(key[1:-1]))[0] + ("" if key[-1] == "a" else " 삭제됨"))

    def done(self):
        return sorted(self.archived) == sorted(["한빛마트", "새벽장터", "옷장닷컴"])


class Doc(Window):
    ask = "제목을 '12월 운영 회의록'으로 바꾸고, 본문 맨 아래에 '다음 회의: 1월 6일'을 새 줄로 붙이고, 댓글 칸에는 '검토 부탁드려요'라고 적어만 줘"
    text = "⏎".join(f"{i}. {t}" for i, t in enumerate(["서버 비용이 지난달보다 12% 늘어서 원인을 찾기로 함", "고객 문의 답변 시간을 하루 안으로 줄이기로 함",
                                                      "새 결제 화면은 다음 주에 일부 고객에게만 공개", "사무실 이전 일정은 총무팀이 다시 공유"] * 8, 1))

    def setup(self):
        self.values = {"title": "회의록", "body": self.text}

    def body(self):
        return [("title", "textfield", "제목"), ("body", "textarea", "본문"), ("comment", "textfield", "댓글"), ("send", "button", "댓글 보내기")]

    def done(self):
        v = self.values
        return v["title"] == "12월 운영 회의록" and v["body"].startswith(self.text) and v["body"].endswith("⏎다음 회의: 1월 6일") and v.get("comment") == "검토 부탁드려요"


class Compose(Window):
    """The recipient has to be picked from suggestions, and the text has to be made up."""
    ask = "별 아스키아트 한지우한테 메일로 보내줘"

    def setup(self):
        self.open, self.to, self.sent = False, "", False

    def body(self):
        rows = [("compose", "button", "편지쓰기"), ("find", "textfield", "메일 검색")]
        if self.sent:
            return rows + [("ok", "text", "메일을 보냈습니다.")]
        if not self.open:
            return rows
        hint = [("pick", "option", "한지우 jiwoo@school.example")] if "한지우" in self.values.get("to", "") and not self.to else []
        return rows + [("to", "textfield", "수신자"), *hint, *([("chip", "text", "한지우 (jiwoo@school.example)")] if self.to else []),
                       ("title", "textfield", "제목"), ("text", "textarea", "메일 본문"), ("send", "button", "보내기 (⌘Enter)")]

    def pressed(self, key):
        if key == "compose":
            self.open = True
        elif key == "pick":
            self.to, self.values["to"] = "jiwoo", ""
        elif key == "send":
            self.to = self.to or ("jiwoo" if "jiwoo@school.example" in self.values.get("to", "") else "")
            self.sent = bool(self.to)

    def done(self):
        return self.sent and self.values.get("text", "").count("⏎") >= 3


class Replies(Window):
    """The same thing again and again, on a box that only opens after a click."""
    ask = "이 메일에 서로 다른 짧은 답장 5개 각각 보내줘"

    def setup(self):
        self.open, self.sent = False, []

    def body(self):
        rows = [("h", "heading", "주말에 뭐 해? - 한지우"), *((f"s{i}", "text", f"나: {t}") for i, t in enumerate(self.sent))]
        n = len(self.sent)
        return rows + ([(f"text{n}", "textarea", "메일 본문"), (f"send{n}", "button", "보내기 (⌘Enter)")] if self.open else [(f"reply{n}", "button", "답장")])

    def pressed(self, key):
        if key.startswith("reply"):
            self.open = True
        elif key.startswith("send"):
            self.sent.append(self.values.get(f"text{len(self.sent)}", ""))
            self.open = False

    def done(self):
        return len(set(self.sent)) == 5 and all(self.sent)


class Question(Window):
    ask = "지금 온라인인 사람 누구야?"

    def body(self):
        return [("h", "heading", "홈")]

    def done(self):
        return True


def load(path):
    spec = importlib.util.spec_from_file_location(f"agent_{abs(hash(path))}", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


async def once(A, kind, verbose) -> dict:
    window, calls, turns, result, said = kind(stable=hasattr(A, "changes")), [], [], {}, []
    real = A.watched

    async def watched(*args):
        async for m in real(*args):
            if isinstance(m, A.AssistantMessage):
                turns.extend(b for b in m.content if hasattr(b, "input"))
                if verbose:
                    print(*("    " + b.name.removeprefix("mcp__screen__") + " " + str(b.input)[:300] for b in m.content if hasattr(b, "input")), sep="\n")
            if isinstance(m, A.ResultMessage):
                result.update(cost=m.total_cost_usd or 0, usage=m.usage or {})
            yield m

    def emit(m):
        if m["type"] == "delta":
            said.append(m["text"])
        if m["type"] == "error":
            said.append("ERROR " + m["message"])
        if m["type"] != "call":
            return
        tool, a, answer = m["tool"], m["args"], {"ok": True, "text": "Done."}
        if tool == "describe":
            key, role, label = window.live.get(a.get("element"), (None, "", ""))
            if a["tool"] in {"type_text", "press_key", "press_keys"}:
                key, role, label = next((e for e in window.body() if e[0] == window.focus), (None, "", ""))
            role = {"textfield": "AXTextField", "textarea": "AXTextArea"}.get(role, role)
            answer["info"] = {"app": APP, "terminal": False, "on_clicked": True, "element": {"role": role, "label": label}}
        else:
            calls.append(tool)
            wrong = None if tool == "look" else "Not available in this app." if tool in {"screenshot", "open_app"} else window.act(tool, a)
            if verbose and wrong:
                print("      refused:", tool, a, wrong)
            if wrong:
                answer = {"ok": False, "text": wrong}
            elif a.get("then") != "nothing":
                screen = window.look()
                answer.update({"screen": screen} if window.stable else {"text": screen if tool == "look" else "Done.\n" + screen})
        asyncio.get_running_loop().call_soon(lambda: asyncio.ensure_future(agent.handle({"type": "result", "id": m["id"], "task": 1, **answer})))

    agent = A.Agent(emit)
    A.watched = watched
    try:
        await agent.connect("sonnet")
        began = time.time()
        await agent.handle({"type": "ask", "task": 1, "text": kind.ask, "app": "Works", "window": window.title, "approval": "never", "model": "sonnet",
                            **({"screen": window.look()} if hasattr(A, "find_named") else {})})
        await asyncio.wait_for(agent.running, 240)
        took = time.time() - began
    finally:
        A.watched = real
        await agent.disconnect()
    u = result.get("usage", {})
    if verbose:
        print("   ", "".join(said)[-300:])
    return {"ok": window.done(), "sec": took, "calls": len(turns), "looks": calls.count("look"), "cost": result.get("cost", 0) * 100,
            "new": u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0), "cached": u.get("cache_read_input_tokens", 0), "out": u.get("output_tokens", 0)}


async def main():
    times, paths = int(sys.argv[1]), sys.argv[2:]
    modules = [load(os.path.abspath(p)) for p in paths]
    modules[0].drop_other_credentials(os.environ)
    kinds = [k for k in (Form, Mail, Doc, Compose, Replies, Question) if k.__name__ in os.environ.get("ONLY", "Form,Mail,Doc,Compose,Replies,Question")]
    for kind in kinds:
        rows = {p: [] for p in paths}
        for _ in range(times):
            for p, A in zip(paths, modules):  # taking turns, so a slow minute hits all alike
                rows[p].append(await once(A, kind, "VERBOSE" in os.environ))
        for p in paths:
            r = rows[p]
            mean = lambda k: sum(x[k] for x in r) / len(r)
            print(f"{kind.__name__:9}{os.path.basename(p):22} ok {sum(x['ok'] for x in r)}/{len(r)}  {mean('sec'):5.1f}s  calls {mean('calls'):4.1f} (look {mean('looks'):.1f})"
                  f"  new {mean('new'):6.0f}  cached {mean('cached'):7.0f}  out {mean('out'):5.0f}  cost {mean('cost'):5.2f}c", flush=True)


if __name__ == "__main__":
    asyncio.run(main())
