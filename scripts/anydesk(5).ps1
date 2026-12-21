# ==============================================================================
# Script: Windows Cloud PC - AnyDesk (Fixed)
# Conversão do GitHub Actions Workflow para PowerShell Script (.ps1)
# ===============================================================================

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

# Formata IDs de 10 dígitos como 1 539 701 982.
# IDs de 9 dígitos permanecem no padrão 123 456 789.
if ($id -match '^(\d)(\d{3})(\d{3})(\d{3})$') {
    $formattedId = "$($Matches[1]) $($Matches[2]) $($Matches[3]) $($Matches[4])"
} elseif ($id -match '^(\d{3})(\d{3})(\d{3})$') {
    $formattedId = "$($Matches[1]) $($Matches[2]) $($Matches[3])"
} else {
    $formattedId = $id
}

# A senha deve existir em GitHub Secrets como ANYDESK_PASSWORD.
# Não colocar a senha diretamente neste arquivo.
$anydeskPassword = $env:ANYDESK_PASSWORD

if ([string]::IsNullOrWhiteSpace($anydeskPassword)) {
    throw "O segredo ANYDESK_PASSWORD não foi disponibilizado para este passo do workflow."
}

# Solicita ao GitHub Actions que masque a senha caso ela apareça acidentalmente no log.
Write-Output "::add-mask::$anydeskPassword"

# Configura a senha sem exibi-la no log. Mantido o perfil do script original.
$anydeskPassword | & $anydeskExe --set-password _full_access 2>&1 | Out-Null

Write-Host "----------------------------------------------------" -ForegroundColor Green
Write-Host "ANYDESK ID: $formattedId" -ForegroundColor Yellow
Write-Host "----------------------------------------------------" -ForegroundColor Green

# Finalização normal do script sem loop
