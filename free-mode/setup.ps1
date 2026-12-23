#Requires -Version 5.1
<#
  ============================================================================
  БЕСПЛАТНЫЙ И БЕЗЛИМИТНЫЙ РЕЖИМ dsh — автоматическая настройка.
  ============================================================================
  Поднимает локальную модель через Ollama: без API-ключей, аккаунтов,
  кредитов и квот. Все запросы идут на 127.0.0.1, наружу ничего не уходит.
  После настройки дефолтная модель dsh — локальная, поэтому ошибка
  «Нет доступного баланса / Квота запросов исчерпана» (облачный DeepSeek
  Account) не возникает: её даёт только облачная модель.

  Режимы:
    * Быстрый (по умолчанию): если всё уже настроено (сервер отвечает,
      есть модели, конфиг и ключ на месте, окно контекста совпало) —
      ничего не перезаписывает и не перезапускает, только проверка.
    * Полный (-Full): установка Ollama, скачивание модели, запись
      конфига, перезапуск Ollama для применения контекста.

  Запуск (из папки portable, рядом с DeepSeek Harness.exe):
      Start-Free-Mode.bat
  или вручную:
      powershell -ExecutionPolicy Bypass -File .\free-mode\setup.ps1 -Launch

  Параметры:
      -Model <тег>         точный тег модели (по умолчанию — подбор по RAM)
      -ContextLength <N>   окно контекста (по умолчанию 32768)
      -MaxTokens <N>       максимум вывода (по умолчанию 8192)
      -DshHome <путь>      каталог dsh (по умолчанию %USERPROFILE%\.dsh
                           или $DSH_HOME, если задан)
      -Full                принудительный полный проход настройки
      -Launch              запустить DeepSeek Harness.exe после настройки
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
    [switch]$Full,
    [switch]$Launch,
    [switch]$NoOllamaInstall,
    [switch]$NoOllamaRestart,
    [switch]$SkipProbe
)

$ErrorActionPreference = 'Stop'
$BaseUrl = 'http://127.0.0.1:11434'

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "    OK: $Text" -ForegroundColor Green }
function Write-Wrn([string]$Text)  { Write-Host "    ВНИМАНИЕ: $Text" -ForegroundColor Yellow }

function Test-OllamaPort {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $c.Connect('127.0.0.1', 11434)
        $c.Close()
        return $true
    } catch { return $false }
}

function Get-OllamaExe {
    # 1) Портативная Ollama из состава сборки: <папка распаковки>\ollama\ollama.exe
    #    (рядом с free-mode\) — приоритет: ничего устанавливать не нужно.
    $portable = Join-Path (Split-Path $PSScriptRoot -Parent) 'ollama\ollama.exe'
    if (Test-Path $portable) { return $portable }
    # 2) Установленная в системе (PATH либо стандартные пути).
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    # Стандартные места установки: per-user и machine-wide.
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
        (Join-Path $env:ProgramFiles 'Ollama\ollama.exe'),
        'C:\Program Files\Ollama\ollama.exe',
        'C:\Program Files (x86)\Ollama\ollama.exe'
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path $p)) { return $p }
    }
    return $null
}

# Вызов нативной команды без риска NativeCommandError при ErrorActionPreference=Stop:
# stderr нативных утилит (winget/ollama) при перенаправлении иначе превращается
# в исключение и роняет скрипт.
function Invoke-Native([scriptblock]$Block) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Block } finally { $ErrorActionPreference = $prev }
}

# Прогон одного проверочного запроса (тот же протокол, что у dsh).
function Invoke-InferenceProbe([string]$Tag, [int]$Attempts, [int]$TimeoutSec) {
    $probeOk = $false
    $probeErr = ''
    for ($try = 1; $try -le $Attempts -and -not $probeOk; $try++) {
        try {
            $body = @{
                model      = $Tag
                messages   = @(@{ role = 'user'; content = 'Ответь одним словом: ок' })
                max_tokens = 16
                stream     = $false
            } | ConvertTo-Json -Depth 6
            $resp = Invoke-RestMethod -Uri "$BaseUrl/v1/chat/completions" -Method Post `
                -Headers @{ Authorization = 'Bearer ollama' } `
                -ContentType 'application/json' -Body $body -TimeoutSec $TimeoutSec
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
            if ($try -lt $Attempts) {
                Write-Wrn "Попытка $try не удалась: $probeErr — повтор через 5 сек..."
                Start-Sleep -Seconds 5
            }
        }
    }
    return @{ Ok = $probeOk; Err = $probeErr }
}

