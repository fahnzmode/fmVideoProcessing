#Requires -RunAsAdministrator
# Copies fmVideoProcessing.psm1 into the machine-wide module path so `Import-Module fmVideoProcessing` picks it up.
$dest = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\fmVideoProcessing'
New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'fmVideoProcessing.psm1') $dest -Force
Write-Host "Installed to $dest" -ForegroundColor Green
