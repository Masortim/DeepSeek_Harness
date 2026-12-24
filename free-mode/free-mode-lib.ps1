#Requires -Version 5.1
<#
  Библиотека free-mode: определение ресурсов ПК, подбор модели и запись конфига.
  Подключается из setup.ps1 (dot-source); сама по себе ничего не меняет.

  Как выбирается модель:
    1. Get-HardwareProfile снимает RAM, видеокарты/VRAM, процессор, диск.
    2. Для каждой модели каталога Get-ModelEstimate проверяет, помещается ли она
       в VRAM+RAM, и оценивает две скорости: чтение промпта и генерацию.
    3. Select-ModelCandidates ставит первой самую сильную из моделей, которые
       укладываются в порог скорости.
  Оценка нужна только чтобы не качать заведомо неподходящее: окончательно решает
  реальный замер в setup.ps1.
#>

# Меняйте при правке каталога: смена версии заново запускает подбор у всех.
$script:CatalogVersion = '2026-12-23'

# Новый чат dsh начинается с ~6500 токенов (системный промпт + 23 инструмента;
# замерено на dsh 0.3.0-rc.4). На процессоре их чтение и есть основное ожидание.
$script:AgentPromptTokens = 7000
$script:AgentAnswerTokens = 150

# Порог для подбора по оценке и более мягкий порог для реального замера.
$script:TargetFirstAnswerSec = 120
$script:TargetGenTps = 7
$script:AcceptFirstAnswerSec = 180
$script:AcceptGenTps = 5

function Get-ModelCatalog {
    # Rank     - сила модели в агентных задачах (больше = лучше).
    # FileGB   - объём скачивания.
    # NeedGB   - память при окне 32K: веса + KV-кэш + буферы.
    # ActiveB  - миллиардов параметров на токен (у MoE намного меньше полного размера).
    # ActiveGB - сколько весов читается из памяти на один токен.
    # Теги с явным q4_K_M: общие теги могут подтянуть вариант с черновой моделью
    # (MTP), которая на процессоре замедляет генерацию.
    @(
        [pscustomobject]@{ Tag = 'qwen3.8:27b-q4_K_M';      Rank = 70; FileGB = 18.0; NeedGB = 19.5; ActiveB = 27.0; ActiveGB = 16.0; Moe = $false }
        [pscustomobject]@{ Tag = 'qwen4:35b-a3b-q4_K_M';    Rank = 60; FileGB = 37.0; NeedGB = 36.0; ActiveB = 3.0;  ActiveGB = 2.2;  Moe = $true }
        [pscustomobject]@{ Tag = 'flint-1.1:40b-a2b-q4_K_M'; Rank = 50; FileGB = 24.0; NeedGB = 24.5; ActiveB = 2.5;  ActiveGB = 1.6;  Moe = $true }
        [pscustomobject]@{ Tag = 'qwen3.5:35b-a3b-q4_K_M';  Rank = 40; FileGB = 22.0; NeedGB = 21.5; ActiveB = 3.0;  ActiveGB = 2.0;  Moe = $true }
        [pscustomobject]@{ Tag = 'qwen3.5:9b-q4_K_M';       Rank = 30; FileGB = 6.6;  NeedGB = 6.7;  ActiveB = 9.0;  ActiveGB = 5.3;  Moe = $false }
        [pscustomobject]@{ Tag = 'qwen3.5:4b-q4_K_M';       Rank = 20; FileGB = 3.3;  NeedGB = 4.0;  ActiveB = 4.0;  ActiveGB = 2.6;  Moe = $false }
        [pscustomobject]@{ Tag = 'qwen3.5:2b-q4_K_M';       Rank = 10; FileGB = 1.9;  NeedGB = 2.6;  ActiveB = 2.0;  ActiveGB = 1.3;  Moe = $false }
    )
}

# --------------------------------------------------------------- ресурсы ПК

