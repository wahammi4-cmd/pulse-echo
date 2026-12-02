"""Copy only native clipboard selections into verified, per-user staging directories."""
import hashlib
import hmac
import os
import re
import shutil
import stat
import time
import unicodedata
import uuid
from dataclasses import dataclass
from pathlib import Path


BLOCK = 65536
MAX_ENTRIES = 100_000
MAX_BYTES = (1 << 53) - 1
DISK_RESERVE = 256 * 1024 * 1024
SPACE_CHECK_BYTES = 16 * 1024 * 1024
MANAGED_FOLDER = re.compile(r"(?:incoming|ready)-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
INVALID = frozenset('<>:"/\\|?*')
DEVICE = re.compile(r"^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|CLOCK\$|(?:COM|LPT)[1-9¹²³])$", re.I)


class TransferError(ValueError):
    """A message suitable for either end of the file transfer."""


def integer(value, minimum, maximum):
    if type(value) is not int or not minimum <= value <= maximum:
        raise TransferError("Invalid file selection count or size.")
    return value


def transfer_id(value):
    if not isinstance(value, str) or len(value) != 36:
        raise TransferError("Invalid file transfer ID.")
    try:
        canonical = str(uuid.UUID(value))
    except ValueError:
        raise TransferError("Invalid file transfer ID.") from None
    if canonical != value.lower():
        raise TransferError("Invalid file transfer ID.")
    return canonical


def folded(name):
    return unicodedata.normalize("NFC", name).casefold()


def component(name):
    if not isinstance(name, str) or not name or name[-1] in " ." or name in (".", ".."):
        raise TransferError("A name in the selection is not portable.")
    if (any(ord(c) < 32 or c in INVALID for c in name)
            or DEVICE.fullmatch(name.split(".", 1)[0].rstrip(" "))):
        raise TransferError("A name in the selection is not portable.")
    try:
        count = len(name.encode("utf-16-le")) // 2
    except UnicodeError:
        raise TransferError("A file name is not valid Unicode.") from None
    if count > 255:
        raise TransferError("A file name exceeds 255 UTF-16 code units.")
    return name


def wire_path(value):
    if not isinstance(value, str) or len(value) > 32767:
        raise TransferError("Invalid relative path.")
    pieces = [component(part) for part in value.split("/")]
    if len(value.encode("utf-16-le")) // 2 > 32767:
        raise TransferError("The relative path exceeds the Windows path limit.")
    return pieces


def roots_list(names):
    if not isinstance(names, (list, tuple)) or not 1 <= len(names) <= MAX_ENTRIES:
        raise TransferError("Invalid root selection.")
    names = [component(name) for name in names]
    if len({folded(name) for name in names}) != len(names):
        raise TransferError("Selected items have conflicting root names.")
    return names


def actual_type(info):
    if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise TransferError("Links and reparse points cannot be transferred.")
    if stat.S_ISDIR(info.st_mode):
        return "dir"
    if stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
        return "file"
    raise TransferError("The selection contains a device or a linked file.")


def native(path):
    """Use extended DOS paths for local filesystem calls, never for wire names."""
    if os.name != "nt":
        return path
    return "\\\\?\\" + str(path)


def real_parent(path):
    if actual_type(os.lstat(native(path))) != "dir":
        raise TransferError("A parent directory is no longer valid.")


def checked_parents(path):
    for parent in reversed(path.parents):
        real_parent(parent)


def fingerprint(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


@dataclass(frozen=True, slots=True)
class SourceEntry:
    source: Path
    name: str
    kind: str
    stamp: tuple

    @property
    def size(self):
        return self.stamp[2] if self.kind == "file" else 0


def inspect_selection(paths, stop):
    """Snapshot metadata. Payloads are opened only when the peer is ready for a block."""
    roots = [Path(path) for path in paths]
    names = roots_list([p.name for p in roots])
    for p in roots:
        if not p.is_absolute() or ".." in p.parts:
            raise TransferError("Only absolute local clipboard selections can be sent.")
        if os.name == "nt":
            from win_io import is_local_drive
            if not is_local_drive(p):
                raise TransferError("Only files on local drives can be sent.")
        checked_parents(p)
    stack = list(reversed(list(zip(roots, names))))
    entries, known, total = [], set(), 0
    while stack:
        if stop.is_set():
            raise TransferError("File copy canceled.")
        path, name = stack.pop()
        wire_path(name)
        key = folded(name)
        if key in known:
            raise TransferError("File names collide on the destination filesystem.")
        known.add(key)
        info = os.lstat(native(path))
        kind = actual_type(info)
        entry = SourceEntry(path, name, kind, fingerprint(info))
        entries.append(entry)
        total = integer(total + entry.size, 0, MAX_BYTES)
        if kind == "dir":
            checked_parents(path)
            with os.scandir(native(path)) as children:
                for child in children:
                    if stop.is_set():
                        raise TransferError("File copy canceled.")
                    if len(entries) + len(stack) >= MAX_ENTRIES:
                        raise TransferError("A selection may contain up to 100,000 entries.")
                    child_name = component(child.name)
                    stack.append((path / child_name, name + "/" + child_name))
            if fingerprint(os.lstat(native(path))) != entry.stamp:
                raise TransferError("A directory changed while preparing the file copy.")
    return names, entries, total


def open_source(entry):
    checked_parents(entry.source)
    before = os.lstat(native(entry.source))
    if actual_type(before) != "file" or fingerprint(before) != entry.stamp:
        raise TransferError("A selected file changed before it could be read.")
    if os.name == "nt":
        from win_io import open_selected_file
        stream = open_selected_file(entry.source)
    else:
        fd = os.open(entry.source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        stream = os.fdopen(fd, "rb", buffering=0)
    try:
        opened = os.fstat(stream.fileno())
        if actual_type(opened) != "file" or fingerprint(opened) != entry.stamp:
            raise TransferError("A selected file changed before it could be read.")
        return stream
    except BaseException:
        stream.close()
        raise


def private_cache(path):
    path = Path(path)
    if not path.is_absolute() or ".." in path.parts:
        raise TransferError("The file clipboard cache is unavailable.")
    if os.name == "nt":
        from win_io import is_local_drive
        if not is_local_drive(path):
            raise TransferError("The file clipboard cache must be on a local drive.")
    for directory in [*reversed(path.parents), path]:
        try:
            real_parent(directory)
        except FileNotFoundError:
            try:
                os.mkdir(native(directory), 0o700)
            except FileExistsError:
                real_parent(directory)
    return path


def require_space(cache, remaining):
    if shutil.disk_usage(cache).free - remaining < DISK_RESERVE:
        raise TransferError("Not enough disk space to receive this selection and keep 256 MiB free.")


class Incoming:
    def __init__(self, offer, cache, sequence):
        self.id = transfer_id(offer.get("id"))
        self.names = roots_list(offer.get("roots"))
        self.root_names = set(self.names)
        self.expected_entries = integer(offer.get("entries"), len(self.names), MAX_ENTRIES)
        self.expected_bytes = integer(offer.get("bytes"), 0, MAX_BYTES)
        self.sequence = sequence
        self.cache = private_cache(cache)
        require_space(self.cache, self.expected_bytes)
        self.folder = self.cache / ("incoming-" + str(uuid.uuid4()))
        os.mkdir(native(self.folder), 0o700)
        self.seen, self.roots_seen = {}, set()
        self.declared = self.received = 0
        self.next_space_check = SPACE_CHECK_BYTES
        self.stream = self.digest = None
        self.remaining = 0

    def entry(self, msg):
        if self.stream is not None or len(self.seen) >= self.expected_entries:
            raise TransferError("Unexpected file entry.")
        if self.seen and len(self.seen) % 256 == 0:
            require_space(self.cache, self.expected_bytes - self.received)
        parts = wire_path(msg.get("path"))
        kind = msg.get("kind")
        if kind not in ("dir", "file") or parts[0] not in self.root_names:
            raise TransferError("An entry is outside the offered root selection.")
        name = "/".join(parts)
        key = folded(name)
        if key in self.seen:
            raise TransferError("Duplicate or conflicting destination path.")
        if len(parts) == 1:
            self.roots_seen.add(name)
        else:
            parent = "/".join(parts[:-1])
            if self.seen.get(folded(parent)) != (parent, "dir"):
                raise TransferError("The entry's directory has not been declared.")
        path = self.folder.joinpath(*parts)
        checked_parents(path)
        if kind == "dir":
            if "size" in msg:
                raise TransferError("A directory cannot declare a byte size.")
            os.mkdir(native(path), 0o700)
        else:
            self.remaining = integer(msg.get("size"), 0, self.expected_bytes - self.declared)
            self.declared += self.remaining
            self.stream = open(native(path), "xb")
            self.digest = hashlib.sha256()
        self.seen[key] = name, kind

    def chunk(self, data):
        if self.stream is None or not 0 < len(data) <= min(BLOCK, self.remaining):
            raise TransferError("Unexpected file content or size.")
        if self.received + len(data) >= self.next_space_check:
            require_space(self.cache, self.expected_bytes - self.received)
            self.next_space_check += SPACE_CHECK_BYTES
        if self.stream.write(data) != len(data):
            raise OSError("Incomplete write.")
        self.digest.update(data)
        self.remaining -= len(data)
        self.received += len(data)

    def file_end(self, msg):
        expected = msg.get("sha256")
        if (self.stream is None or self.remaining or not isinstance(expected, str)
                or not re.fullmatch(r"[0-9a-fA-F]{64}", expected)
                or not hmac.compare_digest(self.digest.hexdigest(), expected.lower())):
            raise TransferError("The file size or SHA-256 digest did not match.")
        self.stream.close()
        self.stream = self.digest = None

    def publish(self, identifier, clipboard, allowed=None):
        if (transfer_id(identifier) != self.id or self.stream is not None or self.received != self.expected_bytes
                or self.declared != self.received or len(self.seen) != self.expected_entries
                or self.roots_seen != self.root_names):
            raise TransferError("The file selection is incomplete.")
        require_space(self.cache, 0)
        ready = self.cache / ("ready-" + str(uuid.uuid4()))
        os.rename(native(self.folder), native(ready))
        self.folder = ready
        paths = [ready / name for name in self.names]
        if not clipboard.put_files(paths, self.sequence, allowed=allowed):
            raise TransferError("A newer local clipboard selection was kept.")
        self.folder = None  # Explorer may dereference these paths long after this connection ends.

    def discard(self):
        if self.stream is not None:
            try:
                self.stream.close()
            except OSError:
                pass
            self.stream = None
        if self.folder is not None:
            shutil.rmtree(native(self.folder), ignore_errors=True)
            self.folder = None


def clean_cache(cache, current_paths, now=None):
    """Keep published items for seven days and for as long as the clipboard refers to them."""
    if current_paths is None:
        return
    cache = private_cache(cache)
    now = time.time() if now is None else now
    protected = [Path(p) for p in current_paths]
    for item in cache.iterdir():
        if not MANAGED_FOLDER.fullmatch(item.name):
            continue
        try:
            info = item.lstat()
            if actual_type(info) != "dir" or now - info.st_mtime < 7*24*3600:
                continue
            if any(p == item or item in p.parents for p in protected):
                continue
            shutil.rmtree(native(item))
        except (TransferError, OSError):
            continue
