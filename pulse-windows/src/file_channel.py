"""A separately authenticated, full-duplex stream for the active desktop's file clipboard."""
import asyncio
import contextlib
import hashlib
import hmac
import json
import os
import secrets
import threading
import uuid
from pathlib import Path

from file_clipboard import (BLOCK, Incoming, TransferError, clean_cache, fingerprint,
                            inspect_selection, open_source, transfer_id)


def public_error(exc):
    return str(exc) if isinstance(exc, TransferError) else "The file selection could not be read or saved."


async def disk(function, *args, undo=None):
    """A canceled task must not close a stream or delete a directory its worker still uses."""
    result = asyncio.get_running_loop().run_in_executor(None, function, *args)
    try:
        return await asyncio.shield(result)
    except asyncio.CancelledError:
        try:
            value = await result
        except Exception:
            pass
        else:
            if undo is not None:
                await asyncio.to_thread(undo, value)
        raise


class FileSession:
    def __init__(self, token, clipboard, cache, status):
        self.nonce = secrets.token_hex(16)
        self.token_digest = hashlib.sha256(token.encode()).digest()
        self.clipboard, self.cache, self.status = clipboard, cache, status
        self.sequence = clipboard.sequence()
        self.pending = None
        self.cache_cleaned = False
        self.closed = False
        self.link = None

    def allows(self, token, nonce):
        return (not self.closed and isinstance(token, str) and len(token) <= 100
                and isinstance(nonce, str) and nonce.isascii()
                and hmac.compare_digest(nonce, self.nonce)
                and hmac.compare_digest(hashlib.sha256(token.encode()).digest(), self.token_digest))

    async def attach(self, token, nonce, reader, channel, read_frame):
        if not self.allows(token, nonce):
            raise TransferError("File clipboard is unavailable for this desktop session.")
        if self.link is not None:
            raise TransferError("The file clipboard is already connected.")
        link = FileLink(self, reader, channel, read_frame)
        self.link = link
        try:
            await channel.json({"op": "files_ready", "version": 1})
            await link.run()
        finally:
            self.link = None
            link.done.set()

    async def close(self):
        self.closed = True
        self.pending = None
        link = self.link
        if link is not None:
            link.disabled.set()
            link.channel.writer.close()
            await link.done.wait()


