# scripts/magnet.ps1
# Recebe um Magnet e envia ao qBittorrent em modo sequencial.
# Não imprime o link nos logs.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$MagnetLink
)

$ErrorActionPreference = "Stop"

try {
    $MagnetLink = $MagnetLink.Trim()

    # Aceita xt= como primeiro parâmetro ou depois de outros parâmetros (&xt=).
    if ($MagnetLink -notmatch '(?i)^magnet:\?(?:xt=|[^#\s]*&xt=)') {
        throw "O valor recebido não parece ser um link Magnet válido."
    }

    $candidates = @(
        "$env:ProgramFiles\qBittorrent\qbittorrent.exe",
        "${env:ProgramFiles(x86)}\qBittorrent\qbittorrent.exe",
        "$env:LOCALAPPDATA\Programs\qBittorrent\qbittorrent.exe"
    )

    $qb = $candidates |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -First 1

    if (-not $qb) {
        $cmd = Get-Command "qbittorrent.exe" -ErrorAction SilentlyContinue
        if ($cmd) { $qb = $cmd.Source }
    }

    if (-not $qb) {
        throw "qBittorrent não encontrado no PC virtual."
    }

    Write-Host "qBittorrent encontrado. Enviando Magnet com modo sequencial."
    $arguments = @("--skip-dialog=true", "--sequential", $MagnetLink)
    $process = Start-Process -FilePath $qb -ArgumentList $arguments -PassThru

    Start-Sleep -Seconds 8
    $process.Refresh()

    if ($process.HasExited -and $process.ExitCode -ne 0) {
        throw "qBittorrent encerrou com código $($process.ExitCode)."
    }

    Write-Host "Solicitação enviada ao qBittorrent."
    Write-Host "Confirme na interface do qBittorrent se o torrent apareceu."
}
catch {
    Write-Error $_
    exit 1
}
