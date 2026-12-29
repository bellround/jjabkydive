"""Plays a real-time game by rules Claude wrote: finds things by colour in every frame and says which keys to press.

The counterpart of Reflex.swift. Knows nothing about windows or keyboards, so it runs anywhere. Claude's conditions were turned
into nested lists by agent.py; only the operations below exist, nothing is ever executed as code.
"""

import math
import threading
import time

from PIL import Image, ImageChops

NAN = math.nan
FIELDS = ("left", "right", "top", "bottom", "x", "y", "w", "h", "vx", "vy")
OPS = {"+": lambda a, b: a + b, "-": lambda a, b: a - b, "*": lambda a, b: a * b, "/": lambda a, b: a / b if b else NAN,
       "<": lambda a, b: float(a < b), ">": lambda a, b: float(a > b), "<=": lambda a, b: float(a <= b), ">=": lambda a, b: float(a >= b),
       "==": lambda a, b: float(a == b), "!=": lambda a, b: float(a != b), "min": min, "max": max}


def value(e, seen: dict, t: float) -> float:
    if not isinstance(e, list):
        return float(e)
    op, *rest = e
    if op == "t":
        return t
    if op == "get":
        return seen[rest[0]].get(rest[1], NAN)  # what is not there makes every comparison false
    if op == "and":
        return float(all(true(value(x, seen, t)) for x in rest))
    if op == "or":
        return float(any(true(value(x, seen, t)) for x in rest))
    if op == "not":
        return float(not true(value(rest[0], seen, t)))
    if op == "abs":
        return abs(value(rest[0], seen, t))
    a, b = (value(x, seen, t) for x in rest)
    return OPS[op](a, b)


def true(number: float) -> bool:
    return number == number and number != 0


class Reflex:
    def __init__(self, plan: dict, size: tuple[int, int]):
        self.things, self.rules, self.until, self.size = plan["things"], plan["rules"], plan.get("until"), size
        self.seen, self.old, self.down = {}, {}, {}  # down: key -> when to let go, None while a hold rule wants it
        self.fired, self.last = [0] * len(self.rules), [-9.0] * len(self.rules)

    def find(self, thing: dict, frame: Image.Image) -> dict:
        x, y, w, h = thing.get("area") or (0, 0, *self.size)
        if thing.get("around"):
            anchor = self.seen[thing["around"]]
            if not anchor["n"]:
                return {"n": 0}
            x, y = x + anchor["x"], y + anchor["y"]
        x, y, right, bottom = max(0, round(x)), max(0, round(y)), min(self.size[0], round(x + w)), min(self.size[1], round(y + h))
        if right <= x or bottom <= y:
            return {"n": 0}
        part = frame.crop((x, y, right, bottom))
        r, g, b = ImageChops.difference(part, Image.new("RGB", part.size, tuple(thing["color"]))).split()
        limit, other = thing["tolerance"], bool(thing.get("other"))
        mask = ImageChops.lighter(ImageChops.lighter(r, g), b).point([255 if (v > limit) == other else 0 for v in range(256)])
        box = mask.getbbox()
        if not box:
            return {"n": 0}
        found = {"n": mask.histogram()[255], "left": x + box[0], "top": y + box[1], "right": x + box[2], "bottom": y + box[3]}
        return found | {"x": (found["left"] + found["right"]) / 2, "y": (found["top"] + found["bottom"]) / 2, "w": box[2] - box[0], "h": box[3] - box[1]}

    def step(self, frame: Image.Image, t: float) -> tuple[list, bool]:
        """What to do now, as ("down" | "up", key) and ("click", (x, y)), and whether `until` came true."""
        for thing in self.things:
            name = thing["name"]
            now = self.seen[name] = self.find(thing, frame)
            then, when = self.old.get(name, (None, 0))
            if now["n"] and then and then["n"] and t > when:
                now["vx"], now["vy"] = (now["x"] - then["x"]) / (t - when), (now["y"] - then["y"]) / (t - when)
            if t - when > 0.08 or not then or not now["n"] or not then["n"]:  # over a moment, or single pixels would look like speed
                self.old[name] = (now, t)
        if self.until is not None and true(value(self.until, self.seen, t)):
            return self.release(), True
        does, held = [], set()
        for i, rule in enumerate(self.rules):
            if not true(value(rule["when"], self.seen, t)):
                continue
            if "hold" in rule:
                held.add(rule["hold"])
                self.fired[i] += t - self.last[i] > 0.1
                self.last[i] = t
            elif t - self.last[i] >= rule["every"] / 1000:
                place = rule.get("click")
                if isinstance(place, str):
                    if not self.seen[place]["n"]:
                        continue
                    place = self.seen[place]["x"], self.seen[place]["y"]
                self.fired[i] += 1
                self.last[i] = t
                if place:
                    does.append(("click", tuple(place)))
                elif rule["press"] not in self.down:
                    does.append(("down", rule["press"]))
                    self.down[rule["press"]] = t + rule["ms"] / 1000
        for key, end in list(self.down.items()):
            if key not in held and (end is None or t >= end):
                del self.down[key]
                does.append(("up", key))
        for key in held:
            if key not in self.down:
                does.append(("down", key))
            self.down[key] = None
        return does, False

    def release(self) -> list:
        keys, self.down = list(self.down), {}
        return [("up", key) for key in keys]

    def report(self, t: float) -> str:
        rows = []
        for name, s in self.seen.items():
            rows.append(f"{name}: " + (" ".join(f"{k}={s[k]:.0f}" for k in ("n", "left", "right", "top", "bottom", "vx", "vy") if k in s) if s["n"] else "not there"))
        for i, count in enumerate(self.fired):
            rows.append(f"rule {i + 1}: {count} times" + (f", last {t - self.last[i]:.1f} s ago" if count else ""))
        return "\n".join(rows)


