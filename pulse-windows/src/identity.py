"""Per-user TLS identity and explicit pairing for a single Pulse host."""
import datetime
import hashlib
import hmac
import json
import os
import secrets
import ssl
import threading
import time
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID


PORT = 48770


def atomic_write(path, data, *, replace=True):
    temp = path.with_name(f".{path.name}.{secrets.token_hex(8)}")
    try:
        with temp.open("xb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if replace:
            os.replace(temp, path)
        else:
            # Windows rename fails if another first launch already installed its complete identity.
            try:
                if os.name == "nt":
                    os.rename(temp, path)
                else:
                    os.link(temp, path)
            except FileExistsError:
                pass
    finally:
        temp.unlink(missing_ok=True)


class Identity:
    def __init__(self, path=None):
        self.folder = Path(path or Path(os.environ["LOCALAPPDATA"]) / "Pulse" / "Identity")
        self.folder.mkdir(parents=True, exist_ok=True)
        self.pem = self.folder / "host.pem"
        if not self.pem.exists():
            key = ec.generate_private_key(ec.SECP256R1())
            subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Pulse desktop")])
            now = datetime.datetime.now(datetime.timezone.utc)
            cert = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
                    .public_key(key.public_key()).serial_number(x509.random_serial_number())
                    .not_valid_before(now - datetime.timedelta(days=1))
                    .not_valid_after(now + datetime.timedelta(days=1825))
                    .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
                    .sign(key, hashes.SHA256()))
            atomic_write(self.pem, cert.public_bytes(serialization.Encoding.PEM) +
                         key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                           serialization.NoEncryption()), replace=False)
        cert = x509.load_pem_x509_certificate(self.pem.read_bytes())
        self.fingerprint = cert.fingerprint(hashes.SHA256()).hex()
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.minimum_version = ssl.TLSVersion.TLSv1_2
        self.context.load_cert_chain(str(self.pem))
        self.file = self.folder / "paired.json"
        self._devices = json.loads(self.file.read_text("utf-8")) if self.file.exists() else {}
        self._lock = threading.Lock()
        self._pin = ""
        self._expires = 0.0
        self._attempts = 0

    def public(self, address):
        return {"host": address, "port": PORT, "cert_sha256": self.fingerprint}

    def issue_pin(self):
        with self._lock:
            self._pin = f"{secrets.randbelow(100000000):08d}"
            self._expires = time.monotonic() + 180
            self._attempts = 0
            return self._pin

    def pin_state(self):
        with self._lock:
            seconds = max(0, int(self._expires - time.monotonic()))
            return (self._pin if seconds else "", seconds)

    def pair(self, pin, name):
        with self._lock:
            if not self._pin or time.monotonic() >= self._expires or self._attempts >= 6:
                return None
            self._attempts += 1
            if not (isinstance(pin, str) and pin.isascii() and hmac.compare_digest(pin, self._pin)):
                if self._attempts == 6:
                    self._pin, self._expires = "", 0
                return None
            token = secrets.token_urlsafe(32)
            digest = hashlib.sha256(token.encode()).hexdigest()
            name = "".join(c for c in str(name) if c.isprintable())[:64].strip() or "Echo"
            updated = dict(self._devices)
            updated[digest] = name
            atomic_write(self.file, json.dumps(updated).encode())
            self._devices = updated
            self._pin, self._expires = "", 0
            return token

    def authenticate(self, token):
        if not isinstance(token, str) or len(token) > 100:
            return None
        with self._lock:
            return self._devices.get(hashlib.sha256(token.encode()).hexdigest())

    def devices(self):
        with self._lock:
            return list(self._devices.values())

    def revoke(self):
        with self._lock:
            atomic_write(self.file, b"{}")
            self._devices = {}
            self._pin, self._expires = "", 0
