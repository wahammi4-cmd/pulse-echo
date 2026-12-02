"""Authenticated interactive input and native text and file clipboards."""
import ctypes as C
from ctypes import wintypes as W
import math
import os
import struct
import threading
import time


user = C.WinDLL("user32", use_last_error=True)
kernel = C.WinDLL("kernel32", use_last_error=True)
ULONG_PTR = C.c_size_t


class Mouse(C.Structure):
    _fields_ = [("dx", W.LONG), ("dy", W.LONG), ("data", W.DWORD),
                ("flags", W.DWORD), ("time", W.DWORD), ("extra", ULONG_PTR)]


class Key(C.Structure):
    _fields_ = [("vk", W.WORD), ("scan", W.WORD), ("flags", W.DWORD),
                ("time", W.DWORD), ("extra", ULONG_PTR)]


class Payload(C.Union):
    _fields_ = [("mouse", Mouse), ("key", Key)]


class Input(C.Structure):
    _anonymous_ = ("payload",)
    _fields_ = [("kind", W.DWORD), ("payload", Payload)]


def api(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.restype = result
    fn.argtypes = args
    return fn


class _CursorInfo(C.Structure):
    _fields_ = [("size", W.DWORD), ("flags", W.DWORD), ("cursor", W.HANDLE),
                ("screen_point", W.POINT)]


get_cursor_info = api(user, "GetCursorInfo", W.BOOL, C.POINTER(_CursorInfo))
load_cursor = api(user, "LoadCursorW", W.HANDLE, W.HINSTANCE, C.c_void_p)


class CursorShape:
    """Sample visibility and standard pointer shape for an authenticated client."""

    def __init__(self):
        shapes = {32513: "text", 32515: "crosshair", 32644: "resize_h",
                  32645: "resize_v", 32648: "forbidden", 32649: "hand"}
        self.shapes = {}
        for resource, shape in shapes.items():
            handle = load_cursor(None, resource)
            if handle:
                self.shapes[handle] = shape

    def read(self):
        info = _CursorInfo()
        info.size = C.sizeof(info)
        if not get_cursor_info(C.byref(info)):
            return None
        showing = bool(info.flags & 1) and not bool(info.flags & 2)
        return self.shapes.get(info.cursor, "arrow"), showing


send_input = api(user, "SendInput", W.UINT, W.UINT, C.POINTER(Input), C.c_int)
get_metric = api(user, "GetSystemMetrics", C.c_int, C.c_int)
set_dpi = api(user, "SetThreadDpiAwarenessContext", W.HANDLE, W.HANDLE)
foreground = api(user, "GetForegroundWindow", W.HWND)
window_thread = api(user, "GetWindowThreadProcessId", W.DWORD, W.HWND, C.POINTER(W.DWORD))
get_layout = api(user, "GetKeyboardLayout", W.HANDLE, W.DWORD)
vk_to_scan = api(user, "MapVirtualKeyExW", W.UINT, W.UINT, W.UINT, W.HANDLE)
clip_sequence = api(user, "GetClipboardSequenceNumber", W.DWORD)
clip_open = api(user, "OpenClipboard", W.BOOL, W.HWND)
clip_close = api(user, "CloseClipboard", W.BOOL)
clip_clear = api(user, "EmptyClipboard", W.BOOL)
clip_available = api(user, "IsClipboardFormatAvailable", W.BOOL, W.UINT)
clip_set = api(user, "SetClipboardData", W.HANDLE, W.UINT, W.HANDLE)
clip_get = api(user, "GetClipboardData", W.HANDLE, W.UINT)
new_window = api(user, "CreateWindowExW", W.HWND, W.DWORD, W.LPCWSTR, W.LPCWSTR,
                 W.DWORD, C.c_int, C.c_int, C.c_int, C.c_int, W.HWND,
                 W.HMENU, W.HINSTANCE, W.LPVOID)
destroy_window = api(user, "DestroyWindow", W.BOOL, W.HWND)
alloc = api(kernel, "GlobalAlloc", W.HGLOBAL, W.UINT, C.c_size_t)
size_of = api(kernel, "GlobalSize", C.c_size_t, W.HGLOBAL)
lock_memory = api(kernel, "GlobalLock", W.LPVOID, W.HGLOBAL)
unlock_memory = api(kernel, "GlobalUnlock", W.BOOL, W.HGLOBAL)
free_memory = api(kernel, "GlobalFree", W.HGLOBAL, W.HGLOBAL)
register_clip_format = api(user, "RegisterClipboardFormatW", W.UINT, W.LPCWSTR)
query_drop = api(C.WinDLL("shell32", use_last_error=True), "DragQueryFileW", W.UINT,
                 W.HANDLE, W.UINT, W.LPWSTR, W.UINT)
get_drive_type = api(kernel, "GetDriveTypeW", W.UINT, W.LPCWSTR)
open_win_file = api(kernel, "CreateFileW", W.HANDLE, W.LPCWSTR, W.DWORD, W.DWORD, W.LPVOID,
                    W.DWORD, W.DWORD, W.HANDLE)
get_file_type = api(kernel, "GetFileType", W.DWORD, W.HANDLE)
get_file_info = api(kernel, "GetFileInformationByHandleEx", W.BOOL, W.HANDLE, C.c_int, W.LPVOID, W.DWORD)
final_path = api(kernel, "GetFinalPathNameByHandleW", W.DWORD, W.HANDLE, W.LPWSTR, W.DWORD, W.DWORD)
close_handle = api(kernel, "CloseHandle", W.BOOL, W.HANDLE)

CF_UNICODETEXT = 13
CF_HDROP = 15
MAX_CLIPBOARD_BYTES = 1_048_576
BUTTONS = {"left": (2, 4), "right": (8, 16), "middle": (32, 64)}
# The dedicated navigation cluster shares its low scan codes with the keypad.
DEDICATED_NAVIGATION = frozenset({
    0x21, 0x22, 0x23, 0x24,  # Page Up, Page Down, End, Home
    0x25, 0x26, 0x27, 0x28,  # Left, Up, Right, Down
    0x2D, 0x2E,              # Insert, Delete
})
KEYEVENTF_EXTENDEDKEY = 0x01
KEYEVENTF_KEYUP = 0x02
KEYEVENTF_SCANCODE = 0x08


def send(events):
    if events:
        buf = (Input * len(events))(*events)
        if send_input(len(buf), buf, C.sizeof(Input)) != len(buf):
            raise OSError("Windows blocked input to this desktop or to a window running with higher privileges.")


def key_event(vk, down):
    flags = 0 if down else KEYEVENTF_KEYUP
    layout = get_layout(window_thread(foreground(), None))
    scan = vk_to_scan(vk, 4, layout)
    # Some layouts return 004B for both Left and Num4. Preserve which key
    # Echo requested even when MapVirtualKeyExW omits the E0 prefix.
    if vk in DEDICATED_NAVIGATION or scan >> 8 == 0xE0:
        flags |= KEYEVENTF_EXTENDEDKEY
    if scan and scan >> 8 != 0xE1:
        flags |= KEYEVENTF_SCANCODE
        return Input(kind=1, key=Key(0, scan & 255, flags, 0, 0))
    return Input(kind=1, key=Key(vk, 0, flags, 0, 0))


def mouse_event(flags, x=0, y=0, data=0):
    return Input(kind=0, mouse=Mouse(x, y, data & 0xffffffff, flags, 0, 0))


def normalized(value):
    if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 1:
        raise ValueError("Invalid normalized coordinate.")
    return value


def abs_point(nx, ny, rect):
    old_context = set_dpi(-4)
    try:
        virtual_x, virtual_y, width, height = (get_metric(i) for i in (76, 77, 78, 79))
    finally:
        if old_context:
            set_dpi(old_context)
    if width < 1 or height < 1:
        raise RuntimeError("The Windows virtual desktop has no active display area.")
    left, top, displayed_width, displayed_height = rect
    x = left + round(nx * (displayed_width - 1)) - virtual_x
    y = top + round(ny * (displayed_height - 1)) - virtual_y
    # The midpoint of the pixel's interval avoids the one-pixel floor error at large scales.
    return (max(0, min(65535, ((2*x + 1) * 32768) // width)),
            max(0, min(65535, ((2*y + 1) * 32768) // height)))


def checked_text(value):
    if not isinstance(value, str) or "\0" in value or len(value.encode("utf-8")) > MAX_CLIPBOARD_BYTES:
        raise ValueError("Text is invalid or exceeds 1 MiB.")
    return value


def is_local_drive(path):
    drive = path.drive
    return (len(drive) == 2 and drive[0] in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
            and drive[1] == ":" and get_drive_type(path.anchor) in (2, 3, 5, 6))


def open_selected_file(path):
    """Verify the opened object and final local path before any bytes are read."""
    import msvcrt
    from file_clipboard import native, TransferError
    expected = native(path)
    # OPEN_EXISTING, FILE_SHARE_READ, OPEN_REPARSE_POINT and SEQUENTIAL_SCAN.
    handle = open_win_file(expected, 0x80000000, 1, None, 3, 0x00200000 | 0x08000000, None)
    if handle == C.c_void_p(-1).value:
        raise C.WinError(C.get_last_error())
    try:
        tag = (W.DWORD * 2)()  # FILE_ATTRIBUTE_TAG_INFO
        if (get_file_type(handle) != 1 or not get_file_info(handle, 9, tag, C.sizeof(tag))
                or tag[0] & (0x400 | 0x10)):
            raise TransferError("Only regular local files can be copied.")
        length = final_path(handle, None, 0, 0)
        if not 0 < length <= 32768:
            raise TransferError("The selected file's location could not be verified.")
        buf = C.create_unicode_buffer(length)
        if not 0 < final_path(handle, buf, length, 0) < length or os.path.normcase(buf.value) != os.path.normcase(expected):
            raise TransferError("The selected file's location changed.")
        fd = msvcrt.open_osfhandle(handle, os.O_RDONLY | os.O_BINARY)
        handle = None  # The descriptor now owns the Windows handle.
        return os.fdopen(fd, "rb", buffering=0)
    finally:
        if handle is not None:
            close_handle(handle)


def clipboard_memory(data):
    handle = alloc(2, len(data))  # GMEM_MOVEABLE
    if not handle:
        raise MemoryError("Windows could not allocate clipboard memory.")
    ptr = lock_memory(handle)
    if not ptr:
        free_memory(handle)
        raise C.WinError(C.get_last_error())
    try:
        C.memmove(ptr, data, len(data))
    finally:
        unlock_memory(handle)
    return handle


class Clipboard:
    def __init__(self):
        self.last = clip_sequence()
        self.mutex = threading.Lock()
        self.file_marker = None
        self.drop_effect = None

    sequence = staticmethod(clip_sequence)

    def _file_formats(self):
        if self.file_marker is None:
            marker = register_clip_format("Pulse and Echo File Clipboard v1")
            effect = register_clip_format("Preferred DropEffect")
            if not marker or not effect:
                raise C.WinError(C.get_last_error())
            self.file_marker, self.drop_effect = marker, effect

    @staticmethod
    def _drop_paths():
        from file_clipboard import MAX_ENTRIES
        handle = clip_get(CF_HDROP)
        count = query_drop(handle, 0xffffffff, None, 0) if handle else 0
        if not 0 < count <= MAX_ENTRIES:
            raise ValueError("Invalid file selection.")
        paths = []
        for index in range(count):
            length = query_drop(handle, index, None, 0)
            if not 0 < length <= 32767:
                raise ValueError("Invalid clipboard file path.")
            buf = C.create_unicode_buffer(length + 1)
            if query_drop(handle, index, buf, length + 1) != length:
                raise ValueError("The clipboard file selection changed.")
            paths.append(buf.value)
        return paths

    def file_selection(self, previous, read_marked_paths=False):
        with self.mutex:
            sequence = clip_sequence()
            if not previous or not sequence or sequence == previous or not clip_open(None):
                return previous, None, False
            try:
                sequence = clip_sequence()
                if not sequence or sequence == previous:
                    return previous, None, False
                self._file_formats()
                if not clip_available(CF_HDROP):
                    return sequence, None, False
                if clip_available(self.file_marker):
                    return sequence, self._drop_paths() if read_marked_paths else None, True
                return sequence, self._drop_paths(), False
            finally:
                clip_close()

    def poll(self):
        with self.mutex:
            changed = clip_sequence()
            if not changed or changed == self.last or not clip_open(None):
                return None
            try:
                if clip_available(CF_HDROP) or not clip_available(CF_UNICODETEXT):
                    self.last = clip_sequence()
                    return None
                handle = clip_get(CF_UNICODETEXT)
                count = size_of(handle) if handle else 0
                if not count or count > 2 * MAX_CLIPBOARD_BYTES + 2:
                    self.last = clip_sequence()
                    return None
                ptr = lock_memory(handle)
                if not ptr:
                    return None
                try:
                    # Windows clipboard owns the buffer and may align its allocation.
                    data = C.string_at(ptr, count & ~1)
                    text = data.decode("utf-16-le", "replace").split("\0", 1)[0]
                finally:
                    unlock_memory(handle)
                self.last = clip_sequence()
                return text if len(text.encode("utf-8")) <= MAX_CLIPBOARD_BYTES else None
            finally:
                clip_close()

    def put(self, text):
        raw = (checked_text(text) + "\0").encode("utf-16-le")
        self._publish([(CF_UNICODETEXT, raw)])

    def put_files(self, paths, expected, *, allowed=None):
        self._file_formats()
        # DROPFILES at offset 0 followed by a double-NUL-terminated list of UTF-16 paths.
        names = ("\0".join(map(str, paths)) + "\0\0").encode("utf-16-le")
        drop = struct.pack("<IiiII", 20, 0, 0, 0, 1) + names
        return self._publish([(self.file_marker, b"\x01"), (self.drop_effect, struct.pack("<I", 1)),
                              (CF_HDROP, drop)], expected, allowed)

    def _publish(self, formats, expected=None, allowed=None):
        with self.mutex:
            # SetClipboardData needs a real owner window after EmptyClipboard.
            owner = new_window(0, "STATIC", "Pulse", 0, 0, 0, 0, 0, -3, None, None, None)
            if not owner:
                raise C.WinError(C.get_last_error())
            handles = {}
            opened = False
            try:
                for fmt, data in formats:
                    handles[fmt] = clipboard_memory(data)
                deadline = time.monotonic() + .25
                while not clip_open(owner):
                    if time.monotonic() >= deadline:
                        raise OSError("Another app is using the Windows clipboard.")
                    time.sleep(.005)
                opened = True
                if (allowed is not None and not allowed()) or (expected is not None and clip_sequence() != expected):
                    return False
                if not clip_clear():
                    raise C.WinError(C.get_last_error())
                for fmt, _ in formats:
                    if not clip_set(fmt, handles[fmt]):
                        error = C.get_last_error()
                        clip_clear()
                        raise C.WinError(error)
                    del handles[fmt]  # Windows owns it now.
                self.last = clip_sequence()
                return True
            finally:
                if opened:
                    clip_close()
                for handle in handles.values():
                    free_memory(handle)
                destroy_window(owner)


class InputSession:
    def __init__(self, rect):
        if len(rect) != 4 or min(rect[2:]) <= 0:
            raise ValueError("Invalid capture rectangle.")
        self.rect = tuple(rect)
        self.keys = set()
        self.buttons = set()
        self.clipboard = Clipboard()

    def poll_clipboard(self):
        return self.clipboard.poll()

    def handle(self, msg):
        kind = msg.get("type")
        if kind == "key":
            vk, down = msg["vk"], msg["down"]
            if type(vk) is not int or not 1 <= vk <= 254 or type(down) is not bool:
                raise ValueError("Invalid virtual-key code.")
            if down or vk in self.keys:
                send([key_event(vk, down)])
                (self.keys.add if down else self.keys.discard)(vk)
        elif kind == "text":
            text = checked_text(msg["text"])
            if len(text) > 4096:
                raise ValueError("Use the clipboard for text longer than 4,096 characters.")
            encoded = text.encode("utf-16-le")
            events = []
            for i in range(0, len(encoded), 2):
                unit = encoded[i] | encoded[i + 1] << 8
                events.extend((Input(kind=1, key=Key(0, unit, 4, 0, 0)),
                               Input(kind=1, key=Key(0, unit, 6, 0, 0))))
            send(events)
        elif kind == "pointer":
            x, y = abs_point(normalized(msg["x"]), normalized(msg["y"]), self.rect)
            send([mouse_event(0xC001, x, y)])
        elif kind == "button":
            name, down = msg["button"], msg["down"]
            if name not in BUTTONS or type(down) is not bool:
                raise ValueError("Invalid mouse button.")
            if down or name in self.buttons:
                send([mouse_event(BUTTONS[name][0 if down else 1])])
                (self.buttons.add if down else self.buttons.discard)(name)
        elif kind == "scroll":
            dx, dy = msg.get("dx", 0), msg.get("dy", 0)
            if any(type(n) is not int or abs(n) > 12000 for n in (dx, dy)):
                raise ValueError("Invalid scroll wheel delta.")
            send([mouse_event(flag, data=delta) for flag, delta in ((0x800, dy), (0x1000, dx)) if delta])
        elif kind == "clip":
            self.clipboard.put(msg["text"])
        elif kind == "release":
            self.close()
        else:
            raise ValueError("Unknown input type.")

    def close(self):
        events = [key_event(vk, False) for vk in self.keys]
        events.extend(mouse_event(BUTTONS[name][1]) for name in self.buttons)
        try:
            send(events)
        finally:
            self.keys.clear()
            self.buttons.clear()
