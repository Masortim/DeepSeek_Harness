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

  Модель подбирается под конкретный компьютер: скрипт смотрит RAM,
  видеокарту, процессор и диск, скачивает подходящую модель и замеряет её
  настоящую скорость. Если модель оказалась медленной, берёт более лёгкую.
  Логика подбора и каталог моделей - в free-mode-lib.ps1.

  Режимы:
    * Быстрый (по умолчанию): модель уже подобрана для этого железа, конфиг
      и ключ на месте - ничего не меняет, только проверка.
    * Полный (-Full или автоматически: первый запуск, сменилось железо,
      обновился каталог моделей): подбор, скачивание, замер, запись конфига.

    * Облачный (-Cloud, Start-Cloud-Mode.bat): модели в облаке Ollama. Нужен
      аккаунт ollama.com, оплата по его тарифу; запросы уходят в интернет.
      Локальная модель не скачивается. Вернуться: Start-Free-Mode.bat.

  Запуск (из папки portable, рядом с DeepSeek Harness.exe):
      Start-Free-Mode.bat
  или вручную:
      powershell -ExecutionPolicy Bypass -File .\free-mode\setup.ps1 -Launch

  Параметры:
      -Model <тег>         точный тег модели вместо автоподбора; выбор
                           запоминается, вернуть автоподбор: -Full
      -Cloud               облачный режим вместо локальной модели
      -CloudModel <имя>    облачная модель без вопроса при запуске (включает
                           -Cloud; запоминается): minimax-m3.1-flash:cloud
      -SignInTimeoutSec    сколько ждать входа в аккаунт (по умолчанию 600)
      -DryRun              показать ресурсы ПК и выбор модели, ничего не меняя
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
    [switch]$DryRun,
    [switch]$Cloud,
    [string]$CloudModel = '',
    [int]$SignInTimeoutSec = 600,
    [switch]$Launch,
    [switch]$NoOllamaInstall,
    [switch]$NoOllamaRestart,
    [switch]$SkipProbe
)

$ErrorActionPreference = 'Stop'
$BaseUrl = 'http://127.0.0.1:11434'
# С этой скорости генерации размышления локальной модели включены по умолчанию.
$ThinkMinTps = 25
if ($CloudModel) { $Cloud = $true }
. (Join-Path $PSScriptRoot 'free-mode-lib.ps1')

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
                max_tokens = 32
                stream     = $false
                # Иначе весь лимит уйдёт на размышления и ответ будет пустым.
                reasoning_effort = 'none'
            } | ConvertTo-Json -Depth 6
            $resp = Invoke-RestMethod -Uri "$BaseUrl/v1/chat/completions" -Method Post `
                -Headers @{ Authorization = 'Bearer ollama' } `
                -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec $TimeoutSec
            $text = ''
            if ($resp -and $resp.choices -and $resp.choices.Count -gt 0) {
                $text = [string]$resp.choices[0].message.content
            }
            # PowerShell 5.1 читает JSON без charset как Latin-1, а это UTF-8.
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                $text = [Text.Encoding]::UTF8.GetString([Text.Encoding]::GetEncoding(28591).GetBytes($text))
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

# Точные теги скачанных моделей (сервер должен отвечать).
function Get-InstalledModels {
    try { return @((Invoke-RestMethod -Uri "$BaseUrl/api/tags" -TimeoutSec 15).models | ForEach-Object { $_.name }) }
    catch { return @() }
}

function Test-ModelCanThink([string]$Tag) {
    try {
        $body = @{ model = $Tag } | ConvertTo-Json
        $info = Invoke-RestMethod -Uri "$BaseUrl/api/show" -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 30
        return (@($info.capabilities) -contains 'thinking')
    } catch { return $false }
}

# Реальная скорость модели на этом ПК: чтение промпта и генерация, токенов/с.
function Measure-ModelSpeed([string]$Tag) {
    # Случайное начало: иначе сервер возьмёт промпт из кэша и замер соврёт.
    $lines = @("Session $([guid]::NewGuid())")
    for ($i = 1; $i -le 40; $i++) { $lines += "Record ${i}: the build finished with status $($i * 37 % 11), next check is planned in $($i * 13) minutes." }
    $lines += 'Write a detailed story about these records.'
    $body = @{
        model = $Tag; prompt = ($lines -join "`n"); stream = $false; think = $false
        options = @{ num_predict = 64 }
    } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-RestMethod -Uri "$BaseUrl/api/generate" -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 900
        $read = [double]$r.prompt_eval_count - [double]$r.prompt_eval_cached_count
        $loaded = @((Invoke-RestMethod -Uri "$BaseUrl/api/ps" -TimeoutSec 15).models | Where-Object { $_.name -eq $Tag })
        $gpuShare = 0.0
        if ($loaded.Count -gt 0 -and $loaded[0].size -gt 0) { $gpuShare = [double]$loaded[0].size_vram / [double]$loaded[0].size }
        return [pscustomobject]@{
            Ok = $true; Error = ''; GpuShare = $gpuShare
            PromptTps = $read / ([double]$r.prompt_eval_duration / 1e9)
            GenTps = [double]$r.eval_count / ([double]$r.eval_duration / 1e9)
        }
    } catch {
        return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; GpuShare = 0.0; PromptTps = 0.0; GenTps = 0.0 }
    }
}

