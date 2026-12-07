[CmdletBinding()]
param([int]$DurationMinutes=330,[int]$PollSeconds=3,[switch]$ShowPcReady)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$apiBase='http://127.0.0.1:8080/api/v2'
$stateDir='C:\CloudSync\logs'
$stateFile=Join-Path $stateDir 'telegram-download-progress.json'
$logFile=Join-Path $stateDir 'progresso.log'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
function Log([string]$m){try{Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) $m" -Encoding UTF8}catch{}}
function Telegram([string]$method,[hashtable]$body){
    $uri="https://api.telegram.org/bot$($env:TELEGRAM_BOT_TOKEN)/$method"
    Invoke-RestMethod -Uri $uri -Method Post -ContentType 'application/json' -Body ($body|ConvertTo-Json -Depth 8 -Compress) -TimeoutSec 20
}
function Save-State { $script:state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $stateFile -Encoding UTF8 }
function Load-State {
    if(Test-Path -LiteralPath $stateFile){try{return (Get-Content -LiteralPath $stateFile -Raw|ConvertFrom-Json -AsHashtable)}catch{}}
    return @{ torrents=@{} }
}
function Get-Torrents {
    try { return @(Invoke-RestMethod -Uri "$apiBase/torrents/info" -Method Get -TimeoutSec 8) }
    catch { Log "Falha ao consultar qBittorrent API: $($_.Exception.Message)"; return @() }
}
function Format-Size([long]$n){if($n -ge 1GB){return ('{0:N2} GB' -f ($n/1GB))};if($n -ge 1MB){return ('{0:N1} MB' -f ($n/1MB))};return ('{0:N0} KB' -f ($n/1KB))}
function Bar([double]$p){$filled=[Math]::Max(0,[Math]::Min(12,[int][Math]::Floor($p/100*12)));return ('▰'*$filled)+('▱'*(12-$filled))}
$script:showPcReady=[bool]$ShowPcReady
function Send-ProgressMessage([string]$hash,[string]$name){
    if($script:showPcReady){$heading='🖥️ PC Ligado! Iniciando download...';$script:showPcReady=$false}
    else{$heading='🎬 Download iniciado!'}
    $text="$heading`n`n🎬 $name`nPreparando leitura do qBittorrent..."
    $r=Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text=$text;disable_web_page_preview=$true}
    return [string]$r.result.message_id
}
function Edit-Progress([string]$messageId,[string]$text){
    try{[void](Telegram 'editMessageText' @{chat_id=$env:TELEGRAM_CHAT_ID;message_id=[long]$messageId;text=$text;disable_web_page_preview=$true})}
    catch{if($_.Exception.Message -notmatch 'message is not modified'){Log "Falha ao editar mensagem $messageId : $($_.Exception.Message)"}}
}
if([string]::IsNullOrWhiteSpace($env:TELEGRAM_BOT_TOKEN) -or [string]::IsNullOrWhiteSpace($env:TELEGRAM_CHAT_ID)){Log 'Token/chat_id ausente; encerrando.';exit 2}
$script:state=Load-State
# Torrents que já estavam concluídos ao iniciar não são reenviados como downloads ativos.
$initial=Get-Torrents
foreach($t in $initial){
    if([double]$t.progress -ge 0.999999){
        $h=[string]$t.hash
        if(-not $script:state.torrents.ContainsKey($h)){
            try{[void](Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text="🎉 Download concluído!`n🎬 $($t.name)`n📦 Tamanho: $(Format-Size ([long]$t.size))";disable_web_page_preview=$true})}catch{Log "Falha ao notificar conclusão inicial: $($_.Exception.Message)"}
            $script:state.torrents[$h]=@{completed=$true;notified=$true;name=[string]$t.name;size=[long]$t.size}
        }
    }
}
Save-State
$deadline=(Get-Date).AddMinutes($DurationMinutes)
Log "Monitor iniciado; poll=${PollSeconds}s; duration=${DurationMinutes}min"
while((Get-Date) -lt $deadline){
    $items=Get-Torrents
    foreach($t in $items){
        $hash=[string]$t.hash;if(-not $hash){continue}
        $name=[string]$t.name;$pct=[Math]::Max(0,[Math]::Min(100,[double]$t.progress*100))
        $size=[long]$t.size;$downloaded=[long]$t.downloaded;$speed=[long]$t.dlspeed;$eta=[long]$t.eta
        $done=($pct -ge 99.999 -or [string]$t.state -match 'uploading|stalledUP|queuedUP|pausedUP|completed')
        if(-not $script:state.torrents.ContainsKey($hash)){
            if($done){$script:state.torrents[$hash]=@{completed=$true;notified=$true;name=$name;size=$size};continue}
            try{$mid=Send-ProgressMessage $hash $name;$script:state.torrents[$hash]=@{message_id=$mid;completed=$false;notified=$false;name=$name;size=$size};Log "Novo torrent detectado: $name hash=$hash message=$mid"}
            catch{Log "Não foi possível criar mensagem Telegram para $name : $($_.Exception.Message)";continue}
        }
        $entry=$script:state.torrents[$hash]
        if($done -and -not [bool]$entry.notified){
            if($entry.message_id){Edit-Progress ([string]$entry.message_id) ("✅ DOWNLOAD CONCLUÍDO`n`n🎬 $name`n"+ (Bar 100)+" 100%`n📦 Tamanho: $(Format-Size $size)")}
            try{[void](Telegram 'sendMessage' @{chat_id=$env:TELEGRAM_CHAT_ID;text="🎉 *Download concluído!*`n🎬 $name`n📦 Tamanho: $(Format-Size $size)";disable_web_page_preview=$true})}catch{Log "Falha ao enviar conclusão de $name : $($_.Exception.Message)"}
            $entry.completed=$true;$entry.notified=$true;$entry.name=$name;$entry.size=$size
            Log "DOWNLOAD_COMPLETED name=$name size=$size hash=$hash"
            continue
        }
        if(-not $done -and $entry.message_id){
            $speedText=if($speed -ge 1MB){'{0:N2} MB/s' -f ($speed/1MB)}else{'{0:N0} KB/s' -f ($speed/1KB)}
            $etaText=if($eta -gt 0 -and $eta -lt 8640000){[TimeSpan]::FromSeconds($eta).ToString('d\:hh\:mm\:ss')}else{'Calculando...'}
            $text="🎬 $name`n`n$(Bar $pct) $([Math]::Round($pct,1))%`n`n⬇️ Velocidade: $speedText`n📥 Baixado: $(Format-Size $downloaded) / $(Format-Size $size)`n⏳ Restante: $etaText"
            Edit-Progress ([string]$entry.message_id) $text
        }
    }
    Save-State
    Start-Sleep -Seconds ([Math]::Max(2,[Math]::Min(10,$PollSeconds)))
}
Log 'Monitor encerrado por limite de duração.'
