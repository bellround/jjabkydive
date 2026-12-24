"""Falling blocks (Tetris and the like): reads the board from the colours of its cells and finds the best place for a piece.

Plain logic without a screen or keys. Cells are (column, row), row 0 at the top.
"""

Cells = frozenset


def differ(a, b) -> int:
    return max(abs(x - y) for x, y in zip(a, b))


def shape(cells) -> Cells:
    left, top = min(x for x, _ in cells), min(y for _, y in cells)
    return Cells((x - left, y - top) for x, y in cells)


def turned(cells) -> Cells:
    """A quarter turn to the right."""
    return shape({(-y, x) for x, y in cells})


def landing(stack, cells, rows: int) -> int:
    """How many rows the cells can fall."""
    fall = 0
    while all(y + fall + 1 < rows and (x, y + fall + 1) not in stack for x, y in cells):
        fall += 1
    return fall


def read(colors: list, empty, columns: int, rows: int, tolerance: int = 45) -> tuple[Cells, Cells | None]:
    """The settled cells and the falling piece. No piece while there is none, or when it already touches the others."""
    at = {(i % columns, i // columns): c for i, c in enumerate(colors)}
    filled = {cell for cell, c in at.items() if differ(c, empty) > tolerance}
    left, piece = set(filled), None
    for start in sorted(filled, key=lambda c: c[1]):
        if start not in left:
            continue
        group, edge = {start}, [start]
        while edge:
            x, y = edge.pop()
            for near in ((x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)):
                if near in left and near not in group:
                    group.add(near)
                    edge.append(near)
        left -= group
        if len(group) == 4 and landing(filled - group, group, rows) > 0:
            piece = Cells(group)
        break  # the highest group is the piece, or there is none
    stack = filled - (piece or set())
    if piece:
        # Many games show where the piece will land, in a paler colour. A real one of the same shape has the same colour.
        for fall in range(1, rows):
            shadow = {(x, y + fall) for x, y in piece} - piece
            if shadow <= stack and landing(stack - shadow, piece, rows) == fall:
                tones = [at[c] for c in shadow]
                if tones and all(differ(tones[0], c) < 20 for c in tones) and differ(tones[0], at[min(piece)]) > 25:
                    stack -= shadow
                break
    return Cells(stack), piece


def dropped(stack, cells, columns: int, rows: int) -> tuple[Cells, int]:
    """The stack after the cells fell onto it, and how many rows that filled."""
    fall = landing(stack, cells, rows)
    now = set(stack) | {(x, y + fall) for x, y in cells}
    full = [r for r in range(rows) if all((c, r) in now for c in range(columns))]
    return Cells((x, y + sum(r > y for r in full)) for x, y in now if y not in full), len(full)


def score(stack, cells, columns: int, rows: int) -> float:
    """The well-known weights of the El-Tetris player: low and flat, no holes, no deep wells."""
    fall = landing(stack, cells, rows)
    height = rows - (min(y for _, y in cells) + max(y for _, y in cells)) / 2 - fall
    now, lines = dropped(stack, cells, columns, rows)
    row_changes = column_changes = holes = wells = 0
    for y in range(rows):
        line = [True, *((x, y) in now for x in range(columns)), True]
        row_changes += sum(a != b for a, b in zip(line, line[1:]))
    for x in range(columns):
        line = [*((x, y) in now for y in range(rows)), True]
        column_changes += sum(a != b for a, b in zip(line, line[1:]))
        covered, deep = False, 0
        for y in range(rows):
            if (x, y) in now:
                covered, deep = True, 0
                continue
            holes += covered
            walls = (x == 0 or (x - 1, y) in now) and (x == columns - 1 or (x + 1, y) in now)
            deep = deep + 1 if walls else 0
            wells += deep
    return -4.5 * height + 3.42 * lines - 3.22 * row_changes - 9.35 * column_changes - 7.9 * holes - 3.39 * wells


def best(stack, piece, columns: int, rows: int, turning: bool = True) -> tuple[int, Cells, int]:
    """Quarter turns to the right, the shape after them, and the column of its left edge."""
    options, now, top = [], shape(piece), min(y for _, y in piece)
    for turns in range(4 if turning else 1):
        if now in (o[2] for o in options):
            break
        width = max(x for x, _ in now) + 1
        for column in range(columns - width + 1):
            cells = {(x + column, y + top) for x, y in now}
            if not cells & stack and all(y < rows for _, y in cells):
                options.append((score(stack, cells, columns, rows), -turns, now, column))
        now = turned(now)
    if not options:
        return 0, shape(piece), min(x for x, _ in piece)
    _, turns, cells, column = max(options, key=lambda o: o[:2])
    return -turns, cells, column


def drawn(stack, piece, columns: int, rows: int) -> str:
    return "\n".join("".join("o" if (x, y) in (piece or ()) else "#" if (x, y) in stack else "." for x in range(columns)) for y in range(rows))


if __name__ == "__main__":
    import random
    pick, stack, lines = random.Random(1), Cells(), 0
    shapes = [Cells(s) for s in (((0, 0), (1, 0), (2, 0), (3, 0)), ((0, 0), (1, 0), (0, 1), (1, 1)), ((1, 0), (0, 1), (1, 1), (2, 1)), ((1, 0), (2, 0), (0, 1), (1, 1)),
                                 ((0, 0), (1, 0), (1, 1), (2, 1)), ((0, 0), (0, 1), (1, 1), (2, 1)), ((2, 0), (0, 1), (1, 1), (2, 1)))]
    for _ in range(500):
        piece = Cells((x + 3, y) for x, y in pick.choice(shapes))
        assert not piece & stack, "lost"
        _, cells, column = best(stack, piece, 10, 20)
        stack, full = dropped(stack, {(x + column, y) for x, y in cells}, 10, 20)
        lines += full
    assert lines > 190 and len(stack) < 60
    # A paler shadow under the piece is not part of the stack, a real block is.
    grey, red, pale = (30, 30, 30), (220, 40, 40), (110, 50, 50)
    board = lambda low: [red if c in ((4, 0), (5, 0), (4, 1), (5, 1)) else low if c in ((4, 18), (5, 18), (4, 19), (5, 19)) else grey for c in ((i % 10, i // 10) for i in range(200))]
    assert read(board(pale), grey, 10, 20) == (Cells(), Cells({(4, 0), (5, 0), (4, 1), (5, 1)}))
    assert len(read(board(red), grey, 10, 20)[0]) == 4 and read([grey] * 200, grey, 10, 20) == (Cells(), None)
    print("ok", lines, "lines with 500 pieces")
