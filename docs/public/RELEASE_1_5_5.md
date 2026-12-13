# ConsoleCrypt 1.5.5

## Русский

ConsoleCrypt объединяет постоянные SSH-сессии, ИИ-чат с управляемыми правами и фоновую автоматизацию Ansible. Обновление улучшает восстановление после обрыва связи, установку и замену Агента, а также чтение результатов заданий.

### Сессии и ИИ

- **Постоянные сессии**. SSH-задачи можно продолжить после разрыва подключения или перезапуска ConsoleCrypt. Несколько клиентов могут наблюдать одну сессию независимо друг от друга.
- **Управляемый доступ**. Профили CLI имеют срок действия и отдельные разрешения для каждого хоста. Развёртывание контейнеров, изменение портов, жизненный цикл контейнеров и обслуживание хоста проходят подтверждение владельца.
- **ИИ-чат**. Навыки используют выданные права, а внешние запросы требуют согласия. В чате сохраняется история проектов, доступны повторное редактирование последнего сообщения, компактные подсказки навыков и передача файлов или скриптов для последующего подтверждённого запуска.

### Автоматизация

- **Фоновый Агент**. Установка под Linux создаёт изолированный экземпляр для Ansible и сохраняет результаты при отключении клиента. Живой журнал показывает этапы установки и выполнения, а чтение истории продолжается после переподключения.
- **Обновление без дубликатов**. Новая версия заменяет старую: прежний экземпляр останавливается и удаляется, а сохранённый Runner получает новый UUID. Устаревшие экземпляры можно полностью удалить вместе с серверными настройками и результатами после отдельного подтверждения.
- **Понятные результаты**. Внутренние имена inventory заменяются адресами хостов во всём журнале. Большие ответы сохраняют итоговый статус и последние события, а ошибки показываются в карточке соответствующего Runner.
- **Совместимость Linux**. Встроенные пакеты выбираются по архитектуре, версии glibc и systemd. Поддерживаются отдельные варианты для Debian, Ubuntu, Enterprise Linux и Linux ARM64.

### Интерфейс и хранение

- **Рабочая область**. Проекты сохраняют историю ИИ и настройки папок. Улучшены редактор, восстановление вкладок, диагностика SSH и передача файлов.
- **Хранилище**. Данные приложения используют единый каталог `~/.consolecrypt` с миграцией существующих профилей. Срок условного исключения для проверенного локального исправления SQLite/SQLCipher продлён; исходный уязвимый registry-пакет остаётся запрещён.

## English

ConsoleCrypt combines persistent SSH sessions, permission-controlled AI chat and background Ansible automation. This release improves reconnection, Agent installation and replacement, and access to job results.

### Sessions and AI

- **Persistent sessions**. Resume SSH work after a disconnect or application restart. Multiple clients can observe the same session independently.
- **Controlled access**. CLI profiles expire and have per-host permissions. Container deployment, port bindings, container lifecycle and host maintenance require owner review.
- **AI chat**. Skills use the granted permissions and external requests require consent. Project history is retained; the composer supports editing the previous message, compact skill hints and uploading files or scripts for a separately reviewed run.

### Automation

- **Background Agent**. Linux installation creates an isolated Ansible instance that preserves results when the client disconnects. Live logs show installation and execution stages, while history reading resumes after reconnection.
- **Updates without duplicates**. The new version replaces the old one: the previous instance is stopped and removed, and the saved Runner receives the new UUID. Outdated instances can be deleted with their server-side settings and results after separate confirmation.
- **Readable results**. Internal inventory aliases become host addresses throughout the log. Large responses retain their final status and latest events, and errors appear in the affected Runner card.
- **Linux compatibility**. Bundled packages are selected by architecture, glibc and systemd, with variants for Debian, Ubuntu, Enterprise Linux and Linux ARM64.

### Interface and storage

- **Workspace**. Projects retain AI history and folder settings. The editor, tab recovery, SSH diagnostics and file transfer are improved.
- **Storage**. Application data uses the shared `~/.consolecrypt` directory with migration for existing profiles. The temporary exception for the verified local SQLite/SQLCipher fix is extended; the vulnerable registry package remains prohibited.

