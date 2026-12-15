import re
import sys
from pathlib import Path

INFO_PLIST = Path("Packaging/Info.plist")
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def plist_string(key):
    return re.compile(rf"(<key>{key}</key>\s*<string>)([^<]*)(</string>)")


def prepare(content, version):
    if not VERSION.fullmatch(version):
        raise ValueError(f"Invalid release version: {version}")
    short = plist_string("CFBundleShortVersionString")
    build = plist_string("CFBundleVersion")
    current = build.search(content)
    if not short.search(content) or current is None or not current.group(2).isdigit():
        raise ValueError(f"{INFO_PLIST} needs CFBundleShortVersionString and a numeric CFBundleVersion")
    content = short.sub(lambda match: match.group(1) + version + match.group(3), content, count=1)
    return build.sub(lambda match: match.group(1) + str(int(match.group(2)) + 1) + match.group(3), content, count=1)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: prepare_release.py VERSION")
    try:
        INFO_PLIST.write_text(prepare(INFO_PLIST.read_text(), sys.argv[1]))
    except ValueError as error:
        raise SystemExit(str(error)) from None


if __name__ == "__main__":
    main()
