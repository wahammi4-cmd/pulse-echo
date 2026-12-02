"""Exercise Echo's file channel through a loopback TLS connection and a private pasteboard."""
import hashlib
import json
import socket
import ssl
import struct
import subprocess
import tempfile
import time
import uuid
from pathlib import Path


def read_exact(stream, size):
    data = bytearray()
    while len(data) < size:
        part = stream.recv(size - len(data))
        if not part:
            raise EOFError("The test file connection closed.")
        data.extend(part)
    return bytes(data)


def receive(stream):
    kind, size = struct.unpack("!cI", read_exact(stream, 5))
    assert 0 < size <= (65536 if kind == b"F" else 1024 * 1024)
    data = read_exact(stream, size)
    return kind, json.loads(data) if kind == b"J" else data


def send(stream, op=None, **fields):
    kind, data = b"J", json.dumps({"op": op, **fields}).encode()
    stream.sendall(struct.pack("!cI", kind, len(data)) + data)


def finish_file(stream, data=b""):
    if data:
        stream.sendall(struct.pack("!cI", b"F", len(data)) + data)
    send(stream, "file_end", sha256=hashlib.sha256(data).hexdigest())


def receive_selection(stream, offer, sample):
    assert offer["op"] == "offer" and uuid.UUID(offer["id"])
    assert set(offer["roots"]) == {"FromMac", "empty.txt"}
    assert (offer["entries"], offer["bytes"]) == (4, len(sample))
    seen, current, buffer = set(), None, bytearray()
    expected = {"FromMac/data.bin": sample, "empty.txt": b""}
    chunks = 0
    while True:
        kind, item = receive(stream)
        if kind == b"F":
            assert current is not None
            buffer += item
            chunks += 1
        elif item["op"] == "entry":
            path = item["path"]
            assert current is None and path not in seen
            seen.add(path)
            if item["kind"] == "file":
                assert item["size"] == len(expected[path])
                current = path
        elif item["op"] == "file_end":
            assert buffer == expected[current]
            assert item["sha256"] == hashlib.sha256(buffer).hexdigest()
            current, buffer = None, bytearray()
        else:
            assert item == {"op": "complete", "id": offer["id"]} and current is None
            break
    assert seen == {"FromMac", "FromMac/Empty", *expected}
    assert chunks >= 3
    send(stream, "receipt", id=offer["id"].upper(), ok=True)


def wait_for(path):
    deadline = time.monotonic() + 5
    while not path.exists():
        assert time.monotonic() < deadline, f"Timed out waiting for {path.name}"
        time.sleep(.01)


def peer(stream, root, sample):
    assert receive(stream) == (b"J", {"op": "files", "token": "fixture", "session": "1234567890abcdef1234567890abcdef"})
    send(stream, "files_ready", version=1)
    kind, offer = receive(stream)
    assert kind == b"J"
    # Start an opposite-direction transfer, and acknowledge the Mac offer in its middle.
    incoming = str(uuid.uuid4()).upper()
    contents = b"from Windows"
    send(stream, "offer", id=incoming, roots=["Remote", "Blank.txt"], bytes=len(contents), entries=5)
    for path in ["Remote", "Remote/Nested", "Remote/Empty"]:
        send(stream, "entry", kind="dir", path=path)
    send(stream, "entry", kind="file", path="Remote/Nested/message.txt", size=len(contents))
    receive_selection(stream, offer, sample)
    wait_for(root / "paste-sent")
    finish_file(stream, contents)
    send(stream, "entry", kind="file", path="Blank.txt", size=0)
    finish_file(stream)
    send(stream, "complete", id=incoming.lower())
    _, receipt = receive(stream)
    assert receipt["op"] == "receipt" and receipt["id"].lower() == incoming.lower() and receipt["ok"] is True

    stale = str(uuid.uuid4())
    send(stream, "offer", id=stale, roots=["stale.txt"], bytes=0, entries=1)
    wait_for(root / "local-copy-changed")
    send(stream, "entry", kind="file", path="stale.txt", size=0)
    finish_file(stream)
    send(stream, "complete", id=stale)
    _, refusal = receive(stream)
    assert refusal["op"] == "receipt" and refusal["id"] == stale and refusal["ok"] is False
    _, second = receive(stream)
    receive_selection(stream, second, sample)


def main():
    mac = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix="echo-files-test-") as temporary:
        root = Path(temporary)
        (root / "FromMac/Empty").mkdir(parents=True)
        sample = bytes(range(256)) * 790
        (root / "FromMac/data.bin").write_bytes(sample)
        (root / "empty.txt").touch()
        certificate, key = root / "certificate.pem", root / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-keyout", key, "-out", certificate],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificate, key)
        digest = hashlib.sha256(ssl.PEM_cert_to_DER_cert(certificate.read_text())).hexdigest()
        test = root / "file-session"
        sources = [mac / "src" / name for name in ("FileClipboard.mm", "FileChannel.mm", "ClipboardFiles.mm", "Link.mm")]
        subprocess.run(["xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-fobjc-arc", "-fblocks",
                        "-mmacosx-version-min=14.0", "-Wno-deprecated-declarations", "-I", mac / "src",
                        mac / "tests/FileClipboardSession.mm", *sources, "-framework", "AppKit",
                        "-framework", "Network", "-framework", "Security", "-o", test], check=True)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(15)
            client = subprocess.Popen([test, root, str(listener.getsockname()[1]), digest])
            try:
                connection, _ = listener.accept()
                connection.settimeout(12)
                with connection, context.wrap_socket(connection, server_side=True) as stream:
                    peer(stream, root, sample)
                    assert client.wait(timeout=8) == 0
            finally:
                if client.poll() is None:
                    client.terminate()
                    client.wait(timeout=5)
            # A different fingerprint must stop TLS before the pairing token goes over the wire.
            wrong = ("1" if digest[0] == "0" else "0") + digest[1:]
            rejected = subprocess.Popen([test, root, str(listener.getsockname()[1]), wrong, "--wrong-pin"])
            try:
                connection, _ = listener.accept()
                connection.settimeout(18)
                with connection:
                    try:
                        tls = context.wrap_socket(connection, server_side=True)
                    except ssl.SSLError:
                        pass
                    else:
                        with tls:
                            assert not tls.recv(1), "The client sent authentication to an unpinned certificate."
                assert rejected.wait(timeout=20) == 0
            finally:
                if rejected.poll() is None:
                    rejected.terminate()
                    rejected.wait(timeout=5)
    print("Passed: certificate pin enforcement, native file URLs, simultaneous transfers, chunk hashes, paste acknowledgement, focus cancellation and a newer clipboard.")


if __name__ == "__main__":
    main()