function Write-HardwareReport([object]$Hardware) {
    Write-Ok "Процессор: $($Hardware.Cpu), ядер: $($Hardware.Cores)"
    $speed = ''
    if ($Hardware.MemoryMTs -gt 0) { $speed = ", $($Hardware.MemoryMTs) МТ/с, модулей: $($Hardware.MemoryModules)" }
    Write-Ok "RAM: $($Hardware.RamGB) ГБ (свободно сейчас: $($Hardware.FreeRamGB) ГБ$speed)"
    if ($Hardware.Gpus.Count -eq 0) { Write-Ok 'Видеокарта: не найдена, расчёт на процессоре' }
    foreach ($gpu in $Hardware.Gpus) {
        if ($gpu.Usable) { Write-Ok "Видеокарта: $($gpu.Name), VRAM $($gpu.VramGB) ГБ" }
        elseif ($gpu.Vendor -eq 'NVIDIA' -or $gpu.Name -match 'NVIDIA') { Write-Wrn "Видеокарта $($gpu.Name) не будет использована: $($gpu.Note). Обновите драйвер: https://www.nvidia.com/drivers" }
        else { Write-Ok "Видеокарта: $($gpu.Name) - $($gpu.Note), расчёт на процессоре" }
    }
    if ($null -ne $Hardware.DiskFreeGB) { Write-Ok "Диск для моделей ($($Hardware.ModelsDir)): свободно $($Hardware.DiskFreeGB) ГБ" }
}

function Format-Speed([double]$PromptTps, [double]$GenTps) {
    $wait = [math]::Round((Get-FirstAnswerSec $PromptTps $GenTps))
    return "генерация $([math]::Round($GenTps, 1)) ток/с, чтение $([math]::Round($PromptTps)) ток/с, первый ответ в новом чате ~$wait с"
}

function Write-CandidateReport([object[]]$Candidates) {
    foreach ($c in $Candidates) {
        $place = 'процессор'
        if ($c.GpuShare -ge 1) { $place = 'видеокарта' }
        elseif ($c.GpuShare -gt 0) { $place = "видеокарта $([math]::Round($c.GpuShare * 100))% + процессор" }
        Write-Host "      $($c.Tag) [$($c.FileGB) ГБ, $place]: $(Format-Speed $c.PromptTps $c.GenTps)"
    }
}

# Скачивает модель, если её ещё нет. $true - модель на месте.
function Install-Model([string]$Exe, [string]$Tag) {
    if ((Get-InstalledModels) -contains $Tag) {
        Write-Ok "Уже скачана: $Tag"
        return $true
    }
    Write-Host "    Скачиваю $Tag..."
    Invoke-Native { & $Exe pull $Tag } | Out-Host
    return ((Get-InstalledModels) -contains $Tag)
}

