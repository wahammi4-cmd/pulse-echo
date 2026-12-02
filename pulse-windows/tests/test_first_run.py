import hashlib
import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from identity import Identity, PORT


class FirstRunTests(unittest.TestCase):
    def test_public_descriptor_and_pairing_are_specific_to_each_host(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            first = Identity(path / "first")
            second = Identity(path / "second")
            public = first.public("host.example")
            self.assertEqual(set(public), {"host", "port", "cert_sha256"})
            self.assertEqual(public["port"], PORT)
            self.assertEqual(len(bytes.fromhex(public["cert_sha256"])), 32)
            self.assertNotEqual(public["cert_sha256"], second.fingerprint)
            self.assertEqual(first.devices(), [])
            self.assertEqual(second.devices(), [])

            pin = first.issue_pin()
            self.assertRegex(pin, r"^[0-9]{8}$")
            self.assertIsNone(first.pair("invalid", "Echo"))
            token = first.pair(pin, "Echo")
            self.assertIsNotNone(token)
            self.assertIsNone(first.pair(pin, "Echo"))
            self.assertEqual(first.authenticate(token), "Echo")
            self.assertIsNone(second.authenticate(token))
            stored = json.loads(first.file.read_text("utf-8"))
            self.assertEqual(stored, {hashlib.sha256(token.encode()).hexdigest(): "Echo"})

            reopened = Identity(path / "first")
            self.assertEqual(public, reopened.public("host.example"))
            self.assertEqual(reopened.authenticate(token), "Echo")
            reopened.revoke()
            self.assertIsNone(Identity(path / "first").authenticate(token))


if __name__ == "__main__":
    unittest.main()
