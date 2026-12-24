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
    def test_all_supported_slices_are_required(self):
        mac = dict(SupportedPlatform="macos", SupportedArchitectures=["arm64", "x86_64"])
        phone = dict(SupportedPlatform="ios", SupportedArchitectures=["arm64"])
        simulator = dict(SupportedPlatform="ios", SupportedPlatformVariant="simulator",
                         SupportedArchitectures=["arm64", "x86_64"])
        self.assertTrue(vendor.supports_targets(vendor.SPARKLE, dict(AvailableLibraries=[mac])))
        self.assertFalse(vendor.supports_targets(vendor.LLAMA, dict(AvailableLibraries=[mac, phone])))
        metadata = dict(AvailableLibraries=[mac, phone, simulator])
        self.assertTrue(vendor.supports_targets(vendor.LLAMA, metadata))
        simulator["SupportedArchitectures"] = ["x86_64"]
        self.assertFalse(vendor.supports_targets(vendor.LLAMA, metadata))

    def test_age_applies_to_both_release_and_asset(self):
        self.assertIsNone(vendor.eligible_asset(release("1", "file", RECENT), "file", NOW))
        self.assertIsNone(vendor.eligible_asset(release("1", "file", OLD, RECENT), "file", NOW))
        self.assertEqual(vendor.eligible_asset(release("1", "file"), "file", NOW), "a" * 64)
        invalid = release("1", "file")
        invalid["assets"][0]["digest"] = None
        self.assertIsNone(vendor.eligible_asset(invalid, "file", NOW))

    @patch("update_vendor.verify_download")
    @patch("update_vendor.api")
    def test_sparkle_skips_recent_preview_and_downgrade(self, api, download):
        name = "Sparkle-for-Swift-Package-Manager.zip"
        api.return_value = [release("2.9.9", name), release("2.10.0", name),
                            release("2.11.0", name, RECENT), release("3.0.0-beta", name)]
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
        download.return_value = "b10000"
        api.side_effect = [refs, stable, build]
        self.assertIsNone(vendor.candidate("llama", "b9999", NOW))
        build["assets"][0]["updated_at"] = OLD
        api.side_effect = [refs, stable, build]
        self.assertEqual(vendor.candidate("llama", "b9999", NOW), ("b10000", "a" * 64))


if __name__ == "__main__":
    unittest.main()
