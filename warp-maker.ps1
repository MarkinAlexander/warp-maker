# ============================================================================
#  WARP-MAKER - WARP configs made easy (warpscout + AmneziaWG)
#  Интерактивный помощник: аккаунты WARP, скан эндпоинтов, готовые
#  AmneziaWG-конфиги с максимальной обфускацией, установка AmneziaWG
#  и подключение туннеля одной кнопкой.
#
#  Запуск:  warp-maker.bat  (или)  powershell -File warp-maker.ps1 [-Action ...]
#  Требования: Windows 10+, PowerShell 5.1
# ============================================================================
param(
    [string]$Action,          # status|scout|awg|person|family|account|findjunk|connect|disconnect|trace
    [string]$Name,            # имя человека/профиля (можно кириллицей)
    [string]$OutDir,          # куда писать конфиги
    [string]$Account,         # путь к файлу аккаунта
    [string]$Conf,            # путь к .conf для connect
    [string]$Tunnel,          # имя туннеля для disconnect
    [switch]$Fresh,           # принудительно новый аккаунт / перев download
    [switch]$Yes              # не задавать вопросов, брать значения по умолчанию
)

# Версия warp-maker. Меняется вместе с тегом v<версия> в репозитории:
# CI сверяет тег с этой строкой и не соберёт релиз при несовпадении.
$ScriptVersion = '0.1.0'

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}
$ProgressPreference = 'SilentlyContinue'

# ------------------------------- пути ---------------------------------------
$ScriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$ScoutExe     = Join-Path $ScriptDir 'warpscout.exe'
$AccountsDir  = Join-Path $ScriptDir 'accounts'
$ReportsDir   = Join-Path $ScriptDir 'reports'
$ConfigsDir   = Join-Path $ScriptDir 'configs'
$DlDir        = Join-Path $ScriptDir '_dl'
$SettingsFile = Join-Path $ScriptDir 'warp-maker-settings.json'
$AWGExe       = Join-Path $env:ProgramFiles 'AmneziaWG\amneziawg.exe'
$GHScoutApi   = 'https://api.github.com/repos/vernette/warpscout'
$GHAWGApi     = 'https://api.github.com/repos/amnezia-vpn/amneziawg-windows-client'

# ------------------------- общие помощники ----------------------------------
function Write-Step { param($m) Write-Host "`n==> $m" -ForegroundColor Cyan }
function Write-Ok   { param($m) Write-Host "  [OK] $m" -ForegroundColor Green }
function Write-W2   { param($m) Write-Host "  [!!] $m" -ForegroundColor Yellow }
function Write-Err2 { param($m) Write-Host "  [XX] $m" -ForegroundColor Red }

function Pause-Enter {
    if (-not $Yes) { Write-Host ''; Read-Host 'Нажмите Enter, чтобы продолжить' | Out-Null }
}

function Read-Choice {
    param([string]$Prompt, [string]$Default)
    $v = Read-Host $Prompt
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $true)
    if ($Yes) { return $Default }
    $suffix = if ($Default) { '[Y/n]' } else { '[y/N]' }
    $v = Read-Host "$Prompt $suffix"
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    if ($v.Trim() -eq '0') { return $false }   # 0 = нет/отмена
    return ($v -match '^(y|yes|д|да|1)$')
}

