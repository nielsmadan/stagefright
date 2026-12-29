import argparse
import base64
import binascii
import plistlib
import re
from pathlib import Path

FEED_URL = "https://github.com/nielsmadan/stagefright/releases/latest/download/appcast.xml"
RELEASE_VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def release_problems(info, tag=None):
    problems = []
    version = info.get("CFBundleShortVersionString", "")
    if not RELEASE_VERSION.fullmatch(version):
        problems.append(f"CFBundleShortVersionString {version!r} is not MAJOR.MINOR.PATCH")
    if tag is not None and tag != f"v{version}":
        problems.append(f"CFBundleShortVersionString {version!r} does not match the tag {tag}")
    if not str(info.get("CFBundleVersion", "")).isdigit():
        problems.append("CFBundleVersion must be a whole number")
    if info.get("SUFeedURL") != FEED_URL:
        problems.append(f"SUFeedURL must be {FEED_URL}")
    try:
        key = base64.b64decode(info.get("SUPublicEDKey", ""), validate=True)
    except binascii.Error:
        key = b""
    if len(key) != 32:
        problems.append("SUPublicEDKey must hold the Sparkle EdDSA public key (see docs/release.md)")
    return problems


def main():
    parser = argparse.ArgumentParser(description="Check that the app is configured for a release.")
    parser.add_argument("--info", type=Path, default=Path("Packaging/Info.plist"))
    parser.add_argument("--tag")
    args = parser.parse_args()
    with args.info.open("rb") as file:
        info = plistlib.load(file)
    problems = release_problems(info, args.tag)
    if problems:
        raise SystemExit("\n".join(f"{args.info}: {problem}" for problem in problems))
    print(f"version={info['CFBundleShortVersionString']}")
    print(f"build={info['CFBundleVersion']}")


if __name__ == "__main__":
    main()
