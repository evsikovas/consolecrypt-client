# Командная строка: consolecrypt-cli

`consolecrypt-cli` — консольный клиент ConsoleCrypt. Он входит в установщики для
macOS, Windows и Linux (с версии 0.9.14) и работает с теми же профилями, что и
приложение: хранилище, ключи и учётные данные не копируются.

## Установка

**Настройки → Командная строка → «Установить команды CLI»**:

- **macOS** — ссылка `/usr/local/bin/consolecrypt-cli` на файл внутри
  `ConsoleCrypt.app`. Если папка принадлежит системе, macOS спросит пароль
  администратора.
- **Windows** — папка `bin` программы добавляется в PATH пользователя.
- **Linux** (DEB, RPM) — ссылка `~/.local/bin/consolecrypt-cli` на
  `/opt/consolecrypt/consolecrypt-cli`. Если `~/.local/bin` нет в PATH, раздел
  подскажет это; добавьте папку в настройки своей оболочки.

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

## Временный доступ CLI

Откройте SSH-хост с сессией и перейдите в **Агент сессий → Задачи → Временный доступ CLI**. Выберите хосты по одному или добавьте группу. Отметьте разрешённые операции и срок доступа — 15, 30 или 60 минут. КК запомнит конкретные хосты. Добавленные в группу позднее серверы потребуют нового разрешения.

`consolecrypt-cli access info` показывает ID профиля, хосты, операции и срок. Например, `access run uptime --profile PROFILE --all` проверяет время работы серверов группы. Для отдельных хостов передайте один или несколько `--host HOST`. Команда `access result RUN --profile PROFILE --all` возвращает состояние, код завершения и вывод по каждому хосту. Сохраните ID запуска и ID задач на хостах. После обрыва связи повторяйте отправку с теми же параметрами и `--id RUN`.

Права действуют для локальных инструментов вашей учётной записи. КК передаёт ключ через системное хранилище. Отзыв профиля, блокировка хранилища, выход из приложения и истечение срока прекращают доступ. Уже запущенные задачи могут завершиться на хосте. Их результаты доступны в истории задач.

Среди операций есть сведения о системе, место на диске, время работы хоста, сохранение заметки задачи, установка и запуск nginx и chrony. Для установки нужен APT и соответствующие права на сервере. Пакет может запустить службу во время установки.

## Задачи для ИИ-агента

В **Настройки → Командная строка → Установить скиллы** выберите Claude Code, Codex, Antigravity или OpenCode и нажмите **Установить скиллы**. КК установит `cc-run` и `cc-result` для текущего пользователя. Значок рядом с названием агента открывает его инструкцию. Для установки только в одном проекте используйте CLI с флагом `--project`.

