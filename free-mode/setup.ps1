#Requires -Version 5.1
<#
  ============================================================================
  БЕСПЛАТНЫЙ И БЕЗЛИМИТНЫЙ РЕЖИМ dsh — автоматическая настройка.
  ============================================================================
  Поднимает локальную модель через Ollama: без API-ключей, аккаунтов,
  кредитов и квот. Все запросы идут на 127.0.0.1, наружу ничего не уходит.

  Что делает (7 шагов):
    1. Находит/устанавливает Ollama (winget, при необходимости).
    2. Поднимает сервер Ollama (http://127.0.0.1:11434).
    3. Выбирает модель под вашу RAM и скачивает её (ollama pull).
    4. Выставляет OLLAMA_CONTEXT_LENGTH и перезапускает Ollama,
       чтобы окно контекста сервера совпало с конфигом dsh.
    5. Пишет $DSH_HOME\cordis.patch.yml (провайдер ollama + модель по
       умолчанию) — merge-safe: существующие записи не затираются.
    6. Дописывает OLLAMA_API_KEY (заглушка, не секрет) в $DSH_HOME\.env.
    7. Проверяет реальный инференс запросом /v1/chat/completions.

  Запуск (из папки portable или из репозитория):
      powershell -ExecutionPolicy Bypass -File .\setup.ps1

  Параметры:
      -Model <тег>         точный тег модели (по умолчанию — подбор по RAM)
      -ContextLength <N>   окно контекста (по умолчанию 32768)
      -MaxTokens <N>       максимум вывода (по умолчанию 8192)
      -DshHome <путь>      каталог dsh (по умолчанию %USERPROFILE%\.dsh
                           или $DSH_HOME, если задан)
      -NoOllamaInstall     не ставить Ollama, только использовать найденный
      -NoOllamaRestart     не перезапускать Ollama (тогда OLLAMA_CONTEXT_LENGTH
                           применится только после ручного перезапуска)
      -SkipProbe           пропустить проверочный запрос к модели
  ============================================================================
#>
[CmdletBinding()]
param(
    [string]$Model = '',
    [int]$ContextLength = 32768,
    [int]$MaxTokens = 8192,
    [string]$DshHome = '',
    [switch]$NoOllamaInstall,
    [switch]$NoOllamaRestart,
    [switch]$SkipProbe
)

$ErrorActionPreference = 'Stop'
$BaseUrl = 'http://127.0.0.1:11434'

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "    OK: $Text" -ForegroundColor Green }
function Write-Wrn([string]$Text)  { Write-Host "    ВНИМАНИЕ: $Text" -ForegroundColor Yellow }

