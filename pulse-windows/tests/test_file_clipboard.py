"""Exercise the file clipboard using temporary files, an isolated clipboard and local TLS."""
import asyncio
import hashlib
import importlib.util
import os
import ssl
import stat
import struct
import sys
import tempfile
import threading
import time
import types
import unittest
import uuid
from pathlib import Path
from unittest.mock import Mock, patch

SRC = Path(__file__).resolve().parents[1] / "src"
sys.path.insert(0, str(SRC))
import file_clipboard as files
import transport
from identity import Identity


def offer(roots, count, size):
    return {"op": "offer", "id": str(uuid.uuid4()), "roots": roots, "entries": count, "bytes": size}


class Clipboard:
    def __init__(self):
        self.number = 1
        self.paths = []
        self.file_reads = 0
        self.marked = False
        self.lock = threading.Lock()

    def sequence(self):
        with self.lock:
            return self.number

    def current_file_paths(self):
        with self.lock:
            return list(self.paths)

    def file_selection(self, previous, read_marked_paths=False):
        with self.lock:
            if not previous or not self.number or previous == self.number:
                return previous, None, False
            if self.marked and not read_marked_paths:
                return self.number, None, True
            self.file_reads += 1
            return self.number, list(self.paths), self.marked

    def local(self, *paths):
        with self.lock:
            self.paths, self.marked = list(paths), False
            self.number += 1

    def put_files(self, paths, expected, *, allowed=None):
        with self.lock:
            if self.number != expected or (allowed is not None and not allowed()):
                return False
            self.paths, self.marked = list(paths), True
            self.number += 1
            return True


