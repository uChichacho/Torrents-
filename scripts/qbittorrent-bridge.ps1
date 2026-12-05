<#
    Ponte independente qBittorrent + Cloudflare Quick Tunnel.

    Modo de inicialização (padrão):
      .\qbittorrent-bridge.ps1
      - prepara cloudflared, cria token, registra uma tarefa do Windows e
        aguarda a ponte local/pública ficar pronta. O JSON de conexão é salvo
        em RUNNER_TEMP para o upload-artifact do workflow.

    Modo interno da tarefa agendada:
      -RunService -ConfigPath <arquivo>
      - mantém HttpListener e cloudflared vivos fora do processo do step.

    O token nunca é escrito nos logs. O JSON de configuração contém o token e
    permanece no disco temporário do runner; NÃO deve ser enviado como log.
#>

[CmdletBinding()]
param(
    [switch]$RunService,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:LogDir = 'C:\CloudSync\logs'
$script:LogFile = Join-Path $script:LogDir 'qbittorrent-bridge.log'
$script:MaxMagnetLength = 60000
$script:BridgePort = 8765

New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null

function Write-BridgeLog {
    param(
        [ValidateSet('INFO', 'WARN', 'ERROR', 'FATAL')]
        [string]$Level = 'INFO',
        [string]$Event,
        [string]$Message
    )

    try {
        if (Test-Path -LiteralPath $script:LogFile) {
            $currentSize = (Get-Item -LiteralPath $script:LogFile).Length
            if ($currentSize -gt 20MB) {
                $previous = "$($script:LogFile).1"
                Remove-Item -LiteralPath $previous -Force -ErrorAction SilentlyContinue
                Move-Item -LiteralPath $script:LogFile -Destination $previous -Force
            }
        }

        $timestamp = [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:ss.fffK')
        $line = '{0} [{1}] [pid={2}] [{3}] {4}' -f $timestamp, $Level, $PID, $Event, $Message
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    }
    catch {
        Write-Warning "Não foi possível gravar no log da ponte: $($_.Exception.Message)"
    }
}

function Write-TextFileAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content
    )

    $directory = Split-Path -Parent $Path
    if ($directory) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
    $temporary = "$Path.tmp"
    $encoding = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($temporary, $Content, $encoding)
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Get-QBittorrentPath {
    $candidates = @(
        "$env:ProgramFiles\qBittorrent\qbittorrent.exe",
        "${env:ProgramFiles(x86)}\qBittorrent\qbittorrent.exe",
        "$env:LOCALAPPDATA\Programs\qBittorrent\qbittorrent.exe"
    )

    $path = $candidates |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -First 1

    if (-not $path) {
        $command = Get-Command 'qbittorrent.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($command) { $path = $command.Source }
    }

    if (-not $path) { throw 'qBittorrent não foi encontrado nos caminhos conhecidos nem no PATH.' }
    return $path
}

function Get-QBittorrentProcesses {
    return @(Get-Process -Name 'qbittorrent' -ErrorAction SilentlyContinue)
}

function Send-BridgeJson {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][int]$StatusCode,
        [Parameter(Mandatory)][hashtable]$Body
    )

    $json = $Body | ConvertTo-Json -Compress -Depth 5
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $response = $Context.Response
    $response.StatusCode = $StatusCode
    $response.ContentType = 'application/json; charset=utf-8'
    $response.ContentLength64 = $bytes.Length
    $response.Headers['Cache-Control'] = 'no-store'

    try {
        $response.OutputStream.Write($bytes, 0, $bytes.Length)
    }
    finally {
        $response.Close()
    }
}

