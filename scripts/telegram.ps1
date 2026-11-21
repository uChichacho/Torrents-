# Auxiliar Windows para fechamento organizado antes do cancelamento do workflow.
# O cancelamento real é solicitado pelo módulo Python do J2 via API do GitHub.
[CmdletBinding()]
param([ValidateSet("Status","PrepareStop")][string]$Action = "Status")

$ErrorActionPreference = "Stop"
$logDir = "C:\CloudSync\logs"
$logFile = Join-Path $logDir "telegram-control.log"

function Log([string]$Text) {
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    Write-Host $line
}
function State {
    foreach ($name in @("qbittorrent","MEGAsync","AnyDesk")) {
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        [pscustomobject]@{ Name=$name; Running=($procs.Count -gt 0); PIDs=(@($procs | ForEach-Object Id) -join ",") }
    }
}
if ($Action -eq "Status") { State | Format-Table -AutoSize; exit 0 }

Log "PrepareStop solicitado: fechamento organizado dos aplicativos."
# Mantém AnyDesk aberto para permitir intervenção remota.
foreach ($name in @("qbittorrent","MEGAsync")) {
    foreach ($proc in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
        try {
            if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
                [void]$proc.CloseMainWindow()
                Log "Pedido de fechamento enviado: $name PID=$($proc.Id)"
            } else {
                Log "$name PID=$($proc.Id) sem janela principal; não será encerrado à força."
            }
        } catch { Log "Falha ao fechar $name PID=$($proc.Id): $($_.Exception.Message)" }
    }
}
Start-Sleep -Seconds 8
Log "PrepareStop terminou. O workflow ainda precisa ser cancelado pela API do GitHub."
State | Format-Table -AutoSize