function Ensure-Dir {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

# Относительный путь -> абсолютный (абсолютный возвращается как есть).
function Resolve-LocalPath {
    param([string]$Path)
    if ([IO.Path]::IsPathRooted($Path)) { return [IO.Path]::GetFullPath($Path) }
    return [IO.Path]::GetFullPath((Join-Path $ScriptDir $Path))
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Запуск процесса с запросом прав администратора (UAC), ждём завершения.
function Invoke-Elevated {
    param([string]$FilePath, [string[]]$ArgumentList)
    $quoted = $ArgumentList | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }
    $p = Start-Process -FilePath $FilePath -ArgumentList ($quoted -join ' ') `
            -Verb RunAs -Wait -PassThru
    return $p.ExitCode
}

# Запуск внешней программы с захватом вывода. Своё $ErrorActionPreference:
# перенаправленный stderr native-программ при Stop-режиме роняет скрипт.
function Invoke-Native {
    param([string]$FilePath, [string[]]$ArgumentList)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & $FilePath @ArgumentList 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    # ErrorRecord'ы от stderr печатались бы с префиксом RemoteException - превращаем в чистые строки
    $clean = @($lines | ForEach-Object {
        if ($_ -is [Management.Automation.ErrorRecord]) {
            $t = $_.ToString()
            if ($t -like 'System.Management.Automation.RemoteException *') { $t.Substring(45) } else { $t }
        } else { "$_" }
    })
    return [pscustomobject]@{ ExitCode = $code; Lines = $clean }
}

# ----------------------- настройки (JSON на диске) ---------------------------
$script:Settings = $null

function Get-Settings {
    if ($script:Settings) { return $script:Settings }
    $def = [ordered]@{
        obf_level     = 'max'      # max | high | std  (уровень обфускации)
        i1_profile    = 'auto'     # auto | quic | dns | sip | stun | random
        exclude_nodes = 'DME'      # ноды, которые выбрасываем из скана
        countries     = ''         # оставить только эти страны, напр. 'DE,NL'
        mtu           = 1280
        dns           = ''         # пусто = 1.1.1.1, 1.0.0.1
        sample        = 0          # адресов на подсеть (0 = как в warpscout)
        outdir        = $ConfigsDir
        best_endpoint = ''         # найденный в прошлый раз лучший эндпоинт
        junk          = $null      # фикс. параметры мусора от find-junk
        i1_raw        = ''         # сырой пакет I1 от find-junk
    }
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $loaded = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
            # снимок ключей: менять словарь во время его перечисления нельзя
            foreach ($k in @($def.Keys)) {
                if ($loaded.PSObject.Properties[$k] -and $null -ne $loaded.$k) { $def[$k] = $loaded.$k }
            }
        } catch { Write-W2 "Не удалось прочитать настройки ($($_.Exception.Message)), использую значения по умолчанию" }
    }
    $script:Settings = $def
    return $script:Settings
}

function Save-Settings {
    $json = $script:Settings | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($SettingsFile, $json, (New-Object Text.UTF8Encoding($false)))
}

function Get-Proto {
    $s = Get-Settings
    switch ("$($s.obf_level)") {
        'max'   { return 'awg31' }
        'high'  { return 'awg' }
        'std'   { return 'awg' }
        default { return 'awg' }
    }
}

# Порядок профилей первого пакета I1 для автоперебора.
function Get-I1Chain {
    $s = Get-Settings
    if ("$($s.i1_profile)" -ne 'auto') { return @("$($s.i1_profile)") }
    return @('quic', 'dns', 'stun', 'sip', 'random')
}

# -------------------- транслитерация и безопасные имена ----------------------
$script:TranslitMap = $null
function Get-TranslitMap {
    if ($script:TranslitMap) { return $script:TranslitMap }
    $pairs = @{
        'а'='a';'б'='b';'в'='v';'г'='g';'д'='d';'е'='e';'ё'='yo';'ж'='zh';'з'='z';
        'и'='i';'й'='y';'к'='k';'л'='l';'м'='m';'н'='n';'о'='o';'п'='p';'р'='r';
        'с'='s';'т'='t';'у'='u';'ф'='f';'х'='kh';'ц'='ts';'ч'='ch';'ш'='sh';
        'щ'='shch';'ъ'='';'ы'='y';'ь'='';'э'='e';'ю'='yu';'я'='ya';
        'і'='i';'ї'='yi';'є'='ie';'ў'='u';'ґ'='g'
    }
    # словарь строго регистрозависимый: 'ж' и 'Ж' - разные ключи
    $map = New-Object 'System.Collections.Generic.Dictionary[string,string]'
    foreach ($k in $pairs.Keys) {
        $map[$k] = $pairs[$k]
        if ($pairs[$k]) {
            $up = $k.ToUpperInvariant()
            $map[$up] = $pairs[$k].Substring(0, 1).ToUpperInvariant() + $pairs[$k].Substring(1)
        }
    }
    $script:TranslitMap = $map
    return $map
}

function ConvertTo-Latin {
    param([string]$Text)
    $map = Get-TranslitMap
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $s = [string]$ch
        if ($map.ContainsKey($s)) { [void]$sb.Append($map[$s]) } else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

$script:ReservedNames = @('CON','PRN','AUX','NUL',
    'COM1','COM2','COM3','COM4','COM5','COM6','COM7','COM8','COM9',
    'LPT1','LPT2','LPT3','LPT4','LPT5','LPT6','LPT7','LPT8','LPT9')

# Имя туннеля в AmneziaWG обязано подходить под ^[a-zA-Z0-9_=+.-]{1,32}$,
# иначе клиент откажется создавать сервис. Кириллицу превращаем в латиницу.
function Get-SafeTunnelName {
    param([string]$DisplayName)
    $n = ConvertTo-Latin $DisplayName
    $n = $n -replace '[^a-zA-Z0-9_=+.\-]', '-'
    $n = $n -replace '-{2,}', '-'
    $n = $n.Trim('-_.')
    if ($n.Length -gt 32) { $n = $n.Substring(0, 32).Trim('-_.') }
    if ($script:ReservedNames -contains $n.ToUpper()) { $n = 'warp-' + $n }
    if ($n.Length -eq 0) { $n = 'warp-' + (Get-Date -Format 'yyyyMMdd-HHmmss') }
    return $n
}

function Get-ConfEndpoint {
    param([string]$ConfPath)
    try {
        $m = Select-String -LiteralPath $ConfPath -Pattern '^Endpoint = (.+)$'
        if ($m) { return $m.Matches[0].Groups[1].Value.Trim() }
    } catch {}
    return ''
}

# ----------------------------- warpscout -------------------------------------
function Get-ScoutVersion {
    if (-not (Test-Path -LiteralPath $ScoutExe)) { return $null }
    $r = Invoke-Native -FilePath $ScoutExe -ArgumentList @('version')
    if ($r.Lines.Count -gt 0) { return ("$($r.Lines[0])").Trim() }
    return '?'
}

function Get-GitRelease {
    param([string]$ApiBase)
    return Invoke-RestMethod -Uri "$ApiBase/releases/latest" -Headers @{ 'User-Agent' = 'warp-maker' } -TimeoutSec 30
}

# Скачать свежий warpscout для Windows, проверить sha256, распаковать.
function Update-Warpscout {
    [cmdletbinding()]
    param([switch]$Force)
    Write-Step 'Проверяю свежую версию warpscout на GitHub'
    $rel = Get-GitRelease $GHScoutApi
    $tag = $rel.tag_name -replace '^v', ''
    $asset = $rel.assets | Where-Object { $_.name -match '^warpscout_.+_windows_amd64\.zip$' } | Select-Object -First 1
    if (-not $asset) { throw 'В релизе не найден архив для windows_amd64' }

    $cur = Get-ScoutVersion
    if (-not $Force -and $cur -eq $tag) {
        Write-Ok "warpscout уже свежий: $cur"
        return
    }
    if ($cur) { Write-Host "  установлен: $cur, в релизе: $tag" }

    Ensure-Dir $DlDir
    $zip = Join-Path $DlDir $asset.name
    Write-Step "Скачиваю $($asset.name)"
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing -TimeoutSec 300

    # проверка целостности: GitHub отдаёт sha256 прямо в API
    if ($asset.digest -and $asset.digest -like 'sha256:*') {
        $want = $asset.digest.Substring(7).ToLowerInvariant()
        $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $want) { Remove-Item -LiteralPath $zip -Force; throw "SHA256 не совпал! ожидалось $want, получено $got" }
        Write-Ok "SHA256 проверен: $got"
    } else {
        Write-W2 'GitHub не отдал sha256 - проверка целостности пропущена'
    }

    $ex = Join-Path $DlDir ('extract-' + $tag)
    if (Test-Path -LiteralPath $ex) { Remove-Item -LiteralPath $ex -Recurse -Force }
    Expand-Archive -LiteralPath $zip -DestinationPath $ex -Force
    $exe = Get-ChildItem -LiteralPath $ex -Filter 'warpscout.exe' -Recurse | Select-Object -First 1
    if (-not $exe) { throw 'В архиве не найден warpscout.exe' }
    Copy-Item -LiteralPath $exe.FullName -Destination $ScoutExe -Force
    Unblock-File -LiteralPath $ScoutExe
    Remove-Item -LiteralPath $DlDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Ok ("warpscout обновлён: " + (Get-ScoutVersion))
}

function Ensure-Scout {
    if (Test-Path -LiteralPath $ScoutExe) { return $true }
    Write-W2 'warpscout.exe не найден рядом со скриптом'
    if (-not (Read-YesNo 'Скачать свежий warpscout с GitHub автоматически?' $true)) { return $false }
    try { Update-Warpscout -Force; return $true }
    catch { Write-Err2 $_.Exception.Message; return $false }
}

# ---------------------------- AmneziaWG --------------------------------------
function Get-AWGStatus {
    $tunnels = @()
    foreach ($t in @(Get-Service -Name 'AmneziaWGTunnel$*' -ErrorAction SilentlyContinue)) {
        $tunnels += ,@(($t.Name -replace '^AmneziaWGTunnel\$', ''), "$($t.Status)")
    }
    $mgr = Get-Service -Name 'AmneziaWGManager' -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        installed = (Test-Path -LiteralPath $AWGExe)
        exe       = $AWGExe
        version   = $(if (Test-Path -LiteralPath $AWGExe) { (Get-Item -LiteralPath $AWGExe).VersionInfo.ProductVersion } else { '' })
        manager   = $(if ($mgr) { "$($mgr.Status)" } else { 'нет' })
        tunnels   = $tunnels
    }
}

function Show-AWGStatus {
    $st = Get-AWGStatus
    if ($st.installed) {
        Write-Ok ("AmneziaWG клиент: установлен, версия $($st.version) ($AWGExe)")
    } else {
        Write-W2 'AmneziaWG клиент: НЕ установлен (меню 3 - установить)'
    }
    $ui = Get-AWGUiProcess
    Write-Host ("     менеджер-сервис: " + $(if ($st.manager -eq 'нет') { 'не установлен' } else { $st.manager }) +
                ", иконка/окно (UI): " + $(if ($ui) { 'запущен' } else { 'НЕ запущен (меню 12 - показать)' }))
    if ($st.tunnels.Count -gt 0) {
        foreach ($t in $st.tunnels) { Write-Host ("     туннель '" + $t[0] + "': " + $t[1]) }
    } else {
        Write-Host '     активных туннелей нет'
    }
}

# UI-процесс AmneziaWG (иконка в трее) живёт в сессии пользователя,
# в отличие от сервисных процессов в сессии 0.
function Get-AWGUiProcess {
    $mySession = (Get-Process -Id $PID).SessionId
    @(Get-Process -Name 'amneziawg' -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $mySession }) | Select-Object -First 1
}

# Показать иконку/окно AmneziaWG. Иконку в трей ставит сам менеджер-сервис:
# при старте он запускает UI во все сессии администраторов. Если UI-процесса
# нет - перезапускаем менеджер-сервис (туннели это не трогает, VPN остаётся
# включённым), после чего иконка появляется без перелогина.
function Show-AWGWindow {
    $proc = Get-AWGUiProcess
    if ($proc) {
        Write-Ok 'UI-процесс AmneziaWG уже запущен - поднимаю окно'
        Start-Process -FilePath $AWGExe | Out-Null   # без аргументов: клиент сам покажет окно существующего UI, без UAC
        Write-Host '  Если иконки в трее не видно - она в скрытых значках: нажмите "^" возле часов и перетащите иконку AmneziaWG на панель.'
        return $true
    }
    $mgr = Get-Service -Name 'AmneziaWGManager' -ErrorAction SilentlyContinue
    if (-not $mgr) {
        Write-W2 'Менеджер-сервис AmneziaWG не установлен - он нужен для иконки в трее.'
        if (-not (Read-YesNo 'Установить менеджер-сервис сейчас?' $true)) { return $false }
        if (-not (Test-Admin)) { Write-Step 'Windows запросит права администратора' }
        $code = Invoke-Elevated $AWGExe @('/installmanagerservice')
        if ($code -ne 0) { Write-Err2 "Не удалось установить менеджер-сервис (код $code)"; return $false }
    } else {
        Write-Step 'Перезапускаю менеджер-сервис - он сам запустит иконку в вашей сессии (Windows запросит права администратора)'
        Write-Host '  Это не выключит VPN: туннель - отдельный сервис.'
        $code = Invoke-Elevated 'powershell.exe' @('-NoProfile', '-Command', 'Restart-Service -Name AmneziaWGManager -Force')
        if ($code -ne 0) { Write-Err2 "Не удалось перезапустить менеджер-сервис (код $code)"; return $false }
    }
    Start-Sleep -Seconds 4
    if (Get-AWGUiProcess) {
        Write-Ok 'Готово: иконка AmneziaWG запущена в трее.'
        Write-Host '  Не видите её? Нажмите "^" возле часов (скрытые значки) и перетащите иконку на видимую панель.'
        return $true
    }
    Write-W2 'Иконка не появилась автоматически.'
    Write-Host '  Выйдите из системы и войдите снова (или перезагрузитесь): при входе менеджер сам запустит иконку.'
    Write-Host '  До тех пор VPN управляется этим скриптом: меню 9 - включить, меню 10 - выключить.'
    return $false
}

# Тихая установка MSI-пакета AmneziaWG (запросит права администратора).
function Install-AmneziaWG {
    Write-Step 'Проверяю свежую версию AmneziaWG на GitHub'
    $rel = Get-GitRelease $GHAWGApi
    $tag = $rel.tag_name
    $tv = $null
    if (-not [version]::TryParse(($tag -replace '^v', ''), [ref]$tv) -or $tv -lt [version]'3.1.0') {
        Write-W2 "Свежий релиз ($tag) без поддержки AWG 3.1 - беру проверенный 3.1.0"
        $rel = Invoke-RestMethod -Uri "$GHAWGApi/releases/tags/3.1.0" -Headers @{ 'User-Agent' = 'warp-maker' } -TimeoutSec 30
        $tag = '3.1.0'
    }

    $arch = switch ($env:PROCESSOR_ARCHITECTURE) {
        'ARM64' { 'arm64' }
        'x86'   { 'x86' }
        default { 'amd64' }
    }
    $asset = $rel.assets | Where-Object { $_.name -match "^amneziawg-$arch-[\d\.]+\.msi$" } | Select-Object -First 1
    if (-not $asset) { throw "В релизе $tag не найден MSI для архитектуры $arch" }

    $st = Get-AWGStatus
    if ($st.installed) {
        Write-Host "  установлен: версия $($st.version); в релизе: $tag"
        if (-not (Read-YesNo 'Скачать и установить поверх?' $true)) { return }
    } else {
        Write-Host "  будет установлен AmneziaWG $tag ($arch)"
        if (-not (Read-YesNo 'Продолжить установку?' $true)) { return }
    }

    Ensure-Dir $DlDir
    $msi = Join-Path $DlDir $asset.name
    Write-Step "Скачиваю $($asset.name)"
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $msi -UseBasicParsing -TimeoutSec 300

    if ($asset.digest -and $asset.digest -like 'sha256:*') {
        $want = $asset.digest.Substring(7).ToLowerInvariant()
        $got = (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $want) { Remove-Item -LiteralPath $msi -Force; throw "SHA256 MSI не совпал: $got" }
        Write-Ok "SHA256 проверен: $got"
    }

    Write-Step 'Устанавливаю (Windows запросит права администратора)'
    $code = Invoke-Elevated 'msiexec.exe' @('/i', $msi, '/qn', '/norestart', 'DO_NOT_LAUNCH=1')
    if ($code -ne 0) { throw "msiexec завершился с кодом $code" }
    Remove-Item -LiteralPath $DlDir -Recurse -Force -ErrorAction SilentlyContinue

    $st = Get-AWGStatus
    if ($st.installed) { Write-Ok "AmneziaWG $($st.version) установлен" }
    else { throw 'Установка не завершилась: amneziawg.exe не найден в Program Files' }

    if (-not $Yes -and (Read-YesNo 'Запустить менеджер-сервис (иконка в трее для управления VPN)?' $true)) {
        $code = Invoke-Elevated $AWGExe @('/installmanagerservice')
        if ($code -eq 0) { Write-Ok 'Менеджер-сервис запущен' }
        else { Write-W2 "Менеджер-сервис не запустился (код $code) - не критично" }
    }
}

function Assert-AWGInstalled {
    if ((Get-AWGStatus).installed) { return $true }
    Write-W2 'Клиент AmneziaWG не установлен - без него конфиг не подключить'
    if (Read-YesNo 'Скачать и установить автоматически?' $true) {
        Install-AmneziaWG
        return (Get-AWGStatus).installed
    }
    return $false
}

# ------------------------------ туннели --------------------------------------
function Get-TunnelList {
    $out = @()
    foreach ($t in @(Get-Service -Name 'AmneziaWGTunnel$*' -ErrorAction SilentlyContinue)) {
        $out += ,@(($t.Name -replace '^AmneziaWGTunnel\$', ''), "$($t.Status)")
    }
    return ,$out
}

# Перед сканом/регистрацией активный туннель мешает: он перехватывает трафик.
function Warn-ActiveTunnels {
    $tun = Get-TunnelList
    $running = @($tun | Where-Object { $_[1] -eq 'Running' })
    if ($running.Count -eq 0) { return }
    Write-W2 ('Сейчас активен VPN-туннель: ' + (($running | ForEach-Object { $_[0] }) -join ', '))
    Write-Host '  Скан и регистрация при активном туннеле дают неверный результат.'
    if (Read-YesNo 'Отключить туннель сейчас?' $true) { Stop-Tunnels $running }
    else { Write-W2 'Продолжаю с активным туннелем - результат может быть неверным.' }
}

function Stop-Tunnels {
    param([object[]]$List)
    if ($List.Count -eq 0) { Write-W2 'Нет туннелей для отключения'; return }
    if (-not (Test-Admin)) { Write-Step 'Отключаю туннель (Windows запросит права администратора)' }
    foreach ($t in $List) {
        $code = Invoke-Elevated $AWGExe @('/uninstalltunnelservice', $t[0])
        if ($code -eq 0) { Write-Ok ("Туннель '" + $t[0] + "' отключён") }
        else { Write-W2 ("Не удалось отключить '" + $t[0] + "' (код $code)") }
    }
    Start-Sleep -Seconds 2
}

function Invoke-WarpTrace {
    try {
        $r = Invoke-WebRequest -Uri 'https://www.cloudflare.com/cdn-cgi/trace' -UseBasicParsing -TimeoutSec 15
        $kv = @{}
        foreach ($line in ($r.Content -split "`n")) {
            $p = $line -split '=', 2
            if ($p.Count -eq 2) { $kv[$p[0]] = $p[1].Trim() }
        }
        return $kv
    } catch { return $null }
}

