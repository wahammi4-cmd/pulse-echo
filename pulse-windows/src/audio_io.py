"""Pulse audio endpoints. The wire format is always 48 kHz signed 16-bit LE."""
import audioop
from array import array
import json
from pathlib import Path
import queue
import subprocess
import sys
import threading
import time
import unicodedata


RATE = 48000
FRAME_SAMPLES = 960
STEREO_BYTES = FRAME_SAMPLES * 4
PACKET_SECONDS = FRAME_SAMPLES / RATE


def stereo(pcm, channels):
    if channels == 2:
        return pcm
    if channels == 1:
        return audioop.tostereo(pcm, 2, 1, 1)
    data = array("h")
    frames = iter(array("h", pcm))
    for frame in zip(*[frames] * channels):
        left, right = frame[:2]
        if channels >= 5:
            # Windows' 5.1/7.1 interleaved speaker order: FL FR FC LFE BL BR SL SR.
            center = .707 * frame[2]
            left += center + .5 * frame[4]
            right += center + .5 * frame[min(5, channels - 1)]
            if channels >= 8:
                left += .5 * frame[6]
                right += .5 * frame[7]
        elif channels == 3:
            left += .707 * frame[2]
            right += .707 * frame[2]
        elif channels == 4:
            left += .5 * frame[2]
            right += .5 * frame[3]
        data.extend((max(-32768, min(32767, round(v))) for v in (left, right)))
    return data.tobytes()


def _audio_helper():
    for directory in (Path(__file__).resolve().parent, Path(sys.executable).resolve().parent):
        helper = directory / "PulseAudio.exe"
        if helper.is_file():
            return str(helper)
    raise RuntimeError("PulseAudio.exe is missing from the Pulse installation.")


def _loopback_for(pa, endpoint_name):
    # The wrapper's default analogue lookup uses a substring match. A complete,
    # unique WASAPI loopback name avoids confusing devices with localized labels.
    def normalized(name):
        return unicodedata.normalize("NFC", name).casefold()

    wanted = normalized(endpoint_name + " [Loopback]")
    matches = [device for device in pa.get_loopback_device_info_generator()
               if device["isLoopbackDevice"] and normalized(device["name"]) == wanted]
    if len(matches) != 1:
        raise RuntimeError("Windows could not uniquely identify the loopback for " + endpoint_name + ".")
    return matches[0]


