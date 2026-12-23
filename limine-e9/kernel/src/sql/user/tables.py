#!/usr/bin/env python3
"""Regenerates the rows of `code` (../kernel.sql) and `glyph` (../font.sql).

code:  user/programs.S, assembled, 8 bytes a row.
glyph: the 5x7 font below, in cells of 6x8: bit (y * 6 + x) is the pixel.
"""
import pathlib, re, subprocess, tempfile

HERE = pathlib.Path(__file__).resolve().parent

FONT = """
A 0E11111F111111 B 1E11111E11111E C 0E11101010110E D 1E11111111111E
E 1F10101E10101F F 1F10101E101010 G 0E11101711110F H 1111111F111111
I 0E04040404040E J 0702020202120C K 11121418141211 L 1010101010101F
M 111B1515111111 N 11111915131111 O 0E11111111110E P 1E11111E101010
Q 0E11111115120D R 1E11111E141211 S 0F10100E01011E T 1F040404040404
U 1111111111110E V 11111111110A04 W 1111111515150A X 11110A040A1111
Y 1111110A040404 Z 1F01020408101F 0 0E11131519110E 1 040C040404040E
2 0E11010204081F 3 1F02040201110E 4 02060A121F0202 5 1F101E0101110E
6 0608101E11110E 7 1F010204080808 8 0E11110E11110E 9 0E11110F01020C
- 0000001F000000 . 00000000000C0C : 000C0C000C0C00 / 00010204081000
% 18190204081303 = 00001F001F0000 ! 04040404040004
a 00000E010F110F b 1010161911111E c 00000E1010110E d 01010D1311110F
e 00000E111F100E f 0609081C080808 g 00000F110F010E h 10101619111111
i 04000C0404040E j 0200060202120C k 10101214181412 l 0C04040404040E
m 00001A15151111 n 00001619111111 o 00000E1111110E p 00001E111E1010
q 00000D130F0101 r 00001619101010 s 00000E100E011E t 08081C08080906
u 0000111111130D v 00001111110A04 w 0000111115150A x 0000110A040A11
y 000011110F010E z 00001F0204081F " 0A0A0A00000000 # 0A0A1F0A1F0A0A
$ 040F140E051E04 & 0C12140815120D ' 0C040800000000 ( 02040808080402
) 08040202020408 * 0004150E150400 + 0004041F040400 , 000000000C0408
; 000C0C000C0408 < 02040810080402 > 08040201020408 ? 0E110102040004
@ 0E11010D15150E [ 0E08080808080E \\ 00100804020100 ] 0E02020202020E
^ 040A1100000000 _ 0000000000001F ` 08040200000000 { 02040408040402
| 04040404040404 } 08040402040408 ~ 00000815020000
"""


def glyphs():
    rows = [(32, 0)]
    words = FONT.split()
    for char, shape in zip(words[::2], words[1::2]):
        bits = 0
        for y, line in enumerate(bytes.fromhex(shape)):
            for x in range(5):
                if line >> (4 - x) & 1:
                    bits |= 1 << (y * 6 + x)
        rows.append((ord(char), bits))
    assert sorted(c for c, _ in rows) == list(range(32, 127))
    return ["('" + chr(c).replace("'", "''") + f"', {c}, {bits})" for c, bits in rows]


def code():
    source = (HERE / "programs.S").read_text()
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        obj = f"{tmp}/programs.o"
        subprocess.run(["as", "--64", "-o", obj, HERE / "programs.S"], check=True)
        for name in re.findall(r'^\.section (\w+)', source, re.M):
            out = f"{tmp}/{name}"
            subprocess.run(["objcopy", "-O", "binary", "-j", name, obj, out], check=True)
            data = pathlib.Path(out).read_bytes()
            assert 0 < len(data) <= 4096, name
            data += b"\xcc" * (-len(data) % 8)  # int3: nothing goes there
            for i in range(0, len(data), 8):
                word = int.from_bytes(data[i:i + 8], "little", signed=True)
                rows.append(f"('{name}', {i // 8}, {word})")
    return rows


def block(name, head, rows):
    lines, line = [], " "
    for i, row in enumerate(rows):
        piece = " " + row + (";" if i == len(rows) - 1 else ",")
        if len(line + piece) > 78:
            lines.append(line)
            line = " "
        line += piece
    body = "\n".join([head, *lines, line])
    return f"-- <{name}>\n{body}\n-- </{name}>"


for file, name, head, rows in [
    ("kernel.sql", "code", "INSERT INTO code (program, i, word) VALUES", code()),
    ("font.sql", "glyph", "INSERT INTO glyph (ch, code, bits) VALUES", glyphs()),
]:
    path = HERE.parent / file
    text, n = re.subn(rf"-- <{name}>.*?-- </{name}>",
                      lambda _: block(name, head, rows), path.read_text(), flags=re.S)
    assert n == 1, name
    path.write_text(text)
