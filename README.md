# DeepSeek_Harness — портативная сборка DeepSeek Harness для Windows

Репозиторий-дом для **портативной (без установки) сборки** [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) (`dsh`) под **Windows x64**.

Исходный код полностью принадлежит проекту [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) (лицензия MIT); здесь собирается и публикуется только бинарный артефакт.

## Скачивать

Активные релизы: **[Releases](https://github.com/Masortim/DeepSeek_Harness/releases/latest)**

**Текущий релиз:** [`win64-portable-0.3.0-rc.4`](https://github.com/Masortim/DeepSeek_Harness/releases/tag/win64-portable-0.3.0-rc.4)
- `DeepSeek-Harness-0.3.0-rc.4-win-x64-portable.zip` (388.8 MB)
- SHA-256: `b16e681577f178bfba4a85d959a8d1d82eb518399431d9e3d0b660b089072bac`
- Источник: `deepseek-ai/deepseek-harness` @ `dsh-v0.3.0-rc.4` (commit `22a53e17`), сборка: [run 50963940873](https://github.com/Masortim/DeepSeek_Harness/actions/runs/50963940873)

| Артефакт | Описание |
|---|---|
| `DeepSeek-Harness-<версия>-win-x64-portable.zip` | Распакованное приложение. Запуск: `DeepSeek Harness.exe` |
| `SHA256SUMS.txt` | Контрольная сумма архива (SHA-256) |
| `BUILD-INFO.txt` | Сведения о сборке: тег источника, commit, ранн workflows |

## Запуск

1. Скачайте zip из [Releases](https://github.com/Masortim/DeepSeek_Harness/releases/latest) и проверьте SHA-256 по `SHA256SUMS.txt`.
2. Распакуйте в любую папку (в т.ч. на флешку) — установка не требуется.
3. Запустите `DeepSeek Harness.exe`.
4. Для работы нужен ключ DeepSeek API или вход в аккаунт DeepSeek.

> ⚠️ Сборка **не подписана** (unsigned). Windows SmartScreen может показать предупреждение «Неизвестное приложение» — это ожидаемо: выберите «Подробнее» → «Всё равно запустить».

## Как собирается

Сборка выполняется GitHub Actions workflow'ом [`windows-portable.yml`](.github/workflows/windows-portable.yml) на hosted-раннере `windows-latest` из официального тега апстрима (по умолчанию `dsh-v0.3.0-rc.4`):

1. Checkout `deepseek-ai/deepseek-harness` по выбранному ref.
2. `pnpm install --frozen-lockfile` (Node `^24.22.3`, pnpm `11.28.5`, .NET SDK 10, VS C++ tools).
3. Запись unsigned-конфигурации упаковки (`apps/desktop/.env.windows`).
4. `pnpm run package:desktop:win:x64:dir -- --check --unsigned` — быстрая проверка конфигурации и тулчейна.
5. `pnpm run package:desktop:win:x64:dir -- --unsigned` — полная сборка, подготовка встроенного dsh-рантайма, упаковка через electron-builder (`--dir`) и **smoke-тест упакованного рантайма** (`scripts/smoke-packaged-runtime.ts`).
6. Архивирование `win-unpacked` → zip + `SHA256SUMS.txt` + `BUILD-INFO.txt` → артефакт workflow.
7. Публикация GitHub Release (`win64-portable-<версия>`) прямо из раннера.

Отдельный workflow [`verify-release.yml`](.github/workflows/verify-release.yml) независимо проверяет опубликованный релиз: контрольная сумма, целостность zip, наличие `DeepSeek Harness.exe` с корректным PE-заголовком.

### Пересборка вручную

GitHub → вкладка **Actions** → **Portable Windows build** → **Run workflow** → укажите `source_ref` (тег `dsh-v*` или ветка апстрима) → **Run workflow**. После успешного прогона скачайте артефакт и опубликуйте релиз.

## Статус проекта-источника

DeepSeek Harness находится в стадии **developer preview** и активно развивается; апстрим предупреждает о возможных несовместимых изменениях. См. [SAFETY.md](https://github.com/deepseek-ai/deepseek-harness/blob/master/SAFETY.md) и [документацию](https://deepseek-harness.github.io/deepseek-harness/).
