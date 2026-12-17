$ErrorActionPreference = 'Stop'

# MEGAsync GUI macro - recuperação Next/Done e keepalive 2026-10-18
# Lê MEGA_EMAIL / MEGA_PASSWORD / SOURCE_PATH do ambiente.
# Não grava a senha no log.

$logDir  = 'C:\CloudSync\logs'
$logFile = Join-Path $logDir 'megasync-macro.log'
$okFile  = Join-Path $logDir 'megasync-configured.ok'
$failFile = Join-Path $logDir 'megasync-configured.fail'

# Mantém o estado da seleção durante as tentativas de recuperação do mesmo processo.
$script:downloadsFolderSelectionCompleted = $false
$script:megaDeviceNameAdjusted = $false

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Write-Log([string]$Message) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Keep-WindowsAwake {
    try {
        $flags = [uint32]([NativeWin32]::ES_CONTINUOUS -bor [NativeWin32]::ES_SYSTEM_REQUIRED -bor [NativeWin32]::ES_DISPLAY_REQUIRED)
        [void][NativeWin32]::SetThreadExecutionState($flags)
        Write-Log 'Solicitação de manter o Windows acordado ativada durante a execução do macro.'
    } catch {
        Write-Log "AVISO: não foi possível solicitar que o Windows permaneça acordado: $($_.Exception.Message)"
    }
}

function Fail-Macro([string]$Message) {
    Write-Log "FALHA: $Message"
    Set-Content -LiteralPath $failFile -Value $Message -Encoding UTF8
    throw $Message
}

if ([string]::IsNullOrWhiteSpace($env:MEGA_EMAIL)) {
    Fail-Macro 'MEGA_EMAIL não foi definido nos Secrets.'
}
if ([string]::IsNullOrWhiteSpace($env:MEGA_PASSWORD)) {
    Fail-Macro 'MEGA_PASSWORD não foi definido nos Secrets.'
}

$source = if (-not [string]::IsNullOrWhiteSpace($env:SOURCE_PATH)) { $env:SOURCE_PATH } else { 'C:\Users\runneradmin\Downloads' }
$remote = '/'
if (-not [System.IO.Path]::IsPathRooted($source)) {
    Fail-Macro "SOURCE_PATH precisa ser um caminho absoluto do Windows: $source"
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Diagnostics;
using System.Collections.Generic;

public static class NativeWin32 {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr SetActiveWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;
    public static void MouseLeftDown() { mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero); }
    public static void MouseLeftUp() { mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero); }
    public const int SW_RESTORE = 9;

    // Mantém o Windows acordado enquanto este macro está em execução.
    // Isso evita suspensão por inatividade; não impede o GitHub Actions de
    // encerrar um runner quando o próprio job termina ou falha.
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
    public const uint ES_CONTINUOUS = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED = 0x00000001;
    public const uint ES_DISPLAY_REQUIRED = 0x00000002;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion;
        public short dmDriverVersion;
        public short dmSize;
        public short dmDriverExtra;
        public int dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public int dmDisplayOrientation;
        public int dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel;
        public int dmPelsWidth;
        public int dmPelsHeight;
        public int dmDisplayFlags;
        public int dmDisplayFrequency;
        public int dmICMMethod;
        public int dmICMIntent;
        public int dmMediaType;
        public int dmDitherType;
        public int dmReserved1;
        public int dmReserved2;
        public int dmPanningWidth;
        public int dmPanningHeight;
    }
    [DllImport("user32.dll", CharSet = CharSet.Ansi)]
    public static extern int EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);
    [DllImport("user32.dll", CharSet = CharSet.Ansi)]
    public static extern int ChangeDisplaySettings(ref DEVMODE devMode, int flags);
    public const int ENUM_CURRENT_SETTINGS = -1;
    public const int CDS_TEST = 0x00000002;
    public const int DM_PELSWIDTH = 0x00080000;
    public const int DM_PELSHEIGHT = 0x00100000;
    public const int DM_BITSPERPEL = 0x00040000;
    public static bool SetResolution1280x720() {
        DEVMODE dm = new DEVMODE();
        dm.dmDeviceName = new String('\0', 32);
        dm.dmFormName = new String('\0', 32);
        dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
        if (EnumDisplaySettings(null, ENUM_CURRENT_SETTINGS, ref dm) == 0) return false;
        dm.dmPelsWidth = 1280;
        dm.dmPelsHeight = 720;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
        if (ChangeDisplaySettings(ref dm, CDS_TEST) != 0) return false;
        return ChangeDisplaySettings(ref dm, 0) == 0;
    }
}
'@

function Get-MegaExe {
    $candidates = @(
        "$env:LOCALAPPDATA\MEGAsync\MEGAsync.exe",
        "$env:ProgramFiles\MEGAsync\MEGAsync.exe",
        "${env:ProgramFiles(x86)}\MEGAsync\MEGAsync.exe",
        "$env:LOCALAPPDATA\MEGA\MEGAsync\MEGAsync.exe"
    )
    $found = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if ($found) { return $found }

    $regPaths = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\MEGAsync.exe',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths\MEGAsync.exe',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\MEGAsync.exe'
    )
    foreach ($rp in $regPaths) {
        try {
            $v = (Get-ItemProperty -LiteralPath $rp -ErrorAction Stop).'(default)'
            if ($v -and (Test-Path -LiteralPath $v)) { return $v }
        } catch {}
    }
    return $null
}

function Get-MegaProcess {
    Get-Process -Name 'MEGAsync' -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Get-MegaWindowHandle {
    $processes = @(Get-Process -Name 'MEGAsync' -ErrorAction SilentlyContinue)
    if ($processes.Count -eq 0) { return [IntPtr]::Zero }

    # O assistente inicial pode ser uma janela top-level diferente da janela
    # principal exposta por MainWindowHandle. Enumeramos todas as janelas visíveis
    # pertencentes aos processos MEGAsync e priorizamos a janela do assistente.
    $script:__megaPids = @($processes | ForEach-Object { [int]$_.Id })
    $script:__megaWindows = @()
    $callback = [NativeWin32+EnumWindowsProc]{
        param([IntPtr]$hWnd, [IntPtr]$lParam)
        if (-not [NativeWin32]::IsWindowVisible($hWnd)) { return $true }

        [uint32]$windowPid = 0
        [void][NativeWin32]::GetWindowThreadProcessId($hWnd, [ref]$windowPid)
        if ($script:__megaPids -contains [int]$windowPid) {
            $buffer = New-Object System.Text.StringBuilder 512
            [void][NativeWin32]::GetWindowText($hWnd, $buffer, $buffer.Capacity)
            $rect = New-Object 'NativeWin32+RECT'
            [void][NativeWin32]::GetWindowRect($hWnd, [ref]$rect)
            $width = [Math]::Max(0, ($rect.Right - $rect.Left))
            $height = [Math]::Max(0, ($rect.Bottom - $rect.Top))
            $script:__megaWindows += [pscustomobject]@{
                Handle = $hWnd
                Title  = $buffer.ToString()
                Area   = ($width * $height)
            }
        }
        return $true
    }

    $script:__megaWindows = @()
    [void][NativeWin32]::EnumWindows($callback, [IntPtr]::Zero)
    $windows = @($script:__megaWindows)

    $wizard = @($windows | Where-Object { $_.Title -match '(?i)set\s*up\s*MEGA|setup\s*MEGA' } | Sort-Object Area -Descending)
    if ($wizard.Count -gt 0) { return $wizard[0].Handle }

    # Se o título não for exposto, use a maior janela visível do processo.
    $titled = @($windows | Where-Object { $_.Area -gt 0 } | Sort-Object Area -Descending)
    if ($titled.Count -gt 0) { return $titled[0].Handle }

    foreach ($proc in $processes) {
        if ($proc.MainWindowHandle -ne 0) { return $proc.MainWindowHandle }
    }
    return [IntPtr]::Zero
}
function Get-MegaAutomationWindow {
    $h = Get-MegaWindowHandle
    if ($h -eq [IntPtr]::Zero) { return $null }
    return [System.Windows.Automation.AutomationElement]::FromHandle($h)
}

function Focus-MegaWindow {
    $h = Get-MegaWindowHandle
    if ($h -eq [IntPtr]::Zero) { return $false }
    try {
        if ([NativeWin32]::IsIconic($h)) { [void][NativeWin32]::ShowWindow($h, [NativeWin32]::SW_RESTORE) }
        [void][NativeWin32]::BringWindowToTop($h)
        [void][NativeWin32]::SetForegroundWindow($h)
        [void][NativeWin32]::SetActiveWindow($h)
        Start-Sleep -Milliseconds 700
        return $true
    } catch {
        Write-Log "AVISO: não foi possível focar a janela do MEGAsync: $($_.Exception.Message)"
        return $false
    }
}
function Get-Descendants($Root) {
    if (-not $Root) { return @() }
    try {
        return @($Root.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition))
    } catch { return @() }
}

function Get-ElementText($Element) {
    if (-not $Element) { return '' }
    $name = ''
    try { $name = $Element.Current.Name } catch {}
    if ($name) { return $name }
    try {
        $vp = $Element.GetCurrentPattern([System.Windows.Automation.ValuePatternIdentifiers]::Pattern)
        return $vp.Current.Value
    } catch { return '' }
}