function Show-Trace {
    Write-Step 'Проверяю, через что сейчас выходит трафик (cloudflare trace)'
    $kv = Invoke-WarpTrace
    if (-not $kv) { Write-Err2 'Нет ответа от cloudflare - проверьте интернет'; return $null }
    $warp = $kv['warp']; $loc = $kv['loc']; $ip = $kv['ip']
    if ($warp -eq 'on' -or $warp -eq '+') {
        Write-Ok ("WARP активен, выход: " + $loc + ", внешний IP: " + $ip)
    } else {
        Write-Host ("  WARP не активен (warp=" + $warp + "), страна: " + $loc + ", IP: " + $ip)
    }
    return $kv
}

# Elevated-помощник для импорта/подключения (см. _wm-awg.ps1 рядом со скриптом).
$script:AWGHelper = Join-Path $ScriptDir '_wm-awg.ps1'

# Добавить конфиги в хранилище AmneziaWG, чтобы они появились в окне клиента
# (в списке у часов). Без включения VPN - включать можно одним кликом в трее.
function Add-ConfigsToAmneziaWG {
    param([string[]]$ConfPaths)
    if ($ConfPaths.Count -eq 0) { return $false }
    if (-not ((Get-AWGStatus).installed)) { Write-W2 'AmneziaWG не установлен'; return $false }
    Write-Step 'Добавляю конфиги в окно AmneziaWG (Windows запросит права администратора)'
    $code = Invoke-Elevated 'powershell.exe' (
        @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:AWGHelper,
          '-Mode', 'import', '-AWGExe', $AWGExe, '-Paths') + $ConfPaths)
    if ($code -ne 0) { Write-Err2 "Импорт не удался (код $code)"; return $false }
    Write-Ok ("Конфигов в списке AmneziaWG: $($ConfPaths.Count) - откройте окно: меню 11")
    return $true
}

