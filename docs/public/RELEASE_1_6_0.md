# ConsoleCrypt 1.6.0

## Русский

В редакторе ConsoleCrypt теперь можно открыть два файла рядом, посмотреть правки ИИ и отправить коммит прямо из проекта по SSH. В «Автоматизации» появились вкладки, палитра команд и поиск по проекту. А если связь оборвалась, команда `cc-session` поможет вернуться в сессию агента с любого SSH-терминала.

- **Как обновиться**. Обновите клиент обычным способом. Старые хранилища открываются без ручного переноса. Чтобы получить `cc-session` на Linux, дождитесь завершения активных сессий и задач, затем нажмите «Обновить агент» в панели агента на каждом нужном хосте.
- **Редактор**. Разделите окно, настройте ширину панелей и прокручивайте файлы независимо. Откройте палитру команд без открытого файла. Добавили мультикурсор, миникарту, сворачивание блоков, сниппеты и настраиваемые сочетания клавиш.
- **Git**. Работайте с локальными и SSH-проектами. Смотрите историю и разницу по файлам, добавляйте файлы в индекс, создавайте ветки и коммиты. На панели Git доступны Fetch, Pull и Push.
- **Большие логи**. Файлы UTF-8 больше 4 МиБ с диска и по SFTP можно читать по частям. Перейдите в конец и включите «Следить за новыми строками». Поиск работает в открытой части.
- **Правки ИИ**. Сравните изменения с черновиком до правок. Если файл изменился на диске, выберите нужные фрагменты из трёх версий. В чате редактора снова отображаются списки и блоки кода Markdown.
- **Ansible**. В «Автоматизации» используются общие инструменты редактора. Дерево проектов осталось слева, а команды редактора и действия Ansible доступны справа.
- **SSH-сессии и задачи**. Под тем же пользователем Linux выполните `cc-session ls`, затем `cc-session attach NAME`. Нажмите `Ctrl+]`, чтобы отсоединиться и оставить процесс работать. Удаляйте результаты завершённых задач по одной или сразу несколько. После подтверждения с хоста удаляются команды, вывод и вложения для всех устройств. Сохраняется только служебный ID.
- **Зависимости**. Обновили SQLite, SQLCipher, GTK и библиотеки SSH. Исправления для SQLite и GLib теперь входят в используемые версии библиотек. При переходе на `time` сохранили формат дат.
- **Платформы**. Доступны пакеты для Windows x64, macOS Intel и Apple Silicon, Linux x64 и ARM64, Android ARM64. Архив iOS предназначен только для Simulator на Mac. Для Android из RuStore используйте обновление магазина.

![ConsoleCrypt 1.6.0](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.6.0/docs/public/release-covers/1.6.0-ru.png)

## English

Open two files side by side, review an AI edit and push a commit from an SSH project in ConsoleCrypt. Automation now shares the editor’s tabs, command palette and project search. If your connection drops, use `cc-session` to return to an agent session from any SSH terminal.

- **Upgrading**. Update the client as usual. Existing vaults open without manual migration. To install `cc-session` on Linux, wait for active sessions and tasks to finish, then select Update agent in the agent panel on each host you use.
- **Editor**. Resize the two panes and scroll them independently. Open the command palette before selecting a file. Use multiple cursors, a minimap, folding, snippets and custom shortcuts.
- **Git**. View history and diffs, stage files, create branches and commit changes in local and SSH projects. Fetch, pull and push from the Git panel.
- **Large logs**. Read local and SFTP UTF-8 files over 4 MiB in chunks. Jump to the end and follow new lines. Search works within the current chunk.
- **AI edits**. Compare a suggestion with the draft you had before the edit. If the file also changed on disk, use the three-way merge view to resolve conflicts. Editor chat renders Markdown lists and code blocks again.
- **Ansible**. Use familiar editor tools in Automation. The project tree stays on the left. Editor commands and Ansible actions are on the right.
- **SSH sessions and tasks**. Sign in as the same Linux user. Run `cc-session ls`, then `cc-session attach NAME`. Press `Ctrl+]` to detach and leave the process running. Select one or more finished tasks to delete their results. Confirmation removes commands, output and attachments from the host for every device. Only the task ID remains.
- **Dependencies**. Updated SQLite, SQLCipher, GTK and SSH libraries. The libraries now include the SQLite and GLib fixes. Moving to `time` preserves the existing timestamp format.
- **Platforms**. Packages cover Windows x64, macOS on Intel and Apple silicon, Linux x64 and ARM64, and Android ARM64. The iOS archive runs only in Simulator on a Mac. If you installed via RuStore, update through the store.

