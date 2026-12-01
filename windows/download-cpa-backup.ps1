# One-click: download the newest CPA backup from R2 into .\backups and verify it (decrypt + MANIFEST check).
#   .\download-cpa-backup.ps1            -> newest daily backup
#   .\download-cpa-backup.ps1 -List      -> list what is in the bucket
#   .\download-cpa-backup.ps1 -Name cpa-20261201-0400.tar.gz.gpg   -> a specific one (from daily/ or weekly/)
param([switch]$List, [string]$Name)
. (Join-Path $PSScriptRoot '_common.ps1')
$bucket = Read-R2Env
$rclone = Get-Rclone
if ($List) { & $rclone lsl "r2:$bucket"; exit $LASTEXITCODE }
$dst = Join-Path $d 'backups'; New-Item -ItemType Directory -Force $dst | Out-Null
if ($Name) {
  $src = (& $rclone lsf -R "r2:$bucket" | Where-Object { $_ -like "*/$Name" } | Select-Object -First 1)
  if (-not $src) { throw "$Name not found in r2:$bucket" }
  $out = Join-Path $dst $Name
} else {
  $newest = (& $rclone lsf "r2:$bucket/daily" | Sort-Object | Select-Object -Last 1)
  if (-not $newest) { throw "no backups in r2:$bucket/daily yet" }
  $src = "daily/$newest"; $out = Join-Path $dst $newest
}
"Downloading $src ..."
$s = Get-Date
& $rclone copyto "r2:$bucket/$src" $out --retries 5 --low-level-retries 10 --progress
if ($LASTEXITCODE -ne 0) { throw "download failed ($LASTEXITCODE)" }
"{0} {1:N0}MB in {2:N0}s" -f $out, ((Get-Item $out).Length / 1MB), ((Get-Date) - $s).TotalSeconds
& (Join-Path $d 'verify-cpa-backup.ps1') -File $out
