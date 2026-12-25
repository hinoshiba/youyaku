"""Validate the published DMG feed. Optionally probe it with the pinned macOS Sparkle."""
import argparse
import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import threading
import uuid
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parent.parent
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def validate(directory, info):
    if (info.get("SUVerifyUpdateBeforeExtraction") is not True or
            info.get("SUAllowsPackageUpdates") is not False or
            info.get("SUAllowsAutomaticUpdates") is not False):
        raise ValueError("Unexpected Sparkle installation policy")
    if len(base64.b64decode(info["SUPublicEDKey"], validate=True)) != 32:
        raise ValueError("Expected a configured Sparkle public key")
    feed = (directory / "appcast.xml").read_bytes()
    channels = ElementTree.fromstring(feed).findall("channel")
    if len(channels) != 1:
        raise ValueError("Expected one appcast channel")
    channel = channels[0]
    if not info["SUFeedURL"].startswith("https://") or channel.findtext("link") != info["SUFeedURL"]:
        raise ValueError("Published feed does not match the app's update URL")
    # make-dmg.sh publishes one full download. Do not validate one item
    # while leaving another candidate available to the updater.
    if len(channel.findall("item")) != 1 or len(channel.findall(".//enclosure")) != 1:
        raise ValueError("Expected one full update")
    item = channel.find("item")
    version = (directory / "version.txt").read_text().strip()
    if item.find("enclosure") is None:
        raise ValueError("Missing appcast item or enclosure")
    build = item.findtext(SPARKLE + "version", "")
    if not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Expected a positive build number")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or item.findtext(SPARKLE + "shortVersionString") != version:
        raise ValueError("Missing or inconsistent release version")
    asset = item.find("enclosure").attrib
    expected = f"https://github.com/hinoshiba/youyaku/releases/download/v{version}/Youyaku.dmg"
    if asset["url"] != expected or not re.fullmatch(r"[1-9][0-9]*", asset["length"]):
        raise ValueError("Expected a versioned, nonempty Youyaku DMG")
    # The offline probe only parses the feed. Publication also verifies the DMG below.
    if len(base64.b64decode(asset[SPARKLE + "edSignature"], validate=True)) != 64:
        raise ValueError("Expected an EdDSA signature on the DMG")
    return feed, build, version, expected, asset["length"]


def verify_dmg(info, feed, length, path):
    if not path.is_file() or path.stat().st_size != int(length):
        raise ValueError("DMG length differs from the appcast")
    asset = ElementTree.fromstring(feed).find("channel/item/enclosure")
    key = base64.b64decode(info["SUPublicEDKey"], validate=True)
    signature = base64.b64decode(asset.attrib[SPARKLE + "edSignature"], validate=True)
    # Only public data goes to the verifier. Use the system SDK on the
    # release Mac and the hosted runner's Web Crypto implementation on Linux.
    if sys.platform == "darwin":
        command = ["xcrun", "swift", ROOT / "Scripts/VerifyUpdate.swift"]
    else:
        command = ["node", ROOT / "Scripts/verify_update.mjs"]
    result = subprocess.run([*command, path], input=key + signature, timeout=90)
    if result.returncode != 0:
        raise ValueError("Could not verify the Sparkle signature of the DMG")


def check_release(info, release, path):
    feed, build, version, _, length = release
    if build != info["CFBundleVersion"] or version != info["CFBundleShortVersionString"]:
        raise ValueError("Appcast version or build differs from Info.plist")
    verify_dmg(info, feed, length, path)


def check_download(info, release):
    # The current development build may be newer than the published release.
    feed, _, _, url, length = release
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp) / "Youyaku.dmg"
        subprocess.run([
            "curl", "-q", "--fail", "--silent", "--show-error", "--location",
            "--proto", "=https", "--proto-redir", "=https", "--max-redirs", "5",
            "--retry", "2", "--retry-all-errors", "--max-time", "90",
            "--max-filesize", length, "--output", path, url,
        ], check=True, timeout=300)
        verify_dmg(info, feed, length, path)


def probe(info, feed, build, version, url, length):
    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/appcast.xml":
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(feed)))
            self.end_headers()
            self.wfile.write(feed)

    framework = ROOT / "Vendor/Sparkle.xcframework/macos-arm64_x86_64"
    with tempfile.TemporaryDirectory() as temp, HTTPServer(("127.0.0.1", 0), Feed) as server:
        binary = Path(temp) / "probe"
        subprocess.run(["swiftc", "-parse-as-library", "-F", framework, "-Xlinker", "-rpath",
                        "-Xlinker", framework, ROOT / "Scripts/TestUpdateFeed.swift", "-o", binary], check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for installed, expected in [("0", [build, version, url, length]), (build, ["current"])]:
                host = Path(temp) / f"{uuid.uuid4().hex}.app"
                (host / "Contents").mkdir(parents=True)
                config = {key: value for key, value in info.items() if key.startswith("SU")}
                config.update(CFBundleIdentifier="test.youyaku.feed." + uuid.uuid4().hex, CFBundleName="Probe",
                              CFBundleExecutable="Probe", CFBundlePackageType="APPL", CFBundleVersion=installed,
                              SUEnableAutomaticChecks=False, SUFeedURL=f"http://127.0.0.1:{server.server_port}/appcast.xml")
                (host / "Contents/Info.plist").write_bytes(plistlib.dumps(config))
                subprocess.run([binary, host, *expected], check=True, timeout=20)
        finally:
            server.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--probe", action="store_true", help="Run the macOS Sparkle probe on loopback")
    publication = parser.add_mutually_exclusive_group()
    publication.add_argument("--release-dmg", type=Path, help="Verify a staged DMG and match the release build")
    publication.add_argument("--download", action="store_true", help="Verify the entire GitHub release download")
    parser.add_argument("directory", nargs="?", type=Path, default=ROOT / "http_dist/download")
    args = parser.parse_args()
    config = plistlib.loads((ROOT / "Info.plist").read_bytes())
    release = validate(args.directory, config)
    if args.release_dmg:
        check_release(config, release, args.release_dmg)
    elif args.download:
        check_download(config, release)
    if args.probe:
        probe(config, *release)
    print(release[3])
