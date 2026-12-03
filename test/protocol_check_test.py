"""Offline regression tests for the scheduled protocol comparison."""

import importlib.util
import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "check_protocol.py"
spec = importlib.util.spec_from_file_location("check_protocol", SCRIPT)
protocol = importlib.util.module_from_spec(spec)
spec.loader.exec_module(protocol)


class ProtocolComparisonTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repo = Path(directory.name) / "upstream"
        self.repo.mkdir()
        self.git("init", "--quiet", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        self.payload = self.repo / "store" / "clientpayload.go"
        self.payload.parent.mkdir()
        self.payload.write_text("var waVersion = WAVersionContainer{2, 3000, 100}\n")
        self.commit()
        self.worker = self.repo.parent / "sw.js"
        self.worker.write_text('{"client_revision":123}')
        self.addCleanup(patch.stopall)
        patch.object(protocol, "REVIEWED", self.git("rev-parse", "HEAD")).start()
        patch.object(protocol, "REVIEWED_WEB_REVISION", "123").start()
        patch.object(protocol, "ROOT", self.repo.parent).start()
        config = protocol.ROOT / "lib" / "ex_wapp" / "config.ex"
        config.parent.mkdir(parents=True)
        config.write_text("@default_client_version %{primary: 2, secondary: 3000, tertiary: 100}")

    def git(self, *args):
        return subprocess.check_output(["git", "-C", self.repo, *args], text=True).strip()

    def commit(self):
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "fixture")

    def check(self):
        with redirect_stdout(io.StringIO()):
            return protocol.check(str(self.repo), self.worker)

    def test_equal_snapshots_and_unrelated_changes_pass(self):
        self.assertEqual(self.check(), 0)
        (self.repo / "README.md").write_text("documentation")
        self.commit()
        self.worker.write_text(r'\"client_revision\": 123')
        self.assertEqual(self.check(), 0)

    def test_proto_changes_and_live_web_drift_are_detected_independently(self):
        self.worker.write_text('{"client_revision":124}')
        self.assertEqual(self.check(), 1)
        self.worker.write_text('{"client_revision":123}')
        proto = self.repo / "proto" / "waTest" / "test.proto"
        proto.parent.mkdir(parents=True)
        proto.write_text('syntax = "proto2";')
        self.commit()
        self.assertEqual(self.check(), 1)

    def test_upstream_version_changes_and_unreadable_sources(self):
        self.payload.write_text("var waVersion = WAVersionContainer{2, 3000, 101}")
        self.commit()
        self.assertEqual(self.check(), 1)
        self.worker.write_text("revision unavailable")
        with self.assertRaisesRegex(ValueError, "client_revision"):
            self.check()
        self.payload.write_text("unsupported upstream version declaration")
        self.commit()
        with self.assertRaisesRegex(ValueError, "whatsmeow"):
            self.check()


if __name__ == "__main__":
    unittest.main()
