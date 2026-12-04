#!/usr/bin/env python3
"""Writes the two update feeds a Mac release carries:

  appcast.xml  for Sparkle, in the native app (Hopp.zip, EdDSA-signed)
  latest.json  for the desktop app's Tauri updater, so it replaces itself
               with the native app (Hopp.app.tar.gz, minisign-signed)

The release workflow runs it; both feeds point at this release's assets.
"""

import argparse
import json
import os
from datetime import datetime, timezone
from email.utils import format_datetime
from xml.sax.saxutils import escape


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True, help="1.4.0-beta.3, without the v")
    parser.add_argument("--build", required=True, help="CFBundleVersion: what Sparkle compares")
    parser.add_argument("--tag", required=True, help="the release's tag, v1.4.0-beta.3")
    parser.add_argument("--repo", required=True, help="owner/name")
    parser.add_argument("--notes", required=True, help="file with the release notes")
    parser.add_argument("--zip", required=True, help="Hopp.zip")
    parser.add_argument("--zip-signature", required=True, help="sign_update -p's output")
    parser.add_argument("--tar-signature", required=True, help="Hopp.app.tar.gz.sig")
    parser.add_argument("--out", required=True, help="folder to write the feeds to")
    args = parser.parse_args()

    base = f"https://github.com/{args.repo}/releases/download/{args.tag}"
    now = datetime.now(timezone.utc).replace(microsecond=0)
    with open(args.notes, encoding="utf-8") as f:
        notes = f.read().strip()

    appcast = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Hopp</title>
    <item>
      <title>Hopp {escape(args.version)}</title>
      <pubDate>{format_datetime(now)}</pubDate>
      <sparkle:version>{escape(args.build)}</sparkle:version>
      <sparkle:shortVersionString>{escape(args.version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description sparkle:format="plain-text">{escape(notes)}</description>
      <enclosure url="{base}/Hopp.zip" length="{os.path.getsize(args.zip)}" type="application/octet-stream" sparkle:edSignature="{escape(args.zip_signature.strip())}"/>
    </item>
  </channel>
</rss>
"""
    with open(os.path.join(args.out, "appcast.xml"), "w", encoding="utf-8") as f:
        f.write(appcast)

    with open(args.tar_signature, encoding="utf-8") as f:
        tar_signature = f.read().strip()
    platform = {"signature": tar_signature, "url": f"{base}/Hopp.app.tar.gz"}
    latest = {
        "version": args.version,
        "notes": notes,
        "pub_date": now.isoformat().replace("+00:00", "Z"),
        "platforms": {"darwin-aarch64": platform, "darwin-aarch64-app": platform},
    }
    with open(os.path.join(args.out, "latest.json"), "w", encoding="utf-8") as f:
        json.dump(latest, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    main()
