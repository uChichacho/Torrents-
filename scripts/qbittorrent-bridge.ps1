# Ponte HTTP local e autenticada para adicionar Magnet ao qBittorrent.
# O Cloudflare Quick Tunnel encaminha somente para 127.0.0.1:8765.
$ErrorActionPreference = 'Stop'

$logDir = 'C:\CloudSync\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir 'qbittorrent-bridge.log'
$token = $env:QB_BRIDGE_TOKEN
if ([string]::IsNullOrWhiteSpace($token)) { throw 'QB_BRIDGE_TOKEN não foi definido.' }

function Write-BridgeLog([string]$Message) {
    Add-Content -LiteralPath $logFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message" -Encoding UTF8
}

function Send-Json($Context, [int]$Status, [hashtable]$Body) {
    $json = $Body | ConvertTo-Json -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $Context.Response.StatusCode = $Status
    $Context.Response.ContentType = 'application/json; charset=utf-8'
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.Close()
}

function Add-MagnetToQbittorrent([string]$Magnet) {
    $Magnet = $Magnet.Trim()
    if ($Magnet -notmatch '(?i)^magnet:\?(?:xt=|[^#\s]*&xt=)') {
        throw 'Link Magnet inválido.'
    }

    $candidates = @(
        "$env:ProgramFiles\qBittorrent\qbittorrent.exe",
        "${env:ProgramFiles(x86)}\qBittorrent\qbittorrent.exe",
        "$env:LOCALAPPDATA\Programs\qBittorrent\qbittorrent.exe"
    )
    $qb = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $qb) {
        $command = Get-Command 'qbittorrent.exe' -ErrorAction SilentlyContinue
        if ($command) { $qb = $command.Source }
    }
    if (-not $qb) { throw 'qBittorrent não encontrado.' }

    # ArgumentList preserva o Magnet inteiro, inclusive os caracteres '&' e '='.
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $qb
    $psi.WorkingDirectory = Split-Path -Parent $qb
    $psi.UseShellExecute = $false
    $psi.ArgumentList.Add('--skip-dialog=true')
    $psi.ArgumentList.Add('--sequential')
    $psi.ArgumentList.Add($Magnet)
    $process = [Diagnostics.Process]::Start($psi)
    if (-not $process) { throw 'Não foi possível iniciar o envio ao qBittorrent.' }

    # Quando já existe uma instância, o qBittorrent encaminha o Magnet para ela.
    # A instância auxiliar normalmente encerra rapidamente após encaminhar o link.
    [void]$process.WaitForExit(5000)
    if ($process.HasExited -and $process.ExitCode -ne 0) {
        throw "qBittorrent retornou código $($process.ExitCode)."
    }
    Start-Sleep -Milliseconds 700
    if (-not (Get-Process -Name 'qbittorrent' -ErrorAction SilentlyContinue)) {
        throw 'O processo do qBittorrent não está ativo após o envio.'
    }
}

$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add('http://127.0.0.1:8765/')

try {
    $listener.Start()
    Write-BridgeLog 'Ponte qBittorrent iniciada em 127.0.0.1:8765.'

    while ($listener.IsListening) {
        $context = $listener.GetContext()
        try {
            $request = $context.Request

            # Verificação de saúde usada pelo workflow antes de publicar o endereço.
            if ($request.HttpMethod -eq 'GET' -and $request.Url.AbsolutePath -eq '/health') {
                Send-Json $context 200 @{ ok = $true; service = 'qbittorrent-bridge' }
                continue
            }

            if ($request.HttpMethod -ne 'POST' -or $request.Url.AbsolutePath -ne '/add') {
                Send-Json $context 404 @{ ok = $false; error = 'Rota não encontrada.' }
                continue
            }

            $authorization = $request.Headers['Authorization']
            if ($authorization -cne "Bearer $token") {
                Write-BridgeLog 'Requisição recusada: token inválido.'
                Send-Json $context 401 @{ ok = $false; error = 'Não autorizado.' }
                continue
            }

            $reader = [IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
            $bodyText = $reader.ReadToEnd()
            $reader.Dispose()
            $body = $bodyText | ConvertFrom-Json
            Add-MagnetToQbittorrent ([string]$body.magnet)
            Write-BridgeLog 'Magnet encaminhado ao qBittorrent.'
            Send-Json $context 200 @{ ok = $true; message = 'Magnet encaminhado ao qBittorrent.' }
        }
        catch {
            Write-BridgeLog "ERRO: $($_.Exception.Message)"
            try { Send-Json $context 400 @{ ok = $false; error = $_.Exception.Message } } catch {}
        }
    }
}
catch {
    Write-BridgeLog "ERRO FATAL na ponte qBittorrent: $($_.Exception.Message)"
    Write-BridgeLog (($_ | Out-String).Trim())
    throw
}
finally {
    if ($listener.IsListening) { $listener.Stop() }
    $listener.Close()
    Write-BridgeLog 'Ponte qBittorrent encerrada.'
}
