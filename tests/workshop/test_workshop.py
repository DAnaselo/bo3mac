#!/usr/bin/env python3
"""Tests of the Workshop icon and description import. No game needed; the image and JSON tests need macOS.

Run: python3 -m unittest discover -s tests/workshop
"""
import ctypes
import json
import os
import random
import re
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
RUNTIME = os.path.join(ROOT, "runtime")
sys.path.insert(0, os.path.join(ROOT, "tools"))
import engine_patches


def build(folder, source, *flags):
    lib = os.path.join(folder, os.path.basename(source) + ".so")
    subprocess.run(["clang", "-shared", "-fPIC", "-g", "-Wall", "-Wextra", "-Werror", "-I" + RUNTIME,
                    os.path.join(RUNTIME, source), *flags, "-o", lib], check=True)
    return ctypes.CDLL(lib)


def png(width, height, color, rows, depth=8):
    """A PNG from rows of raw samples; color 0 = grey, 2 = RGB, 6 = RGBA."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, color, 0, 0, 0))
            + chunk(b"sRGB", b"\0") + chunk(b"IDAT", zlib.compress(b"".join(b"\0" + r for r in rows)))
            + chunk(b"IEND", b""))


class PlainText(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.convert = build(cls.tmp.name, "workshop_text.c").bo3_workshop_plain_text
        cls.convert.restype = ctypes.c_size_t
        cls.convert.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t]

    def raw(self, text, size):
        buf = ctypes.create_string_buffer(b"\xEE" * (size + 8), size + 8)
        written = self.convert(text.encode() if isinstance(text, str) else text, buf, size)
        self.assertEqual(buf.raw[size:], b"\xEE" * 8, "wrote past the end")
        self.assertEqual(buf.raw[written : written + 1], b"\0")
        return buf.raw[:written]

    def text(self, text, size=4096):
        return self.raw(text, size).decode()

    def test_markup_becomes_plain_text(self):
        self.assertEqual(
            self.text("[h1] [b] BIG MAP [/b]  [/h1]\r\n\r\nHello [i]there[/i].\r\n\r\n[h1] Features: [/h1]\r\n"
                      "[list]\r\n[*] Gun Game\r\n[*][B]Perks[/B]\r\n[/list]\r\n\r\n[h2]Links[/h2]\r\n"
                      "[url=https://example.com/a]Site[/url]"),
            "BIG MAP\n\nHello there.\n\nFeatures:\n- Gun Game\n- Perks\n\nLinks\nSite")

    def test_pictures_and_videos_are_dropped(self):
        self.assertEqual(self.text("a [img]https://x/y.png[/img] b[previewyoutube=abc;full][/previewyoutube]"), "a b")
        self.assertEqual(self.text("a [img]never closed"), "a never closed")

    def test_table_cells_stay_apart(self):
        self.assertEqual(self.text("[table][tr][th]Gun[/th][th]Cost[/th][/tr][tr][td]KN-44[/td][td]1400[/td][/tr]"
                                   "[/table]"), "Gun Cost\nKN-44 1400")

    def test_other_brackets_are_text(self):
        for text in ("[ZM] Map", "[revamped edition]", "[b", "[", "[]", "a[1]", "[/ZM]", "[code red]", "[ {x}", "$5 (USD)",
                     "100%", "&&1"):
            self.assertEqual(self.text(text), text)

    def test_blank_space_is_tidied(self):
        self.assertEqual(self.text("\r\n \t a  \t b \r\n\r\n\r\n\r\n  c\x01\x7f  \n"), "a b\n\nc")
        for text in (None, "", "\n", "[b][/b]", "[hr][/hr]"):
            self.assertEqual(self.text(text), "")

    def test_nothing_reaches_the_games_own_markup(self):
        self.assertEqual(self.text("^1Red^7 and ^H\x7f^I\x7f^Bicon^ ^^5x"), "Red and HIBicon x")
        self.assertEqual(self.text("[{+activate}] $(ui.model)"), "[+activate}] $ui.model)")
        for text in ("[{", "[{{{", "[^{", "[^5{", "[\x01{", "[🧟{", "[[b]{", "[{" * 40, "$(((", "$^(", "$[b](",
                     "[" * 9 + "{" * 9, "[*]{", "^^HH", "^\x15H"):
            out = self.text(text)
            for bad in ("[{", "$(", "^"):
                self.assertNotIn(bad, out, text)

    def test_only_drawable_characters_stay(self):
        self.assertEqual(self.text("Ünï ♥\ufe0f 地図 🧟 z\u200bz"), "Ünï ♥ 地図 zz")
        for raw in (b"ok\xc3", b"ok\xe2\x99", b"o\xffk", b"\x80ok", b"ok\xf0\x9f\xa7", b"o\xc0\xafk", b"ok\xed\xa0\x80"):
            self.assertEqual(self.raw(raw, 64), b"ok")

    def test_random_text_is_always_safe(self):
        rng = random.Random(1)
        pieces = [b"[", b"{", b"$", b"(", b"^", b"H", b"5", b"]", b"[b]", b"[/b]", b"[*]", b"[img]", b"[/img]", b" ", b"\n",
                  b"\x15", "é".encode(), "🧟".encode(), b"\xe2", b"\x99", b"word"]
        for _ in range(20000):
            size = rng.randint(1, 60)
            out = self.raw(b"".join(rng.choices(pieces, k=rng.randint(0, 40))), size)
            self.assertLess(len(out), size)
            out.decode()
            self.assertNotRegex(out, rb"\[\{|\$\(|\^|[\x00-\x09\x0b-\x1f\xf0-\xff]")

    def test_hostile_text_is_quick(self):
        start = time.monotonic()
        for piece in ("[img]", "[b=", "[img][b=", "[/img", "[img][/img", "[[", "^"):
            self.raw(piece * (1000000 // len(piece)), 2501)
        self.assertLess(time.monotonic() - start, 20)

    def test_cut_text_ends_after_a_word(self):
        self.assertEqual(self.text("one two three four", 15), "one two...")
        self.assertEqual(self.text("one two", 8), "one two")
        self.assertEqual(self.text("x" * 50, 12), "x" * 8 + "...")

    def test_every_size_is_safe(self):
        text = "[h1]Ünï çödé[/h1]\n[list][*]日本語のマップ[*]🧟🧟🧟 end[/list]\n\n" * 3
        whole = self.raw(text, 4096)
        for size in range(1, len(whole) + 3):
            out = self.raw(text, size)
            self.assertLess(len(out), size)
            out.decode()  # raises if a character was split
            if size > len(whole):
                self.assertEqual(out, whole)


class Hooks(unittest.TestCase):
    def test_every_wrapped_function_has_a_hook(self):
        # The lifter renames a wrapped function to orig_g_<va>, so without its hook the game does not link.
        hooks = []
        for source in ("workshop_mac.c", "stream_sort.cpp"):
            with open(os.path.join(RUNTIME, source)) as f:
                hooks += re.findall(r'^(?:extern "C" )?SHIM_DEF\(g_([0-9a-f]+)\)', f.read(), re.M)
        wrapped = [int(va, 16) for va in engine_patches.WRAP_VAS]
        self.assertEqual(sorted(int(h, 16) for h in hooks), sorted(wrapped))
        with open(os.path.join(ROOT, "manifests", "bo3_manifest.json")) as f:
            self.assertLessEqual(set(wrapped), set(json.load(f)["functions"]))

    def test_hooks_with_a_stand_in_engine(self):
        extra = [] if sys.platform == "darwin" else ["-D_GNU_SOURCE", "-Dst_mtimespec=st_mtim"]
        with tempfile.TemporaryDirectory() as tmp:
            exe = os.path.join(tmp, "hooks")
            subprocess.run(["clang", "-g", "-O1", "-Wall", "-Wextra", "-Werror", "-fsanitize=undefined",
                            "-fno-sanitize-recover=all", "-I" + RUNTIME, *extra,
                            os.path.join(ROOT, "tests", "workshop", "hooks_test.c"),
                            os.path.join(RUNTIME, "workshop_mac.c"), os.path.join(RUNTIME, "workshop_text.c"),
                            "-o", exe], check=True)
            r = subprocess.run([exe, tmp], stderr=subprocess.PIPE, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


@unittest.skipUnless(sys.platform == "darwin", "needs ImageIO and Foundation")
class Media(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        lib = build(cls.tmp.name, "workshop_media.mm", "-std=c++20", "-fobjc-arc", "-mmacosx-version-min=13.0",
                    "-lc++", "-framework", "Foundation", "-framework", "CoreGraphics", "-framework", "ImageIO")
        cls.load, cls.read = lib.bo3_workshop_load_image, lib.bo3_workshop_read_description
        cls.load.restype = cls.read.restype = ctypes.c_void_p
        cls.free = ctypes.CDLL(None).free
        cls.free.argtypes = [ctypes.c_void_p]

    def image(self, data):
        path = os.path.join(self.tmp.name, "previewimage.png")
        with open(path, "wb") as f:
            f.write(data)
        w, h = ctypes.c_uint32(), ctypes.c_uint32()
        pixels = self.load(path.encode(), ctypes.byref(w), ctypes.byref(h))
        if not pixels:
            return None
        self.addCleanup(self.free, pixels)
        return w.value, h.value, ctypes.string_at(pixels, w.value * h.value * 4)

    def colors(self, pixels):
        return [tuple(pixels[i : i + 3]) for i in range(0, len(pixels), 4)]

    def description(self, data):
        path = os.path.join(self.tmp.name, "workshop.json")
        with open(path, "wb") as f:
            f.write(data)
        text = self.read(path.encode())
        if not text:
            return None
        self.addCleanup(self.free, text)
        return ctypes.string_at(text).decode()

    def test_rows_and_channels_are_in_order(self):
        w, h, px = self.image(png(2, 2, 2, [b"\xff\0\0" b"\0\xff\0", b"\0\0\xff" b"\x10\x20\x30"]))
        self.assertEqual((w, h), (2, 2))
        self.assertEqual(self.colors(px), [(0, 0, 255), (0, 255, 0), (255, 0, 0), (0x30, 0x20, 0x10)])

    def test_transparent_parts_are_black(self):
        _, _, px = self.image(png(2, 1, 6, [b"\xff\xff\xff\0" b"\xff\xff\xff\xff"]))
        self.assertEqual(self.colors(px), [(0, 0, 0), (255, 255, 255)])

    def test_sixteen_bit_and_grey_images(self):
        _, _, px = self.image(png(1, 1, 2, [b"\xff\xff\0\0\0\0"], depth=16))
        self.assertEqual(self.colors(px), [(0, 0, 255)])
        _, _, px = self.image(png(2, 1, 0, [b"\0\xff"]))
        self.assertEqual(self.colors(px), [(0, 0, 0), (255, 255, 255)])

    def test_huge_images_are_scaled_to_fit(self):
        w, h, px = self.image(png(8192, 16, 2, [b"\xff\0\0" * 8192] * 16))
        self.assertEqual((w, h, len(px)), (4096, 8, 4096 * 8 * 4))
        self.assertEqual(self.colors(px[2048 * 4 : 2049 * 4]), [(0, 0, 255)])

    def test_unreadable_images_are_refused(self):
        good = png(4, 4, 2, [b"\1\2\3" * 4] * 4)
        for data in (b"", b"not an image", good[:20], png(60000, 60000, 2, [])):
            self.assertIsNone(self.image(data))
        self.assertIsNone(self.load(b"/nonexistent.png", None, None))

    def test_descriptions(self):
        self.assertEqual(self.description(json.dumps({"Description": "é\r\n🧟" * 500}).encode()), "é\r\n🧟" * 500)
        self.assertEqual(self.description(json.dumps({"Description": ""}).encode()), "")
        for data in (b"", b"{", b"[]", b'{"Description": 5}', b'{"Title": "x"}'):
            self.assertIsNone(self.description(data))


if __name__ == "__main__":
    unittest.main()