function Add-MagnetToQBittorrent {
    param(
        [Parameter(Mandatory)][string]$Magnet,
        [Parameter(Mandatory)][string]$RequestId
    )

    $Magnet = $Magnet.Trim()
    if ($Magnet.Length -gt $script:MaxMagnetLength) {
        throw "Magnet excede o limite de $($script:MaxMagnetLength) caracteres."
    }
    if ($Magnet -notmatch '(?i)^magnet:\?(?:xt=|[^#\s]*&xt=)') {
        throw 'Link Magnet inválido ou sem parâmetro xt.'
    }

    $qbPath = Get-QBittorrentPath
    $before = Get-QBittorrentProcesses
    $beforePids = @($before | ForEach-Object { $_.Id })
    $magnetHash = [Convert]::ToHexString(
        [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Magnet))
    )

    Write-BridgeLog -Level INFO -Event 'MAGNET_RECEIVED' -Message "request_id=$RequestId; hash_sha256=$magnetHash; length=$($Magnet.Length); qBittorrent_before=$($before.Count); executable=$qbPath"

    # ArgumentList evita que &, = e outros caracteres do Magnet sejam interpretados pelo shell.
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $qbPath
    $startInfo.WorkingDirectory = Split-Path -Parent $qbPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    [void]$startInfo.ArgumentList.Add('--skip-dialog=true')
    [void]$startInfo.ArgumentList.Add('--sequential')
    [void]$startInfo.ArgumentList.Add($Magnet)

    $senderProcess = [System.Diagnostics.Process]::Start($startInfo)
    if (-not $senderProcess) {
        throw 'O Windows não conseguiu iniciar o processo de encaminhamento ao qBittorrent.'
    }

    # Não segurar a conexão por vários segundos: o qBittorrent aceita vários
    # envios à mesma instância; aguardamos apenas o suficiente para validar o processo.
    $exited = $senderProcess.WaitForExit(1000)
    if ($exited -and $senderProcess.ExitCode -ne 0) {
        throw "O processo de encaminhamento do qBittorrent retornou código $($senderProcess.ExitCode)."
    }

    $after = Get-QBittorrentProcesses
    $processDeadline = (Get-Date).AddSeconds(2)
    while ($after.Count -eq 0 -and (Get-Date) -lt $processDeadline) {
        Start-Sleep -Milliseconds 100
        $after = Get-QBittorrentProcesses
    }
    if ($after.Count -eq 0) {
        throw 'O qBittorrent não permaneceu ativo após receber o Magnet.'
    }

    $newPids = @($after | Where-Object { $_.Id -notin $beforePids } | ForEach-Object { $_.Id })
    $senderState = if ($exited) { "encerrado; exit_code=$($senderProcess.ExitCode)" } else { 'ainda ativo após 1 segundo' }
    $senderPid = $senderProcess.Id

    Write-BridgeLog -Level INFO -Event 'MAGNET_FORWARDED' -Message "request_id=$RequestId; sender_pid=$senderPid; sender_process=$senderState; qBittorrent_after=$($after.Count); qBittorrent_pids=$(@($after | ForEach-Object { $_.Id }) -join ','); new_pids=$($newPids -join ','); hash_sha256=$magnetHash"

    return @{
        ok = $true
        message = 'Magnet encaminhado ao qBittorrent.'
        request_id = $RequestId
        qBittorrent_pids = @($after | ForEach-Object { $_.Id })
    }
}

