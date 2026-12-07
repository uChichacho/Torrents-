[CmdletBinding()]
param([int]$DurationMinutes=330,[int]$PollSeconds=1)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$apiBase='http://127.0.0.1:8080/api/v2'
$stateDir='C:\CloudSync\logs'
$stateFile=Join-Path $stateDir 'telegram-download-progress.json'
$logFile=Join-Path $stateDir 'progresso.log'
$heartbeatFile=Join-Path $stateDir 'progresso-heartbeat.json'
$lockFile=Join-Path $stateDir 'progresso-monitor.lock'
$script:monitorLock=$null
$script:lastApiErrorLog=[DateTime]::MinValue
$script:lastAuthAttempt=[DateTime]::MinValue
$script:webSession=$null
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

function Log([string]$m){
    try{Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) $m" -Encoding UTF8}catch{}
}
function Write-Heartbeat {
    try{
        $payload=@{pid=$PID;timestamp_utc=[DateTime]::UtcNow.ToString('o')}|ConvertTo-Json -Compress
        $tmp=$heartbeatFile+'.tmp'
        Set-Content -LiteralPath $tmp -Value $payload -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $heartbeatFile -Force
    }catch{Log "Falha ao atualizar heartbeat: $($_.Exception.Message)"}
}
function Telegram([string]$method,[hashtable]$body){
    $uri="https://api.telegram.org/bot$($env:TELEGRAM_BOT_TOKEN)/$method"
    $jsonBody=$body|ConvertTo-Json -Depth 8 -Compress
    for($attempt=0;$attempt -lt 3;$attempt++){
        try{
            Write-Heartbeat
            return Invoke-RestMethod -Uri $uri -Method Post -ContentType 'application/json' -Body $jsonBody -TimeoutSec 20
        }catch{
            $detail=[string]$_.Exception.Message
            if($_.ErrorDetails -and $_.ErrorDetails.Message){$detail += " " + [string]$_.ErrorDetails.Message}
            $retryAfter=0
            if($detail -match '(?i)retry_after["\s:=]+(\d+)'){$retryAfter=[int]$Matches[1]}
            if($retryAfter -gt 0 -and $attempt -lt 2){
                Log "Limite temporário do Telegram em $method; aguardando ${retryAfter}s antes de repetir."
                Start-Sleep -Seconds ([Math]::Min(30,$retryAfter))
                Write-Heartbeat
                continue
            }
            throw
        }
    }
}
function Save-State {
    try{$script:state | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $stateFile -Encoding UTF8}
    catch{Log "Falha ao salvar estado dos torrents: $($_.Exception.Message)"}
}
function Load-State {
    if(Test-Path -LiteralPath $stateFile){
        try{
            $loaded=Get-Content -LiteralPath $stateFile -Raw|ConvertFrom-Json -AsHashtable
            if($loaded -and $loaded.torrents -is [System.Collections.IDictionary]){
                $torrentMap=@{}
                foreach($key in $loaded.torrents.Keys){$torrentMap[[string]$key]=$loaded.torrents[$key]}
                return @{torrents=$torrentMap}
            }
        }catch{Log "Estado anterior inválido; será recriado: $($_.Exception.Message)"}
    }
    return @{torrents=@{}}
}
function Connect-QBittorrent {
    if([string]::IsNullOrWhiteSpace($env:QBITTORRENT_WEBUI_USERNAME) -or [string]::IsNullOrWhiteSpace($env:QBITTORRENT_WEBUI_PASSWORD)){
        throw 'Credenciais da WebUI ausentes nas variáveis de ambiente.'
    }
    $script:lastAuthAttempt=Get-Date
    $session=New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $login=Invoke-WebRequest -UseBasicParsing -Uri "$apiBase/auth/login" -Method Post `
        -Body @{username=$env:QBITTORRENT_WEBUI_USERNAME;password=$env:QBITTORRENT_WEBUI_PASSWORD} `
        -WebSession $session -TimeoutSec 10
    $loginText=[string]$login.Content
    if($loginText -and $loginText.Trim() -ne 'Ok.'){
        throw "Autenticação da WebUI recusada pelo qBittorrent (resposta: $loginText)."
    }
    # A consulta autenticada confirma que o cookie de sessão foi aceito.
    $null=Invoke-RestMethod -Uri "$apiBase/torrents/info" -Method Get -WebSession $session -TimeoutSec 10
    $script:webSession=$session
    Log 'Sessão autenticada da WebUI do qBittorrent estabelecida.'
}
function Test-AuthFailure($err){
    try{
        $status=[int]$err.Exception.Response.StatusCode
        return ($status -eq 401 -or $status -eq 403)
    }catch{return $false}
}
function Get-Torrents {
    try{
        if(-not $script:webSession){Connect-QBittorrent}
        return @(Invoke-RestMethod -Uri "$apiBase/torrents/info" -Method Get -WebSession $script:webSession -TimeoutSec 8)
    }catch{
        $firstError=$_.Exception.Message
        if((Test-AuthFailure $_) -or -not $script:webSession){
            try{
                Connect-QBittorrent
                return @(Invoke-RestMethod -Uri "$apiBase/torrents/info" -Method Get -WebSession $script:webSession -TimeoutSec 8)
            }catch{$firstError=$_.Exception.Message}
        }
        if(((Get-Date)-$script:lastApiErrorLog).TotalSeconds -ge 30){
            Log "Aguardando/recuperando API autenticada do qBittorrent: $firstError"
            $script:lastApiErrorLog=Get-Date
        }
        return @()
    }
}
function Format-Size([long]$n){
    if($n -lt 0){return 'obtendo metadados'}
    if($n -ge 1TB){return ('{0:N2} TB' -f ($n/1TB))}
    if($n -ge 1GB){return ('{0:N2} GB' -f ($n/1GB))}
    if($n -ge 1MB){return ('{0:N1} MB' -f ($n/1MB))}
    if($n -ge 1KB){return ('{0:N0} KB' -f ($n/1KB))}
    return "$n bytes"
}
function Format-Duration([double]$seconds){
    if($seconds -lt 0){$seconds=0}
    $span=[TimeSpan]::FromSeconds([Math]::Floor($seconds))
    if($span.TotalDays -ge 1){return ('{0}d {1:00}h {2:00}m' -f [int]$span.TotalDays,$span.Hours,$span.Minutes)}
    if($span.TotalHours -ge 1){return ('{0}h {1:00}m {2:00}s' -f [int]$span.TotalHours,$span.Minutes,$span.Seconds)}
    if($span.TotalMinutes -ge 1){return ('{0}m {1:00}s' -f [int]$span.TotalMinutes,$span.Seconds)}
    return ('{0}s' -f $span.Seconds)
}
function Format-Speed([long]$n){
    if($n -le 0){return 'Aguardando fontes'}
    if($n -ge 1GB){return ('{0:N2} GB/s' -f ($n/1GB))}
    if($n -ge 1MB){return ('{0:N2} MB/s' -f ($n/1MB))}
    if($n -ge 1KB){return ('{0:N0} KB/s' -f ($n/1KB))}
    return "$n B/s"
}
function Format-Remaining([long]$seconds){
    # qBittorrent usa valores negativos ou 8640000 quando não consegue estimar.
    if($seconds -le 0 -or $seconds -ge 8640000){return 'Calculando...'}
    return (Format-Duration $seconds)
}
function Bar([double]$p){
    # Uma unica barra de 16 quadrados. A cada faixa de 25%,
    # a barra reinicia visualmente e muda para a cor da nova etapa.
    $p=[Math]::Max(0,[Math]::Min(100,$p))

    if($p -ge 100){
        $color='🟩'
        $stageProgress=100
    }
    elseif($p -gt 75){
        $color='🟩'
        $stageProgress=(($p-75)/25)*100
    }
    elseif($p -gt 50){
        $color='🟨'
        $stageProgress=(($p-50)/25)*100
    }
    elseif($p -gt 25){
        $color='🟧'
        $stageProgress=(($p-25)/25)*100
    }
    else{
        $color='🟥'
        $stageProgress=($p/25)*100
    }

    $filled=[Math]::Max(0,[Math]::Min(16,[int][Math]::Floor(($stageProgress/100)*16)))
    $cells=for($i=0;$i -lt 16;$i++){
        if($i -lt $filled){$color}
        else{'⬜'}
    }
    return ($cells -join '')
}
function Get-DownloadedBytes($torrent){
    try{return [Math]::Max(0,[long]$torrent.downloaded)}catch{}
    try{return [Math]::Max(0,[long]$torrent.completed)}catch{}
    return 0L
}
function Get-TotalBytes($torrent){
    try{if([long]$torrent.total_size -gt 0){return [long]$torrent.total_size}}catch{}
    try{return [long]$torrent.size}catch{return -1L}
}
function Get-StartTime($torrent){
    # Usa o tempo ativo informado pelo qBittorrent quando o monitor encontra um torrent já em andamento.
    try{
        if([double]$torrent.time_active -gt 0){return (Get-Date).AddSeconds(-[double]$torrent.time_active)}
    }catch{}
    try{
        if([long]$torrent.added_on -gt 0){return [DateTimeOffset]::FromUnixTimeSeconds([long]$torrent.added_on).LocalDateTime}
    }catch{}
    return Get-Date
}
function Get-ElapsedSeconds($torrent,$started){
    try{
        if([double]$torrent.time_active -gt 0){return [double]$torrent.time_active}
    }catch{}
    try{
        if($started){$elapsed=((Get-Date)-[DateTime]$started).TotalSeconds;if($elapsed -gt 0){return $elapsed}}
    }catch{}
    return 0.0
}
function Progress-Text($torrent,[double]$pct,[long]$downloaded,[long]$total,[double]$elapsed){
    $name=[string]$torrent.name
    $formatted=$pct.ToString('F2',[Globalization.CultureInfo]::InvariantCulture)
    $speed=0L;$eta=-1L
    try{$speed=[long]$torrent.dlspeed}catch{}
    try{$eta=[long]$torrent.eta}catch{}
    $downloadedText=Format-Size $downloaded
    $totalText=Format-Size $total
    return "⏳ PROCESSANDO no Armazenamento Interno`n🎬 $name`n`n$(Bar $pct)`n`n📊 Progresso: $formatted%`n📦 Baixado: $downloadedText / $totalText`n⚡ Velocidade: $(Format-Speed $speed)`n⏱️ Tempo decorrido: $(Format-Duration $elapsed)`n🕒 Tempo restante estimado: $(Format-Remaining $eta)"
}
function Send-ProgressMessage($torrent,[double]$pct,[long]$downloaded,[long]$total,[double]$elapsed){
    $r=Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text=(Progress-Text $torrent $pct $downloaded $total $elapsed);disable_web_page_preview=$true}
    return [string]$r.result.message_id
}
function Edit-Progress([string]$messageId,$torrent,[double]$pct,[long]$downloaded,[long]$total,[double]$elapsed){
    if([string]::IsNullOrWhiteSpace($messageId)){return $false}
    try{
        [void](Telegram 'editMessageText' @{chat_id=$env:TELEGRAM_CHAT_ID;message_id=[long]$messageId;text=(Progress-Text $torrent $pct $downloaded $total $elapsed);disable_web_page_preview=$true})
        return $true
    }catch{
        $detail=[string]$_.Exception.Message
        if($_.ErrorDetails -and $_.ErrorDetails.Message){$detail += ' '+[string]$_.ErrorDetails.Message}
        if($detail -notmatch '(?i)message is not modified'){Log "Falha ao editar mensagem $messageId : $detail"}
        return $false
    }
}
function Delete-ProgressMessage([string]$messageId){
    if([string]::IsNullOrWhiteSpace($messageId)){return}
    try{[void](Telegram 'deleteMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;message_id=[long]$messageId})}
    catch{Log "Falha ao apagar mensagem de progresso $messageId : $($_.Exception.Message)"}
}
function Send-CompletedMessage([string]$name,[long]$size,[double]$seconds){
    $text="🏁 DOWNLOAD CONCLUÍDO!`n`n🎬 $name`n📦 Tamanho total: $(Format-Size $size)`n⏱️ Tempo de download: $(Format-Duration $seconds)`n`n✅ Arquivo recebido integralmente."
    [void](Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text=$text;disable_web_page_preview=$true})
}
function Is-Completed($torrent,[double]$pct){
    return ($pct -ge 99.999 -or [string]$torrent.state -match '^(uploading|stalledUP|queuedUP|pausedUP|completed|forcedUP)$')
}
try{
    $script:monitorLock=[System.IO.File]::Open($lockFile,[System.IO.FileMode]::OpenOrCreate,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::None)
}catch{
    Log 'Outra instância do monitor de progresso já possui o bloqueio; esta instância será encerrada.'
    exit 0
}

if([string]::IsNullOrWhiteSpace($env:TELEGRAM_BOT_TOKEN) -or [string]::IsNullOrWhiteSpace($env:TELEGRAM_CHAT_ID)){
    Log 'Token/chat_id ausente; encerrando.';exit 2
}
if([string]::IsNullOrWhiteSpace($env:QBITTORRENT_WEBUI_USERNAME) -or [string]::IsNullOrWhiteSpace($env:QBITTORRENT_WEBUI_PASSWORD)){
    Log 'Credenciais da WebUI ausentes; configure os secrets QBITTORRENT_WEBUI_USERNAME e QBITTORRENT_WEBUI_PASSWORD.';exit 2
}
$script:state=Load-State
$initial=Get-Torrents
foreach($t in $initial){
    $hash=[string]$t.hash;if(-not $hash){continue}
    $name=[string]$t.name;$pct=[Math]::Max(0,[Math]::Min(100,[double]$t.progress*100))
    $size=Get-TotalBytes $t;$downloaded=Get-DownloadedBytes $t;$done=Is-Completed $t $pct
    if(-not $script:state.torrents.ContainsKey($hash)){
        if($done){
            # Se o monitor iniciar depois de um download rápido, ainda envia a notificação final.
            $started=Get-StartTime $t;$elapsed=Get-ElapsedSeconds $t $started
            try{Send-CompletedMessage $name $size $elapsed;Log "Torrent já concluído quando o monitor iniciou: $name hash=$hash"}
            catch{Log "Falha ao notificar torrent já concluído $name : $($_.Exception.Message)"}
            $script:state.torrents[$hash]=@{completed=$true;notified=$true;name=$name;size=$size;start_time=$started.ToString('o');message_id=$null}
        }else{
            try{
                $started=Get-StartTime $t;$elapsed=Get-ElapsedSeconds $t $started
                $mid=Send-ProgressMessage $t $pct $downloaded $size $elapsed
                $script:state.torrents[$hash]=@{message_id=$mid;completed=$false;notified=$false;name=$name;size=$size;start_time=$started.ToString('o');last_text=(Progress-Text $t $pct $downloaded $size $elapsed);last_edit_at=(Get-Date).ToString('o')}
                Log "Torrent ativo recuperado: $name hash=$hash message=$mid"
            }catch{Log "Falha ao criar mensagem para torrent ativo $name : $($_.Exception.Message)"}
        }
    }
}
Save-State
$deadline=(Get-Date).AddMinutes($DurationMinutes)
Log "Monitor autenticado iniciado; poll=${PollSeconds}s; duration=${DurationMinutes}min; pid=$PID"
Write-Heartbeat
while((Get-Date) -lt $deadline){
    $items=Get-Torrents
    Write-Heartbeat
    foreach($t in $items){
        $hash=[string]$t.hash;if(-not $hash){continue}
        $name=[string]$t.name;$pct=[Math]::Max(0,[Math]::Min(100,[double]$t.progress*100))
        $size=Get-TotalBytes $t;$downloaded=Get-DownloadedBytes $t;$done=Is-Completed $t $pct
        if(-not $script:state.torrents.ContainsKey($hash)){
            $started=Get-StartTime $t;$elapsed=Get-ElapsedSeconds $t $started
            try{
                # Cria uma mensagem mesmo se um torrent pequeno já chegar concluído na primeira leitura.
                $mid=Send-ProgressMessage $t $pct $downloaded $size $elapsed
                $script:state.torrents[$hash]=@{message_id=$mid;completed=$false;notified=$false;name=$name;size=$size;start_time=$started.ToString('o');last_text=(Progress-Text $t $pct $downloaded $size $elapsed);last_edit_at=(Get-Date).ToString('o')}
                Log "Novo torrent detectado: $name hash=$hash message=$mid progress=$pct downloaded=$downloaded size=$size"
            }catch{Log "Não foi possível criar mensagem Telegram para $name : $($_.Exception.Message)";continue}
            if($done){
                Delete-ProgressMessage $mid
                try{Send-CompletedMessage $name $size $elapsed;Log "Torrent concluído antes da primeira atualização: $name hash=$hash"}
                catch{Log "Falha ao notificar conclusão de $name : $($_.Exception.Message)"}
                $script:state.torrents[$hash].completed=$true;$script:state.torrents[$hash].notified=$true;$script:state.torrents[$hash].message_id=$null
                continue
            }
        }
        $entry=$script:state.torrents[$hash]
        if(-not $done -and [bool]$entry.completed){
            try{
                $started=Get-StartTime $t;$elapsed=Get-ElapsedSeconds $t $started
                $mid=Send-ProgressMessage $t $pct $downloaded $size $elapsed
                $entry.message_id=$mid;$entry.completed=$false;$entry.notified=$false;$entry.start_time=$started.ToString('o')
                $entry.last_text=Progress-Text $t $pct $downloaded $size $elapsed;$entry.last_edit_at=(Get-Date).ToString('o')
                Log "Torrent retomado após conclusão anterior: $name hash=$hash message=$mid"
            }catch{Log "Falha ao recriar mensagem para torrent retomado $name : $($_.Exception.Message)";continue}
        }
        if($done -and -not [bool]$entry.notified){
            $started=Get-StartTime $t
            try{$started=[DateTime]::Parse([string]$entry.start_time)}catch{}
            $elapsed=Get-ElapsedSeconds $t $started
            Delete-ProgressMessage ([string]$entry.message_id)
            try{Send-CompletedMessage $name $size $elapsed}
            catch{Log "Falha ao enviar conclusão de $name : $($_.Exception.Message)"}
            $entry.completed=$true;$entry.notified=$true;$entry.message_id=$null;$entry.name=$name;$entry.size=$size
            Log "DOWNLOAD_COMPLETED name=$name size=$size duration=$(Format-Duration $elapsed) hash=$hash"
            continue
        }
        if(-not $done -and -not [bool]$entry.completed -and $entry.message_id){
            $started=Get-StartTime $t
            try{$started=[DateTime]::Parse([string]$entry.start_time)}catch{}
            $elapsed=Get-ElapsedSeconds $t $started
            $newText=Progress-Text $t $pct $downloaded $size $elapsed
            $lastText=[string]$entry.last_text;$lastEdit=[DateTime]::MinValue
            try{$lastEdit=[DateTime]::Parse([string]$entry.last_edit_at)}catch{}
            if($newText -ne $lastText -and ((Get-Date)-$lastEdit).TotalSeconds -ge 2){
                if(Edit-Progress ([string]$entry.message_id) $t $pct $downloaded $size $elapsed){
                    $entry.last_text=$newText;$entry.last_edit_at=(Get-Date).ToString('o')
                }
            }
        }
        $entry.name=$name;$entry.size=$size
    }
    Save-State
    Start-Sleep -Seconds ([Math]::Max(1,[Math]::Min(10,$PollSeconds)))
}
Log 'Monitor encerrado por limite de duração.'
Write-Heartbeat
try{if($script:monitorLock){$script:monitorLock.Dispose()}}catch{}
