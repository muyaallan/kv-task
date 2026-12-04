$root = Split-Path $PSScriptRoot
$hdr  = "$root\environment\data\task\include\kv_api.h"
$pri  = "$root\verifier\pristine_api.h"
Copy-Item $hdr $pri -Force
$a = (Get-FileHash $hdr).Hash; $b = (Get-FileHash $pri).Hash
if ($a -eq $b) { Write-Host "OK: byte-identical ($a)" -ForegroundColor Green }
else { Write-Host "MISMATCH" -ForegroundColor Red; exit 1 }