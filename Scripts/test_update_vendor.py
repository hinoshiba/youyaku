from datetime import datetime, timedelta, timezone
import unittest
from unittest.mock import patch

import update_vendor as vendor


NOW = datetime(2026, 12, 24, tzinfo=timezone.utc)
OLD = (NOW - timedelta(days=14)).isoformat()
RECENT = (NOW - timedelta(days=14) + timedelta(seconds=1)).isoformat()


def release(tag, name, published=OLD, updated=OLD):
    return dict(tag_name=tag, draft=False, prerelease=False, published_at=published,
                assets=[dict(name=name, state="uploaded", updated_at=updated, digest="sha256:" + "a" * 64)])


class VendorUpdates(unittest.TestCase):
    def test_llama_requires_complete_universal_and_ios_slices(self):
        mac = dict(SupportedPlatform="macos", SupportedArchitectures=["arm64", "x86_64"],
                   LibraryIdentifier="macos-arm64_x86_64", BinaryPath="llama.framework/Versions/A/llama")
        phone = dict(SupportedPlatform="ios", SupportedArchitectures=["arm64"],
                     LibraryIdentifier="ios-arm64", BinaryPath="llama.framework/llama")
        simulator = dict(SupportedPlatform="ios", SupportedPlatformVariant="simulator",
                         SupportedArchitectures=["arm64", "x86_64"],
                         LibraryIdentifier="ios-arm64_x86_64-simulator", BinaryPath="llama.framework/llama")
        metadata = dict(AvailableLibraries=[mac, phone, simulator])
        files = set()
        for entry in metadata["AvailableLibraries"]:
            binary = f"build-apple/llama.xcframework/{entry['LibraryIdentifier']}/{entry['BinaryPath']}"
            files.update([binary, f"{binary.rpartition('/')[0]}/Headers/llama.h"])
        self.assertTrue(vendor.supports_targets(vendor.LLAMA, metadata, files))
        for filename in files:
            self.assertFalse(vendor.supports_targets(vendor.LLAMA, metadata, files - {filename}))
        self.assertFalse(vendor.supports_targets(vendor.LLAMA, dict(AvailableLibraries=[mac, phone]), files))
        thin = [dict(mac, SupportedArchitectures=[arch]) for arch in ("arm64", "x86_64")]
        self.assertFalse(vendor.supports_targets(vendor.LLAMA, dict(AvailableLibraries=thin + [phone, simulator]), files))
        simulator["SupportedArchitectures"] = ["x86_64"]
        self.assertFalse(vendor.supports_targets(vendor.LLAMA, metadata, files))

    def test_sparkle_requires_updater_tools_and_license(self):
        mac = dict(SupportedPlatform="macos", SupportedArchitectures=["arm64", "x86_64"],
                   LibraryIdentifier="macos-arm64_x86_64")
        metadata = dict(AvailableLibraries=[mac])
        root = "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B"
        files = {f"{root}/Sparkle", f"{root}/Autoupdate", f"{root}/Updater.app/Contents/MacOS/Updater",
                 "bin/sign_update", "LICENSE"}
        self.assertTrue(vendor.supports_targets(vendor.SPARKLE, metadata, files))
        for filename in files:
            self.assertFalse(vendor.supports_targets(vendor.SPARKLE, metadata, files - {filename}))

    @patch("update_vendor.subprocess.run")
    def test_digest_checked_before_reading_a_stable_build_pointer(self, download):
        def write_pointer(command, stdout, check):
            stdout.write(b"b10000\n")
        download.side_effect = write_pointer
        with self.assertRaisesRegex(ValueError, "Digest mismatch"):
            vendor.verify_download(vendor.LLAMA, "v1.0.0", "nightly-tag.txt", "a" * 64)

    def test_age_applies_to_both_release_and_asset(self):
        self.assertIsNone(vendor.eligible_asset(release("1", "file", RECENT), "file", NOW))
        self.assertIsNone(vendor.eligible_asset(release("1", "file", OLD, RECENT), "file", NOW))
        self.assertEqual(vendor.eligible_asset(release("1", "file"), "file", NOW), "a" * 64)
        pending = release("1", "file")
        pending["assets"][0]["state"] = "processing"
        self.assertIsNone(vendor.eligible_asset(pending, "file", NOW))
        draft = release("1", "file")
        draft["draft"] = True
        self.assertIsNone(vendor.eligible_asset(draft, "file", NOW))
        invalid = release("1", "file")
        invalid["assets"][0]["digest"] = None
        self.assertIsNone(vendor.eligible_asset(invalid, "file", NOW))

    @patch("update_vendor.verify_download")
    @patch("update_vendor.api")
    def test_sparkle_skips_recent_preview_and_downgrade(self, api, download):
        name = "Sparkle-for-Swift-Package-Manager.zip"
        download.return_value = True
        api.return_value = [release("2.9.9", name), release("2.10.0", name),
                            release("2.11.0", name, RECENT), release("3.0.0-beta", name),
                            dict(release("3.0.0", name), prerelease=True)]
        source = 'SPARKLE_VERSION="2.9.8"\nSPARKLE_SHA256="' + "b" * 64 + '"\n'
        updated, tag = vendor.propose(source, "sparkle", NOW)
        self.assertEqual(tag, "2.10.0")
        self.assertIn("a" * 64, updated)
        self.assertEqual(vendor.propose(updated, "sparkle", NOW), (updated, ""))
        download.assert_called_once()

    @patch("update_vendor.verify_download")
    @patch("update_vendor.api")
    def test_llama_requires_stable_pointer_and_aged_binary(self, api, download):
        refs = [{"ref": "refs/tags/v1.0.0"}]
        stable = release("v1.0.0", "nightly-tag.txt")
        build = release("b10000", "llama-b10000-xcframework.zip", updated=RECENT)
        build["prerelease"] = True
        download.side_effect = ["b10000", "b10000", "c" * 64]
        api.side_effect = [refs, stable, build]
        self.assertIsNone(vendor.candidate("llama", "b9999", NOW))
        build["assets"][0]["updated_at"] = OLD
        api.side_effect = [refs, stable, build]

        def pins(tag, release_digest, eval_digest):
            return (f'LLAMA_VERSION="{tag}"\nLLAMA_SHA256="{release_digest}"\n'
                    f'LLAMA_EVAL_SHA256="{eval_digest}"\n')

        old = pins("b9999", "b" * 64, "d" * 64)
        updated, tag = vendor.propose(old, "llama", NOW)
        self.assertEqual(tag, "b10000")
        self.assertEqual(updated, pins(tag, "a" * 64, "c" * 64))


if __name__ == "__main__":
    unittest.main()
