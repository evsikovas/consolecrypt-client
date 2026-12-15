# ConsoleCrypt 1.5.5

## Русский

Собственный агент SSH-сессий ConsoleCrypt, агентская диагностика через ИИ и переработанный Runner автоматизации. ConsoleCrypt сохраняет работу при обрыве связи и даёт ИИ только индивидуально выданные права на выбранные серверы.

### Собственный агент SSH-сессий ConsoleCrypt

**SSH + tmux:** SSH → PTY ввода → клиент tmux → сервер tmux → PTY сессии. Два псевдотерминала.

**SSH + Агент ConsoleCrypt:** SSH → сокет Агента → Агент ConsoleCrypt → PTY сессии. Один псевдотерминал — на один меньше.

Агент хранит именованные сессии и журнал вывода на Linux-хосте. После разрыва связи или перезапуска клиента откройте сессию под тем же пользователем Linux. Подключённые устройства видят общий терминал и могут вводить команды. Можно оставить процесс в фоне или завершить его для всех. После перезагрузки сервера журнал может сохраниться, но процесс придётся запустить заново.

### Агентская диагностика и доступ ИИ

- **Диагностика через ИИ**. Из чата можно запросить состояние серверов, служб, контейнеров, дисков и журналов. Для операций доступны CLI-скиллы, которые используют существующий контрольный интерфейс ConsoleCrypt и возвращают результат по публичному ID задачи.
- **Индивидуальный доступ**. Владелец выдаёт ИИ отдельные разрешения для каждого сервера и ограничивает срок действия профиля. Развёртывание контейнеров, порты, остановка и удаление, запуск скриптов и обслуживание хоста требуют отдельного подтверждения.
- **Работа с проектами**. История ИИ сохраняется в проекте. Доступны компактные подсказки скиллов, редактирование последнего сообщения и загрузка файлов или скриптов для последующего подтверждённого запуска.
- **Скилл cc-cli.** Версия скилла включает номер сборки настольного клиента. Сравните установленную и встроенную версии в настройках CLI. В чате подсказка открывается над кнопкой `$cc-cli`.

### Переработанный Runner автоматизации

- **Фоновые задания Ansible**. Изолированный Агент продолжает работу после отключения клиента. Журнал показывает реальные этапы выполнения, а после переподключения доступны статус и сохранённые события.
- **Установка и обновление.** ConsoleCrypt выбирает пакет по архитектуре, glibc и systemd. Уже установленный агент можно проверить и добавить в список без переустановки. Обновление на месте сохраняет идентификатор Runner, задания и расписания.
- **Синхронизация Runner.** На другое устройство передаются имя, тип и привязка к SSH-хосту. Пароли, ключи и права на запуск в этот список не входят. Проверьте агент на новом устройстве перед подключением.
- **Проекты и задания.** В меню «+» можно создать проект, даже если открыт другой. Ненужную запись можно убрать из библиотеки с сохранением файлов и истории. При прокрутке вывода кнопки «Повторить» и «Закрыть» остаются на панели с непрозрачным фоном.
- **Контроль удаления и результатов**. Удаление Агента с сервера требует подтверждения. Ошибки отображаются в карточке нужного Runner, а внутренние имена inventory заменяются адресами хостов во всём журнале.

### Аудит безопасности

Проведён аудит зависимостей, изоляции и прав доступа. Обновлены `p521`, `ecdsa` и `serde` после обнаружения новой уязвимости и отозванных пакетов. Данные приложения используют `~/.consolecrypt` с миграцией профилей. Проверенное локальное исправление SQLite/SQLCipher сохранено, а уязвимый registry-пакет запрещён.

## English

ConsoleCrypt’s own SSH session agent, AI-assisted diagnostics and a redesigned automation Runner. ConsoleCrypt preserves work across disconnects and gives AI only individually granted permissions for selected servers.

### ConsoleCrypt’s own SSH session agent

**SSH + tmux:** SSH → input PTY → tmux client → tmux server → session PTY. Two pseudo-terminals.

**SSH + ConsoleCrypt Agent:** SSH → Agent socket → ConsoleCrypt Agent → session PTY. One pseudo-terminal fewer.

