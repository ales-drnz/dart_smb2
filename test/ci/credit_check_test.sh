#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Tests .github/scripts/credit_check.sh on made-up repositories, against a
# gh that knows four issues. The same file in dart_smb2 and libsmb2-scripts.
set -euo pipefail
script="$(cd "$(dirname "$0")" && git rev-parse --show-toplevel)/.github/scripts/credit_check.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The fake gh. An HTTP error writes its JSON body to stdout, as gh does; the
# file "down" holds how many calls fail before one answers.
mkdir "$scratch/bin"
cat > "$scratch/bin/gh" <<'GH'
#!/usr/bin/env bash
down="$(cat "$FAKE/down" 2>/dev/null || echo 0)"
if ((down > 0)); then
  echo $((down - 1)) > "$FAKE/down"
  echo '{"message":"Server Error","status":"502"}'
  exit 1
fi
case "$2" in
  repos/me/lib/issues/1) user='{"login":"me","type":"User"}' ;;
  repos/me/lib/issues/7) user='{"login":"alice","type":"User"}' ;;
  repos/me/other/issues/8) user='{"login":"bob","type":"User"}' ;;
  repos/me/lib/issues/9) user='{"login":"dependabot[bot]","type":"Bot"}' ;;
  *) echo '{"message":"Not Found","status":"404"}'; exit 1 ;;
esac
jq -r "$4" <<<"{\"user\":$user}"
GH
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH" FAKE="$scratch" GITHUB_REPOSITORY=me/lib RETRY_DELAY=0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# A repository with v1 tagged, then a commit with message $1 and, for the
# new version, the CHANGELOG line $2 (no new entry when it is "-").
repo() {
  dir="$(mktemp -d -p "$scratch")"
  cd "$dir"
  git init -q
  printf '## [1.0.0]\n- First.\n' > CHANGELOG.md
  git add . && git commit -qm first && git tag v1
  if [[ "$2" != - ]]; then
    printf '## [1.1.0]\n%s\n\n## [1.0.0]\n- First.\n' "$2" > CHANGELOG.md
  fi
  git add . && git commit -q --allow-empty -m "$1"
}
check() { # name, expected code, text of the output (none by default)
  local out code=0
  out="$(bash "$script" 2>&1)" || code=$?
  if [[ "$code" == "$2" && "$out" == *"${3:-}"* ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected $2 '${3:-}', got $code: $out" >&2
    failures=$((failures + 1))
  fi
}
thanks='- [@alice](https://github.com/alice) reported it.'

repo 'Fix, closes #7' '- Fixed.'
check 'an author without credit fails' 1 'opened by alice'
repo 'Fix, closes #7' "$thanks"
check 'an author with credit passes' 0 '@alice is credited'
repo 'Fix, closes https://github.com/me/lib/issues/7' '- Fixed.'
check 'closes and a URL counts' 1 'me/lib#7 was opened by alice'
repo 'Fix, closes me/other#8' "$thanks"
check 'an issue of another repository of the owner counts' 1 'opened by bob'
repo 'Fix, closes https://github.com/someone/else/issues/7' '- Fixed.'
check "somebody else's repository does not count" 0
repo 'Fix' '- Fixed ([#7](https://github.com/me/lib/issues/7)).'
check 'an issue the entry names counts' 1 'opened by alice'
repo 'Fix, closes #1' '- Fixed.'
check 'the owner needs no credit' 0
repo 'Bump, closes #9' '- Fixed.'
check 'a bot needs no credit' 0
repo 'Fix, closes #7' -
check 'no entry yet: nothing to check' 0 'nothing to check'

repo 'Fix, closes #7' '- Fixed.'
git tag libsmb2-r1 && git commit -q --allow-empty -m 'After the tag'
check 'a tag of another kind is not the last version' 1 'opened by alice'
repo 'Fix, closes #7' '- Fixed.'
git tag libsmb2-r1 v1^{} && git tag -d v1 >/dev/null
TAGS='libsmb2-r*' check 'TAGS names the tags of the versions' 1 'opened by alice'

repo 'Fix, closes #404' '- Fixed.'
check 'an issue that cannot be read fails' 1 'could not be read'
repo 'Fix, closes #7' "$thanks"
echo 2 > "$scratch/down"
check 'two failed calls are tried again' 0 '@alice is credited'
echo 9 > "$scratch/down"
check 'gh that never answers fails' 1 'could not be read'
rm "$scratch/down"
git tag -d v1 >/dev/null
check 'no tag fails' 1 'no tag'
repo 'Fix, closes #7' '- Fixed.'
git clone -q --depth 1 "file://$dir" "$dir/shallow" && cd "$dir/shallow"
check 'a shallow clone fails' 1 'shallow clone'

if ((failures)); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
