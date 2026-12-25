#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# ksmbd, the SMB server of the Linux kernel, on an Ubuntu runner for the
# integration suites, on 127.0.0.1:445. The share "public" holds the 1 MiB
# seed of test/integration/bootstrap.dart; "guest", the account "nopass" and
# the user are those of test/integration/docker-compose.yml. Every file
# belongs to the runner's own user, so the tests can reach it from this side
# too.
#
# Writes to $GITHUB_ENV the server's settings (test/integration/README.md):
#   SMB2_SERVER, SMB2_USER, SMB2_PASS, SMB2_SHARE_DIR
#
# Needs sudo: the server is a kernel module.
#
#   .github/scripts/smb_server_ksmbd.sh
set -euo pipefail

user=testuser
pass=testpass
owner="$(id -un)"
root="${RUNNER_TEMP:?}/ksmbd"
share="$root/share"
mkdir -p "$share"

sudo apt-get update -q
sudo apt-get install -y -q ksmbd-tools
# The kernel of the runner leaves the module to a package of its own.
modinfo ksmbd >/dev/null 2>&1 ||
  sudo apt-get install -y -q "linux-modules-extra-$(uname -r)"
sudo modprobe ksmbd
echo "Linux $(uname -r), $(ksmbd.mountd --version 2>&1 | head -1)"

conf=/etc/ksmbd/ksmbd.conf
db=/etc/ksmbd/ksmbdpwd.db
sudo mkdir -p /etc/ksmbd
sudo tee "$conf" >/dev/null <<CONF
[global]
  interfaces = lo
  bind interfaces only = yes
  map to guest = bad user

[public]
  path = $share
  valid users = $user nopass
  read only = no
  create mask = 0664
  directory mask = 0775
  force user = $owner
  force group = $(id -gn)

[guest]
  path = $share
  read only = yes
  guest ok = yes
  force user = $owner
  force group = $(id -gn)
CONF
sudo rm -f "$db"
sudo ksmbd.adduser -a -p "$pass" "$user"
sudo ksmbd.adduser -a -p '' nopass

# The seed: 1 MiB of zeros, as the bootstrap writes it.
head -c 1048576 /dev/zero > "$share/dart_smb2_seed.bin"

# The package may have started a server with a configuration of its own.
sudo systemctl stop ksmbd 2>/dev/null || true
sudo ksmbd.mountd

for _ in $(seq 30); do
  if nc -z 127.0.0.1 445 2>/dev/null; then break; fi
  sleep 1
done
nc -z 127.0.0.1 445 || {
  echo "::error::ksmbd is not listening on 127.0.0.1:445"
  sudo dmesg | tail -n 50
  exit 1
}
sudo ss -ltn 'sport = :445'
echo "ksmbd listens on 127.0.0.1:445, share public, user $user"

{
  echo "SMB2_SERVER=ksmbd"
  echo "SMB2_USER=$user"
  echo "SMB2_PASS=$pass"
  echo "SMB2_SHARE_DIR=$share"
} >> "${GITHUB_ENV:?}"
