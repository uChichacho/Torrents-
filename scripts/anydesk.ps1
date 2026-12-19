# ==============================================================================
# Script: Windows Cloud PC - AnyDesk (Fixed)
# Conversão do GitHub Actions Workflow para PowerShell Script (.ps1)
# ==============================================================================

# ------------------------------------------------------------------------------
# Senha de acesso não supervisionado: recebida de GitHub Secrets.
# ------------------------------------------------------------------------------
$anydeskPassword = [string]$env:ANYDESK_PASSWORD
if ([string]::IsNullOrWhiteSpace($anydeskPassword)) {
    throw "Configure o secret ANYDESK_PASSWORD nas configurações do repositório."
}
Write-Output "::add-mask::$anydeskPassword"

# ------------------------------------------------------------------------------
# Step 1: Install AnyDesk
# ------------------------------------------------------------------------------
Write-Host "[Step 1/2] Instalando o AnyDesk via Chocolatey..." -ForegroundColor Cyan
choco install anydesk -y --no-progress --ignore-checksums

# ------------------------------------------------------------------------------
# Step 2: Start AnyDesk, set password and show ID
# ------------------------------------------------------------------------------
Write-Host "`n[Step 2/2] Configurando o AnyDesk..." -ForegroundColor Cyan

$possiblePaths = @(
    "C:\Program Files (x86)\AnyDesk\AnyDesk.exe",
    "C:\Program Files\AnyDesk\AnyDesk.exe",
    "C:\ProgramData\chocolatey\lib\anydesk.install\tools\AnyDesk.exe"
)

$anydeskExe = $possiblePaths | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $anydeskExe) {
    throw "AnyDesk.exe não foi encontrado após a instalação."
}

Start-Process -FilePath $anydeskExe -ArgumentList "--start" -WindowStyle Hidden
Start-Sleep -Seconds 8

$id = $null

for ($i = 0; $i -lt 60 -and -not $id; $i++) {
    $output = & $anydeskExe --get-id 2>$null | Out-String
    $candidate = ($output -split '\s+') | Where-Object { $_ -match '^\d{6,}$' } | Select-Object -First 1

    if ($candidate -and $candidate -ne "0") {
        $id = $candidate.Trim()
    } else {
        Start-Sleep -Seconds 2
    }
}

if (-not $id) {
    throw "Não foi possível obter o ID do AnyDesk."
}

# Acesso não supervisionado
$anydeskPassword | & $anydeskExe --set-password _unattended_access
$anydeskPassword = $null

Write-Host "----------------------------------------------------" -ForegroundColor Green
Write-Host "ANYDESK ID: $id" -ForegroundColor Yellow
Write-Host "----------------------------------------------------" -ForegroundColor Green

# Finalização normal do script sem loop
