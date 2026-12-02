"""Echo/Pulse v1, length-prefixed messages in a pinned TLS connection."""
import asyncio
import contextlib
import json
import struct
import threading

from identity import PORT

HEADER = struct.Struct("!cI")
MAX_JSON = 1024 * 1024


async def read_frame(reader):
    kind, length = HEADER.unpack(await reader.readexactly(HEADER.size))
    limit = {b"J": MAX_JSON, b"M": 24000}.get(kind, 0)
    if not 0 < length <= limit:
        raise ValueError("Trama no válida.")
    payload = await reader.readexactly(length)
    if kind == b"J":
        payload = json.loads(payload.decode("utf-8"))
        if not isinstance(payload, dict):
            raise ValueError("Mensaje JSON no válido.")
    return kind, payload


class Channel:
    def __init__(self, writer):
        self.writer = writer
        self.lock = asyncio.Lock()

    async def send(self, kind, payload):
        async with self.lock:
            self.writer.write(HEADER.pack(kind, len(payload)) + payload)
            await asyncio.wait_for(self.writer.drain(), timeout=6)

    async def json(self, payload):
        await self.send(b"J", json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode())


class Server:
    def __init__(self, identity, address, status, port=PORT):
        self.identity = identity
        self.address = address
        self.port = port
        self.status = status
        self.server = None
        self.active = None
        self.clients = set()

    async def start(self):
        self.server = await asyncio.start_server(self.handle, self.address, self.port,
                                                 ssl=self.identity.context, ssl_handshake_timeout=4,
                                                 ssl_shutdown_timeout=1, limit=MAX_JSON + 8)

    async def stop(self):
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
        if self.active is not None:
            self.active.close()
            # Let the handler close devices and restore display before exiting the loop.
            for _ in range(100):
                if self.active is None:
                    break
                await asyncio.sleep(.1)

    async def handle(self, reader, writer):
        channel = Channel(writer)
        if len(self.clients) >= 10:
            writer.close()
            return
        self.clients.add(writer)
        try:
            kind, msg = await asyncio.wait_for(read_frame(reader), 8)
            if kind != b"J":
                raise ValueError("Se requiere emparejamiento.")
            if msg.get("op") == "pair":
                token = self.identity.pair(msg.get("pin"), msg.get("name", "Echo"))
                if token is None:
                    raise ValueError("PIN incorrecto o caducado. Genera otro en Pulse.")
                await channel.json({"op": "paired", "token": token})
                self.status("pair", "Echo emparejado")
                return
            name = self.identity.authenticate(msg.get("token"))
            if msg.get("op") != "start" or not name:
                raise ValueError("Este Mac necesita emparejarse con Pulse.")
            if self.active:
                raise ValueError("Pulse ya tiene una sesión. Puedes desconectarla desde Windows.")
            profile = msg.get("profile", "retina")
            rate = msg.get("bitrate", 40)
            if profile not in ("retina", "panel", "4k", "desktop") or type(rate) is not int or not 5 <= rate <= 80:
                raise ValueError("Perfil o bitrate no admitido.")
            self.active = writer
            self.status("state", f"Preparando el escritorio para {name}…")
            await self.stream(reader, channel, profile, rate, name, msg.get("clipboard") is True)
        except (ConnectionError, asyncio.IncompleteReadError, asyncio.CancelledError):
            pass
        except Exception as exc:
            error = str(exc)[:400] or type(exc).__name__
            if self.active is writer:
                self.status("notice", error)
            with contextlib.suppress(Exception):
                await channel.json({"op": "error", "message": error})
        finally:
            if self.active is writer:
                self.active = None
                self.status("state", "Listo para conectar")
            self.clients.discard(writer)
            writer.close()
            with contextlib.suppress(Exception):
                await asyncio.wait_for(writer.wait_closed(), 2)

    async def stream(self, reader, channel, profile, rate, name, share_clipboard):
        import audio_io
        import video
        from win_io import InputSession
        capture = video.VideoSession(profile=profile, bitrate_mbps=rate)
        input_session = None
        mic = None
        jobs = []
        audio_stop = threading.Event()
        loop = asyncio.get_running_loop()
        audio_future = None

        async def video_loop():
            while True:
                chunk = await asyncio.to_thread(capture.read, 32768)
                if not chunk:
                    raise RuntimeError("La captura terminó. Reconecta Echo al escritorio activo.")
                await channel.send(b"V", chunk)

        def desktop_audio():
            try:
                with audio_io.DesktopAudio() as source:
                    while not audio_stop.is_set():
                        samples = source.read()
                        if samples and not audio_stop.is_set():
                            future = asyncio.run_coroutine_threadsafe(channel.send(b"A", samples), loop)
                            future.result(timeout=7)
            except Exception as exc:
                if not audio_stop.is_set():
                    message = "Audio del PC: " + str(exc)[:180]
                    self.status("notice", message)
                    asyncio.run_coroutine_threadsafe(channel.json({"op": "warning", "message": message}), loop)

        async def clipboard_loop():
            while True:
                await asyncio.sleep(.12)
                text = input_session.poll_clipboard()
                if text is not None and len(text.encode("utf-8")) <= 500000:
                    await channel.json({"type": "clip", "text": text})

        async def controls():
            nonlocal mic
            while True:
                kind, msg = await read_frame(reader)
                if kind == b"M":
                    if mic is not None:
                        if len(msg) % 2:
                            raise ValueError("Paquete PCM incompleto.")
                        mic.write(msg)
                    continue
                if msg.get("op") == "stop":
                    return
                if msg.get("op") == "mic":
                    if msg.get("enabled") is True and mic is None:
                        try:
                            device = audio_io.MicrophoneSink()
                            device.__enter__()
                            mic = device
                            self.status("mic", str(device.name))
                            await channel.json({"op":"mic_state", "enabled":True, "endpoint":str(device.name)})
                        except Exception as exc:
                            await channel.json({"op": "warning", "message": "Micrófono: " + str(exc)[:220]})
                            await channel.json({"op":"mic_state", "enabled":False})
                    elif msg.get("enabled") is False and mic is not None:
                        mic.close()
                        mic = None
                        self.status("mic", "Apagado")
                        await channel.json({"op":"mic_state", "enabled":False})
                    continue
                action = msg.get("type")
                if action == "clip" and not share_clipboard:
                    continue
                if action in ("clip", "text") and (not isinstance(msg.get("text"), str)
                                                   or len(msg["text"].encode("utf-8")) > 500000):
                    raise ValueError("Texto demasiado largo.")
                if action in ("key", "text", "pointer", "button", "scroll", "clip", "release"):
                    input_session.handle(msg)

        try:
            await asyncio.to_thread(capture.__enter__)
            input_session = InputSession(capture.rect)
            info = dict(capture.info)
            width, height = capture.rect[2:4]
            info.update({"op":"ready", "width":info.get("width", width), "height":info.get("height", height),
                         "fps":60, "codec":"h264", "audio_rate":48000})
            await channel.json(info)
            self.status("state", f"{name} conectado · {info['width']} × {info['height']}")
            output_name = str(info.get("device_name", "")).rsplit("\\", 1)[-1]
            capture_path = str(info.get("backend", "Captura activa")).upper()
            display_label = f"{output_name} · {info['refresh']} Hz · {capture_path}" if output_name else capture_path
            self.status("capture", display_label)
            jobs = [asyncio.create_task(f()) for f in (controls, video_loop)]
            if share_clipboard:
                jobs.append(asyncio.create_task(clipboard_loop()))
            audio_future = loop.run_in_executor(None, desktop_audio)
            done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            audio_stop.set()
            for task in jobs:
                task.cancel()
            if jobs:
                await asyncio.gather(*jobs, return_exceptions=True)
            if input_session is not None:
                with contextlib.suppress(OSError):
                    input_session.close()
            if mic is not None:
                with contextlib.suppress(Exception):
                    mic.close()
            await asyncio.to_thread(capture.close)
            if audio_future is not None:
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(asyncio.shield(audio_future), 8)
            self.status("mic", "Apagado")
            self.status("capture", "En espera")
