<#
    Consumidor da caixa de entrada privada do GitHub Issues para qBittorrent.
    O runner consulta comentários de uma Issue fixa e adiciona os Magnets diretamente
    à instância qBittorrent já aberta. Não usa Cloudflare, Tailscale, portas públicas,
    artefatos de conexão ou tokens de ponte.
#>
[CmdletBinding()]
param(
    [switch]$RunInbox,
    [int]$DurationMinutes = 330,
    [int]$PollSeconds = 8
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:LogDir = 'C:\CloudSync\logs'
$script:LogFile = Join-Path $script:LogDir 'qbittorrent-bridge.log'
$script:MaxMagnetLength = 60000
$script:IssueTitle = '[BOT] Caixa de entrada qBittorrent'
$script:Marker = '<!-- QB-MAGNET-V1 -->'
New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null

function Write-BridgeLog {
    param([ValidateSet('INFO','WARN','ERROR','FATAL')][string]$Level='INFO',[string]$Event,[string]$Message)
    try {
        if ((Test-Path -LiteralPath $script:LogFile) -and (Get-Item -LiteralPath $script:LogFile).Length -gt 20MB) {
            Move-Item -LiteralPath $script:LogFile -Destination ($script:LogFile + '.1') -Force
        }
        $line = '{0} [{1}] [pid={2}] [{3}] {4}' -f [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:ss.fffK'),$Level,$PID,$Event,$Message
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
        Write-Host $line
    } catch { Write-Warning "Falha ao gravar log: $($_.Exception.Message)" }
}
function Get-QBittorrentPath {
    $candidates=@("$env:ProgramFiles\qBittorrent\qbittorrent.exe","${env:ProgramFiles(x86)}\qBittorrent\qbittorrent.exe","$env:LOCALAPPDATA\Programs\qBittorrent\qbittorrent.exe")
    $p=$candidates|Where-Object {$_ -and (Test-Path -LiteralPath $_)}|Select-Object -First 1
    if(-not $p){$c=Get-Command qbittorrent.exe -ErrorAction SilentlyContinue|Select-Object -First 1;if($c){$p=$c.Source}}
    if(-not $p){throw 'qBittorrent.exe não encontrado.'}; return $p
}
function Get-QBittorrentProcesses { @(Get-Process -Name qbittorrent -ErrorAction SilentlyContinue) }
function Add-MagnetToQBittorrent {
    param([string]$Magnet,[string]$RequestId)
    $Magnet=$Magnet.Trim()
    if($Magnet.Length -gt $script:MaxMagnetLength){throw 'Magnet excede 60000 caracteres.'}
    if($Magnet -notmatch '(?i)^magnet:\?(?:xt=|[^#\s]*&xt=)'){throw 'Link Magnet inválido ou sem parâmetro xt.'}
    $qb=Get-QBittorrentPath; $before=Get-QBittorrentProcesses; $pidsBefore=@($before|% Id)
    $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Magnet)))
    Write-BridgeLog INFO 'MAGNET_RECEIVED' "id=$RequestId; sha256=$hash; length=$($Magnet.Length); qBittorrent_before=$($before.Count)"
    $si=[Diagnostics.ProcessStartInfo]::new();$si.FileName=$qb;$si.WorkingDirectory=Split-Path -Parent $qb;$si.UseShellExecute=$false;$si.CreateNoWindow=$true
    [void]$si.ArgumentList.Add('--skip-dialog=true');[void]$si.ArgumentList.Add('--sequential');[void]$si.ArgumentList.Add($Magnet)
    $proc=[Diagnostics.Process]::Start($si);if(-not $proc){throw 'Windows não iniciou o encaminhamento ao qBittorrent.'}
    $exited=$proc.WaitForExit(1500);if($exited -and $proc.ExitCode -ne 0){throw "qBittorrent retornou código $($proc.ExitCode)."}
    $after=Get-QBittorrentProcesses;$deadline=(Get-Date).AddSeconds(3)
    while($after.Count -eq 0 -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 150;$after=Get-QBittorrentProcesses}
    if($after.Count -eq 0){throw 'qBittorrent não permaneceu ativo após o envio.'}
    Write-BridgeLog INFO 'MAGNET_FORWARDED' "id=$RequestId; sender_pid=$($proc.Id); sender_exited=$exited; qBittorrent_pids=$(@($after|% Id) -join ','); sha256=$hash"
}
function Invoke-GitHubApi {
    param([string]$Method,[string]$Path,[object]$Body=$null)
    $uri="$($env:GITHUB_API_URL.TrimEnd('/'))$Path"
    $headers=@{Authorization="Bearer $env:GITHUB_TOKEN";Accept='application/vnd.github+json';'X-GitHub-Api-Version'='2022-11-28';'User-Agent'='CloudPC-qBittorrent-Inbox'}
    $requestArgs=@{Uri=$uri;Method=$Method;Headers=$headers;TimeoutSec=25;ErrorAction='Stop'}
    if($null -ne $Body){$requestArgs.ContentType='application/json';$requestArgs.Body=($Body|ConvertTo-Json -Depth 8 -Compress)}
    Invoke-RestMethod @requestArgs
}
function Get-InboxIssue {
    $parts=$env:GITHUB_REPOSITORY.Split('/');if($parts.Count -ne 2){throw 'GITHUB_REPOSITORY inválido.'}
    $repoPath="/repos/$($parts[0])/$($parts[1])"
    $issues=Invoke-GitHubApi GET "$repoPath/issues?state=open&per_page=100"
    $issue=$issues|Where-Object { $_.title -eq $script:IssueTitle -and -not $_.pull_request }|Select-Object -First 1
    if(-not $issue){
        Write-BridgeLog INFO 'INBOX_CREATE' "Criando Issue de entrada: $script:IssueTitle"
        $issue=Invoke-GitHubApi POST "$repoPath/issues" @{title=$script:IssueTitle;body='Caixa privada de comandos Magnet do qBittorrent. Não apagar enquanto o PC virtual estiver em uso.';labels=@()}
    }
    Write-BridgeLog INFO 'INBOX_READY' "issue_number=$($issue.number); issue_url=$($issue.html_url); repo=$env:GITHUB_REPOSITORY"
    return [int]$issue.number
}
function Get-InboxComments {
    param([int]$IssueNumber,[DateTime]$SinceUtc)
    $parts=$env:GITHUB_REPOSITORY.Split('/')
    $since=[Uri]::EscapeDataString($SinceUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
    $path="/repos/$($parts[0])/$($parts[1])/issues/$IssueNumber/comments?per_page=100&sort=created&direction=asc&since=$since"
    Invoke-GitHubApi GET $path
}
function Set-CommentProcessed {
    param([int]$IssueNumber,[long]$CommentId,[string]$State)
    $parts=$env:GITHUB_REPOSITORY.Split('/');$path="/repos/$($parts[0])/$($parts[1])/issues/comments/$CommentId"
    $comment=Invoke-GitHubApi GET $path
    $body=[string]$comment.body
    if($body -notmatch '<!-- QB-STATE:'){ $body += "`n<!-- QB-STATE:$State run=$env:GITHUB_RUN_ID -->" }
    else { $body=[regex]::Replace($body,'<!-- QB-STATE:[^>]*-->',[System.Text.RegularExpressions.MatchEvaluator]{param($m) "<!-- QB-STATE:$State run=$env:GITHUB_RUN_ID -->"}) }
    [void](Invoke-GitHubApi PATCH $path @{body=$body})
}
function Process-InboxComment {
    param([int]$IssueNumber,$Comment)
    $body=[string]$Comment.body
    if($body -notmatch [regex]::Escape($script:Marker)){return}
    if($body -match '<!-- QB-STATE:(done|invalid|failed|unauthorized)[^>]*-->'){return}
    # Somente a conta proprietária pode enviar comandos pela caixa de entrada.
    # O bot do J2 publica os comentários usando esta mesma conta do GitHub.
    $authorizedAuthor='uChichacho'
    $commentAuthor=[string]$Comment.user.login
    if([string]::IsNullOrWhiteSpace($commentAuthor) -or $commentAuthor -ine $authorizedAuthor){
        Write-BridgeLog WARN 'INBOX_UNAUTHORIZED' "comment_id=$($Comment.id); author=$commentAuthor; action=ignored"
        try { Set-CommentProcessed $IssueNumber $Comment.id 'unauthorized' }
        catch { Write-BridgeLog WARN 'INBOX_MARK_UNAUTHORIZED_FAILED' "comment_id=$($Comment.id); error=$($_.Exception.Message)" }
        return
    }
    if($body -match '<!-- QB-STATE:processing run=([^ ]+) -->' -and $Matches[1] -eq [string]$env:GITHUB_RUN_ID){return}
    $magnet=($body -replace [regex]::Escape($script:Marker),'').Trim()
    if(-not $magnet.StartsWith('magnet:?', [StringComparison]::OrdinalIgnoreCase)){Write-BridgeLog WARN 'INBOX_INVALID' "comment_id=$($Comment.id); user=$($Comment.user.login); magnet_marker_present=true";Set-CommentProcessed $IssueNumber $Comment.id 'invalid';return}
    try {
        # Claim before dispatch to avoid duplicate downloads if the poll repeats.
        Set-CommentProcessed $IssueNumber $Comment.id 'processing'
        Add-MagnetToQBittorrent -Magnet $magnet -RequestId ([string]$Comment.id)
        Set-CommentProcessed $IssueNumber $Comment.id 'done'
        Write-BridgeLog INFO 'INBOX_COMMAND_DONE' "comment_id=$($Comment.id); author=$($Comment.user.login)"
    } catch {
        Write-BridgeLog ERROR 'INBOX_COMMAND_FAILED' "comment_id=$($Comment.id); error=$($_.Exception.Message)"
        try { Set-CommentProcessed $IssueNumber $Comment.id 'failed' } catch { Write-BridgeLog ERROR 'INBOX_MARK_FAILED' "comment_id=$($Comment.id); error=$($_.Exception.Message)" }
    }
}

function Start-ProgressMonitor {
    $progressPath=Join-Path $PSScriptRoot 'progresso.ps1'
    if(-not (Test-Path -LiteralPath $progressPath)){
        Write-BridgeLog ERROR 'PROGRESS_SCRIPT_MISSING' "Arquivo não encontrado: $progressPath"
        return $false
    }
    foreach($name in @('TELEGRAM_BOT_TOKEN','TELEGRAM_CHAT_ID','QBITTORRENT_WEBUI_USERNAME','QBITTORRENT_WEBUI_PASSWORD')){
        if([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))){
            Write-BridgeLog ERROR 'PROGRESS_ENV_MISSING' "Variável obrigatória ausente: $name"
            return $false
        }
    }
    $pwsh=Join-Path $PSHOME 'pwsh.exe'
    if(-not (Test-Path -LiteralPath $pwsh)){$pwsh=(Get-Command pwsh.exe -ErrorAction Stop).Source}
    $out=Join-Path $script:LogDir 'progresso-stdout.log'
    $err=Join-Path $script:LogDir 'progresso-stderr.log'
    $progressArgs=@('-NoProfile','-ExecutionPolicy','Bypass','-File',$progressPath,'-DurationMinutes',[string]($DurationMinutes+15),'-PollSeconds','1')
    $proc=Start-Process -FilePath $pwsh -ArgumentList $progressArgs -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $script:ProgressProcess=$proc
    $script:ProgressStartedAt=Get-Date
    Write-BridgeLog INFO 'PROGRESS_MONITOR_STARTED' "pid=$($proc.Id); watchdog=10s; stale_after=75s; script=$progressPath"
    return $true
}
function Ensure-ProgressMonitor {
    $now=Get-Date
    $proc=$script:ProgressProcess
    $running=$false
    if($proc){try{$proc.Refresh();$running=(-not $proc.HasExited)}catch{$running=$false}}
    $heartbeatFresh=$false
    $heartbeatPath=Join-Path $script:LogDir 'progresso-heartbeat.json'
    if(Test-Path -LiteralPath $heartbeatPath){
        try{
            $hb=Get-Content -LiteralPath $heartbeatPath -Raw | ConvertFrom-Json
            $stamp=[DateTime]::Parse([string]$hb.timestamp_utc).ToUniversalTime()
            $heartbeatFresh=([DateTime]::UtcNow-$stamp).TotalSeconds -le 75
            if($heartbeatFresh -and -not $running -and [int]$hb.pid -gt 0){
                $heartbeatProcess=Get-Process -Id ([int]$hb.pid) -ErrorAction SilentlyContinue
                $heartbeatCommand=$null
                try{$heartbeatCommand=(Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$hb.pid)" -ErrorAction Stop).CommandLine}catch{}
                if($heartbeatProcess -and $heartbeatProcess.ProcessName -match '^(pwsh|powershell)$' -and $heartbeatCommand -match '(?i)progresso\.ps1'){
                    $proc=$heartbeatProcess;$script:ProgressProcess=$heartbeatProcess;$running=$true
                }
            }
        }catch{$heartbeatFresh=$false}
    }
    if($running -and $heartbeatFresh){return}
    if($script:ProgressStartedAt -and ($now-$script:ProgressStartedAt).TotalSeconds -lt 45){return}
    if($script:LastProgressRestart -and ($now-$script:LastProgressRestart).TotalSeconds -lt 15){return}
    if($running -and -not $heartbeatFresh){
        Write-BridgeLog WARN 'PROGRESS_MONITOR_STALE' "pid=$($proc.Id); heartbeat ausente ou antigo; reiniciando monitor."
        try{Stop-Process -Id $proc.Id -Force -ErrorAction Stop}catch{}
        try{$proc.WaitForExit(3000)|Out-Null}catch{}
    }elseif($proc){
        Write-BridgeLog WARN 'PROGRESS_MONITOR_EXITED' "pid=$($proc.Id); monitor encerrou; reiniciando."
    }else{
        Write-BridgeLog INFO 'PROGRESS_MONITOR_BOOTSTRAP' 'Iniciando monitor de progresso sob supervisão do serviço persistente.'
    }
    $script:LastProgressRestart=$now
    $script:ProgressStartedAt=$null
    $script:ProgressProcess=$null
    try{[void](Start-ProgressMonitor)}
    catch{Write-BridgeLog ERROR 'PROGRESS_MONITOR_RESTART_FAILED' "error=$($_.Exception.Message)"}
}

function Start-Inbox {
    if(-not $RunInbox){throw 'Use -RunInbox para iniciar o consumidor da caixa de entrada.'}
    if([string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)){throw 'GITHUB_TOKEN não foi fornecido ao script.'}
    if([string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY)){throw 'GITHUB_REPOSITORY não foi fornecido.'}
    $qb=Get-QBittorrentProcesses;if($qb.Count -eq 0){throw 'qBittorrent não está em execução. A etapa de inicialização precisa ocorrer antes da caixa de entrada.'}
    $issue=Get-InboxIssue
    $end=(Get-Date).AddMinutes($DurationMinutes);$lastHeartbeat=Get-Date;$lastApiError=$null
    # Captura também comentários enviados durante a espera do macro do MEGAsync.
    $lastSeenUtc=[DateTime]::UtcNow.AddMinutes(-30)
    Write-BridgeLog INFO 'INBOX_SERVICE_START' "run_id=$env:GITHUB_RUN_ID; issue=$issue; poll_seconds=$PollSeconds; duration_minutes=$DurationMinutes; qBittorrent_pids=$(@($qb|% Id) -join ',')"
    $script:ProgressProcess=$null;$script:ProgressStartedAt=$null;$script:LastProgressRestart=$null
    Ensure-ProgressMonitor
    $lastProgressWatchdog=Get-Date
    while((Get-Date) -lt $end){
        if(((Get-Date)-$lastProgressWatchdog).TotalSeconds -ge 10){
            Ensure-ProgressMonitor
            $lastProgressWatchdog=Get-Date
        }
        try {
            $comments=Get-InboxComments -IssueNumber $issue -SinceUtc $lastSeenUtc
            foreach($comment in $comments){
                Process-InboxComment -IssueNumber $issue -Comment $comment
                try { $created=[DateTime]::Parse([string]$comment.created_at).ToUniversalTime(); if($created -gt $lastSeenUtc){$lastSeenUtc=$created} } catch {}
            }
            if($lastApiError){Write-BridgeLog INFO 'GITHUB_API_RECOVERED' "previous_error=$lastApiError";$lastApiError=$null}
        } catch {
            $err=$_.Exception.Message
            if($err -ne $lastApiError){Write-BridgeLog ERROR 'GITHUB_API_POLL_FAILED' "error=$err";$lastApiError=$err}
        }
        $now=Get-Date
        if(($now-$lastHeartbeat).TotalSeconds -ge 60){
            $qb=Get-QBittorrentProcesses;$mega=Get-Process -Name MEGAsync -ErrorAction SilentlyContinue
            Write-BridgeLog INFO 'HEARTBEAT' "uptime_min=$([math]::Round(($now-($end.AddMinutes(-$DurationMinutes))).TotalMinutes,1)); qBittorrent_count=$($qb.Count); MEGAsync_count=$(@($mega).Count); issue=$issue"
            if($qb.Count -eq 0){Write-BridgeLog ERROR 'QBITTORRENT_NOT_RUNNING' 'O processo qBittorrent não foi encontrado.'}
            if(@($mega).Count -eq 0){Write-BridgeLog WARN 'MEGASYNC_NOT_RUNNING' 'MEGAsync não está em execução neste momento.'}
            $lastHeartbeat=$now
        }
        Start-Sleep -Seconds ([math]::Max(2,[math]::Min(30,$PollSeconds)))
    }
    Write-BridgeLog INFO 'INBOX_SERVICE_END' "run_id=$env:GITHUB_RUN_ID; reason=duration_elapsed"
    if($script:ProgressProcess){try{$script:ProgressProcess.Refresh();if(-not $script:ProgressProcess.HasExited){Stop-Process -Id $script:ProgressProcess.Id -Force -ErrorAction SilentlyContinue}}catch{}}
}
try { Start-Inbox }
catch { Write-BridgeLog FATAL 'SCRIPT_EXIT_ERROR' "error=$($_.Exception.Message); type=$($_.Exception.GetType().FullName); stack=$($_.ScriptStackTrace)"; throw }