The agent keeps named sessions and an output journal on the Linux host. After a disconnect or client restart, reopen the session with the same Linux account. Connected devices share the terminal and can all enter commands. Leave the process running in the background or end it for everyone. The journal may survive a server reboot, but the process must be started again.

### AI diagnostics and access

- **AI-assisted diagnostics**. Chat can inspect servers, services, containers, disks and logs. CLI skills use ConsoleCrypt's control interface and return results through public task IDs.
- **Individual access**. The owner grants separate permissions for each server and limits profile lifetime. Container deployment, ports, stop/removal, scripts and host maintenance require separate confirmation.
- **Project work**. AI history is retained per project. Compact skill hints, previous-message editing and file or script uploads support separately reviewed execution.
- **cc-cli skill.** The skill version includes the desktop client build number. Compare installed and bundled versions in CLI settings. The chat hint opens above the `$cc-cli` button.

### Redesigned automation Runner

- **Background Ansible jobs**. An isolated Agent continues after the client disconnects. Logs show actual execution stages, and status and saved events remain available after reconnection.
- **Installation and updates.** ConsoleCrypt selects a package by architecture, glibc and systemd. Check an existing agent and add it to the list without reinstalling. In-place updates retain the Runner ID, jobs and schedules.
- **Runner sync.** Devices share a name, type and SSH host reference. The list excludes passwords, keys and permission to run jobs. Check the agent on the new device before connecting.
- **Projects and jobs.** Create a project from the + menu while another project is open. Remove a library entry while keeping files and job history. Retry and Close stay on an opaque bar as you scroll through output.
- **Controlled deletion and results**. Server-side Agent deletion requires confirmation. Errors appear in the affected Runner card, and internal inventory aliases become host addresses throughout the log.

### Security audit

Dependencies, isolation and access permissions were audited. `p521`, `ecdsa` and `serde` were updated after a new vulnerability and yanked packages were detected. Application data uses `~/.consolecrypt` with profile migration. The verified local SQLite/SQLCipher fix is retained, while the vulnerable registry package remains prohibited.

## Español

Agente de sesiones SSH propio de ConsoleCrypt, diagnóstico asistido por IA y un Runner de automatización rediseñado. ConsoleCrypt conserva el trabajo tras las desconexiones y concede a la IA solo permisos individuales para los servidores seleccionados.

### Agente de sesiones SSH propio de ConsoleCrypt

**SSH + tmux:** SSH → PTY de entrada → cliente tmux → servidor tmux → PTY de sesión. Dos pseudoterminales.

**SSH + Agente ConsoleCrypt:** SSH → socket del agente → Agente ConsoleCrypt → PTY de sesión. Un pseudoterminal menos.

El agente mantiene las sesiones con nombre y el registro de salida en el host Linux. Si se corta la conexión o reinicias el cliente, vuelve a abrir la sesión con la misma cuenta de Linux. Los dispositivos conectados comparten la terminal y pueden introducir comandos. Puedes dejar el proceso en segundo plano o finalizarlo para todos. El registro puede conservarse al reiniciar el servidor, pero tendrás que iniciar el proceso de nuevo.

### Diagnóstico y acceso de la IA

- **Diagnóstico asistido**. El chat puede revisar servidores, servicios, contenedores, discos y registros. Las habilidades CLI usan la interfaz de control de ConsoleCrypt y devuelven resultados mediante IDs públicos de tareas.
- **Acceso individual**. El propietario concede permisos separados por servidor y limita la duración del perfil. El despliegue, los puertos, la detención o eliminación, los scripts y el mantenimiento requieren confirmación.
- **Proyectos**. El historial de IA se conserva por proyecto. Hay sugerencias compactas, edición del último mensaje y carga de archivos o scripts para una ejecución revisada.
- **Skill cc-cli.** La versión incluye el número de compilación del cliente de escritorio. Compara la versión instalada con la incluida en los ajustes de la CLI. La ayuda del chat aparece encima del botón `$cc-cli`.

### Runner de automatización rediseñado