# Подключить конфиг: импорт в окно AmneziaWG + сервис туннеля + проверка выхода.
function Connect-Config {
    param([string]$ConfPath)
    if (-not (Assert-AWGInstalled)) { return $false }
    $conf = Get-Item -LiteralPath $ConfPath -ErrorAction Stop
    $name = [IO.Path]::GetFileNameWithoutExtension($conf.FullName)
    if ($name -notmatch '^[a-zA-Z0-9_=+.\-]{1,32}$') {
        Write-Err2 "Имя файла '$name.conf' не подходит для туннеля (латиница/цифры/._=+-, до 32 символов)."
        Write-Host '  Переименуйте файл или создайте конфиг заново через warp-maker.'
        return $false
    }

    $tun = Get-TunnelList
    $running = @($tun | Where-Object { $_[1] -eq 'Running' })
    if ($running.Count -gt 0) {
        Write-W2 ('Активен другой туннель: ' + (($running | ForEach-Object { $_[0] }) -join ', '))
        if (Read-YesNo 'Отключить его перед подключением нового?' $true) { Stop-Tunnels $running }
    }

    $svc = 'AmneziaWGTunnel$' + $name
    $existing = Get-Service -Name $svc -ErrorAction SilentlyContinue
    if ($existing -and $existing.Status -eq 'Running') {
        Write-Ok "Туннель '$name' уже запущен"
    } else {
        Write-Step "Подключаю '$($conf.Name)' (Windows запросит права администратора)"
        Write-Host '  Конфиг заодно появится в списке окна AmneziaWG.'
        $code = Invoke-Elevated 'powershell.exe' (
            @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:AWGHelper,
              '-Mode', 'connect', '-ConfPath', $conf.FullName, '-AWGExe', $AWGExe))
        if ($code -ne 0) { Write-Err2 "Не удалось установить туннель-сервис (код $code)"; return $false }
    }

    $ok = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 2
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($s -and $s.Status -eq 'Running') { $ok = $true; break }
    }
    if (-not $ok) { Write-Err2 "Сервис $svc не поднялся - лог: amneziawg.exe /dumplog"; return $false }
    Write-Ok "Туннель '$name' запущен, проверяю выход..."
    Write-Host '  Рукопожатие WARP и переключение маршрутов могут занять до полуминуты - проверяю с повторами.'

    # сервис уже 'Running', но трафик переключается не мгновенно:
    # ждём появления warp=on в cloudflare trace, а не дёргаем один раз
    $kv = $null
    $attempts = 6
    for ($i = 1; $i -le $attempts; $i++) {
        Start-Sleep -Seconds 5
        $kv = Invoke-WarpTrace
        $state = if ($kv) { "$($kv['warp'])" } else { 'нет ответа' }
        Write-Host ("  проверка выхода $i/$attempts : warp=$state")
        if ($kv -and ($kv['warp'] -eq 'on' -or $kv['warp'] -eq '+')) { break }
        $kv = $null
    }

    if ($kv) {
        Write-Ok ("VPN работает! Интернет через WARP, выход: $($kv['loc']), внешний IP: $($kv['ip'])")
        Write-Host '  Выключить можно в любой момент: меню 10, либо в иконке AmneziaWG у часов (Deactivate).'
        if (-not $Yes -and (Read-YesNo 'Показать окно/иконку AmneziaWG?' $false)) {
            [void](Show-AWGWindow)
        }
        return $true
    }
    Write-W2 'За полминуты WARP-выход не подтвердился.'
    Write-Host '  Сначала проверьте ещё раз через минуту: меню 1 - иногда рукопожатие просто запаздывает.'
    Write-Host '  Если выхода нет и потом - отключите VPN (меню 10) и переделайте конфиг (меню 7).'
    return $false
}

# ----------------------------- аккаунты --------------------------------------
function Get-AccountPath {
    param([string]$SafeName)
    Ensure-Dir $AccountsDir
    return (Join-Path $AccountsDir ($SafeName + '.json'))
}

# Регистрация WARP-аккаунта через warpscout (без админ-прав).
function New-WarpAccount {
    param([string]$SafeName, [string]$DisplayName, [switch]$ForceFresh)
    $acct = Get-AccountPath $SafeName
    $exists = Test-Path -LiteralPath $acct
    if ($exists -and -not $ForceFresh) {
        Write-Host "  Аккаунт уже есть: $acct"
        $mode = if ($Yes) { 'reuse' } else { Read-Choice "Enter = использовать его, 'new' = создать новый аккаунт WARP" 'reuse' }
        if ($mode -match '^(new|н|новый)$') { $ForceFresh = $true }
    }
    if (-not $exists) { Write-Step "Регистрирую WARP-аккаунт для '$DisplayName'" }
    elseif ($ForceFresh) { Write-Step "Создаю НОВЫЙ WARP-аккаунт для '$DisplayName'" }
    else { Write-Step "Проверяю аккаунт '$DisplayName' (ключи обновятся при необходимости)" }

    $regArgs = @('register', '-plain', '-a', $acct)
    if ($ForceFresh) { $regArgs += '-fresh' }
    $r = Invoke-Native -FilePath $ScoutExe -ArgumentList $regArgs
    Write-Host ($r.Lines | Select-Object -Last 2)
    if ($r.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $acct)) {
        throw "Регистрация не удалась (код $($r.ExitCode)). Проверьте интернет или попробуйте позже."
    }
    Write-Ok "Аккаунт готов: $acct"
    return $acct
}

