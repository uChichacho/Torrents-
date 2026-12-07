[CmdletBinding()]
param([int]$DurationMinutes=330,[int]$PollSeconds=1)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$apiBase='http://127.0.0.1:8080/api/v2'
$stateDir='C:\CloudSync\logs'
$stateFile=Join-Path $stateDir 'telegram-download-progress.json'
$logFile=Join-Path $stateDir 'progresso.log'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

function Log([string]$m){
    try{Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) $m" -Encoding UTF8}catch{}
}
function Telegram([string]$method,[hashtable]$body){
    $uri="https://api.telegram.org/bot$($env:TELEGRAM_BOT_TOKEN)/$method"
    Invoke-RestMethod -Uri $uri -Method Post -ContentType 'application/json' -Body ($body|ConvertTo-Json -Depth 8 -Compress) -TimeoutSec 20
}
function Save-State {
    $script:state | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $stateFile -Encoding UTF8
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
function Get-Torrents {
    try{return @(Invoke-RestMethod -Uri "$apiBase/torrents/info" -Method Get -TimeoutSec 8)}
    catch{Log "Falha ao consultar qBittorrent API: $($_.Exception.Message)";return @()}
}
function Format-Size([long]$n){
    if($n -ge 1TB){return ('{0:N2} TB' -f ($n/1TB))}
    if($n -ge 1GB){return ('{0:N2} GB' -f ($n/1GB))}
    if($n -ge 1MB){return ('{0:N1} MB' -f ($n/1MB))}
    if($n -ge 1KB){return ('{0:N0} KB' -f ($n/1KB))}
    return "$n bytes"
}
function Format-Duration([double]$seconds){
    if($seconds -lt 0){$seconds=0}
    $span=[TimeSpan]::FromSeconds([Math]::Floor($seconds))
    if($span.TotalDays -ge 1){return ('{0}:{1:00}:{2:00}:{3:00}' -f [int]$span.TotalDays,$span.Hours,$span.Minutes,$span.Seconds)}
    return $span.ToString('hh\:mm\:ss')
}
function Bar([double]$p){
    $p=[Math]::Max(0,[Math]::Min(100,$p))
    $filled=[Math]::Max(0,[Math]::Min(64,[int][Math]::Floor(($p/100)*64)))
    $cells=for($i=0;$i -lt 64;$i++){
        if($i -ge $filled){'⬜'}
        elseif($i -lt 16){'🟥'}
        elseif($i -lt 32){'🟧'}
        elseif($i -lt 48){'🟨'}
        else{'🟩'}
    }
    return ($cells -join '')
}
function Progress-Text([string]$name,[double]$pct,[long]$downloaded,[long]$total){
    $formatted=$pct.ToString('F2',[Globalization.CultureInfo]::InvariantCulture)
    $downloadedText=Format-Size $downloaded
    $totalText=Format-Size $total
    return "⏳ PROCESSANDO no Armazenamento Interno: $name`n`n$(Bar $pct)`n`n📦 Progresso: $formatted% ($downloadedText / $totalText)"
}
function Get-StartTime($torrent){
    # Marca o primeiro instante em que o monitor observou este download.
    # added_on pode anteceder bastante o início real quando o torrent fica na fila.
    return Get-Date
}
function Send-ProgressMessage([string]$name,[double]$pct,[long]$downloaded,[long]$total){
    $r=Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text=(Progress-Text $name $pct $downloaded $total);disable_web_page_preview=$true}
    return [string]$r.result.message_id
}
function Edit-Progress([string]$messageId,[string]$name,[double]$pct,[long]$downloaded,[long]$total){
    if([string]::IsNullOrWhiteSpace($messageId)){return}
    try{
        [void](Telegram 'editMessageText' @{chat_id=$env:TELEGRAM_CHAT_ID;message_id=[long]$messageId;text=(Progress-Text $name $pct $downloaded $total);disable_web_page_preview=$true})
    }catch{
        if($_.Exception.Message -notmatch 'message is not modified'){Log "Falha ao editar mensagem $messageId : $($_.Exception.Message)"}
    }
}
function Delete-ProgressMessage([string]$messageId){
    if([string]::IsNullOrWhiteSpace($messageId)){return}
    try{[void](Telegram 'deleteMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;message_id=[long]$messageId})}
    catch{Log "Falha ao apagar mensagem de progresso $messageId : $($_.Exception.Message)"}
}
function Send-CompletedMessage([string]$name,[long]$size,[double]$seconds){
    $text="🎉 DOWNLOAD CONCLUÍDO COM SUCESSO!`n`n📁 Arquivo: $name`n💽 Tamanho: $(Format-Size $size)`n⏱️ Tempo de download: $(Format-Duration $seconds)`n`n✅ Arquivo recebido integralmente."
    [void](Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text=$text;disable_web_page_preview=$true})
}
function Is-Completed($torrent,[double]$pct){
    return ($pct -ge 99.999 -or [string]$torrent.state -match '^(uploading|stalledUP|queuedUP|pausedUP|completed|forcedUP)$')
}
if([string]::IsNullOrWhiteSpace($env:TELEGRAM_BOT_TOKEN) -or [string]::IsNullOrWhiteSpace($env:TELEGRAM_CHAT_ID)){
    Log 'Token/chat_id ausente; encerrando.'
    exit 2
}
$script:state=Load-State
$initial=Get-Torrents
foreach($t in $initial){
    $hash=[string]$t.hash
    if(-not $hash){continue}
    $name=[string]$t.name
    $pct=[Math]::Max(0,[Math]::Min(100,[double]$t.progress*100))
    $size=[long]$t.size
    $downloaded=[long]$t.downloaded
    $done=Is-Completed $t $pct
    if(-not $script:state.torrents.ContainsKey($hash)){
        if($done){
            # Torrent já concluído antes do monitor iniciar: registra silenciosamente.
            $script:state.torrents[$hash]=@{completed=$true;notified=$true;name=$name;size=$size;start_time=$null;message_id=$null}
        }else{
            try{
                $started=Get-StartTime $t
                $mid=Send-ProgressMessage $name $pct $downloaded $size
                $script:state.torrents[$hash]=@{message_id=$mid;completed=$false;notified=$false;name=$name;size=$size;start_time=$started.ToString('o')}
                Log "Torrent ativo recuperado: $name hash=$hash message=$mid"
            }catch{Log "Falha ao criar mensagem para torrent ativo $name : $($_.Exception.Message)"}
        }
    }elseif($done){
        $entry=$script:state.torrents[$hash]
        if(-not [bool]$entry.notified){
            $started=Get-StartTime $t
            try{$started=[DateTime]::Parse([string]$entry.start_time)}catch{}
            $elapsed=if($started){((Get-Date)-$started).TotalSeconds}else{0}
            Delete-ProgressMessage ([string]$entry.message_id)
            try{Send-CompletedMessage $name $size $elapsed;Log "Conclusão recuperada após reinício: $name hash=$hash"}catch{Log "Falha ao notificar conclusão recuperada de $name : $($_.Exception.Message)"}
            $entry.completed=$true;$entry.notified=$true;$entry.message_id=$null;$entry.name=$name;$entry.size=$size
        }
    }
}
Save-State
$deadline=(Get-Date).AddMinutes($DurationMinutes)
Log "Monitor iniciado ANTES do envio de Magnet; poll=${PollSeconds}s; duration=${DurationMinutes}min"
while((Get-Date) -lt $deadline){
    $items=Get-Torrents
    foreach($t in $items){
        $hash=[string]$t.hash
        if(-not $hash){continue}
        $name=[string]$t.name
        $pct=[Math]::Max(0,[Math]::Min(100,[double]$t.progress*100))
        $size=[long]$t.size
        $downloaded=[long]$t.downloaded
        $done=Is-Completed $t $pct
        if(-not $script:state.torrents.ContainsKey($hash)){
            $started=Get-StartTime $t
            try{
                # Cria a mensagem de progresso assim que o torrent aparece na API,
                # mesmo se um arquivo muito pequeno já tiver chegado a 100%.
                $mid=Send-ProgressMessage $name $pct $downloaded $size
                $script:state.torrents[$hash]=@{message_id=$mid;completed=$false;notified=$false;name=$name;size=$size;start_time=$started.ToString('o')}
                Log "Novo torrent detectado: $name hash=$hash message=$mid progress=$pct downloaded=$downloaded size=$size"
            }catch{Log "Não foi possível criar mensagem Telegram para $name : $($_.Exception.Message)";continue}
            if($done){
                Delete-ProgressMessage $mid
                try{Send-CompletedMessage $name $size 0;Log "Torrent concluído antes da primeira leitura: $name hash=$hash"}catch{Log "Falha ao notificar conclusão de $name : $($_.Exception.Message)"}
                $script:state.torrents[$hash].completed=$true
                $script:state.torrents[$hash].notified=$true
                $script:state.torrents[$hash].message_id=$null
                continue
            }
        }
        $entry=$script:state.torrents[$hash]
        if(-not $done -and [bool]$entry.completed){
            try{
                $mid=Send-ProgressMessage $name $pct $downloaded $size
                $entry.message_id=$mid
                $entry.completed=$false
                $entry.notified=$false
                $entry.start_time=(Get-Date).ToString('o')
                Log "Torrent retomado após conclusão anterior: $name hash=$hash message=$mid"
            }catch{
                Log "Falha ao recriar mensagem para torrent retomado $name : $($_.Exception.Message)"
                continue
            }
        }
        if($done -and -not [bool]$entry.notified){
            $started=Get-StartTime $t
            try{$started=[DateTime]::Parse([string]$entry.start_time)}catch{}
            $elapsed=if($started){((Get-Date)-$started).TotalSeconds}else{0}
            Delete-ProgressMessage ([string]$entry.message_id)
            try{Send-CompletedMessage $name $size $elapsed}
            catch{Log "Falha ao enviar conclusão de $name : $($_.Exception.Message)"}
            $entry.completed=$true;$entry.notified=$true;$entry.message_id=$null;$entry.name=$name;$entry.size=$size
            Log "DOWNLOAD_COMPLETED name=$name size=$size duration=$(Format-Duration $elapsed) hash=$hash"
            continue
        }
        if(-not $done -and -not [bool]$entry.completed -and $entry.message_id){
            Edit-Progress ([string]$entry.message_id) $name $pct $downloaded $size
        }
        $entry.name=$name;$entry.size=$size
    }
    Save-State
    Start-Sleep -Seconds ([Math]::Max(1,[Math]::Min(10,$PollSeconds)))
}
Log 'Monitor encerrado por limite de duração.'