- **Ansible en segundo plano**. Un agente aislado continúa tras la desconexión. El registro muestra las etapas reales y conserva el estado y los eventos tras la reconexión.
- **Instalación y actualización.** ConsoleCrypt elige un paquete según la arquitectura, glibc y systemd. Comprueba el agente existente y añádelo a la lista sin reinstalarlo. La actualización conserva el identificador del Runner, los trabajos y las programaciones.
- **Sincronización de Runner.** Se comparten el nombre, el tipo y la referencia al host SSH. La lista excluye las contraseñas, las claves y los permisos de ejecución. Comprueba el agente en el dispositivo nuevo antes de conectarte.
- **Proyectos y trabajos.** Crea un proyecto desde el menú + aunque haya otro abierto. Puedes quitar una entrada de la biblioteca y conservar los archivos y el historial de trabajos. Los botones para reintentar y cerrar permanecen en una barra opaca al desplazarte por la salida.
- **Eliminación y resultados controlados**. Eliminar el agente del servidor requiere confirmación. Los errores aparecen en la tarjeta correspondiente y los alias internos del inventario se convierten en direcciones de host.

### Auditoría de seguridad

Se auditaron dependencias, aislamiento y permisos. Se actualizaron `p521`, `ecdsa` y `serde` tras detectar una nueva vulnerabilidad y paquetes retirados. Los datos usan `~/.consolecrypt` con migración de perfiles. Se conserva la corrección local verificada de SQLite/SQLCipher y el paquete vulnerable del registro sigue prohibido.

## 简体中文

ConsoleCrypt 自有的 SSH 会话代理、AI 辅助诊断和重新设计的自动化 Runner。ConsoleCrypt 在断线后保留工作，并且只向 AI 授予所选服务器的独立权限。

### ConsoleCrypt 自有的 SSH 会话代理

**SSH + tmux：**SSH → 输入 PTY → tmux 客户端 → tmux 服务器 → 会话 PTY。两个伪终端。

**SSH + ConsoleCrypt 代理：**SSH → 代理套接字 → ConsoleCrypt 代理 → 会话 PTY。减少一个伪终端。

代理在 Linux 主机上保留命名会话和输出日志。断线或重启客户端后，使用同一个 Linux 账户重新打开会话。已连接的设备共享终端，都可以输入命令。你可以让进程在后台继续运行，也可以为所有设备结束进程。服务器重启后日志可能仍在，但需要重新启动进程。

### AI 诊断和访问

- **AI 辅助诊断**。聊天可以检查服务器、服务、容器、磁盘和日志。CLI 技能使用 ConsoleCrypt 的控制接口，并通过公开任务 ID 返回结果。
- **独立访问**。所有者分别授予每台服务器的权限并限制配置文件有效期。容器部署、端口、停止或删除、脚本和主机维护均需单独确认。
- **项目工作**。按项目保留 AI 历史，支持紧凑技能提示、编辑上一条消息，以及上传文件或脚本供单独审核后执行。
- **cc-cli 技能。** 技能版本包含桌面客户端的构建号。可在 CLI 设置中比较已安装版本和内置版本。聊天提示显示在 `$cc-cli` 按钮上方。

### 重新设计的自动化 Runner

- **后台 Ansible 任务**。隔离代理在客户端断开后继续运行。日志显示实际执行阶段，重连后仍可查看状态和已保存事件。
- **安装和更新。** ConsoleCrypt 根据架构、glibc 和 systemd 选择软件包。检查已安装的代理后，可以直接添加到列表，无需重新安装。就地更新会保留 Runner 标识、作业和计划。
- **同步 Runner。** 设备之间同步名称、类型和 SSH 主机关联。列表不包含密码、密钥或执行权限。请在新设备上检查代理后再连接。
- **项目与作业。** 打开项目时也可以从“+”菜单新建项目。从库中移除条目会保留文件和作业历史。滚动输出时，重试和关闭按钮始终位于不透明的固定栏中。
- **受控删除和结果**。删除服务器上的代理需要确认。错误显示在对应 Runner 卡片中，内部 inventory 别名会在整个日志中替换为主机地址。

### 安全审计

已审计依赖项、隔离和访问权限。发现新的漏洞和撤回软件包后，更新了 `p521`、`ecdsa` 和 `serde`。应用数据使用 `~/.consolecrypt` 并迁移现有配置文件。保留经过验证的本地 SQLite/SQLCipher 修复，注册表中的漏洞软件包仍被禁止。