# Встроенная графика делит память с процессором, Ollama её по умолчанию не
# использует - как видеокарту с собственной VRAM её считать нельзя.
function Test-DiscreteGpu([string]$Name) {
    if ($Name -match 'NVIDIA|GeForce|Quadro|Tesla') { return $true }
    if ($Name -match 'Intel') { return ($Name -match 'Arc.*\b[AB]\d{2,3}M?\b') }
    if ($Name -match 'AMD|Radeon|ATI') { return ($Name -match 'RX\s*\d|Radeon\s*(\(TM\)\s*)?(PRO|VII|AI PRO)|FirePro|R9\s') }
    return $false
}

function Get-NvidiaGpus {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return @() }
    $rows = @()
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $rows = @(& $smi.Source '--query-gpu=name,memory.total,driver_version' '--format=csv,noheader,nounits' 2>$null)
        if ($LASTEXITCODE -ne 0) { $rows = @() }
    } catch { $rows = @() } finally { $ErrorActionPreference = $prev }
    return @(ConvertFrom-NvidiaSmi $rows)
}

function ConvertFrom-NvidiaSmi([string[]]$Rows) {
    foreach ($row in $Rows) {
        $parts = @("$row" -split ',' | ForEach-Object { $_.Trim() })
        if ($parts.Count -lt 3 -or $parts[1] -notmatch '^\d+$') { continue }
        $driverMajor = 0
        if ($parts[2] -match '^(\d+)') { $driverMajor = [int]$Matches[1] }
        # Документация Ollama: нужен драйвер 550+, со старым расчёт уходит на процессор.
        $note = ''
        if ($driverMajor -lt 550) { $note = "драйвер $($parts[2]) устарел, Ollama нужен 550 или новее" }
        [pscustomobject]@{
            Name = $parts[0]; Vendor = 'NVIDIA'; VramGB = [math]::Round([double]$parts[1] / 1024, 1)
            Usable = ($note -eq ''); Note = $note
        }
    }
}

