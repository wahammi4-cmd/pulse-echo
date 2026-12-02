"""Echo/Pulse v1, length-prefixed messages in a pinned TLS connection."""
import asyncio
import audioop
import contextlib
import json
import struct
import time
from concurrent.futures import ThreadPoolExecutor

from file_channel import FileSession, TransferError
from identity import PORT
import video

HEADER = struct.Struct("!cI")
MAX_JSON = 1024 * 1024


class PairingRequired(ValueError):
    pass


async def read_frame(reader, *, files=False):
    kind, length = HEADER.unpack(await reader.readexactly(HEADER.size))
    if kind == b"J":
        limit = MAX_JSON
    elif files and kind == b"F":
        limit = 65536
    elif not files and kind == b"M":
        limit = 24000
    else:
        limit = 0
    if not 0 < length <= limit:
        raise ValueError("Invalid frame.")
    payload = await reader.readexactly(length)
    if kind == b"J":
        payload = json.loads(payload.decode("utf-8"))
        if not isinstance(payload, dict):
            raise ValueError("Invalid JSON message.")
    return kind, payload


class Channel:
    def __init__(self, writer):
        self.writer = writer
        self.lock = asyncio.Lock()

    async def send(self, kind, payload, *, before_write=None):
        async with self.lock:
            if before_write is not None:
                before_write()
            self.writer.write(HEADER.pack(kind, len(payload)) + payload)
            await asyncio.wait_for(self.writer.drain(), timeout=6)

    async def json(self, payload, *, before_write=None):
        await self.send(b"J", json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode(),
                        before_write=before_write)


