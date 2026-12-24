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
# last tag closes ("closes #7", "closes owner/repo#7", "closes" and the URL),
# and those the first entry of CHANGELOG.md names. Whoever opened one, the
# owner and the bots aside, must be in that entry as [@login](...). While the
# first entry is still that of the last tag, the next version has none yet and
# nothing is checked.
#
# What keeps it from checking fails it too: a shallow clone, no tag, an issue
# GitHub does not give in three tries. Needs gh and GH_TOKEN, with read access
# to issues and pull requests; GITHUB_REPOSITORY is the repository a bare #7
# belongs to; TAGS the tags of the versions, v* by default (dart_smb2 also has
# the libsmb2-rN of the libraries). Tested by credit_check_test.sh.
set -euo pipefail

repo="${GITHUB_REPOSITORY:?}"
owner="${repo%%/*}"
entry="$(awk '/^## \[/ { if (seen++) exit } seen' CHANGELOG.md)"
if [[ "$(git rev-parse --is-shallow-repository)" != false ]]; then
  echo "::error title=CHANGELOG::a shallow clone hides the commits to check: fetch-depth must be 0"
  exit 1
fi
# The tag before this commit: on a tagged commit, the version before it.
if ! last="$(git describe --tags --match "${TAGS:-v*}" --abbrev=0 HEAD^ 2>/dev/null)"; then
  echo "::error title=CHANGELOG::no tag before this commit: were the tags fetched?"
  exit 1
fi
heading() { grep -m1 '^## \[' || true; }
if [[ "$(heading <CHANGELOG.md)" == "$(git show "$last:CHANGELOG.md" | heading)" ]]; then
  echo "CHANGELOG.md has no entry after $last yet: nothing to check"
  exit 0
fi

# The URL of an issue as owner/repo#7; anything else as it is.
as_refs() {
  sed -E 's,^(https?://)?github\.com/([^/]+/[^/]+)/(issues|pull)/,\2#,'
}
refs="$(
  {
    git log --format=%B "$last..HEAD" |
      grep -oiE '\b(close[sd]?|fix(es|ed)?|resolve[sd]?):? +(([[:alnum:]_.-]+/[[:alnum:]_.-]+)?#|https?://github\.com/[^/ ]+/[^/ ]+/(issues|pull)/)[0-9]+' |
      grep -oE '[^ ]+$' | as_refs || true
    grep -oE '([[:alnum:]_.-]+/[[:alnum:]_.-]+|[[:alnum:]_.-]+)?#[0-9]+' <<<"$entry" || true
    grep -oE 'github\.com/[^/ ]+/[^/ ]+/(issues|pull)/[0-9]+' <<<"$entry" |
      as_refs || true
  } | while read -r ref; do
    case "$ref" in
      '#'*) echo "$repo$ref" ;;
      */*) echo "$ref" ;;
      *) echo "$owner/$ref" ;;   # [dart_smb2#7](...)
    esac
  done | grep -E "^$owner/" | sort -u || true
)"

# Who opened $1, as "login type"; three tries. gh writes the body of an HTTP
# error to stdout too, so only the output of a call that worked is passed on.
opened_by() {
  local try out
  for try in 1 2 3; do
    if out="$(gh api "repos/${1%#*}/issues/${1#*#}" --jq '.user.login + " " + .user.type')"; then
      echo "$out"
      return
    fi
    ((try == 3)) || sleep "${RETRY_DELAY:-5}"
  done
  return 1
}

failed=0
for ref in $refs; do
  if ! opened="$(opened_by "$ref")"; then
    echo "::error title=CHANGELOG::$ref could not be read, so its credit is not checked"
    failed=1
    continue
  fi
  read -r author kind <<<"$opened"
  if [[ "$author" == "$owner" || "$kind" == Bot ]]; then
    continue
  elif grep -qiF "[@$author](" <<<"$entry"; then
    echo "$ref: @$author is credited"
  else
    echo "::error title=CHANGELOG::$ref was opened by $author, whom the first entry of CHANGELOG.md does not credit"
    failed=1
  fi
done
exit "$failed"