def film(frames: list[Image.Image]) -> Image.Image:
    """The last moments in one picture, three to a row, oldest first."""
    w, h = frames[0].size
    sheet = Image.new("RGB", (w * min(3, len(frames)) + 4 * 2, (h + 4) * ((len(frames) + 2) // 3)), "#ff00ff")
    for i, frame in enumerate(frames):
        sheet.paste(frame, (i % 3 * (w + 4), i // 3 * (h + 4)))
    return sheet


class Player(threading.Thread):
    """Runs the rules until they are replaced, `until` comes true, something is wrong, or nobody has watched for a minute."""

    def __init__(self, plan: dict, picture: Image.Image, grab, act, guard, release=None):
        """`picture` is what Claude saw. grab() gives the same view now, act(what, key or place) does something, guard() raises when it must stop."""
        super().__init__(daemon=True)
        for thing in plan["things"]:
            place = thing.get("at") or thing.get("not_at")
            thing["other"] = "not_at" in thing
            if place and not (0 <= place[0] < picture.width and 0 <= place[1] < picture.height):
                raise ValueError(f"{thing['name']}: that point is outside the screenshot.")
            thing["color"] = picture.getpixel((int(place[0]), int(place[1]))) if place else tuple(int(thing["color"][i:i + 2], 16) for i in (1, 3, 5))
        self.engine, self.first, self.size = Reflex(plan, picture.size), plan["start"], picture.size
        self.grab, self.act, self.guard = grab, act, guard
        self.release = release
        self.owned = set()
        self.cancel = threading.Event()
        self.halt, self.ended, self.frames, self.count = False, "", [], 0
        self.began = self.moved = self.watched = time.monotonic()

    def check(self):
        if self.cancel.is_set():
            raise ValueError('Stopped.')
        if time.monotonic() - self.watched > 60:
            raise ValueError('Nobody watched for a minute.')
        self.guard()

    def perform(self, what, key):
        if what == 'up' and key not in self.owned:
            return
        if what != 'up':
            self.check()
        self.act(what, key)
        if what == 'down':
            self.owned.add(key)
        elif what == 'up':
            self.owned.discard(key)

    def monitor(self):
        # A capture or UIA query can stall while a key is down. The native guard
        # only checks task/window state; it must not depend on the COM thread.
        while not self.cancel.wait(0.005):
            try:
                self.check()
            except Exception as e:
                self.cancel.set()
                self.halt = True
                self.ended = f'The rules stopped: {e}'
                if self.release:
                    self.release()
                return

    def run(self):
        if self.release:
            threading.Thread(target=self.monitor, daemon=True).start()
        try:
            for key in self.first:
                self.perform("down", key)
                for _ in range(8):
                    self.cancel.wait(0.005)
                    self.check()
                self.perform("up", key)
                self.cancel.wait(0.04)
            before, kept = None, 0.0
            while not self.halt:
                self.check()
                now, frame = time.monotonic(), self.grab()
                does, over = self.engine.step(frame, now - self.began)
                for what, key in does:
                    self.perform(what, key)
                self.count += 1
                if before is None or ImageChops.difference(before, frame).getbbox():
                    self.moved = now
                before = frame
                if now - kept > 0.2 and now - self.moved < 0.3:  # the film ends where the round ended
                    kept = now
                    self.frames = [*self.frames[-5:], frame.resize((frame.width // 2, frame.height // 2))]
                if over:
                    self.ended = "`until` came true, so the rules stopped."
                    break
                if now - self.watched > 60:
                    self.ended = "Nobody watched for a minute, so the rules stopped."
                    break
                time.sleep(max(0.001, 0.016 - (time.monotonic() - now)))
        except Exception as e:
            self.ended = f"The rules stopped: {e}"
        finally:
            self.cancel.set()
            self.engine.release()
            if self.release:
                self.release()
            else:
                for key in list(self.owned):
                    try:
                        self.perform('up', key)
                    except Exception as e:
                        self.ended = f'Release failed: {e}'

    def stop(self):
        self.halt = True
        self.cancel.set()
        if self.release:
            self.release()
        self.join(3)

    def watch(self, seconds: float, guard) -> tuple[str, Image.Image | None]:
        began = time.monotonic()
        while time.monotonic() - began < seconds and not self.ended:
            guard()
            time.sleep(0.03)
            if min(time.monotonic() - self.moved, time.monotonic() - began) > 1.5:
                break
        now = self.watched = time.monotonic()
        still = now - self.moved
        head = self.ended or (f"Nothing has moved for {still:.1f} s: the round is probably over. The rules are still on." if still > 1.2 else "Still playing by your rules.")
        text = f"{head} {now - self.began:.1f} s, {self.count / max(0.1, now - self.began):.0f} frames a second.\n{self.engine.report(now - self.began)}"
        if not self.frames:
            return text, None  # not a new picture: only the player's own thread checks that this is still the game
        return text + "\nThe picture is a film of the last moments, oldest first, half size.", film(self.frames)