function Get-OtherGpus {
    $present = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    # Объём берём из реестра: Win32_VideoController.AdapterRAM - 32-битное поле
    # и для любой карты больше 4 ГБ врёт.
    $vram = @{}
    $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    foreach ($key in @(Get-ChildItem $class -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
        $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
        if (-not $props -or -not $props.DriverDesc) { continue }
        $size = $props.'HardwareInformation.qwMemorySize'
        if ($size -is [byte[]] -and $size.Length -ge 8) { $size = [BitConverter]::ToUInt64($size, 0) }
        if ($size) { $vram[$props.DriverDesc] = [math]::Round([double]$size / 1GB, 1) }
    }
    foreach ($name in $present) {
        if (-not $name -or $name -match 'Basic (Display|Render)|Remote|Virtual|Hyper-V') { continue }
        $size = 0.0
        if ($vram.ContainsKey($name)) { $size = $vram[$name] }
        $note = ''
        if ($name -match 'NVIDIA') { $note = 'драйвер NVIDIA не отвечает (nvidia-smi)' }
        elseif (-not (Test-DiscreteGpu $name)) { $note = 'встроенная графика, собственной видеопамяти нет' }
        elseif ($size -le 0) { $note = 'объём видеопамяти не определён' }
        [pscustomobject]@{ Name = $name; Vendor = 'other'; VramGB = $size; Usable = ($note -eq ''); Note = $note }
    }
}

function Get-OllamaModelsDir {
    foreach ($scope in 'Process', 'User', 'Machine') {
        $dir = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', $scope)
        if ($dir) { return $dir }
    }
    return (Join-Path $env:USERPROFILE '.ollama\models')
}

function Get-HardwareProfile {
    $ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    $freeRamGB = 0.0
    try { $freeRamGB = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1) } catch { }

    $cpus = @(Get-CimInstance Win32_Processor)
    $cores = [int]($cpus | Measure-Object NumberOfCores -Sum).Sum
    if ($cores -lt 1) { $cores = [Environment]::ProcessorCount }

    $modules = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
    $mhz = 0
    foreach ($m in $modules) {
        $clock = [int]$m.ConfiguredClockSpeed
        if ($clock -le 0) { $clock = [int]$m.Speed }
        if ($clock -gt $mhz) { $mhz = $clock }
    }

    $nvidia = @(Get-NvidiaGpus)
    $gpus = $nvidia + @(Get-OtherGpus | Where-Object { $nvidia.Count -eq 0 -or $_.Name -notmatch 'NVIDIA' })

    $modelsDir = Get-OllamaModelsDir
    $diskFreeGB = $null
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($modelsDir))
        $diskFreeGB = [math]::Round((New-Object IO.DriveInfo $root).AvailableFreeSpace / 1GB, 1)
    } catch { }

    New-HardwareProfile -RamGB $ramGB -FreeRamGB $freeRamGB -Cpu ("$($cpus[0].Name)".Trim() -replace '\s+', ' ') `
        -Cores $cores -MemoryMTs $mhz -MemoryModules $modules.Count -Gpus $gpus -DiskFreeGB $diskFreeGB -ModelsDir $modelsDir
}

# Собирает профиль из готовых чисел (в тестах так описываются любые ПК).
function New-HardwareProfile {
    param(
        [double]$RamGB, [double]$FreeRamGB = 0, [string]$Cpu = 'CPU', [int]$Cores = 4,
        [int]$MemoryMTs = 0, [int]$MemoryModules = 0, [object[]]$Gpus = @(),
        $DiskFreeGB = $null, [string]$ModelsDir = ''
    )
    # Ollama распределяет модель по картам одного производителя, поэтому NVIDIA складываем.
    $usable = @($Gpus | Where-Object { $_ -and $_.Usable })
    $nvidiaGB = [double]($usable | Where-Object { $_.Vendor -eq 'NVIDIA' } | Measure-Object VramGB -Sum).Sum
    $otherGB = [double]($usable | Where-Object { $_.Vendor -ne 'NVIDIA' } | Measure-Object VramGB -Maximum).Maximum
    $vramGB = [math]::Max($nvidiaGB, $otherGB)

    $gpuKey = (@($Gpus | Where-Object { $_ } | ForEach-Object { "$($_.Name)/$($_.VramGB)/$($_.Usable)" }) | Sort-Object) -join ';'
    [pscustomobject]@{
        RamGB = $RamGB; FreeRamGB = $FreeRamGB; Cpu = $Cpu; Cores = $Cores
        MemoryMTs = $MemoryMTs; MemoryModules = $MemoryModules
        Gpus = @($Gpus | Where-Object { $_ }); VramGB = $vramGB
        DiskFreeGB = $DiskFreeGB; ModelsDir = $ModelsDir
        # По отпечатку повторный запуск понимает, что железо сменилось.
        Fingerprint = "$Cpu|$Cores|$([math]::Round($RamGB))|$gpuKey"
    }
}

# ------------------------------------------------------------ оценка и выбор

# Сколько RAM можно отдать модели: остальное нужно Windows, dsh и браузеру.
function Get-UsableRamGB([double]$RamGB) {
    $reserve = 8.0
    if ($RamGB -lt 12) { $reserve = 3.5 } elseif ($RamGB -lt 24) { $reserve = 6.0 }
    return [math]::Max(0.0, $RamGB - $reserve)
}

function Get-ModelEstimate {
    param([object]$Entry, [object]$Hardware, [double]$PromptFactor = 1.0, [double]$GenFactor = 1.0)

    $usableVram = [math]::Max(0.0, $Hardware.VramGB - 0.8)   # рабочий стол и буферы драйвера
    # На карте меньше 4 ГБ выигрыша почти нет - считаем всё на процессоре.
    if ($Hardware.VramGB -lt 3.5) { $usableVram = 0.0 }
    $gpuShare = [math]::Min(1.0, $usableVram / $Entry.NeedGB)
    $ramNeed = $Entry.NeedGB * (1 - $gpuShare)
    $fits = ($ramNeed -le (Get-UsableRamGB $Hardware.RamGB))

    # Процессор: генерация упирается в пропускную способность RAM,
    # чтение промпта - в вычисления на ядрах.
    $mts = $Hardware.MemoryMTs
    if ($mts -le 0) { $mts = 2400 }
    $channels = 2
    if ($Hardware.MemoryModules -eq 1) { $channels = 1 }
    $cpuGBs = $mts * 8 * $channels / 1000 * 0.6
    $cpuGen = $cpuGBs / $Entry.ActiveGB
    $cores = [math]::Min($Hardware.Cores, 8) + 0.4 * [math]::Max(0, $Hardware.Cores - 8)
    $cpuPrompt = 45 * $cores / $Entry.ActiveB
    # MoE читает эксперты вразброс, полной пропускной способности RAM не получает.
    if ($Entry.Moe) { $cpuPrompt = $cpuPrompt / 2; $cpuGen = $cpuGen / 2 }

    # Видеокарта: точную скорость памяти узнать нельзя, берём типичную для объёма.
    $gpuGBs = 100
    if ($Hardware.VramGB -ge 20) { $gpuGBs = 700 }
    elseif ($Hardware.VramGB -ge 10) { $gpuGBs = 350 }
    elseif ($Hardware.VramGB -ge 6) { $gpuGBs = 220 }
    $gpuGen = $gpuGBs * 0.6 / $Entry.ActiveGB
    $gpuPrompt = $gpuGBs * 30 / $Entry.ActiveB

    $gen = $GenFactor / ($gpuShare / $gpuGen + (1 - $gpuShare) / $cpuGen)
    $prompt = $PromptFactor / ($gpuShare / $gpuPrompt + (1 - $gpuShare) / $cpuPrompt)
    [pscustomobject]@{
        Tag = $Entry.Tag; Rank = $Entry.Rank; FileGB = $Entry.FileGB; NeedGB = $Entry.NeedGB
        Fits = $fits; GpuShare = $gpuShare; GenTps = $gen; PromptTps = $prompt
        FirstAnswerSec = (Get-FirstAnswerSec $prompt $gen)
    }
}

function Get-FirstAnswerSec([double]$PromptTps, [double]$GenTps) {
    if ($PromptTps -le 0 -or $GenTps -le 0) { return [double]::PositiveInfinity }
    return $script:AgentPromptTokens / $PromptTps + $script:AgentAnswerTokens / $GenTps
}

# Модели в порядке предпочтения: сначала достаточно быстрые (от сильной к
# слабой), затем остальные помещающиеся (от быстрой к медленной).
function Select-ModelCandidates {
    param(
        [object]$Hardware, [string[]]$Installed = @(), [string[]]$Exclude = @(),
        [double]$PromptFactor = 1.0, [double]$GenFactor = 1.0, [object[]]$Catalog = (Get-ModelCatalog)
    )
    $all = @()
    foreach ($entry in $Catalog) {
        if ($Exclude -contains $entry.Tag) { continue }
        # Запас 2 ГБ: диск, забитый до нуля, ломает и загрузку, и саму Windows.
        $diskOk = ($Installed -contains $entry.Tag) -or ($null -eq $Hardware.DiskFreeGB) -or
            ($Hardware.DiskFreeGB -ge $entry.FileGB + 2)
        if (-not $diskOk) { continue }
        $all += Get-ModelEstimate -Entry $entry -Hardware $Hardware -PromptFactor $PromptFactor -GenFactor $GenFactor
    }
    $fitting = @($all | Where-Object { $_.Fits })
    if ($fitting.Count -eq 0) {
        # Памяти не хватает ни на что: самая маленькая модель - лучшее из возможного.
        return @($all | Sort-Object NeedGB | Select-Object -First 1)
    }
    $good = @($fitting | Where-Object { Test-SpeedOnTarget $_ })
    $slow = @($fitting | Where-Object { $good.Tag -notcontains $_.Tag })
    return @($good | Sort-Object Rank -Descending) + @($slow | Sort-Object FirstAnswerSec)
}

function Test-SpeedOnTarget([object]$Estimate) {
    return ($Estimate.FirstAnswerSec -le $script:TargetFirstAnswerSec -and $Estimate.GenTps -ge $script:TargetGenTps)
}

function Test-SpeedAcceptable([double]$PromptTps, [double]$GenTps) {
    return ($GenTps -ge $script:AcceptGenTps -and (Get-FirstAnswerSec $PromptTps $GenTps) -le $script:AcceptFirstAnswerSec)
}

# ---------------------------------------------------------- облачные модели

# Имя попадает в YAML, поэтому ничего, кроме этих символов, не пропускаем.
$CloudNamePattern = '^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9._-]+)?$'

# Имена приходят с ollama.com/api/tags (gemma4:31b), а местный сервер отправляет
# в облако только имена с пометкой: gemma4:31b-cloud, glm-5.4:cloud.
function ConvertTo-CloudRef([string]$Name) {
    if ($Name -match ':') { return "$Name-cloud" }
    return "${Name}:cloud"
}

# Имена моделей, пригодных агенту dsh: чат, инструменты, размышления. Датированные
# копии (deepseek-v4.1-flash:1017) убираем, если есть основная.
function Select-CloudModelNames([object[]]$Tags) {
    $names = @($Tags | Where-Object {
        $_.name -match $CloudNamePattern -and
        @($_.capabilities) -contains 'tools' -and @($_.capabilities) -contains 'completion' -and
        @($_.capabilities) -contains 'thinking'
    } | ForEach-Object { $_.name } | Select-Object -Unique)
    return @($names | Where-Object { -not ($_ -match '^(.+):\d{4}$' -and $names -contains $Matches[1]) } | Sort-Object)
}

# Описание модели для конфига по ответу /api/show ($null, если ответа нет).
# $Custom - модели нет в общем списке, её ввёл пользователь.
function New-CloudModel([string]$Name, [object]$Show, [bool]$Custom = $false) {
    $context = 131072
    $values = @()
    $default = $null
    $vision = $false
    if ($Show) {
        $vision = @($Show.capabilities) -contains 'vision'
        if ($Show.model_info) {
            $size = $Show.model_info.PSObject.Properties | Where-Object { $_.Name -like '*.context_length' } | Select-Object -First 1
            if ($size -and [long]$size.Value -gt 0) { $context = [int]$size.Value }
        }
        if ($Show.thinking) { $values = @($Show.thinking.values); $default = $Show.thinking.default }
    }
    # Уровни размышлений парами "как в dsh=что отправить". Уровень high нужен каждой
    # модели: он задан провайдеру, и без него dsh отклоняет запрос. Если у модели
    # его нет, отправляем её собственный уровень по умолчанию.
    $levels = @()
    if (@($values | Where-Object { $_ -is [bool] -and -not $_ }).Count -gt 0) { $levels += 'off=none' }
    # Только строки: в PowerShell `$true -eq 'low'` истинно.
    $named = @($values | Where-Object { $_ -is [string] })
    foreach ($level in 'minimal', 'low', 'medium', 'high', 'xhigh', 'max') {
        if ($named -ccontains $level) { $levels += "$level=$level" }
        elseif ($level -eq 'high') {
            $wire = 'high'
            if ($default -is [string] -and $default -match '^[a-z]+$') { $wire = $default }
            $levels += "high=$wire"
        }
    }
    [pscustomobject]@{
        id = (ConvertTo-CloudRef $Name); name = $Name; context = $context
        # dsh сжимает чат, пока ему хватает окна за вычетом ответа и запаса 64К,
        # поэтому на ответ отдаём восьмую часть (так же считает сама Ollama), но не
        # больше 64К: предел ответа каждой модели Ollama не сообщает.
        maxTokens = [int][math]::Min(65536, [math]::Floor($context / 8))
        vision = $vision; levels = $levels; known = [bool]$Show; custom = $Custom
    }
}

# Имя модели из того, что ввёл пользователь: minimax-m3.1-flash:cloud,
# gemma4:31b-cloud, glm-5.4 или строка, скопированная с сайта (ollama run ...).
# '' - на имя модели не похоже.
function ConvertFrom-CloudRef([string]$Text) {
    $name = $Text.Trim().Trim('"', "'") -replace '^ollama\s+(run|pull)\s+', '' -replace '^https://ollama\.com/library/', ''
    $name = $name.Trim() -replace '(:|-)cloud$', ''
    if ($name -match $CloudNamePattern) { return $name }
    return ''
}

# Модели списка, подходящие под введённое имя: точное совпадение или, если тег
# не указан, все теги этой модели (gemma4 -> gemma4:31b).
function Find-CloudModelNames([string]$Requested, [string[]]$Names) {
    $base = ConvertFrom-CloudRef $Requested
    if (-not $base) { return @() }
    $exact = @($Names | Where-Object { $_ -eq $base })
    if ($exact.Count -gt 0) { return $exact }
    return @($Names | Where-Object { $_ -like "${base}:*" })
}

# По умолчанию - недорогая модель для кода; если её сняли, первая по списку.
function Get-DefaultCloudModelName([string[]]$Names) {
    foreach ($name in 'deepseek-v4.1-flash', 'glm-5.3-flash', 'minimax-m3.1-flash', 'mimo-v2.6-flash') {
        if ($Names -contains $name) { return $name }
    }
    return ($Names | Select-Object -First 1)
}

# ------------------------------------------------------------------- конфиг

# Блок для домашнего патча dsh: локальная модель и/или облачные модели Ollama.
# Облако - отдельный провайдер: в выборе модели сразу видно, за что берут деньги.
function New-FreeModeConfigBlock {
    param(
        [string]$Tag = '', [string]$BaseUrl, [int]$ContextLength, [int]$MaxTokens, [bool]$CanThink, [bool]$ThinkByDefault,
        [object[]]$CloudModels = @(), [string]$CloudDefault = ''
    )
    $providers = ''
    if ($Tag) {
        # Без reasoningEfforts dsh не передаёт ничего, и Ollama включает размышления
        # сама: модель минутами пишет скрытый текст перед каждым ответом.
        $thinkRoute = ''
        $thinkModel = ''
        if ($CanThink) {
            $level = 'off'
            if ($ThinkByDefault) { $level = 'high' }
            $thinkRoute = "`n        reasoning: `"$level`""
            $thinkModel = "`n            reasoningEfforts:`n              `"off`": `"none`"`n              `"high`": `"high`""
        }
        $providers += @"

      ollama:
        displayName: "Ollama (local, free)"
        apiKeyEnv: OLLAMA_API_KEY
        api: openai-completions
        baseURL: $BaseUrl/v1
        streamIdleTimeoutMs: 600000
        defaultContextWindow: $ContextLength
        defaultMaxTokens: $MaxTokens$thinkRoute
        compat:
          supportsDeveloperRole: false
        models:
          - id: "$Tag"
            name: "Ollama $Tag (local)"
            contextWindow: $ContextLength
            maxTokens: $MaxTokens
            input: [text]$thinkModel
