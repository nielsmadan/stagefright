import argparse
import re
from pathlib import Path

RELEASE_VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
CHANNEL_END = "    </channel>"


def add_release(content, version, build, length, signature, pub_date):
    if not RELEASE_VERSION.fullmatch(version):
        raise ValueError(f"Invalid release version: {version}")
    if not build.isdigit():
        raise ValueError(f"Invalid bundle version: {build}")
    if not length.isdigit() or not signature:
        raise ValueError("The update needs its byte length and EdDSA signature")
    if f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>" in content:
        return None
    if content.count(CHANNEL_END) != 1:
        raise ValueError("Expected one closing channel element in the appcast")
    url = f"https://github.com/nielsmadan/stagefright/releases/download/v{version}/Stagefright.zip"
    item = (
        "        <item>\n"
        f"            <title>Version {version}</title>\n"
        f"            <sparkle:version>{build}</sparkle:version>\n"
        f"            <sparkle:shortVersionString>{version}</sparkle:shortVersionString>\n"
        f"            <pubDate>{pub_date}</pubDate>\n"
        f'            <enclosure url="{url}" length="{length}" type="application/octet-stream"'
        f' sparkle:edSignature="{signature}" />\n'
        "        </item>\n"
    )
    return content.replace(CHANNEL_END, item + CHANNEL_END)


def main():
    parser = argparse.ArgumentParser(description="Add a Stagefright release to the Sparkle appcast.")
    parser.add_argument("appcast", type=Path)
    parser.add_argument("version")
    parser.add_argument("build")
    parser.add_argument("length")
    parser.add_argument("signature")
    parser.add_argument("pub_date")
    args = parser.parse_args()
    updated = add_release(args.appcast.read_text(), args.version, args.build, args.length, args.signature,
                          args.pub_date)
    if updated is None:
        print("present")
        return
    args.appcast.write_text(updated)
    print("added")


if __name__ == "__main__":
    main()