# Подбор: скачать лучшую по оценке модель и замерить. Медленная - перейти к более
# лёгкой, намного быстрее оценки - попробовать сильнее. Возвращает тег и замер.
function Find-BestModel([string]$Exe, [object]$Hardware) {
    $before = @(Get-InstalledModels)
    $exclude = @()
    $tried = @()
    $promptFactor = 1.0
    $genFactor = 1.0
    $chosen = $null

    $best = @(Select-ModelCandidates -Hardware $Hardware -Installed $before)[0]
    $unlimited = $Hardware.PSObject.Copy()
    $unlimited.DiskFreeGB = $null
    $ideal = @(Select-ModelCandidates -Hardware $unlimited)[0]
    if ($null -eq $best) { throw "Мало места на диске: свободно $($Hardware.DiskFreeGB) ГБ, нужно хотя бы $([math]::Ceiling($ideal.FileGB + 2)) ГБ для $($ideal.Tag)." }
    if ($ideal.Tag -ne $best.Tag) {
        Write-Wrn "Лучше подошла бы $($ideal.Tag), но для неё нужно $([math]::Ceiling($ideal.FileGB + 2)) ГБ на диске, а свободно $($Hardware.DiskFreeGB) ГБ. Можно удалить ненужные модели (ollama list, ollama rm <тег>) и запустить с -Full."
    }

    $stronger = $null
    while ($tried.Count -lt 4) {
        if ($stronger) {
            $next = $stronger
        } else {
            $candidates = @(Select-ModelCandidates -Hardware $Hardware -Installed (Get-InstalledModels) -Exclude $exclude -PromptFactor $promptFactor -GenFactor $genFactor)
            if ($candidates.Count -eq 0) { break }
            $next = $candidates[0]
            # После первого замера переходить на более медленный вариант смысла нет.
            if ($tried.Count -gt 0 -and $next.FirstAnswerSec -ge ($tried | Measure-Object FirstAnswerSec -Minimum).Minimum) { break }
        }
        $exclude += $next.Tag
        Write-Ok "Подходит: $($next.Tag) ($($next.FileGB) ГБ). Оценка: $(Format-Speed $next.PromptTps $next.GenTps)"
        $speed = $null
        $alreadyHere = (Get-InstalledModels) -contains $next.Tag
        if (Install-Model $Exe $next.Tag) {
            if (-not $alreadyHere -and $null -ne $Hardware.DiskFreeGB) { $Hardware.DiskFreeGB -= $next.FileGB }
            Write-Host '    Замеряю реальную скорость (до нескольких минут)...'
            $speed = Measure-ModelSpeed $next.Tag
            if (-not $speed.Ok) { Write-Wrn "Модель $($next.Tag) не запустилась: $($speed.Error)" }
        } else {
            Write-Wrn "Не удалось скачать $($next.Tag)."
        }
        if ($null -eq $speed -or -not $speed.Ok) {
            if ($chosen) { break }
            continue
        }
        Write-Ok "Замер: $(Format-Speed $speed.PromptTps $speed.GenTps); на видеокарте $([math]::Round($speed.GpuShare * 100))%"
        if ($Hardware.VramGB -ge 3.5 -and $speed.GpuShare -lt 0.01) {
            Write-Wrn 'Ollama не использует видеокарту (обычно нужен свежий драйвер) - подбираю модель для процессора.'
            $Hardware.VramGB = 0.0
            $entry = Get-ModelCatalog | Where-Object { $_.Tag -eq $next.Tag }
            $next = Get-ModelEstimate -Entry $entry -Hardware $Hardware
        }
        $result = [pscustomobject]@{
            Tag = $next.Tag; PromptTps = $speed.PromptTps; GenTps = $speed.GenTps
            FirstAnswerSec = (Get-FirstAnswerSec $speed.PromptTps $speed.GenTps)
        }
        $tried += $result
        # Насколько оценка ошиблась с этой моделью - настолько поправляем остальные.
        $promptFactor = [math]::Max(0.05, [math]::Min(3.0, $promptFactor * $speed.PromptTps / $next.PromptTps))
        $genFactor = [math]::Max(0.05, [math]::Min(3.0, $genFactor * $speed.GenTps / $next.GenTps))

        if (-not (Test-SpeedAcceptable $speed.PromptTps $speed.GenTps)) {
            if ($chosen) {
                Write-Wrn "$($next.Tag) всё же медленная - остаюсь на $($chosen.Tag)."
                break
            }
            Write-Wrn "$($next.Tag) для этого компьютера медленная - ищу модель полегче."
            $promptFactor = [math]::Min(1.0, $promptFactor)
            $genFactor = [math]::Min(1.0, $genFactor)
            continue
        }
        $firstTry = ($tried.Count -eq 1)
        $chosen = $result
        # Процессор оказался быстрее оценки - один раз пробуем модель сильнее.
        # Замер на видеокарте о скорости процессора не говорит, там не повышаем.
        if (-not $firstTry -or $next.GpuShare -gt 0) { break }
        $stronger = Select-ModelCandidates -Hardware $Hardware -Installed (Get-InstalledModels) -Exclude $exclude -PromptFactor $promptFactor -GenFactor $genFactor |
            Where-Object { $_.Rank -gt $next.Rank -and $_.GpuShare -eq 0 -and (Test-SpeedOnTarget $_) } | Select-Object -First 1
        if (-not $stronger) { break }
        Write-Ok "Компьютер быстрее, чем ожидалось: пробую более сильную $($stronger.Tag)."
    }
    if ($null -eq $chosen) { $chosen = $tried | Sort-Object FirstAnswerSec | Select-Object -First 1 }
    if ($null -eq $chosen) { throw 'Ни одна модель не скачалась и не запустилась. Проверьте интернет и свободное место на диске и повторите.' }

    # Убираем только то, что сами скачали в этом запуске и забраковали.
    foreach ($tag in $exclude) {
        if ($tag -ne $chosen.Tag -and $before -notcontains $tag -and (Get-InstalledModels) -contains $tag) {
            Invoke-Native { & $Exe rm $tag } | Out-Host
        }
    }
    return $chosen
}

# Итог подбора хранится рядом с конфигом: по нему работает быстрый запуск.
function Read-State([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return ([IO.File]::ReadAllText($Path) | ConvertFrom-Json) } catch { return $null }
}

# HTTP-запрос с кодом и телом ответа. Invoke-RestMethod в PowerShell 5.1 прячет
# тело ошибок (там адрес входа и причина отказа) и ломает UTF-8.
function Invoke-Http([string]$Method, [string]$Url, [object]$Body = $null, [int]$TimeoutSec = 30) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $response = $null
    try {
        $request = [Net.WebRequest]::Create($Url)
        $request.Method = $Method
        $request.Timeout = $TimeoutSec * 1000
        $request.ReadWriteTimeout = $TimeoutSec * 1000
        if ($request.RequestUri.IsLoopback) { $request.Proxy = $null }
        if ($Method -ne 'GET') {
            $bytes = [byte[]]@()
            if ($null -ne $Body) { $bytes = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 6 -Compress)) }
            $request.ContentType = 'application/json'
            $request.ContentLength = $bytes.Length
            $stream = $request.GetRequestStream()
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Close()
        }
        $response = $request.GetResponse()
    } catch {
        $e = $_.Exception
        while ($e -and $e -isnot [Net.WebException]) { $e = $e.InnerException }
        if (-not $e -or -not $e.Response) { return [pscustomobject]@{ Status = 0; Body = $null; Error = $_.Exception.Message } }
        $response = $e.Response
    }
    try {
        $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
    } finally { $response.Close() }
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json } catch { }
    $message = $text
    if ($parsed -and $parsed.error) {
        $message = $parsed.error
        if ($parsed.error -isnot [string]) { $message = $parsed.error.message }
    }
    return [pscustomobject]@{ Status = [int]$response.StatusCode; Body = $parsed; Error = [string]$message }
}

