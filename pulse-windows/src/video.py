"""Windows desktop capture. Returns a low-latency H.264 Annex B stream inside MPEG-TS."""

from collections import deque
import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import threading
import time


_HIDDEN = getattr(subprocess, "CREATE_NO_WINDOW", 0)
PROFILES = {"retina": (2560, 1600), "panel": (2560, 1664), "4k": (3840, 2160),
            "desktop": None, "match": None}
MATCH_LIMITS = {"min_width": 320, "min_height": 200, "max_width": 4096, "max_height": 4096,
                "max_pixels": 8294400, "alignment": 2, "fps": 60}


def match_size(width, height):
    limits = MATCH_LIMITS
    if (type(width) is not int or type(height) is not int
            or not limits["min_width"] <= width <= limits["max_width"]
            or not limits["min_height"] <= height <= limits["max_height"]
            or width % limits["alignment"] or height % limits["alignment"]
            or width * height > limits["max_pixels"]):
        raise ValueError("Unsupported match dimensions. Check capabilities and send even values for width and height.")
    return width, height


def capabilities():
    limits = dict(MATCH_LIMITS, modes=None)
    try:
        probe = subprocess.run([_display_helper(), "list-modes"], stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=3, check=True, creationflags=_HIDDEN)
        modes = json.loads(probe.stdout)
        if isinstance(modes, list):
            advertised = set()
            for mode in modes:
                if isinstance(mode, dict):
                    try:
                        advertised.add(match_size(mode.get("width"), mode.get("height")))
                    except ValueError:
                        continue
            limits["modes"] = [{"width": w, "height": h} for w, h in sorted(advertised)]
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        pass  # Limits remain available even when no current display can enumerate its timings.
    limits["modes_known"] = limits["modes"] is not None
    return {"op": "capabilities", "profiles": list(PROFILES), "match": limits, "local_cursor": True}


def _app_dirs():
    paths = [Path(__file__).resolve().parent, Path(sys.executable).resolve().parent]
    bundled = getattr(sys, "_MEIPASS", None)
    if bundled:
        paths.insert(0, Path(bundled))
    return paths


def find_ffmpeg():
    for base in _app_dirs():
        for path in (base / "ffmpeg.exe", base / "bin" / "ffmpeg.exe"):
            if path.is_file():
                return str(path)
    binary = shutil.which("ffmpeg.exe")
    if binary:
        return binary
    packages = Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft/WinGet/Packages"
    known = sorted(packages.glob("Gyan.FFmpeg*/ffmpeg*/bin/ffmpeg.exe"))
    if known:
        return str(known[-1])
    raise RuntimeError("Install FFmpeg on Windows with 'winget install -e --id Gyan.FFmpeg'.")


def _display_helper():
    for path in _app_dirs():
        helper = path / "PulseDisplay.exe"
        if helper.is_file():
            return str(helper)
    raise RuntimeError("PulseDisplay.exe is missing from the Pulse installation.")


def _keep_errors(pipe, errors, lost):
    try:
        for line in iter(pipe.readline, b""):
            message = line.decode("utf-8", "replace").strip()
            errors.append(message)
            lower = message.lower()
            if "887a0026" in lower or "output parameters changed" in lower or "dda releaseframe failed" in lower:
                lost.set()
    finally:
        pipe.close()


def _initial_read(read, timeout):
    """Some drivers can stall before a desktop surface becomes available."""
    result = queue.Queue(maxsize=1)

    def fetch():
        try:
            result.put(read())
        except Exception as exc:
            result.put(exc)

    threading.Thread(target=fetch, daemon=True).start()
    try:
        value = result.get(timeout=timeout)
    except queue.Empty:
        raise RuntimeError("Timed out waiting for Windows to return desktop capture data.") from None
    if isinstance(value, Exception):
        raise value
    return value


def _child(args, **opts):
    return subprocess.Popen(args, creationflags=_HIDDEN, stderr=subprocess.PIPE, stdout=subprocess.PIPE, **opts)