function Handle-BridgeRequest {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$BridgeToken,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TunnelPid
    )

    $request = $Context.Request
    $requestId = [Guid]::NewGuid().ToString('N')
    $path = $request.Url.AbsolutePath
    $method = $request.HttpMethod
    $remote = if ($request.RemoteEndPoint) { $request.RemoteEndPoint.ToString() } else { 'unknown' }
    $userAgent = [string]$request.UserAgent

    Write-BridgeLog -Level INFO -Event 'HTTP_REQUEST' -Message "request_id=$requestId; method=$method; path=$path; remote=$remote; content_length=$($request.ContentLength64); user_agent=$userAgent"

    if ($method -eq 'GET' -and $path -eq '/health') {
        $qbProcesses = Get-QBittorrentProcesses
        Send-BridgeJson -Context $Context -StatusCode 200 -Body @{
            ok = $true
            service = 'qbittorrent-bridge'
            run_id = $RunId
            bridge_pid = $PID
            tunnel_pid = $TunnelPid
            qBittorrent_active = ($qbProcesses.Count -gt 0)
        }
        Write-BridgeLog -Level INFO -Event 'HEALTH_OK' -Message "request_id=$requestId; remote=$remote; qBittorrent_active=$($qbProcesses.Count -gt 0)"
        return
    }

    if ($method -ne 'POST' -or $path -ne '/add') {
        Write-BridgeLog -Level WARN -Event 'HTTP_NOT_FOUND' -Message "request_id=$requestId; method=$method; path=$path; remote=$remote"
        Send-BridgeJson -Context $Context -StatusCode 404 -Body @{ ok = $false; error = 'Rota não encontrada.'; request_id = $requestId }
        return
    }

    $authorization = [string]$request.Headers['Authorization']
    if ($authorization -cne "Bearer $BridgeToken") {
        Write-BridgeLog -Level WARN -Event 'AUTH_REJECTED' -Message "request_id=$requestId; remote=$remote; authorization_header_present=$(-not [string]::IsNullOrWhiteSpace($authorization)); supplied_length=$($authorization.Length)"
        Send-BridgeJson -Context $Context -StatusCode 401 -Body @{ ok = $false; error = 'Não autorizado.'; request_id = $requestId }
        return
    }

    if ($request.ContentLength64 -gt 100000) {
        Write-BridgeLog -Level WARN -Event 'REQUEST_TOO_LARGE' -Message "request_id=$requestId; length=$($request.ContentLength64)"
        Send-BridgeJson -Context $Context -StatusCode 413 -Body @{ ok = $false; error = 'Corpo da solicitação excede o limite.'; request_id = $requestId }
        return
    }

    try {
        $reader = [System.IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
        try { $bodyText = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $body = $bodyText | ConvertFrom-Json -ErrorAction Stop
        $magnet = [string]$body.magnet
        $result = Add-MagnetToQBittorrent -Magnet $magnet -RequestId $requestId
        Send-BridgeJson -Context $Context -StatusCode 200 -Body $result
        Write-BridgeLog -Level INFO -Event 'HTTP_RESPONSE' -Message "request_id=$requestId; status=200; remote=$remote"
    }
    catch {
        $detail = $_.Exception.Message
        Write-BridgeLog -Level ERROR -Event 'MAGNET_FAILED' -Message "request_id=$requestId; remote=$remote; error=$detail; exception=$($_.Exception.GetType().FullName)"
        try {
            Send-BridgeJson -Context $Context -StatusCode 502 -Body @{
                ok = $false
                error = $detail
                request_id = $requestId
            }
        }
        catch {
            Write-BridgeLog -Level WARN -Event 'HTTP_ERROR_RESPONSE_FAILED' -Message "request_id=$requestId; error=$($_.Exception.Message)"
        }
    }
}

function Start-BridgeService {
    param([Parameter(Mandatory)][string]$ServiceConfigPath)

    if (-not (Test-Path -LiteralPath $ServiceConfigPath)) {
        throw "Arquivo de configuração da ponte não encontrado: $ServiceConfigPath"
    }

    $config = Get-Content -LiteralPath $ServiceConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $bridgeToken = [string]$config.token
    $runId = [string]$config.run_id
    $runtimePath = [string]$config.runtime_path
    $cloudflaredPath = [string]$config.cloudflared_path
    $taskName = [string]$config.task_name

    if ([string]::IsNullOrWhiteSpace($bridgeToken) -or [string]::IsNullOrWhiteSpace($runId)) {
        throw 'Configuração incompleta: token ou run_id ausente.'
    }
    if (-not (Test-Path -LiteralPath $cloudflaredPath)) {
        throw "cloudflared.exe não encontrado: $cloudflaredPath"
    }

    Write-BridgeLog -Level INFO -Event 'SERVICE_STARTING' -Message "run_id=$runId; task=$taskName; script=$PSCommandPath; config=$ServiceConfigPath"

    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$script:BridgePort/")
    $tunnelProcess = $null
    $serviceStarted = Get-Date
    $lastHealthCheck = Get-Date
    $lastHeartbeat = Get-Date
    $publicUrl = $null
    $tunnelFailureLogged = $false

    try {
        $listener.Start()
        Write-BridgeLog -Level INFO -Event 'LOCAL_LISTENER_READY' -Message "url=http://127.0.0.1:$script:BridgePort/; run_id=$runId"

        $timeTag = Get-Date -Format 'yyyyMMdd-HHmmss'
        $cloudflaredStdout = Join-Path $script:LogDir "cloudflared-$runId-$timeTag-stdout.log"
        $cloudflaredStderr = Join-Path $script:LogDir "cloudflared-$runId-$timeTag-stderr.log"

        Write-BridgeLog -Level INFO -Event 'TUNNEL_STARTING' -Message "executable=$cloudflaredPath; target=http://127.0.0.1:$script:BridgePort; stdout=$cloudflaredStdout; stderr=$cloudflaredStderr"
        $tunnelProcess = Start-Process -FilePath $cloudflaredPath `
            -ArgumentList @('tunnel', '--url', "http://127.0.0.1:$script:BridgePort", '--no-autoupdate', '--loglevel', 'info') `
            -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $cloudflaredStdout `
            -RedirectStandardError $cloudflaredStderr

        Write-BridgeLog -Level INFO -Event 'TUNNEL_PROCESS_STARTED' -Message "pid=$($tunnelProcess.Id); run_id=$runId"

        $urlDeadline = (Get-Date).AddSeconds(150)
        while ((Get-Date) -lt $urlDeadline -and -not $publicUrl) {
            if ($tunnelProcess.HasExited) {
                Write-BridgeLog -Level FATAL -Event 'TUNNEL_EXITED_DURING_START' -Message "pid=$($tunnelProcess.Id); exit_code=$($tunnelProcess.ExitCode)"
                break
            }

            foreach ($logPath in @($cloudflaredStdout, $cloudflaredStderr)) {
                if (Test-Path -LiteralPath $logPath) {
                    $matches = Select-String -LiteralPath $logPath -Pattern 'https://[a-z0-9-]+\.trycloudflare\.com' -AllMatches -ErrorAction SilentlyContinue
                    foreach ($line in $matches) {
                        if ($line.Matches.Count -gt 0) {
                            $publicUrl = $line.Matches[0].Value.TrimEnd('/')
                            break
                        }
                    }
                }
                if ($publicUrl) { break }
            }

            if (-not $publicUrl) { Start-Sleep -Seconds 2 }
        }

        if (-not $publicUrl) {
            foreach ($path in @($cloudflaredStdout, $cloudflaredStderr)) {
                if (Test-Path -LiteralPath $path) {
                    Write-BridgeLog -Level ERROR -Event 'TUNNEL_START_LOG_TAIL' -Message ((Get-Content -LiteralPath $path -Tail 35 -ErrorAction SilentlyContinue) -join ' | ')
                }
            }
            throw 'Cloudflare não forneceu um endereço trycloudflare.com dentro de 150 segundos.'
        }

        Write-BridgeLog -Level INFO -Event 'TUNNEL_URL_CREATED' -Message "url=$publicUrl; tunnel_pid=$($tunnelProcess.Id)"

        $publicReady = $false
        $healthDeadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $healthDeadline -and -not $publicReady) {
            if ($tunnelProcess.HasExited) { break }
            try {
                $health = Invoke-RestMethod -Uri ($publicUrl + '/health') -TimeoutSec 8 -ErrorAction Stop
                $publicReady = [bool]$health.ok
                if ($publicReady) {
                    Write-BridgeLog -Level INFO -Event 'PUBLIC_HEALTH_OK' -Message "url=$publicUrl; run_id=$runId"
                    break
                }
            }
            catch {
                Write-BridgeLog -Level WARN -Event 'PUBLIC_HEALTH_RETRY' -Message "url=$publicUrl; error=$($_.Exception.Message)"
                Start-Sleep -Seconds 3
            }
        }

        if (-not $publicReady) {
            throw 'O endereço Cloudflare foi criado, mas não respondeu ao teste público /health.'
        }

        $runtime = [ordered]@{
            url = $publicUrl
            token = $bridgeToken
            run_id = $runId
            created_utc = [DateTime]::UtcNow.ToString('o')
        }
        $runtimeJson = $runtime | ConvertTo-Json -Compress -Depth 4
        Write-TextFileAtomic -Path $runtimePath -Content $runtimeJson
        Write-BridgeLog -Level INFO -Event 'RUNTIME_FILE_PUBLISHED' -Message "path=$runtimePath; run_id=$runId; token_not_logged=true"
        Write-BridgeLog -Level INFO -Event 'SERVICE_READY' -Message "local=http://127.0.0.1:$script:BridgePort; public=$publicUrl; tunnel_pid=$($tunnelProcess.Id); run_id=$runId"

        # O listener usa BeginGetContext para permitir monitoramento periódico do túnel.
        $pendingContext = $listener.BeginGetContext($null, $null)
        while ($listener.IsListening) {
            if ($pendingContext.AsyncWaitHandle.WaitOne(3000)) {
                $context = $listener.EndGetContext($pendingContext)
                $pendingContext = $listener.BeginGetContext($null, $null)
                try {
                    Handle-BridgeRequest -Context $context -BridgeToken $bridgeToken -RunId $runId -TunnelPid $tunnelProcess.Id
                }
                catch {
                    Write-BridgeLog -Level ERROR -Event 'REQUEST_HANDLER_UNHANDLED' -Message "error=$($_.Exception.Message); stack=$($_.ScriptStackTrace)"
                    try { Send-BridgeJson -Context $context -StatusCode 500 -Body @{ ok = $false; error = 'Erro interno na ponte.' } } catch {}
                }
            }

            if ($tunnelProcess.HasExited -and -not $tunnelFailureLogged) {
                $tunnelFailureLogged = $true
                Write-BridgeLog -Level FATAL -Event 'TUNNEL_PROCESS_EXITED' -Message "pid=$($tunnelProcess.Id); exit_code=$($tunnelProcess.ExitCode); url=$publicUrl; run_id=$runId; action=quick_tunnel_url_may_no_longer_be_valid"
            }

            $now = Get-Date
            if (($now - $lastHeartbeat).TotalSeconds -ge 60) {
                $qb = Get-QBittorrentProcesses
                $tunnelState = if ($tunnelProcess.HasExited) { "ENCERRADO:$($tunnelProcess.ExitCode)" } else { 'ATIVO' }
                $uptime = [Math]::Round(($now - $serviceStarted).TotalMinutes, 1)
                Write-BridgeLog -Level INFO -Event 'HEARTBEAT' -Message "uptime_min=$uptime; listener=$($listener.IsListening); tunnel=$tunnelState; tunnel_pid=$($tunnelProcess.Id); qBittorrent_count=$($qb.Count); run_id=$runId"
                $lastHeartbeat = $now
            }

            if (($now - $lastHealthCheck).TotalSeconds -ge 60 -and -not $tunnelProcess.HasExited) {
                try {
                    $health = Invoke-RestMethod -Uri ($publicUrl + '/health') -TimeoutSec 8 -ErrorAction Stop
                    if (-not $health.ok) {
                        Write-BridgeLog -Level WARN -Event 'PUBLIC_HEALTH_UNEXPECTED' -Message "url=$publicUrl; response_ok=false"
                    }
                }
                catch {
                    Write-BridgeLog -Level WARN -Event 'PUBLIC_HEALTH_CHECK_FAILED' -Message "url=$publicUrl; error=$($_.Exception.Message); note=cloudflared_may_reconnect_automatically"
                }
                $lastHealthCheck = Get-Date
            }
        }
    }
    catch {
        Write-BridgeLog -Level FATAL -Event 'SERVICE_FATAL' -Message "run_id=$runId; error=$($_.Exception.Message); type=$($_.Exception.GetType().FullName); stack=$($_.ScriptStackTrace)"
        throw
    }
    finally {
        if ($listener -and $listener.IsListening) {
            try { $listener.Stop() } catch {}
        }
        if ($listener) {
            try { $listener.Close() } catch {}
        }
        if ($tunnelProcess -and -not $tunnelProcess.HasExited) {
            try {
                Write-BridgeLog -Level WARN -Event 'SERVICE_STOPPING_TUNNEL' -Message "pid=$($tunnelProcess.Id); run_id=$runId"
                $tunnelProcess.CloseMainWindow() | Out-Null
                if (-not $tunnelProcess.WaitForExit(5000)) { $tunnelProcess.Kill() }
            }
            catch {
                Write-BridgeLog -Level WARN -Event 'TUNNEL_STOP_FAILED' -Message $_.Exception.Message
            }
        }
        Write-BridgeLog -Level WARN -Event 'SERVICE_STOPPED' -Message "run_id=$runId"
    }
}

function Start-BridgeTask {
    $runId = [string]$env:GITHUB_RUN_ID
    if ([string]::IsNullOrWhiteSpace($runId)) {
        $runId = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    }

    $runtimeRoot = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        $env:RUNNER_TEMP
    }
    else {
        $script:LogDir
    }

    $runtimePath = Join-Path $runtimeRoot 'qbittorrent-bridge-runtime.json'
    $configPath = Join-Path $script:LogDir "qbittorrent-bridge-config-$runId.json"
    $taskName = "CloudPC-qBittorrentBridge-$runId"
    $toolDir = 'C:\CloudSync\tools'
    $cloudflaredPath = Join-Path $toolDir 'cloudflared.exe'
    $downloadUrl = 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe'

    Write-BridgeLog -Level INFO -Event 'LAUNCHER_START' -Message "run_id=$runId; runtime_path=$runtimePath; task=$taskName; user=$([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
    New-Item -ItemType Directory -Force -Path $toolDir | Out-Null
    Remove-Item -LiteralPath $runtimePath -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path -LiteralPath $cloudflaredPath) -or (Get-Item -LiteralPath $cloudflaredPath).Length -lt 1000000) {
        $downloaded = $false
        for ($attempt = 1; $attempt -le 3 -and -not $downloaded; $attempt++) {
            try {
                Write-BridgeLog -Level INFO -Event 'CLOUDFLARED_DOWNLOAD_START' -Message "attempt=$attempt; url=$downloadUrl"
                Invoke-WebRequest -Uri $downloadUrl -OutFile $cloudflaredPath -TimeoutSec 120
                if (-not (Test-Path -LiteralPath $cloudflaredPath) -or (Get-Item -LiteralPath $cloudflaredPath).Length -lt 1000000) {
                    throw 'O arquivo cloudflared.exe baixado está ausente ou incompleto.'
                }
                $downloaded = $true
                Write-BridgeLog -Level INFO -Event 'CLOUDFLARED_DOWNLOAD_OK' -Message "path=$cloudflaredPath; bytes=$((Get-Item -LiteralPath $cloudflaredPath).Length)"
            }
            catch {
                Write-BridgeLog -Level WARN -Event 'CLOUDFLARED_DOWNLOAD_FAILED' -Message "attempt=$attempt; error=$($_.Exception.Message)"
                Remove-Item -LiteralPath $cloudflaredPath -Force -ErrorAction SilentlyContinue
                if ($attempt -lt 3) { Start-Sleep -Seconds (3 * $attempt) }
            }
        }
        if (-not $downloaded) { throw 'Não foi possível baixar cloudflared.exe após três tentativas.' }
    }
    else {
        Write-BridgeLog -Level INFO -Event 'CLOUDFLARED_BINARY_REUSED' -Message "path=$cloudflaredPath; bytes=$((Get-Item -LiteralPath $cloudflaredPath).Length)"
    }

    # Um token novo por execução; nunca registrar seu valor.
    $tokenBytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($tokenBytes) } finally { $rng.Dispose() }
    $bridgeToken = [Convert]::ToHexString($tokenBytes)

    $config = [ordered]@{
        token = $bridgeToken
        run_id = $runId
        runtime_path = $runtimePath
        cloudflared_path = $cloudflaredPath
        task_name = $taskName
    }
    Write-TextFileAtomic -Path $configPath -Content ($config | ConvertTo-Json -Compress -Depth 4)

    # O arquivo contém o token e é mantido apenas no runner. Ele não é incluído no artefato de logs.
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        & icacls.exe $configPath '/inheritance:r' '/grant:r' "$identity`:(F)" 'SYSTEM:(F)' | Out-Null
        Write-BridgeLog -Level INFO -Event 'CONFIG_ACL_APPLIED' -Message "path=$configPath; allowed=$identity,SYSTEM"
    }
    catch {
        Write-BridgeLog -Level WARN -Event 'CONFIG_ACL_WARNING' -Message "path=$configPath; error=$($_.Exception.Message)"
    }

    # O processo é criado pelo Agendador de Tarefas, fora da árvore do step do Actions.
    $pwshPath = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwshPath)) { throw "PowerShell 7 não encontrado em $pwshPath" }
    $quotedScript = '"' + $PSCommandPath + '"'
    $quotedConfig = '"' + $configPath + '"'
    $arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $quotedScript -RunService -ConfigPath $quotedConfig"

    $taskAction = New-ScheduledTaskAction -Execute $pwshPath -Argument $arguments -WorkingDirectory (Split-Path -Parent $PSCommandPath)
    $taskPrincipal = New-ScheduledTaskPrincipal `
        -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
        -LogonType Interactive `
        -RunLevel Highest
    $taskSettings = New-ScheduledTaskSettingsSet `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew `
        -StartWhenAvailable `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries

    try {
        $existingTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($existingTask) {
            Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        }

        Register-ScheduledTask -TaskName $taskName `
            -Action $taskAction `
            -Principal $taskPrincipal `
            -Settings $taskSettings `
            -Description "qBittorrent Cloudflare bridge for GitHub Actions run $runId" `
            -Force | Out-Null
        Write-BridgeLog -Level INFO -Event 'TASK_REGISTERED' -Message "task=$taskName; executable=$pwshPath; script=$PSCommandPath"

        Start-ScheduledTask -TaskName $taskName
        Write-BridgeLog -Level INFO -Event 'TASK_STARTED' -Message "task=$taskName; run_id=$runId"
    }
    catch {
        Write-BridgeLog -Level FATAL -Event 'TASK_START_FAILED' -Message "task=$taskName; error=$($_.Exception.Message); stack=$($_.ScriptStackTrace)"
        throw
    }

    $deadline = (Get-Date).AddMinutes(4)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $runtimePath) {
            try {
                $runtime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($runtime.url -and $runtime.token -and [string]$runtime.run_id -eq $runId) {
                    Write-BridgeLog -Level INFO -Event 'LAUNCHER_READY' -Message "run_id=$runId; url=$($runtime.url); task=$taskName; token_not_logged=true"
                    Write-Host 'Ponte qBittorrent/Cloudflare validada. Arquivo de conexão pronto para publicação.'
                    Write-Host "Tarefa independente: $taskName"
                    Write-Host "Log detalhado: $script:LogFile"
                    return
                }
            }
            catch {
                Write-BridgeLog -Level WARN -Event 'RUNTIME_FILE_NOT_READY' -Message $_.Exception.Message
            }
        }

        $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task -and [string]$task.State -eq 'Disabled') {
            throw "A tarefa agendada $taskName está desabilitada."
        }
        if ($taskInfo -and $taskInfo.LastTaskResult -notin @(0, 267009)) {
            Write-BridgeLog -Level WARN -Event 'TASK_LAST_RESULT' -Message "task=$taskName; last_result=$($taskInfo.LastTaskResult); state=$($task.State)"
        }
        Start-Sleep -Seconds 2
    }

    Write-BridgeLog -Level FATAL -Event 'LAUNCHER_TIMEOUT' -Message "run_id=$runId; task=$taskName; waited_seconds=240"
    Write-Host 'Últimas linhas do log da ponte:'
    Get-Content -LiteralPath $script:LogFile -Tail 100 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
    throw 'A ponte não ficou pronta dentro de 4 minutos. Consulte qbittorrent-bridge.log e os logs cloudflared.'
}

try {
    if ($RunService) {
        if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
            throw 'No modo -RunService, informe -ConfigPath.'
        }
        Start-BridgeService -ServiceConfigPath $ConfigPath
    }
    else {
        Start-BridgeTask
    }
}
catch {
    Write-BridgeLog -Level FATAL -Event 'SCRIPT_EXIT_ERROR' -Message "error=$($_.Exception.Message); type=$($_.Exception.GetType().FullName); stack=$($_.ScriptStackTrace)"
    throw
}
