"""Authenticated session input and text clipboard for the interactive Windows desktop."""
import ctypes as C
from ctypes import wintypes as W
import math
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

CF_UNICODETEXT = 13
MAX_CLIPBOARD_BYTES = 1_048_576
BUTTONS = {"left": (2, 4), "right": (8, 16), "middle": (32, 64)}


def send(events):
    if events:
        buf = (Input * len(events))(*events)
        if send_input(len(buf), buf, C.sizeof(Input)) != len(buf):
            raise OSError("Windows no admite entrada en este escritorio o en una ventana con mayor elevación.")


def key_event(vk, down):
    flags = 0 if down else 2
    layout = get_layout(window_thread(foreground(), None))
    scan = vk_to_scan(vk, 4, layout)
    if scan and scan >> 8 != 0xE1:
        flags |= 8  # KEYEVENTF_SCANCODE
        if scan >> 8 == 0xE0:
            flags |= 1
        return Input(kind=1, key=Key(0, scan & 255, flags, 0, 0))
    return Input(kind=1, key=Key(vk, 0, flags, 0, 0))


def mouse_event(flags, x=0, y=0, data=0):
    return Input(kind=0, mouse=Mouse(x, y, data & 0xffffffff, flags, 0, 0))


def normalized(value):
    if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 1:
        raise ValueError("Coordenada normalizada no válida.")
    return value


def abs_point(nx, ny, rect):
    old_context = set_dpi(-4)
    try:
        virtual_x, virtual_y, width, height = (get_metric(i) for i in (76, 77, 78, 79))
    finally:
        if old_context:
            set_dpi(old_context)
    if width < 1 or height < 1:
        raise RuntimeError("El escritorio virtual de Windows no tiene superficie activa.")
    left, top, displayed_width, displayed_height = rect
    x = left + round(nx * (displayed_width - 1)) - virtual_x
    y = top + round(ny * (displayed_height - 1)) - virtual_y
    # The midpoint of the pixel's interval avoids the one-pixel floor error at large scales.
    return (max(0, min(65535, ((2*x + 1) * 32768) // width)),
            max(0, min(65535, ((2*y + 1) * 32768) // height)))


def checked_text(value):
    if not isinstance(value, str) or "\0" in value or len(value.encode("utf-8")) > MAX_CLIPBOARD_BYTES:
        raise ValueError("Texto no válido o superior a 1 MiB.")
    return value


class Clipboard:
    def __init__(self):
        self.last = clip_sequence()
        self.mutex = threading.Lock()

    def poll(self):
        with self.mutex:
            changed = clip_sequence()
            if not changed or changed == self.last or not clip_open(None):
                return None
            try:
                if not clip_available(CF_UNICODETEXT):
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
        with self.mutex:
            # SetClipboardData needs a real owner window after EmptyClipboard.
            owner = new_window(0, "STATIC", "Pulse", 0, 0, 0, 0, 0, -3, None, None, None)
            if not owner:
                raise C.WinError(C.get_last_error())
            handle = alloc(2, len(raw))  # GMEM_MOVEABLE
            opened = False
            try:
                if not handle:
                    raise MemoryError("Windows no ha reservado el texto para el portapapeles.")
                ptr = lock_memory(handle)
                if not ptr:
                    raise C.WinError(C.get_last_error())
                try:
                    C.memmove(ptr, raw, len(raw))
                finally:
                    unlock_memory(handle)
                deadline = time.monotonic() + .25
                while not clip_open(owner):
                    if time.monotonic() >= deadline:
                        raise OSError("Otra aplicación mantiene ocupado el portapapeles de Windows.")
                    time.sleep(.005)
                opened = True
                if not clip_clear() or not clip_set(CF_UNICODETEXT, handle):
                    raise C.WinError(C.get_last_error())
                handle = None  # Windows owns it now.
                self.last = clip_sequence()
            finally:
                if opened:
                    clip_close()
                if handle:
                    free_memory(handle)
                destroy_window(owner)


class InputSession:
    def __init__(self, rect):
        if len(rect) != 4 or min(rect[2:]) <= 0:
            raise ValueError("Rectángulo de captura no válido.")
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
                raise ValueError("Tecla virtual no válida.")
            if down or vk in self.keys:
                send([key_event(vk, down)])
                (self.keys.add if down else self.keys.discard)(vk)
        elif kind == "text":
            text = checked_text(msg["text"])
            if len(text) > 4096:
                raise ValueError("Para texto mayor de 4096 caracteres usa el portapapeles.")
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
                raise ValueError("Botón de ratón no válido.")
            if down or name in self.buttons:
                send([mouse_event(BUTTONS[name][0 if down else 1])])
                (self.buttons.add if down else self.buttons.discard)(name)
        elif kind == "scroll":
            dx, dy = msg.get("dx", 0), msg.get("dy", 0)
            if any(type(n) is not int or abs(n) > 12000 for n in (dx, dy)):
                raise ValueError("Desplazamiento de rueda no válido.")
            send([mouse_event(flag, data=delta) for flag, delta in ((0x800, dy), (0x1000, dx)) if delta])
        elif kind == "clip":
            self.clipboard.put(msg["text"])
        elif kind == "release":
            self.close()
        else:
            raise ValueError("Tipo de entrada desconocido.")

    def close(self):
        events = [key_event(vk, False) for vk in self.keys]
        events.extend(mouse_event(BUTTONS[name][1]) for name in self.buttons)
        try:
            send(events)
        finally:
            self.keys.clear()
            self.buttons.clear()
