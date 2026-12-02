import ctypes
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
if sys.platform == "win32":
    import win_io
else:
    # These tests inspect INPUT records. Only the native lookup and send functions are mocked.
    with patch.object(ctypes, "WinDLL", create=True):
        import win_io


class KeyboardTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(win_io, "foreground", return_value=42))
        self.enterContext(patch.object(win_io, "window_thread", return_value=12))
        self.layout = self.enterContext(patch.object(win_io, "get_layout", return_value=9))
        self.map_key = self.enterContext(patch.object(win_io, "vk_to_scan"))
        self.enterContext(patch.object(win_io, "Clipboard"))
        self.sent = []

        def record(count, inputs, size):
            self.assertEqual(size, ctypes.sizeof(win_io.Input))
            for event in inputs[:count]:
                self.assertEqual(event.kind, 1)
                self.sent.append((event.key.vk, event.key.scan, event.key.flags))
            return count

        self.enterContext(patch.object(win_io, "send_input", side_effect=record))
        self.session = win_io.InputSession((0, 0, 640, 480))

    def key(self, vk, down):
        self.session.handle({"type": "key", "vk": vk, "down": down})

    def test_arrows_with_and_without_layout_prefix(self):
        for vk, scan in ((0x25, 0x4B), (0x26, 0x48), (0x27, 0x4D), (0x28, 0x50)):
            for prefix in (0, 0xE000):
                with self.subTest(vk=vk, prefix=prefix):
                    self.sent.clear()
                    self.map_key.return_value = prefix | scan
                    self.key(vk, True)
                    self.key(vk, True)  # autorepeat
                    self.key(vk, False)
                    self.key(vk, False)  # duplicate release
                    self.assertEqual(self.sent, [(0, scan, 0x09), (0, scan, 0x09), (0, scan, 0x0B)])
                    self.map_key.assert_called_with(vk, 4, 9)

    def test_keypad_digits_stay_unprefixed(self):
        for digit, scan in enumerate((0x52, 0x4F, 0x50, 0x51, 0x4B, 0x4C, 0x4D, 0x47, 0x48, 0x49)):
            with self.subTest(digit=digit):
                self.sent.clear()
                self.map_key.return_value = scan
                self.key(0x60 + digit, True)
                self.key(0x60 + digit, False)
                self.assertEqual(self.sent, [(0, scan, 0x08), (0, scan, 0x0A)])

    def test_dedicated_editing_keys_and_layout_extended_modifier(self):
        for vk, scan in ((0x24, 0x47), (0x23, 0x4F), (0x21, 0x49), (0x22, 0x51),
                         (0x2D, 0x52), (0x2E, 0x53), (0xA3, 0xE01D)):
            with self.subTest(vk=vk):
                self.sent.clear()
                self.map_key.return_value = scan
                self.key(vk, True)
                self.key(vk, False)
                self.assertEqual(self.sent, [(0, scan & 255, 0x09), (0, scan & 255, 0x0B)])

    def test_release_after_chord_preserves_each_key_identity(self):
        for modifier, scan in ((0x10, 0x2A), (0x11, 0x1D)):  # Shift, Control
            with self.subTest(modifier=modifier):
                self.sent.clear()
                self.map_key.side_effect = lambda vk, *_: {modifier: scan, 0x25: 0x4B}[vk]
                self.key(modifier, True)
                self.key(0x25, True)
                self.key(0x25, True)
                self.session.handle({"type": "release"})
                self.assertEqual(self.sent[:3], [(0, scan, 0x08), (0, 0x4B, 0x09), (0, 0x4B, 0x09)])
                self.assertCountEqual(self.sent[3:], [(0, scan, 0x0A), (0, 0x4B, 0x0B)])
                self.assertFalse(self.session.keys)

    def test_unmapped_and_e1_fallbacks_keep_virtual_key_input(self):
        for vk, mapped, expected_flags in ((0x25, 0, 0x01), (0x41, 0, 0), (0x13, 0xE11D, 0)):
            with self.subTest(vk=vk):
                self.sent.clear()
                self.map_key.return_value = mapped
                self.key(vk, True)
                self.key(vk, False)
                self.assertEqual(self.sent, [(vk, 0, expected_flags), (vk, 0, expected_flags | 2)])