class FilesystemTests(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(folder).resolve()
        self.cache = self.root / "cache"
        self.clip = Clipboard()

    def incoming(self, roots, count, size):
        item = files.Incoming(offer(roots, count, size), self.cache, self.clip.sequence())
        self.addCleanup(item.discard)
        return item

    def test_portable_names_and_counts(self):
        for bad in ("", ".", "..", "/absolute", "A/../B", r"A\B", "C:escape", "CON.txt", "Lpt¹",
                    "aux .x", "test.", "test ", "a\0b", "a\x1fb", "//host", "eight*", "a//b",
                    "a"*256, "🌲"*128, "\udc00"):
            with self.subTest(bad=repr(bad)), self.assertRaises(files.TransferError):
                files.wire_path(bad)
        for names in (["e\u0301", "é"], ["Book", "book"], [".", "ok"], []):
            with self.assertRaises(files.TransferError):
                files.roots_list(names)
        self.assertEqual(files.wire_path("資料/file 🍎"), ["資料", "file 🍎"])
        for count, size in ((True, 1), (1, False), (0, 1), (100001, 0), (1, 1 << 53), (1, -1)):
            with self.assertRaises(files.TransferError):
                self.incoming(["root"], count, size)

    def test_tree_integrity_precedes_publication(self):
        item = self.incoming(["Top"], 5, 1)
        bad = (("file", "Other"), ("file", "Top/undeclared/item"), ("dir", "../Top"), ("dir", "top"))
        for kind, path in bad:
            with self.assertRaises(files.TransferError):
                item.entry({"kind": kind, "path": path, **({"size": 0} if kind == "file" else {})})
        item.entry({"kind": "dir", "path": "Top"})
        item.entry({"kind": "dir", "path": "Top/A"})
        for path in ("Top/a", "Top/a/file"):
            with self.assertRaises(files.TransferError):
                item.entry({"kind": "file", "path": path, "size": 0})
        item.entry({"kind": "file", "path": "Top/B", "size": 1})
        with self.assertRaises(files.TransferError):
            item.chunk(b"zz")
        item.chunk(b"z")
        with self.assertRaises(files.TransferError):
            item.file_end({"sha256": "0"*64})
        item.file_end({"sha256": hashlib.sha256(b"z").hexdigest()})
        with self.assertRaises(files.TransferError):
            item.entry({"kind": "dir", "path": "Top/B/C"})
        with self.assertRaises(files.TransferError):
            item.publish(item.id, self.clip)
        self.assertEqual(self.clip.current_file_paths(), [])
        item.discard()
        self.assertEqual(list(self.cache.iterdir()), [])

    def test_changed_objects_and_special_files(self):
        path = self.root / "source"
        path.write_bytes(b"one")
        _, entries, size = files.inspect_selection([path], threading.Event())
        self.assertEqual(size, 3)
        with files.open_source(entries[0]) as stream:
            self.assertEqual(stream.read(), b"one")
        path.write_bytes(b"changed")
        with self.assertRaises(files.TransferError):
            files.open_source(entries[0])
        with self.assertRaises(files.TransferError):
            files.actual_type(types.SimpleNamespace(st_mode=stat.S_IFDIR, st_file_attributes=0x400))
        link = self.root / "also"
        os.link(path, link)
        with self.assertRaises(files.TransferError):
            files.inspect_selection([path], threading.Event())
        link.unlink()
        try:
            link.symlink_to(path)
        except OSError:
            return  # Windows may require Developer Mode to create symlinks.
        with self.assertRaises(files.TransferError):
            files.inspect_selection([link], threading.Event())

    def test_disk_space_cache_retention_and_cancel(self):
        with patch.object(files.shutil, "disk_usage", return_value=types.SimpleNamespace(free=1)):
            with self.assertRaisesRegex(files.TransferError, "space"):
                self.incoming(["x"], 1, 2)
        item = self.incoming(["empty"], 1, 0)
        item.entry({"kind": "dir", "path": "empty"})
        with self.assertRaises(files.TransferError):
            item.publish(item.id, self.clip, allowed=lambda: False)
        item.discard()
        self.assertEqual(list(self.cache.iterdir()), [])
        saved, old, keep, unrelated = [self.cache / n for n in (
            f"ready-{uuid.uuid4()}", f"incoming-{uuid.uuid4()}", "ready-keep", "incoming-old")]
        for directory in (saved, old, keep, unrelated):
            directory.mkdir()
        later = time.time() + 8*24*3600
        files.clean_cache(self.cache, None, later)
        self.assertTrue(old.is_dir())
        files.clean_cache(self.cache, [saved / "data"], later)
        self.assertTrue(saved.is_dir() and keep.is_dir() and unrelated.is_dir())
        self.assertFalse(old.exists())
        files.clean_cache(self.cache, [], later)
        self.assertFalse(saved.exists())
        self.assertTrue(keep.is_dir() and unrelated.is_dir())

    def test_storage_reserve_tracks_space_without_a_per_file_limit(self):
        available = types.SimpleNamespace(free=files.DISK_RESERVE + 3)
        with patch.object(files.shutil, "disk_usage", return_value=available), patch.object(files, "SPACE_CHECK_BYTES", 1):
            item = self.incoming(["data"], 1, 3)
            item.entry({"kind": "file", "path": "data", "size": 3})
            available.free -= 1
            with self.assertRaisesRegex(files.TransferError, "256 MiB"):
                item.chunk(b"x")
            self.assertEqual(item.received, 0)
            item.discard()
            large = 10 * 1024**3
            available.free = files.DISK_RESERVE + large
            self.assertEqual(self.incoming(["large"], 1, large).expected_bytes, large)

    @unittest.skipUnless(os.name == "nt", "Windows local volume classification")
    def test_cache_rejects_nonlocal_storage_before_creating_it(self):
        import win_io
        with patch.object(win_io, "is_local_drive", return_value=False):
            with self.assertRaisesRegex(files.TransferError, "local drive"):
                self.incoming(["item"], 1, 0)
        self.assertFalse(self.cache.exists())

    def test_native_drop_copy_marker_and_text_suppression_without_system_clipboard(self):
        import ctypes
        module_spec = importlib.util.spec_from_file_location("native_test", SRC / "win_io.py")
        native = importlib.util.module_from_spec(module_spec)
        with patch.object(ctypes, "WinDLL", create=True):
            module_spec.loader.exec_module(native)
        native.clip_sequence.return_value = 7
        clipboard = native.Clipboard()
        clipboard.file_marker, clipboard.drop_effect = 102, 103
        clipboard._publish = Mock(return_value=True)
        self.assertTrue(clipboard.put_files(["C:/First", "C:/Second"], 7))
        formats, seq, _ = clipboard._publish.call_args.args
        self.assertEqual(seq, 7)
        self.assertEqual(formats[:2], [(102, b"\x01"), (103, struct.pack("<I", 1))])
        kind, raw = formats[2]
        self.assertEqual((kind, struct.unpack("<IiiII", raw[:20])), (15, (20, 0, 0, 0, 1)))
        self.assertEqual(raw[20:].decode("utf-16-le"), "C:/First\0C:/Second\0\0")
        native.clip_sequence.return_value = 8
        native.clip_open.return_value = True
        native.clip_available.side_effect = lambda fmt: fmt in (13, 15, 102)
        self.assertEqual(clipboard.file_selection(0, True), (0, None, False))
        native.clip_open.assert_not_called()
        self.assertIsNone(clipboard.poll())
        self.assertEqual(clipboard.file_selection(7), (8, None, True))
        native.clip_get.assert_not_called()


class Capture:
    def __init__(self, **_):
        self.local_cursor = False
        self.rect, self.info = (0, 0, 640, 480), {}
        self.stopped = threading.Event()

    def __enter__(self):
        return self

    def read(self, _):
        self.stopped.wait(10)
        return b""

    def close(self):
        self.stopped.set()


class Audio:
    name = "Test remote speakers"
    family = "steam"

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def read(self):
        time.sleep(.01)
        return b""


class ChannelTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.clip = Clipboard()
        self.cache = self.root / "FileClipboard"
        self.ident = Identity(self.root / "Identity")
        self.token = self.ident.pair(self.ident.issue_pin(), "first")
        self.status = []
        self.server = transport.Server(self.ident, "127.0.0.1", lambda *args: self.status.append(args), 0)
        fake_input = lambda _: types.SimpleNamespace(clipboard=self.clip, close=lambda: None)
        # Source file access on Windows still uses the actual native handle verification.
        native = __import__("win_io") if os.name == "nt" else types.SimpleNamespace()
        self.enterContext(patch.object(native, "InputSession", fake_input, create=True))
        self.enterContext(patch.dict(sys.modules, {"win_io": native, "audio_io": types.SimpleNamespace(DesktopAudio=Audio)}))
        self.enterContext(patch.object(transport.video, "VideoSession", Capture))
        await self.server.start()
        self.addAsyncCleanup(self.server.stop)

    async def connect(self):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        port = self.server.server.sockets[0].getsockname()[1]
        reader, writer = await asyncio.open_connection("127.0.0.1", port, ssl=ctx)
        certificate = writer.get_extra_info("ssl_object").getpeercert(binary_form=True)
        self.assertEqual(hashlib.sha256(certificate).hexdigest(), self.ident.fingerprint)
        self.addCleanup(writer.close)
        return reader, transport.Channel(writer)

    async def message(self, reader):
        kind, message = await asyncio.wait_for(transport.read_frame(reader, files=True), 5)
        self.assertEqual(kind, b"J")
        return message

    async def start(self, enabled=True):
        reader, channel = await self.connect()
        await channel.json({"op": "start", "token": self.token, "file_clipboard": enabled})
        reply = await self.message(reader)
        self.assertEqual(reply["op"], "ready")
        return reader, channel, reply

    async def auxiliary(self, nonce, token=None):
        reader, channel = await self.connect()
        await channel.json({"op": "files", "token": token or self.token, "session": nonce})
        return reader, channel, await self.message(reader)

    async def wait_for(self, predicate):
        async with asyncio.timeout(5):
            while not predicate():
                await asyncio.sleep(.01)

    async def test_session_token_nonce_exclusivity_and_legacy(self):
        main, control, ready = await self.start(False)
        self.assertNotIn("file_clipboard", ready)
        self.assertNotIn("file_session", ready)
        self.assertEqual((await self.auxiliary("0"*32))[2]["op"], "error")
        await control.json({"op": "stop"})
        self.assertEqual(await asyncio.wait_for(main.read(), 5), b"")
        main, control, ready = await self.start()
        nonce = ready["file_session"]
        self.assertRegex(nonce, "^[0-9a-f]{32}$")
        self.assertEqual(ready["file_clipboard"], 1)
        other = self.ident.pair(self.ident.issue_pin(), "second")
        for invalid_nonce, token in ((nonce, other), (nonce, "invalid"), ("0"*32, self.token)):
            self.assertEqual((await self.auxiliary(invalid_nonce, token))[2]["op"], "error")
        data, channel, result = await self.auxiliary(nonce)
        self.assertEqual(result, {"op": "files_ready", "version": 1})
        self.assertEqual((await self.auxiliary(nonce))[2]["op"], "error")
        channel.writer.close()
        await self.wait_for(lambda: self.server.files.link is None)
        data, _, result = await self.auxiliary(nonce)
        self.assertEqual(result["op"], "files_ready")
        await control.json({"op": "stop"})
        self.assertEqual(await asyncio.wait_for(main.read(), 5), b"")
        self.assertEqual(await asyncio.wait_for(data.read(), 5), b"")
        self.assertEqual((await self.auxiliary(nonce))[2]["op"], "error")
        _, _, new = await self.start()
        self.assertNotEqual(new["file_session"], nonce)
        self.assertEqual((await self.auxiliary(nonce))[2]["op"], "error")

    async def test_unpaired_capabilities_and_start_have_machine_readable_code(self):
        for operation in ("capabilities", "start"):
            reader, channel = await self.connect()
            await channel.json({"op": operation, "token": "invalid"})
            self.assertEqual(await self.message(reader), {"op": "error", "message": "Pair this Mac with Pulse first.",
                                                         "code": "pairing_required"})

    async def test_receive_multiselection_verify_and_no_echo(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        info = offer(["Tree", "Another.txt"], 4, 3)
        await channel.json(info)
        for name in ("Tree", "Tree/Empty"):
            await channel.json({"op": "entry", "kind": "dir", "path": name})
        for name, content in (("Tree/é漢.txt", b"abc"), ("Another.txt", b"")):
            await channel.json({"op": "entry", "kind": "file", "path": name, "size": len(content)})
            if content:
                await channel.send(b"F", content)
            await channel.json({"op": "file_end", "sha256": hashlib.sha256(content).hexdigest()})
        await channel.json({"op": "complete", "id": info["id"]})
        self.assertEqual(await self.message(data), {"op": "receipt", "id": info["id"], "ok": True})
        tree, another = self.clip.current_file_paths()
        self.assertEqual([tree.name, another.name], info["roots"])
        self.assertTrue((tree / "Empty").is_dir())
        self.assertEqual((tree / "é漢.txt").read_bytes(), b"abc")
        self.assertEqual(another.read_bytes(), b"")
        self.clip.local(tree, another)  # A clipboard manager removed the format marker.
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(data.read(1), .3)

    async def test_unknown_baseline_never_enumerates_existing_paths(self):
        before = self.root / "Before"
        before.touch()
        self.clip.paths, self.clip.number = [before], 0
        _, _, ready = await self.start()
        with patch.object(self.clip, "current_file_paths", side_effect=AssertionError("attach read clipboard")) as peek:
            data, channel, _ = await self.auxiliary(ready["file_session"])
            self.clip.number = 1  # Existing contents become visible; no user copy took place.
            await self.wait_for(lambda: self.server.files.sequence == 1)
            with self.assertRaises(TimeoutError):
                await asyncio.wait_for(data.read(1), .3)
            self.assertEqual(self.clip.file_reads, 0)
            self.assertFalse(self.cache.exists())
            after = self.root / "After"
            after.touch()
            self.clip.local(after)
            self.assertEqual((await self.message(data))["roots"], ["After"])
            peek.assert_not_called()

    async def test_cleanup_starts_only_after_change_and_keeps_marked_publication(self):
        saved, old = [self.cache / ("ready-" + str(uuid.uuid4())) for _ in range(2)]
        past = time.time() - 8 * 24 * 3600
        for item in (saved, old):
            item.mkdir(parents=True)
            (item / "part").touch()
            os.utime(item, (past, past))
        _, _, ready = await self.start()
        data, _, _ = await self.auxiliary(ready["file_session"])
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(data.read(1), .25)
        self.assertEqual(self.clip.file_reads, 0)
        self.assertTrue(old.exists())
        self.assertTrue(self.clip.put_files([saved / "part"], self.clip.sequence()))
        await self.wait_for(lambda: not old.exists())
        self.assertTrue(saved.is_dir())
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(data.read(1), .25)

    async def test_remote_publication_drops_old_retry_on_reconnect(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        local = self.root / "Local"
        local.touch()
        self.clip.local(local)
        first = await self.message(data)
        self.assertEqual(first["roots"], ["Local"])
        while (await self.message(data))["op"] != "complete":
            pass
        # A pending outgoing receipt crosses a newer incoming clipboard publication.
        latest = offer(["Newer"], 1, 0)
        await channel.json(latest)
        await channel.json({"op": "entry", "kind": "dir", "path": "Newer"})
        await channel.json({"op": "complete", "id": latest["id"]})
        self.assertTrue((await self.message(data))["ok"])
        session = self.server.files
        await self.wait_for(lambda: session.pending is None and session.sequence == self.clip.sequence())
        self.assertTrue(session.link.offer_in_flight)  # Still waiting for the outgoing receipt.
        channel.writer.close()
        await self.wait_for(lambda: session.link is None)
        data, _, _ = await self.auxiliary(ready["file_session"])
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(data.read(1), .25)

    async def test_crossed_publication_preserves_outgoing_payload(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        local = self.root / "Local.bin"
        payload = bytes(range(256)) * 1025
        local.write_bytes(payload)
        open_file = files.open_source
        resume_payload = threading.Event()
        def held_open(entry):
            if not resume_payload.wait(5):
                raise TimeoutError("test gate")
            return open_file(entry)
        with patch("file_channel.open_source", side_effect=held_open):
            self.clip.local(local)
            out = await self.message(data)
            self.assertEqual(out["roots"], ["Local.bin"])
            try:
                incoming = offer(["Remote"], 1, 0)
                await channel.json(incoming)
                await channel.json({"op":"entry", "kind":"dir", "path":"Remote"})
                await channel.json({"op":"complete", "id":incoming["id"]})
                self.assertTrue((await self.message(data))["ok"])
                s = self.server.files
                await self.wait_for(lambda: s.sequence == self.clip.sequence() and s.pending is None)
                self.assertTrue(s.link.offer_in_flight)
            finally:
                resume_payload.set()
            self.assertEqual((await self.message(data))["op"], "entry")
            copied = bytearray()
            while len(copied) < len(payload):
                kind, block = await asyncio.wait_for(transport.read_frame(data, files=True), 3)
                self.assertEqual(kind, b"F")
                copied.extend(block)
            self.assertEqual(bytes(copied), payload)
            self.assertEqual(await self.message(data), {"op":"file_end", "sha256":hashlib.sha256(payload).hexdigest()})
            self.assertEqual(await self.message(data), {"op":"complete", "id":out["id"]})
            await channel.json({"op":"receipt", "id":out["id"], "ok":True})
            await self.wait_for(lambda: s.link.sender is None)
            self.assertEqual([p.name for p in self.clip.current_file_paths()], ["Remote"])

    async def test_remote_change_during_local_preparation_never_sends_stale_offer(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        local = self.root / "Local"
        local.touch()
        preparing, resume = threading.Event(), threading.Event()
        def held_selection(*args):
            preparing.set()
            if not resume.wait(5):
                raise TimeoutError("test gate")
            return files.inspect_selection(*args)
        with patch("file_channel.inspect_selection", side_effect=held_selection):
            self.clip.local(local)
            try:
                self.assertTrue(await asyncio.to_thread(preparing.wait, 3))
                incoming = offer(["Remote"], 1, 0)
                await channel.json(incoming)
                await channel.json({"op":"entry", "kind":"dir", "path":"Remote"})
                await channel.json({"op":"complete", "id":incoming["id"]})
                self.assertTrue((await self.message(data))["ok"])
            finally:
                resume.set()
            s = self.server.files
            await self.wait_for(lambda: s.pending is None and s.link.sender is None)
            with self.assertRaises(TimeoutError):
                await asyncio.wait_for(data.read(1), .25)

    async def test_new_user_copy_supersedes_older_outgoing_selection(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        old, latest = [self.root / name for name in ("Old", "Latest")]
        old.touch()
        latest.touch()
        self.clip.local(old)
        first = await self.message(data)
        self.assertEqual(first["roots"], ["Old"])
        while (await self.message(data))["op"] != "complete":
            pass
        # New user intent wins even while the first offer awaits its own receipt.
        self.clip.local(latest)
        later = await self.message(data)
        self.assertEqual(later["roots"], ["Latest"])
        self.assertNotEqual(later["id"], first["id"])
        await channel.json({"op":"receipt", "id":first["id"], "ok":True})
        while (await self.message(data))["op"] != "complete":
            pass
        await channel.json({"op":"receipt", "id":later["id"], "ok":True})
        await self.wait_for(lambda: self.server.files.pending is None)
        self.assertEqual(self.clip.current_file_paths(), [latest])

    async def test_abort_disconnection_and_newer_clipboard(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        for action in ("abort", "disconnect", "changed"):
            selection = offer(["part"], 1, 2)
            await channel.json(selection)
            await channel.json({"op": "entry", "kind": "file", "path": "part", "size": 2})
            await channel.send(b"F", b"x")
            await self.wait_for(lambda: any(self.cache.glob("incoming-*/part")))
            if action == "abort":
                await channel.json({"op": "abort", "id": selection["id"], "message": "Canceled."})
            elif action == "disconnect":
                channel.writer.close()
                await self.wait_for(lambda: self.server.files.link is None)
                data, channel, _ = await self.auxiliary(ready["file_session"])
            else:
                self.clip.local()  # A newer local text selection wins over the in-progress file.
                await channel.send(b"F", b"y")
                await channel.json({"op": "file_end", "sha256": hashlib.sha256(b"xy").hexdigest()})
                await channel.json({"op": "complete", "id": selection["id"]})
                receipt = await self.message(data)
                self.assertFalse(receipt["ok"])
                self.assertIn("newer", receipt["message"])
            await self.wait_for(lambda: not any(self.cache.iterdir()))
        self.assertEqual(self.clip.current_file_paths(), [])

    async def test_simultaneous_transfers_and_bounded_outgoing_payloads(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        incoming = offer(["Incoming"], 1, 2)
        await channel.json(incoming)
        await channel.json({"op": "entry", "kind": "file", "path": "Incoming", "size": 2})
        await channel.send(b"F", b"1")
        await self.wait_for(lambda: any(self.cache.glob("incoming-*/Incoming")))
        folder = self.root / "Out"
        folder.mkdir()
        (folder / "Empty").mkdir()
        empty = self.root / "Other"
        empty.touch()
        chunk = b"x" * files.BLOCK
        expected = hashlib.sha256()
        with (folder / "漢.bin").open("wb") as stream:
            for _ in range(35):
                stream.write(chunk)
                expected.update(chunk)
            stream.write(b"x")
            expected.update(b"x")
        self.clip.local(folder, empty)
        outgoing = await self.message(data)
        self.assertEqual((outgoing["roots"], outgoing["entries"], outgoing["bytes"]),
                         (["Out", "Other"], 4, 35*files.BLOCK + 1))
        # An abort from the peer addresses its own send direction only.
        await channel.json({"op": "abort", "id": outgoing["id"], "message": "Irrelevant."})
        counts, hashes = [], []
        observed = hashlib.sha256()
        while True:
            kind, message = await asyncio.wait_for(transport.read_frame(data, files=True), 5)
            if kind == b"F":
                counts.append(len(message))
                observed.update(message)
            elif message["op"] == "file_end":
                hashes.append(message["sha256"])
            elif message["op"] == "complete":
                break
        self.assertEqual(max(counts), files.BLOCK)
        self.assertEqual(sum(counts), outgoing["bytes"])
        self.assertEqual(observed.digest(), expected.digest())
        self.assertCountEqual(hashes, [expected.hexdigest(), hashlib.sha256(b"").hexdigest()])
        await channel.json({"op": "receipt", "id": outgoing["id"], "ok": True})
        await self.wait_for(lambda: any("copied to the Echo" in text for _, text in self.status))
        await channel.send(b"F", b"2")
        await channel.json({"op": "file_end", "sha256": hashlib.sha256(b"12").hexdigest()})
        await channel.json({"op": "complete", "id": incoming["id"]})
        self.assertFalse((await self.message(data))["ok"])  # The local selection changed after this offer.
        self.assertEqual(self.clip.current_file_paths(), [folder, empty])

    async def test_bad_hash_isolated_to_one_direction(self):
        _, _, ready = await self.start()
        data, channel, _ = await self.auxiliary(ready["file_session"])
        info = offer(["Unsafe"], 1, 1)
        await channel.json(info)
        await channel.json({"op": "entry", "kind": "file", "path": "Unsafe", "size": 1})
        await channel.send(b"F", b"x")
        await channel.json({"op": "file_end", "sha256": "0"*64})
        receipt = await self.message(data)
        self.assertEqual((receipt["id"], receipt["ok"]), (info["id"], False))
        await channel.json({"op": "complete", "id": info["id"]})
        self.assertEqual(list(self.cache.iterdir()), [])
        info = offer(["Empty"], 1, 0)
        await channel.json(info)
        await channel.json({"op": "entry", "kind": "dir", "path": "Empty"})
        await channel.json({"op": "complete", "id": info["id"]})
        self.assertTrue((await self.message(data))["ok"])


if __name__ == "__main__":
    unittest.main()
