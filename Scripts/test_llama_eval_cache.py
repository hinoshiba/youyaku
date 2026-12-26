"""Offline tests for the disposable macOS evaluation checkout."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from zipfile import ZipFile, ZipInfo

from llama_eval_cache import MAC, ROOT, eval_archive


def fixture(path, entries):
    with ZipFile(path, "w") as package:
        for name, data, mode in entries:
            item = ZipInfo(name)
            item.external_attr = mode << 16
            package.writestr(item, data)


class EvalCache(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.entries = [
            (ROOT + "Info.plist", b"info", 0o100644),
            (MAC + "Versions/A/llama", b"binary", 0o100755),
            (MAC + "Versions/A/Headers/llama.h", b"header", 0o100644),
            (MAC + "Versions/Current", b"A", 0o120755),
            (MAC + "llama", b"Versions/Current/llama", 0o120755),
            (MAC + "Headers", b"Versions/Current/Headers", 0o120755),
            (ROOT + "macos-arm64_x86_64/dSYMs/data", b"symbols", 0o100644),
        ]
        for name in ("ios-arm64", "ios-arm64_x86_64-simulator"):
            base = ROOT + name + "/llama.framework/"
            self.entries += [(base + "llama", b"ios", 0o100755), (base + "Headers/llama.h", b"ios", 0o100644)]

        self.release = self.root / "release.zip"
        fixture(self.release, self.entries)
        with ZipFile(self.release) as package:
            self.archive = eval_archive(package)
        self.cache = self.root / "Vendor/llama-eval.zip"
        self.mac = self.root / "Vendor" / MAC
        self.build = self.root / "Vendor/build-apple"
        scripts = self.root / "Scripts"
        scripts.mkdir()
        shutil.copy(Path(__file__).with_name("llama_eval_cache.py"), scripts)
        source = Path(__file__).with_name("fetch-vendor.sh").read_text()
        self.fetch = scripts / "fetch-vendor.sh"
        for key, data in (("LLAMA_SHA256", self.release.read_bytes()), ("LLAMA_EVAL_SHA256", self.archive)):
            source = re.sub(rf'^{key}=".*"$', f'{key}="{hashlib.sha256(data).hexdigest()}"', source, flags=re.M)
        self.fetch.write_text(source)
        for tool, command in [
            ("curl", 'while [ "$1" != "-o" ]; do shift; done\ncp release.zip "$2"'),
            ("unzip", 'exec /usr/bin/unzip "$@"'),
        ]:
            stub = scripts / tool
            stub.write_text(f"#!/bin/sh\nset -eu\necho {tool} >> calls\n" + command + "\n")
            stub.chmod(0o700)

    def invoke(self, option="--eval-ci", success=True):
        calls = self.root / "calls"
        calls.write_text("")
        result = subprocess.run(["/bin/zsh", "-f", self.fetch, option], cwd=self.root,
                                env={"PATH": f"{self.fetch.parent}:/usr/bin:/bin"}, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stderr.decode())
        return calls.read_text().splitlines()

    def test_only_mac_files_in_stable_order(self):
        fixture(self.release, reversed(self.entries[:6]))
        with ZipFile(self.release) as package:
            self.assertEqual(eval_archive(package), self.archive)
        self.assertEqual(self.invoke(success=False), ["curl"])  # release pin still covers every slice

    def test_rejects_out_of_tree_and_conflicting_members(self):
        for entry in [(MAC + "../extra", b"x", 0o100644), (MAC + "Modules", b"../extra", 0o120755),
                      (MAC + "LLAMA", b"x", 0o100644), (MAC + "Headers/extra", b"x", 0o100644)]:
            with self.subTest(name=entry[0]):
                fixture(self.release, self.entries + [entry])
                with ZipFile(self.release) as package, self.assertRaises(ValueError):
                    eval_archive(package)

    def test_hit_needs_no_download_and_preserves_links(self):
        self.cache.parent.mkdir()
        self.cache.write_bytes(self.archive)
        self.assertEqual(self.invoke(), ["unzip"])
        self.assertTrue((self.mac / "llama").is_symlink())
        self.assertEqual((self.mac / "llama").read_bytes(), b"binary")
        self.assertFalse((self.build / ".llama-version").exists())

    def test_damaged_cache_is_rebuilt_before_extraction(self):
        self.cache.parent.mkdir()
        self.cache.write_bytes(self.archive + b"changed")
        self.cache.chmod(0o444)
        self.assertEqual(self.invoke(), ["curl", "unzip"])
        self.assertEqual(self.cache.read_bytes(), self.archive)

    def test_linked_cache_is_not_read_or_replaced(self):
        self.cache.parent.mkdir()
        external = self.root / "external.zip"
        external.write_bytes(self.archive)
        self.cache.symlink_to(external)
        self.assertEqual(self.invoke(success=False), [])
        self.assertTrue(self.cache.is_symlink())
        self.assertFalse(self.build.exists())

    def test_wrong_derived_pin_cannot_install(self):
        self.fetch.write_text(self.fetch.read_text().replace(hashlib.sha256(self.archive).hexdigest(), "0" * 64))
        self.assertEqual(self.invoke(success=False), ["curl"])
        self.assertFalse(self.cache.exists())
        self.assertFalse(self.build.exists())

    def test_eval_checkout_never_overwrites_the_full_framework(self):
        self.assertEqual(self.invoke(), ["curl", "unzip"])
        self.assertEqual(self.invoke("--ios"), ["curl", "unzip"])
        self.assertEqual(self.invoke(success=False), [])
        self.assertEqual(self.invoke("--llama-only"), [])
        self.assertTrue((self.build / ".llama-version").is_file())


if __name__ == "__main__":
    unittest.main()
