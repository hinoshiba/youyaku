"""Propose one pinned XCFramework update without executing the downloaded binary."""
import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile

from llama_eval_cache import eval_archive

LLAMA = "ggml-org/llama.cpp"
SPARKLE = "sparkle-project/Sparkle"
PINS = Path(__file__).with_name("fetch-vendor.sh")


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", "repos/" + path]))


def old_enough(timestamp, now):
    return datetime.fromisoformat(timestamp.replace("Z", "+00:00")) <= now - timedelta(days=14)


def eligible_asset(release, name, now):
    if release["draft"] or not old_enough(release["published_at"], now):
        return None
    for asset in release["assets"]:
        if (asset["name"] == name and asset["state"] == "uploaded"
                and old_enough(asset["updated_at"], now)
                and re.fullmatch(r"sha256:[a-f0-9]{64}", asset.get("digest") or "")):
            return asset["digest"].split(":")[1]
    return None


def supports_targets(repo, metadata, files):
    # build.sh embeds a universal framework from one specific directory.
    # Separate thin libraries cannot satisfy that requirement.
    required = {("macos", None): ("macos-arm64_x86_64", {"arm64", "x86_64"})}
    if repo == LLAMA:
        required.update({
            ("ios", None): ("ios-arm64", {"arm64"}),
            ("ios", "simulator"): ("ios-arm64_x86_64-simulator", {"arm64", "x86_64"}),
        })
    for entry in metadata["AvailableLibraries"]:
        key = (entry["SupportedPlatform"], entry.get("SupportedPlatformVariant"))
        if key not in required:
            continue
        identifier, archs = required[key]
        if entry.get("LibraryIdentifier") != identifier or not archs.issubset(entry["SupportedArchitectures"]):
            continue
        if repo == LLAMA:
            binary = f"build-apple/llama.xcframework/{identifier}/{entry.get('BinaryPath', '')}"
            if binary not in files or f"{binary.rpartition('/')[0]}/Headers/llama.h" not in files:
                continue
        else:
            base = f"Sparkle.xcframework/{identifier}/Sparkle.framework/Versions/B"
            if not {f"{base}/Sparkle", f"{base}/Autoupdate", f"{base}/Updater.app/Contents/MacOS/Updater",
                    "bin/sign_update", "LICENSE"}.issubset(files):
                continue
        del required[key]
    return not required


def verify_download(repo, tag, name, expected):
    # Construct the URL from approved project and asset names only.
    url = f"https://github.com/{repo}/releases/download/{tag}/{name}"
    with tempfile.TemporaryFile() as archive:
        subprocess.run(["curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--retry", "2", "--max-time", "300", url], stdout=archive, check=True)
        archive.seek(0)
        digest = hashlib.sha256()
        for chunk in iter(lambda: archive.read(1024 * 1024), b""):
            digest.update(chunk)
        if digest.hexdigest() != expected:
            raise ValueError(f"Digest mismatch for {name}")
        if name == "nightly-tag.txt":
            archive.seek(0)
            return archive.read(64).decode("ascii").strip()
        # Validate the bundle before deriving the evaluation cache pin in memory.
        bundle = "build-apple/llama.xcframework" if repo == LLAMA else "Sparkle.xcframework"
        with zipfile.ZipFile(archive) as package:
            info = package.getinfo(f"{bundle}/Info.plist")
            if info.file_size > 1024 * 1024:
                raise ValueError("Unexpected XCFramework metadata size")
            files = {entry.filename for entry in package.infolist() if entry.file_size > 0}
            if not supports_targets(repo, plistlib.loads(package.read(info)), files):
                print(f"::warning::Skipping {tag}: required XCFramework slices or files missing", file=sys.stderr)
                return False
            if repo == LLAMA:
                return hashlib.sha256(eval_archive(package)).hexdigest()
            return True


def version(tag):
    return tuple(int(part) for part in tag.lstrip("vb").split("."))


def candidate(library, current, now):
    if library == "sparkle":
        releases = api(f"{SPARKLE}/releases?per_page=50")
        stable = [r for r in releases if not r["prerelease"]
                  and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", r["tag_name"])]
        for release in sorted(stable, key=lambda r: version(r["tag_name"]), reverse=True):
            tag = release["tag_name"]
            if version(tag) <= version(current):
                break
            name = "Sparkle-for-Swift-Package-Manager.zip"
            digest = eligible_asset(release, name, now)
            if digest:
                return (tag, digest) if verify_download(SPARKLE, tag, name, digest) else None
    else:
        # Stable llama.cpp releases point to an exact bNNNN build via a
        # checksummed asset. Do not follow the standalone nightly stream.
        refs = api(f"{LLAMA}/git/matching-refs/tags/v")
        tags = [r["ref"].split("/")[-1] for r in refs
                if re.fullmatch(r"refs/tags/v[0-9]+\.[0-9]+\.[0-9]+", r["ref"])]
        for stable_tag in sorted(tags, key=version, reverse=True)[:10]:
            release = api(f"{LLAMA}/releases/tags/{stable_tag}")
            if release["prerelease"]:
                continue
            pointer = eligible_asset(release, "nightly-tag.txt", now)
            if not pointer:
                continue
            tag = verify_download(LLAMA, stable_tag, "nightly-tag.txt", pointer)
            if not re.fullmatch(r"b[0-9]+", tag):
                raise ValueError("Invalid llama.cpp build tag")
            if version(tag) <= version(current):
                break
            build = api(f"{LLAMA}/releases/tags/{tag}")
            name = f"llama-{tag}-xcframework.zip"
            digest = eligible_asset(build, name, now)
            if digest:
                eval_digest = verify_download(LLAMA, tag, name, digest)
                return (tag, digest, eval_digest) if eval_digest else None
    return None


def propose(source, library, now):
    prefix = library.upper()
    tag_pattern = r"b[0-9]+" if library == "llama" else r"[0-9]+\.[0-9]+\.[0-9]+"
    pattern = rf'^{prefix}_VERSION="({tag_pattern})"\n{prefix}_SHA256="[a-f0-9]{{64}}"$'
    if library == "llama":
        pattern += r'\nLLAMA_EVAL_SHA256="[a-f0-9]{64}"$'
    current, = re.findall(pattern, source, re.MULTILINE)
    update = candidate(library, current, now)
    if not update:
        return source, ""
    tag, digest = update[:2]
    pins = f'{prefix}_VERSION="{tag}"\n{prefix}_SHA256="{digest}"'
    if library == "llama":
        pins += f'\nLLAMA_EVAL_SHA256="{update[2]}"'
    return re.sub(pattern, pins, source, flags=re.MULTILINE), tag


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("library", choices=["llama", "sparkle"])
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    updated, tag = propose(PINS.read_text(), args.library, datetime.now(timezone.utc))
    if tag and args.write:
        PINS.write_text(updated)
    print(tag)
