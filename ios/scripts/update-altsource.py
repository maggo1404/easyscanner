#!/usr/bin/env python3
"""Lists a release of the app in ios/altsource.json (AltStore/SideStore format,
which SideInstaller reads too).

The release comes from arguments, or from the JSON that GitHub's API gives for
it (`gh api repos/OWNER/REPO/releases/tags/TAG`); arguments win over the file.
The version's entry is added to the app's `versions` (highest first, a version
listed again replaces its entry), and the app's top-level version fields, which
older readers use, follow the highest one.
"""

import argparse
import datetime
import json
import os
import re
import sys

BUNDLE_ID = "io.github.maggo1404.easyscanner"
MIN_OS = "27.0"
ASSET = "EasyScanner.ipa"
TAG_PREFIX = "ios-v"

VERSION_RE = re.compile(r"\d+(\.\d+){0,2}")
SHA_RE = re.compile(r"[0-9a-f]{64}")


class UpdateError(Exception):
    pass


def from_release(release):
    """The fields of a version from a GitHub release object."""
    out = {}
    tag = release.get("tag_name") or ""
    if tag.startswith(TAG_PREFIX):
        out["version"] = tag[len(TAG_PREFIX):]
    if release.get("published_at"):
        out["date"] = release["published_at"]
    if release.get("body"):
        out["description"] = release["body"].strip()
    asset = next((a for a in release.get("assets") or [] if a.get("name") == ASSET), None)
    if asset is None:
        raise UpdateError(f"the release has no asset {ASSET}")
    out["size"] = asset.get("size")
    out["download_url"] = asset.get("browser_download_url")
    digest = asset.get("digest") or ""
    if digest.startswith("sha256:"):
        out["sha256"] = digest[len("sha256:"):]
    return out


def make_entry(f):
    """A checked `versions` entry from the fields version, date, size, sha256,
    download_url and description."""
    version = f.get("version") or ""
    if not VERSION_RE.fullmatch(version):
        raise UpdateError(f"not a version: {version!r}")
    url = f.get("download_url") or ""
    if not url.startswith("https://"):
        raise UpdateError(f"the download URL is not https: {url!r}")
    try:
        size = int(f.get("size"))
    except (TypeError, ValueError):
        raise UpdateError(f"not a size: {f.get('size')!r}") from None
    if size <= 0:
        raise UpdateError("the size must be positive")
    date = f.get("date") or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}(T.*)?", date):
        raise UpdateError(f"not an ISO 8601 date: {date!r}")
    entry = {
        "version": version,
        "date": date,
        "downloadURL": url,
        "size": size,
        "minOSVersion": MIN_OS,
        "localizedDescription": f.get("description") or f"Version {version}",
    }
    sha = (f.get("sha256") or "").lower()
    if sha:
        if not SHA_RE.fullmatch(sha):
            raise UpdateError("the SHA-256 is not 64 hex digits")
        entry["sha256"] = sha
    return entry


def order(version):
    """A version as numbers, so that 1.10 follows 1.9 and 1.0 equals 1.0.0."""
    numbers = [int(n) for n in version.split(".")]
    return tuple(numbers + [0] * (3 - len(numbers)))


def update(source, entry, bundle_id=BUNDLE_ID):
    """Puts the entry into the source's app; the source is changed in place."""
    app = next((a for a in source.get("apps", []) if a.get("bundleIdentifier") == bundle_id), None)
    if app is None:
        raise UpdateError(f"the source lists no app {bundle_id}")
    versions = [v for v in app.get("versions") or [] if order(v["version"]) != order(entry["version"])]
    versions.append(entry)
    versions.sort(key=lambda v: order(v["version"]), reverse=True)
    app["versions"] = versions
    latest = versions[0]
    app["version"] = latest["version"]
    app["versionDate"] = latest["date"]
    app["versionDescription"] = latest["localizedDescription"]
    app["downloadURL"] = latest["downloadURL"]
    app["size"] = latest["size"]
    return source


def parse_args(argv):
    here = os.path.dirname(os.path.abspath(__file__))
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--source", default=os.path.join(here, "..", "altsource.json"))
    p.add_argument("--release-json", help="a GitHub release object in a file")
    p.add_argument("--version")
    p.add_argument("--date")
    p.add_argument("--size")
    p.add_argument("--sha256")
    p.add_argument("--download-url")
    p.add_argument("--description")
    p.add_argument("--description-file")
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    fields = {}
    try:
        if args.release_json:
            with open(args.release_json, encoding="utf-8") as f:
                fields = from_release(json.load(f))
        for key in ("version", "date", "size", "sha256", "download_url", "description"):
            if getattr(args, key):
                fields[key] = getattr(args, key)
        if args.description_file:
            with open(args.description_file, encoding="utf-8") as f:
                fields["description"] = f.read().strip()
        entry = make_entry(fields)
        with open(args.source, encoding="utf-8") as f:
            source = json.load(f)
        update(source, entry)
    except (UpdateError, OSError, ValueError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    with open(args.source, "w", encoding="utf-8") as f:
        f.write(json.dumps(source, indent=2, ensure_ascii=False) + "\n")
    print(f"listed {entry['version']} ({entry['size']} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