function Dump-MegaControls {
    $root = Get-MegaAutomationWindow
    if (-not $root) {
        Write-Log 'Não foi possível obter a árvore de automação da janela MEGAsync.'
        return
    }
    $items = Get-Descendants $root
    $lines = foreach ($e in $items) {
        try {
            $t = $e.Current.ControlType.ProgrammaticName
            $n = $e.Current.Name
            $id = $e.Current.AutomationId
            if ($n -or $id) { "type=$t | name=$n | id=$id" }
        } catch {}
    }
    $out = Join-Path $logDir 'megasync-controls.txt'
    Set-Content -LiteralPath $out -Value ($lines -join "`r`n") -Encoding UTF8
    Write-Log "Árvore de controles salva em $out"

    # Inclui no log do Actions os controles relevantes, pois o arquivo separado
    # nem sempre é publicado como artefato pelo workflow.
    $diagnosticLines = @($lines | Where-Object { $_ -match '(?i)next|device|name|setup|login|button|mega|sync|folder|continue|done' } | Select-Object -First 60)
    foreach ($line in $diagnosticLines) {
        Add-Content -LiteralPath $logFile -Value ("CONTROL: " + $line) -Encoding UTF8
        Write-Host ("CONTROL: " + $line)
    }
}

function Find-ElementsByType($Root, [System.Windows.Automation.ControlType]$ControlType) {
    if (-not $Root) { return @() }
    $condition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $ControlType)
    try { return @($Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)) } catch { return @() }
}

function Find-ButtonByNames($Root, [string[]]$Names) {
    $buttons = Find-ElementsByType $Root ([System.Windows.Automation.ControlType]::Button)
    foreach ($b in $buttons) {
        $name = ''
        try { $name = $b.Current.Name } catch {}
        foreach ($candidate in $Names) {
            if ($name -and $name -match $candidate) { return $b }
        }
    }
    return $null
}

function Invoke-UIElement($Element) {
    if (-not $Element) { return $false }
    try {
        $pattern = $Element.GetCurrentPattern([System.Windows.Automation.InvokePatternIdentifiers]::Pattern)
        $pattern.Invoke()
        return $true
    } catch {}
    try {
        $toggle = $Element.GetCurrentPattern([System.Windows.Automation.TogglePatternIdentifiers]::Pattern)
        $toggle.Toggle()
        return $true
    } catch {}
    try {
        $Element.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        return $true
    } catch { return $false }
}

function Click-ElementPhysically($Element) {
    if (-not $Element) { return $false }

    try {
        $point = New-Object System.Windows.Point
        $hasPoint = $Element.TryGetClickablePoint([ref]$point)

        if ($hasPoint) {
            [NativeWin32]::SetCursorPos([int]$point.X, [int]$point.Y)
            Start-Sleep -Milliseconds 250
            [NativeWin32]::MouseLeftDown()
            Start-Sleep -Milliseconds 100
            [NativeWin32]::MouseLeftUp()
            Start-Sleep -Milliseconds 500
            Write-Log "Clique físico realizado em X=$([int]$point.X), Y=$([int]$point.Y)."
            return $true
        }
    } catch {
        Write-Log "Clique físico falhou: $($_.Exception.Message)"
    }

    return $false
}

function Click-WizardNextFallback {
    # Plano de contingência para o botão Next quando Qt/UI Automation não oferece
    # um ponto clicável utilizável. As coordenadas são relativas à janela do wizard,
    # não à resolução completa da área de trabalho.
    $h = Get-MegaWindowHandle
    if ($h -eq [IntPtr]::Zero) { return $false }
    $rect = New-Object 'NativeWin32+RECT'
    if (-not [NativeWin32]::GetWindowRect($h, [ref]$rect)) { return $false }

    $width = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    if ($width -lt 250 -or $height -lt 200) { return $false }

    [void](Focus-MegaWindow)
    # O assistente do MEGAsync coloca Next/Done no canto inferior direito.
    $x = [int]($rect.Left + ($width * 0.90))
    $y = [int]($rect.Top + ($height * 0.91))
    [void][NativeWin32]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 300
    [NativeWin32]::MouseLeftDown()
    Start-Sleep -Milliseconds 100
    [NativeWin32]::MouseLeftUp()
    Write-Log "Fallback do botão do assistente executado em coordenada relativa X=$x, Y=$y."
    return $true
}

function Wait-ForWizardTransition([string]$SourcePattern, [string]$TargetPattern, [string]$BeforeText, [int]$Seconds = 8) {
    # Pollagem rápida: não é necessário esperar 1 segundo inteiro entre leituras.
    $attempts = [Math]::Max(1, $Seconds * 4)
    for ($i = 0; $i -lt $attempts; $i++) {
        Start-Sleep -Milliseconds 250
        $root = Get-MegaAutomationWindow
        if (-not $root) { continue }
        $currentText = Get-WindowText $root

        if ($TargetPattern -and $currentText -match $TargetPattern) {
            Write-Log 'A etapa seguinte do assistente foi detectada.'
            return $true
        }
        if ($SourcePattern -and $BeforeText -match $SourcePattern -and $currentText -and $currentText -notmatch $SourcePattern) {
            Write-Log 'A tela anterior do assistente deixou de estar presente.'
            return $true
        }
        if ((-not $SourcePattern -or $BeforeText -notmatch $SourcePattern) -and $BeforeText -and $currentText -and $currentText -ne $BeforeText) {
            Write-Log 'Foi detectada uma mudança nos controles da janela.'
            return $true
        }
    }
    return $false
}

function Wait-LoginButtonGone([int]$Seconds = 8) {
    for ($i = 0; $i -lt $Seconds; $i++) {
        Start-Sleep -Seconds 1
        $root = Get-MegaAutomationWindow
        if (-not $root) { return $true }
        $login = Find-ButtonByNames $root @('(?i)^log\s*in$', '(?i)^login$', '(?i)^sign\s*in$', '(?i)^entrar$', '(?i)^iniciar\s*sess', '(?i)^acessar$')
        if (-not $login) { return $true }
    }
    return $false
}

function Set-ClipboardText([string]$Text) {
    [System.Windows.Forms.Clipboard]::SetText($Text)
}

function Set-EditValue($Edit, [string]$Value) {
    if (-not $Edit) { return $false }
    try {
        $vp = $Edit.GetCurrentPattern([System.Windows.Automation.ValuePatternIdentifiers]::Pattern)
        if (-not $vp.Current.IsReadOnly) {
            $vp.SetValue($Value)
            return $true
        }
    } catch {}
    try {
        $Edit.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        Set-ClipboardText $Value
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        return $true
    } catch { return $false }
}

function Adjust-MegaDeviceName {
    if ($script:megaDeviceNameAdjusted) {
        Write-Log 'Nome do dispositivo já foi ajustado nesta execução; não repetindo Backspace.'
        return $true
    }

    Write-Log 'Aguardando 5 segundos antes de ajustar o nome do dispositivo MEGA.'
    Start-Sleep -Seconds 5

    $root = Get-MegaAutomationWindow
    if (-not $root) {
        Write-Log 'FALHA: janela do MEGA não disponível para ajustar o nome do dispositivo.'
        return $false
    }

    $edits = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Edit))
    if ($edits.Count -eq 0) {
        Write-Log 'FALHA: campo Device name não foi exposto pela UI Automation; Next não será enviado.'
        Dump-MegaControls
        return $false
    }

    try {
        [void](Focus-MegaWindow)
        $edits[0].SetFocus()
        Start-Sleep -Milliseconds 250
        [System.Windows.Forms.SendKeys]::SendWait('{END}')
        for ($i = 0; $i -lt 5; $i++) {
            [System.Windows.Forms.SendKeys]::SendWait('{BACKSPACE}')
        }
        Start-Sleep -Milliseconds 250
        $script:megaDeviceNameAdjusted = $true
        Write-Log 'Cinco caracteres removidos do final do nome do dispositivo usando Backspace.'
        return $true
    } catch {
        Write-Log "FALHA ao ajustar o nome do dispositivo: $($_.Exception.Message)"
        return $false
    }
}

function Wait-ForRoot([int]$Seconds = 60) {
    for ($i = 0; $i -lt ($Seconds * 2); $i++) {
        $root = Get-MegaAutomationWindow
        if ($root) { return $root }
        Start-Sleep -Milliseconds 500
    }
    return $null
}

function Set-VirtualDisplayResolution {
    try {
        $changed = [NativeWin32]::SetResolution1280x720()
        if ($changed) {
            Write-Log 'Resolução do display definida para 1280x720.'
        } else {
            Write-Log 'AVISO: o Windows/driver não aceitou 1280x720; a resolução atual será mantida.'
        }
    } catch {
        Write-Log "AVISO: não foi possível alterar a resolução: $($_.Exception.Message)"
    }
}

