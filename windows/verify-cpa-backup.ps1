# Decrypt a CPA backup and check every file against its MANIFEST.
#   .\verify-cpa-backup.ps1                                  -> newest file in .\backups
#   .\verify-cpa-backup.ps1 -File x.gpg -KeepTo D:\restore   -> keep the decrypted data (for a restore)
param([string]$File, [string]$KeepTo)
. (Join-Path $PSScriptRoot '_common.ps1')
$git = Get-GitUsrBin
if (-not $File) { $File = (Get-ChildItem (Join-Path $d 'backups') -Filter 'cpa-*.gpg' | Sort-Object Name | Select-Object -Last 1).FullName }
if (-not $File) { throw 'no backup file given and none in .\backups' }
$File = (Resolve-Path $File).Path   # gpg needs an absolute path
$tmp = Join-Path $env:TEMP ('cpaverify' + [guid]::NewGuid().ToString('N'))
$gh = Join-Path $tmp 'gnupg'; New-Item -ItemType Directory -Force $gh | Out-Null
try {
  $pf = M (Join-Path $d 'gpg-passphrase.local.txt')
  & "$git\gpg.exe" --homedir (M $gh) --batch --quiet --pinentry-mode loopback --passphrase-file $pf --import (M (Join-Path $d 'cpa-backup-private.secret.asc')) 2>$null
  $tgz = Join-Path $tmp 'data.tar.gz'
  & "$git\gpg.exe" --homedir (M $gh) --batch --quiet --pinentry-mode loopback --passphrase-file $pf -o (M $tgz) -d (M $File)
  if ($LASTEXITCODE -ne 0) { throw 'decrypt failed (wrong key or passphrase?)' }
  $out = if ($KeepTo) { $KeepTo } else { Join-Path $tmp 'out' }
  New-Item -ItemType Directory -Force $out | Out-Null
  tar -xzf $tgz -C $out
  Push-Location (Join-Path $out 'cpa-data')
  $bad = & "$git\sha256sum.exe" --quiet -c MANIFEST.sha256 2>&1
  $rc = $LASTEXITCODE; $n = (Get-Content MANIFEST.sha256).Count
  Pop-Location
  if ($rc -ne 0) { throw "manifest mismatch: $bad" }
  "OK $(Split-Path $File -Leaf): $n files verified" + $(if ($KeepTo) { " -> $out\cpa-data" } else { '' })
} finally {
  & "$git\gpgconf.exe" --homedir (M $gh) --kill all 2>$null
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
