#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# A real SMB server on a macOS runner for test_app's server group: Samba
# from Homebrew (the runners cannot run the Linux container), on
# 127.0.0.1:4445 so it never meets macOS's own smbd on 445. The share
# "public" holds the 1 MiB seed of test/integration/bootstrap.dart, and the
# runner's own user signs in, with a password of the share's own. The iOS
# simulator shares the host's network, so it reaches the same address.
#
# Writes to $GITHUB_ENV:
#   SMB2_DEFINES  the --dart-define flags of the server group
#   SMB2_LOGS     the directory of Samba's logs
#
# Needs sudo: smbd switches to the user it serves.
#
#   .github/scripts/smb_server_macos.sh
set -euo pipefail

port=4445
pass=testpass
user="$(id -un)"
root="${RUNNER_TEMP:?}/samba"
mkdir -p "$root"/{share,private,lock,state,cache,run,ncalrpc,logs}
chmod 700 "$root/private"

brew list samba >/dev/null 2>&1 || HOMEBREW_NO_AUTO_UPDATE=1 brew install samba
prefix="$(brew --prefix samba)"
# Homebrew renames smbd, which macOS has a binary of its own by.
smbd="$prefix/sbin/samba-dot-org-smbd"
[[ -x "$smbd" ]] || smbd="$prefix/sbin/smbd"
pdbedit="$prefix/bin/pdbedit"
smbclient="$prefix/bin/smbclient"
"$smbd" --version

conf="$root/smb.conf"
cat > "$conf" <<CONF
[global]
  server role = standalone server
  smb ports = $port
  interfaces = 127.0.0.1
  bind interfaces only = yes
  server min protocol = SMB2_02
  map to guest = never
  passdb backend = tdbsam:$root/private/passdb.tdb
  private dir = $root/private
  lock directory = $root/lock
  state directory = $root/state
  cache directory = $root/cache
  pid directory = $root/run
  ncalrpc dir = $root/ncalrpc
  log file = $root/logs/log.%m
  # Enough to name the cause of a refusal; the logs print only on failure.
  log level = 3
  # macOS has no user.* extended attributes, where Samba keeps the DOS
  # attributes and NT ACLs by default: without them a create failed with
  # STATUS_ACCESS_DENIED (CI 49516047655). The modes alone stand in.
  store dos attributes = no
  ea support = no
  nt acl support = no
  load printers = no
  printing = bsd
  printcap name = /dev/null
  disable spoolss = yes
  # smbd starts the RPC services behind a share listing (srvsvc) when one
  # is first needed. Started up front with samba-dcerpcd they failed a test
  # on macOS and iOS (CI 49558708265); on demand the first listing took 4 s
  # on a cold runner (CI 49547132229), which the wait below allows for.
  rpc start on demand helpers = yes

[public]
  path = $root/share
  valid users = $user
  read only = no
  browseable = yes
  create mask = 0664
  directory mask = 0775
  vfs objects =
CONF

# The seed: 1 MiB of zeros, as the bootstrap writes it.
head -c 1048576 /dev/zero > "$root/share/dart_smb2_seed.bin"
sudo chown -R "$user" "$root/share" "$root/logs"

printf '%s\n%s\n' "$pass" "$pass" | sudo "$pdbedit" -s "$conf" -a -u "$user" -t
sudo "$smbd" -D -s "$conf"

# Up when the port takes connections.
for _ in $(seq 30); do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then break; fi
  sleep 1
done
nc -z 127.0.0.1 "$port" || {
  echo "::error::smbd is not listening on 127.0.0.1:$port"
  sudo cat "$root"/logs/* 2>/dev/null || true
  exit 1
}

# Ready when a share listing, the slowest call to start, answers.
for _ in $(seq 30); do
  if "$smbclient" -L 127.0.0.1 -p "$port" -U "$user%$pass" -m SMB3 >/dev/null 2>&1; then break; fi
  sleep 2
done
"$smbclient" -L 127.0.0.1 -p "$port" -U "$user%$pass" -m SMB3 || {
  echo "::error::smbd lists no shares on 127.0.0.1:$port"
  sudo cat "$root"/logs/* 2>/dev/null || true
  exit 1
}
# Kept warm for the rest of the job: started on demand, samba-dcerpcd
# exits once idle, and a cold start takes seconds. The runner ends the loop
# with the job. A listing can fail with NT_STATUS_PIPE_DISCONNECTED on a warm
# service too (CI 52169461493, 52797038494): the apps make it again, see
# _listShares in .github/device_app/main.dart.
nohup bash -c "while sleep 5; do
  '$smbclient' -L 127.0.0.1 -p $port -U '$user%$pass' -m SMB3 >/dev/null 2>&1
done" >/dev/null 2>&1 &
disown
echo "smbd listens on 127.0.0.1:$port, share public, user $user"

{
  echo "SMB2_DEFINES=--dart-define=SMB2_TEST_HOST=127.0.0.1:$port --dart-define=SMB2_TEST_SHARE=public --dart-define=SMB2_TEST_USER=$user --dart-define=SMB2_TEST_PASS=$pass"
  echo "SMB2_LOGS=$root/logs"
} >> "${GITHUB_ENV:?}"