# Точный id модели из `ollama list` (например, qwen3 -> qwen3:latest).
function Resolve-ModelTag([string]$Exe, [string]$Preferred) {
    $listOut = Invoke-Native { & $Exe list 2>$null } | Out-String
    $first = $null
    foreach ($line in ($listOut -split "`n")) {
        $name = ($line -split '\s+')[0]
        if (-not $name -or $name -eq 'NAME') { continue }
        if (-not $first) { $first = $name }
        if ($Preferred -and $name -eq $Preferred) { return $name }
    }
    if ($Preferred) {
        foreach ($line in ($listOut -split "`n")) {
            $name = ($line -split '\s+')[0]
            if ($name -and $name -ne 'NAME' -and $name -like "$Preferred*") { return $name }
        }
        return $Preferred
    }
    return $first
}

function Start-OllamaServer([string]$Exe) {
    Start-Process -FilePath $Exe -ArgumentList 'serve' -WindowStyle Hidden
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        if (Test-OllamaPort) { return $true }
    }
    return $false
}

function Restart-OllamaServer([string]$Exe) {
    Get-Process | Where-Object { $_.Name -like 'ollama*' } | Stop-Process -Force -ErrorAction SilentlyContinue
    $released = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 1
        if (-not (Test-OllamaPort)) { $released = $true; break }
    }
    if (-not $released) {
        Write-Wrn "Порт 11434 не освободился (Ollama перезапущен другим процессом). Чтобы применить OLLAMA_CONTEXT_LENGTH, перезапустите Ollama вручную."
        return $false
    }
    if (Start-OllamaServer $Exe) {
        Write-Ok 'Ollama перезапущен с новым окном контекста.'
        return $true
    }
    Write-Wrn 'Ollama не поднялся после перезапуска — запустите его вручную.'
    return $false
}

