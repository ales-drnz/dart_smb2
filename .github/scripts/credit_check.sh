#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Fails when someone whose issue or pull request this version closes, or names
# in its CHANGELOG entry, is not credited there.
#
#   credit_check.sh          (from the root of the repository, with its tags)
#
# The issues are those of the owner's repositories that a commit since the
# last tag closes ("closes #7", "closes owner/repo#7"), and those the first
# entry of CHANGELOG.md names. Whoever opened one, the owner aside, must be in
# that entry as [@login](...). While the first entry is still that of the last
# tag, the next version has none yet and nothing is checked. Needs gh and GH_TOKEN; GITHUB_REPOSITORY is the
# repository a bare #7 belongs to.
set -euo pipefail

repo="${GITHUB_REPOSITORY:?}"
owner="${repo%%/*}"
entry="$(awk '/^## \[/ { if (seen++) exit } seen' CHANGELOG.md)"
# The tag before this commit: on a tagged commit, the version it releases.
if ! last="$(git describe --tags --abbrev=0 HEAD^ 2>/dev/null)"; then
  echo "No tag before this commit: nothing to check"
  exit 0
fi
heading() { grep -m1 '^## \[' || true; }
if [[ "$(heading <CHANGELOG.md)" == "$(git show "$last:CHANGELOG.md" | heading)" ]]; then
  echo "CHANGELOG.md has no entry after $last yet: nothing to check"
  exit 0
fi

refs="$(
  {
    git log --format=%B "$last..HEAD" |
      grep -oiE '\b(close[sd]?|fix(es|ed)?|resolve[sd]?):? +([[:alnum:]_.-]+/[[:alnum:]_.-]+)?#[0-9]+' |
      grep -oE '[^ ]+$' || true
    grep -oE '([[:alnum:]_.-]+/[[:alnum:]_.-]+|[[:alnum:]_.-]+)?#[0-9]+' <<<"$entry" || true
    grep -oE 'github\.com/[^/ ]+/[^/ ]+/(issues|pull)/[0-9]+' <<<"$entry" |
      sed -E 's#github\.com/([^/]+/[^/]+)/(issues|pull)/#\1\#\2:#; s/#(issues|pull):/#/' || true
  } | while read -r ref; do
    case "$ref" in
      '#'*) echo "$repo$ref" ;;
      */*) echo "$ref" ;;
      *) echo "$owner/$ref" ;;   # [dart_smb2#7](...)
    esac
  done | grep -E "^$owner/" | sort -u || true
)"

failed=0
for ref in $refs; do
  if ! author="$(gh api "repos/${ref%#*}/issues/${ref#*#}" --jq .user.login)"; then
    echo "::warning title=CHANGELOG::$ref could not be read: check its credit by hand"
    continue
  fi
  if [[ "$author" == "$owner" ]]; then
    continue
  elif grep -qiF "[@$author](" <<<"$entry"; then
    echo "$ref: @$author is credited"
  else
    echo "::error title=CHANGELOG::$ref was opened by $author, whom the first entry of CHANGELOG.md does not credit"
    failed=1
  fi
done
exit "$failed"