## Español

ConsoleCrypt combina sesiones SSH persistentes, chat con IA controlado por permisos y automatización Ansible en segundo plano. Esta versión mejora la reconexión, la instalación y sustitución del agente y la lectura de resultados.

### Sesiones e IA

- **Sesiones persistentes**. Reanuda el trabajo SSH tras una desconexión o reinicio. Varios clientes pueden observar la misma sesión de forma independiente.
- **Acceso controlado**. Los perfiles CLI caducan y tienen permisos por host. El despliegue de contenedores, los puertos, el ciclo de vida y el mantenimiento requieren confirmación del propietario.
- **Chat con IA**. Las habilidades usan los permisos concedidos y las solicitudes externas requieren consentimiento. Se conserva el historial del proyecto; el editor permite modificar el último mensaje, muestra sugerencias compactas y admite archivos o scripts para una ejecución revisada.

### Automatización

- **Agente en segundo plano**. La instalación Linux crea una instancia Ansible aislada que conserva resultados al desconectar el cliente. Los registros muestran las etapas y la historia continúa tras la reconexión.
- **Actualización sin duplicados**. La nueva versión sustituye a la anterior: la instancia previa se detiene y se elimina, y el Runner guardado recibe el nuevo UUID. Las instancias obsoletas pueden eliminarse con sus ajustes y resultados tras una confirmación independiente.
- **Resultados legibles**. Los alias internos del inventario se sustituyen por direcciones de host en todo el registro. Las respuestas grandes conservan el estado final y los últimos eventos; los errores aparecen en la tarjeta del Runner afectado.
- **Compatibilidad Linux**. Los paquetes se eligen por arquitectura, glibc y systemd, con variantes para Debian, Ubuntu, Enterprise Linux y Linux ARM64.

### Interfaz y almacenamiento

- **Espacio de trabajo**. Los proyectos conservan el historial de IA y los ajustes de carpetas. Se mejoran el editor, la recuperación de pestañas, el diagnóstico SSH y la transferencia de archivos.
- **Almacenamiento**. Los datos usan `~/.consolecrypt` con migración de perfiles existentes. Se amplía la excepción temporal para la corrección local verificada de SQLite/SQLCipher; el paquete vulnerable del registro sigue prohibido.

## 简体中文

ConsoleCrypt 将持久 SSH 会话、按权限控制的 AI 聊天和后台 Ansible 自动化结合在一起。此版本改进了断线恢复、代理安装与替换以及任务结果读取。

### 会话和 AI

- **持久会话**。断线或重启应用后可继续 SSH 工作，多个客户端可以独立观察同一会话。
- **受控访问**。CLI 配置文件具有有效期和逐主机权限。容器部署、端口绑定、生命周期管理和主机维护均需所有者确认。
- **AI 聊天**。技能仅使用已授予的权限，外部请求需要同意。保留项目历史；输入框支持编辑上一条消息、紧凑技能提示，以及上传文件或脚本供单独审核后运行。

### 自动化

- **后台代理**。Linux 安装会创建隔离的 Ansible 实例，在客户端断开后仍保留结果。实时日志显示安装和执行阶段，历史读取可在重连后继续。
- **更新不再重复**。新版本替换旧版本：停止并删除旧实例，保存的 Runner 获得新的 UUID。经单独确认后，可删除过时实例及其服务器设置和结果。
- **清晰的结果**。日志中的内部 inventory 别名会替换为主机地址。大型响应保留最终状态和最新事件，错误显示在对应 Runner 卡片中。
- **Linux 兼容性**。根据架构、glibc 和 systemd 选择内置软件包，支持 Debian、Ubuntu、Enterprise Linux 和 Linux ARM64。

### 界面和存储

- **工作区**。项目保留 AI 历史和文件夹设置，并改进编辑器、标签页恢复、SSH 诊断和文件传输。
- **存储**。应用数据统一使用 `~/.consolecrypt`，并迁移现有配置文件。经过验证的本地 SQLite/SQLCipher 修复的临时例外已延期；注册表中的漏洞软件包仍被禁止。