# Находит Ollama, при необходимости ставит. Возвращает путь к ollama.exe
# (поэтому вывод установщиков идёт в Out-Host, а не в результат функции).
function Install-Ollama {
    $found = Get-OllamaExe
    if ($found) { return $found }
    if ($NoOllamaInstall) {
        throw "Ollama не найден. Установите: https://ollama.com/download/windows и повторите запуск."
    }
    $installed = $false
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        Write-Host '    Установка Ollama через winget...'
        Invoke-Native { & winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements } | Out-Host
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
            Invoke-Native { & curl.exe -L --retry 3 --connect-timeout 30 -o $setupPath $setupUrl } | Out-Host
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
        $found = Get-OllamaExe
        if (-not $found) {
            # Тихий режим не сработал — обычный мастер.
            Write-Wrn 'Тихий режим не подтвердился — открываю мастер установки Ollama.'
            Start-Process -FilePath $setupPath -Wait
            $found = Get-OllamaExe
        }
    } else {
        $found = Get-OllamaExe
    }
    if (-not $found) { throw "Ollama не установлен. Скачайте вручную: https://ollama.com/download/windows и повторите запуск." }
    return $found
}

# Вход в аккаунт ollama.com: открывает страницу в браузере и ждёт подтверждения.
function Connect-OllamaAccount([int]$TimeoutSec) {
    $opened = $false
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $me = Invoke-Http 'POST' "$BaseUrl/api/me"
        if ($me.Status -eq 200 -and $me.Body.name) { return $me.Body }
        if ($me.Status -eq 404 -or $me.Status -eq 405) { throw 'Эта версия Ollama не умеет работать с облаком. Обновите её: https://ollama.com/download/windows' }
        if (-not $opened) {
            if ($me.Status -ne 401) { throw "Не удалось проверить аккаунт Ollama ($($me.Status) $($me.Error)). Проверьте интернет и повторите." }
            $url = [string]$me.Body.signin_url
            if ($url -notlike 'https://ollama.com/*') { throw 'Ollama не вернула адрес для входа. Выполните "ollama signin" и повторите.' }
            Write-Host '    Нужен вход в аккаунт Ollama. Открываю страницу в браузере - войдите и подтвердите подключение.'
            Write-Host "    Если страница не открылась: $url"
            try { Start-Process $url } catch { }
            Write-Host "    Жду подтверждения (до $TimeoutSec с)..."
            $opened = $true
        }
        if ((Get-Date) -ge $deadline) { throw 'Вход в аккаунт Ollama не подтверждён. Запустите ещё раз, когда будете готовы войти.' }
        Start-Sleep -Seconds 3
    }
}

# Облачные модели для dsh. Подробности запрашиваем, только если список изменился.
function Get-CloudCatalog([object]$Cached) {
    $list = Invoke-Http 'GET' 'https://ollama.com/api/tags'
    if ($list.Status -ne 200) {
        if ($Cached) {
            Write-Wrn 'Список облачных моделей сейчас недоступен - беру прошлый.'
            return @($Cached.models)
        }
        throw "Не удалось получить список облачных моделей ($($list.Status) $($list.Error)). Проверьте интернет и повторите."
    }
    $names = @(Select-CloudModelNames @($list.Body.models))
    if ($names.Count -eq 0) { throw 'В облаке Ollama не нашлось моделей с поддержкой инструментов.' }
    # Модели, которые пользователь добавил сам, остаются в списке.
    $custom = @()
    $listed = @()
    if ($Cached) {
        $custom = @($Cached.models | Where-Object { $_.custom -and $names -notcontains $_.name } | ForEach-Object { $_.name })
        $listed = @($Cached.models | Where-Object { -not $_.custom } | ForEach-Object { $_.name })
    }
    $sameList = $Cached -and ($listed -join ' ') -ceq ($names -join ' ')
    if ($sameList -and -not $Full -and @($Cached.models | Where-Object { -not $_.known }).Count -eq 0) { return @($Cached.models) }

    Write-Host "    Уточняю параметры моделей ($($names.Count))..."
    $models = @()
    foreach ($name in $names) {
        $show = Invoke-Http 'POST' "$BaseUrl/api/show" @{ model = (ConvertTo-CloudRef $name) }
        $info = $null
        if ($show.Status -eq 200) { $info = $show.Body }
        $models += New-CloudModel $name $info
    }
    foreach ($name in $custom) {
        $show = Invoke-Http 'POST' "$BaseUrl/api/show" @{ model = (ConvertTo-CloudRef $name) }
        if ($show.Status -eq 200) { $models += New-CloudModel $name $show.Body $true }
        elseif ($show.Status -ne 404) { $models += $Cached.models | Where-Object { $_.name -eq $name } }
    }
    return $models
}