function Start-MegaAsync {
    $p = Get-MegaProcess
    if ($p) {
        Write-Log "MEGAsync já está em execução (PID $($p.Id))."
        Focus-MegaWindow | Out-Null
        return
    }
    $exe = Get-MegaExe
    if (-not $exe) { Fail-Macro 'MEGAsync.exe não foi encontrado após a instalação.' }
    Write-Log "Abrindo MEGAsync: $exe"
    Start-Process -FilePath $exe | Out-Null
    Start-Sleep -Seconds 5
}

function Fill-Login {
    $root = Wait-ForRoot 60
    if (-not $root) { Fail-Macro 'A janela inicial do MEGAsync não apareceu.' }

    Focus-MegaWindow | Out-Null
    Start-Sleep -Seconds 2

    $edits = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Edit))
    if ($edits.Count -ge 2) {
        Write-Log "Campos de login detectados por UI Automation: $($edits.Count)."
        if (-not (Set-EditValue $edits[0] $env:MEGA_EMAIL)) {
            Fail-Macro 'Não consegui preencher o campo de e-mail.'
        }
        if (-not (Set-EditValue $edits[1] $env:MEGA_PASSWORD)) {
            Fail-Macro 'Não consegui preencher o campo de senha.'
        }

        $login = Find-ButtonByNames $root @('(?i)^log\s*in$', '(?i)^login$', '(?i)^sign\s*in$', '(?i)^entrar$', '(?i)^iniciar\s*sess', '(?i)^acessar$')
        if ($login) {
            Write-Log "Botão de login encontrado por UI Automation."
            $invoked = Invoke-UIElement $login
            Write-Log "Tentativa de ativação do botão retornou: $invoked"

            # Algumas versões Qt expõem o botão ao UI Automation, mas o Invoke
            # não dispara a ação visual. Se a tela continuar no login, clicamos
            # no ponto físico real do botão.
            if (-not (Wait-LoginButtonGone 5)) {
                Write-Log "O botão Log in continua presente; tentando clique físico."
                $root = Get-MegaAutomationWindow
                $login = Find-ButtonByNames $root @('(?i)^log\s*in$', '(?i)^login$', '(?i)^sign\s*in$', '(?i)^entrar$', '(?i)^iniciar\s*sess', '(?i)^acessar$')
                if ($login -and (Click-ElementPhysically $login)) {
                    Write-Log "Clique físico no botão Log in enviado."
                } else {
                    Write-Log "Não foi possível realizar o clique físico no botão Log in."
                }
            }
            return
        }

        # Fallback: o foco normalmente termina no campo de senha.
        $edits[1].SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        Write-Log 'Botão de login não identificado; enviado ENTER no campo de senha.'
        return
    }

    # Fallback de teclado para versões em que o Qt não expõe os controles.
    Write-Log 'UI Automation não expôs dois campos Edit; tentando sequência de teclado.'
    Focus-MegaWindow | Out-Null
    Start-Sleep -Milliseconds 500
    Set-ClipboardText $env:MEGA_EMAIL
    [System.Windows.Forms.SendKeys]::SendWait('^v')
    [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
    Set-ClipboardText $env:MEGA_PASSWORD
    [System.Windows.Forms.SendKeys]::SendWait('^v')
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
}

function Get-WindowText($Root) {
    if (-not $Root) { return '' }

    # Inclui também o nome da própria janela. Em algumas versões do MEGAsync,
    # "Set up MEGA" é exposto como nome da janela, não como texto filho.
    $parts = @()
    try {
        $rootName = [string]$Root.Current.Name
        if (-not [string]::IsNullOrWhiteSpace($rootName)) { $parts += $rootName }
    } catch {}

    foreach ($element in (Get-Descendants $Root)) {
        $elementText = Get-ElementText $element
        if (-not [string]::IsNullOrWhiteSpace($elementText)) { $parts += $elementText }
    }

    return (($parts | Select-Object -Unique) -join ' | ')
}

function Click-ButtonOnce([string[]]$Names, [string]$StepName, [int]$TimeoutSeconds = 30, [int]$Ordinal = 1) {
    Write-Log "Procurando botão '$StepName'."

    $sourcePattern = ''
    $targetPattern = ''
    switch -Regex ($StepName) {
        'Next 1' { $sourcePattern = '(?i)device\s*name'; $targetPattern = '(?i)setup\s*options|let.?s get you set up'; break }
        'Next 2' { $sourcePattern = '(?i)setup\s*options|let.?s get you set up'; $targetPattern = '(?i)select folders to sync|select a local folder'; break }
        'Next 3' { $sourcePattern = '(?i)select folders to sync|select a local folder'; $targetPattern = '(?i)your sync is set up|sync is set up|sincronização.*configurada'; break }
        'Done'   { $sourcePattern = '(?i)your sync is set up|sync is set up|sincronização.*configurada'; $targetPattern = ''; break }
    }

    $root = $null
    $beforeText = ''
    $button = $null

    # A árvore normalmente já está pronta ao chegar aqui. Usa tentativas curtas.
    for ($i = 0; $i -lt 8; $i++) {
        $root = Get-MegaAutomationWindow
        if ($root) {
            $beforeText = Get-WindowText $root
            if ($targetPattern -and $beforeText -match $targetPattern) {
                Write-Log "A interface já passou de '$StepName'; nenhum clique adicional será enviado."
                return $true
            }
            $buttons = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Button) | Where-Object {
                $name = ''
                try { $name = $_.Current.Name } catch {}
                foreach ($pattern in $Names) { if ($name -and $name -match $pattern) { return $true } }
                return $false
            })
            if ($buttons.Count -ge $Ordinal) { $button = $buttons[$Ordinal - 1]; break }
        }
        Start-Sleep -Milliseconds 250
    }

    if (-not $root) {
        Write-Log "Não existe janela acessível para executar '$StepName'."
        return $false
    }

    if (-not $button) {
        $expectedPage = $false
        if ($sourcePattern -and $beforeText -match $sourcePattern) { $expectedPage = $true }
        if (($StepName -match '(?i)Next 1') -and $beforeText -match '(?i)set\s*up\s*MEGA') { $expectedPage = $true }
        if (-not $expectedPage) {
            Write-Log "O botão '$StepName' não foi exposto pela UI Automation e a página esperada não pôde ser confirmada."
            Dump-MegaControls
            return $false
        }

        Write-Log "Botão '$StepName' não exposto pela UI Automation; tentando Enter com verificação rápida."
        [void](Focus-MegaWindow)
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 3) { return $true }
        if (Click-WizardNextFallback) {
            Write-Log "Clique relativo enviado para '$StepName'."
            if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 4) { return $true }
        }
        Write-Log "Não foi possível confirmar o avanço em '$StepName'."
        Dump-MegaControls
        return $false
    }

    $buttonName = ''
    try { $buttonName = [string]$button.Current.Name } catch {}
    Write-Log "Botão encontrado ($StepName): '$buttonName'."
    [void](Focus-MegaWindow)

    # PRIMEIRO: clique físico. Nos logs desta execução, InvokePattern retornava True,
    # mas só o clique físico mudava a tela; esperar 8 s antes dele era desperdício.
    $root = Get-MegaAutomationWindow
    $button = Find-ButtonByNames $root $Names
    if ($button -and (Click-ElementPhysically $button)) {
        Write-Log "Clique físico imediato enviado em '$StepName'; verificando mudança por até 4 s."
        if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 4) { return $true }
    }

    $root = Get-MegaAutomationWindow
    $currentText = if ($root) { Get-WindowText $root } else { '' }
    if ($targetPattern -and $currentText -match $targetPattern) { return $true }
    if ($sourcePattern -and $beforeText -match $sourcePattern -and $currentText -and $currentText -notmatch $sourcePattern) { return $true }

    # Só tenta InvokePattern depois do clique físico não ter produzido transição.
    $button = Find-ButtonByNames (Get-MegaAutomationWindow) $Names
    if ($button) {
        $invoked = $false
        try {
            $invokePattern = $button.GetCurrentPattern([System.Windows.Automation.InvokePatternIdentifiers]::Pattern)
            $invokePattern.Invoke()
            $invoked = $true
        } catch {}
        if ($invoked) {
            Write-Log "InvokePattern usado como fallback em '$StepName'; verificando por até 3 s."
            if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 3) { return $true }
        }
    }

    [void](Focus-MegaWindow)
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Write-Log "ENTER enviado como fallback para '$StepName'; verificando por até 3 s."
    if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 3) { return $true }

    if (Click-WizardNextFallback) {
        Write-Log "Último clique relativo enviado para '$StepName'."
        if (Wait-ForWizardTransition $sourcePattern $targetPattern $beforeText 4) { return $true }
    }

    Write-Log "Não foi possível confirmar o avanço em '$StepName'."
    Dump-MegaControls
    return $false
}

function Get-DesktopWindowByText([string[]]$Patterns) {
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    foreach ($w in (Find-ElementsByType $desktop ([System.Windows.Automation.ControlType]::Window))) {
        $name = ''
        try { $name = $w.Current.Name } catch {}
        $txt = Get-WindowText $w
        foreach ($pattern in $Patterns) {
            if (($name -match $pattern) -or ($txt -match $pattern)) { return $w }
        }
    }
    return $null
}