Для [Codex](https://developers.openai.com/codex/skills/) и [OpenCode](https://opencode.ai/docs/skills/) КК использует общую папку `~/.agents/skills`. Для [Claude Code](https://code.claude.com/docs/en/skills) это `~/.claude/skills` с учётом `CLAUDE_CONFIG_DIR`, для [Antigravity](https://antigravity.google/docs/skills/) — `~/.gemini/config/skills`.

Чтобы предложить команду, ИИ вызывает, например, `consolecrypt-cli task propose -- /usr/bin/systemctl is-active nginx`. Для рабочей папки добавьте `--cwd /srv/app` перед `--`. CLI сохраняет программу и аргументы локально и возвращает ID. В течение 15 минут откройте нужный SSH-хост. Если у него ещё нет сессии, создайте её кнопкой «+» в панели агента. В разделе **Задачи** выберите **Предложения ИИ**. Проверьте пользователя, программу, аргументы и рабочую папку. **Подтвердить и запустить** открывает вкладку и запускает команду с этим ID. Для чтения результата ИИ понадобится выданный вами ключ.

В настольном КК откройте нужное SSH-подключение к Linux и выберите **Агент сессий → Задачи → Разрешить задачу CLI**. Укажите программу (например, `/usr/bin/uptime`), аргументы по одному на строку и рабочую папку. После подтверждения КК откроет отдельную вкладку. Программа запустится, когда локальный CLI получит команду `task start`.

Скопируйте ключ доступа в защищённый ввод инструмента или передайте через переменную окружения `CC_TASK_ACCESS` только этому процессу. В контексте ИИ достаточно сохранить ID задачи. Ключ действует 15 минут. Блокировка хранилища и выход из приложения закрывают доступ. Уже запущенная программа продолжает работу на сервере.

Чтобы самому проверить запуск сразу после копирования ключа, выполните в PowerShell `Get-Clipboard | consolecrypt-cli task start` или на macOS `pbpaste | consolecrypt-cli task start`. Так в истории команд останется только команда. В ответе CLI будет ID задачи.

| Команда | Что возвращает |
|---|---|
| `consolecrypt-cli task start` | ID и состояние согласованного запуска. Повтор безопасен. |
| `consolecrypt-cli task status ID` | Состояние и код завершения программы. |
| `consolecrypt-cli task wait ID --seconds 30` | Состояние после ожидания. Код CLI 3 означает, что время ожидания вышло. |
| `consolecrypt-cli task result ID` | При разрешении на вывод — последние 4 КиБ общего потока stdout и stderr. Поле `truncated` указывает на усечение. |

После перезапуска откройте тот же SSH-хост под той же учётной записью, откройте задачу в списке **Задачи** или найдите её по ID. В карточке видны состояние, код завершения и конец вывода. Чтобы поделиться результатом, выберите **Доступ для CLI** и разрешите только статус или чтение вывода. Новый ключ заменяет старый. Результат и параметры запуска хранятся на сервере в закрытой папке пользователя. Администратор сервера имеет к ним доступ.

Команда `consolecrypt-cli skill setup --agent codex --project` установит скилл в текущий проект. Доступны также `claude`, `antigravity`, `opencode` и `pi`. Команды `skill show`, `skill status` и `skill remove` позволяют прочитать инструкции, проверить и удалить установку. Для проверки и удаления укажите те же `--agent` и `--project`.

В чате Codex напишите `$cc-run Запусти разрешённую задачу и верни её ID`.

Для проверки существующей задачи установите второй скилл командой `consolecrypt-cli skill setup --kind results --agent codex --project`, выдайте доступ на чтение и напишите `$cc-result Покажи результат задачи <ID>`. Подставьте ID, который вернул первый запуск.

Для внешнего ИИ выделите инструменту только команды `task` и ключ конкретной задачи. Обычная оболочка с доступом к SSH-ключам, паролю хранилища или профилю пользователя имеет собственные права независимо от этого механизма. Выбирайте программу и аргументы с учётом прав SSH-пользователя. Секреты в аргументах будут видны в параметрах процесса.

## English

`consolecrypt-cli` is the ConsoleCrypt command-line client. From 0.9.14 it ships
with the macOS, Windows and Linux installers and works with the same profiles as
the app; the vault, keys and credentials are not copied.

**Settings → Command line → Install CLI commands** links it into
`/usr/local/bin` on macOS (asking for the administrator password when needed),
adds the installation's `bin` folder to the user PATH on Windows, and links it
into `~/.local/bin` on Linux (the section tells you when that folder is not on
PATH). Open a new terminal afterwards. Remove CLI commands removes only the link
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

### Temporary CLI access

Open an SSH host with a session and choose **Session agent → Tasks → Temporary CLI access**. Select individual hosts or add a group, select the operations, and set a lifetime of 15, 30 or 60 minutes. Group membership is captured at approval. Local tools under the same OS account can use this profile and read its task output. The desktop uses the OS credential store to deliver access. Locking the vault, closing ConsoleCrypt, expiration or revocation ends new access. A job already started on a host can finish.

`consolecrypt-cli access info` lists the public profile ID and selected host IDs. Use `access run uptime --profile PROFILE --all` for the entire approved set or repeat `--host HOST` for particular hosts. Use `access result RUN --profile PROFILE --all` to see per-host state, exit code and bounded output. Each response identifies the host's task in the desktop history. Reuse `--id RUN` with the same arguments when retrying a submission.

Read operations show system information, uptime, disk usage or the status of nginx and chrony. Write access can save an individual task note. Execute access can install the nginx or chrony package through APT and start the selected service. Each operation requires its own selection. The target needs a verified native SSH route and the ConsoleCrypt session agent. Package and service operations require existing OS permissions. APT may start the installed service during installation.

### Agent tasks

Under **Settings → Command line → Install skills**, choose Claude Code, Codex, Antigravity or OpenCode, then select **Install skills** to install both `cc-run` and `cc-result` for your user account. The link next to each agent opens its instructions. For a project-only installation, use the CLI with `--project`.

ConsoleCrypt uses the shared `~/.agents/skills` directory for [Codex](https://developers.openai.com/codex/skills/) and [OpenCode](https://opencode.ai/docs/skills/). For [Claude Code](https://code.claude.com/docs/en/skills) it uses `~/.claude/skills`, respecting `CLAUDE_CONFIG_DIR`. For [Antigravity](https://antigravity.google/docs/skills/) it uses `~/.gemini/config/skills`.

An agent can suggest a command with `consolecrypt-cli task propose -- /usr/bin/systemctl is-active nginx`. Add `--cwd /srv/app` before `--` to specify a working directory. The CLI stores the arguments locally and returns a public ID. Within 15 minutes open the intended SSH host. If it has no sessions yet, use **+** in the session agent panel to create one. Choose **Tasks → AI proposals**. Review the account, executable, arguments and directory. **Approve and run** opens a tab and launches the command with that ID. Reading the result requires a separate access key from you.

On a desktop SSH connection to the chosen Linux account, open **Session agent → Tasks → Authorize a CLI task**. Choose an absolute executable such as `/usr/bin/uptime`, one literal argument per line, and an optional working directory. Approval opens a dedicated tab. The local tool starts the approved program with `consolecrypt-cli task start` and keeps the returned task ID.

Pass the access key through protected stdin or a process-scoped `CC_TASK_ACCESS` environment variable. Keep it out of chat and shell history. Access lasts 15 minutes and closes when the vault locks or the desktop exits. A running process continues on the host. Use `task status ID` for the state and exit code or `task wait ID --seconds 30` to wait. CLI exit code 3 means the wait timed out. With explicit output permission, `task result ID` includes the last 4 KiB of combined stdout and stderr plus a truncation flag.

After restarting the desktop, reconnect to the same SSH account, select a task under **Tasks** or find it by ID. Its details show the status, exit code and latest output. To share the result, choose **CLI access**, then **Allow status only** or **Allow CLI to read output**. A new grant replaces the previous one. The host stores arguments and results in a private account directory accessible to its administrator. Scope the external tool to the task commands and its own key. A general-purpose shell with access to SSH keys or vault credentials retains its ordinary account privileges. Keep secrets out of process arguments.

For a manual check immediately after copying the key, use `Get-Clipboard | consolecrypt-cli task start` in PowerShell or `pbpaste | consolecrypt-cli task start` on macOS. The returned JSON contains the task ID.

Use `consolecrypt-cli skill setup --agent codex --project` to install the guide into the current project. Supported selectors are `codex`, `claude`, `antigravity`, `opencode` and `pi`. Use `skill show` to read the shipped guide, or `skill status` and `skill remove` with the original location flags.

In Codex, write `$cc-run Start the approved task and return its ID`.

To check an existing run, install the second skill with `consolecrypt-cli skill setup --kind results --agent codex --project`, grant read access, and write `$cc-result Show the result of task <ID>`. Use the ID returned by the original launch.