"@
    }
    if ($CloudModels.Count -gt 0) {
        # Запросы идут через местный сервер Ollama: он подписывает их ключом
        # вошедшего аккаунта, поэтому секретов в конфиге нет.
        $providers += @"

      ollama-cloud:
        displayName: "Ollama Cloud (paid)"
        apiKeyEnv: OLLAMA_API_KEY
        api: openai-completions
        baseURL: $BaseUrl/v1
        streamIdleTimeoutMs: 600000
        defaultContextWindow: 131072
        defaultMaxTokens: 16384
        reasoning: "high"
        compat:
          supportsDeveloperRole: false
        models:
"@
        foreach ($m in $CloudModels) {
            $modalities = 'text'
            if ($m.vision) { $modalities = 'text, image' }
            $efforts = ''
            foreach ($pair in $m.levels) {
                $level, $wire = $pair -split '='
                $efforts += "`n              `"$level`": `"$wire`""
            }
            $providers += @"

          - id: "$($m.id)"
            name: "$($m.name) (cloud, paid)"
            contextWindow: $($m.context)
            maxTokens: $($m.maxTokens)
            input: [$modalities]
            reasoningEfforts:$efforts
"@
        }
    }
    $defaultProvider = 'ollama'
    $defaultModel = $Tag
    $about = '# Бесплатный режим: локальная модель Ollama, без ключей и кредитов.'
    if ($CloudDefault) {
        $defaultProvider = 'ollama-cloud'
        $defaultModel = $CloudDefault
        $about = '# Облачный режим: модель в облаке Ollama, оплата по тарифу вашего аккаунта.'
    }
    $block = @"
