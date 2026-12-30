#!/bin/bash
# build.sh <name> <package dir> [dir of local libsmb2 binaries]: AOT build of perf.dart in ./<name>
# The programs run in a Linux container: on a Mac they are cross-built for it.
[ "$(uname)" = Darwin ] && X="--target-os linux --target-arch arm64"
set -eo pipefail; H=$(cd "$(dirname "$0")" && pwd); B=$H/.src-$1; rm -rf $B $H/$1; mkdir -p $B/bin
cp -r $2/lib $2/hook $2/pubspec.yaml $B/; cp $H/*.dart $B/bin/
if [ -n "$3" ]; then grep -q user_defines $B/pubspec.yaml || printf '\nhooks:\n  user_defines:\n    dart_smb2:\n      libsmb2: %s\n' $3 >> $B/pubspec.yaml; fi
cd $B; dart pub get >/dev/null; mkdir -p $H/$1/bundle
# One build empties its output folder: each program is built apart, then put with the others.
for f in ${PROGS:-perf}; do dart build cli -t bin/$f.dart -o $B/out-$f $X | tail -1; cp -R $B/out-$f/bundle/. $H/$1/bundle/; done; ls -R $H/$1 | tail -4
