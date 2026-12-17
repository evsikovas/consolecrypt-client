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
packages against `client/security-backports.json`.
The Linux GTK3 plugin uses the GTK and GLib bindings from crates.io.
CI runs the GLib variant iterator test in release mode and checks clipboard
text, drag targets and menu activation on an isolated Xvfb display.
ISO 7816 uses `heapless` 0.8 and the Linux Secret Service and portal
integrations use zbus 6. Separate tests cover D-Bus flag encoding and
compatibility with existing encrypted system stores.

OSV also checks the upstream versions of locally patched public crates listed
in `public_crates_io_upstream`. Private and other local packages stay local.

## SQLite and SQLCipher

Cargo locks the bundled SQLite and SQLCipher sources through `libsqlite3-sys`
and `sqlcipher-src`. The regression test verifies both crate checksums against
`Cargo.lock` and compiles each engine's WAL reader. It checks buffer boundaries
and page initialization for 25 combinations of database and WAL page sizes.
The update preserves the vault schema and encryption settings.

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

CI сверяет хеши исходников, записи `[patch.crates-io]` и зависимости
в `Cargo.lock` с перечнем локальных исправлений в `client/security-backports.json`.
Плагин GTK3 для Linux использует библиотеки GTK и GLib из crates.io.
CI проверяет итератор вариантов GLib в оптимизированной сборке, а на отдельном
дисплее Xvfb проверяет текст в буфере обмена, регистрацию форматов для
перетаскивания файлов и выбор пункта меню. ISO 7816 использует `heapless` 0.8,
Linux Secret Service и порталы используют zbus 6. Отдельные тесты проверяют
формат флагов D-Bus и работу с существующим зашифрованным системным хранилищем.

OSV/GHSA также проверяет upstream-версии публичных локальных патчей из явного
списка `public_crates_io_upstream`. Приватные и остальные локальные пакеты в
OSV не отправляются.

## SQLite и SQLCipher

Cargo фиксирует исходники встроенных SQLite и SQLCipher через пакеты
`libsqlite3-sys` и `sqlcipher-src`. Регрессионный тест сверяет контрольные
суммы обоих архивов с `Cargo.lock` и компилирует функции чтения WAL каждого
движка. Тест проверяет границы буфера и заполнение страницы для 25 сочетаний
размеров страниц базы и WAL. Схема хранилища и настройки шифрования сохраняются.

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
