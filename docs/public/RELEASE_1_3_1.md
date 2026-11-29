# ConsoleCrypt 1.3.1

## Русский

В ConsoleCrypt появился Редактор. Откройте папку на компьютере или SSH-сервере, измените файл и проверьте результат в терминале под ним. В этот выпуск также вошли импорт SSH- и RDP-подключений из MobaXterm, поддержка MSSQL и небольшие улучшения для повседневной работы с серверами.

- **Редактор.** Переключайтесь между папками и файлами во вкладках, просматривайте ветки Git, выбирайте оболочку и переносите запущенный терминал в рабочую область. Дерево файлов поддерживает перетаскивание и контекстное меню. В Markdown можно переключаться между исходником и просмотром, открывать ссылки и копировать блоки кода. Настройки шрифта и переноса строк общие с редактором автоматизаций. Рабочая область восстанавливается после разблокировки.
- **Импорт из MobaXterm.** В разделе «Хосты» на Windows и macOS выберите файл `.mxtsessions` или `MobaXterm.ini`. Проверьте SSH- и RDP-подключения, папки и дубликаты, затем сохраните нужные записи.
- **SFTP и навигация.** Выбирайте встроенный или внешний редактор. При отказе в записи на SSH-сервере можно отдельно подтвердить сохранение через sudo. Быстрый переход между разделами настраивается в горячих клавишах.
- **Поддержка MSSQL.** Подключайтесь к базе с SQL-аутентификацией и TLS, просматривайте схемы и таблицы и выполняйте T-SQL. Добавлены проверка соединения запросом, тайм-ауты и отмена. На Android доступны запросы на чтение. В дереве объектов выровнены кнопки меню.
- **Мониторинг, systemd и tmux.** Добавляйте SSH-хосты по одному или группами и открывайте подключение с карточки. Компактный и минимальный виды показывают нагрузку цветом. В боковой панели можно фильтровать службы, читать юнит и журнал, следить за новыми записями и подтверждать перезапуск. Несколько tmux-сессий остаются открытыми в дереве вкладок.
- **Docker.** Сортируйте контейнеры по состоянию, проверяйте ссылки на образ из контейнеров и доступных подов. Выделяйте неиспользуемые образы и тома для удаления. Перед очисткой кеша сборки можно посмотреть его состав и подтвердить операцию.
- **Сеть и обновления.** Сканер портов проверяет TCP и UDP с локального устройства или SSH-сервера, показывает прогресс и сведения о сокетах и веб-службах. Ссылки в описании обновления теперь кликабельны.

![Редактор ConsoleCrypt 1.3.1](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.3.1/docs/public/release-covers/1.3.1-ru.png)

## English

ConsoleCrypt now has a built-in Editor. Open a folder on your computer or an SSH server, edit a file and check your changes in the terminal below it. This release also brings SSH and RDP session import from MobaXterm, MSSQL support and smaller improvements throughout the server workspace.

- **Editor.** Keep folders and files in separate tabs, browse Git branches, choose a shell and move a running terminal into the terminal workspace. Use drag and drop or the file tree’s context menu. Switch between Markdown source and preview, follow links and copy code blocks. Font and wrapping settings are shared with the automation editor. The workspace returns when you unlock the vault.
- **MobaXterm import.** On Windows and macOS, open Hosts and choose a `.mxtsessions` export or `MobaXterm.ini`. Preview SSH and RDP connections, folders and duplicates, then save the entries you want.
- **SFTP and navigation.** Choose the built-in or external editor for SFTP files. When a remote write is denied, you can confirm a save through sudo. Assign shortcuts to jump directly to frequently used sections.
- **MSSQL support.** Connect with SQL authentication and TLS, browse schemas and tables, and run T-SQL with a real connection check, query timeouts and cancellation. Android supports read-only queries. Object menus line up in the database tree.
- **Monitoring, systemd and tmux.** Add individual SSH hosts or whole groups. Compact views show load by color and let you open SSH from a host card. Filter services, read their unit files, follow color-coded journal entries and confirm a restart in the SSH sidebar. Multiple tmux sessions can stay open in the tab tree.
- **Docker.** Sort containers by state, check which containers and visible pods reference an image, and select unused images or volumes for removal. Inspect the build cache before confirming a cleanup.
- **Networking and updates.** Check TCP or UDP ports from your device or an SSH host, track progress, and inspect individual sockets and web services. Links in the update description now open directly.

