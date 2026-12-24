# DeepSeek_Harness — портативная сборка DeepSeek Harness для Windows

Репозиторий-дом для **портативной (без установки) сборки** [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) (`dsh`) под **Windows x64**.

Исходный код полностью принадлежит проекту [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) (лицензия MIT); здесь собирается и публикуется только бинарный артефакт.

## Скачивать

Активные релизы: **[Releases](https://github.com/Masortim/DeepSeek_Harness/releases/latest)**

**Текущий релиз:** [`win64-portable-0.3.0-rc.4`](https://github.com/Masortim/DeepSeek_Harness/releases/tag/win64-portable-0.3.0-rc.4)
- `DeepSeek-Harness-0.3.0-rc.4-win-x64-portable.zip` (≈389 MB)
- Контрольная сумма — файл `SHA256SUMS.txt` в составе релиза
- Источник: `deepseek-ai/deepseek-harness` @ `dsh-v0.3.0-rc.4` (commit `22a53e17`)

| Артефакт | Описание |
|---|---|
| `DeepSeek-Harness-<версия>-win-x64-portable.zip` | Распакованное приложение. Запуск: `DeepSeek Harness.exe` |
| `SHA256SUMS.txt` | Контрольная сумма архива (SHA-256) |
| `BUILD-INFO.txt` | Сведения о сборке: тег источника, commit, ранн workflows |

## Запуск

1. Скачайте zip из [Releases](https://github.com/Masortim/DeepSeek_Harness/releases/latest) и проверьте SHA-256 по `SHA256SUMS.txt`.
2. Распакуйте в любую папку (в т.ч. на флешку) — установка не требуется.
3. Запустите `DeepSeek Harness.exe`.
4. Для работы нужен ключ DeepSeek API или вход в аккаунт DeepSeek — **или** настройте [бесплатный режим](#бесплатный-и-безлимитный-режим-без-api-ключей) (п. ниже).

> ⚠️ Сборка **не подписана** (unsigned). Windows SmartScreen может показать предупреждение «Неизвестное приложение» — это ожидаемо: выберите «Подробнее» → «Всё равно запустить».

## Бесплатный и безлимитный режим (без API-ключей)

dsh работает **бесплатно и безлимитно** с локальной моделью через [Ollama](https://ollama.com): без DeepSeek-ключей, аккаунтов, кредитов и квот — всё считается на вашей машине, в сеть ничего не уходит. **Из коробки:** в распакованной portable-сборке запустите **`Start-Free-Mode.bat`** (рядом с `DeepSeek Harness.exe`) — **Ollama уже включена в архив** (папка `ollama/`, отдельная установка не нужна), скрипт сам проверит ресурсы компьютера (RAM, видеокарту, процессор, диск), скачает подходящую именно ему модель, замерит её скорость, пропишет конфиг и откроет приложение с локальной моделью по умолчанию; повторные запуски мгновенные.

После этого не возникает ошибок «Квота запросов исчерпана» / «Нет доступного баланса» — их даёт только облачный провайдер DeepSeek Account, а дефолтная модель становится локальной (`ollama`). Вход в аккаунт и пополнение счёта не требуются.

Готовые файлы лежат в [`free-mode/`](free-mode/) (та же папка входит в состав portable-архива; батник-лаунчер — ещё и в корне архива). Ручной запуск и параметры:

```powershell
powershell -ExecutionPolicy Bypass -File .\free-mode\setup.ps1 -Launch   # то же, что батник
powershell -ExecutionPolicy Bypass -File .\free-mode\setup.ps1 -Full     # подобрать модель заново
powershell -ExecutionPolicy Bypass -File .\free-mode\setup.ps1 -DryRun   # только показать ресурсы ПК и выбор модели
```

Подробности — в [`free-mode/README.md`](free-mode/README.md).

## Облачные модели Ollama (платно)

Для слабого компьютера или больших моделей запустите **`Start-Cloud-Mode.bat`**: он откроет вход в аккаунт ollama.com и спросит, какую облачную модель использовать (например, `minimax-m3.1-flash:cloud`). Видеокарта, скачивание модели и API-ключ не нужны, но оплата идёт [по тарифам Ollama](https://ollama.com/pricing), а запросы уходят на её серверы. Вернуться к бесплатной локальной модели — `Start-Free-Mode.bat`. Подробнее — [здесь](free-mode/README.md#облачные-модели-ollama-платно).

## Как собирается

Сборка выполняется GitHub Actions workflow'ом [`windows-portable.yml`](.github/workflows/windows-portable.yml) на hosted-раннере `windows-latest` из официального тега апстрима (по умолчанию `dsh-v0.3.0-rc.4`):

1. Checkout `deepseek-ai/deepseek-harness` по выбранному ref.
2. `pnpm install --frozen-lockfile` (Node `^24.22.3`, pnpm `11.28.5`, .NET SDK 10, VS C++ tools).
3. Запись unsigned-конфигурации упаковки (`apps/desktop/.env.windows`).
4. `pnpm run package:desktop:win:x64:dir -- --check --unsigned` — быстрая проверка конфигурации и тулчейна.
5. `pnpm run package:desktop:win:x64:dir -- --unsigned` — полная сборка, подготовка встроенного dsh-рантайма, упаковка через electron-builder (`--dir`) и **smoke-тест упакованного рантайма** (`scripts/smoke-packaged-runtime.ts`).
6. Архивирование `win-unpacked` → zip + `SHA256SUMS.txt` + `BUILD-INFO.txt` → артефакт workflow.
7. Публикация GitHub Release (`win64-portable-<версия>`) прямо из раннера.

8. Job `verify-release` на отдельном Ubuntu-раннере независимо проверяет свежеопубликованный релиз: контрольная сумма, целостность zip, наличие `DeepSeek Harness.exe` с корректным PE-заголовком.

### Пересборка вручную

GitHub → вкладка **Actions** → **Portable Windows build** → **Run workflow** → укажите `source_ref` (тег `dsh-v*` или ветка апстрима) → **Run workflow**. После успешного прогона скачайте артефакт и опубликуйте релиз.

## Статус проекта-источника

DeepSeek Harness находится в стадии **developer preview** и активно развивается; апстрим предупреждает о возможных несовместимых изменениях. См. [SAFETY.md](https://github.com/deepseek-ai/deepseek-harness/blob/master/SAFETY.md) и [документацию](https://deepseek-harness.github.io/deepseek-harness/).
