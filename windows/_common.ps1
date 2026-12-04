# Shared helpers for the Windows backup scripts (dot-sourced). Files next to the scripts:
#   r2.local.env                    R2_ACCESS_KEY_ID= / R2_SECRET_ACCESS_KEY= / R2_ENDPOINT= / R2_BUCKET=   (read-only token is enough here)
#   gpg-passphrase.local.txt        passphrase of the private key          } made by new-backup-key.ps1;
#   cpa-backup-private.secret.asc   private key (never copy it to a box)   } keep them only on this PC
#   cpa-backup-public.asc           public key (this one goes to the box: setup-backup.sh)
$ErrorActionPreference = 'Stop'
$d = $PSScriptRoot
function Get-GitUsrBin {
  $g = Get-Command git.exe -ErrorAction SilentlyContinue
  $c = @()
  if ($g) { $c += (Join-Path (Split-Path (Split-Path $g.Source)) 'usr\bin') }
  $c += 'C:\Program Files\Git\usr\bin', "$env:LOCALAPPDATA\Programs\Git\usr\bin"
  foreach ($p in $c) { if (Test-Path (Join-Path $p 'gpg.exe')) { return $p } }
  throw 'Git for Windows (with gpg.exe) not found: install it from https://git-scm.com/download/win'
}
function M($p) { $p = $p -replace '\\', '/'; '/' + $p.Substring(0, 1).ToLower() + $p.Substring(2) }   # msys path for Git's gpg
function Read-R2Env {
  $f = Join-Path $d 'r2.local.env'
  if (-not (Test-Path $f)) { throw "missing $f (copy r2.local.env.example and fill it in)" }
  $h = @{}
  foreach ($l in Get-Content $f) { if ($l -match '^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$') { $h[$Matches[1]] = $Matches[2].Trim('"') } }
  foreach ($k in 'R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY', 'R2_ENDPOINT') { if (-not $h[$k]) { throw "$k missing in $f" } }
  if (-not $h['R2_BUCKET']) { $h['R2_BUCKET'] = 'cpa-backups' }
  $env:CPA_R2_PREFIX = $h['R2_PREFIX']
  $env:RCLONE_CONFIG = 'NUL'
  $env:RCLONE_CONFIG_R2_TYPE = 's3'; $env:RCLONE_CONFIG_R2_PROVIDER = 'Cloudflare'
  $env:RCLONE_CONFIG_R2_ACCESS_KEY_ID = $h['R2_ACCESS_KEY_ID']
  $env:RCLONE_CONFIG_R2_SECRET_ACCESS_KEY = $h['R2_SECRET_ACCESS_KEY']
  $env:RCLONE_CONFIG_R2_ENDPOINT = $h['R2_ENDPOINT']
  $env:RCLONE_CONFIG_R2_NO_CHECK_BUCKET = 'true'
  $h['R2_BUCKET']
}
function Get-Rclone {
  $r = Get-Command rclone.exe -ErrorAction SilentlyContinue
  if ($r) { return $r.Source }
  $local = Join-Path $d 'bin\rclone.exe'
  if (Test-Path $local) { return $local }
  'rclone not found: downloading it into .\bin ...'| Write-Host
  $tmp = Join-Path $env:TEMP ('rclone' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Force $tmp | Out-Null
  $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
  Invoke-WebRequest "https://downloads.rclone.org/rclone-current-windows-$arch.zip" -OutFile "$tmp\r.zip" -UseBasicParsing
  Expand-Archive "$tmp\r.zip" $tmp -Force
  New-Item -ItemType Directory -Force (Split-Path $local) | Out-Null
  Copy-Item (Get-ChildItem $tmp -Recurse -Filter rclone.exe | Select-Object -First 1).FullName $local
  Remove-Item -Recurse -Force $tmp
  $local
}