# ------------------------------- скан ----------------------------------------
# Собираем аргументы warpscout scan из настроек.
function Build-ScanArgs {
    param(
        [string]$AccountPath, [string]$ConfPath = '', [string]$ReportPath = '',
        [string]$Target = '', [string]$I1 = '', [switch]$Plain, [switch]$Best
    )
    $s = Get-Settings
    $scanArgs = @('scan', '-p', (Get-Proto), '-P', '-a', $AccountPath)

    if ("$($s.i1_raw)") { $scanArgs += '-i1', "$($s.i1_raw)" }
    elseif ($I1 -and $I1 -ne 'none') { $scanArgs += '-gen-i1', $I1 }
    elseif ($I1 -eq 'none') { $scanArgs += '-i1', 'none' }

    if ($s.junk -and $s.junk.jc) {
        $scanArgs += '-jc', "$($s.junk.jc)", '-jmin', "$($s.junk.jmin)", '-jmax', "$($s.junk.jmax)"
    } elseif ("$($s.obf_level)" -in @('max', 'high')) {
        $scanArgs += '-gen-junk'
    }

    foreach ($n in ("$($s.exclude_nodes)" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) { $scanArgs += '-exclude-node', $n }
    foreach ($c in ("$($s.countries)" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) { $scanArgs += '-country', $c }
    if ($Target) { $scanArgs += '-target', $Target }
    if ([int]$s.mtu -gt 0) { $scanArgs += '-mtu', "$($s.mtu)" }
    if ("$($s.dns)") { $scanArgs += '-dns', "$($s.dns)" }
    if ([int]$s.sample -gt 0) { $scanArgs += '-n', "$($s.sample)" }
    if ($ReportPath) { $scanArgs += '-o', $ReportPath } else { $scanArgs += '-no-report' }
    if ($ConfPath) { $scanArgs += '-conf', $ConfPath }
    if ($Best) { $scanArgs += '-best' }
    if ($Plain) { $scanArgs += '-plain' }
    return $scanArgs
}

function New-ReportPath {
    param([string]$Tag)
    Ensure-Dir $ReportsDir
    return (Join-Path $ReportsDir ($Tag + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt'))
}

# Скан с автоперебором профилей I1, пока не появится конфиг.
# Возвращает $true, если конфиг записан. Проверяем именно наличие файла:
# warpscout может завершиться с кодом 0, не создав конфиг.
function Invoke-ScanForConfig {
    param([string]$AccountPath, [string]$ConfPath, [string]$Target = '', [switch]$Plain, [string]$Tag = 'scan')
    if (-not $Plain) { Warn-ActiveTunnels }
    $chain = Get-I1Chain
    foreach ($i1 in $chain) {
        $label = if ($Target) { "эндпоинт $Target" } else { 'весь пул' }
        Write-Step "Скан ($label, маскировка I1: $i1)... это может занять пару минут"
        # warpscout пишет конфиг только при успехе: убираем старый файл,
        # чтобы не принять оставшийся с прошлого раза за результат этого скана
        if ($ConfPath -and (Test-Path -LiteralPath $ConfPath)) { Remove-Item -LiteralPath $ConfPath -Force }
        $a = Build-ScanArgs -AccountPath $AccountPath -ConfPath $ConfPath -ReportPath (New-ReportPath $Tag) -Target ($Target -replace ':\d+$', '') -I1 $i1 -Plain:$Plain
        if ($Plain) {
            $r = Invoke-Native -FilePath $ScoutExe -ArgumentList $a
            Write-Host ($r.Lines | Select-Object -Last 6)
            $code = $r.ExitCode
        } else {
            & $ScoutExe @a
            $code = $LASTEXITCODE
        }
        if ((Test-Path -LiteralPath $ConfPath) -and (Get-Item -LiteralPath $ConfPath).Length -gt 50) {
            Write-Ok "Конфиг готов: $ConfPath (эндпоинт $(Get-ConfEndpoint $ConfPath))"
            return $true
        }
        Write-W2 "Профиль '$i1' не дал рабочего эндпоинта (код $code)"
        if ($code -eq 2) { Write-Err2 'Похоже, ошибка в аргументах - перебор профилей прекращён'; break }
        if ($i1 -ne $chain[-1]) { Write-Host '  Пробую следующий профиль маскировки...' }
    }
    return $false
}

# Один общий скан всей сети, возвращает лучший эндпоинт ip:port или ''.
function Find-BestEndpoint {
    param([string]$AccountPath)
    Warn-ActiveTunnels
    foreach ($i1 in (Get-I1Chain)) {
        Write-Step "Общий скан сети (маскировка I1: $i1)... это может занять пару минут"
        $a = Build-ScanArgs -AccountPath $AccountPath -ReportPath (New-ReportPath 'family') -I1 $i1 -Plain -Best
        $r = Invoke-Native -FilePath $ScoutExe -ArgumentList $a
        Write-Host ($r.Lines | Select-Object -Last 3)
        $text = $r.Lines | Out-String
        $m = [regex]::Match($text, '\b(\d{1,3}(?:\.\d{1,3}){3}:\d+)\b')
        if ($m.Success) { return $m.Groups[1].Value }
        Write-W2 "Профиль '$i1' не дал результата"
    }
    return ''
}

# ---------------------------- find-junk --------------------------------------
# Автоподбор параметров маскировки для сложных сетей; результат сохраняем.
function Invoke-FindJunk {
    param([string]$AccountPath)
    Warn-ActiveTunnels
    Write-Step 'find-junk: подбираю параметры обхода блокировок (может идти долго)'
    Write-Host '  Программа сама перебирает комбинации. Дождитесь результата или нажмите Ctrl+C, чтобы сохранить лучший найденный.'
    $r = Invoke-Native -FilePath $ScoutExe -ArgumentList @('find-junk', '-plain', '-a', $AccountPath, '-gen-i1', 'random')
    Write-Host ($r.Lines | Select-Object -Last 5)
    $line = $r.Lines | Where-Object { "$_" -match 'warpscout\s+scan' } | Select-Object -Last 1
    if (-not $line) { Write-Err2 'find-junk не напечатал готовую команду - рабочие параметры не найдены'; return $false }
    $line = "$line"

    $s = Get-Settings
    $jc = [regex]::Match($line, '-jc\s+(\d+)')
    $jn = [regex]::Match($line, '-jmin\s+(\d+)')
    $jx = [regex]::Match($line, '-jmax\s+(\d+)')
    if ($jc.Success) {
        $s.junk = [pscustomobject]@{ jc = $jc.Groups[1].Value; jmin = $jn.Groups[1].Value; jmax = $jx.Groups[1].Value }
    }
    $ri1 = [regex]::Match($line, '-i1\s+((?:<[^>]+>)+)')
    $gi1 = [regex]::Match($line, '-gen-i1\s+(\w+)')
    if ($ri1.Success) { $s.i1_raw = $ri1.Groups[1].Value }
    elseif ($gi1.Success) { $s.i1_profile = $gi1.Groups[1].Value; $s.i1_raw = '' }
    Save-Settings
    Write-Ok 'Рабочие параметры найдены и сохранены в настройках'
    Write-Host ("  строка: " + $line.Trim())
    return $true
}

# --------------------------- сценарии ----------------------------------------
# Один человек: имя -> аккаунт -> скан -> конфиг -> (подключить).
function New-PersonFlow {
    param([string]$DisplayName, [string]$Directory, [switch]$NoConnect)
    $safe = Get-SafeTunnelName $DisplayName
    Write-Host ("  имя: '$DisplayName'  ->  файл конфига: '$safe.conf'")

    $s = Get-Settings
    $outdir = $Directory
    if (-not $outdir) {
        $outdir = if ($Yes) { "$($s.outdir)" } else { Read-Choice 'Куда сохранять конфиги (0 - отмена)' "$($s.outdir)" }
        if ("$outdir" -eq '0') { Write-Host '  Отменено.'; return $null }
    }
    $outdir = Resolve-LocalPath $outdir
    Ensure-Dir $outdir
    $s.outdir = $outdir; Save-Settings

    if (-not (Ensure-Scout)) { throw 'Нужен warpscout.exe - скачайте и положите рядом со скриптом' }

    if ($Account) {
        $acctPath = Resolve-LocalPath $Account
        if (-not (Test-Path -LiteralPath $acctPath)) { throw "Файл аккаунта не найден: $acctPath" }
    } else {
        $acctPath = New-WarpAccount -SafeName $safe -DisplayName $DisplayName -ForceFresh:$Fresh
    }

    $confPath = Join-Path $outdir ($safe + '.conf')
    if (Test-Path -LiteralPath $confPath) {
        if (-not (Read-YesNo "Файл '$safe.conf' уже существует - перезаписать новым сканом?" $true)) {
            Write-Host '  Оставляю существующий конфиг.'
            return $confPath
        }
    }

    $made = Invoke-ScanForConfig -AccountPath $acctPath -ConfPath $confPath -Tag $safe
    if (-not $made) {
        Write-W2 'Ни один профиль маскировки не подошёл этой сети.'
        if (Read-YesNo 'Запустить автоподбор параметров (find-junk)? Это может занять время' $true) {
            if (Invoke-FindJunk -AccountPath $acctPath) {
                $made = Invoke-ScanForConfig -AccountPath $acctPath -ConfPath $confPath -Tag $safe
            }
        }
    }
    if (-not $made) { throw 'Конфиг создать не удалось - сеть слишком жёсткая. Подробности в отчётах (папка reports).' }

    Write-Host ''
    Write-Host ("  Конфиг для '$DisplayName': " + $confPath) -ForegroundColor White
    Write-Host '  На телефон: скопируйте этот файл и откройте в приложении AmneziaWG (Android/iOS).'
    if (-not $NoConnect -and -not $Yes) {
        if (Read-YesNo 'Подключить этот VPN сейчас? (конфиг появится и в окне AmneziaWG)' $false) {
            [void](Connect-Config -ConfPath $confPath)
        } elseif (Read-YesNo 'Не включать, но добавить конфиг в список AmneziaWG (включение одним кликом у часов)?' $false) {
            [void](Add-ConfigsToAmneziaWG @($confPath))
        }
    }
    return $confPath
}

# Вся семья за один проход: один большой скан, потом быстрый конфиг каждому.
function Invoke-FamilyFlow {
    $namesRaw = $Name
    if (-not $namesRaw) {
        if ($Yes) { throw 'Для режима -Yes укажите -Name "Имя1,Имя2"' }
        Write-Host '  Перечислите, для кого делать конфиги, через запятую.'
        Write-Host '  Можно по-русски: Мама, Папа, Телефон Жены (0 - отмена)'
        $namesRaw = Read-Host 'Список'
        if ("$namesRaw".Trim() -eq '0') { Write-Host '  Отменено.'; return }
    }
    $names = @($namesRaw -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($names.Count -eq 0) { throw 'Список имён пуст' }

    $s = Get-Settings
    $outdir = $OutDir
    if (-not $outdir) {
        $outdir = if ($Yes) { "$($s.outdir)" } else { Read-Choice 'Куда сохранять конфиги (0 - отмена)' "$($s.outdir)" }
        if ("$outdir" -eq '0') { Write-Host '  Отменено.'; return }
    }
    $outdir = Resolve-LocalPath $outdir
    Ensure-Dir $outdir
    $s.outdir = $outdir; Save-Settings

    if (-not (Ensure-Scout)) { throw 'Нужен warpscout.exe' }
    Write-Host ("  Будет сделано конфигов: $($names.Count) -> $outdir")
    foreach ($n in $names) { Write-Host ("    - '$n'  ->  '$(Get-SafeTunnelName $n).conf'") }
    if (-not $Yes -and -not (Read-YesNo 'Начинаем?' $true)) { return }

    # 1) один общий скан: ищем лучший эндпоинт сети
    $best = "$($s.best_endpoint)"
    if ($best) {
        Write-Host ("  Из прошлого скана остался лучший эндпоинт: $best")
        if (Read-YesNo 'Использовать его (быстро), а не сканировать заново?' $true) {
            Write-Ok "Использую $best"
        } else { $best = '' }
    }
    if (-not $best) {
        $scanAcct = Get-AccountPath 'family-scan'
        if (Test-Path -LiteralPath $scanAcct) {
            [void](New-WarpAccount -SafeName 'family-scan' -DisplayName 'общий скан')
        } else {
            [void](New-WarpAccount -SafeName 'family-scan' -DisplayName 'общий скан' -ForceFresh)
        }
        $best = Find-BestEndpoint -AccountPath $scanAcct
        if (-not $best) {
            if (Read-YesNo 'Ничего не нашлось. Запустить автоподбор параметров (find-junk)?' $true) {
                if (Invoke-FindJunk -AccountPath $scanAcct) { $best = Find-BestEndpoint -AccountPath $scanAcct }
            }
        }
        if (-not $best) { throw 'Сеть не дала ни одного рабочего эндпоинта - подробности в отчётах (папка reports)' }
        $s.best_endpoint = $best; Save-Settings
    }

    # 2) каждому - свой аккаунт и быстрый прицельный конфиг на найденном эндпоинте
    $done = @(); $failed = @()
    foreach ($n in $names) {
        Write-Step ("Готовлю конфиг для '" + $n + "'")
        $safe = Get-SafeTunnelName $n
        try {
            $acct = New-WarpAccount -SafeName $safe -DisplayName $n -ForceFresh:$Fresh
            $conf = Join-Path $outdir ($safe + '.conf')
            $ok = Invoke-ScanForConfig -AccountPath $acct -ConfPath $conf -Target $best -Plain -Tag $safe
            if ($ok) { $done += ,@($n, $conf) } else { $failed += $n }
        } catch {
            Write-Err2 $_.Exception.Message
            $failed += $n
        }
    }

    Write-Step 'Итог'
    foreach ($d in $done) { Write-Ok ("'" + $d[0] + "' -> " + $d[1]) }
    foreach ($f in $failed) { Write-Err2 ("'" + $f + "' - не получилось") }
    if ($done.Count -gt 0 -and -not $Yes) {
        if (Read-YesNo 'Подключить какой-то из конфигов на этом компьютере?' $false) {
            $pick = Read-Choice 'Введите имя из списка (Enter или 0 - пропустить)' ''
            if ($pick -and "$pick" -ne '0') {
                $conf = Join-Path $outdir ((Get-SafeTunnelName $pick) + '.conf')
                if (Test-Path -LiteralPath $conf) { [void](Connect-Config -ConfPath $conf) }
                else { Write-Err2 "Файл не найден: $conf" }
            }
        }
        if (Read-YesNo 'Добавить все созданные конфиги в окно AmneziaWG (без включения, чтобы включать одним кликом у часов)?' $false) {
            [void](Add-ConfigsToAmneziaWG @($done | ForEach-Object { $_[1] }))
        }
    }
}

# ------------------------------- меню ----------------------------------------
function Show-Status {
    Write-Host ("  warp-maker v$ScriptVersion") -ForegroundColor DarkGray
    Write-Step 'warpscout'
    $v = Get-ScoutVersion
    if ($v) {
        Write-Ok "warpscout.exe: версия $v"
        try {
            $rel = Get-GitRelease $GHScoutApi
            $tag = ($rel.tag_name -replace '^v', '')
            if ($tag -ne $v) { Write-W2 "на GitHub доступна другая версия: $tag (меню 2 - обновить)" }
            else { Write-Ok 'это свежая версия' }
        } catch { Write-W2 'не удалось проверить GitHub (нет сети?)' }
    } else { Write-Err2 'warpscout.exe не найден (меню 2 - скачать)' }

    Write-Step 'AmneziaWG'
    Show-AWGStatus

    Write-Step 'Аккаунты (папка accounts)'
    if (Test-Path -LiteralPath $AccountsDir) {
        $list = @(Get-ChildItem -LiteralPath $AccountsDir -Filter '*.json' -ErrorAction SilentlyContinue)
        if ($list.Count -eq 0) { Write-Host '  пока пусто' }
        foreach ($f in $list) { Write-Host ('  - ' + $f.BaseName + '  (' + $f.LastWriteTime.ToString('dd.MM.yyyy HH:mm') + ')') }
    } else { Write-Host '  пока пусто' }

    Write-Step 'Конфиги (папка configs)'
    if (Test-Path -LiteralPath $ConfigsDir) {
        $list = @(Get-ChildItem -LiteralPath $ConfigsDir -Filter '*.conf' -ErrorAction SilentlyContinue)
        if ($list.Count -eq 0) { Write-Host '  пока пусто' }
        foreach ($f in $list) { Write-Host ("  - " + $f.Name + "  (" + (Get-ConfEndpoint $f.FullName) + ")") }
    } else { Write-Host '  пока пусто' }

    $s = Get-Settings
    Write-Step 'Настройки'
    $extra = if ("$($s.countries)") { ", только страны: $($s.countries)" } else { '' }
    Write-Host ("  обфускация: $($s.obf_level) (протокол $(Get-Proto)), I1: $($s.i1_profile), MTU: $($s.mtu), исключены ноды: $($s.exclude_nodes)$extra")

    [void](Show-Trace)
}

function Pick-ConfigFile {
    $s = Get-Settings
    $dirs = @($ConfigsDir)
    if ("$($s.outdir)") { $dirs += "$($s.outdir)" }
    $files = @()
    foreach ($d in ($dirs | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $d) { $files += @(Get-ChildItem -LiteralPath $d -Filter '*.conf' -ErrorAction SilentlyContinue) }
    }
    $files = @($files | Sort-Object FullName -Unique)
    if ($files.Count -eq 0) { Write-W2 'Конфигов не найдено - сначала создайте (меню 4 или 5)'; return $null }
    Write-Host ''
    for ($i = 0; $i -lt $files.Count; $i++) {
        Write-Host ("  [$($i + 1)] " + $files[$i].Name + "   (" + (Get-ConfEndpoint $files[$i].FullName) + ")")
    }
    $n = Read-Choice 'Номер конфига (0 - назад)' '0'
    if ([string]::IsNullOrWhiteSpace($n) -or "$n" -eq '0') { Write-Host '  Отменено.'; return $null }
    $idx = 0
    if (-not [int]::TryParse($n, [ref]$idx) -or $idx -lt 1 -or $idx -gt $files.Count) {
        Write-Err2 'Неверный номер'; return $null
    }
    return $files[$idx - 1].FullName
}

function Show-SettingsMenu {
    $s = Get-Settings
    while ($true) {
        Write-Host ''
        Write-Host '=== НАСТРОЙКИ ===' -ForegroundColor Cyan
        $lvlNote = switch ("$($s.obf_level)") {
            'max'  { ' (awg31: случайный мусор + I1 + padding + random trailers, клиент AmneziaWG 3.1+)' }
            'high' { ' (awg: случайный мусор + I1, подходит любому клиенту AmneziaWG)' }
            'std'  { ' (awg: стандартный мусор + I1)' }
            default { '' }
        }
        Write-Host ("  [1] Уровень обфускации : $($s.obf_level)$lvlNote")
        Write-Host ("  [2] Профиль I1         : $($s.i1_profile) (auto = перебор quic->dns->stun->sip->random)")
        Write-Host ("  [3] Исключаемые ноды   : $($s.exclude_nodes)")
        Write-Host ("  [4] Только страны      : " + $(if ("$($s.countries)") { $s.countries } else { '(все)' }))
        Write-Host ("  [5] MTU                : $($s.mtu)")
        Write-Host ("  [6] DNS                : " + $(if ("$($s.dns)") { $s.dns } else { '(1.1.1.1, 1.0.0.1)' }))
        Write-Host ("  [7] Куда сохранять     : $($s.outdir)")
        Write-Host '  [0] Назад'
        $c = Read-Choice 'Выбор' '0'
        switch ($c) {
            '1' {
                Write-Host '    max  - максимум (по умолчанию; требует AmneziaWG 3.1+, который ставит этот скрипт)'
                Write-Host '    high - высокий (если на устройстве старое приложение AmneziaWG)'
                Write-Host '    std  - стандартный'
                $v = (Read-Choice 'Уровень' "$($s.obf_level)").ToLowerInvariant()
                if ($v -in @('max', 'high', 'std')) { $s.obf_level = $v }
            }
            '2' {
                Write-Host '    auto - перебирать профили, пока не найдётся рабочий (рекомендуется)'
                $v = (Read-Choice 'Профиль' "$($s.i1_profile)").ToLowerInvariant()
                if ($v -in @('auto', 'quic', 'dns', 'sip', 'stun', 'random')) { $s.i1_profile = $v; $s.i1_raw = '' }
            }
            '3' { $s.exclude_nodes = (Read-Choice 'Ноды через запятую (DME = Москва)' "$($s.exclude_nodes)") }
            '4' { $s.countries = (Read-Choice 'Страны через запятую, пусто = все' "$($s.countries)") }
            '5' {
                $v = 0
                if ([int]::TryParse((Read-Choice 'MTU (1280 обычно лучший выбор, 0 = решает клиент)' "$($s.mtu)"), [ref]$v)) { $s.mtu = $v }
            }
            '6' { $s.dns = (Read-Choice 'DNS через запятую, пусто = Cloudflare' "$($s.dns)") }
            '7' { $s.outdir = Read-Choice 'Папка для конфигов' "$($s.outdir)" }
            '0' { Save-Settings; return }
        }
        Save-Settings
    }
}

function Show-Menu {
    while ($true) {
        Write-Host ''
        Write-Host ("==================== WARP-MAKER v$ScriptVersion ====================") -ForegroundColor Cyan
        Write-Host ' VPN одной кнопкой: warpscout + AmneziaWG' -ForegroundColor Cyan
        Write-Host ' (в любом подменю 0 = назад/отмена)' -ForegroundColor DarkGray
        Write-Host '----------------------------------------------------'
        Write-Host ' [1] Статус: что установлено, аккаунты, конфиги, VPN'
        Write-Host ' [2] Скачать / обновить warpscout.exe'
        Write-Host ' [3] Установить клиент AmneziaWG'
        Write-Host ' [4] Новый конфиг для человека (аккаунт + скан + конфиг)'
        Write-Host ' [5] Конфиги для всей семьи (несколько человек сразу)'
        Write-Host ' [6] Только создать новый аккаунт WARP'
        Write-Host ' [7] Переделать конфиг по существующему аккаунту'
        Write-Host ' [8] Подобрать обход блокировок (find-junk)'
        Write-Host ' [9] Включить VPN: подключить конфиг (появится в окне AmneziaWG)'
        Write-Host ' [10] Выключить VPN'
        Write-Host ' [11] Показать иконку/окно AmneziaWG в трее'
        Write-Host ' [12] Настройки (обфускация, страны, MTU, DNS)'
        Write-Host ' [0] Выход'
        $c = Read-Choice 'Выбор' ''
        if ([string]::IsNullOrEmpty($c)) { continue }
        try {
            switch ($c) {
                '1' { Show-Status }
                '2' { Update-Warpscout }
                '3' { Install-AmneziaWG }
                '4' {
                    if (-not (Ensure-Scout)) { Pause-Enter; continue }
                    $n = Read-Host 'Имя (например: Жена, Телефон Жены; 0 - назад)'
                    if ([string]::IsNullOrWhiteSpace($n) -or $n.Trim() -eq '0') { Write-Host '  Отменено.'; Pause-Enter; continue }
                    [void](New-PersonFlow -DisplayName $n.Trim())
                }
                '5' { Invoke-FamilyFlow }
                '6' {
                    if (-not (Ensure-Scout)) { Pause-Enter; continue }
                    $n = Read-Host 'Имя аккаунта (например: Бабушка; 0 - назад)'
                    if ([string]::IsNullOrWhiteSpace($n) -or $n.Trim() -eq '0') { Write-Host '  Отменено.'; Pause-Enter; continue }
                    [void](New-WarpAccount -SafeName (Get-SafeTunnelName $n.Trim()) -DisplayName $n.Trim() -ForceFresh:$Fresh)
                }
                '7' {
                    if (-not (Ensure-Scout)) { Pause-Enter; continue }
                    $acct = if ($Account) { $Account } else { Read-Choice 'Имя аккаунта (например: Zhena; 0 - назад)' '' }
                    if (-not $acct -or "$acct" -eq '0') { Write-Host '  Отменено.'; Pause-Enter; continue }
                    if (-not (Test-Path -LiteralPath $acct)) { $acct = Get-AccountPath (Get-SafeTunnelName $acct) }
                    if (-not (Test-Path -LiteralPath $acct)) { Write-Err2 "Аккаунт не найден: $acct"; Pause-Enter; continue }
                    $s = Get-Settings
                    $outdir = Read-Choice 'Куда сохранять конфиг (0 - отмена)' "$($s.outdir)"
                    if ("$outdir" -eq '0') { Write-Host '  Отменено.'; Pause-Enter; continue }
                    $outdir = Resolve-LocalPath $outdir
                    Ensure-Dir $outdir
                    $safe = [IO.Path]::GetFileNameWithoutExtension($acct)
                    $conf = Join-Path $outdir ($safe + '.conf')
                    $made = Invoke-ScanForConfig -AccountPath $acct -ConfPath $conf -Tag $safe
                    if (-not $made -and (Read-YesNo 'Запустить find-junk?' $true)) {
                        if (Invoke-FindJunk -AccountPath $acct) {
                            [void](Invoke-ScanForConfig -AccountPath $acct -ConfPath $conf -Tag $safe)
                        }
                    }
                }
                '8' {
                    if (-not (Ensure-Scout)) { Pause-Enter; continue }
                    $acct = Read-Choice 'Аккаунт (имя, Enter = family-scan, 0 = назад)' 'family-scan'
                    if ("$acct" -eq '0') { Write-Host '  Отменено.'; Pause-Enter; continue }
                    $path = if (Test-Path -LiteralPath $acct) { Resolve-LocalPath $acct } else { Get-AccountPath (Get-SafeTunnelName $acct) }
                    if (-not (Test-Path -LiteralPath $path)) {
                        [void](New-WarpAccount -SafeName (Get-SafeTunnelName $acct) -DisplayName $acct)
                        $path = Get-AccountPath (Get-SafeTunnelName $acct)
                    }
                    [void](Invoke-FindJunk -AccountPath $path)
                }
                '9' {
                    $f = if ($Conf) { $Conf } else { Pick-ConfigFile }
                    if ($f) { [void](Connect-Config -ConfPath $f) }
                }
                '10' {
                    $tun = Get-TunnelList
                    if ($tun.Count -eq 0) { Write-W2 'Активных туннелей нет' }
                    else { Stop-Tunnels $tun; [void](Show-Trace) }
                }
                '11' { [void](Show-AWGWindow) }
                '12' { Show-SettingsMenu }
                '0' { return }
            }
        } catch {
            Write-Err2 $_.Exception.Message
        }
        Pause-Enter
    }
}

# --------------------------- вызов по флагам ---------------------------------
switch ($Action) {
    'status' { Show-Status }
    'scout'  { Update-Warpscout -Force:$Fresh }
    'awg'    { Install-AmneziaWG }
    'person' {
        if (-not $Name) { throw 'Укажите -Name "Имя"' }
        New-PersonFlow -DisplayName $Name -Directory $OutDir -NoConnect:$Yes
    }
    'family' { Invoke-FamilyFlow }
    'account' {
        if (-not $Name) { throw 'Укажите -Name "Имя"' }
        New-WarpAccount -SafeName (Get-SafeTunnelName $Name) -DisplayName $Name -ForceFresh:$Fresh
    }
    'findjunk' {
        $acct = if ($Account) { Resolve-LocalPath $Account } else { Get-AccountPath 'family-scan' }
        if (-not (Test-Path -LiteralPath $acct)) {
            $n = if ($Name) { $Name } else { 'family-scan' }
            $safe = Get-SafeTunnelName $n
            [void](New-WarpAccount -SafeName $safe -DisplayName $n)
            $acct = Get-AccountPath $safe
        }
        [void](Invoke-FindJunk -AccountPath $acct)
    }
    'connect' {
        $f = if ($Conf) { $Conf } else { Pick-ConfigFile }
        if ($f) { [void](Connect-Config -ConfPath $f) }
    }
    'disconnect' {
        $tun = Get-TunnelList
        if ($Tunnel) { $tun = @($tun | Where-Object { $_[0] -eq $Tunnel }) }
        if ($tun.Count -eq 0) { Write-W2 'Активных туннелей нет' }
        else { Stop-Tunnels $tun; [void](Show-Trace) }
    }
    'trace' { [void](Show-Trace) }
    'ui'    { [void](Show-AWGWindow) }
    'version' { Write-Host "warp-maker v$ScriptVersion" }
    default { Show-Menu }
}