# >>> free-mode >>> записано setup.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm'); блок обновляется автоматически
$about
- id: llm-pi-ai
  config:
    providers:$providers

- id: agent-default-model
  config:
    provider: $defaultProvider
    model: "$defaultModel"
# <<< free-mode <<<
"@
    return ($block -replace "`r`n", "`n")
}

# Блок, который писали прежние версии setup.ps1 (без маркеров). Шаблон строгий:
# если блок правили руками, он не совпадёт и останется нетронутым.
$script:LegacyBlockPattern = @(
    '# Записано free-mode/setup\.ps1 [^\r\n]*'
    '# Бесплатный режим: локальная модель Ollama, без ключей и кредитов\.'
    '- id: llm-pi-ai', '  config:', '    providers:', '      ollama:'
    '        displayName: "Ollama \(local, free\)"'
    '        apiKeyEnv: OLLAMA_API_KEY', '        api: openai-completions'
    '        baseURL: [^\r\n]*', '        streamIdleTimeoutMs: \d+'
    '        defaultContextWindow: \d+', '        defaultMaxTokens: \d+'
    '        compat:', '          supportsDeveloperRole: false', '        models:'
    '          - id: "[^"\r\n]*"', '            name: "[^"\r\n]*"'
    '            contextWindow: \d+', '            maxTokens: \d+', '            input: \[text\]'
    '', '- id: agent-default-model', '  config:', '    provider: ollama', '    model: "[^"\r\n]*"'
) -join '\r?\n'