![ConsoleCrypt 1.3.1 Editor](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.3.1/docs/public/release-covers/1.3.1.png)

## Español

ConsoleCrypt incorpora un editor integrado. Abre una carpeta de tu equipo o de un servidor SSH, edita un archivo y comprueba los cambios en la terminal inferior. La versión también permite importar conexiones SSH y RDP de MobaXterm, añade compatibilidad con MSSQL e incluye mejoras en las herramientas de administración.

- **Editor.** Abre carpetas y archivos en pestañas, consulta las ramas de Git, elige un intérprete y lleva la terminal activa al espacio de terminales. El árbol admite arrastrar y soltar y ofrece un menú contextual. En Markdown puedes alternar entre el código fuente y la vista previa, seguir enlaces y copiar bloques de código. El editor de automatizaciones comparte la fuente y el ajuste de línea. Al desbloquear la bóveda se restaura el espacio de trabajo.
- **Importación de MobaXterm.** En Hosts de Windows y macOS, selecciona un archivo `.mxtsessions` o `MobaXterm.ini`. Revisa las conexiones SSH y RDP, sus carpetas y los duplicados antes de guardar las entradas elegidas.
- **SFTP y navegación.** Elige el editor integrado o uno externo. Si el servidor deniega la escritura, puedes confirmar el guardado con sudo. Asigna atajos para cambiar de sección.
- **Compatibilidad con MSSQL.** Conéctate mediante autenticación SQL y TLS, explora esquemas y tablas y ejecuta T-SQL. Hay comprobación de conexión, tiempos de espera y cancelación de consultas. Android admite consultas de solo lectura. Los menús del árbol están alineados.
- **Monitorización, systemd y tmux.** Añade hosts SSH o grupos enteros. Las vistas compactas muestran la carga por color y permiten abrir una conexión desde la tarjeta del host. Filtra servicios, lee sus archivos de unidad, sigue el diario con colores y confirma reinicios. Mantén varias sesiones tmux abiertas en el árbol de pestañas.
- **Docker.** Ordena los contenedores por estado, consulta los contenedores y pods visibles que hacen referencia a una imagen y selecciona imágenes o volúmenes sin usar para eliminarlos. Revisa la caché de compilación antes de confirmar su limpieza.
- **Red y actualizaciones.** Comprueba puertos TCP o UDP desde tu dispositivo o un host SSH, sigue el progreso y consulta los detalles de los sockets y servicios web. Los enlaces de la descripción de las actualizaciones se pueden abrir directamente.

## 简体中文

ConsoleCrypt 现已内置编辑器。可打开本机或 SSH 服务器上的文件夹，修改文件，然后在下方的终端中检查结果。本次更新还支持从 MobaXterm 导入 SSH 和 RDP 会话，新增 MSSQL 支持，并改进了多项日常服务器管理功能。

- **编辑器。** 在标签页之间切换项目和文件，查看 Git 分支，选择 Shell，或将正在运行的终端移到终端工作区。文件树支持拖放与右键菜单。Markdown 支持源码和预览切换、打开链接和复制代码块。字体和自动换行设置与自动化编辑器共享。解锁后可恢复工作区。
- **导入 MobaXterm 连接。** 在 Windows 或 macOS 的主机页面选择 `.mxtsessions` 或 `MobaXterm.ini` 文件。预览 SSH 和 RDP 连接、文件夹及重复项，再保存所需的条目。
- **SFTP 与导航。** 可选择内置或外部编辑器。远程服务器拒绝普通写入时，可以单独确认使用 sudo 保存。支持自定义切换功能区的快捷键。
- **MSSQL 支持。** 可通过 SQL 身份验证和 TLS 连接数据库、浏览架构与表，并执行 T-SQL。支持用实际查询检查连接、设置超时和取消查询。Android 支持只读查询。数据库对象树的菜单按钮已对齐。
- **监控、systemd 与 tmux。** 可以按主机或整组添加 SSH 主机。紧凑视图用颜色显示负载，也可以从主机卡片直接打开 SSH。可筛选服务、阅读单元文件、跟踪有颜色标记的日志，或确认重启。可在标签树中同时保持多个 tmux 会话。
- **Docker。** 可按状态排列容器，查看引用镜像的容器与可见 Pod，批量选择并删除未使用的镜像或卷。清理前可查看构建缓存并确认操作。
- **网络与更新。** 可从本机或 SSH 主机检查 TCP 或 UDP 端口，查看进度、套接字和 Web 服务详情。更新说明中的链接可以直接打开。
