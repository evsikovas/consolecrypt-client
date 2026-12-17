# Reporting a vulnerability

[По-русски](#сообщить-об-уязвимости)

Email Alexander Evsikov privately at [i@evsikov.net](mailto:i@evsikov.net)
with the subject `ConsoleCrypt security`. Include the affected version, steps
to reproduce the problem and its impact. Please agree on a fix with the author
before posting exploit details in a public issue.

Use a separate test environment and anonymized data. Keep real passwords,
private keys, recovery keys, tokens and vault files out of the report.

ConsoleCrypt is in preview. Encrypted sync keeps vault contents private from
the server. A compromised device can still expose an unlocked vault.
An external AI provider receives the prompt and the context you select.
See the release page for package signing and platform status.

## Key trust

Each device stores the fingerprint of its vault key and rejects a different
key supplied by the server. When approving a new device, the approving device
signs the vault key. The new device checks the signature against the approving
device's key, which the user confirmed with the pairing code. ConsoleCrypt pins
a collaborator's key the first time you select it. To verify the key, compare
the security code or QR code through an independent channel.

## Dependencies

Daily checks and release builds run `cargo deny` and OSV/GHSA checks on the
Cargo dependency graphs for the client, native clipboard plugin and Android
engine context. `osv-scanner` checks `pubspec.lock`. A vulnerable or yanked
dependency blocks release. Dependency security fixes ship in the next patch.
Each [exception](docs/public/BUILDING.md#проверка-зависимостей) needs a reason,
an owner and a review date within three months.

CI checks the source hashes, `[patch.crates-io]` entries and resolved lockfile
packages against `client/security-backports.json`. GLib 0.17.10 includes the
upstream fix for RUSTSEC-2024-0429 and keeps its upstream version number.
An optimized Linux test covers the variant iterator. GTK/GLib macros use
`proc-macro-error3`, ISO 7816 uses `heapless` 0.8 and the Linux Secret Service
and portal integrations use zbus 6. Separate tests cover D-Bus flag encoding
and compatibility with existing encrypted system stores.

OSV also checks the upstream versions of locally patched public crates listed
in `public_crates_io_upstream`. Private and other local packages stay local.
The GLib exception applies only when the local source and hashes match in
every checked graph. The registry package at the same version remains blocked.

## SQLite and SQLCipher WAL fix

The local `libsqlite3-sys` 0.38.2 includes
[SQLite commit e5bf1198](https://github.com/sqlite/sqlite/commit/e5bf119821f25be1d7f10ef0a2edbe175289166e)
for RUSTSEC-2026-0459 / CVE-2026-119375. If database and WAL page sizes differ,
the reader zeroes the unread portion of the page. Both bundled sources,
`sqlite3/sqlite3.c` and `sqlcipher/sqlite3.c`, include the fix.
The [RustSec advisory](https://rustsec.org/advisories/RUSTSEC-2026-0459.html)
also identifies the SQLCipher bundled with `libsqlite3-sys` 0.39.1 as affected.

The upstream version number stays unchanged. The exception through 2027-03-12
covers only the local source with verified hashes for Rust and C sources,
headers and the build script. The registry package remains blocked. Regression
tests compile both engines' WAL readers and check 25 page-size combinations
and buffer boundaries. A negative control restores the original function and
must detect the uncleared bytes. The encryption format and schema stay unchanged.

## RSA and SSH signing

The client uses `rsa` 0.10.0 with the fix for
[RUSTSEC-2023-0071](https://rustsec.org/advisories/RUSTSEC-2023-0071.html).
The local `ssh-key` uses `RandomizedSigner` with the system random number
generator. Signing stops if the generator fails. Use Ed25519 for new keys.

## Bundled components

Before release, CI checks the SSH agent's standalone Cargo project, the
Runner's pinned Python dependencies and each archive against its verified
inputs. After changing dependencies, rebuild all affected packages and
update their manifests.

---

# Сообщить об уязвимости

Отправьте личное письмо Александру Евсикову на [i@evsikov.net](mailto:i@evsikov.net) с темой
`ConsoleCrypt security`. Укажите затронутую версию, шаги воспроизведения и влияние.
Не публикуйте эксплойт в открытом issue до согласования исправления.

Не прикладывайте рабочие пароли, приватные ключи, Recovery Key, токены или файлы
реальных хранилищ. Используйте отдельное тестовое окружение и обезличенные данные.

ConsoleCrypt находится на этапе предварительных выпусков. Зашифрованная
синхронизация защищает содержимое хранилища от сервера. Она не защищает от
компрометации разблокированного устройства. Внешний ИИ-провайдер получает запрос
и выбранный пользователем контекст. Подпись дистрибутива и состояние конкретной
платформы указаны на странице релиза.


## Доверие к ключам

Каждое устройство хранит отпечаток ключа своего хранилища и отказывается
работать с другим ключом, полученным от сервера.
Одобрение нового устройства подписывает ключ хранилища и проверяется ключом
одобряющего устройства, который пользователь подтвердил кодом пары. Ключи
коллег для совместного доступа закрепляются при первом выборе и считаются
проверенными только после сверки кода безопасности или QR-кода вне сервера.

## Зависимости

Каждый выпуск и ежедневная проверка прогоняют `cargo deny` и OSV/GHSA по
графам зависимостей клиента, нативного плагина буфера обмена и Android engine
context. `osv-scanner` проверяет `pubspec.lock`. Уязвимая или отозванная (yanked) версия
останавливает выпуск. Исправления безопасности в зависимостях выпускаются
ближайшей patch-версией. Исключения допускаются только с причиной, владельцем
и датой пересмотра (не позже трёх месяцев) и перечислены в
[docs/public/BUILDING.md](docs/public/BUILDING.md#проверка-зависимостей).

Локальные исправления и миграции закреплены в `client/security-backports.json`:
CI проверяет хеш исходников, подключение `[patch.crates-io]` и выбранную запись
lockfile. Для GLib 0.17.10 перенесено исправление RUSTSEC-2024-0429 из upstream.
Оптимизированный Linux-тест проверяет итератор вариантов. Номер upstream-версии
не изменён. Макросы GTK/GLib переведены на `proc-macro-error3`, ISO 7816 — на
`heapless` 0.8, Linux Secret Service и порталы — на zbus 6. Формат D-Bus флагов
и работа с существующим зашифрованным системным хранилищем проверяются отдельно.

OSV/GHSA также проверяет upstream-версии публичных локальных патчей из явного
списка `public_crates_io_upstream`. Приватные и остальные локальные пакеты в
OSV не отправляются. Исключение для исправленного GLib действует только при
совпадении хешей и локального источника во всех проверяемых графах. Оно не
разрешает исходный пакет той же версии из registry.

## Исправление WAL в SQLite и SQLCipher

В локальный `libsqlite3-sys` 0.38.2 перенесено исправление
[SQLite e5bf1198](https://github.com/sqlite/sqlite/commit/e5bf119821f25be1d7f10ef0a2edbe175289166e)
для RUSTSEC-2026-0459 / CVE-2026-119375. При несовпадении размеров страниц
базы и WAL непрочитанный остаток страницы обнуляется. Исправления внесены в `sqlite3/sqlite3.c` и `sqlcipher/sqlite3.c`.
Обычное обновление до `libsqlite3-sys` 0.39.1 само по себе недостаточно. В [уведомлении RustSec](https://rustsec.org/advisories/RUSTSEC-2026-0459.html)
отдельно отмечен уязвимый SQLCipher в этой версии.

Номер upstream-пакета сохранён. Условное исключение до 2027-03-12 разрешает
только локальный источник с проверенными хешами Rust/C-кода, заголовков и
build script. Исходный пакет из registry той же версии остаётся запрещён.
Регрессия компилирует реальные функции чтения WAL обоих движков, проверяет
25 сочетаний размеров страниц и границы буфера. Отрицательный контроль
возвращает исходную функцию и должен обнаружить неочищенный остаток.
Формат шифрования и схема базы не меняются.

## RSA и подпись SSH

Клиент использует стабильную библиотеку `rsa` 0.10.0 с исправлением
[RUSTSEC-2023-0071](https://rustsec.org/advisories/RUSTSEC-2023-0071.html).
Локальный `ssh-key` сохраняет `RandomizedSigner` и системный генератор
случайных чисел для подписи. При ошибке генератора подпись прекращается.
Для новых ключей рекомендуется Ed25519.

## Вложенные компоненты

Перед выпуском CI проверяет самостоятельный Cargo-проект SSH-агента,
зафиксированные Python-зависимости Runner и согласованность архивов
с проверенными входными файлами. При обновлении зависимостей нужно
пересобрать все затронутые пакеты и обновить их манифесты.