# Модель по введённому имени: из списка, а если её там нет - прямо из облака.
# Возвращает Entry (описание модели) или Error (что сказать пользователю).
function Get-CloudModelByName([string]$Requested, [object[]]$Models) {
    $entry = $null
    $problem = ''
    $name = ConvertFrom-CloudRef $Requested
    $found = @(Find-CloudModelNames $Requested @($Models | ForEach-Object { $_.name }))
    if (-not $name) { $problem = "'$Requested' не похоже на имя модели. Пример: minimax-m3.1-flash:cloud" }
    elseif ($found.Count -eq 1) { $entry = $Models | Where-Object { $_.name -eq $found[0] } | Select-Object -First 1 }
    elseif ($found.Count -gt 1) { $problem = "Уточните модель: $(@($found | ForEach-Object { ConvertTo-CloudRef $_ }) -join ', ')" }
    else {
        $ref = ConvertTo-CloudRef $name
        $show = Invoke-Http 'POST' "$BaseUrl/api/show" @{ model = $ref }
        if ($show.Status -eq 404) { $problem = "Модели $ref нет в облаке Ollama. Все облачные модели: https://ollama.com/search?c=cloud" }
        elseif ($show.Status -ne 200) { $problem = "Не удалось проверить модель ${ref}: $($show.Status) $($show.Error)" }
        else {
            $missing = @('completion', 'tools', 'thinking' | Where-Object { @($show.Body.capabilities) -notcontains $_ })
            if ($missing.Count -gt 0) { $problem = "Модель $ref не подходит для dsh: не поддерживает $($missing -join ', ')." }
            else { $entry = New-CloudModel $name $show.Body $true }
        }
    }
    return [pscustomobject]@{ Entry = $entry; Error = $problem }
}

# Спрашивает модель. Enter (или запуск без клавиатуры) оставляет $Default.
function Read-CloudModel([object[]]$Models, [object]$Default) {
    Write-Host ''
    Write-Host '    Введите облачную модель Ollama, например minimax-m3.1-flash:cloud'
    Write-Host "    Просто Enter - $($Default.id)"
    foreach ($attempt in 1..5) {
        $typed = ''
        try { $typed = "$(Read-Host '    Модель')" } catch { }  # без клавиатуры Read-Host не вернёт ничего
        if (-not $typed.Trim()) { return $Default }
        $answer = Get-CloudModelByName $typed $Models
        if ($answer.Entry) { return $answer.Entry }
        Write-Wrn $answer.Error
    }
    throw 'Модель не выбрана. Запустите ещё раз.'
}

# Остаток на счёте - справочно, ошибка запуску не мешает.
function Write-CloudBalance {
    $balance = Invoke-Http 'GET' "$BaseUrl/api/balance"
    if ($balance.Status -ne 200) { return }
    $parts = @()
    if ($null -ne $balance.Body.included.balance_usd) { $parts += "по подписке `$$($balance.Body.included.balance_usd)" }
    if ($null -ne $balance.Body.purchased.balance_usd) { $parts += "купленные кредиты `$$($balance.Body.purchased.balance_usd)" }
    if ($parts.Count -gt 0) { Write-Ok "Остаток: $($parts -join ', ')" }
}

# Один короткий запрос: ловит нехватку кредитов до запуска приложения.
function Test-CloudModel([object]$Entry) {
    $r = Invoke-Http 'POST' "$BaseUrl/v1/chat/completions" @{
        model = $Entry.id; stream = $false; max_tokens = 32
        messages = @(@{ role = 'user'; content = 'Ответь одним словом: ок' })
    } 120
    if ($r.Status -eq 200) {
        Write-Ok "Модель $($Entry.name) отвечает"
        return
    }
    $hint = 'Попробуйте позже или другую модель: -CloudModel <имя>.'
    if ($r.Status -eq 401) { $hint = 'Войдите заново: ollama signout, затем повторите запуск.' }
    if ($r.Status -in 402, 403, 429) { $hint = 'Обычно это нехватка кредитов или тариф. Пополнить: https://ollama.com/settings, тарифы: https://ollama.com/pricing' }
    throw "Облако не приняло запрос к $($Entry.name): $($r.Status) $($r.Error). $hint Настройки dsh не изменены."
}