class VideoSession:
    """One authenticated client per instance. Enter the context before reading.

    rect is (left, top, width, height) in physical desktop pixels. info exposes the
    actual capture size, source refresh, requested profile and any RDP fallback.
    close() can be called from the thread that handles disconnects to unblock read().
    """

    def __init__(self, profile="retina", bitrate_mbps=40, *, width=None, height=None, local_cursor=False):
        if not isinstance(profile, str) or profile not in PROFILES:
            raise ValueError("Unknown video profile.")
        if isinstance(bitrate_mbps, bool) or not isinstance(bitrate_mbps, int) or not 4 <= bitrate_mbps <= 90:
            raise ValueError("Video bitrate must be between 4 and 90 Mb/s.")
        self.profile = profile
        self.local_cursor = local_cursor is True
        self.requested_size = match_size(width, height) if profile == "match" else PROFILES[profile]
        self.bitrate = bitrate_mbps
        self.info = {}
        self.rect = None
        self._display = None
        self._encoder = None
        self._errors = deque(maxlen=8)
        self._lost = threading.Event()
        self._drain = None
        self._backend = None
        self._last_recovery = float("-inf")
        self._first = b""
        self._closed = threading.Event()
        self._close_lock = threading.RLock()
        self._opening = False

    def __enter__(self):
        return self.open()

    def open(self):
        with self._close_lock:
            return self._open()

    def _open(self):
        if self._opening or self._closed.is_set():
            raise RuntimeError("This video session has already been opened or closed.")
        self._opening = True
        try:
            ffmpeg = find_ffmpeg()
            command = [_display_helper(), self.profile]
            if self.profile == "match":
                command.extend(str(n) for n in self.requested_size)
            self._display = _child(command, stdin=subprocess.PIPE)
            line = _initial_read(self._display.stdout.readline, 30)
            if not line:
                details = self._display.stderr.read().decode("utf-8", "replace").strip()
                raise RuntimeError(details or "Pulse could not prepare the Windows display.")
            display = json.loads(line)
            if self.profile == "match":
                self._check_match_mode(display)
            self.rect = display["x"], display["y"], display["width"], display["height"]
            self.info = dict(display, fps=60, profile=self.profile, bitrate_mbps=self.bitrate,
                             codec="h264", container="mpegts", backend="",
                             native_match=self.requested_size in (None, self.rect[2:]))
            if self.profile == "match":
                self.info["requested_width"], self.info["requested_height"] = self.requested_size
            if self.local_cursor:
                self.info["local_cursor"] = True
            if display["rdp"] and self.profile != "desktop":
                self.info["notice"] = ("Windows App (RDP) controls this session. Pulse is streaming the current desktop. "
                                       "To use the Retina display at 60 Hz, open Pulse on the PC console "
                                       "and connect Echo directly.")
            backends = ["dxgi", "dxgi-copy", "gdi"] if display["adapter"] >= 0 else ["gdi"]
            failures = []
            for backend in backends:
                try:
                    if failures and self.info.get("target_id"):
                        self._refresh_output()
                    output = self.info["adapter"], self.info["output"]
                    self._start_encoder(ffmpeg, backend)
                    if self.profile == "match":
                        self._refresh_output()
                        if backend.startswith("dxgi") and output != (self.info["adapter"], self.info["output"]):
                            raise RuntimeError("Windows changed the DXGI output index as capture started.")
                except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
                    failures.append(f"{backend}: {exc}")
                    self._stop_encoder()
                    continue
                self.info["backend"] = backend + "/nvenc"
                self._backend = backend
                return self
            raise RuntimeError("Capture could not start. " + " | ".join(failures))
        except BaseException:
            self.close()
            raise

    def _check_match_mode(self, display):
        if display.get("rdp") is not False:
            raise RuntimeError("The match profile requires a local Windows console session.")
        if (display.get("virtual_display") is not True or display.get("refresh") != MATCH_LIMITS["fps"]
                or (display.get("width"), display.get("height")) != self.requested_size
                or (display.get("x"), display.get("y")) != (0, 0)):
            raise RuntimeError("Windows could not activate the virtual display at the requested resolution and 60 Hz.")

    def _start_encoder(self, ffmpeg, backend):
        x, y, w, h = self.rect
        # AVC 4:2:0 requires even dimensions. A one-pixel crop is only needed for unusual RDP sizes.
        width, height = w & ~1, h & ~1
        if min(width, height) < 2:
            raise RuntimeError("The display has no valid capture area.")
        args = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error"]
        draw_mouse = int(not self.local_cursor)
        if backend.startswith("dxgi"):
            # NVENC's packed RGB input uses BT.601 coefficients. H.273 code 6
            # carries those coefficients and is recognized by older macOS clients.
            matrix_name, matrix_code = "smpte170m", 6
            # A virtual output may live on a different adapter from NVENC.
            # Preserve DXGI as the capture source in that case and transfer BGRA via RAM.
            transfer = ",hwdownload,format=bgra" if backend == "dxgi-copy" else ""
            graph = (f"ddagrab=output_idx={self.info['output']}:framerate=60:output_fmt=8bit"
                     f":draw_mouse={draw_mouse}:dup_frames=1:video_size={width}x{height}{transfer}[screen]")
            args += ["-init_hw_device", f"d3d11va=pulse:{self.info['adapter']}",
                     "-filter_hw_device", "pulse", "-filter_complex", graph, "-map", "[screen]"]
        else:
            matrix_name, matrix_code = "bt709", 1
            args += ["-f", "gdigrab", "-framerate", "60", "-draw_mouse", str(draw_mouse),
                     "-offset_x", str(x), "-offset_y", str(y), "-video_size", f"{width}x{height}",
                     "-i", "desktop", "-map", "0:v:0",
                     "-vf", "scale=in_range=pc:out_range=tv:out_color_matrix=bt709,format=yuv420p"]
        # The GDI bitmap decoder can leave frame color properties unspecified.
        # Set the H.264 SPS explicitly for both SDR paths before repeating headers.
        headers = ("h264_metadata=video_full_range_flag=0:colour_primaries=1:"
                   f"transfer_characteristics=13:matrix_coefficients={matrix_code},dump_extra=freq=keyframe")
        args += ["-an", "-c:v", "h264_nvenc", "-profile:v", "high", "-preset", "p2", "-tune", "ull",
                 "-rc", "cbr", "-b:v", f"{self.bitrate}M", "-maxrate", f"{self.bitrate}M",
                 "-bufsize", f"{self.bitrate * 50}k", "-bf", "0", "-g", "60", "-zerolatency", "1",
                 "-rc-lookahead", "0", "-delay", "0", "-forced-idr", "1",
                 "-force_key_frames", "expr:gte(t,n_forced*1)", "-no-scenecut", "1",
                 "-color_range", "tv", "-colorspace", matrix_name, "-color_primaries", "bt709",
                 "-color_trc", "iec61966-2-1", "-r", "60", "-fps_mode", "cfr", "-bsf:v", headers,
                 "-mpegts_flags", "resend_headers", "-muxdelay", "0", "-muxpreload", "0",
                 "-flush_packets", "1", "-f", "mpegts", "pipe:1"]
        proc = _child(args, stdin=subprocess.DEVNULL)
        self._encoder = proc
        errors = deque(maxlen=8)
        self._errors = errors
        self._lost = threading.Event()
        drain = threading.Thread(target=_keep_errors, args=(proc.stderr, errors, self._lost), daemon=True)
        self._drain = drain
        drain.start()
        initial = _initial_read(lambda: proc.stdout.read1(16384), 8)
        if not initial or initial[0] != 0x47:
            drain.join(0.2)
            raise RuntimeError(" ".join(errors) or "The encoder did not produce an MPEG-TS stream.")
        self._first = initial
        self.rect = x, y, width, height
        self.info.update(width=width, height=height)

    def read(self, n=16384):
        proc = self._encoder
        if self._closed.is_set() or proc is None:
            return b""
        if n < 1:
            raise ValueError("Invalid read size.")
        if self._first:
            prefix, self._first = self._first[:n], self._first[n:]
            return prefix
        try:
            chunk = proc.stdout.read1(n)
        except (OSError, ValueError):
            if self._closed.is_set():
                return b""
            raise
        if not chunk and not self._closed.is_set():
            if self._drain:
                self._drain.join(0.25)
            if (self._backend in ("dxgi", "dxgi-copy") and self._lost.is_set() and self.info.get("target_id")
                    and time.monotonic() - self._last_recovery > 5):
                self._recover_output()
                return self.read(n)
            raise RuntimeError("Screen capture stopped. " + " ".join(self._errors))
        return chunk

    def _refresh_output(self):
        mode = "probe-retina" if self.info["virtual_display"] else "probe-desktop"
        probe = subprocess.run([_display_helper(), mode], stdin=subprocess.DEVNULL, capture_output=True,
                               timeout=4, creationflags=_HIDDEN)
        if probe.returncode:
            raise RuntimeError("The captured display is no longer active.")
        actual = json.loads(probe.stdout)
        if self.profile == "match":
            self._check_match_mode(actual)
        if (self.info["target_id"].casefold() != actual.get("target_id", "").casefold()
                or any(self.info[k] != actual[k] for k in ("x", "y", "refresh", "rdp"))
                or self.rect[2:] != (actual["width"] & ~1, actual["height"] & ~1)):
            raise RuntimeError("The display or its mode changed. Reconnect Echo.")
        self.info.update({k: actual[k] for k in ("adapter", "output", "adapter_name", "device_name") if k in actual})

    def _recover_output(self):
        # DuplicateOutput becomes invalid after WM_DISPLAYCHANGE. Recreate it only for
        # the same physical target and input coordinate space negotiated with Echo.
        last = ""
        self._last_recovery = time.monotonic()
        for delay in (0.12, 0.35, 0.7):
            if self._closed.wait(delay):
                return
            with self._close_lock:
                if self._closed.is_set():
                    return
                self._stop_encoder()
                try:
                    self._refresh_output()
                    self._start_encoder(find_ffmpeg(), self._backend)
                    self._refresh_output()
                    return
                except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
                    last = str(exc)
        raise RuntimeError("DXGI lost access to the desktop and could not reopen the same output. " + last)

    def _stop_encoder(self):
        proc = self._encoder
        if proc is not None:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            proc.stdout.close()
            self._encoder = None

    def close(self):
        with self._close_lock:
            self._closed.set()
            try:
                self._stop_encoder()
            finally:
                display = self._display
                if display is not None:
                    # Graceful EOF lets the helper restore the console topology and mode.
                    display.stdin.close()
                    # Caller awaits close on its worker thread before releasing the active session.
                    display.wait()
                    display.stdout.close()
                    display.stderr.close()
                    self._display = None

    def __exit__(self, *_):
        self.close()
