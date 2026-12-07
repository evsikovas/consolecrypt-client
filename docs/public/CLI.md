# Командная строка: consolecrypt-cli

`consolecrypt-cli` — консольный клиент ConsoleCrypt. Он входит в установщики для
macOS, Windows и Linux (с версии 0.9.14) и работает с теми же профилями, что и
приложение: хранилище, ключи и учётные данные не копируются.

## Установка

**Настройки → CLI-утилита → «Установить команды CLI»**:

- **macOS** — ссылка `/usr/local/bin/consolecrypt-cli` на файл внутри
  `ConsoleCrypt.app`. Если папка принадлежит системе, macOS спросит пароль
  администратора.
- **Windows** — папка `bin` программы добавляется в PATH пользователя.
- **Linux** (DEB, RPM) — ссылка `~/.local/bin/consolecrypt-cli` на
  `/opt/consolecrypt/consolecrypt-cli`.

Если папки CLI нет в PATH, в настройках появится кнопка **Добавить в PATH**.
На macOS и Linux КК покажет, какой файл оболочки обновит. Для оболочек
без автоматической настройки КК покажет путь для добавления вручную.
После изменения откройте новый терминал и проверьте `consolecrypt-cli --version`.

Откройте новое окно терминала. «Удалить команды CLI» убирает только ссылку или
запись в PATH, созданные ConsoleCrypt; чужой файл с тем же именем не трогается.
На телефонах командной строки нет.

## Команды

```text
consolecrypt-cli --help                       # все команды
consolecrypt-cli profiles                     # профили; use / rm
consolecrypt-cli unlock-check                 # проверить разблокировку хранилища
consolecrypt-cli host list | show | add | rm  # хосты
consolecrypt-cli cred list | add-password | gen-key | import-key | rm
consolecrypt-cli ssh HOST                     # интерактивная сессия
consolecrypt-cli ssh HOST -- uptime           # выполнить команду
consolecrypt-cli tunnel list | add | start    # пробросы портов
consolecrypt-cli sftp ls | get | put          # файлы
consolecrypt-cli sync now | status            # синхронизация
consolecrypt-cli device list | code | ...     # устройства и их одобрение
consolecrypt-cli backup ...                   # зашифрованные копии .ccbackup
consolecrypt-cli recovery-kit                 # комплект восстановления
consolecrypt-cli passphrase change | reset    # парольная фраза хранилища
consolecrypt-cli ai search | ask | ...        # ИИ: поиск, вопросы, команды
```

Общие флаги: `--profile` (по умолчанию — последний профиль), `--json` (вывод
для скриптов), `--offline` (без синхронизации), `-v` (подробный журнал; секреты
в него не попадают). Парольная фраза и другие секреты берутся из окна запроса
или из переменных окружения для автоматизации: `CC_PASSPHRASE`, `CC_PASSWORD`,
`CC_SECRET`, `CC_KEY_PASSPHRASE`, `CC_SSH_PASSWORD`, `CC_RECOVERY_KEY`.
Обычный `http://` разрешён только для адресов этого компьютера; `--insecure-http`
— только для доверенной локальной сети.

`consolecrypt-cli --version` показывает версию приложения, с которым он
поставляется. На macOS CLI находит профили там же, где приложение (в том числе в
папке прежних сборок внутри `~/Library/Containers`); другую папку задаёт
`--data-dir` или `CONSOLECRYPT_DATA_DIR`.

Приложение и CLI могут работать одновременно с одним профилем. Синхронизация
сводит их изменения, но одну и ту же запись лучше не править в двух местах сразу.

## Доступ CLI к хостам

Откройте **Доступ CLI** на правой панели. Найдите хост по имени или адресу, либо добавьте группу. Проверьте выбранные хосты, уровень доступа и срок (15 или 30 минут, 1, 2, 4, 8 или 12 часов). Состав группы фиксируется при выдаче доступа. Для каждого хоста нужны проверенный SSH-ключ и агент сессий, установленный для выбранного Linux-пользователя. Выдача профиля доступна из рабочего пространства, даже когда вкладка терминала закрыта.

| Уровень | Что может делать инструмент |
| --- | --- |
| Чтение | Получить имя хоста, время работы и свободное место. Найти сбойные службы systemd и контейнеры Docker, прочитать их состояние и недавний журнал. |
| Чтение и запись | Дополнительно сохранить заметку в личном каталоге задачи на сервере. |
| Чтение, запись и выполнение | Дополнительно подготовить развёртывание нового контейнера. Владелец проверяет образ, имя, хост и порты в правой панели и одобряет запуск. |
| Ограниченный доступ | Владелец выбирает хост и одобряет отдельную задачу с точными аргументами и доступом к её выводу. |

Профилем могут пользоваться инструменты, запущенные под вашей локальной учётной записью. КК маскирует распознаваемые пароли, ключи и токены в выводе для CLI. В журналах всё ещё могут встречаться конфиденциальные данные приложения. Отзыв, истечение срока, блокировка хранилища и закрытие КК прекращают доступ. Уже запущенный на сервере процесс может завершиться самостоятельно. Открытые SSH-вкладки работают независимо от профиля.

### Что написать ИИ

В **Настройки → CLI-утилита** установите CLI и скилл `cc-cli` для Claude Code, Codex, Antigravity или OpenCode. Здесь же можно проверить состояние установки, обновить или переустановить компоненты. В Codex можно обратиться к скиллу по имени:

