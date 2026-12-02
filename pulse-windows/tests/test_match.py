import asyncio
import hashlib
import io
import itertools
import json
import ssl
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from identity import Identity
import transport
import video


def virtual_mode(**changes):
    return {"width": 2000, "height": 1200, "refresh": 60, "x": 0, "y": 0,
            "virtual_display": True, "rdp": False, "adapter": 0, "output": 1,
            "target_id": "test-display", **changes}


class MatchTests(unittest.TestCase):
    def test_dimensions(self):
        for width, height in [(True, 768), (640.0, 480), (640, "480"), (None, None), (641, 480),
                              (640, 481), (318, 200), (320, 198), (4098, 200), (320, 4098),
                              (4096, 4096), (3840, 2162)]:
            with self.subTest(width=width, height=height), self.assertRaises(ValueError):
                video.VideoSession("match", width=width, height=height)
        for size in [(320, 200), (320, 4096), (4096, 200), (3840, 2160), (2560, 1664)]:
            self.assertEqual(video.VideoSession("match", width=size[0], height=size[1]).requested_size, size)

    def test_capabilities_do_not_require_an_observable_monitor(self):
        with patch.object(video, "_display_helper", return_value="helper"), patch.object(video.subprocess, "run") as run:
            run.side_effect = OSError("unavailable")
            cap = video.capabilities()
            self.assertEqual(cap["match"], {**video.MATCH_LIMITS, "modes": None, "modes_known": False})
            self.assertTrue(cap["local_cursor"])
            self.assertEqual(cap["profiles"], ["retina", "panel", "4k", "desktop", "match"])
            run.side_effect = None
            for raw in (b"null", b"bad"):
                run.return_value.stdout = raw
                limits = video.capabilities()["match"]
                self.assertIsNone(limits["modes"])
                self.assertFalse(limits["modes_known"])
            run.return_value.stdout = b"[]"
            self.assertEqual(video.capabilities()["match"], {**video.MATCH_LIMITS, "modes": [], "modes_known": True})
            run.return_value.stdout = b'[{"width":2000,"height":1200},{"width":319,"height":200}]'
            self.assertEqual(video.capabilities()["match"]["modes"], [{"width": 2000, "height": 1200}])

    def test_cursor_flags_for_all_encoder_paths(self):
        for local in (False, True):
            for backend in ("dxgi", "dxgi-copy", "gdi"):
                with self.subTest(local=local, backend=backend):
                    session = video.VideoSession(local_cursor=local)
                    session.rect = (0, 0, 2000, 1200)
                    session.info = virtual_mode()
                    proc = Mock(stdout=io.BytesIO(b"G"), stderr=io.BytesIO())
                    with patch.object(video, "_child", return_value=proc) as child:
                        session._start_encoder("ffmpeg", backend)
                        session.close()
                    command = child.call_args.args[0]
                    if backend == "gdi":
                        self.assertEqual(command[command.index("-draw_mouse") + 1], str(int(not local)))
                    else:
                        self.assertIn(f":draw_mouse={int(not local)}:", command[command.index("-filter_complex") + 1])


class MatchProtocolTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.ident = Identity(Path(folder))
        self.token = self.ident.pair(self.ident.issue_pin(), "client")
        self.server = transport.Server(self.ident, "127.0.0.1", lambda *_: None, port=0)
        await self.server.start()
        self.addAsyncCleanup(self.server.stop)
        self.display = virtual_mode()
        self.probed = None
        self.release = threading.Event()
        self.release.set()
        self.waiting = threading.Event()
        self.input_closed = threading.Event()
        self.audio_closed = threading.Event()
        self.guardians = []
        self.cursor_read = Mock(return_value=("arrow", True))
        owner = self

        class Audio:
            name = "Test remote speakers"
            family = "steam"

            def __enter__(self):
                return self

            def read(self):
                time.sleep(.01)
                return b""

            def __exit__(self, *_):
                owner.audio_closed.set()

        def guardian(_command, **_opts):
            process = Mock(stdin=io.BytesIO(), stderr=io.BytesIO(),
                           stdout=io.BytesIO(json.dumps(self.display).encode() + b"\n"))
            def wait():
                self.assertTrue(process.stdin.closed)
                self.waiting.set()
                self.assertTrue(self.release.wait(5))
            process.wait.side_effect = wait
            self.guardians.append(process)
            return process

        def probe(command, **_opts):
            payload = [] if command[-1] == "list-modes" else (self.probed or self.display)
            return types.SimpleNamespace(stdout=json.dumps(payload).encode(), returncode=0)

        self.input = Mock(return_value=Mock(close=self.input_closed.set))
        self.audio = Mock(side_effect=Audio)
        self.enterContext(patch.dict(sys.modules, {
            "win_io": types.SimpleNamespace(InputSession=self.input,
                                            CursorShape=lambda: types.SimpleNamespace(read=self.cursor_read)),
            "audio_io": types.SimpleNamespace(DesktopAudio=self.audio)}))
        self.enterContext(patch.object(video, "find_ffmpeg", return_value="ffmpeg"))
        self.enterContext(patch.object(video, "_display_helper", return_value="display-helper"))
        self.child = self.enterContext(patch.object(video, "_child", side_effect=guardian))
        self.probe = self.enterContext(patch.object(video.subprocess, "run", side_effect=probe))
        self.encoder = self.enterContext(patch.object(video.VideoSession, "_start_encoder"))

        def wait_for_close(session, _size):
            session._closed.wait(5)
            return b""
        self.enterContext(patch.object(video.VideoSession, "read", wait_for_close))

    async def connect(self):
        port = self.server.server.sockets[0].getsockname()[1]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        reader, writer = await asyncio.open_connection("127.0.0.1", port, ssl=ctx)
        der = writer.get_extra_info("ssl_object").getpeercert(binary_form=True)
        self.assertEqual(hashlib.sha256(der).hexdigest(), self.ident.fingerprint)
        self.addCleanup(writer.close)
        return reader, transport.Channel(writer)

    async def message(self, reader):
        kind, payload = await asyncio.wait_for(transport.read_frame(reader), 3)
        self.assertEqual(kind, b"J")
        return payload

    async def test_denied_before_devices_and_revoked_after_capabilities(self):
        reader, ch = await self.connect()
        await ch.json({"op":"capabilities", "token":"invalid"})
        self.assertEqual((await self.message(reader))["op"], "error")
        self.probe.assert_not_called()
        reader, ch = await self.connect()
        await ch.json({"op":"capabilities", "token":self.token})
        self.assertEqual((await self.message(reader))["op"], "capabilities")
        self.ident.revoke()
        await ch.json({"op":"start", "profile":"match", "width":2000, "height":1200})
        self.assertEqual((await self.message(reader))["op"], "error")
        self.child.assert_not_called()
        self.input.assert_not_called()
        self.audio.assert_not_called()

    async def test_failed_audio_setup_restores_before_error(self):
        source = MagicMock()
        source.__enter__.side_effect = RuntimeError("Remote playback unavailable")
        self.audio.side_effect = None
        self.audio.return_value = source
        reader, channel = await self.connect()
        await channel.json({"op":"start", "token":self.token, "profile":"desktop"})
        reply = await self.message(reader)
        self.assertEqual((reply["op"], reply["message"]), ("error", "Remote playback unavailable"))
        source.__exit__.assert_called_once()
        self.input.assert_not_called()
        self.assertTrue(self.waiting.is_set())

    async def test_lost_audio_route_ends_stream_after_sent_pcm(self):
        source = MagicMock()
        source.name = "Test remote speakers"
        source.family = "steam"
        source.padded_frames = source.dropped_frames = 0
        frame = b"\x01\x00" * 1920
        def first_read():
            time.sleep(1.02)
            source.read.side_effect = RuntimeError("Remote endpoint disconnected")
            return frame
        source.read.side_effect = first_read
        meter_samples = []
        self.server.audio_meter = meter_samples.append
        self.audio.side_effect = None
        self.audio.return_value = source
        reader, channel = await self.connect()
        await channel.json({"op":"start", "token":self.token, "profile":"desktop"})
        ready = await self.message(reader)
        self.assertEqual((ready["audio_endpoint"], ready["audio_rate"], ready["audio_channels"]),
                         (source.name, 48000, 2))
        kind, size = transport.HEADER.unpack(await asyncio.wait_for(reader.readexactly(5), 3))
        self.assertEqual((kind, size), (b"A", len(frame)))
        self.assertEqual(await reader.readexactly(size), frame)
        self.assertEqual((await self.message(reader))["message"], "Remote endpoint disconnected")
        self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
        self.assertEqual(len(meter_samples), 1)
        sample = meter_samples[0]
        self.assertEqual((sample["packets"], sample["pcm_bytes"], sample["peak_s16"]), (1, 3840, 1))
        self.assertEqual((sample["padded_frames"], sample["dropped_frames"]), (0, 0))
        self.assertGreaterEqual(sample["lock_wait_max_ms"], 0)
        source.__exit__.assert_called_once()
        self.assertTrue(self.input_closed.is_set())

    async def test_match_rejects_invalid_or_inexact_modes_before_input(self):
        reader, ch = await self.connect()
        await ch.json({"op":"start", "token":self.token, "profile":"match", "width":2001, "height":1200})
        self.assertEqual((await self.message(reader))["op"], "error")
        self.child.assert_not_called()
        request = {"op":"start", "token":self.token, "profile":"match", "width":2000, "height":1200}
        for changes in ({"rdp":True}, {"virtual_display":False}, {"refresh":59}, {"width":1998}, {"x":640}):
            self.display = virtual_mode(**changes)
            reader, ch = await self.connect()
            await ch.json(request)
            self.assertEqual((await self.message(reader))["op"], "error")
        self.encoder.assert_not_called()
        self.display = virtual_mode()
        self.probed = virtual_mode(width=2001)  # A size change during encoder startup cannot pass via even rounding.
        reader, ch = await self.connect()
        await ch.json(request)
        self.assertEqual((await self.message(reader))["op"], "error")
        self.input.assert_not_called()
        self.audio.assert_not_called()
        self.assertIsNone(self.server.active)

    async def test_same_tls_and_eof_fence(self):
        reader, ch = await self.connect()
        await ch.json({"op": "capabilities", "token": self.token})
        self.assertEqual((await self.message(reader))["op"], "capabilities")
        self.cursor_read.side_effect = itertools.chain([("arrow", True), None, ("arrow", True)],
                                                      itertools.repeat(("text", False)))
        await ch.json({"op":"start", "profile":"match", "width":2000, "height":1200, "local_cursor":True})
        ready = await self.message(reader)
        self.assertEqual((ready["op"], ready["width"], ready["height"], ready["refresh"]), ("ready",2000,1200,60))
        self.assertEqual((ready["requested_width"], ready["requested_height"]), (2000,1200))
        self.assertTrue(ready["local_cursor"])
        self.assertEqual(self.child.call_args.args[0], ["display-helper","match","2000","1200"])
        self.assertEqual(await self.message(reader), {"op":"cursor","shape":"arrow","visible":True})
        self.assertEqual(await self.message(reader), {"op":"cursor","shape":"text","visible":False})
        self.release.clear()  # Deliberately hold the mode guardian during stop.
        await ch.json({"op":"stop"})
        self.assertTrue(await asyncio.to_thread(self.waiting.wait, 3))
        reader2, ch2 = await self.connect()
        await ch2.json({"op":"start","token":self.token})
        self.assertIn("session", (await self.message(reader2))["message"])
        with self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(reader.read(1), .05)
        self.release.set()
        self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
        self.assertTrue(self.input_closed.is_set() and self.audio_closed.is_set())
        self.assertIsNone(self.server.active)

    async def test_legacy_profiles_and_optional_cursor_fallback(self):
        self.display = virtual_mode(rdp=True, virtual_display=False, width=1024, height=768, refresh=32)
        self.cursor_read.return_value = None
        for profile in ("desktop", "retina", "panel", "4k"):
            reader, ch = await self.connect()
            await ch.json({"op":"start","token":self.token,"profile":profile,"local_cursor":profile=="desktop"})
            ready = await self.message(reader)
            self.assertEqual((ready["op"], ready["width"], ready["height"]), ("ready",1024,768))
            self.assertNotIn("requested_width", ready)
            self.assertNotIn("local_cursor", ready)
            self.assertEqual(self.child.call_args.args[0], ["display-helper",profile])
            await ch.json({"op":"stop"})
            self.assertEqual(await asyncio.wait_for(reader.read(), 3), b"")