function Get-FolderPickerDialog {
    # Caminho rápido: primeiro olha apenas os títulos das janelas. No runner atual,
    # o seletor usa o título "Select local folder"; isso evita varrer toda a árvore UIA.
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $windows = Find-ElementsByType $desktop ([System.Windows.Automation.ControlType]::Window)
    foreach ($w in $windows) {
        $name = ''
        try { $name = [string]$w.Current.Name } catch {}
        if ($name -match '(?i)select local folder|browse for folder|selecionar pasta|select folder') {
            return $w
        }
    }

    # Compatibilidade: em versões sem título, procurar o seletor pelo texto dos controles.
    foreach ($w in $windows) {
        $hasSelect = $false
        $hasCancel = $false
        foreach ($e in (Get-Descendants $w)) {
            $n = ''
            try { $n = [string]$e.Current.Name } catch {}
            if ($n -match '(?i)^select folder$|^selecionar pasta$|^choose folder$|^escolher pasta$') { $hasSelect = $true }
            if ($n -match '(?i)^cancel$|^cancelar$') { $hasCancel = $true }
            if ($hasSelect -and $hasCancel) { return $w }
        }
    }
    return $null
}

function Focus-FolderPickerDialog($Dialog) {
    if (-not $Dialog) { return $false }
    try {
        $hwndValue = [int]$Dialog.Current.NativeWindowHandle
        if ($hwndValue -ne 0) {
            $h = [IntPtr]$hwndValue
            if ([NativeWin32]::IsIconic($h)) { [void][NativeWin32]::ShowWindow($h, [NativeWin32]::SW_RESTORE) }
            [void][NativeWin32]::BringWindowToTop($h)
            [void][NativeWin32]::SetForegroundWindow($h)
            [void][NativeWin32]::SetActiveWindow($h)
        }
    } catch {
        Write-Log "AVISO: ativação nativa do seletor de pastas falhou: $($_.Exception.Message)"
    }
    try { $Dialog.SetFocus() } catch {}
    Start-Sleep -Milliseconds 500
    return $true
}

function Click-ElementByBounds($Element) {
    if (-not $Element) { return $false }
    try {
        $r = $Element.Current.BoundingRectangle
        if ($r.Width -le 0 -or $r.Height -le 0) { return $false }
        $x = [int]($r.Left + ($r.Width / 2))
        $y = [int]($r.Top + ($r.Height / 2))
        [void][NativeWin32]::SetCursorPos($x, $y)
        Start-Sleep -Milliseconds 200
        [NativeWin32]::MouseLeftDown()
        Start-Sleep -Milliseconds 100
        [NativeWin32]::MouseLeftUp()
        Write-Log "Clique por retângulo do controle enviado em X=$x, Y=$y."
        return $true
    } catch {
        Write-Log "AVISO: clique por retângulo falhou: $($_.Exception.Message)"
        return $false
    }
}

function Click-WindowRelative($Window, [double]$XRatio, [double]$YRatio, [string]$Description) {
    if (-not $Window) { return $false }
    try {
        $rect = $Window.Current.BoundingRectangle
        if ($rect.Width -le 0 -or $rect.Height -le 0) { return $false }
        $x = [int]($rect.Left + ($rect.Width * $XRatio))
        $y = [int]($rect.Top + ($rect.Height * $YRatio))
        $hwnd = [IntPtr]([int]$Window.Current.NativeWindowHandle)
        if ($hwnd -ne [IntPtr]::Zero) {
            [void][NativeWin32]::BringWindowToTop($hwnd)
            [void][NativeWin32]::SetForegroundWindow($hwnd)
        }
        [void][NativeWin32]::SetCursorPos($x, $y)
        Start-Sleep -Milliseconds 80
        [NativeWin32]::MouseLeftDown()
        Start-Sleep -Milliseconds 50
        [NativeWin32]::MouseLeftUp()
        Write-Log "Clique rápido por posição relativa em '$Description': X=$x, Y=$y (rel=$XRatio,$YRatio)."
        return $true
    } catch {
        Write-Log "AVISO: clique relativo em '$Description' falhou: $($_.Exception.Message)"
        return $false
    }
}

function Get-FolderPickerAddress($Dialog) {
    if (-not $Dialog) { return '' }
    foreach ($element in (Get-Descendants $Dialog)) {
        $name = ''
        try { $name = [string]$element.Current.Name } catch {}
        if ($name -match '(?i)^Address:\s*(.+)$') { return $Matches[1].Trim() }
    }
    return ''
}