try {
    # ------------------------------------------------------------------ шаг 0
    Write-Step '[0/7] Проверка окружения'
    if ($DshHome -eq '') {
        if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
        else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
    }
    $ramGB = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    Write-Ok "RAM: $ramGB ГБ; DSH_HOME: $DshHome"

    # Находим бинарь ollama: PATH или стандартный путь установки per-user.
    function Get-OllamaExe {
        $cmd = Get-Command ollama -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $default = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
        if (Test-Path $default) { return $default }
        return $null
    }

    # ------------------------------------------------------------------ шаг 1
    Write-Step '[1/7] Поиск/установка Ollama'
    $ollama = Get-OllamaExe
    if (-not $ollama) {
        if ($NoOllamaInstall) {
            throw "Ollama не найден. Установите: https://ollama.com/download/windows и повторите запуск."
        }
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        if (-not $winget) {
            throw "winget не найден. Установите Ollama вручную: https://ollama.com/download/windows и повторите запуск."
        }
        Write-Host '    Установка Ollama через winget...'
        & winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements
        if ($LASTEXITCODE -ne 0) { throw "winget завершился с кодом $LASTEXITCODE." }
        $ollama = Get-OllamaExe
        if (-not $ollama) { throw "Ollama установлен, но бинарь не найден. Перезапустите скрипт в новом окне терминала." }
    }
    Write-Ok "Ollama: $ollama"

    # Порт сервера.
    function Test-OllamaPort {
        try {
            $c = New-Object Net.Sockets.TcpClient
            $c.Connect('127.0.0.1', 11434)
            $c.Close()
            return $true
        } catch { return $false }
    }

    # ------------------------------------------------------------------ шаг 2
    Write-Step '[2/7] Запуск сервера Ollama'
    if (-not (Test-OllamaPort)) {
        Write-Host '    Сервер не отвечает — запускаю ollama serve...'
        Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden
        $up = $false
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 1
            if (Test-OllamaPort) { $up = $true; break }
        }
        if (-not $up) { throw "Ollama не поднялся на $BaseUrl за 30 секунд." }
    }
    Write-Ok "Сервер отвечает: $BaseUrl"

    # ------------------------------------------------------------------ шаг 3
    Write-Step '[3/7] Выбор и скачивание модели под вашу RAM'
    if ($Model -ne '') {
        $candidates = @($Model)
        Write-Ok "Модель задана вручную: $Model"
    } elseif ($ramGB -ge 32) {
        $candidates = @('qwen3.8:27b', 'qwen3:32b', 'qwen3:14b', 'qwen3:8b')
    } elseif ($ramGB -ge 16) {
        $candidates = @('qwen3:14b', 'qwen3:8b', 'qwen3:4b')
    } elseif ($ramGB -ge 8) {
        $candidates = @('qwen3:8b', 'qwen3:4b', 'qwen3:1.7b')
    } else {
        $candidates = @('qwen3:4b', 'qwen3:1.7b')
    }
    Write-Ok ("Кандидаты (по убыванию): " + ($candidates -join ', '))

    $pulled = $null
    foreach ($tag in $candidates) {
        Write-Host "    Скачиваю $tag (может занять 10-30 минут при первом запуске)..."
        & $ollama pull $tag
        if ($LASTEXITCODE -eq 0) { $pulled = $tag; break }
        Write-Wrn "Не удалось скачать $tag — пробую следующий вариант."
    }
    if (-not $pulled) {
        throw "Ни одна модель не скачалась. Проверьте доступ в интернет и повторите."
    }

    # Точный id, как его показывает ollama list (например, qwen3 -> qwen3:latest).
    $listOut = & $ollama list 2>$null | Out-String
    $resolved = $null
    foreach ($line in ($listOut -split "`n")) {
        $name = ($line -split '\s+')[0]
        if (-not $name -or $name -eq 'NAME') { continue }
        if ($name -eq $pulled) { $resolved = $name; break }
        if (-not $resolved -and $name -like "$pulled*") { $resolved = $name }
    }
    if (-not $resolved) { $resolved = $pulled }
    Write-Ok "Модель готова: $resolved"

    # ------------------------------------------------------------------ шаг 4
    Write-Step "[4/7] OLLAMA_CONTEXT_LENGTH=$ContextLength и перезапуск Ollama"
    [Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', [string]$ContextLength, 'User')
    $env:OLLAMA_CONTEXT_LENGTH = [string]$ContextLength
    if ($NoOllamaRestart) {
        Write-Wrn "Перезапуск пропущен (-NoOllamaRestart). Перезапустите Ollama вручную, иначе сервер будет работать со старым окном контекста."
    } else {
        Get-Process | Where-Object { $_.Name -like 'ollama*' } | Stop-Process -Force -ErrorAction SilentlyContinue
        $released = $false
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 1
            if (-not (Test-OllamaPort)) { $released = $true; break }
        }
        if (-not $released) {
            Write-Wrn "Порт 11434 не освободился (Ollama перезапущен другим процессом). Чтобы применить OLLAMA_CONTEXT_LENGTH, перезапустите Ollama вручную."
        } else {
            Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden
            $up = $false
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Seconds 1
                if (Test-OllamaPort) { $up = $true; break }
            }
            if ($up) { Write-Ok 'Ollama перезапущен с новым окном контекста.' }
            else { Write-Wrn 'Ollama не поднялся после перезапуска — запустите его вручную.' }
        }
    }

    # ------------------------------------------------------------------ шаг 5
    Write-Step "[5/7] Запись конфига: $DshHome\cordis.patch.yml"
    if (-not (Test-Path $DshHome)) {
        New-Item -ItemType Directory -Path $DshHome -Force | Out-Null
    }
    $patchPath = Join-Path $DshHome 'cordis.patch.yml'

    $entry = @"
# Записано free-mode/setup.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm')
# Бесплатный режим: локальная модель Ollama, без ключей и кредитов.
- id: llm-pi-ai
  config:
    providers:
      ollama:
        displayName: "Ollama (local, free)"
        apiKeyEnv: OLLAMA_API_KEY
        api: openai-completions
        baseURL: $BaseUrl/v1
        streamIdleTimeoutMs: 600000
        defaultContextWindow: $ContextLength
        defaultMaxTokens: $MaxTokens
        compat:
          supportsDeveloperRole: false
        models:
          - id: "$resolved"
            name: "Ollama $resolved (local)"
            contextWindow: $ContextLength
            maxTokens: $MaxTokens
            input: [text]

- id: agent-default-model
  config:
    provider: ollama
        model: "$resolved"