class FileLink:
    def __init__(self, session, reader, channel, read_frame):
        self.session = session
        self.reader, self.channel, self.read_frame = reader, channel, read_frame
        self.done = asyncio.Event()
        self.disabled = threading.Event()
        self.stopping = False
        self.sender = self.sender_stop = self.out_id = self.reply = None
        self.offer_in_flight = False
        self.in_id = self.incoming = None

    def status(self, message):
        self.session.status("notice", message)

    async def run(self):
        jobs = [asyncio.create_task(self.receive()), asyncio.create_task(self.watch())]
        try:
            finished, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
            for job in finished:
                job.result()
        finally:
            self.stopping = True
            self.disabled.set()
            self.channel.writer.close()
            for job in jobs:
                job.cancel()
            await asyncio.gather(*jobs, return_exceptions=True)
            await self.stop_sender()
            await self.discard()

    async def stop_sender(self):
        if self.sender is not None:
            self.sender_stop.set()
            self.sender.cancel()
            await asyncio.gather(self.sender, return_exceptions=True)
            self.sender = self.sender_stop = None

    async def watch(self):
        s = self.session
        while True:
            if not s.sequence:
                # A zero Windows sequence is unavailable. The first real generation is the
                # baseline, never authorisation to read the pre-existing clipboard.
                s.sequence = s.clipboard.sequence()
                await asyncio.sleep(.12)
                continue
            try:
                sequence, paths, remote = await disk(s.clipboard.file_selection, s.sequence, not s.cache_cleaned)
                observed = True
            except (ValueError, OSError):
                sequence, paths, remote = s.clipboard.sequence(), None, False
                observed = False
                self.status("The local file selection is unavailable.")
            if sequence and sequence != s.sequence:
                s.sequence = sequence
                s.pending = None
                if paths and any(Path(path).is_relative_to(s.cache) for path in paths):
                    remote = True  # Clipboard managers may strip the native publication marker.
                if not remote or not self.offer_in_flight:
                    await self.stop_sender()
                if paths and not remote:
                    s.pending = (sequence, paths)
                if observed and not s.cache_cleaned:
                    try:
                        protected = list(paths or ())
                        if self.incoming is not None and self.incoming.folder is not None:
                            protected.append(self.incoming.folder)
                        await disk(clean_cache, s.cache, protected)
                        s.cache_cleaned = True
                    except (ValueError, OSError):
                        pass  # Retry maintenance on another clipboard change.
            if self.sender is not None and self.sender.done():
                self.sender.result()
                self.sender = self.sender_stop = None
            if s.pending is not None and self.sender is None and s.clipboard.sequence() == s.pending[0]:
                self.sender_stop = threading.Event()
                self.sender = asyncio.create_task(self.send_selection(s.pending, self.sender_stop))
            await asyncio.sleep(.12)

    async def send_selection(self, pending, stop):
        identifier = str(uuid.uuid4())
        reply = asyncio.get_running_loop().create_future()
        self.out_id, self.reply = identifier, reply
        complete = False
        settled = False

        def begin_offer():
            # Called with the writer lock held, immediately before handing the offer to TLS.
            if self.session.pending is not pending or self.session.clipboard.sequence() != pending[0]:
                raise TransferError("A newer clipboard selection replaced this copy.")
            self.offer_in_flight = True

        def check_reply():
            if reply.done():
                raise TransferError("The other device did not accept the file selection.")

        try:
            roots, entries, total = await disk(inspect_selection, pending[1], stop)
            check_reply()
            offer = {"op": "offer", "id": identifier, "roots": roots, "bytes": total, "entries": len(entries)}
            if len(json.dumps(offer, ensure_ascii=False, separators=(",", ":")).encode()) > 1024*1024:
                raise TransferError("The selected root names exceed the 1 MiB file offer limit.")
            await self.channel.json(offer, before_write=begin_offer)
            self.status(f"Copying {len(entries):,} file clipboard entries to Echo…")
            for entry in entries:
                check_reply()
                message = {"op": "entry", "kind": entry.kind, "path": entry.name}
                if entry.kind == "dir":
                    await self.channel.json(message)
                    continue
                stream = await disk(open_source, entry, undo=lambda f: f.close())
                try:
                    await self.channel.json({**message, "size": entry.size})
                    digest = hashlib.sha256()
                    remaining = entry.size
                    while remaining:
                        check_reply()
                        data = await disk(stream.read, min(BLOCK, remaining))
                        check_reply()
                        if not data:
                            raise TransferError("A selected file changed during the copy.")
                        digest.update(data)
                        remaining -= len(data)
                        await self.channel.send(b"F", data)
                    if fingerprint(os.fstat(stream.fileno())) != entry.stamp:
                        raise TransferError("A selected file changed during the copy.")
                    await self.channel.json({"op": "file_end", "sha256": digest.hexdigest()})
                finally:
                    stream.close()
            check_reply()
            await self.channel.json({"op": "complete", "id": identifier})
            complete = True
            accepted = await asyncio.wait_for(reply, 60)
            if not accepted:
                raise TransferError("The other device did not accept the file selection.")
            settled = True
            self.status("Files copied to the Echo clipboard.")
        except asyncio.CancelledError:
            raise
        except (ConnectionError, TimeoutError):
            self.channel.writer.close()  # Preserve the latest local copy for reconnection.
        except (OSError, ValueError) as exc:
            settled = True
            self.status(public_error(exc))
        finally:
            if self.offer_in_flight and not complete and not self.stopping and not self.session.closed:
                with contextlib.suppress(OSError, ValueError, TimeoutError):
                    await self.channel.json({"op": "abort", "id": identifier, "message": "File copy ended."})
            if settled and self.session.pending is pending:
                self.session.pending = None
            self.out_id = self.reply = None
            self.offer_in_flight = False

    async def discard(self):
        incoming, self.incoming = self.incoming, None
        if incoming is not None:
            await disk(incoming.discard)

    async def receive(self):
        while True:
            packet = self.read_frame(self.reader, files=True)
            kind, msg = await asyncio.wait_for(packet, 90) if self.incoming else await packet
            op = msg.get("op") if kind == b"J" else "chunk"
            if op == "receipt":
                identifier = transfer_id(msg.get("id"))
                if type(msg.get("ok")) is not bool:
                    raise TransferError("Invalid file receipt.")
                if identifier == self.out_id and self.reply is not None and not self.reply.done():
                    self.reply.set_result(msg["ok"])
                continue
            if op == "abort":
                if transfer_id(msg.get("id")) == self.in_id:
                    await self.discard()
                    self.in_id = None
                continue
            if op == "offer":
                if self.incoming is not None:
                    raise TransferError("A file selection is already being received.")
                self.in_id = transfer_id(msg.get("id"))
            elif op not in ("entry", "chunk", "file_end", "complete") or self.in_id is None:
                raise TransferError("Unexpected file clipboard message.")
            elif op == "complete" and transfer_id(msg.get("id")) != self.in_id:
                raise TransferError("Invalid file completion ID.")
            elif self.incoming is None:
                # A negative receipt may cross already queued frames in the other direction.
                if op == "complete":
                    self.in_id = None
                continue
            try:
                if op == "offer":
                    generation = self.session.clipboard.sequence()
                    self.incoming = await disk(Incoming, msg, self.session.cache, generation,
                                               undo=lambda item: item.discard())
                    self.status(f"Receiving {self.incoming.expected_entries:,} file clipboard entries from Echo…")
                elif op == "entry":
                    await disk(self.incoming.entry, msg)
                elif op == "chunk":
                    if kind != b"F":
                        raise TransferError("Invalid file content frame.")
                    await disk(self.incoming.chunk, msg)
                elif op == "file_end":
                    await disk(self.incoming.file_end, msg)
                else:
                    await disk(self.incoming.publish, self.in_id, self.session.clipboard,
                               lambda: not self.disabled.is_set())
                    # The two active directions are independent. Supersede the previous local
                    # retry without erasing a newer local copy made just after publication.
                    pending = self.session.pending
                    if pending is not None and pending[0] == self.incoming.sequence:
                        self.session.pending = None
                    self.incoming = None
                    await self.channel.json({"op": "receipt", "id": self.in_id, "ok": True})
                    self.in_id = None
                    self.status("Files copied to the Windows clipboard.")
            except (ValueError, OSError) as exc:
                await self.discard()
                reason = public_error(exc)
                await self.channel.json({"op": "receipt", "id": self.in_id, "ok": False, "message": reason})
                self.status(reason)
                if op == "complete":
                    self.in_id = None