class Server:
    def __init__(self, identity, address, status, port=PORT, audio_meter=None):
        self.identity = identity
        self.address = address
        self.port = port
        self.status = status
        self.audio_meter = audio_meter
        self.server = None
        self.active = None
        self.files = None
        self.clients = set()
        self.stopping = False
        self._stop_active = None
        self._released = None

    async def start(self):
        self.server = await asyncio.start_server(self.handle, self.address, self.port,
                                                 ssl=self.identity.context, ssl_handshake_timeout=4,
                                                 ssl_shutdown_timeout=1, limit=MAX_JSON + 8)

    async def stop(self):
        self.stopping = True
        if self.server is not None:
            self.server.close()
            await self.server.wait_closed()
        await self.disconnect()
        clients = list(self.clients)
        for writer in clients:
            writer.close()
        if clients:
            await asyncio.gather(*(w.wait_closed() for w in clients), return_exceptions=True)

    async def disconnect(self):
        if self._stop_active is not None:
            self._stop_active.set()
            await self._released.wait()

    async def handle(self, reader, writer):
        channel = Channel(writer)
        if len(self.clients) >= 10:
            writer.close()
            return
        self.clients.add(writer)
        try:
            kind, msg = await asyncio.wait_for(read_frame(reader), 8)
            if kind != b"J":
                raise ValueError("Pair this device with Pulse first.")
            if msg.get("op") == "pair":
                token = self.identity.pair(msg.get("pin"), msg.get("name", "Echo"))
                if token is None:
                    raise ValueError("The PIN is incorrect or has expired. Generate a new PIN in Pulse.")
                await channel.json({"op": "paired", "token": token})
                self.status("pair", "Echo paired")
                return
            token = msg.get("token")
            if msg.get("op") == "files":
                files = self.files
                if files is None or not self.identity.authenticate(token):
                    raise TransferError("File clipboard is unavailable for this desktop session.")
                await files.attach(token, msg.get("session"), reader, channel, read_frame)
                return
            if msg.get("op") == "capabilities":
                if not self.identity.authenticate(token):
                    raise PairingRequired("Pair this Mac with Pulse first.")
                await channel.json(await asyncio.to_thread(video.capabilities))
                # The client can close here or start once on this authenticated TLS connection.
                kind, msg = await asyncio.wait_for(read_frame(reader), 12)
                if kind != b"J":
                    raise ValueError("Expected a start request.")
            token = msg.get("token", token)
            name = self.identity.authenticate(token)
            if msg.get("op") != "start":
                raise ValueError("Pair this Mac with Pulse first.")
            if not name:
                raise PairingRequired("Pair this Mac with Pulse first.")
            if self.stopping:
                raise ValueError("Pulse is shutting down.")
            if self.active is not None:
                raise ValueError("Pulse already has an active session. You can disconnect it from Windows.")
            profile = msg.get("profile", "retina")
            rate = msg.get("bitrate", 40)
            if type(rate) is not int or not 5 <= rate <= 80:
                raise ValueError("Unsupported profile or bitrate.")
            capture = video.VideoSession(profile=profile, bitrate_mbps=rate,
                                         width=msg.get("width"), height=msg.get("height"),
                                         local_cursor=msg.get("local_cursor") is True)
            self.active = writer
            self._stop_active, self._released = asyncio.Event(), asyncio.Event()
            self.status("state", f"Preparing the desktop for {name}…")
            await self.stream(reader, channel, capture, name, msg.get("clipboard") is True,
                              token if msg.get("file_clipboard") is True else None)
        except (ConnectionError, asyncio.IncompleteReadError, asyncio.CancelledError):
            pass
        except Exception as exc:
            error = str(exc)[:400] or type(exc).__name__
            if self.active is writer:
                self.status("notice", error)
            reply = {"op": "error", "message": error}
            if isinstance(exc, PairingRequired):
                reply["code"] = "pairing_required"
            with contextlib.suppress(Exception):
                await channel.json(reply)
        finally:
            if self.active is writer:
                self.active = None
                self._stop_active = None
                self._released.set()
                self._released = None
                self.status("state", "Ready to connect")
            self.clients.discard(writer)
            writer.close()
            with contextlib.suppress(Exception):
                await asyncio.wait_for(writer.wait_closed(), 2)

    async def stream(self, reader, channel, capture, name, share_clipboard, file_token=None):
        import audio_io
        input_session = None
        mic = None
        jobs = []
        loop = asyncio.get_running_loop()
        audio_worker = None
        source = None
        cursor = None
        cursor_state = None

        async def cursor_loop():
            nonlocal cursor_state
            while True:
                await asyncio.sleep(1 / 30)
                current = cursor.read()
                if current is not None and current != cursor_state:
                    await channel.json({"op": "cursor", "shape": current[0], "visible": current[1]})
                    cursor_state = current

        async def video_loop():
            while True:
                chunk = await asyncio.to_thread(capture.read, 32768)
                if not chunk:
                    raise RuntimeError("Capture stopped. Reconnect Echo to the active desktop.")
                await channel.send(b"V", chunk)

        async def desktop_audio():
            start = loop.time()
            blocks = size = peak = 0
            meter = self.audio_meter
            previous_write = None
            gaps, lock_waits, drains = [], [], []
            last_padding = last_dropped = 0
            def p95(values):
                ordered = sorted(values)
                return round(ordered[(95 * len(ordered) - 1) // 100], 2) if ordered else None

            while True:
                samples = await loop.run_in_executor(audio_worker, source.read)
                if samples:
                    if meter is None:
                        await channel.send(b"A", samples)
                        continue
                    requested = loop.time()
                    def record_write():
                        nonlocal previous_write
                        now = loop.time()
                        lock_waits.append(1000 * (now - requested))
                        if previous_write is not None:
                            gaps.append(1000 * (now - previous_write))
                        previous_write = now
                    await channel.send(b"A", samples, before_write=record_write)
                    blocks += 1
                    size += len(samples)
                    peak = max(peak, audioop.max(samples, 2))
                    now = loop.time()
                    drains.append(1000 * (now - previous_write))
                    if now - start >= 1:
                        try:
                            padding, dropped = source.padded_frames, source.dropped_frames
                            record = {"unix_time": time.time(), "seconds": now - start, "packets": blocks,
                                      "pcm_bytes": size, "peak_s16": peak, "endpoint": source.name,
                                      "write_gap_p95_ms": p95(gaps), "lock_wait_p95_ms": p95(lock_waits),
                                      "drain_p95_ms": p95(drains), "write_gap_max_ms": round(max(gaps, default=0), 2),
                                      "lock_wait_max_ms": round(max(lock_waits), 2), "drain_max_ms": round(max(drains), 2),
                                      "padded_frames": padding - last_padding, "dropped_frames": dropped - last_dropped}
                            last_padding, last_dropped = padding, dropped
                            if await asyncio.to_thread(meter, record) is False:
                                self.audio_meter = meter = None
                        except OSError as exc:
                            self.status("notice", f"Desktop audio meter: {exc}")
                            meter = None
                        start = now
                        blocks = size = peak = 0
                        gaps.clear()
                        lock_waits.clear()
                        drains.clear()

        async def clipboard_loop():
            while True:
                await asyncio.sleep(.12)
                text = await asyncio.to_thread(input_session.poll_clipboard)
                if text is not None and len(text.encode("utf-8")) <= 500000:
                    await channel.json({"type": "clip", "text": text})

        async def controls():
            nonlocal mic
            while True:
                kind, msg = await read_frame(reader)
                if kind == b"M":
                    if mic is not None:
                        if len(msg) % 2:
                            raise ValueError("Incomplete PCM packet.")
                        mic.write(msg)
                    continue
                if msg.get("op") == "stop":
                    return
                if msg.get("op") == "mic":
                    if msg.get("enabled") is True and mic is None:
                        try:
                            device = audio_io.MicrophoneSink(reserved_family=source.family)
                            device.__enter__()
                            mic = device
                            self.status("mic", str(device.name))
                            await channel.json({"op":"mic_state", "enabled":True, "endpoint":str(device.name)})
                        except Exception as exc:
                            await channel.json({"op": "warning", "message": "Microphone: " + str(exc)[:220]})
                            await channel.json({"op":"mic_state", "enabled":False})
                    elif msg.get("enabled") is False and mic is not None:
                        mic.close()
                        mic = None
                        self.status("mic", "Off")
                        await channel.json({"op":"mic_state", "enabled":False})
                    continue
                action = msg.get("type")
                if action == "clip" and not share_clipboard:
                    continue
                if action in ("clip", "text") and (not isinstance(msg.get("text"), str)
                                                   or len(msg["text"].encode("utf-8")) > 500000):
                    raise ValueError("Text is too long.")
                if action == "clip":
                    await asyncio.to_thread(input_session.handle, msg)
                elif action in ("key", "text", "pointer", "button", "scroll", "release"):
                    input_session.handle(msg)

        try:
            if capture.local_cursor:
                from win_io import CursorShape
                cursor = CursorShape()
                cursor_state = cursor.read()
                capture.local_cursor = cursor_state is not None
            await asyncio.to_thread(capture.__enter__)
            if self._stop_active.is_set():
                return
            # WASAPI opens, reads and closes on the same worker. Queue cleanup there
            # as well so a cancelled read cannot race restoration of the PC speakers.
            source = audio_io.DesktopAudio()
            audio_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="PulseAudio")
            await loop.run_in_executor(audio_worker, source.__enter__)
            if self._stop_active.is_set():
                return
            from win_io import InputSession
            input_session = InputSession(capture.rect)
            info = dict(capture.info)
            width, height = capture.rect[2:4]
            info.update({"op":"ready", "width":info.get("width", width), "height":info.get("height", height),
                         "fps":60, "codec":"h264", "audio_rate":48000, "audio_channels":2,
                         "audio_endpoint":source.name})
            if file_token is not None:
                cache = self.identity.folder.parent / "FileClipboard"
                self.files = FileSession(file_token, input_session.clipboard, cache, self.status)
                info.update(file_clipboard=1, file_session=self.files.nonce)
            await channel.json(info)
            if capture.local_cursor:
                await channel.json({"op": "cursor", "shape": cursor_state[0], "visible": cursor_state[1]})
            self.status("state", f"{name} connected · {info['width']} × {info['height']}")
            output_name = str(info.get("device_name", "")).rsplit("\\", 1)[-1]
            capture_path = str(info.get("backend", "Capturing")).upper()
            display_label = f"{output_name} · {info['refresh']} Hz · {capture_path}" if output_name else capture_path
            self.status("capture", display_label)
            self.status("desktop_audio", source.name)
            jobs = [asyncio.create_task(f()) for f in (controls, video_loop, desktop_audio, self._stop_active.wait)]
            if share_clipboard:
                jobs.append(asyncio.create_task(clipboard_loop()))
            if capture.local_cursor:
                jobs.append(asyncio.create_task(cursor_loop()))
            done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in jobs:
                task.cancel()
            file_close = None
            if self.files is not None:
                files, self.files = self.files, None
                file_close = asyncio.create_task(files.close())
            if jobs:
                await asyncio.gather(*jobs, return_exceptions=True)
            if input_session is not None:
                with contextlib.suppress(OSError):
                    input_session.close()
            if mic is not None:
                with contextlib.suppress(Exception):
                    mic.close()
            try:
                if audio_worker is not None:
                    try:
                        await loop.run_in_executor(audio_worker, source.__exit__, None, None, None)
                    finally:
                        audio_worker.shutdown()
            finally:
                await asyncio.to_thread(capture.close)
                if file_close is not None:
                    await file_close
                self.status("desktop_audio", "Idle")
                self.status("mic", "Off")
                self.status("capture", "Idle")