![ConsoleCrypt 1.6.0](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.6.0/docs/public/release-covers/1.6.0.png)

## Español

Abre dos archivos en paralelo, revisa los cambios de la IA y envía un commit desde un proyecto SSH. Automatización comparte las pestañas, la paleta de comandos y la búsqueda del editor. Si se corta la conexión, vuelve a la sesión del agente con `cc-session` desde cualquier terminal SSH.

- **Actualización**. Actualiza el cliente como de costumbre. Las bóvedas existentes se abren sin migración manual. Para instalar `cc-session` en Linux, espera a que terminen las sesiones y tareas activas y actualiza el agente desde su panel en cada servidor.
- **Editor**. Ajusta el ancho de los paneles y desplázate por cada archivo por separado. Usa la paleta sin abrir un archivo, varios cursores, el minimapa, el plegado de código, fragmentos y atajos personalizables.
- **Git**. Consulta el historial y las diferencias, prepara archivos, crea ramas y confirma cambios en proyectos locales y por SSH. El panel incluye Fetch, Pull y Push.
- **Registros grandes**. Lee archivos UTF-8 de más de 4 MiB por partes en disco o por SFTP. Salta al final y sigue las líneas nuevas. La búsqueda se limita a la parte visible.
- **IA**. Compara la propuesta con el borrador anterior y resuelve conflictos entre tres versiones si el archivo cambió en disco. El chat vuelve a mostrar listas y bloques de código Markdown.
- **Ansible**. El árbol de proyectos permanece a la izquierda. Los comandos del editor y las acciones de Ansible están a la derecha.
- **Sesiones y tareas**. Con el mismo usuario de Linux, ejecuta `cc-session ls` y luego `cc-session attach NAME`. Pulsa `Ctrl+]` para desconectarte sin detener el proceso. Al confirmar el borrado de una o varias tareas terminadas, el agente elimina del servidor los comandos, la salida y los adjuntos para todos los dispositivos. Solo conserva el ID.
- **Dependencias**. Actualizamos SQLite, SQLCipher, GTK y las bibliotecas SSH. Las correcciones de SQLite y GLib ya vienen incluidas. Se conserva el formato de fechas al pasar a `time`.
- **Plataformas**. Windows x64, macOS Intel y Apple silicon, Linux x64 y ARM64, Android ARM64. El archivo de iOS es solo para Simulator en Mac. Si instalaste la aplicación desde RuStore, actualízala en la tienda.

## 简体中文

在 ConsoleCrypt 中并排打开两个文件，检查 AI 修改，并直接从 SSH 项目推送提交。自动化界面也能使用编辑器的标签页、命令面板和项目搜索。连接中断后，可从任意 SSH 终端通过 `cc-session` 返回代理会话。

- **升级**。按常规方式更新客户端即可，无需手动迁移已有的保险库。要在 Linux 上安装 `cc-session`，请等待活动会话和任务结束，然后在每台主机的代理面板中更新代理。
- **编辑器**。两个窗格可独立滚动和调整宽度。无需打开文件即可使用命令面板。支持多光标、代码缩略图、折叠、代码片段和自定义快捷键。
- **Git**。在本地或 SSH 项目中查看历史记录和差异、暂存文件、创建分支并提交。Git 面板支持 Fetch、Pull 和 Push。
- **大型日志**。分段读取本地或 SFTP 上超过 4 MiB 的 UTF-8 文件。跳至文件末尾并跟踪新增行。搜索范围为当前分段。
- **AI 编辑**。将修改与原草稿对比。若磁盘上的文件也有更新，可通过三方合并解决冲突。编辑器聊天恢复了 Markdown 列表和代码块的显示。
- **Ansible**。自动化界面左侧保留项目树，右侧可使用编辑器命令及 Ansible 操作。
- **SSH 会话与任务**。以同一 Linux 用户登录，依次运行 `cc-session ls` 和 `cc-session attach NAME`。按 `Ctrl+]` 断开连接，进程继续运行。可选择一个或多个已结束的任务。确认删除后，主机上的命令、输出和附件将对所有设备移除，仅保留任务 ID。
- **依赖**。更新了 SQLite、SQLCipher、GTK 和 SSH 库。SQLite 和 GLib 的修复已包含在依赖中。改用 `time` 后保留原有时间戳格式。
- **平台**。提供 Windows x64、macOS Intel 和 Apple 芯片、Linux x64 和 ARM64、Android ARM64 的安装包。iOS 压缩包仅适用于 Mac 上的 Simulator。通过 RuStore 安装的用户请在商店更新。
