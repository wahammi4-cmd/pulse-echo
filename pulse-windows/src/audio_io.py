"""Pulse audio endpoints. The wire format is always 48 kHz signed 16-bit LE."""
import audioop
from array import array
import queue
import threading
import time


RATE = 48000
FRAME_SAMPLES = 960
STEREO_BYTES = FRAME_SAMPLES * 4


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


class DesktopAudio:
    """Read the current Windows output device, including on a silent desktop."""
    def __init__(self):
        self.pa = None
        self.stream = None
        self.packets = queue.Queue(maxsize=5)
        self.buffer = bytearray()
        self.rate_state = None
        self.name = ""

    def __enter__(self):
        import pyaudiowpatch as pa
        self.pa = pa.PyAudio()
        try:
            output = self.pa.get_default_wasapi_loopback()
            self.rate = int(output["defaultSampleRate"])
            self.channels = int(output["maxInputChannels"])
            self.name = output["name"]
            if not 1 <= self.channels <= 32:
                raise RuntimeError("The output device does not support loopback recording.")
            def capture(data, count, timing, flags):
                if data:
                    try:
                        self.packets.put_nowait(data)
                    except queue.Full:
                        # Keep the latest samples when the network consumer is delayed.
                        try:
                            self.packets.get_nowait()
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
        deadline = time.monotonic() + .02
        while len(self.buffer) < STEREO_BYTES:
            timeout = max(0, deadline - time.monotonic())
            try:
                packet = self.packets.get(timeout=timeout)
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
        return available.ljust(STEREO_BYTES, b"\0")

    def close(self):
        if self.stream is not None:
            self.stream.close()
            self.stream = None
        if self.pa is not None:
            self.pa.terminate()
            self.pa = None

    def __exit__(self, *exc):
        self.close()


def cable_candidates(sd):
    devices = list(sd.query_devices())
    apis = sd.query_hostapis()
    choices = []
    for out in devices:
        if not out["max_output_channels"]:
            continue
        api = apis[out["hostapi"]]["name"]
        name = out["name"].casefold()
        if api not in ("Windows WASAPI", "Windows WDM-KS"):
            continue
        if "hi-fi cable" in name:
            device_family, label, preference = "hi-fi cable", "Hi-Fi Cable Output", 0
        elif "vb-audio virtual cable" in name or "vb-audio cable" in name:
            device_family, label, preference = "vb-audio", "CABLE Output", 1
        else:
            continue
        pair = next((d for d in devices if d["hostapi"] == out["hostapi"]
                     and d["max_input_channels"] and device_family in d["name"].casefold()), None)
        if not pair:
            continue
        rate = int(pair["default_samplerate"])
        # Hi-Fi Cable has no internal resampling: the render and capture clocks must match.
        options = None
        if api == "Windows WASAPI" and rate != int(out["default_samplerate"]):
            options = sd.WasapiSettings(exclusive=True)
        choices.append((preference, int(api != "Windows WASAPI"), out["index"],
                        label, rate, min(2, int(out["max_output_channels"])), options))
    return sorted(choices, key=lambda c: c[:3])


class MicrophoneSink:
    """Send Echo's microphone to the virtual cable. Never uses system speakers."""
    def __init__(self):
        self.stream = None
        self.name = ""
        self.buffer = bytearray()
        self.lock = threading.Lock()
        self.rate_state = None

    def __enter__(self):
        import sounddevice as sd
        errors = []
        for _, _, index, name, rate, channels, options in cable_candidates(sd):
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