try {
    # --------------------------------------------------------------- транскрипт
    # Полный лог запуска (консоль + файл) для диагностики: free-mode\last-run.log
    $transcriptOn = $false
    try {
        $logPath = Join-Path $PSScriptRoot 'last-run.log'
        Start-Transcript -Path $logPath -Force | Out-Null
        $transcriptOn = $true
        Write-Step "Лог запуска: $logPath"
    } catch {
        Write-Wrn "Лог не открылся ($($_.Exception.Message)) — продолжаю без него."
    }

    # ------------------------------------------------------------------ шаг 0
    Write-Step '[0] Проверка окружения'
    if ($DshHome -eq '') {
        if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
        else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
    }
    $patchPath = Join-Path $DshHome 'cordis.patch.yml'
    $envPath = Join-Path $DshHome '.env'
    Write-Ok "DSH_HOME: $DshHome"

    # ------------------------------------------------------- определение режима
    # Быстрый проход: сервер отвечает, есть модели, конфиг с провайдером ollama,
    # ключ-заглушка на месте и окно контекста уже выставлено.
    $serverUp = Test-OllamaPort
    $configReady = (Test-Path $patchPath) -and ((Get-Content $patchPath -Raw -ErrorAction SilentlyContinue) -match 'id:\s*llm-pi-ai')
    $keyReady = (Test-Path $envPath) -and ((Get-Content $envPath -Raw -ErrorAction SilentlyContinue) -match '(?m)^\s*OLLAMA_API_KEY=')
    $userCtx = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User')
    $ctxReady = ($userCtx -eq [string]$ContextLength)
    $fast = (-not $Full) -and $serverUp -and $configReady -and $keyReady -and $ctxReady

    $ollama = Get-OllamaExe

    if ($fast) {
        # ---------------------------------------------------------- быстрый путь
        Write-Step '[быстро] Всё уже настроено — пропускаю установку и запись'
        if (-not $ollama) { throw 'Ollama не найден, но конфиг настроен. Запустите с параметром -Full.' }
        Write-Ok "Ollama: $ollama; конфиг и ключ на месте; OLLAMA_CONTEXT_LENGTH=$ContextLength"

        # Есть ли вообще модели (удаление одной модели не должно ломать путь).
        $listOut = Invoke-Native { & $ollama list 2>$null } | Out-String
        $hasModels = $false
        foreach ($line in ($listOut -split "`n")) {
            $name = ($line -split '\s+')[0]
            if ($name -and $name -ne 'NAME') { $hasModels = $true; break }
        }
        if (-not $hasModels) { throw 'Модели Ollama не найдены. Запустите с параметром -Full.' }

        $resolved = Resolve-ModelTag $ollama $Model
        Write-Ok "Модель: $resolved"

        if (-not $SkipProbe) {
            Write-Step '[быстро] Проверка инференса'
            $probe = Invoke-InferenceProbe $resolved 1 120
            if (-not $probe.Ok) { throw "Инференс не отвечает ($($probe.Err)). Запустите с параметром -Full." }
        }
    } else {
        # ------------------------------------------------------------ полный путь
        if ($Full) { Write-Step '[полный] Принудительная настройка (-Full)' }
        else { Write-Step '[настройка] Обнаружены недостающие элементы — полная настройка' }
        $ramGB = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
        Write-Ok "RAM: $ramGB ГБ"

        # --- шаг 1: Ollama
        Write-Step '[1/6] Поиск/установка Ollama'
        if (-not $ollama) {
            if ($NoOllamaInstall) {
                throw "Ollama не найден. Установите: https://ollama.com/download/windows и повторите запуск."
            }
            $installed = $false
            $winget = Get-Command winget -ErrorAction SilentlyContinue
            if ($winget) {
                Write-Host '    Установка Ollama через winget...'
                Invoke-Native { & winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements }
                if ($LASTEXITCODE -eq 0) { $installed = $true }
                else { Write-Wrn "winget завершился с кодом $LASTEXITCODE — пробую прямую загрузку установщика." }
            } else {
                Write-Wrn 'winget не найден — скачиваю установщик Ollama напрямую (официальный GitHub Releases).'
            }
            if (-not $installed) {
                # Фолбэк без winget: официальный latest-редирект Ollama.
                $setupUrl = 'https://github.com/ollama/ollama/releases/latest/download/OllamaSetup.exe'
                $setupPath = Join-Path $env:TEMP 'OllamaSetup.exe'
                Write-Host "    Загрузка установщика (~300-700 МБ, один раз): $setupUrl"
                $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
                if ($curl) {
                    Invoke-Native { & curl.exe -L --retry 3 --connect-timeout 30 -o $setupPath $setupUrl }
                } else {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $setupUrl -OutFile $setupPath -UseBasicParsing
                }
                if ((-not (Test-Path $setupPath)) -or ((Get-Item $setupPath).Length -lt 50MB)) {
                    throw "Не удалось скачать установщик Ollama. Скачайте вручную: https://ollama.com/download/windows и повторите запуск (скрипт подхватит уже установленный Ollama)."
                }
                Write-Ok "Установщик загружен: $setupPath"
                Write-Host '    Установка Ollama (если появится мастер установки — следуйте его шагам)...'
                Start-Process -FilePath $setupPath -ArgumentList '/S' -Wait -PassThru | Out-Null
                $ollama = Get-OllamaExe
                if (-not $ollama) {
                    # Тихий режим не сработал — обычный мастер.
                    Write-Wrn 'Тихий режим не подтвердился — открываю мастер установки Ollama.'
                    Start-Process -FilePath $setupPath -Wait
                    $ollama = Get-OllamaExe
                }
            } else {
                $ollama = Get-OllamaExe
            }
            if (-not $ollama) { throw "Ollama не установлен. Скачайте вручную: https://ollama.com/download/windows и повторите запуск." }
        }
        Write-Ok "Ollama: $ollama"

        # --- шаг 2: сервер
        Write-Step '[2/6] Сервер Ollama'
        if (-not (Test-OllamaPort)) {
            Write-Host '    Сервер не отвечает — запускаю ollama serve...'
            if (-not (Start-OllamaServer $ollama)) { throw "Ollama не поднялся на $BaseUrl за 30 секунд." }
        }
        Write-Ok "Сервер отвечает: $BaseUrl"

        # --- шаг 3: модель
        Write-Step '[3/6] Модель под вашу RAM'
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

        # Уже скачанная модель из кандидатов — без pull (быстрый повторный прогон).
        $listOut = Invoke-Native { & $ollama list 2>$null } | Out-String
        $installed = @()
        foreach ($line in ($listOut -split "`n")) {
            $name = ($line -split '\s+')[0]
            if ($name -and $name -ne 'NAME') { $installed += $name }
        }
        $pulled = $null
        foreach ($tag in $candidates) {
            foreach ($have in $installed) {
                if ($have -eq $tag -or $have -like "$tag*") { $pulled = $have; break }
            }
            if ($pulled) { break }
        }
        if ($pulled) {
            Write-Ok "Уже установлена: $pulled — скачивание не требуется"
        } else {
            foreach ($tag in $candidates) {
                Write-Host "    Скачиваю $tag (может занять 10-30 минут при первом запуске)..."
                Invoke-Native { & $ollama pull $tag }
                if ($LASTEXITCODE -eq 0) { $pulled = $tag; break }
                Write-Wrn "Не удалось скачать $tag — пробую следующий вариант."
            }
        }
        if (-not $pulled) { throw "Ни одна модель не скачалась. Проверьте доступ в интернет и повторите." }
        $resolved = Resolve-ModelTag $ollama $pulled
        Write-Ok "Модель готова: $resolved"

        # --- шаг 4: контекст + перезапуск (только когда ctx реально меняется)
        Write-Step "[4/6] OLLAMA_CONTEXT_LENGTH=$ContextLength"
        if (-not $ctxReady) {
            [Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', [string]$ContextLength, 'User')
            $env:OLLAMA_CONTEXT_LENGTH = [string]$ContextLength
            if ($NoOllamaRestart) {
                Write-Wrn "Перезапуск пропущен (-NoOllamaRestart). Перезапустите Ollama вручную, иначе сервер работает со старым окном контекста."
            } else {
                Restart-OllamaServer $ollama | Out-Null
            }
        } else {
            Write-Ok 'Переменная окружения уже установлена — перезапуск не требуется'
        }

        # --- шаг 5: запись конфига (merge-safe)
        Write-Step "[5/6] Конфиг: $patchPath"
        if (-not (Test-Path $DshHome)) {
            New-Item -ItemType Directory -Path $DshHome -Force | Out-Null
        }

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
            [IO.File]::WriteAllText($patchPath, $entry + "`r`n", (New-Object Text.UTF8Encoding($false)))
            Write-Ok "Создан $patchPath"
        } else {
            $existing = Get-Content -Path $patchPath -Raw -ErrorAction SilentlyContinue
            if ($null -eq $existing) { $existing = '' }
            if ($existing -match 'id:\s*llm-pi-ai') {
                Write-Wrn "В $patchPath уже есть запись 'id: llm-pi-ai' — файл НЕ изменён, чтобы ничего не затереть. Объедините вручную по образцу free-mode\cordis.patch.yml."
            } else {
                $sep = ""
                if ($existing.TrimEnd() -ne '') { $sep = "`r`n`r`n" }
                [IO.File]::AppendAllText($patchPath, $sep + $entry + "`r`n", (New-Object Text.UTF8Encoding($false)))
                Write-Ok "Дописан провайдер ollama в существующий $patchPath"
            }
        }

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

        # --- шаг 6: ключ-заглушка (merge-safe, без BOM)
        Write-Step "[6/6] Ключ-заглушка в $envPath"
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

        # --- проверка инференса
        if ($SkipProbe) {
            Write-Step '[проверка] Пропущена (-SkipProbe)'
        } else {
            Write-Step '[проверка] Реальный запрос к модели (протокол dsh)'
            $probe = Invoke-InferenceProbe $resolved 3 180
            if (-not $probe.Ok) {
                Write-Wrn "Инференс не подтверждён ($($probe.Err)). Проверьте: ollama list, ollama serve, что модель '$resolved' скачана."
            }
        }
    }

    # --------------------------------------------------------------- запуск dsh
    $exe = Join-Path (Split-Path $PSScriptRoot -Parent) 'DeepSeek Harness.exe'
    if ($Launch) {
        if (Test-Path $exe) {
            Write-Step 'Запуск DeepSeek Harness.exe'
            Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe -Parent)
            Write-Ok 'Приложение запущено — модель по умолчанию локальная, без баланса и квот.'
        } else {
            Write-Wrn "DeepSeek Harness.exe не найден рядом с free-mode ($exe) — запустите приложение вручную."
        }
    }

    # ------------------------------------------------------------------- итог
    Write-Host ''
    Write-Host '==================== ГОТОВО: БЕСПЛАТНЫЙ РЕЖИМ dsh ====================' -ForegroundColor Green
    Write-Host "  Провайдер : ollama -> $BaseUrl/v1 (только локально, в сеть ничего не уходит)"
    Write-Host '  Квоты     : не используются — задачи идут в локальную модель'
    Write-Host "  Файлы     : $patchPath"
    Write-Host "              $envPath"
    if (-not $Launch) {
        Write-Host ''
        Write-Host '  Дальше: запустите «DeepSeek Harness.exe» или Start-Free-Mode.bat.'
    }
    Write-Host '======================================================================'
    if ($transcriptOn) { try { Stop-Transcript | Out-Null } catch { } }
    exit 0
} catch {
    Write-Host ''
    Write-Host "ОШИБКА: $($_.Exception.Message)" -ForegroundColor Red
    if ($transcriptOn) { try { Stop-Transcript | Out-Null } catch { } }
    exit 1
}