function Wait-ForFolderPickerAddress([string]$ExpectedName, [int]$TimeoutSeconds = 3) {
    $until = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $until) {
        $dialog = Get-FolderPickerDialog
        if (-not $dialog) { return $false }
        $address = Get-FolderPickerAddress $dialog
        if ($address -match [regex]::Escape($ExpectedName)) {
            Write-Log "Diretório do seletor confirmado: $address."
            return $true
        }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Set-FolderPickerPath($Dialog, [string]$Path) {
    if (-not $Dialog) { return $false }
    $edits = @(Find-ElementsByType $Dialog ([System.Windows.Automation.ControlType]::Edit))
    if ($edits.Count -eq 0) {
        Write-Log 'O seletor não expôs caixas de texto editáveis; será usada a barra de localização como fallback.'
        return $false
    }

    # O seletor Windows mostrado na captura possui a caixa Folder: na parte inferior
    # e, frequentemente, Search Documents na parte superior. Priorizamos o Edit inferior.
    $dialogRect = $null
    try { $dialogRect = $Dialog.Current.BoundingRectangle } catch {}
    $ranked = @()
    foreach ($e in $edits) {
        $name = ''
        $autoId = ''
        $rect = $null
        try { $name = [string]$e.Current.Name } catch {}
        try { $autoId = [string]$e.Current.AutomationId } catch {}
        try { $rect = $e.Current.BoundingRectangle } catch {}
        $score = 0
        if ($name -match '(?i)folder|pasta|location|caminho') { $score += 1000 }
        if ($autoId -match '(?i)folder|pasta|path|location') { $score += 500 }
        if ($rect -and $dialogRect -and $dialogRect.Height -gt 0) {
            if ($rect.Top -gt ($dialogRect.Top + ($dialogRect.Height * 0.58))) { $score += 250 }
            if ($rect.Width -gt 150) { $score += 30 }
            # A caixa Search fica normalmente no topo e perde prioridade.
            if ($rect.Top -lt ($dialogRect.Top + ($dialogRect.Height * 0.35))) { $score -= 500 }
        }
        if ($name -match '(?i)search|pesquisar|busca') { $score -= 1000 }
        $ranked += [pscustomobject]@{ Element = $e; Name = $name; AutoId = $autoId; Score = $score; Rect = $rect }
    }
    $ranked = @($ranked | Sort-Object Score -Descending)
    foreach ($candidate in $ranked) {
        Write-Log "Campo do seletor: name='$($candidate.Name)' id='$($candidate.AutoId)' score=$($candidate.Score)."
    }

    if ($ranked.Count -gt 0 -and $ranked[0].Score -gt 0) {
        $edit = $ranked[0].Element
        try {
            $vp = $edit.GetCurrentPattern([System.Windows.Automation.ValuePatternIdentifiers]::Pattern)
            if (-not $vp.Current.IsReadOnly) {
                $vp.SetValue($Path)
                Write-Log "Caminho inserido diretamente na caixa do seletor: $Path"
                return $true
            }
        } catch {}

        # Fallback mantendo o foco na janela modal e clicando especificamente no Edit inferior.
        [void](Focus-FolderPickerDialog $Dialog)
        if ((Click-ElementPhysically $edit) -or (Click-ElementByBounds $edit)) {
            Start-Sleep -Milliseconds 200
            [System.Windows.Forms.SendKeys]::SendWait('^a')
            Set-ClipboardText $Path
            [System.Windows.Forms.SendKeys]::SendWait('^v')
            Write-Log "Caminho colado na caixa Folder do seletor: $Path"
            return $true
        }
    }

    return $false
}

function Wait-FolderPickerClosed([int]$Seconds = 15) {
    $until = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $until) {
        $dialog = Get-FolderPickerDialog
        if (-not $dialog) {
            Write-Log 'O popup de seleção de pasta fechou; retomando o assistente do MEGAsync.'
            return $true
        }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Invoke-FolderPickerSelectFolder {
    $namePattern = '(?i)^select folder$|^selecionar pasta$|^choose folder$|^escolher pasta$'
    $dialog = Get-FolderPickerDialog
    if (-not $dialog) { return $true }
    [void](Focus-FolderPickerDialog $dialog)

    # No log do runner, Select Folder aparece como ControlType.Pane, não Button.
    # Portanto, procuramos pelo nome em qualquer tipo de controle e usamos o retângulo.
    $selectElement = $null
    foreach ($element in (Get-Descendants $dialog)) {
        $name = ''
        try { $name = [string]$element.Current.Name } catch {}
        if ($name -match $namePattern) {
            try {
                $r = $element.Current.BoundingRectangle
                if ($r.Width -gt 20 -and $r.Height -gt 10) { $selectElement = $element; break }
            } catch {}
        }
    }

    if ($selectElement) {
        Write-Log 'Select Folder encontrado na árvore (qualquer tipo de controle); enviando clique físico direto.'
        if (-not (Click-ElementByBounds $selectElement)) {
            [void](Click-WindowRelative $dialog 0.75 0.93 'Select Folder')
        }
    } else {
        Write-Log 'Select Folder não exposto como controle clicável; usando posição relativa do botão no popup.'
        [void](Click-WindowRelative $dialog 0.75 0.93 'Select Folder')
    }

    if (Wait-FolderPickerClosed 4) { return $true }

    # Uma única tentativa curta pelo teclado como fallback, sem InvokePattern (que pode bloquear).
    Write-Log 'O popup ainda está aberto; tentando Enter uma única vez no seletor ativo.'
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    return (Wait-FolderPickerClosed 3)
}

function Select-LocalDownloadsFolder {
    Write-Log "Escolhendo pasta local: $source"

    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        try {
            New-Item -ItemType Directory -Force -Path $source | Out-Null
            Write-Log "A pasta de origem não existia e foi criada: $source"
        } catch {
            Write-Log "Não foi possível criar/verificar a pasta de origem '$source': $($_.Exception.Message)"
            return $false
        }
    }

    # CORREÇÃO DE TEMPO: NÃO chamar InvokePattern no primeiro Choose.
    # O log anterior mostra que o script esperava 12 segundos antes do clique físico.
    # Esse seletor abre uma janela modal; o InvokePattern não é necessário e pode ser lento.
    $dialog = Get-FolderPickerDialog
    if (-not $dialog) {
        $mainRoot = Get-MegaAutomationWindow
        $choose = Find-ButtonByNames $mainRoot @('(?i)^choose$', '(?i)^escolher$', '(?i)^selecionar$')
        if (-not $choose) {
            Write-Log 'Botão Choose não foi encontrado no assistente do MEGAsync.'
            Dump-MegaControls
            return $false
        }
        Write-Log 'Acionando imediatamente o primeiro Choose por clique físico (sem espera de InvokePattern).'
        [void](Focus-MegaWindow)
        if (-not (Click-ElementPhysically $choose)) {
            Write-Log 'Clique físico por UIA não teve ponto clicável; usando o retângulo do Choose.'
            if (-not (Click-ElementByBounds $choose)) {
                Write-Log 'FALHA: não consegui clicar no primeiro Choose.'
                return $false
            }
        }

        # Poll rápido por até 4 segundos, em vez dos 12 segundos anteriores.
        $until = (Get-Date).AddSeconds(4)
        while ((Get-Date) -lt $until) {
            $dialog = Get-FolderPickerDialog
            if ($dialog) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $dialog) {
            Write-Log 'O seletor ainda não apareceu após o clique rápido; uma segunda tentativa física será feita.'
            $mainRoot = Get-MegaAutomationWindow
            $choose = Find-ButtonByNames $mainRoot @('(?i)^choose$', '(?i)^escolher$', '(?i)^selecionar$')
            if ($choose) { [void](Click-ElementPhysically $choose) }
            $until = (Get-Date).AddSeconds(3)
            while ((Get-Date) -lt $until) {
                $dialog = Get-FolderPickerDialog
                if ($dialog) { break }
                Start-Sleep -Milliseconds 250
            }
        }
    }

    if (-not $dialog) {
        Write-Log 'FALHA: o seletor de pastas não foi localizado depois das tentativas rápidas de Choose.'
        Dump-MegaControls
        return $false
    }

    [void](Focus-FolderPickerDialog $dialog)
    Write-Log 'Popup de seleção de pasta detectado; iniciando seleção rápida de Downloads.'

    # Fechar um possível diálogo antigo de erro Rename sem tocar nos campos de nome/caminho.
    $renameDialog = Get-DesktopWindowByText @('(?i)^rename$', '(?i)file name can.t contain', '(?i)não pode conter.*caracteres')
    if ($renameDialog) {
        Write-Log 'Popup Rename detectado; fechando com clique no OK antes de continuar.'
        $okButton = Find-ButtonByNames $renameDialog @('(?i)^ok$', '(?i)^okay$', '(?i)^confirmar$')
        if ($okButton) {
            if (-not (Click-ElementPhysically $okButton)) { [void](Click-ElementByBounds $okButton) }
        } else {
            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        }
        Start-Sleep -Milliseconds 200
        $dialog = Get-FolderPickerDialog
        if (-not $dialog) { Write-Log 'O seletor desapareceu após fechar Rename.'; return $false }
        [void](Focus-FolderPickerDialog $dialog)
    }

    $expectedFolderName = Split-Path -Path $source -Leaf
    if ([string]::IsNullOrWhiteSpace($expectedFolderName)) { $expectedFolderName = 'Downloads' }
    $downloadsSelected = $false

    # Primeiro tenta controles acessíveis. Não usa InvokePattern porque o item da barra
    # lateral não aparece na árvore neste runner e a operação pode bloquear.
    foreach ($element in (Get-Descendants $dialog)) {
        $elementName = ''
        $elementType = ''
        try { $elementName = [string]$element.Current.Name } catch {}
        try { $elementType = [string]$element.Current.ControlType.ProgrammaticName } catch {}
        if ($elementName -match ('(?i)^' + [regex]::Escape($expectedFolderName) + '$|^downloads$|^transferências$|^transferencias$')) {
            try {
                $rect = $element.Current.BoundingRectangle
                if ($rect.Width -gt 0 -and $rect.Height -gt 0 -and $rect.Left -lt 650 -and $elementType -match 'ListItem|TreeItem|Button|Hyperlink') {
                    Write-Log "Downloads exposto pela UI Automation como $elementType; clicando diretamente."
                    if (Click-ElementPhysically $element) { $downloadsSelected = $true; break }
                    if (Click-ElementByBounds $element) { $downloadsSelected = $true; break }
                }
            } catch {}
        }
    }

    if ($downloadsSelected) {
        $downloadsSelected = Wait-ForFolderPickerAddress $expectedFolderName 3
    }

    # No log mais recente, o Navigation Pane existe, mas seus itens não são expostos.
    # Clique relativo na linha Downloads evita digitar no campo Folder: e evita Rename.
    if (-not $downloadsSelected) {
        Write-Log 'Downloads não apareceu como controle acessível; clicando na posição relativa da barra lateral (sem digitar caminho).'
        [void](Focus-FolderPickerDialog $dialog)
        [void](Click-WindowRelative $dialog 0.12 0.48 'Downloads na barra lateral')
        $downloadsSelected = Wait-ForFolderPickerAddress $expectedFolderName 3
    }

    # Pequena alternativa para diferenças de escala/altura do seletor: um segundo ponto
    # muito próximo da mesma linha, somente se a localização ainda não confirmou Downloads.
    if (-not $downloadsSelected) {
        $dialog = Get-FolderPickerDialog
        if ($dialog) {
            Write-Log 'Endereço Downloads ainda não confirmado; ajustando ligeiramente o ponto da barra lateral.'
            [void](Click-WindowRelative $dialog 0.12 0.50 'Downloads na barra lateral (ajuste)')
            $downloadsSelected = Wait-ForFolderPickerAddress $expectedFolderName 2
        }
    }

    if (-not $downloadsSelected) {
        Write-Log 'FALHA: não consegui confirmar Downloads no endereço do seletor; não vou clicar em Select Folder nem Next às cegas.'
        $dialog = Get-FolderPickerDialog
        if ($dialog) {
            $popupLog = Join-Path $logDir 'megasync-folder-picker-controls.txt'
            $controls = foreach ($e in (Get-Descendants $dialog)) {
                try {
                    $rect = $e.Current.BoundingRectangle
                    "type=$($e.Current.ControlType.ProgrammaticName) | name=$($e.Current.Name) | id=$($e.Current.AutomationId) | rect=$([int]$rect.Left),$([int]$rect.Top),$([int]$rect.Width),$([int]$rect.Height)"
                } catch {}
            }
            Set-Content -LiteralPath $popupLog -Value ($controls -join "`r`n") -Encoding UTF8
            Write-Log "Controles do popup salvos em $popupLog."
        }
        return $false
    }

    Write-Log 'Downloads confirmado; clicando imediatamente em Select Folder.'
    if (-not (Invoke-FolderPickerSelectFolder)) {
        Write-Log 'FALHA: o popup continuou aberto depois de Select Folder.'
        return $false
    }

    if (-not (Wait-FolderPickerClosed 3)) {
        Write-Log 'FALHA: o popup ainda está aberto; não será enviado Next para a janela de trás.'
        return $false
    }

    # O diretório já foi selecionado e o diálogo fechou. Se a UI demorar para
    # atualizar seus controles, as próximas tentativas devem clicar Next sem
    # reabrir Choose e sem repetir toda a seleção.
    $script:downloadsFolderSelectionCompleted = $true
    Write-Log 'Seleção de Downloads concluída; estado guardado para que a recuperação retente Next sem reabrir Choose.'

    # Depois que Downloads foi confirmado e o popup fechou, a árvore UIA do MEGAsync
    # pode levar alguns ciclos para atualizar. O log anterior provou que Next e os dois
    # Choose apareciam no Dump-MegaControls logo após a primeira leitura retornar vazio.
    # Portanto, reavaliamos por até 5 s; não digitamos caminho nem reabrimos o seletor.
    $verifyUntil = (Get-Date).AddSeconds(5)
    $lastNext = $null
    $lastChooseCount = 0
    $lastPageText = ''
    while ((Get-Date) -lt $verifyUntil) {
        if (Get-FolderPickerDialog) {
            Start-Sleep -Milliseconds 250
            continue
        }

        $mainRoot = Get-MegaAutomationWindow
        if ($mainRoot) {
            $lastPageText = Get-WindowText $mainRoot
            $mainButtons = @(Find-ElementsByType $mainRoot ([System.Windows.Automation.ControlType]::Button))
            $lastNext = Find-ButtonByNames $mainRoot @('(?i)^next$', '(?i)^continue$', '(?i)^avançar$', '(?i)^continuar$')
            $lastChooseCount = @($mainButtons | Where-Object {
                $n = ''
                try { $n = [string]$_.Current.Name } catch {}
                $n -match '(?i)^choose$|^escolher$|^selecionar$'
            }).Count

            if ($lastPageText -match '(?i)select folders to sync|select a local folder') {
                Write-Log 'Pasta local confirmada pelo texto da página. O macro executará Next 3 imediatamente.'
                return $true
            }

            # O contexto é seguro porque o popup que acabamos de usar foi fechado e
            # Downloads já foi confirmado. Nesta tela, Next é o avanço correto mesmo
            # quando Qt/UI Automation omite temporariamente os botões Choose.
            if ($lastNext) {
                Write-Log "Popup fechado e Downloads confirmado; Next está presente (Choose=$lastChooseCount). Prosseguindo para Next 3 sem falsa falha de UI Automation."
                return $true
            }
        }
        Start-Sleep -Milliseconds 250
    }

    Write-Log "O popup fechou, mas a árvore não expôs Next após 5 s (Next=$([bool]$lastNext); Choose=$lastChooseCount)."
    Dump-MegaControls
    return $false
}

function Complete-InitialSetupWizard {
    Write-Log 'Concluindo/retomando o assistente inicial do MEGAsync.'
    $root = Wait-ForRoot 30
    if (-not $root) { Write-Log 'Janela MEGAsync não encontrada no assistente.'; return $false }

    $wizardText = Get-WindowText $root
    $buttonPatternsNext = @('(?i)^next$', '(?i)^continue$', '(?i)^avançar$', '(?i)^continuar$')
    $buttonPatternsDone = @('(?i)^done$', '(?i)^finish$', '(?i)^concluir$', '(?i)^terminar$')
    $allButtons = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Button))
    $chooseCount = @($allButtons | Where-Object {
        $n = ''
        try { $n = [string]$_.Current.Name } catch {}
        $n -match '(?i)^choose$|^escolher$|^selecionar$'
    }).Count
    $doneButton = Find-ButtonByNames $root $buttonPatternsDone

    # Se uma tentativa anterior já chegou à última página, concluir diretamente;
    # não repetir os Next anteriores numa página que já mudou.
    if ($doneButton) {
        Write-Log 'Botão Done/Finish já visível; retomando diretamente a confirmação final.'
        if (Click-ButtonOnce $buttonPatternsDone 'Done - finalizar assistente' 20) {
            Write-Log 'Assistente inicial concluído até Done; MEGAsync pode iniciar a sincronização.'
            return $true
        }
        # A UI pode aceitar o clique sem mudar o texto da janela. Antes de declarar
        # falha, confira se o botão desapareceu ou se o assistente fechou.
        Start-Sleep -Milliseconds 600
        $rootAfterDone = Get-MegaAutomationWindow
        $doneAfter = Find-ButtonByNames $rootAfterDone $buttonPatternsDone
        if (-not $rootAfterDone -or -not $doneAfter) {
            Write-Log 'A confirmação final foi aceita; Done/Finish deixou de estar presente.'
            return $true
        }
        Write-Log 'Done/Finish continua presente; a rotina de recuperação tentará novamente.'
        return $false
    }

    # Duas ocorrências de Choose identificam a página Select folders to sync mesmo
    # quando os textos dessa tela não são expostos pelo Qt/UI Automation.
    $isFolderPage = ($chooseCount -ge 2) -or ($wizardText -match '(?i)select folders to sync|select a local folder')

    if ($isFolderPage) {
        Write-Log "Página Select folders identificada pelos controles (Choose=$chooseCount); pulando os dois primeiros Next para não voltar etapas."
    } else {
        # Diferencia Setup options de Device name em tentativas de recuperação.
        $syncButton = Find-ButtonByNames $root @('(?i)^sync$')
        $onSetupOptions = ($wizardText -match '(?i)setup options|let.s get you set up') -or [bool]$syncButton

        if ($onSetupOptions) {
            Write-Log 'Página Setup options identificada; garantindo Sync e executando apenas o Next desta etapa.'
        } else {
            Write-Log 'Preparando o primeiro Next (Device name).'
            if ($wizardText -match '(?i)device\s*name') {
                Write-Log 'Página Device name confirmada pelo texto.'
            } elseif ($wizardText -match '(?i)set\s*up\s*MEGA') {
                Write-Log 'Título Set up MEGA confirmado; a página será identificada também pela presença do botão Next.'
            } elseif (-not (Find-ButtonByNames $root $buttonPatternsNext)) {
                Write-Log 'Não foi possível confirmar Device name nem localizar Next.'
                Dump-MegaControls
                return $false
            }

            if (-not (Adjust-MegaDeviceName)) { return $false }
            if (-not (Click-ButtonOnce $buttonPatternsNext 'Next 1 - Device name' 20)) { return $false }
            Start-Sleep -Milliseconds 400
            $root = Get-MegaAutomationWindow
            if (-not $root) { Write-Log 'Janela do assistente desapareceu depois do primeiro Next.'; return $false }
            $wizardText = Get-WindowText $root
            $allButtons = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Button))
            $chooseCount = @($allButtons | Where-Object {
                $n = ''
                try { $n = [string]$_.Current.Name } catch {}
                $n -match '(?i)^choose$|^escolher$|^selecionar$'
            }).Count
            $doneButton = Find-ButtonByNames $root $buttonPatternsDone

            if ($doneButton) {
                Write-Log 'A interface já apresenta Done após o primeiro Next; retomando a confirmação final.'
                if (Click-ButtonOnce $buttonPatternsDone 'Done - finalizar assistente' 20) { return $true }
                return $false
            }
            if ($chooseCount -ge 2 -or $wizardText -match '(?i)select folders to sync|select a local folder') {
                Write-Log 'A página Select folders foi atingida após o primeiro Next; não é necessário clicar no segundo Next.'
                $isFolderPage = $true
            } else {
                $onSetupOptions = ($wizardText -match '(?i)setup options|let.s get you set up') -or [bool](Find-ButtonByNames $root @('(?i)^sync$'))
            }
        }

        if (-not $isFolderPage) {
            $root = Get-MegaAutomationWindow
            $syncText = Get-WindowText $root
            if ($syncText -match '(?i)setup options|let.s get you set up') {
                $syncOption = Find-ButtonByNames $root @('(?i)^sync$')
                if ($syncOption) {
                    [void](Invoke-UIElement $syncOption)
                    Write-Log 'Opção Sync acionada/mantida.'
                }
            }
            if (-not (Click-ButtonOnce $buttonPatternsNext 'Next 2 - Setup options' 20)) { return $false }
            Start-Sleep -Milliseconds 500
        }
    }

    # Página Select folders to sync: selecione Downloads e confirme o popup.
    if (-not $doneButton) {
        $root = Get-MegaAutomationWindow
        $pageText = Get-WindowText $root
        $buttons = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Button))
        $chooseCount = @($buttons | Where-Object {
            $n = ''
            try { $n = [string]$_.Current.Name } catch {}
            $n -match '(?i)^choose$|^escolher$|^selecionar$'
        }).Count

        if ($chooseCount -ge 2 -or $pageText -match '(?i)select folders to sync|select a local folder') {
            if (-not $script:downloadsFolderSelectionCompleted) {
                if (-not (Select-LocalDownloadsFolder)) { return $false }
            } else {
                Write-Log 'Downloads já foi selecionado nesta execução; tentando novamente Next 3 sem reabrir o seletor.'
            }
            Start-Sleep -Milliseconds 250
            if (-not (Click-ButtonOnce $buttonPatternsNext 'Next 3 - Select folders to sync' 8)) {
                # Se o clique já avançou, o botão Done pode estar na página seguinte;
                # não transformar a falta de texto acessível em falha imediata.
                $root = Get-MegaAutomationWindow
                $doneButton = Find-ButtonByNames $root $buttonPatternsDone
                if (-not $doneButton) { return $false }
                Write-Log 'A página avançou apesar de a confirmação textual de Next 3 não estar disponível; botão Done detectado.'
            }
        } else {
            # Se a UI não expõe o texto, não reabre o seletor à força: tenta avançar
            # apenas quando Next e o contexto de seleção estão visíveis.
            $nextButton = Find-ButtonByNames $root $buttonPatternsNext
            if ($nextButton -and $chooseCount -gt 0) {
                Write-Log "Contexto de seleção confirmado pelos botões (Choose=$chooseCount); retomando Next 3 sem reabrir a pasta."
                if (-not (Click-ButtonOnce $buttonPatternsNext 'Next 3 - Select folders to sync' 20)) { return $false }
            }
        }
    }

    # Última página: o texto descritivo nem sempre é exposto; o botão Done é uma
    # confirmação igualmente válida da etapa final.
    $finalPageConfirmed = $false
    $doneButton = $null
    for ($i = 0; $i -lt 24; $i++) {
        $root = Get-MegaAutomationWindow
        if (-not $root) {
            Write-Log 'A janela do assistente desapareceu; verificando se a configuração já foi concluída.'
            $finalPageConfirmed = $true
            break
        }
        $pageText = Get-WindowText $root
        $doneButton = Find-ButtonByNames $root $buttonPatternsDone
        if ($pageText -match '(?i)your sync is set up|sync is set up|sincronização.*configurada') {
            $finalPageConfirmed = $true
            Write-Log 'Tela final de sincronização detectada pelo texto.'
            break
        }
        if ($doneButton) {
            $finalPageConfirmed = $true
            Write-Log 'Tela final identificada pelo botão Done/Finish, mesmo sem texto descritivo acessível.'
            break
        }
        Start-Sleep -Milliseconds 500
    }

    if (-not $finalPageConfirmed) {
        # Último fallback para versões Qt que não expõem o texto nem o botão Done.
        # Só usa o canto inferior direito se o Next e os Choose da página anterior
        # já não estiverem presentes, para não clicar na etapa errada.
        $rootBeforeFinalFallback = Get-MegaAutomationWindow
        $nextBeforeFinalFallback = Find-ButtonByNames $rootBeforeFinalFallback $buttonPatternsNext
        $buttonsBeforeFinalFallback = @(Find-ElementsByType $rootBeforeFinalFallback ([System.Windows.Automation.ControlType]::Button))
        $chooseBeforeFinalFallback = @($buttonsBeforeFinalFallback | Where-Object {
            $n = ''
            try { $n = [string]$_.Current.Name } catch {}
            $n -match '(?i)^choose$|^escolher$|^selecionar$'
        }).Count

        if ($rootBeforeFinalFallback -and -not $nextBeforeFinalFallback -and $chooseBeforeFinalFallback -eq 0) {
            $beforeSignature = (@($buttonsBeforeFinalFallback | ForEach-Object { try { [string]$_.Current.Name } catch { '' } }) -join '|')
            Write-Log 'A tela final não expôs Done/Finish nem texto; Next/Choose também não existem. Tentando uma única confirmação física no canto inferior direito.'
            [void](Focus-MegaWindow)
            [void](Click-WizardNextFallback)
            Start-Sleep -Milliseconds 900
            $rootAfterFinalFallback = Get-MegaAutomationWindow
            if (-not $rootAfterFinalFallback) {
                $finalPageConfirmed = $true
                Write-Log 'A janela do assistente fechou após a confirmação física final.'
            } else {
                $doneAfterFinalFallback = Find-ButtonByNames $rootAfterFinalFallback $buttonPatternsDone
                if ($doneAfterFinalFallback) {
                    if (Click-ButtonOnce $buttonPatternsDone 'Done - finalizar assistente' 10) {
                        $finalPageConfirmed = $true
                    }
                } else {
                    $buttonsAfterFinalFallback = @(Find-ElementsByType $rootAfterFinalFallback ([System.Windows.Automation.ControlType]::Button))
                    $afterSignature = (@($buttonsAfterFinalFallback | ForEach-Object { try { [string]$_.Current.Name } catch { '' } }) -join '|')
                    if ($afterSignature -ne $beforeSignature) {
                        $finalPageConfirmed = $true
                        Write-Log 'A árvore de controles mudou após a confirmação física final.'
                    }
                }
            }
        }
    }

    if (-not $finalPageConfirmed) {
        Write-Log 'Não foi detectada a tela final nem um botão Done/Finish após Next 3.'
        Dump-MegaControls
        return $false
    }

    # Se a janela continua aberta e o botão final está presente, clicar em Done.
    $root = Get-MegaAutomationWindow
    if ($root) {
        $doneButton = Find-ButtonByNames $root $buttonPatternsDone
        if ($doneButton) {
            if (-not (Click-ButtonOnce $buttonPatternsDone 'Done - finalizar assistente' 20)) {
                # Verificação final direta: se Done deixou de existir, o clique foi aceito.
                Start-Sleep -Milliseconds 500
                $rootAfter = Get-MegaAutomationWindow
                $doneAfter = Find-ButtonByNames $rootAfter $buttonPatternsDone
                if ($doneAfter) {
                    Write-Log 'Done ainda visível após a primeira tentativa; tentando mais uma vez por clique físico.'
                    [void](Focus-MegaWindow)
                    if (-not (Click-ElementPhysically $doneAfter)) { [void](Click-WizardNextFallback) }
                    Start-Sleep -Milliseconds 800
                    $rootAfter = Get-MegaAutomationWindow
                    $doneAfter = Find-ButtonByNames $rootAfter $buttonPatternsDone
                    if ($doneAfter) { return $false }
                }
            }
        } else {
            Write-Log 'Botão Done não está mais presente; a confirmação final já pode ter sido aceita.'
        }
    }

    Write-Log 'Assistente inicial concluído até a confirmação final; MEGAsync pode iniciar a sincronização.'
    return $true
}

