# ConsoleCrypt 1.5.5

## Русский

Новый Агент SSH-сессий, агентская диагностика через ИИ и переработанный Runner автоматизации. ConsoleCrypt сохраняет работу при обрыве связи и даёт ИИ только индивидуально выданные права на выбранные серверы.

### Новый Агент SSH-сессий

**SSH + tmux:** SSH → PTY ввода → клиент tmux → сервер tmux → PTY сессии. Два псевдотерминала.

**SSH + Агент ConsoleCrypt:** SSH → сокет Агента → Агент ConsoleCrypt → PTY сессии. Один псевдотерминал — на один меньше.

ConsoleCrypt подключается к сокету Агента по SSH. Сессия продолжает работу после разрыва подключения или перезапуска приложения, а несколько клиентов могут независимо наблюдать один и тот же процесс.

### Агентская диагностика и доступ ИИ

- **Диагностика через ИИ**. Из чата можно запросить состояние серверов, служб, контейнеров, дисков и журналов. Для операций доступны CLI-скиллы, которые используют существующий контрольный интерфейс ConsoleCrypt и возвращают результат по публичному ID задачи.
- **Индивидуальный доступ**. Владелец выдаёт ИИ отдельные разрешения для каждого сервера и ограничивает срок действия профиля. Развёртывание контейнеров, порты, остановка и удаление, запуск скриптов и обслуживание хоста требуют отдельного подтверждения.
- **Работа с проектами**. История ИИ сохраняется в проекте. Доступны компактные подсказки скиллов, редактирование последнего сообщения и загрузка файлов или скриптов для последующего подтверждённого запуска.

### Переработанный Runner автоматизации

- **Фоновые задания Ansible**. Изолированный Агент продолжает работу после отключения клиента. Журнал показывает реальные этапы выполнения, а после переподключения доступны статус и сохранённые события.
- **Установка и замена**. ConsoleCrypt выбирает пакет по архитектуре, glibc и systemd. При обновлении старый экземпляр останавливается и удаляется, а существующий Runner получает новый UUID без дублирования карточки.
- **Контроль удаления и результатов**. Удаление Агента с сервера требует подтверждения. Ошибки отображаются в карточке нужного Runner, а внутренние имена inventory заменяются адресами хостов во всём журнале.

### Аудит безопасности

Проведён аудит зависимостей, изоляции и прав доступа. Обновлены `p521`, `ecdsa` и `serde` после обнаружения новой уязвимости и отозванных пакетов. Данные приложения используют `~/.consolecrypt` с миграцией профилей. Проверенное локальное исправление SQLite/SQLCipher сохранено, а уязвимый registry-пакет запрещён.

## English

A new SSH session Agent, AI-assisted diagnostics and a redesigned automation Runner. ConsoleCrypt preserves work across disconnects and gives AI only individually granted permissions for selected servers.

### New SSH session Agent

**SSH + tmux:** SSH → input PTY → tmux client → tmux server → session PTY. Two pseudo-terminals.

**SSH + ConsoleCrypt Agent:** SSH → Agent socket → ConsoleCrypt Agent → session PTY. One pseudo-terminal fewer.

ConsoleCrypt connects to the Agent socket over SSH. Sessions survive disconnects and application restarts, and multiple clients can independently observe the same process.

### AI diagnostics and access

- **AI-assisted diagnostics**. Chat can inspect servers, services, containers, disks and logs. CLI skills use ConsoleCrypt's control interface and return results through public task IDs.
- **Individual access**. The owner grants separate permissions for each server and limits profile lifetime. Container deployment, ports, stop/removal, scripts and host maintenance require separate confirmation.
- **Project work**. AI history is retained per project. Compact skill hints, previous-message editing and file or script uploads support separately reviewed execution.

### Redesigned automation Runner

- **Background Ansible jobs**. An isolated Agent continues after the client disconnects. Logs show actual execution stages, and status and saved events remain available after reconnection.
- **Install and replace**. ConsoleCrypt selects packages by architecture, glibc and systemd. Updates stop and remove the old instance, while the existing Runner receives the new UUID without a duplicate card.
- **Controlled deletion and results**. Server-side Agent deletion requires confirmation. Errors appear in the affected Runner card, and internal inventory aliases become host addresses throughout the log.

### Security audit

Dependencies, isolation and access permissions were audited. `p521`, `ecdsa` and `serde` were updated after a new vulnerability and yanked packages were detected. Application data uses `~/.consolecrypt` with profile migration. The verified local SQLite/SQLCipher fix is retained, while the vulnerable registry package remains prohibited.

