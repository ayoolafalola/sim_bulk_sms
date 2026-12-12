#!/usr/bin/env python3
"""Uploads a release build's debug symbols to Sentry.

Without them, crash and hang reports show addresses instead of the app's own
functions. Sentry matches the symbols to reports by each binary's build ID,
so they serve every report from that build. Takes either an iOS archive
(its dSYMs) or the folder `flutter build --split-debug-info` wrote the Dart
symbols to (`*.symbols`, one per processor type).

Usage:
  python3 tool/sentry_dsyms.py build/ios/archive/Runner.xcarchive
  python3 tool/sentry_dsyms.py build/symbols/android

The token comes from SENTRY_AUTH_TOKEN, else ~/.sentryclirc, else the Sentry
token in Contacts++'s CREDENTIALS.md (it needs the project:write scope).
SENTRY_ORG and SENTRY_PROJECT default to Messages++'s (comeriver-ltd /
messages-mobile). A copy of contacts/mobile/tool/sentry_dsyms.py.
"""

import os
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ORG = os.environ.get("SENTRY_ORG", "comeriver-ltd")
PROJECT = os.environ.get("SENTRY_PROJECT", "messages-mobile")
CREDENTIALS = Path(__file__).resolve().parents[2] / "contacts" / "CREDENTIALS.md"
SENTRYCLIRC = Path.home() / ".sentryclirc"


def token() -> str:
    if os.environ.get("SENTRY_AUTH_TOKEN"):
        return os.environ["SENTRY_AUTH_TOKEN"]
    if SENTRYCLIRC.exists():
        match = re.search(r"^token\s*=\s*(\S+)", SENTRYCLIRC.read_text(), re.M)
        if match:
            return match.group(1)
    if CREDENTIALS.exists():
        match = re.search(r"sntry[a-z]_[A-Za-z0-9_=-]+", CREDENTIALS.read_text())
        if match:
            return match.group(0)
    sys.exit("No Sentry token: set SENTRY_AUTH_TOKEN.")


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    given = Path(sys.argv[1])
    dsyms = given / "dSYMs"
    if dsyms.is_dir():
        bundles = sorted(dsyms.glob("*.dSYM"))
    else:
        dsyms = given
        bundles = sorted(given.glob("*.symbols"))
    if not bundles:
        sys.exit(f"No .dSYM bundles or .symbols files in {given}.")
    with tempfile.TemporaryDirectory() as work:
        archive = Path(work) / "dsyms.zip"
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as zipped:
            for bundle in bundles:
                files = [bundle] if bundle.is_file() else bundle.rglob("*")
                for file in files:
                    if file.is_file():
                        zipped.write(file, file.relative_to(dsyms))
        size = archive.stat().st_size / 1_000_000
        print(f"Uploading {len(bundles)} debug file(s), {size:.0f} MB: {', '.join(b.name for b in bundles)}")
        # The token goes in a header file, so it never shows in a process list.
        headers = Path(work) / "headers"
        headers.write_text(f"Authorization: Bearer {token()}\n")
        result = subprocess.run(
            ["curl", "-sS", "--fail-with-body", "-H", f"@{headers}",
             "-F", f"file=@{archive}",
             f"https://sentry.io/api/0/projects/{ORG}/{PROJECT}/files/dsyms/"],
            capture_output=True, text=True,
        )
    if result.returncode != 0:
        sys.exit(f"Sentry refused the upload: {(result.stdout or result.stderr)[:300]}")
    uploaded = re.findall(r'"objectName":\s*"([^"]+)"', result.stdout)
    print(f"Sentry has {len(uploaded)} debug file(s) for this build: {', '.join(sorted(set(uploaded)))}")


if __name__ == "__main__":
    main()