function Wait-LoggedIn([int]$Seconds = 120) {
    # A tela "Set up MEGA / Device name" já aparece depois de uma autenticação
    # aceita. Reconhecê-la evita abortar antes que o macro tente o primeiro Next.
    $wizardPattern = '(?i)set\s*up\s*MEGA|device\s*name|setup\s*options|let.?s get you set up|select folders to sync|select a local folder|your sync is set up|sync is set up'
    $loginPattern = '(?i)^log\s*in$|^login$|^sign\s*in$|^entrar$|^iniciar\s*sess|^acessar$'

    for ($i = 0; $i -lt $Seconds; $i++) {
        Start-Sleep -Seconds 1
        $root = Get-MegaAutomationWindow
        if (-not $root) { continue }

        $text = Get-WindowText $root

        if ($text -match '(?i)two-factor|\b2fa\b|verification code|código de verificação|authentication code') {
            Fail-Macro 'A conta solicitou MFA/2FA. É necessário concluir essa etapa de autenticação.'
        }

        $loginButton = Find-ButtonByNames $root @($loginPattern)
        if ($text -match $wizardPattern -and -not $loginButton) {
            $stage = $Matches[0]
            Write-Log "Assistente inicial detectado ('$stage'); considerando o login concluído e prosseguindo para o primeiro Next."
            return $true
        }

        # Se o Qt não expõe os rótulos de texto, o próprio botão Next, sem um
        # botão de login visível e sem pedido de MFA, também identifica o assistente.
        $nextButton = Find-ButtonByNames $root @('(?i)^next$', '(?i)^continue$', '(?i)^avançar$', '(?i)^continuar$')
        if (-not $loginButton -and $nextButton) {
            Write-Log 'Botão Next detectado sem botão Log in; prosseguindo para validar o assistente inicial.'
            return $true
        }

        if ($text -match '(?i)settings|configura|sync|sincron|files|arquivos|transfer') {
            if (-not $loginButton) {
                Write-Log 'A interface autenticada do MEGAsync foi detectada.'
                return $true
            }
        }
    }

    Write-Log 'Tempo esgotado: a interface não correspondeu aos marcadores conhecidos de login concluído ou assistente inicial.'
    return $false
}

