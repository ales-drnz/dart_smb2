#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

# =============================================================================
# bump_version.sh
#
# Writes the version of the package wherever it stands: pubspec.yaml, the
# README (the install snippet and the text of the pub badge) and the heading
# of the CHANGELOG, a new entry with today's date when the first one is of
# another version. test/packaging/readme_test.dart checks they agree. The
# lines of the entry are written by hand, and the badge, a picture, is drawn
# again.
#
# Usage (from anywhere):
#   tool/bump_version.sh 1.2.3
# =============================================================================

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
VERSION="${1:?usage: tool/bump_version.sh <version, e.g. 1.2.3>}"

python3 - "$VERSION" <<'PY'
import datetime, re, sys

version = sys.argv[1]
if not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", version):
    sys.exit(f"{version} is not a version")

texts = {}

def rewrite(path, pattern, text):
    texts.setdefault(path, open(path, encoding="utf-8").read())
    texts[path], n = re.subn(pattern, text, texts[path], flags=re.M)
    if n != 1:
        sys.exit(f"{path}: {n} matches of {pattern} instead of 1")

rewrite("pubspec.yaml", r"^version: \S+$", f"version: {version}")
rewrite("README.md", r"^  dart_smb2: \^\S+$", f"  dart_smb2: ^{version}")
rewrite("README.md", r'alt="pub [^"]+"', f'alt="pub {version}"')
log = open("CHANGELOG.md", encoding="utf-8").read()
if not log.startswith(f"## [{version}] - "):
    today = datetime.date.today().strftime("%d-%m-%Y")
    log = f"## [{version}] - {today}\n\n{log}"
texts["CHANGELOG.md"] = log

for path, text in texts.items():
    open(path, "w", encoding="utf-8").write(text)
print("pubspec.yaml, README.md, CHANGELOG.md ->", version)
PY
