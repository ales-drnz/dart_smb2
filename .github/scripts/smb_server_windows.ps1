# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# A real SMB server on a Windows runner for test_app's server group: the
# system's own (the Server service), with a local user and a share
# "public" holding the 1 MiB seed of test/integration/bootstrap.dart,
# reached on 127.0.0.1:445. The password meets the runner's complexity
# policy. NTLM to the machine's own address passes the loopback check only
# with DisableLoopbackCheck set.
#
# Writes to $env:GITHUB_ENV:
#   SMB2_DEFINES  the --dart-define flags of the server group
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

New-Item -ItemType Directory -Force -Path $dir | Out-Null
icacls $dir /grant "${user}:(OI)(CI)F" | Out-Null
# The seed: 1 MiB of zeros, as the bootstrap writes it.
[IO.File]::WriteAllBytes((Join-Path $dir 'dart_smb2_seed.bin'), [byte[]]::new(1048576))

New-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' `
  -Name DisableLoopbackCheck -Value 1 -PropertyType DWord -Force | Out-Null

Set-Service -Name LanmanServer -StartupType Automatic
Start-Service -Name LanmanServer
if (-not (Get-SmbShare -Name public -ErrorAction SilentlyContinue)) {
  New-SmbShare -Name public -Path $dir -FullAccess $user | Out-Null
}
Get-SmbShare | Format-Table -AutoSize Name, Path
Get-SmbServerConfiguration | Format-List EnableSMB2Protocol, RequireSecuritySignature, EncryptData

if (-not (Test-NetConnection -ComputerName 127.0.0.1 -Port 445 -InformationLevel Quiet)) {
  throw 'The SMB server does not listen on 127.0.0.1:445'
}
Write-Output "SMB server on 127.0.0.1:445, share public, user $user"

"SMB2_DEFINES=--dart-define=SMB2_TEST_HOST=127.0.0.1 --dart-define=SMB2_TEST_SHARE=public --dart-define=SMB2_TEST_USER=$user --dart-define=SMB2_TEST_PASS=$pass" |
  Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8
