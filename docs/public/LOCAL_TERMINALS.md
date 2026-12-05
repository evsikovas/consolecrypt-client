# Локальные терминалы / Local terminals — 0.5

## Русский

### Режим «Только терминал»

- **Windows.** Откройте «Пуск» → **ConsoleCrypt Terminal**. Установщик также предлагает ярлык на рабочем столе. В переносимой версии запустите `ConsoleCrypt Terminal.cmd`.
- **macOS.** Перетащите **ConsoleCrypt** и **ConsoleCrypt Terminal** из DMG в «Программы». Запускайте **ConsoleCrypt Terminal** через Finder или Spotlight. Из основного приложения эту же команду можно вызвать через меню «Файл».
- **Linux.** Откройте **ConsoleCrypt Terminal** из списка приложений. Команда для запуска из скрипта — `consolecrypt --terminal-only`.

Режим сразу открывает системную оболочку и работает без входа в хранилище. `Ctrl+T` и `Ctrl+N` (`⌘T` и `⌘N` на Mac) открывают выбор оболочки для новой вкладки. `Ctrl+K` (`⌘K`) открывает палитру. Кнопка рядом с палитрой позволяет перенести вкладки наверх или влево.

[Установка обоих приложений из DMG](https://consolecrypt.dev/guide?lang=ru#first-start-macos-install)

### Локальная оболочка в основном приложении

В серии 0.5 локальная оболочка открывается рядом с SSH-сессиями в разделе
«Терминал». Это процесс на вашем компьютере с правами вашего пользователя.
Сервер синхронизации и SSH-подключение для него не нужны.

1. Откройте «Терминал» и нажмите кнопку новой вкладки либо `Cmd+T` на macOS /
   `Ctrl+T` на Windows. Общая кнопка «+» приложения по-прежнему выбирает
   сохранённые SSH/RDP-подключения.
2. В группе «Локальные оболочки» выберите **zsh** на macOS либо
   **Windows PowerShell**, **Command Prompt** или установленный **PowerShell 7**
   на Windows. Ниже остаются сохранённые SSH-хосты.
3. На Windows каждый установленный дистрибутив **WSL** показан отдельно.
   Можно одновременно открыть Ubuntu, Debian и несколько вкладок одной оболочки.
   ConsoleCrypt не устанавливает WSL и дистрибутивы автоматически.
4. Проверьте название вкладки: локальная оболочка подписана «Этот компьютер»,
   а WSL сохраняет имя дистрибутива. Ввод, изменение размера, управляющие клавиши
   и интерактивные программы работают через PTY (ConPTY на Windows).
5. Закрытие вкладки завершает её процесс. «Перезапустить оболочку» открывает
   новую сессию; это не продолжение старой программы. Блокировка хранилища
   (в том числе автоматическая) не закрывает терминалы: после разблокировки
   локальные и SSH-вкладки продолжают работу; так же сохраняются SSH-туннели,
   RDP-сеансы и сессии Kubernetes. Смена профиля и выход их закрывают.

Закрытие завершает собственную оболочку и её текущую foreground-группу.
Отсоединённые фоновые процессы (например, запущенные через `nohup`) отдельно
не разыскиваются; весь WSL-дистрибутив не останавливается.

Для локальной вкладки нет действия SFTP: SFTP работает через SSH-хост.
Локальные оболочки не создают фиктивные записи хостов и не синхронизируются как
SSH-подключения. В 0.5 они доступны на macOS и Windows; Linux, Android и iOS
продолжают использовать существующие удалённые подключения.

[Многострочная вставка в PowerShell](https://consolecrypt.dev/guide?lang=ru#local-terminals-powershell-paste)

### Изображения в терминале

В Windows откройте PowerShell или cmd в ConsoleCrypt или ConsoleCrypt Terminal и введите `imgcat ".\Мои фото\снимок.png"`. Утилита входит в комплект приложения и принимает файлы размером до 16 МиБ каждый.

В локальной вкладке macOS или Linux можно вывести картинку рядом с текстом. Если установлен комплект утилит kitty, выполните:

```sh
kitten icat ./photo.png
```

Для установленной утилиты iTerm2 используйте `imgcat ./photo.jpg`. В локальных zsh и bash КК автоматически выбирает быструю передачу одним блоком, если утилита поддерживает `--legacy`. Настраивать алиас не требуется. В tmux и screen способ передачи выбирает сама утилита.

Можно нажимать Enter и вводить новые команды: картинка прокручивается вместе с выводом и видна при прокрутке назад. Ctrl+L убирает видимое превью. Для анимированных файлов отображается статичный кадр.

Для сравнения скорости откройте один и тот же файл командами `time imgcat ./photo.jpg` и `time imgcat --legacy ./photo.jpg`. В режиме `--legacy` утилита iTerm2 передаёт изображение одним сообщением, что может заметно ускорить просмотр. Для проверки подойдёт картинка размером около 1 МБ.

### ИИ и сниппеты

Палитра и чат получают тип выбранной оболочки: zsh, PowerShell, cmd либо
POSIX shell для WSL. Локальный терминал не получает выдуманный адрес SSH-хоста.
Текст вывода передаётся в ИИ только при явном выборе контекста; проверьте его
перед отправкой выбранному провайдеру.

Для локальной вкладки доступно **«Вставить» без Enter**. Кнопка автоматического
исполнения AI-команд и сниппетов отключена; массовый запуск предназначен для SSH.
Проверьте вставленный текст и, если хотите выполнить его, нажмите Enter сами.
Обычный ввод в терминале не ограничен этим правилом.

### Обновление macOS

Для обычной локальной zsh-сессии вне контейнера пакет 0.5 работает без App Sandbox;
текущая сборка подписывается ad-hoc и не нотарифицирована. Hardened Runtime
включается только при сборке с Developer ID; это не свойство текущего ad-hoc-пакета. При обновлении приложение ищет прежние
данные профиля и локального ИИ в контейнере 0.4.1 и использует их на месте.
Не удаляйте контейнер, vault, файлы модели или системную связку ключей.
Если оба каталога содержат данные либо прежний каталог недоступен, приложение
показывает ошибку до создания профиля: оно не объединяет разные хранилища и не
подменяет прежний профиль пустым. Сохраните резервную копию перед обновлением.

### Руководство и проверка

[Глава со снимками RU](https://consolecrypt.dev/guide?lang=ru#local-terminals) ·
[English guide](https://consolecrypt.dev/guide?lang=en#local-terminals).
Снимки 0.5 — настоящие Flutter-виджеты с синтетическими оболочками и текстом.
WSL-экран демонстрирует Windows-вариант интерфейса в widget-тесте, а не запуск
Windows или WSL. Проверки установленного пакета отмечаются отдельно в
[заметках выпуска](RELEASE_0_5_2.md).

## English

### Terminal Only mode

- **Windows.** Select **ConsoleCrypt Terminal** from Start. The installer also offers a desktop shortcut. In the portable ZIP, open `ConsoleCrypt Terminal.cmd`.
- **macOS.** Drag **ConsoleCrypt** and **ConsoleCrypt Terminal** from the DMG to Applications. Open **ConsoleCrypt Terminal** from Finder or Spotlight. You can also open it from the main app’s File menu.
- **Linux.** Open **ConsoleCrypt Terminal** from the application menu, or run `consolecrypt --terminal-only`.

Terminal Only starts the system shell without opening your vault. Press `Ctrl+T` or `Ctrl+N` (`⌘T` or `⌘N` on Mac) to choose a shell for a new tab. Use `Ctrl+K` (`⌘K`) for the command palette. The button next to the palette moves the tabs to the top or the left.

### Inline images

On Windows, open PowerShell or Command Prompt in ConsoleCrypt or ConsoleCrypt Terminal and run `imgcat ".\My photos\photo.png"`. The bundled command accepts files up to 16 MiB each.

In a local macOS or Linux tab, run the installed kitty command `kitten icat ./photo.png` or the iTerm2 utility `imgcat ./photo.jpg`. Local zsh and bash sessions automatically use single-block transfer when the installed sender supports `--legacy`. No alias is needed. Inside tmux or screen, the sender selects its own transport.

Press Enter or run another command to continue. The image scrolls with the output and remains visible when you scroll back. Ctrl+L dismisses a visible `imgcat` preview. Animated files show a still frame.

To compare speeds, open the same file with `time imgcat ./photo.jpg` and `time imgcat --legacy ./photo.jpg`. In legacy mode iTerm2 imgcat sends the image in one message, which can substantially shorten the transfer. An image around 1 MB works well for this comparison.

### Local shells in the main app

The 0.5 series adds local shells alongside SSH tabs. Open **Terminal** and
use its new-tab button, `Cmd+T` on macOS or `Ctrl+T` on Windows. Choose **zsh** on
macOS, or **Windows PowerShell**, **Command Prompt**, installed **PowerShell 7**
and individual **WSL** distributions on Windows. The app's global “+” still opens
the saved SSH/RDP connection picker. ConsoleCrypt does not install WSL itself.

Each local process runs as your current OS user through a PTY/Windows ConPTY.
Tabs support interactive input, control keys, resizing and independent sessions.
The label identifies this computer or the exact WSL distribution. Closing a tab,
locking the vault, switching profiles or quitting closes the local process;
Restart shell starts a new session. Closing terminates the owned shell and its
current foreground process group; detached/background processes such as `nohup`
are not searched for, and the entire WSL distribution is not stopped.
SFTP remains an SSH action. No synthetic SSH
host is saved or synced. Linux, Android and iOS do not offer local shells in 0.5.

AI receives the explicit shell dialect and only context you choose to attach.
For local tabs, AI commands and snippets offer **Insert without Enter**, while
automatic execution is disabled. Review the text, then press Enter yourself if
you want to run it. Ordinary terminal input works normally; multi-run targets
SSH sessions only.

The 0.5 macOS package removes App Sandbox to run ordinary local shells. The
current build is ad-hoc signed and not notarized; Hardened Runtime applies only
to the Developer ID signing path. It reuses populated 0.4.1 container storage in place,
including profiles and local models. Keep that container, vault and Keychain.
If both old and new storage locations contain data or old storage cannot be
read, startup stops with an explanation rather than silently creating an empty
profile. Save a backup before upgrading.

Guide screenshots use actual Flutter widgets with synthetic profiles and output.
The Windows/WSL picker is a widget-test rendering, not proof of a native Windows
or WSL run. Installed-package checks are reported separately in the release notes.

## Палитра команд / Command palette (0.5.5)

В палитре ⌘K на macOS или Ctrl+K на Windows выберите **Новый локальный
терминал**. На macOS сразу открывается zsh; на Windows — выбор PowerShell,
cmd или отдельного установленного дистрибутива WSL.

In the ⌘K / Ctrl+K palette, choose **New local terminal**. macOS opens zsh;
Windows offers PowerShell, cmd and each installed WSL distribution.
