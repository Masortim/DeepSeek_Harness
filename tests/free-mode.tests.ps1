# Тесты подбора модели и записи конфига. Железо и Ollama подменены.
#   powershell -ExecutionPolicy Bypass -File tests\free-mode.tests.ps1
$ErrorActionPreference = 'Stop'
trap {
    if ($env:GITHUB_ACTIONS) { Write-Host "::error title=Исключение в тестах::$($_.Exception.Message) (строка $($_.InvocationInfo.ScriptLineNumber))" }
    break
}
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'free-mode\free-mode-lib.ps1')

$script:failed = 0
function Check([string]$Name, $Actual, $Expected) {
    if ("$Actual" -ceq "$Expected") { Write-Host "ok   $Name = $Actual" }
    else {
        $script:failed++
        Write-Host "FAIL $Name`n     получено:  $Actual`n     ожидалось: $Expected"
        if ($env:GITHUB_ACTIONS) { Write-Host "::error::${Name} - получено: $Actual; ожидалось: $Expected" }
    }
}
function Gpu([string]$Name, [double]$Gb, [string]$Vendor = 'NVIDIA', [bool]$Usable = $true) {
    [pscustomobject]@{ Name = $Name; Vendor = $Vendor; VramGB = $Gb; Usable = $Usable; Note = '' }
}
function Pick($Hardware, $Installed = @()) { @(Select-ModelCandidates -Hardware $Hardware -Installed $Installed)[0].Tag }

# --- синтаксис
foreach ($file in 'setup.ps1', 'free-mode-lib.ps1') {
    $tokens = $null; $errors = $null
    $path = Join-Path $root "free-mode\$file"
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    Check "синтаксис $file" $errors.Count 0
    $bytes = [IO.File]::ReadAllBytes($path)
    Check "BOM $file" ("{0:X2}{1:X2}{2:X2}" -f $bytes[0], $bytes[1], $bytes[2]) 'EFBBBF'
    if ($file -eq 'setup.ps1') { $setupAst = $ast }
}

# --- подбор по железу
Check '8 ГБ, 4 ядра, без GPU' (Pick (New-HardwareProfile -RamGB 7.9 -Cores 4 -MemoryMTs 2666 -MemoryModules 2)) 'qwen3.5:2b-q4_K_M'
Check '16 ГБ, 4 ядра, без GPU (раньше qwen3:14b)' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 4 -MemoryMTs 3200 -MemoryModules 2)) 'qwen3.5:2b-q4_K_M'
Check '16 ГБ, 8 ядер, без GPU' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 8 -MemoryMTs 3200 -MemoryModules 2)) 'qwen3.5:4b-q4_K_M'
Check '32 ГБ, 8 ядер, без GPU' (Pick (New-HardwareProfile -RamGB 31.8 -Cores 8 -MemoryMTs 3200 -MemoryModules 2)) 'qwen3.5:4b-q4_K_M'
Check '32 ГБ, 12 ядер, DDR5, без GPU' (Pick (New-HardwareProfile -RamGB 31.8 -Cores 12 -MemoryMTs 5600 -MemoryModules 2)) 'qwen3.5:35b-a3b-q4_K_M'
Check '32 ГБ + RTX 3060 12 ГБ' (Pick (New-HardwareProfile -RamGB 31.8 -Cores 6 -MemoryMTs 3200 -MemoryModules 2 -Gpus (Gpu 'RTX 3060' 12))) 'flint-1.1:40b-a2b-q4_K_M'
Check '32 ГБ + 16 ГБ VRAM' (Pick (New-HardwareProfile -RamGB 31.8 -Cores 8 -MemoryMTs 5600 -MemoryModules 2 -Gpus (Gpu 'RTX 4070 Ti S' 16))) 'qwen4:35b-a3b-q4_K_M'
Check '16 ГБ + RTX 4060 8 ГБ' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 6 -MemoryMTs 3200 -MemoryModules 2 -Gpus (Gpu 'RTX 4060' 8))) 'qwen3.5:9b-q4_K_M'
Check '16 ГБ + RTX 3060 12 ГБ' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 6 -MemoryMTs 3200 -MemoryModules 2 -Gpus (Gpu 'RTX 3060' 12))) 'qwen3.5:9b-q4_K_M'
Check '64 ГБ + RTX 4090 24 ГБ' (Pick (New-HardwareProfile -RamGB 63.8 -Cores 16 -MemoryMTs 6000 -MemoryModules 2 -Gpus (Gpu 'RTX 4090' 24))) 'qwen3.8:27b-q4_K_M'
Check '4 ГБ RAM: самая маленькая' (Pick (New-HardwareProfile -RamGB 3.9 -Cores 2)) 'qwen3.5:2b-q4_K_M'
$old = New-HardwareProfile -RamGB 15.8 -Cores 4 -MemoryMTs 3200 -MemoryModules 2 -Gpus (Gpu 'GTX 1070' 8 'NVIDIA' $false)
Check 'карта со старым драйвером не в счёт' (Pick $old) 'qwen3.5:2b-q4_K_M'

