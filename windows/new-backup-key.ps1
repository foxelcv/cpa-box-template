# Make the backup encryption key pair (once, on your own PC). Uses Git for Windows' gpg; nothing leaves this folder.
#   .\new-backup-key.ps1
# Writes: cpa-backup-public.asc (give this to the box), cpa-backup-private.secret.asc + gpg-passphrase.local.txt
# (keep these here only, and keep an offline copy: without them no backup can be decrypted).
. (Join-Path $PSScriptRoot '_common.ps1')
$git = Get-GitUsrBin
$priv = Join-Path $d 'cpa-backup-private.secret.asc'
if (Test-Path $priv) { throw "$priv already exists: delete it first if you really want a new key (old backups need the old key)" }
$bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pass = [Convert]::ToBase64String($bytes).TrimEnd('=')
$pfile = Join-Path $d 'gpg-passphrase.local.txt'
[IO.File]::WriteAllText($pfile, $pass, (New-Object Text.UTF8Encoding $false))
$tmp = Join-Path $env:TEMP ('cpakey' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Force $tmp | Out-Null
try {
  $g = @('--homedir', (M $tmp), '--batch', '--pinentry-mode', 'loopback', '--passphrase-file', (M $pfile))
  & "$git\gpg.exe" @g --quick-generate-key 'CPA backup <cpa-backup@localhost>' rsa4096 cert never 2>$null
  $fpr = ((& "$git\gpg.exe" --homedir (M $tmp) --with-colons --list-keys) | Where-Object { $_ -like 'fpr:*' } | Select-Object -First 1).Split(':')[9]
  & "$git\gpg.exe" @g --quick-add-key $fpr rsa4096 encr never 2>$null
  & "$git\gpg.exe" --homedir (M $tmp) --batch --armor -o (M (Join-Path $d 'cpa-backup-public.asc')) --export $fpr
  & "$git\gpg.exe" @g --armor -o (M $priv) --export-secret-keys $fpr
  if (-not (Test-Path $priv)) { throw 'key export failed' }
  "key $fpr"
  "public key : $(Join-Path $d 'cpa-backup-public.asc')   <- give this file to the bot (setup-backup.sh)"
  "private key: $priv + gpg-passphrase.local.txt  <- stay on this PC; back them up offline"
} finally {
  & "$git\gpgconf.exe" --homedir (M $tmp) --kill all 2>$null
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