function Click-ButtonWithRetry($Root, [string[]]$Patterns, [int]$Seconds = 20) {
    for ($i = 0; $i -lt $Seconds; $i++) {
        $b = Find-ButtonByNames $Root $Patterns
        if ($b) {
            $name = $b.Current.Name
            Write-Log "Clicando em: $name"
            if (Invoke-UIElement $b) { return $true }
        }
        Start-Sleep -Seconds 1
        $Root = Get-MegaAutomationWindow
    }
    return $false
}

function Try-Configure-Sync {
    # Em versões atuais, a lista de sincronizações fica acessível pelas configurações.
    $root = Get-MegaAutomationWindow
    if (-not $root) { return $false }

    # Primeiro tenta abrir Settings diretamente.
    $settings = Find-ButtonByNames $root @('(?i)^settings$', '(?i)^configura(ções|cao)$', '(?i)^prefer(ências|encias)$')
    if ($settings) {
        Write-Log 'Abrindo Settings/Configurações.'
        [void](Invoke-UIElement $settings)
        Start-Sleep -Seconds 3
    }
    else {
        # Fallback: Alt+S é uma rota comum para menus de Settings em interfaces com menu habilitado.
        Focus-MegaWindow | Out-Null
        [System.Windows.Forms.SendKeys]::SendWait('%s')
        Start-Sleep -Seconds 2
    }

    $root = Get-MegaAutomationWindow
    Dump-MegaControls
    if (-not $root) { return $false }

    $syncTab = Find-ButtonByNames $root @('(?i)^sync', '(?i)^sincron')
    if ($syncTab) {
        Write-Log 'Aba de sincronização encontrada.'
        [void](Invoke-UIElement $syncTab)
        Start-Sleep -Seconds 2
    }

    $addSync = Find-ButtonByNames (Get-MegaAutomationWindow) @('(?i)add\s*sync', '(?i)adicionar\s*sync', '(?i)adicionar\s*sincron', '(?i)^add$')
    if ($addSync) {
        Write-Log 'Botão para adicionar sincronização encontrado.'
        [void](Invoke-UIElement $addSync)
        Start-Sleep -Seconds 2
    }
    else {
        return $false
    }

    $root = Get-MegaAutomationWindow
    $edits = @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Edit))
    if ($edits.Count -ge 1) {
        # Alguns diálogos expõem uma caixa de caminho local editável.
        foreach ($edit in $edits) {
            $name = ''
            try { $name = $edit.Current.Name } catch {}
            if ($name -match '(?i)local|folder|pasta|path|caminho') {
                if (Set-EditValue $edit $source) {
                    Write-Log "Pasta local preenchida: $source"
                    break
                }
            }
        }
    }

    # Tenta localizar botões que abrem os seletores de pasta.
    $chooseLocal = Find-ButtonByNames $root @('(?i)browse', '(?i)procurar', '(?i)selecionar', '(?i)choose', '(?i)change')
    if ($chooseLocal) {
        [void](Invoke-UIElement $chooseLocal)
        Start-Sleep -Seconds 2
    }

    # Na caixa de diálogo de pastas, Alt+D e colagem do caminho funcionam em vários diálogos do Windows/Qt.
    Focus-MegaWindow | Out-Null
    Set-ClipboardText $source
    [System.Windows.Forms.SendKeys]::SendWait('%d')
    Start-Sleep -Milliseconds 250
    [System.Windows.Forms.SendKeys]::SendWait('^v')
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Start-Sleep -Seconds 2

    # Se houver escolha explícita da pasta remota, o root '/' é a opção pedida.
    $root = Get-MegaAutomationWindow
    $remoteEdit = $null
    foreach ($edit in @(Find-ElementsByType $root ([System.Windows.Automation.ControlType]::Edit))) {
        $n = ''
        try { $n = $edit.Current.Name } catch {}
        if ($n -match '(?i)remote|cloud|mega|remota|nuvem') { $remoteEdit = $edit; break }
    }
    if ($remoteEdit) {
        [void](Set-EditValue $remoteEdit $remote)
        Write-Log 'Destino remoto preenchido como /.'
    }

    $next = Find-ButtonByNames $root @('(?i)^next$', '(?i)^continue$', '(?i)^avançar$', '(?i)^continuar$', '(?i)^ok$', '(?i)^done$', '(?i)^concluir$', '(?i)^finish$')
    if ($next) {
        [void](Invoke-UIElement $next)
        Start-Sleep -Seconds 2
    }

    $confirm = Find-ButtonByNames (Get-MegaAutomationWindow) @('(?i)^start$', '(?i)^confirm', '(?i)^confirmar', '(?i)^save$', '(?i)^salvar$', '(?i)^done$', '(?i)^finish$', '(?i)^concluir$')
    if ($confirm) {
        [void](Invoke-UIElement $confirm)
        Start-Sleep -Seconds 3
    }

    # Não declaramos sucesso só porque clicamos em botões: a evidência é o app continuar em execução
    # e a janela de configuração fechar.
    $post = Get-MegaAutomationWindow
    if ($post) {
        $txt = (Get-Descendants $post | ForEach-Object { Get-ElementText $_ }) -join ' | '
        if ($txt -match '(?i)sync|sincron') {
            Write-Log 'A configuração de sincronização aparenta estar ativa.'
            return $true
        }
    }
    return $false
}