# Записывает блок в домашний патч dsh. $LocalTag и $CloudDefault задают, что
# попадёт в конфиг и что станет моделью по умолчанию. Возвращает результат записи.
function Write-DshConfig([string]$LocalTag, [bool]$CanThink, [bool]$ThinkByDefault, [object]$CloudState, [string]$CloudDefault) {
    if (-not (Test-Path $DshHome)) { New-Item -ItemType Directory -Path $DshHome -Force | Out-Null }
    $cloudModels = @()
    if ($CloudState) { $cloudModels = @($CloudState.models) }
    $block = New-FreeModeConfigBlock -Tag $LocalTag -BaseUrl $BaseUrl -ContextLength $ContextLength -MaxTokens $MaxTokens `
        -CanThink $CanThink -ThinkByDefault $ThinkByDefault -CloudModels $cloudModels -CloudDefault $CloudDefault
    $wanted = $LocalTag
    if ($CloudDefault) { $wanted = "$CloudDefault (провайдер ollama-cloud)" }
    $written = Set-FreeModeConfig $patchPath $block
    switch ($written) {
        'created'  { Write-Ok "Создан $patchPath" }
        'updated'  { Write-Ok "Обновлён блок free-mode в $patchPath (копия прежнего файла: $patchPath.bak)" }
        'appended' { Write-Ok "Дописан провайдер ollama в существующий $patchPath" }
        'same'     { Write-Ok "Конфиг уже настроен: $patchPath" }
        'manual'   { Write-Wrn "В $patchPath есть ваша собственная запись llm-pi-ai или agent-default-model — файл НЕ изменён. Чтобы dsh взял подобранную модель, впишите в него '$wanted' по образцу free-mode\cordis.patch.yml." }
    }
    foreach ($pp in @(Get-ChildItem -Path (Join-Path $DshHome 'profiles') -Filter 'cordis.patch.yml' -Recurse -ErrorAction SilentlyContinue)) {
        if ((Get-Content $pp.FullName -Raw) -match 'id:\s*llm-pi-ai') {
            Write-Wrn "Профильный патч $($pp.FullName) содержит 'llm-pi-ai' — он будет ПЕРЕКРЫТ домашним патчем (приоритет: home > profile)."
        }
    }
    $legacy = Join-Path $DshHome 'settings.yaml'
    if (Test-Path $legacy) {
        Write-Wrn "Найден устаревший $legacy — при первом запуске dsh импортирует его в профиль. Рекомендуется удалить/переименовать его после первого запуска."
    }
    return $written
}

# Ключ-заглушка для dsh (merge-safe, без BOM).
function Write-KeyStub {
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
}

function Save-State([string]$Path, [object]$State) {
    [IO.File]::WriteAllText($Path, ($State | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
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
    $statePath = Join-Path $DshHome 'free-mode.json'
    Write-Ok "DSH_HOME: $DshHome"

    $state = Read-State $statePath
    $cloudState = $null
    if ($state -and $state.cloud) { $cloudState = $state.cloud }

    if ($Cloud) {
        # -------------------------------------------------------- облачный режим
        if ($DryRun) { throw 'Параметр -DryRun относится к подбору локальной модели, с -Cloud он не работает.' }
        Write-Wrn 'Облачный режим платный: запросы dsh уходят на серверы Ollama и списываются с вашего аккаунта. Цены: https://ollama.com/pricing'

        Write-Step '[1/5] Сервер Ollama'
        $ollama = Install-Ollama
        if (-not (Test-OllamaPort)) {
            foreach ($name in 'OLLAMA_CONTEXT_LENGTH', 'OLLAMA_KEEP_ALIVE') {
                $value = [Environment]::GetEnvironmentVariable($name, 'User')
                if ($value) { [Environment]::SetEnvironmentVariable($name, $value, 'Process') }
            }
            if (-not (Start-OllamaServer $ollama)) { throw "Ollama не поднялся на $BaseUrl за 30 секунд." }
        }
        Write-Ok "Сервер отвечает: $BaseUrl"

        Write-Step '[2/5] Аккаунт Ollama'
        $account = Connect-OllamaAccount $SignInTimeoutSec
        Write-Ok "Вход выполнен: $($account.name), тариф: $($account.plan)"
        Write-CloudBalance

        Write-Step '[3/5] Облачные модели'
        $models = @(Get-CloudCatalog $cloudState)
        $names = @($models | ForEach-Object { $_.name })
        Write-Ok "Доступно моделей: $($names.Count) ($(@($models | ForEach-Object { $_.id }) -join ', '))"
        if ($CloudModel) {
            $answer = Get-CloudModelByName $CloudModel $models
            if (-not $answer.Entry) { throw $answer.Error }
            $entry = $answer.Entry
        } else {
            $default = ''
            if ($cloudState) {
                $default = $names | Where-Object { $_ -eq $cloudState.model } | Select-Object -First 1
                if (-not $default) { Write-Wrn "Модель $($cloudState.model) больше не доступна в облаке." }
            }
            if (-not $default) { $default = Get-DefaultCloudModelName $names }
            $entry = Read-CloudModel $models ($models | Where-Object { $_.name -eq $default } | Select-Object -First 1)
        }
        if ($names -notcontains $entry.name) { $models += $entry }
        $chosen = $entry.name
        Write-Ok "Выбрана модель: $($entry.id)"
        if (-not $SkipProbe) { Test-CloudModel $entry }

        Write-Step "[4/5] Конфиг: $patchPath"
        # Уже подобранная локальная модель остаётся в списке - бесплатный запасной вариант.
        $localTag = ''
        if ($state -and $state.model -and (Get-InstalledModels) -contains $state.model) { $localTag = $state.model }
        $canThink = $localTag -and (Test-ModelCanThink $localTag)
        $cloudState = [pscustomobject]@{ model = $chosen; models = $models }
        $written = Write-DshConfig $localTag $canThink ($canThink -and $state.genTps -ge $ThinkMinTps) $cloudState $entry.id
        if (-not $state) { $state = [pscustomobject]@{ model = ''; auto = $true } }
        $state | Add-Member -NotePropertyName cloud -NotePropertyValue $cloudState -Force
        $state | Add-Member -NotePropertyName configManual -NotePropertyValue ($written -eq 'manual') -Force
        Save-State $statePath $state

        Write-Step "[5/5] Ключ-заглушка в $envPath"
        Write-KeyStub
        $resolved = $entry.id
    } else {
    # --------------------------------------------------------- ресурсы компьютера
    Write-Step '[1/6] Ресурсы компьютера'
    $hardware = Get-HardwareProfile
    $fingerprint = $hardware.Fingerprint
    Write-HardwareReport $hardware

    if ($DryRun) {
        $installed = @()
        if (Test-OllamaPort) { $installed = Get-InstalledModels }
        $candidates = @(Select-ModelCandidates -Hardware $hardware -Installed $installed)
        Write-Step 'Модели по порядку предпочтения (оценка до замера)'
        if ($candidates.Count -eq 0) { Write-Wrn 'Не хватает места на диске даже для самой маленькой модели.' }
        Write-CandidateReport $candidates
        Write-Host '    Режим -DryRun: ничего не скачано и не изменено.'
        if ($transcriptOn) { try { Stop-Transcript | Out-Null } catch { } }
        exit 0
    }

    # ------------------------------------------------------- определение режима
    $ollama = Get-OllamaExe
    # Модель, заданная вручную через -Model, действует и в следующих запусках.
    if ($Model -eq '' -and -not $Full -and $state -and -not $state.auto) { $Model = $state.model }

    $userCtx = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User')
    $userKeep = [Environment]::GetEnvironmentVariable('OLLAMA_KEEP_ALIVE', 'User')
    $serverEnvReady = ($userCtx -eq [string]$ContextLength) -and $userKeep
    $modelReady = $state -and $state.model -and ($Model -eq '' -or $Model -eq $state.model) -and
        (-not $state.auto -or ($state.fingerprint -eq $fingerprint -and $state.catalog -eq $CatalogVersion))
    $fast = (-not $Full) -and $ollama -and $modelReady -and $serverEnvReady

    if ($fast) {
        # После перезагрузки ПК портативная Ollama не запущена - это не повод
        # проходить всю настройку заново.
        $env:OLLAMA_CONTEXT_LENGTH = $userCtx
        $env:OLLAMA_KEEP_ALIVE = $userKeep
        if (-not (Test-OllamaPort)) { Start-OllamaServer $ollama | Out-Null }
        if ((Get-InstalledModels) -notcontains $state.model) { $fast = $false }
    }

    if ($fast) {
        # ---------------------------------------------------------- быстрый путь
        Write-Step '[быстро] Модель уже подобрана для этого компьютера'
        $resolved = $state.model
        Write-Ok "Модель: $resolved"
        # Дописываем только недостающее. Чужую модель в конфиге оставил облачный
        # режим (или файл удалён): возвращаем локальную.
        if (-not $state.configManual -and (Get-ConfiguredModel $patchPath) -ne $resolved) {
            $canThink = Test-ModelCanThink $resolved
            $written = Write-DshConfig $resolved $canThink ($canThink -and $state.genTps -ge $ThinkMinTps) $cloudState ''
            $state | Add-Member -NotePropertyName configManual -NotePropertyValue ($written -eq 'manual') -Force
            Save-State $statePath $state
        }
        Write-KeyStub
        if (-not $SkipProbe) {
            Write-Step '[быстро] Проверка инференса'
            $probe = Invoke-InferenceProbe $resolved 1 300
            if (-not $probe.Ok) { throw "Инференс не отвечает ($($probe.Err)). Запустите с параметром -Full." }
        }
    } else {
        # ------------------------------------------------------------ полный путь
        if ($Full) { Write-Step '[полный] Принудительная настройка (-Full)' }
        else { Write-Step '[настройка] Подбираю модель под этот компьютер' }

        # --- шаг 2: Ollama
        Write-Step '[2/6] Поиск/установка Ollama'
        $ollama = Install-Ollama
        Write-Ok "Ollama: $ollama"

        # --- шаг 3: сервер и его настройки (до замера: он идёт с рабочим окном)
        Write-Step "[3/6] Сервер Ollama, OLLAMA_CONTEXT_LENGTH=$ContextLength"
        if (-not $serverEnvReady) {
            [Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', [string]$ContextLength, 'User')
            # По умолчанию модель выгружается через 5 минут простоя, и следующий
            # вопрос снова ждёт загрузку и чтение всего промпта.
            if (-not $userKeep) {
                $userKeep = '1h'
                [Environment]::SetEnvironmentVariable('OLLAMA_KEEP_ALIVE', $userKeep, 'User')
            }
        }
        $env:OLLAMA_CONTEXT_LENGTH = [string]$ContextLength
        $env:OLLAMA_KEEP_ALIVE = $userKeep
        if (-not (Test-OllamaPort)) {
            Write-Host '    Сервер не отвечает — запускаю ollama serve...'
            if (-not (Start-OllamaServer $ollama)) { throw "Ollama не поднялся на $BaseUrl за 30 секунд." }
        } elseif (-not $serverEnvReady) {
            if ($NoOllamaRestart) {
                Write-Wrn "Перезапуск пропущен (-NoOllamaRestart). Перезапустите Ollama вручную, иначе сервер работает со старым окном контекста."
            } else {
                Restart-OllamaServer $ollama | Out-Null
            }
        }
        Write-Ok "Сервер отвечает: $BaseUrl"

        # --- шаг 4: модель
        Write-Step '[4/6] Модель'
        if ($Model -ne '') {
            if ($Model -notmatch ':') { $Model = "${Model}:latest" }
            Write-Ok "Модель задана вручную: $Model (вернуть автоподбор: параметр -Full без -Model)"
            if (-not (Install-Model $ollama $Model)) { throw "Не удалось скачать $Model. Проверьте тег на https://ollama.com/library и доступ в интернет." }
            $speed = Measure-ModelSpeed $Model
            if ($speed.Ok) { Write-Ok "Замер: $(Format-Speed $speed.PromptTps $speed.GenTps)" }
            else { Write-Wrn "Замер не удался: $($speed.Error)" }
            $best = [pscustomobject]@{ Tag = $Model; PromptTps = $speed.PromptTps; GenTps = $speed.GenTps }
        } else {
            $best = Find-BestModel $ollama $hardware
        }
        $resolved = $best.Tag
        Write-Ok "Выбрана модель: $resolved"
        if (-not (Test-SpeedAcceptable $best.PromptTps $best.GenTps)) {
            Write-Wrn 'Для этого компьютера локальная модель будет медленной. Быстрее станет с видеокартой от 8 ГБ VRAM.'
        }

        # Размышления оставляем включёнными только там, где их почти не ждёшь.
        $canThink = Test-ModelCanThink $resolved
        $thinkByDefault = $canThink -and $best.GenTps -ge $ThinkMinTps
        if ($canThink -and -not $thinkByDefault) { Write-Ok 'Размышления по умолчанию выключены ради скорости (включаются в выборе модели dsh: high)' }

        # --- шаг 5: запись конфига (merge-safe)
        Write-Step "[5/6] Конфиг: $patchPath"
        $previous = Get-ConfiguredModel $patchPath
        $written = Write-DshConfig $resolved $canThink $thinkByDefault $cloudState ''
        if ($previous -and $previous -ne $resolved -and $written -eq 'updated' -and (Get-InstalledModels) -contains $previous) {
            Write-Ok "Прежняя модель $previous осталась на диске. Удалить: & `"$ollama`" rm $previous"
        }

        Save-State $statePath ([pscustomobject]@{
            model = $resolved; auto = ($Model -eq ''); fingerprint = $fingerprint; catalog = $CatalogVersion
            configManual = ($written -eq 'manual')
            genTps = [math]::Round($best.GenTps, 1); promptTps = [math]::Round($best.PromptTps, 1)
            cloud = $cloudState
        })

        # --- шаг 6: ключ-заглушка (merge-safe, без BOM)
        Write-Step "[6/6] Ключ-заглушка в $envPath"
        Write-KeyStub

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

    }

    # --------------------------------------------------------------- запуск dsh
    $exe = Join-Path (Split-Path $PSScriptRoot -Parent) 'DeepSeek Harness.exe'
    if ($Launch) {
        if (Test-Path $exe) {
            Write-Step 'Запуск DeepSeek Harness.exe'
            Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe -Parent)
            if ($Cloud) { Write-Ok 'Приложение запущено — модель по умолчанию облачная, оплата с аккаунта Ollama.' }
            else { Write-Ok 'Приложение запущено — модель по умолчанию локальная, без баланса и квот.' }
        } else {
            Write-Wrn "DeepSeek Harness.exe не найден рядом с free-mode ($exe) — запустите приложение вручную."
        }
    }

    # ------------------------------------------------------------------- итог
    Write-Host ''
    if ($Cloud) {
        Write-Host '================= ГОТОВО: ОБЛАЧНЫЕ МОДЕЛИ OLLAMA =================' -ForegroundColor Green
        Write-Host "  Модель    : $resolved"
        Write-Host "  Провайдер : ollama-cloud -> $BaseUrl/v1 -> ollama.com (запросы уходят в интернет)"
        Write-Host '  Оплата    : с аккаунта Ollama; расход: https://ollama.com/settings'
        Write-Host '  Бесплатно : вернуться к локальной модели - Start-Free-Mode.bat'
    } else {
        Write-Host '==================== ГОТОВО: БЕСПЛАТНЫЙ РЕЖИМ dsh ====================' -ForegroundColor Green
        Write-Host "  Модель    : $resolved"
        Write-Host "  Провайдер : ollama -> $BaseUrl/v1 (только локально, в сеть ничего не уходит)"
        Write-Host '  Квоты     : не используются — задачи идут в локальную модель'
        if ($cloudState) { Write-Host '  Облако    : «Ollama Cloud (paid)» есть в выборе модели, платно и только если выбрать' }
    }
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
