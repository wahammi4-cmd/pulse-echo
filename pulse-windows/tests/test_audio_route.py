import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
import audio_io


class Guardian:
    def __init__(self, notice, result=0, terminal=None):
        self.stdin = io.BytesIO()
        if terminal is None:
            terminal = {"ok": True, "restored": True}
        self.stdout = io.BytesIO((json.dumps(notice) + "\n" + json.dumps(terminal) + "\n").encode())
        self.result = result
        self.exited = False

    def wait(self, timeout):
        if not self.stdin.closed:
            raise AssertionError("The host must release its pipe before waiting.")
        self.exited = True
        return self.result

    def poll(self):
        return self.result if self.exited else None


def loopback(name, index=4):
    return {"name": name + " [Loopback]", "index": index, "isLoopbackDevice": True,
            "defaultSampleRate": 48000, "maxInputChannels": 2}


class DesktopAudioTests(unittest.TestCase):
    endpoint = "Altavoces (Remote (Stereo))"

    def setUp(self):
        self.pa_module = MagicMock()
        self.pa_module.paInputOverflow = 2
        self.pa = self.pa_module.PyAudio.return_value
        self.stream = self.pa.open.return_value
        self.pa.get_loopback_device_info_generator.side_effect = lambda: iter(self.devices)
        self.devices = [loopback(self.endpoint + " USB", 1), loopback(self.endpoint)]
        self.notice = {"ok": True, "endpoint_id": "testing", "endpoint_name": self.endpoint, "family": "steam"}
        self.guardian = Guardian(self.notice)
        self.enterContext(patch.dict(sys.modules, {"pyaudiowpatch": self.pa_module}))
        self.enterContext(patch.object(audio_io, "_audio_helper", return_value="PulseAudio.exe"))
        self.enterContext(patch.object(audio_io.subprocess, "Popen", side_effect=lambda *a, **kw: self.guardian))

    def test_explicit_endpoint_and_packet(self):
        audio = audio_io.DesktopAudio()
        with audio:
            self.assertEqual(audio.name, self.endpoint)
            self.assertEqual(audio.family, "steam")
            options = self.pa.open.call_args.kwargs
            self.assertEqual((options["input_device_index"], options["rate"], options["channels"]), (4,48000,2))
            self.assertFalse(self.pa.get_default_wasapi_loopback.called)
            data = b"\x11\x22" * (audio_io.STEREO_BYTES // 2)
            options["stream_callback"](data, 960, {}, 0)
            self.assertEqual(data, audio.read())
        self.stream.close.assert_called_once()
        self.pa.terminate.assert_called_once()
        self.assertTrue(self.guardian.exited)
        audio.close()

    def test_ambiguous_endpoint_releases_route_without_capturing(self):
        self.devices.append(loopback(self.endpoint, 12))
        with self.assertRaisesRegex(RuntimeError, "uniquely"):
            with audio_io.DesktopAudio():
                self.fail("ambiguous sink")
        self.pa.open.assert_not_called()
        self.assertTrue(self.guardian.exited)

    def test_loopback_open_failure_releases_route(self):
        self.pa.open.side_effect = OSError("device invalidated")
        with self.assertRaisesRegex(OSError, "device invalidated"):
            with audio_io.DesktopAudio():
                self.fail("unavailable sink")
        self.assertTrue(self.guardian.exited)

    def test_route_failure_does_not_capture(self):
        self.guardian = Guardian({"ok": False, "error": "No independent render endpoint."}, result=1)
        with self.assertRaisesRegex(RuntimeError, "No independent"):
            with audio_io.DesktopAudio():
                self.fail("no route")
        self.pa_module.PyAudio.assert_not_called()

    def test_guardian_failure_ends_capture(self):
        with audio_io.DesktopAudio() as audio:
            self.guardian.exited = True
            with self.assertRaisesRegex(RuntimeError, "stopped routing"):
                audio.read()

    def test_bursts_keep_absolute_pcm_clock_without_extra_silence(self):
        now = 0.0
        emitted = 0
        # Two 20-ms callbacks arrive together every ~40 ms, with +/-3 ms jitter.
        def sleep(delay):
            nonlocal now, emitted
            now += delay
            while (emitted + 1) * .020 + (.003 if emitted % 4 == 0 else -.003) <= now:
                for _ in range(2):
                    emitted += 1
                    packet = emitted.to_bytes(2, "little") * (audio_io.STEREO_BYTES // 2)
                    callback(packet, 960, {}, 0)

        with audio_io.DesktopAudio() as audio:
            callback = self.pa.open.call_args.kwargs["stream_callback"]
            with patch.object(audio_io.time, "monotonic", side_effect=lambda: now), \
                    patch.object(audio_io.time, "sleep", side_effect=sleep):
                times = []
                for i in range(1, 102):
                    block = audio.read()
                    times.append(now)
                    self.assertEqual(block, i.to_bytes(2, "little") * (audio_io.STEREO_BYTES // 2))
            self.assertAlmostEqual(times[-1] - times[0], 2.0)
            self.assertEqual((audio.padded_frames, audio.dropped_frames, audio.source_overflows), (0, 0, 0))

    def test_network_stall_does_not_cause_a_burst(self):
        now = 0.0
        def sleep(delay):
            nonlocal now
            now += delay
        with audio_io.DesktopAudio() as audio:
            with patch.object(audio_io.time, "monotonic", side_effect=lambda: now), \
                    patch.object(audio_io.time, "sleep", side_effect=sleep):
                audio.read()
                now += .4
                audio.read()
                restart = now
                audio.read()
            self.assertAlmostEqual(now - restart, .020)
            self.assertEqual(audio.padded_frames, 3 * 960)

    def test_counts_queue_drops_and_driver_overflow_separately(self):
        with audio_io.DesktopAudio() as audio:
            callback = self.pa.open.call_args.kwargs["stream_callback"]
            for index in range(8):
                callback(bytes(audio_io.STEREO_BYTES), 960, {}, 2 if index == 6 else 0)
            self.assertEqual(audio.dropped_frames, 3 * 960)
            self.assertEqual(audio.source_overflows, 1)

    def test_read_preserves_guardian_error_through_context_cleanup(self):
        reason = "The browser is still using speakers. Windows could not restore every setting."
        self.guardian = Guardian(self.notice, result=1, terminal={"ok": False, "error": reason})
        with self.assertRaises(RuntimeError) as error:
            with audio_io.DesktopAudio() as audio:
                self.guardian.exited = True
                audio.read()
        self.assertEqual(str(error.exception), reason)
        self.assertTrue(self.guardian.stdout.closed)

    def test_close_reports_guardian_restore_error(self):
        reason = "Windows could not restore the hardware monitoring setting."
        self.guardian = Guardian(self.notice, result=1, terminal={"ok": False, "error": reason})
        with self.assertRaises(RuntimeError) as error:
            with audio_io.DesktopAudio():
                pass
        self.assertEqual(str(error.exception), reason)

    def test_occupied_virtual_cable_cannot_receive_microphone(self):
        sd = MagicMock()
        devices = []
        for name, inp, out in [("Hi-Fi Cable Input (VB-Audio Hi-Fi Cable)",0,2),
                               ("Hi-Fi Cable Output (VB-Audio Hi-Fi Cable)",2,0),
                               ("CABLE Input (VB-Audio Virtual Cable)",0,2),
                               ("CABLE Output (VB-Audio Virtual Cable)",2,0)]:
            devices.append(dict(index=len(devices), name=name, max_input_channels=inp,
                                max_output_channels=out, hostapi=0, default_samplerate=48000))
        sd.query_devices.return_value = devices
        sd.query_hostapis.return_value = [{"name":"Windows WASAPI"}]
        self.assertEqual([d[2] for d in audio_io.cable_candidates(sd, "vb-cable")], [0])
        self.assertEqual([d[2] for d in audio_io.cable_candidates(sd, "steam")], [0, 2])
        sd.query_devices.return_value = [devices[2], devices[1]]
        self.assertEqual(audio_io.cable_candidates(sd, "steam"), [])


if __name__ == "__main__":
    unittest.main()