# --- диск
$gpu = Gpu 'RTX 3060' 12
Check 'мало места: модель поменьше' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 6 -MemoryMTs 3200 -MemoryModules 2 -Gpus $gpu -DiskFreeGB 6)) 'qwen3.5:4b-q4_K_M'
Check 'уже скачанной место не нужно' (Pick (New-HardwareProfile -RamGB 15.8 -Cores 6 -MemoryMTs 3200 -MemoryModules 2 -Gpus $gpu -DiskFreeGB 6) @('qwen3.5:9b-q4_K_M')) 'qwen3.5:9b-q4_K_M'
Check 'места нет совсем' @(Select-ModelCandidates -Hardware (New-HardwareProfile -RamGB 16 -DiskFreeGB 1)).Count 0

# --- распознавание видеокарт
foreach ($n in 'NVIDIA GeForce RTX 3060', 'AMD Radeon RX 7800 XT', 'Intel(R) Arc(TM) B580 Graphics', 'Intel(R) Arc(TM) A770 Graphics') { Check "дискретная: $n" (Test-DiscreteGpu $n) 'True' }
foreach ($n in 'Intel(R) UHD Graphics 630', 'Intel(R) Iris(R) Xe Graphics', 'Intel(R) Arc(TM) Graphics', 'Intel(R) Arc(TM) 140V GPU (16GB)', 'AMD Radeon(TM) Graphics', 'AMD Radeon 780M Graphics', 'AMD Radeon(TM) Vega 8 Graphics') { Check "встроенная: $n" (Test-DiscreteGpu $n) 'False' }
$smi = @(ConvertFrom-NvidiaSmi @('NVIDIA GeForce RTX 3060, 12288, 566.36', 'NVIDIA GeForce GTX 1070, 8192, 472.12', 'Failed to initialize NVML'))
Check 'nvidia-smi: строк' $smi.Count 2
Check 'nvidia-smi: VRAM' $smi[0].VramGB 12
Check 'nvidia-smi: старый драйвер' $smi[1].Usable 'False'

$real = Get-HardwareProfile
Check 'реальный профиль: RAM' ($real.RamGB -gt 0) 'True'
Check 'реальный профиль: отпечаток стабилен' $real.Fingerprint (Get-HardwareProfile).Fingerprint