class DesktopAudio:
    """Own the remote render route and capture only its WASAPI loopback."""
    def __init__(self):
        self.pa = None
        self.stream = None
        self.packets = queue.Queue(maxsize=5)
        self.buffer = bytearray()
        self.rate_state = None
        self.name = ""
        self.family = None
        self.guardian = None
        self._armed = False
        self._exit_reason = None
        self._next_packet = None
        self.padded_frames = 0
        self.dropped_frames = 0
        self.source_overflows = 0

    def _route(self):
        self.guardian = proc = subprocess.Popen(
            [_audio_helper(), "route"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        first = queue.Queue(maxsize=1)

        def handshake():
            try:
                first.put(proc.stdout.readline(16384))
            except OSError:
                first.put(b"")

        threading.Thread(target=handshake, name="Pulse audio handshake", daemon=True).start()
        try:
            welcome = json.loads(first.get(timeout=12))
        except (ValueError, queue.Empty) as error:
            raise RuntimeError("Windows did not confirm the remote audio route.") from error
        if not isinstance(welcome, dict):
            raise RuntimeError("Windows returned an invalid audio route.")
        if welcome.get("ok") is not True:
            raise RuntimeError(welcome.get("error") or "Windows could not route audio to Echo.")
        self._armed = True
        if (welcome.get("family") not in ("steam", "vb-cable")
                or not isinstance(welcome.get("endpoint_name"), str) or not welcome["endpoint_name"]
                or not isinstance(welcome.get("endpoint_id"), str) or not welcome["endpoint_id"]):
            raise RuntimeError("Windows did not identify an independent remote audio endpoint.")
        self.name, self.family = welcome["endpoint_name"], welcome["family"]

    def __enter__(self):
        import pyaudiowpatch as pa
        try:
            self._route()
            self.pa = pa.PyAudio()
            output = _loopback_for(self.pa, self.name)
            self.rate = int(output["defaultSampleRate"])
            self.channels = int(output["maxInputChannels"])
            if not 1 <= self.channels <= 32:
                raise RuntimeError("The output device does not support loopback recording.")
            def capture(data, count, timing, flags):
                if flags & pa.paInputOverflow:
                    self.source_overflows += 1
                if data:
                    try:
                        self.packets.put_nowait(data)
                    except queue.Full:
                        # Keep the latest samples when the network consumer is delayed.
                        try:
                            dropped = self.packets.get_nowait()
                            frames = len(dropped) // (2 * self.channels)
                            self.dropped_frames += round(frames * RATE / self.rate)
                        except queue.Empty:
                            pass
                        self.packets.put_nowait(data)
                return None, pa.paContinue
            self.stream = self.pa.open(format=pa.paInt16, channels=self.channels, rate=self.rate,
                                       input=True, input_device_index=output["index"],
                                       frames_per_buffer=max(1, self.rate // 50), stream_callback=capture)
            return self
        except Exception:
            self.close()
            raise

    def read(self):
        """A 20-ms stereo packet; silence when WASAPI pauses its callback."""
        result = self.guardian.poll()
        if result is not None:
            if self._exit_reason is None:
                self._exit_reason = (self._terminal_error(self.guardian, result)
                                     or "Windows stopped routing desktop audio to Echo.")
            raise RuntimeError(self._exit_reason)
        # The WASAPI callback can deliver several buffers together, or arrive a
        # few milliseconds late. One output clock owns pacing, including silence.
        now = time.monotonic()
        if self._next_packet is None:
            deadline = now + 2 * PACKET_SECONDS
        elif now - self._next_packet >= PACKET_SECONDS:
            deadline = now  # A stalled network writer must not accumulate send credit.
        else:
            deadline = self._next_packet
        if deadline > now:
            time.sleep(deadline - now)
        self._next_packet = deadline + PACKET_SECONDS
        while len(self.buffer) < STEREO_BYTES:
            try:
                packet = self.packets.get_nowait()
            except queue.Empty:
                if self.stream and not self.stream.is_active():
                    raise RuntimeError("The Windows audio output was disconnected.")
                break
            pcm = stereo(packet, self.channels)
            if self.rate != RATE:
                pcm, self.rate_state = audioop.ratecv(pcm, 2, 2, self.rate, RATE, self.rate_state)
            self.buffer.extend(pcm)
        available = bytes(self.buffer[:STEREO_BYTES])
        del self.buffer[:STEREO_BYTES]
        self.padded_frames += (STEREO_BYTES - len(available)) // 4
        return available.ljust(STEREO_BYTES, b"\0")

    @staticmethod
    def _terminal_error(proc, result):
        # Only called after poll/wait observes process exit, so reading cannot
        # hold up the live audio path while the guardian is watching the route.
        try:
            notice = json.loads(proc.stdout.readline(16384))
        except (ValueError, OSError):
            notice = None
        if isinstance(notice, dict):
            message = notice.get("error")
            if notice.get("ok") is False and isinstance(message, str) and message:
                return message
            if not result and notice.get("ok") is True and notice.get("restored") is True:
                return None
        return "Windows could not confirm restoration of the audio route."

    def close(self):
        stream, self.stream = self.stream, None
        pa, self.pa = self.pa, None
        proc, self.guardian = self.guardian, None
        try:
            if stream is not None:
                stream.close()
        finally:
            try:
                if pa is not None:
                    pa.terminate()
            finally:
                if proc is not None:
                    try:
                        proc.stdin.close()  # EOF also occurs if the host crashes.
                        result = proc.wait(timeout=15)
                        if self._armed and self._exit_reason is None:
                            message = self._terminal_error(proc, result)
                            if message:
                                raise RuntimeError(message)
                    except subprocess.TimeoutExpired as error:
                        # The guardian owns restoration; let it finish independently.
                        raise RuntimeError("Windows is still restoring the previous audio route.") from error
                    finally:
                        if proc.poll() is not None:
                            proc.stdout.close()
                    self._armed = False

    def __exit__(self, *exc):
        self.close()


def _microphone_cable(name):
    name = name.casefold()
    if "hi-fi cable" in name:
        return "hi-fi"
    if "vb-audio virtual cable" in name or "vb-audio cable" in name:
        return "vb-cable"
    return None


def cable_candidates(sd, reserved_family=None):
    devices = list(sd.query_devices())
    apis = sd.query_hostapis()
    choices = []
    for out in devices:
        if not out["max_output_channels"]:
            continue
        api = apis[out["hostapi"]]["name"]
        if api not in ("Windows WASAPI", "Windows WDM-KS"):
            continue
        family = _microphone_cable(out["name"])
        if family is None or family == reserved_family:
            continue
        pair = next((d for d in devices if d["hostapi"] == out["hostapi"]
                     and d["max_input_channels"] and _microphone_cable(d["name"]) == family), None)
        if not pair:
            continue
        rate = int(pair["default_samplerate"])
        # Hi-Fi Cable has no internal resampling: the render and capture clocks must match.
        options = None
        if api == "Windows WASAPI" and rate != int(out["default_samplerate"]):
            options = sd.WasapiSettings(exclusive=True)
        preference, label = (0, "Hi-Fi Cable Output") if family == "hi-fi" else (1, "CABLE Output")
        choices.append((preference, int(api != "Windows WASAPI"), out["index"],
                        label, rate, min(2, int(out["max_output_channels"])), options))
    return sorted(choices, key=lambda c: c[:3])


class MicrophoneSink:
    """Send Echo's microphone to the virtual cable. Never uses system speakers."""
    def __init__(self, reserved_family=None):
        self.reserved_family = reserved_family
        self.stream = None
        self.name = ""
        self.buffer = bytearray()
        self.lock = threading.Lock()
        self.rate_state = None

    def __enter__(self):
        import sounddevice as sd
        errors = []
        for _, _, index, name, rate, channels, options in cable_candidates(sd, self.reserved_family):
            try:
                self.stream = sd.RawOutputStream(
                    device=index, channels=channels, samplerate=rate, dtype="int16",
                    latency="low", extra_settings=options, callback=self.play)
                self.rate, self.channels, self.name = rate, channels, name
                self.stream.start()
                return self
            except sd.PortAudioError as exc:
                errors.append(str(exc))
                self.close()
        message = "; ".join(errors) if errors else "Pulse could not find both ends of the virtual audio cable."
        raise RuntimeError(f"To use the Mac microphone, install Hi-Fi Cable or VB-CABLE on Windows. {message}")

    def play(self, output, count, info, status):
        need = len(output)
        with self.lock:
            take = min(need, len(self.buffer))
            output[:take] = self.buffer[:take]
            del self.buffer[:take]
        if take < need:
            output[take:] = bytes(need - take)

    def write(self, raw):
        if not self.stream:
            raise RuntimeError("The microphone input is closed.")
        if len(raw) & 1 or len(raw) > RATE * 2:
            raise ValueError("Invalid microphone PCM block.")
        if self.rate != RATE:
            raw, self.rate_state = audioop.ratecv(raw, 2, 1, RATE, self.rate, self.rate_state)
        if self.channels == 2:
            raw = audioop.tostereo(raw, 2, 1, 1)
        max_bytes = self.rate // 5 * self.channels * 2
        with self.lock:
            self.buffer.extend(raw)
            if len(self.buffer) > max_bytes:
                del self.buffer[:len(self.buffer) - max_bytes]

    def close(self):
        if self.stream is not None:
            self.stream.close()
            self.stream = None
        with self.lock:
            self.buffer.clear()
        self.rate_state = None

    def __exit__(self, *exc):
        self.close()
