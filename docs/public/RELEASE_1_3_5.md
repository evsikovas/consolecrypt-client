# ConsoleCrypt 1.3.5

## Русский

В ConsoleCrypt 1.3.5 появились «Очереди» и «Хранилища». Посмотрите, почему потребитель Kafka отстаёт, откройте сообщение RabbitMQ или скачайте файл из S3. При переключении открытые подключения остаются на своих вкладках.

- **Kafka и Redpanda.** Откройте топик, выберите партицию и прочитайте первые сообщения. Для групп потребителей видны смещения и отставание. Можно держать несколько брокеров открытыми и возвращаться к выбранной партиции.
- **RabbitMQ и BullMQ.** В RabbitMQ доступны обзор брокера, очереди, каналы, потребители, обменники и привязки. С соответствующими правами можно управлять пользователями, разрешениями и политиками. В BullMQ видно, какие задания ждут, выполняются или завершились ошибкой.
- **Хранилища.** Работайте с Amazon S3, RustFS, MinIO, Ceph RGW, NFSv3 и общими папками SMB. У каждого подключения своя вкладка, текущая папка и поиск. На компьютере файлы можно перетаскивать из проводника, а через меню файла — открыть предпросмотр или скачать его.
- **Планировщик по SSH.** В правой панели SSH-сессии можно посмотреть ближайшие запуски cron, изменить расписание пользователя или приостановить задачу. Системные задачи доступны для просмотра.
- **Навигация и синхронизация.** Объединяйте разделы боковой панели в сворачиваемые группы со своими названиями и значками. Раскладка и сохранённые подключения к очередям и хранилищам синхронизируются между устройствами через зашифрованное хранилище.
- **Рабочее пространство.** У списков подключений, Docker, Kubernetes и мониторинга появился единый переключатель вида. В «Автоматизации» действия проекта собраны в шапке, а библиотека, задания и расписания доступны под ней.

![Очереди и хранилища в ConsoleCrypt 1.3.5](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.3.5/docs/public/release-covers/1.3.5-ru.png)

## English

ConsoleCrypt 1.3.5 adds Queues and Storage. Check why a Kafka consumer is falling behind, inspect a RabbitMQ message, or fetch a file from S3. Keep your connections open in tabs as you switch between them.

- **Kafka and Redpanda.** Open a topic, pick a partition and read its first messages. Inspect consumer group offsets and lag. Keep several brokers open and return to the partition you were inspecting.
- **RabbitMQ and BullMQ.** Inspect RabbitMQ queues, channels, consumers, exchanges and bindings from the broker overview and resource tabs. Manage users, permissions and policies with an account that has the required access. In BullMQ, see which jobs are waiting, active or failed.
- **Storage.** Browse Amazon S3, RustFS, MinIO, Ceph RGW, NFSv3 exports and SMB shares. Each connection has its own tab, folder and search. On desktop, drag files in from your file manager. Use the file menu to preview or download a file.
- **Cron over SSH.** Check the next scheduled runs from the SSH session sidebar, edit a user crontab or pause a job. System schedules are available for inspection.
- **Navigation and sync.** Organize sidebar sections into collapsible groups with your own names and icons. Your layout and saved broker and storage connections sync between devices through the encrypted vault.
- **Workspace controls.** Connection lists, Docker, Kubernetes and Monitoring now share a view switch. Automation groups project actions in the header, with Library, Jobs and Schedules directly below.

![Queues and storage in ConsoleCrypt 1.3.5](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.3.5/docs/public/release-covers/1.3.5.png)

## Español

Consulta los mensajes pendientes en una cola y abre una conexión de almacenamiento para descargar un archivo. ConsoleCrypt 1.3.5 incorpora dos secciones para estas tareas: Colas y Almacenamiento.

- **Kafka y Redpanda.** Abre un tema, elige una partición y lee sus primeros mensajes. Consulta los desplazamientos y el retraso de los grupos de consumidores. Puedes cambiar de bróker y regresar a la partición que estabas viendo.
- **RabbitMQ y BullMQ.** Consulta el resumen de RabbitMQ, sus colas, canales, consumidores, intercambios y enlaces. Con los permisos adecuados puedes administrar usuarios, permisos y políticas. BullMQ muestra las tareas en espera, activas y fallidas.
- **Almacenamiento.** Explora Amazon S3, RustFS, MinIO, Ceph RGW, exportaciones NFSv3 y carpetas compartidas SMB. Cada pestaña conserva su carpeta y su búsqueda. En el escritorio puedes arrastrar archivos desde el gestor de archivos. Usa el menú de un archivo para previsualizarlo o descargarlo.
- **Cron por SSH.** Consulta las próximas ejecuciones desde el panel lateral de la sesión SSH. Puedes editar el crontab del usuario, pausar una tarea y consultar las tareas del sistema.
- **Navegación y sincronización.** Agrupa las secciones laterales en carpetas plegables con nombre e icono. La bóveda cifrada sincroniza la disposición del panel y las conexiones guardadas a colas y almacenes entre dispositivos.
- **Área de trabajo.** Las listas de conexiones, Docker, Kubernetes y Monitorización comparten un control de vista. En Automatización, las acciones del proyecto están en la cabecera y las pestañas de biblioteca, tareas y horarios quedan debajo.

## 简体中文

查看队列中等待处理的消息，再打开存储连接下载所需文件。ConsoleCrypt 1.3.5 新增了队列和存储两个工作区。

- **Kafka 与 Redpanda.** 打开主题，选择分区即可读取最早的消息，也可查看消费组的偏移量和消费滞后情况。支持同时打开多个代理，切换后可返回之前查看的分区。
- **RabbitMQ 与 BullMQ.** 查看 RabbitMQ 的概览、队列、通道、消费者、交换机及绑定。有权限的账户可以管理用户、权限和策略。在 BullMQ 中可以查看等待中、执行中或失败的任务。
- **存储.** 浏览 Amazon S3、RustFS、MinIO、Ceph RGW、NFSv3 导出目录及 SMB 共享文件夹。每个连接都有独立的标签页，并保留当前目录和搜索内容。在桌面端可以从文件管理器拖入文件，也可通过文件菜单预览或下载。
- **SSH 会话中的 cron.** 在 SSH 会话侧栏查看接下来的运行时间，编辑用户的 crontab 或暂停任务，也可以查看系统任务。
- **导航与同步.** 将侧栏分区放进可折叠的分组，为分组选择名称和图标。侧栏布局以及保存的队列和存储连接可通过加密保险库在设备之间同步。
- **工作区.** 连接列表、Docker、Kubernetes 和监控使用统一的视图切换按钮。自动化工作区的项目操作位于标题栏，项目库、任务和计划选项卡位于其下。