# --- запись конфига
$dir = Join-Path ([IO.Path]::GetTempPath()) ("free-mode-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $dir | Out-Null
$patch = Join-Path $dir 'cordis.patch.yml'
$utf8 = New-Object Text.UTF8Encoding($false)
$block = New-FreeModeConfigBlock -Tag 'new:4b' -BaseUrl 'http://127.0.0.1:11434' -ContextLength 32768 -MaxTokens 8192 -CanThink $true -ThinkByDefault $false
Check 'создание' (Set-FreeModeConfig $patch $block) 'created'
Check 'модель в новом файле' (Get-ConfiguredModel $patch) 'new:4b'

$legacy = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\legacy.cordis.patch.yml'))
Check 'модель в старом конфиге' $( [IO.File]::WriteAllText($patch, $legacy, $utf8); Get-ConfiguredModel $patch ) 'qwen3:14b'
Check 'старый конфиг обновляется' (Set-FreeModeConfig $patch $block) 'updated'
Check 'модель сменилась' (Get-ConfiguredModel $patch) 'new:4b'
$after = [IO.File]::ReadAllText($patch)
Check 'чужие записи на месте' ($after.Contains('# Мои настройки') -and $after.Contains('id: my-plugin')) 'True'
Check 'дублей нет' ([regex]::Matches($after, 'id: llm-pi-ai').Count) 1
Check 'копия прежнего файла' ([IO.File]::ReadAllText("$patch.bak") -ceq $legacy) 'True'
Check 'повторное обновление' (Set-FreeModeConfig $patch ($block -replace 'new:4b', 'new:9b')) 'updated'
Check 'модель после повторного' (Get-ConfiguredModel $patch) 'new:9b'

$custom = $legacy -replace 'displayName: .*', 'displayName: "Мой сервер"'
[IO.File]::WriteAllText($patch, $custom, $utf8)
Check 'правленный руками блок' (Set-FreeModeConfig $patch $block) 'manual'
Check 'он не тронут' ([IO.File]::ReadAllText($patch) -ceq $custom) 'True'
[IO.File]::WriteAllText($patch, "- id: other`n", $utf8)
Check 'дописывание' (Set-FreeModeConfig $patch $block) 'appended'
Remove-Item $dir -Recurse -Force

# --- облачные модели
function Tag([string]$Name, [string[]]$Caps = @('completion', 'tools', 'thinking')) { [pscustomobject]@{ name = $Name; capabilities = $Caps } }
$names = @(Select-CloudModelNames @((Tag 'glm-5.4'), (Tag 'deepseek-v4.1-flash:1017'), (Tag 'deepseek-v4.1-flash'), (Tag 'deepseek-v4-pro:0813'),
    (Tag 'gemma4:31b'), (Tag 'clef:27b' @('decision', 'vision')), (Tag "evil`"`n- id: x"), (Tag 'gpt-oss:20b'), (Tag 'gpt-oss:120b')))
Check 'облако: только пригодные' ($names -join ' ') 'deepseek-v4.1-flash deepseek-v4-pro:0813 gemma4:31b glm-5.4 gpt-oss:120b gpt-oss:20b'
Check 'облако: имя без тега' (ConvertTo-CloudRef 'glm-5.4') 'glm-5.4:cloud'
Check 'облако: имя с тегом' (ConvertTo-CloudRef 'gemma4:31b') 'gemma4:31b-cloud'
Check 'облако: модель по умолчанию' (Get-DefaultCloudModelName $names) 'deepseek-v4.1-flash'
Check 'облако: снята с облака' (Get-DefaultCloudModelName @('beam', 'glm-5.4')) 'beam'
foreach ($pair in @('glm-5.4', 'glm-5.4'), @(' GLM-5.4:cloud ', 'glm-5.4'), @('gemma4', 'gemma4:31b'), @('gemma4:cloud', 'gemma4:31b'),
    @('gemma4:31b-cloud', 'gemma4:31b'), @('ollama run gemma4:31b-cloud', 'gemma4:31b'), @('"glm-5.4:cloud"', 'glm-5.4'),
    @('https://ollama.com/library/glm-5.4', 'glm-5.4'), @('gpt-oss', 'gpt-oss:120b gpt-oss:20b'), @('glm', ''), @('нет такой', ''), @('', '')) {
    Check "облако: введено '$($pair[0])'" (@(Find-CloudModelNames $pair[0] $names) -join ' ') $pair[1]
}
Check 'облако: имени нет в списке' (ConvertFrom-CloudRef 'new-model:7b-cloud') 'new-model:7b'
Check 'облако: в YAML не попадёт лишнее' (ConvertFrom-CloudRef 'x"; y: z') ''
function Show([string]$Thinking, [int]$Context = 1048576) {
    "{`"capabilities`":[`"completion`",`"tools`",`"thinking`",`"vision`"],`"model_info`":{`"general.architecture`":`"x`",`"x.context_length`":$Context},`"thinking`":$Thinking}" | ConvertFrom-Json
}
$deepseek = New-CloudModel 'deepseek-v4.1-flash' (Show '{"values":[false,"low","high","max"],"default":"high"}')
Check 'облако: окно и ответ' "$($deepseek.context)/$($deepseek.maxTokens)" '1048576/65536'
Check 'облако: уровни' ($deepseek.levels -join ' ') 'off=none low=low high=high max=max'
Check 'облако: только вкл/выкл' ((New-CloudModel 'g' (Show '{"values":[false,true],"default":false}')).levels -join ' ') 'off=none high=high'
Check 'облако: нет high' ((New-CloudModel 'q' (Show '{"values":[false,"low","xhigh"],"default":"xhigh"}')).levels -join ' ') 'off=none low=low high=xhigh xhigh=xhigh'
Check 'облако: без описания' "$((New-CloudModel 'u' $null).context) $((New-CloudModel 'u' $null).levels)" '131072 high=high'

[IO.Directory]::CreateDirectory($dir) | Out-Null
$common = @{ BaseUrl = 'http://127.0.0.1:11434'; ContextLength = 32768; MaxTokens = 8192; CloudModels = @($deepseek) }
$free = New-FreeModeConfigBlock @common -Tag 'new:4b'
$paid = New-FreeModeConfigBlock @common -Tag 'new:4b' -CloudDefault $deepseek.id
Check 'облако: запись' (Set-FreeModeConfig $patch $paid) 'created'
Check 'облако: стало основным' (Get-ConfiguredModel $patch 'ollama-cloud') 'deepseek-v4.1-flash:cloud'
Check 'облако: локальная не основная' (Get-ConfiguredModel $patch) ''
Check 'облако: повтор не пишет файл' "$(Set-FreeModeConfig $patch ($paid -replace 'setup\.ps1 \d{4}', 'setup.ps1 1999')) $(Test-Path "$patch.bak")" 'same False'
Check 'возврат в бесплатный режим' "$(Set-FreeModeConfig $patch $free) $(Get-ConfiguredModel $patch)" 'updated new:4b'
Check 'облако осталось в списке' ([IO.File]::ReadAllText($patch).Contains('ollama-cloud:')) 'True'
Check 'облако без локальной модели' ((New-FreeModeConfigBlock @common -CloudDefault $deepseek.id).Contains('(local, free)')) 'False'
Remove-Item $dir -Recurse -Force

# --- переход к лёгкой модели по замеру: функции из setup.ps1, Ollama подменена
foreach ($name in 'Find-BestModel', 'Format-Speed') {
    $fn = $setupAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Write-Ok($t) { }
function Write-Wrn($t) { }
$script:disk = @(); $script:speeds = @{}; $script:pullFails = @()
function Get-InstalledModels { return @($script:disk) }
function Install-Model($Exe, $Tag) {
    if ($script:pullFails -contains $Tag) { return $false }
    if ($script:disk -notcontains $Tag) { $script:disk += $Tag }
    return $true
}
function Invoke-Native([scriptblock]$Block) { & $Block }
function FakeOllama([string]$Verb, [string]$Tag) { $script:disk = @($script:disk | Where-Object { $_ -ne $Tag }) }
function Measure-ModelSpeed($Tag) {
    $s = $script:speeds[$Tag]
    if (-not $s) { return [pscustomobject]@{ Ok = $false; Error = 'не запустилась'; GpuShare = 0.0; PromptTps = 0.0; GenTps = 0.0 } }
    [pscustomobject]@{ Ok = $true; Error = ''; PromptTps = [double]$s[0]; GenTps = [double]$s[1]; GpuShare = [double]$s[2] }
}
function NewPc { New-HardwareProfile -RamGB 15.8 -Cores 8 -MemoryMTs 3200 -MemoryModules 2 }

$script:disk = @('qwen3:14b'); $script:speeds = @{ 'qwen3.5:4b-q4_K_M' = @(80, 9, 0) }
Check 'быстрая остаётся' (Find-BestModel 'FakeOllama' (NewPc)).Tag 'qwen3.5:4b-q4_K_M'

$script:disk = @('qwen3:14b'); $script:speeds = @{ 'qwen3.5:4b-q4_K_M' = @(20, 3, 0); 'qwen3.5:2b-q4_K_M' = @(45, 7, 0) }
Check 'медленная заменяется' (Find-BestModel 'FakeOllama' (NewPc)).Tag 'qwen3.5:2b-q4_K_M'
Check 'забракованная удалена, своя цела' ($script:disk -join ',') 'qwen3:14b,qwen3.5:2b-q4_K_M'

$fourCores = { New-HardwareProfile -RamGB 15.8 -Cores 4 -MemoryMTs 3200 -MemoryModules 2 }
$script:disk = @(); $script:speeds = @{ 'qwen3.5:2b-q4_K_M' = @(200, 26, 0); 'qwen3.5:4b-q4_K_M' = @(95, 13, 0) }
Check 'ПК быстрее оценки - модель сильнее' (Find-BestModel 'FakeOllama' (& $fourCores)).Tag 'qwen3.5:4b-q4_K_M'
Check 'лишняя после повышения удалена' ($script:disk -join ',') 'qwen3.5:4b-q4_K_M'
$script:disk = @(); $script:speeds = @{ 'qwen3.5:2b-q4_K_M' = @(200, 26, 0); 'qwen3.5:4b-q4_K_M' = @(20, 3, 0) }
Check 'сильная не справилась - остаёмся' (Find-BestModel 'FakeOllama' (& $fourCores)).Tag 'qwen3.5:2b-q4_K_M'

$script:disk = @(); $script:pullFails = @('qwen3.5:4b-q4_K_M'); $script:speeds = @{ 'qwen3.5:2b-q4_K_M' = @(90, 12, 0) }
Check 'не скачалась - следующая' (Find-BestModel 'FakeOllama' (NewPc)).Tag 'qwen3.5:2b-q4_K_M'

$script:disk = @(); $script:pullFails = @()
$gpuPc = New-HardwareProfile -RamGB 15.8 -Cores 8 -MemoryMTs 3200 -MemoryModules 2 -Gpus (Gpu 'RTX 3060' 12)
$script:speeds = @{ 'qwen3.5:9b-q4_K_M' = @(25, 4, 0); 'qwen3.5:4b-q4_K_M' = @(70, 9, 0) }
Check 'карта не заработала - модель для процессора' (Find-BestModel 'FakeOllama' $gpuPc).Tag 'qwen3.5:4b-q4_K_M'

$script:disk = @(); $script:speeds = @{ 'qwen3.5:4b-q4_K_M' = @(10, 2, 0); 'qwen3.5:2b-q4_K_M' = @(15, 3, 0) }
Check 'все медленные - самая быстрая' (Find-BestModel 'FakeOllama' (NewPc)).Tag 'qwen3.5:2b-q4_K_M'

$script:speeds = @{}; $script:disk = @(); $message = ''
try { Find-BestModel 'FakeOllama' (NewPc) | Out-Null } catch { $message = $_.Exception.Message }
Check 'ничего не запустилось - ошибка' ($message -match 'Ни одна модель') 'True'

Write-Host ''
if ($script:failed) { Write-Host "Провалено: $script:failed"; exit 1 }
Write-Host 'Все проверки пройдены'
exit 0
