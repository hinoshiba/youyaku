"""Fetch the pinned evaluation models, including verification on cache hits."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys


def read_catalog(path):
    models = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(models, list) or not models:
        raise ValueError("Expected a nonempty model list")
    seen = set()
    for model in models:
        name = model["name"]
        if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*\.gguf", name)
                or name.lower() in seen
                or type(model["bytes"]) is not int or model["bytes"] < 4
                or not re.fullmatch("[0-9a-f]{64}", model["sha256"])
                or not isinstance(model.get("ci", False), bool)
                or not re.fullmatch(r"https://huggingface\.co/[\w.-]+/[\w.-]+/resolve/[0-9a-f]{40}/"
                                    + re.escape(name), model["url"])):
            raise ValueError("Invalid or duplicate model entry in models.json")
        seen.add(name.lower())
    return models


def verified(path, model):
    if not path.exists() or path.stat().st_size != model["bytes"]:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == model["sha256"]


def transfer(partial, model):
    subprocess.run([
        "curl", "-q", "--proto", "=https", "--proto-redir", "=https",
        "-fL", "--retry", "5", "--retry-delay", "3", "--retry-all-errors",
        "--max-filesize", str(model["bytes"]), "-C", "-", "-o", str(partial), model["url"],
    ], check=True)


def fetch(directory, model):
    name = model["name"]
    target = directory / name
    if target.is_symlink() or (target.exists() and not target.is_file()):
        raise ValueError(f"Expected a regular file at {target}")
    if verified(target, model):
        print(f"SKIP {name} (verified)")
        return

    # Interrupted files are never discoverable by the evaluator's *.gguf scan.
    partial = directory / (".download-" + model["sha256"] + ".part")
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(partial, flags, 0o600), "r+b") as staging:
        fcntl.flock(staging, fcntl.LOCK_EX | fcntl.LOCK_NB)
        info = os.fstat(staging.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(f"Expected a private partial file at {partial}")
        os.fchmod(staging.fileno(), 0o600)
        if info.st_size == 0 and target.exists() and 0 < target.stat().st_size < model["bytes"]:
            # Migrate a short file left by older versions without touching its contents.
            with target.open("rb") as source:
                shutil.copyfileobj(source, staging, 1024 * 1024)
            staging.flush()
        for attempt in range(2):
            size = partial.stat().st_size
            if size < model["bytes"]:
                print(f"GET  {name} ({model['bytes']} bytes)", flush=True)
                try:
                    transfer(partial, model)
                except subprocess.CalledProcessError as error:
                    # curl range/resume errors. Leave other interrupted transfers resumable.
                    if error.returncode not in (33, 36) or not size or attempt:
                        raise
                    staging.truncate(0)
                    continue
            if verified(partial, model):
                os.replace(partial, target)
                print(f"OK   {name}")
                return
            # A bad saved prefix cannot be repaired by another range request.
            staging.truncate(0)
            if size == 0 or attempt:
                raise ValueError(f"Integrity check failed for {name}")
            print(f"Discarded invalid partial file for {name}. Retrying from the start.", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, default=Path.home() / ".cache/youyaku-eval/models")
    parser.add_argument("--only", default="", help="Substring of the model filename")
    parser.add_argument("--ci-only", action="store_true")
    parser.add_argument("--list", action="store_true", help="Print selected filenames as JSON, without downloading")
    args = parser.parse_args()
    models = [m for m in read_catalog(Path(__file__).with_name("models.json"))
              if (not args.ci_only or m.get("ci")) and args.only in m["name"]]
    if not models:
        parser.error("No matching model")
    if args.list:
        print(json.dumps([m["name"] for m in models]))
        return
    args.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    for model in models:
        fetch(args.dir, model)
    print(f"-> {args.dir}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, TypeError, subprocess.CalledProcessError) as error:
        sys.exit(f"FAIL {error}")