## Español

Nuevo agente de sesiones SSH, diagnóstico asistido por IA y un Runner de automatización rediseñado. ConsoleCrypt conserva el trabajo tras las desconexiones y concede a la IA solo permisos individuales para los servidores seleccionados.

### Nuevo agente de sesiones SSH

**SSH + tmux:** SSH → PTY de entrada → cliente tmux → servidor tmux → PTY de sesión. Dos pseudoterminales.

**SSH + Agente ConsoleCrypt:** SSH → socket del agente → Agente ConsoleCrypt → PTY de sesión. Un pseudoterminal menos.

ConsoleCrypt se conecta al socket del agente por SSH. Las sesiones continúan tras desconexiones y reinicios, y varios clientes pueden observar el mismo proceso de forma independiente.

### Diagnóstico y acceso de la IA

- **Diagnóstico asistido**. El chat puede revisar servidores, servicios, contenedores, discos y registros. Las habilidades CLI usan la interfaz de control de ConsoleCrypt y devuelven resultados mediante IDs públicos de tareas.
- **Acceso individual**. El propietario concede permisos separados por servidor y limita la duración del perfil. El despliegue, los puertos, la detención o eliminación, los scripts y el mantenimiento requieren confirmación.
- **Proyectos**. El historial de IA se conserva por proyecto. Hay sugerencias compactas, edición del último mensaje y carga de archivos o scripts para una ejecución revisada.

### Runner de automatización rediseñado

- **Ansible en segundo plano**. Un agente aislado continúa tras la desconexión. El registro muestra las etapas reales y conserva el estado y los eventos tras la reconexión.
- **Instalación y sustitución**. ConsoleCrypt elige paquetes por arquitectura, glibc y systemd. La actualización detiene y elimina la instancia anterior; el Runner existente recibe el nuevo UUID sin duplicar la tarjeta.
- **Eliminación y resultados controlados**. Eliminar el agente del servidor requiere confirmación. Los errores aparecen en la tarjeta correspondiente y los alias internos del inventario se convierten en direcciones de host.

### Auditoría de seguridad

Se auditaron dependencias, aislamiento y permisos. Se actualizaron `p521`, `ecdsa` y `serde` tras detectar una nueva vulnerabilidad y paquetes retirados. Los datos usan `~/.consolecrypt` con migración de perfiles. Se conserva la corrección local verificada de SQLite/SQLCipher y el paquete vulnerable del registro sigue prohibido.

## 简体中文

全新的 SSH 会话代理、AI 辅助诊断和重新设计的自动化 Runner。ConsoleCrypt 在断线后保留工作，并且只向 AI 授予所选服务器的独立权限。

### 全新 SSH 会话代理

**SSH + tmux：**SSH → 输入 PTY → tmux 客户端 → tmux 服务器 → 会话 PTY。两个伪终端。

**SSH + ConsoleCrypt 代理：**SSH → 代理套接字 → ConsoleCrypt 代理 → 会话 PTY。减少一个伪终端。

ConsoleCrypt 通过 SSH 连接代理套接字。会话在断线和应用重启后继续运行，多个客户端可以独立观察同一进程。

### AI 诊断和访问

- **AI 辅助诊断**。聊天可以检查服务器、服务、容器、磁盘和日志。CLI 技能使用 ConsoleCrypt 的控制接口，并通过公开任务 ID 返回结果。
- **独立访问**。所有者分别授予每台服务器的权限并限制配置文件有效期。容器部署、端口、停止或删除、脚本和主机维护均需单独确认。
- **项目工作**。按项目保留 AI 历史，支持紧凑技能提示、编辑上一条消息，以及上传文件或脚本供单独审核后执行。

### 重新设计的自动化 Runner

- **后台 Ansible 任务**。隔离代理在客户端断开后继续运行。日志显示实际执行阶段，重连后仍可查看状态和已保存事件。
- **安装和替换**。ConsoleCrypt 根据架构、glibc 和 systemd 选择软件包。更新会停止并删除旧实例，现有 Runner 获得新 UUID，而不会生成重复卡片。
- **受控删除和结果**。删除服务器上的代理需要确认。错误显示在对应 Runner 卡片中，内部 inventory 别名会在整个日志中替换为主机地址。

### 安全审计

已审计依赖项、隔离和访问权限。发现新的漏洞和撤回软件包后，更新了 `p521`、`ecdsa` 和 `serde`。应用数据使用 `~/.consolecrypt` 并迁移现有配置文件。保留经过验证的本地 SQLite/SQLCipher 修复，注册表中的漏洞软件包仍被禁止。
