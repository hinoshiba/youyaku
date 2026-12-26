"""Build a reproducible, independently pinned macOS cache from the verified release ZIP."""
import argparse
import hashlib
from io import BytesIO
from pathlib import Path
import re
import stat
from zipfile import ZipFile, ZipInfo

ROOT = "build-apple/llama.xcframework/"
MAC = ROOT + "macos-arm64_x86_64/llama.framework/"


def eval_archive(package):
    """Include only metadata and the universal framework. Never extract an upstream entry here."""
    files = [f for f in package.infolist() if not f.is_dir()
             and (f.filename == ROOT + "Info.plist" or f.filename.startswith(MAC))]
    if len(files) > 512 or sum(f.file_size for f in files) > 128 * 1024 * 1024:
        raise ValueError("Unexpected macOS framework size")

    # Keep output independent of the host, timezone, ZIP compression and entry order.
    data = BytesIO()
    seen = set()
    with ZipFile(data, "w") as output:
        for entry in sorted(files, key=lambda f: f.filename.lower()):
            name = entry.filename
            parts = name.split("/")
            if any(part in (".", "..") or not re.fullmatch(r"[a-zA-Z0-9._+-]+", part) for part in parts):
                raise ValueError("Invalid framework path")
            if any("/".join(parts[:i]).lower() in seen for i in range(1, len(parts) + 1)):
                raise ValueError("Conflicting framework paths")
            seen.add(name.lower())
            content = package.read(entry)
            mode = entry.external_attr >> 16
            if stat.S_ISLNK(mode):
                # Only the framework's standard relative aliases may be links.
                if name == MAC + "Versions/Current":
                    valid = re.fullmatch(rb"[a-zA-Z0-9]+", content) and content != b"Current"
                else:
                    valid = (name in {MAC + alias for alias in ("Headers", "Modules", "Resources", "llama")}
                             and content == ("Versions/Current/" + parts[-1]).encode())
                if not valid:
                    raise ValueError("Invalid macOS framework alias")
                mode = stat.S_IFLNK | 0o755
            elif stat.S_ISREG(mode):
                mode = stat.S_IFREG | (0o755 if mode & 0o111 else 0o644)
            else:
                raise ValueError("Unexpected framework entry type")
            item = ZipInfo(name, (2000, 1, 1, 0, 0, 0))
            item.create_system = 3
            item.external_attr = mode << 16
            output.writestr(item, content)
    return data.getvalue()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    with ZipFile(args.release) as package:
        cache = eval_archive(package)
    if args.output:
        args.output.write_bytes(cache)
    else:
        print(hashlib.sha256(cache).hexdigest())