- `$cc-cli На тестовом сервере упала программа. Выясни, что случилось.` Агент сам проверит службы и контейнеры и прочитает журнал подходящего процесса.
- `$cc-cli Разверни redis:7 на тестовом сервере в Docker под именем cache.` Для публичного образа Docker Hub CLI сам определит digest. Проверьте план в разделе «Доступ CLI». Нажатие «Подтвердить и развернуть» отправит задачу на сервер. ИИ прочитает результат по тому же ID и проверит состояние контейнера. Если нужен порт, укажите его в задаче. Порт публикуется на loopback сервера. Для другого реестра нужен образ с проверенным digest.
- `$cc-cli Чем завершилась задача RUN?` Агент прочитает результат по исходному ID и покажет код завершения. Повторный запуск для этого не требуется.

Для интеграции с другим инструментом используйте `consolecrypt-cli access info`. Ответ содержит публичный ID профиля, срок, разрешённые операции и идентификаторы хостов. Пример диагностики:

```sh
consolecrypt-cli access run failed_services --scope PROFILE --host HOST
consolecrypt-cli access result RUN --scope PROFILE --host HOST
consolecrypt-cli access run service_logs --target example.service --scope PROFILE --host HOST
```

Ответ для каждого хоста содержит состояние и доступную часть вывода. При потере связи используйте тот же `--id RUN` и исходные параметры. Сохраните также ID задачи на хосте, чтобы найти её в истории агента после окончания профиля. При ошибке `profile_host_changed` CLI сообщает категорию изменения. Проверьте учётную запись, маршрут или ключ указанного хоста перед выдачей нового профиля.

## English

`consolecrypt-cli` is the ConsoleCrypt command-line client. From 0.9.14 it ships
with the macOS, Windows and Linux installers and works with the same profiles as
the app; the vault, keys and credentials are not copied.

**Settings → CLI utility → Install CLI commands** links it into
`/usr/local/bin` on macOS (asking for the administrator password when needed),
adds the installation's `bin` folder to the user PATH on Windows, and links it
into `~/.local/bin` on Linux. If the CLI directory is missing from PATH, select
**Add to PATH**. On macOS and Linux, Settings shows which shell file it will
update. For unsupported shells, it shows the directory to add manually.
Open a new terminal and run `consolecrypt-cli --version`. Remove CLI commands removes only the link
or PATH entry ConsoleCrypt created; a foreign file of the same name is left
alone. Phones have no command line.

`consolecrypt-cli --help` lists the commands: profiles, unlock-check, host,
cred, ssh (interactive, or `-- COMMAND`), tunnel, sftp, sync, device, backup,
recovery-kit, passphrase and ai. Global flags: `--profile`, `--json`,
`--offline`, `-v`. Secrets come from a prompt or, for automation, from
`CC_PASSPHRASE`, `CC_PASSWORD`, `CC_SECRET`, `CC_KEY_PASSPHRASE`,
`CC_SSH_PASSWORD` and `CC_RECOVERY_KEY`. Plain `http://` is allowed only for
this computer; `--insecure-http` is for a trusted local network only. The app
and the CLI can use one profile at the same time; avoid editing the same item in
both at once. `consolecrypt-cli --version` shows the app release it ships with; on
macOS the CLI finds the profiles where the app keeps them (including the folder of
earlier builds inside `~/Library/Containers`); `--data-dir` or
`CONSOLECRYPT_DATA_DIR` chooses another folder.

### CLI access to SSH hosts

Open **CLI access** in the right sidebar. Search for a host by name or address, or add a group. Review the selected hosts, access level and duration (15 or 30 minutes, or 1, 2, 4, 8 or 12 hours). Group membership is captured when the profile is granted. Each host needs a verified SSH key and a session agent installed for the selected Linux account. You can grant access with the terminal tab closed.

| Access level | Available actions |
| --- | --- |
| Read | Read hostname, uptime and disk usage. Find failed systemd services and Docker containers, inspect their status and read recent logs. |
| Read and write | Also save a note in the task’s private directory on the host. |
| Read, write and execute | Also prepare a new container deployment. The owner reviews the image, name, host and ports in the sidebar and approves the deployment. |
| Limited | The owner authorizes an individual task on one host, including its exact arguments and whether to share output. |

Local tools running under your OS account can use the profile. ConsoleCrypt masks recognized passwords, keys and tokens in CLI output. Application logs can still contain sensitive data. Revocation, expiry, vault lock and desktop exit end access. A job that has already started can finish on the host. Existing SSH tabs continue independently.

### Ask an AI agent

Under **Settings → CLI utility**, install the CLI and the `cc-cli` skill for Claude Code, Codex, Antigravity or OpenCode. Check installation status, update or reinstall from the same screen. For example, in Codex:

- `$cc-cli An application crashed on the test host. Find out what happened.` The agent checks services and containers and reads the relevant recent logs.
- `$cc-cli Deploy redis:7 on the test host in Docker as cache.` For public Docker Hub tags the CLI resolves the digest. Review the plan in **CLI access**. Approving the plan in ConsoleCrypt starts the deployment. The AI reads the result using the same run ID and checks that the container is running. Specify a port if needed. Ports are published on the host loopback interface. Other registries require a verified digest.
- `$cc-cli What happened to run RUN?` The agent reads the existing result and exit code.

For integrations, call `consolecrypt-cli access info` for the public profile ID, expiry, hosts and operations. Use `access run failed_services --scope PROFILE --host HOST` for discovery, then `access result RUN --scope PROFILE --host HOST` to read the result. Inspect a service using `access run service_logs --target example.service --scope PROFILE --host HOST`. Reuse the same arguments and `--id RUN` after a lost reply. Keep the per-host task ID for the session agent history after the profile ends. If a security-sensitive SSH property changes, the CLI reports its category in `profile_host_changed`. Check the account, route or host key before granting fresh access.