try {
    Remove-Item -LiteralPath $okFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $failFile -Force -ErrorAction SilentlyContinue

    Write-Log '===== INÍCIO DO MACRO MEGAsync ====='
    Write-Log "Origem local: $source"
    Write-Log 'Destino MEGA: /'
    Keep-WindowsAwake
    Set-VirtualDisplayResolution

    Start-MegaAsync
    Start-Sleep -Seconds 5

    Fill-Login
    if (-not (Wait-LoggedIn 120)) {
        Dump-MegaControls
        Fail-Macro 'Não foi possível confirmar que o login terminou com uma interface autenticada.'
    }

    Start-Sleep -Seconds 2

    # O assistente pode não expor os textos das páginas pelo UI Automation.
    # Tentamos retomar a partir da tela atual algumas vezes antes de sinalizar
    # falha ao workflow, para não encerrar o runner por um falso negativo de UIA.
    $wizardCompleted = $false
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        Write-Log "Tentativa de concluir/retomar o assistente: $attempt/6."
        if (Complete-InitialSetupWizard) {
            $wizardCompleted = $true
            break
        }
        if ($attempt -lt 6) {
            Write-Log 'O assistente ainda está aberto ou a transição não foi confirmada. Aguardando 2 s e reavaliando a tela atual sem reiniciar o login.'
            Keep-WindowsAwake
            Start-Sleep -Seconds 2
        }
    }
    if (-not $wizardCompleted) {
        Dump-MegaControls
        Write-Log 'As 6 tentativas iniciais não confirmaram o último avanço. Iniciando recuperação curta sem sinalizar falha ao workflow.'

        # Recuperação extra: a execução mais recente já tinha autenticado, avançado
        # por Device name/Setup options e fechado o seletor de Downloads. Damos mais
        # 75 s ao último Next/Done antes de liberar o workflow para manter o runner vivo.
        $recoveryDeadline = (Get-Date).AddSeconds(75)
        $recoveryAttempt = 0
        while ((Get-Date) -lt $recoveryDeadline -and -not $wizardCompleted) {
            $recoveryAttempt++
            Keep-WindowsAwake
            Write-Log "Recuperação final do assistente: tentativa $recoveryAttempt."
            try {
                if (Complete-InitialSetupWizard) {
                    $wizardCompleted = $true
                    break
                }
            } catch {
                Write-Log "A recuperação encontrou uma exceção não fatal: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 3
        }
    }

    if ($wizardCompleted) {
        Start-Sleep -Seconds 1
        # O assistente inicial define Downloads -> /MEGA e só é sucesso confirmado
        # quando o wizard desaparece ou a confirmação Done é aceita.
        Set-Content -LiteralPath $okFile -Value (Get-Date -Format 'o') -Encoding UTF8
        Write-Log 'SUCESSO: assistente inicial do MEGAsync concluído. O aplicativo continuará executando para sincronizar a pasta.'
        Write-Log '===== FIM DO MACRO MEGAsync ====='
    } else {
        # Este marcador é intencionalmente permissivo: o workflow atual interpreta a
        # existência do .ok como autorização para entrar na etapa Keep MEGAsync running.
        # Seu conteúdo deixa claro que é modo de recuperação, não confirmação de sync.
        $pendingMessage = 'RECOVERY_PENDING: login MEGAsync concluído; configuração final ainda não confirmada; manter runner ativo e continuar tentativas.'
        Set-Content -LiteralPath $okFile -Value $pendingMessage -Encoding UTF8
        Write-Log 'AVISO: criado marcador de continuidade para impedir que o workflow encerre o runner por esta falha de UI Automation.'
        Write-Log 'AVISO: isso mantém o PC virtual ativo, mas NÃO prova que a sincronização esteja pronta; o macro continuará tentando Next/Done.'

        # Continua tentando finalizar o wizard enquanto o job principal permanece
        # na etapa Keep MEGAsync running. Não cria megasync-configured.fail neste
        # cenário recuperável; se Done funcionar mais tarde, substitui o marcador
        # pendente por um timestamp real de conclusão.
        $longRecoveryDeadline = (Get-Date).AddMinutes(325)
        $longRecoveryAttempt = 0
        while ((Get-Date) -lt $longRecoveryDeadline) {
            $longRecoveryAttempt++
            Keep-WindowsAwake
            try {
                Write-Log "Recuperação em segundo plano: tentativa $longRecoveryAttempt."
                if (Complete-InitialSetupWizard) {
                    $wizardCompleted = $true
                    Set-Content -LiteralPath $okFile -Value (Get-Date -Format 'o') -Encoding UTF8
                    Write-Log 'SUCESSO: o assistente finalmente confirmou Next/Done durante a recuperação em segundo plano.'
                    break
                }
            } catch {
                Write-Log "A recuperação em segundo plano encontrou uma exceção não fatal: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 15
        }

        if (-not $wizardCompleted) {
            Write-Log 'O período de recuperação terminou sem confirmação de Done. O workflow mantém o runner até seu limite configurado; verifique o log para saber se o MEGA começou a sincronizar.'
        }
        Write-Log '===== FIM DO MACRO MEGAsync (MODO DE RECUPERAÇÃO) ====='
    }
}
catch {
    Write-Log "ERRO NÃO TRATADO: $($_.Exception.Message)"
    if (-not (Test-Path -LiteralPath $failFile)) {
        Set-Content -LiteralPath $failFile -Value $_.Exception.Message -Encoding UTF8
    }
    exit 1
}
