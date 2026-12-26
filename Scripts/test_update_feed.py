"""Offline update checks, without a signing key or real application data."""
from base64 import b64encode
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from xml.etree import ElementTree

from check_update_feed import SPARKLE, check_download, check_release, validate


class UpdateFeedTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        # RFC 8032 section 7.1, TEST 2. Only the public verification inputs.
        public = bytes.fromhex(
            "3d4017c3e843895a92b70aa74d1b7ebc"
            "9c982ccf2ec4968cc0cd55f12af4660c"
        )
        signature = bytes.fromhex(
            "92a009a9f0d4cab8720e820b5f642540"
            "a2b27b5416503f8fb3762223ebdb69da"
            "085ac1e43e15996e458f3613d0f11d8c"
            "387b2eaeb4302aeeb00d291612bb0c00"
        )
        self.dmg = self.directory / "Youyaku.dmg"
        self.dmg.write_bytes(b"\x72")
        self.info = dict(SUVerifyUpdateBeforeExtraction=True, SUAllowsPackageUpdates=False,
                         SUAllowsAutomaticUpdates=False, SUPublicEDKey=b64encode(public).decode(),
                         SUFeedURL="https://example.invalid/appcast.xml", CFBundleVersion="42",
                         CFBundleShortVersionString="1.2.3")
        self.url = "https://github.com/hinoshiba/youyaku/releases/download/v1.2.3/Youyaku.dmg"
        (self.directory / "version.txt").write_text("1.2.3\n")
        self.xml = self.directory / "appcast.xml"
        channel = ElementTree.Element("channel")
        ElementTree.SubElement(channel, "link").text = self.info["SUFeedURL"]
        self.item = ElementTree.SubElement(channel, "item")
        ElementTree.SubElement(self.item, SPARKLE + "version").text = "42"
        ElementTree.SubElement(self.item, SPARKLE + "shortVersionString").text = "1.2.3"
        self.asset = ElementTree.SubElement(self.item, "enclosure", url=self.url, length="1")
        self.asset.set(SPARKLE + "edSignature", b64encode(signature).decode())
        self.root = ElementTree.Element("rss")
        self.root.append(channel)

    def release(self):
        ElementTree.ElementTree(self.root).write(self.xml)
        return validate(self.directory, self.info)

    def test_staged_asset(self):
        check_release(self.info, self.release(), self.dmg)

    def test_reject_same_length_substitution(self):
        self.dmg.write_bytes(b"\x73")
        with self.assertRaisesRegex(ValueError, "signature"):
            check_release(self.info, self.release(), self.dmg)

    def test_reject_incomplete_asset(self):
        self.dmg.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "length"):
            check_release(self.info, self.release(), self.dmg)

    def test_only_staging_requires_matching_build(self):
        self.info.update(CFBundleVersion="43", CFBundleShortVersionString="1.2.4")
        release = self.release()
        with self.assertRaisesRegex(ValueError, "differs from Info.plist"):
            check_release(self.info, release, self.dmg)

        run = subprocess.run
        downloads = []

        def stub_download(args, **kwargs):
            if args[0] != "curl":
                return run(args, **kwargs)
            self.assertEqual(args[-1], self.url)
            self.assertNotIn("--range", args)
            self.assertEqual(args[args.index("--max-filesize") + 1], "1")
            self.assertEqual(args[args.index("--proto-redir") + 1], "=https")
            downloads.append(args[args.index("--output") + 1])
            downloads[-1].write_bytes(self.dmg.read_bytes())

        with patch("check_update_feed.subprocess.run", side_effect=stub_download):
            check_download(self.info, release)
            self.dmg.write_bytes(b"z")
            with self.assertRaisesRegex(ValueError, "signature"):
                check_download(self.info, release)
        self.assertEqual(len(downloads), 2)
        self.assertFalse(any(p.parent.exists() for p in downloads))

    def test_reject_another_channel(self):
        ElementTree.SubElement(self.root, "channel")
        with self.assertRaisesRegex(ValueError, "one appcast channel"):
            self.release()

    def test_reject_another_enclosure(self):
        ElementTree.SubElement(self.item, "enclosure", url=self.url, length="1")
        with self.assertRaisesRegex(ValueError, "one full update"):
            self.release()

    def test_reject_unexpected_host_or_invalid_size(self):
        for url, length in [("https://example.invalid/other", "1"), (self.url, "0"), (self.url, "-1")]:
            with self.subTest(url=url, length=length):
                self.asset.set("url", url)
                self.asset.set("length", length)
                with self.assertRaisesRegex(ValueError, "versioned"):
                    self.release()


if __name__ == "__main__":
    unittest.main()
