# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# A real SMB server on a Windows runner for test_app's server group and the
# integration suites: the system's own (the Server service), with a local
# user and a share "public" holding the 1 MiB seed of
# test/integration/bootstrap.dart, reached on 127.0.0.1:445 and closed to
# other machines. The password meets the runner's complexity policy. NTLM to
# the machine's own address passes the loopback check only with
# DisableLoopbackCheck set. The account "nopass" has an empty password, as
# in test/integration/docker-compose.yml: Windows takes those from the
# network only with LimitBlankPasswordUse off.
#
# Writes to $env:GITHUB_ENV:
#   SMB2_DEFINES  the --dart-define flags of the server group
#   SMB2_SERVER, SMB2_USER, SMB2_PASS, SMB2_SHARE_DIR
#                 the settings of the integration suites
#                 (test/integration/README.md)
#
#   pwsh .github/scripts/smb_server_windows.ps1
$ErrorActionPreference = 'Stop'

$user = 'smb2test'
$pass = 'Smb2-Test-pass1'
$dir = Join-Path $env:RUNNER_TEMP 'smb2share'

$secure = ConvertTo-SecureString $pass -AsPlainText -Force
if (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue)) {
  New-LocalUser -Name $user -Password $secure -PasswordNeverExpires -AccountNeverExpires | Out-Null
}
if (-not (Get-LocalUser -Name nopass -ErrorAction SilentlyContinue)) {
  New-LocalUser -Name nopass -NoPassword -AccountNeverExpires | Out-Null
  # Or the first logon has to change it.
  Set-LocalUser -Name nopass -PasswordNeverExpires $true
}

New-Item -ItemType Directory -Force -Path $dir | Out-Null
icacls $dir /grant "${user}:(OI)(CI)F" "nopass:(OI)(CI)F" | Out-Null
# The seed: 1 MiB of zeros, as the bootstrap writes it.
[IO.File]::WriteAllBytes((Join-Path $dir 'dart_smb2_seed.bin'), [byte[]]::new(1048576))

$lsa = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
New-ItemProperty -Path $lsa -Name DisableLoopbackCheck -Value 1 -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $lsa -Name LimitBlankPasswordUse -Value 0 -PropertyType DWord -Force | Out-Null
# The loopback does not go through the firewall.
New-NetFirewallRule -DisplayName 'SMB from this machine only' -Direction Inbound `
  -Protocol TCP -LocalPort 445 -Action Block | Out-Null

Set-Service -Name LanmanServer -StartupType Automatic
Start-Service -Name LanmanServer
if (-not (Get-SmbShare -Name public -ErrorAction SilentlyContinue)) {
  New-SmbShare -Name public -Path $dir -FullAccess $user, nopass | Out-Null
}
Get-SmbShare | Format-Table -AutoSize Name, Path
Get-SmbServerConfiguration | Format-List EnableSMB2Protocol, RequireSecuritySignature, EncryptData

if (-not (Test-NetConnection -ComputerName 127.0.0.1 -Port 445 -InformationLevel Quiet)) {
  throw 'The SMB server does not listen on 127.0.0.1:445'
}
Write-Output "SMB server on 127.0.0.1:445, share public, user $user"

"SMB2_DEFINES=--dart-define=SMB2_TEST_HOST=127.0.0.1 --dart-define=SMB2_TEST_SHARE=public --dart-define=SMB2_TEST_USER=$user --dart-define=SMB2_TEST_PASS=$pass" |
  Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8
@"
SMB2_SERVER=windows
SMB2_USER=$user
SMB2_PASS=$pass
SMB2_SHARE_DIR=$dir
"@ | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8