"@

    if (-not (Test-Path $patchPath)) {
        # Запись без BOM: и YAML, и dotenv-парсеры читают чистый UTF-8.
        [IO.File]::WriteAllText($patchPath, $entry + "`r`n", (New-Object Text.UTF8Encoding($false)))
        Write-Ok "Создан $patchPath"
    } else {
        $existing = Get-Content -Path $patchPath -Raw -ErrorAction SilentlyContinue
        if ($null -eq $existing) { $existing = '' }
        if ($existing -match 'id:\s*llm-pi-ai') {
            Write-Wrn "В $patchPath уже есть запись 'id: llm-pi-ai' — файл НЕ изменён, чтобы ничего не затереть. Объедините вручную по образцу free-mode\cordis.patch.yml (домашний патч имеет приоритет над патчем профиля)."
        } else {
            $sep = ""
            if ($existing.TrimEnd() -ne '') { $sep = "`r`n`r`n" }
            [IO.File]::AppendAllText($patchPath, $sep + $entry + "`r`n", (New-Object Text.UTF8Encoding($false)))
            Write-Ok "Дописан провайдер ollama в существующий $patchPath"
        }
    }

    # Предупреждения о конфликтах, которые скрипт намеренно не трогает.
    $profilePatches = Get-ChildItem -Path (Join-Path $DshHome 'profiles') -Filter 'cordis.patch.yml' -Recurse -ErrorAction SilentlyContinue
    foreach ($pp in $profilePatches) {
        if ((Get-Content $pp.FullName -Raw) -match 'id:\s*llm-pi-ai') {
            Write-Wrn "Профильный патч $($pp.FullName) содержит 'llm-pi-ai' — он будет ПЕРЕКРЫТ домашним патчем (приоритет: home > profile)."
        }
    }
    $legacy = Join-Path $DshHome 'settings.yaml'
    if (Test-Path $legacy) {
        Write-Wrn "Найден устаревший $legacy — при первом запуске dsh импортирует его в профиль. Рекомендуется удалить/переименовать его после первого запуска."
    }

    # ------------------------------------------------------------------ шаг 6
    Write-Step "[6/7] Ключ-заглушка в $DshHome\.env"
    $envPath = Join-Path $DshHome '.env'
    $needLine = $true
    if (Test-Path $envPath) {
        $envContent = Get-Content -Path $envPath -Raw -ErrorAction SilentlyContinue
        if ($null -eq $envContent) { $envContent = '' }
        if ($envContent -match '(?m)^\s*OLLAMA_API_KEY=') { $needLine = $false }
    }
    if ($needLine) {
        $line = 'OLLAMA_API_KEY=ollama'
        if ((Test-Path $envPath) -and ((Get-Item $envPath).Length -gt 0)) {
            $raw = [IO.File]::ReadAllText($envPath)
            if (-not $raw.EndsWith("`n")) { $line = "`r`n" + $line }
        }
        # Без BOM: иначе парсер увидит ключ с мусорным префиксом, и dsh выдаст MISSING_CREDENTIAL.
        [IO.File]::AppendAllText($envPath, $line + "`r`n", (New-Object Text.UTF8Encoding($false)))
        Write-Ok "Добавлена строка OLLAMA_API_KEY=ollama (заглушка для dsh; Ollama её не проверяет)"
    } else {
        Write-Ok 'OLLAMA_API_KEY уже присутствует — не трогаю'
    }

    # ------------------------------------------------------------------ шаг 7
    if ($SkipProbe) {
        Write-Step '[7/7] Проверка инференса пропущена (-SkipProbe)'
    } else {
        Write-Step '[7/7] Проверка: реальный запрос к модели (протокол dsh)'
        $probeOk = $false
        $probeErr = ''
        for ($try = 1; $try -le 3 -and -not $probeOk; $try++) {
            try {
                $body = @{
                    model      = $resolved
                    messages   = @(@{ role = 'user'; content = 'Ответь одним словом: ок' })
                    max_tokens = 16
                    stream     = $false
                } | ConvertTo-Json -Depth 6
                $resp = Invoke-RestMethod -Uri "$BaseUrl/v1/chat/completions" -Method Post `
                    -Headers @{ Authorization = 'Bearer ollama' } `
                    -ContentType 'application/json' -Body $body -TimeoutSec 180
                $text = ''
                if ($resp -and $resp.choices -and $resp.choices.Count -gt 0) {
                    $text = [string]$resp.choices[0].message.content
                }
                if ($text.Trim() -ne '') {
                    $probeOk = $true
                    Write-Ok "Модель ответила: $($text.Trim())"
                } else {
                    $probeErr = 'пустой ответ'
                }
            } catch {
                $probeErr = $_.Exception.Message
                Write-Wrn "Попытка $try не удалась: $probeErr"
                Start-Sleep -Seconds 5
            }
        }
        if (-not $probeOk) {
            Write-Wrn "Инференс не подтверждён ($probeErr). Проверьте: ollama list, ollama serve, и что модель '$resolved' скачана."
        }
    }

    # ------------------------------------------------------------------ итог
    Write-Host ''
    Write-Host '==================== ГОТОВО: БЕСПЛАТНЫЙ РЕЖИМ dsh ====================' -ForegroundColor Green
    Write-Host "  Провайдер : ollama -> $BaseUrl/v1 (только локально, в сеть ничего не уходит)"
    Write-Host "  Модель    : $resolved (уже выбрана по умолчанию в чате)"
    Write-Host "  Контекст  : $ContextLength / вывод $MaxTokens (OLLAMA_CONTEXT_LENGTH выставлен)"
    Write-Host "  Файлы     : $patchPath"
    Write-Host "              $envPath"
    Write-Host ''
    Write-Host '  Дальше: запустите «DeepSeek Harness.exe» — модель уже настроена.'
    Write-Host '  Смена модели: ollama pull <тег> -> правка id в cordis.patch.yml -> перезапуск dsh.'
    Write-Host '======================================================================'
    exit 0
} catch {
    Write-Host ''
    Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