# Записывает блок в домашний патч. Возвращает created | updated | appended | same | manual.
# same = блок уже такой же (дата в заголовке не в счёт): файл и .bak не тронуты.
# manual = в файле есть чужая запись с тем же id: файл не тронут.
function Set-FreeModeConfig([string]$Path, [string]$Block) {
    $utf8 = New-Object Text.UTF8Encoding($false)
    $eol = "`r`n"
    $text = ($Block -replace "`n", $eol)
    if (-not (Test-Path $Path)) {
        [IO.File]::WriteAllText($Path, $text + $eol, $utf8)
        return 'created'
    }
    # ReadAllText, а не Get-Content: PowerShell 5.1 читает UTF-8 без BOM как ANSI.
    $existing = [IO.File]::ReadAllText($Path)
    $own = [regex]::Match($existing, '(?s)# >>> free-mode >>>.*?# <<< free-mode <<<')
    if (-not $own.Success) { $own = [regex]::Match($existing, $script:LegacyBlockPattern) }

    $rest = $existing
    if ($own.Success) { $rest = $existing.Remove($own.Index, $own.Length) }
    if ($rest -match '(?m)^\s*-\s+id:\s*["'']?(llm-pi-ai|agent-default-model)["'']?\s*(#.*)?$') { return 'manual' }

    if ($own.Success) {
        $date = 'setup\.ps1 \d{4}-\d\d-\d\d \d\d:\d\d'
        if (($own.Value -replace "`r`n", "`n" -replace $date) -ceq ($Block -replace $date)) { return 'same' }
        $new = $existing.Remove($own.Index, $own.Length).Insert($own.Index, $text)
        $result = 'updated'
    } else {
        $new = $text + $eol
        if ($existing.Trim() -ne '') { $new = $existing.TrimEnd() + $eol + $eol + $new }
        $result = 'appended'
    }
    if ($new -ne $existing) {
        Copy-Item -Path $Path -Destination "$Path.bak" -Force
        [IO.File]::WriteAllText($Path, $new, $utf8)
    }
    return $result
}

# Модель, которая сейчас стоит в dsh по умолчанию у этого провайдера ('' - другая).
function Get-ConfiguredModel([string]$Path, [string]$Provider = 'ollama') {
    if (-not (Test-Path $Path)) { return '' }
    $m = [regex]::Match([IO.File]::ReadAllText($Path), '(?m)^- id: agent-default-model\s*\r?\n\s+config:\s*\r?\n\s+provider: ' + [regex]::Escape($Provider) + '\s*\r?\n\s+model:\s*"?([^"\s#]+)"?')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}
