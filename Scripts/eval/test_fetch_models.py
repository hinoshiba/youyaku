"""Exercise the evaluation cache with synthetic bytes and no network access."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import fetch_models


class EvaluationCacheTests(unittest.TestCase):
    body = b"GGUF" + b"fixture" * 195_000

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.model = {
            "name": "test.gguf", "bytes": len(self.body),
            "sha256": hashlib.sha256(self.body).hexdigest(),
            "url": "https://huggingface.co/example/model/resolve/" + "a" * 40 + "/test.gguf",
            "ci": True,
        }
        self.target = self.folder / self.model["name"]
        self.offsets = []
        curl = patch.object(fetch_models.subprocess, "run", side_effect=self.transfer)
        self.curl = curl.start()
        self.addCleanup(curl.stop)

    def transfer(self, command, check):
        self.assertTrue(check)
        self.assertEqual(command[0], "curl")
        self.assertEqual(command[-1], self.model["url"])
        self.assertEqual(command[command.index("--proto-redir") + 1], "=https")
        self.assertEqual(command[command.index("-C") + 1], "-")
        path = Path(command[command.index("-o") + 1])
        self.assertNotEqual(path.suffix, ".gguf")
        offset = path.stat().st_size
        self.offsets.append(offset)
        with path.open("ab") as output:
            output.write(self.body[offset:])

    def fetch(self):
        fetch_models.fetch(self.folder, self.model)

    def test_cache_hit_requires_the_full_digest(self):
        self.target.write_bytes(self.body)
        self.fetch()
        self.curl.assert_not_called()
        self.target.write_bytes(self.body[:-1] + b"x")
        self.fetch()
        self.assertEqual(self.target.read_bytes(), self.body)
        self.assertEqual(self.offsets, [0])
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o600)

    def test_interrupted_transfer_resumes_outside_the_model_glob(self):
        def interrupt(command, check):
            Path(command[command.index("-o") + 1]).write_bytes(self.body[:333])
            raise subprocess.CalledProcessError(18, command)
        self.curl.side_effect = interrupt
        with self.assertRaises(subprocess.CalledProcessError):
            self.fetch()
        self.assertFalse(list(self.folder.glob("*.gguf")))
        self.curl.side_effect = self.transfer
        self.fetch()
        self.assertEqual(self.offsets, [333])
        self.assertEqual(self.target.read_bytes(), self.body)
        self.assertEqual(list(self.folder.iterdir()), [self.target])

    def test_bad_legacy_prefix_restarts_once(self):
        self.target.write_bytes(b"GGUFbroken")
        self.fetch()
        self.assertEqual(self.offsets, [10, 0])
        self.assertEqual(self.target.read_bytes(), self.body)

    def test_server_without_range_support_can_start_cleanly(self):
        def reject_resume(command, check):
            if Path(command[command.index("-o") + 1]).stat().st_size:
                raise subprocess.CalledProcessError(33, command)
            self.transfer(command, check)
        self.target.write_bytes(self.body[:64])
        self.curl.side_effect = reject_resume
        self.fetch()
        self.assertEqual(self.curl.call_count, 2)
        self.assertEqual(self.target.read_bytes(), self.body)

    def test_invalid_transfer_preserves_previous_file(self):
        previous = b"GGUF" + b"old" * len(self.body)
        self.target.write_bytes(previous)
        for response in (self.body[:-1], self.body[:-1] + b"x"):
            def corrupt(command, check):
                Path(command[command.index("-o") + 1]).write_bytes(response)
            self.curl.side_effect = corrupt
            with self.assertRaisesRegex(ValueError, "Integrity"):
                self.fetch()
            self.assertEqual(self.target.read_bytes(), previous)

    def test_unexpected_directory_and_links_are_preserved(self):
        self.target.mkdir()
        with self.assertRaises(ValueError):
            self.fetch()
        self.target.rmdir()
        other = self.folder / "unrelated"
        other.write_bytes(b"untouched")
        self.target.symlink_to(other)
        with self.assertRaises(ValueError):
            self.fetch()
        self.target.unlink()
        partial = self.folder / (".download-" + self.model["sha256"] + ".part")
        partial.symlink_to(other)
        with self.assertRaises(OSError):
            self.fetch()
        self.assertEqual(other.read_bytes(), b"untouched")
        self.curl.assert_not_called()

    def test_reject_incomplete_unpinned_or_duplicate_catalog_before_transfer(self):
        manifest = self.folder / "models.json"
        manifest.write_text(json.dumps([self.model]))
        self.assertEqual(fetch_models.read_catalog(manifest), [self.model])
        for bad in ([], [self.model, self.model], [dict(self.model, sha256="")],
                    [dict(self.model, name="../outside.gguf")], [dict(self.model, bytes=True)],
                    [dict(self.model, url=self.model["url"].replace("a" * 40, "main"))]):
            manifest.write_text(json.dumps(bad))
            with self.assertRaises(ValueError):
                fetch_models.read_catalog(manifest)
        self.curl.assert_not_called()


if __name__ == "__main__":
    unittest.main()
