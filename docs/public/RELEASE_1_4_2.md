# ConsoleCrypt 1.4.2

## Русский

Откройте несколько терминалов в одной вкладке, проверьте Ansible-плейбук на группе хостов и запустите его с теми же параметрами. Для Linux ARM64 появились экспериментальные пакеты DEB и RPM.

### ConsoleCrypt Terminal

- **Панели и клавиатура**. Разделите активную панель вправо или вниз, чтобы видеть рядом журнал и командную строку. Во вкладке помещается до девяти сессий. Перетаскивайте границы мышью. На Mac используйте ⌘[, ⌘] и ⌘W для разделения и закрытия панели. На Windows и Linux используйте Ctrl с теми же клавишами.
- **Изображения в терминале**. Локальные оболочки macOS и Linux показывают изображения через `imgcat` и `kitten icat`. В bash и zsh `imgcat` выбирает быструю передачу, если утилита поддерживает `--legacy`. На Windows `imgcat` входит в комплект для PowerShell и cmd. Изображения прокручиваются вместе с выводом.
- **Отдельное приложение**. У ConsoleCrypt Terminal появился значок со щитом и буквой T. Исправлен сбой при открытии из Finder на Mac. В палитре команд выбирайте разделение, поиск, кодировку или настройки стрелками и Enter.

### ConsoleCrypt

- **Терминал и навигация**. Встроенный терминал получил те же панели, сочетания клавиш и просмотр изображений. Полоса прокрутки находится у правого края панели. Прозрачность фона регулируется до 75%. В настройках можно искать по названию параметра, на Mac они открываются через `⌘,`. Удерживайте ⌘ или Ctrl, чтобы увидеть назначенные цифры в боковом меню. В разделе «О программе» доступны ссылки на сайт, Telegram и исходный код.
- **Автоматизация**. Выбирайте цели из хостов и групп ConsoleCrypt или из inventory INI/YAML. Runner, плейбук и параметры запуска занимают меньше места, журнал закреплён внизу. Выберите `check` или `apply` явно. После успешного `check` можно перейти к выполнению с теми же параметрами. Нулевые счётчики в PLAY RECAP показываются как 0.
- **Связь с локальным Runner**. При обрыве связи во время подготовки задания или чтения его журнала КК пытается переподключиться. Журнал продолжает чтение с последнего события. Если ответ на запуск потерялся, проверьте вкладку «Задания» перед новым запуском.
- **Редактор**. Включите автосохранение в настройках редактора и выберите интервал от 1 до 30 минут. По умолчанию оно отключено, при включении выбран интервал 5 минут. Tab делает отступ в тексте и плейбуках. При открытии папки на Mac можно создать новую папку. Название в карточке хоста можно выделить и скопировать.
- **Linux ARM64**. Доступны экспериментальные DEB и RPM для 64-битного ARM Linux с glibc 2.39 или новее. Для Raspberry Pi нужна совместимая 64-битная ОС с графическим рабочим столом. Устанавливайте обновления ARM64 со страницы загрузок.

![ConsoleCrypt 1.4.2](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.4.2/docs/public/release-covers/1.4.2-ru.png)

## English

Split a terminal tab into independent sessions, check an Ansible playbook against a host group, then apply it with the same settings. Linux ARM64 joins the release with experimental DEB and RPM packages.

### ConsoleCrypt Terminal

- **Panes and keyboard shortcuts**. Split the focused pane to the right or below to keep a log beside your shell. Open up to nine sessions per tab and drag the dividers to resize them. On Mac use ⌘[, ⌘] and ⌘W to split or close a pane. On Windows and Linux use Ctrl with the same keys.
- **Inline images**. Local macOS and Linux shells display images from `imgcat` and `kitten icat`. In bash and zsh, `imgcat` selects the fast transfer mode when the utility supports `--legacy`. Windows includes `imgcat` for PowerShell and Command Prompt. Images scroll with the output.
- **Standalone app**. ConsoleCrypt Terminal has its own shield icon with a T. Fixed a crash when opening the app from Finder on Mac. Choose splits, search, encoding or settings in the command palette with the arrow keys and Enter.

### ConsoleCrypt

- **Terminal and navigation**. The built-in terminal shares panes, shortcuts and inline images with the standalone app. Each pane has a scrollbar on its right edge. Background transparency goes up to 75%. Search Settings by name or press `⌘,` on Mac to open them. Hold ⌘ or Ctrl to see assigned digits beside sidebar sections. About links to the website, Telegram and source code.
- **Automation**. Select targets from ConsoleCrypt hosts and groups or an INI/YAML inventory. The Runner, playbook and run controls take up less space, with the log docked at the bottom. Choose `check` or `apply` explicitly. After a successful check, apply the same parameters. PLAY RECAP shows zero counts as 0.
- **Local Runner recovery**. The client tries to reconnect if the local Runner becomes unreachable during validation or while reading a job log. Log reading resumes from the last event. If the reply to a submission was lost, check Jobs before launching it again.
- **Editor**. Enable autosave in Editor settings and select an interval from 1 to 30 minutes. It starts off, with a five-minute interval when enabled. Tab indents text and playbooks. On Mac you can create a folder in the folder picker. Select and copy the name in a host's details.
- **Linux ARM64**. Experimental DEB and RPM packages are available for 64-bit ARM Linux with glibc 2.39 or later. Raspberry Pi needs a compatible 64-bit OS and a graphical desktop session. Install ARM64 updates from the download page.

![ConsoleCrypt 1.4.2](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.4.2/docs/public/release-covers/1.4.2.png)

## Español

Divide una pestaña del terminal en sesiones independientes, comprueba un playbook de Ansible en un grupo de hosts y ejecútalo con los mismos parámetros. Linux ARM64 se incorpora con paquetes DEB y RPM experimentales.

### ConsoleCrypt Terminal

- **Paneles y atajos**. Divide el panel activo hacia la derecha o hacia abajo para ver un registro junto a la consola. Abre hasta nueve sesiones por pestaña y arrastra los separadores para ajustar su tamaño. En Mac usa ⌘[, ⌘] y ⌘W para dividir o cerrar un panel. En Windows y Linux usa Ctrl con las mismas teclas.
- **Imágenes en el terminal**. Las consolas locales de macOS y Linux muestran imágenes con `imgcat` y `kitten icat`. En bash y zsh, `imgcat` elige la transferencia rápida si la utilidad admite `--legacy`. En Windows se incluye `imgcat` para PowerShell y cmd. Las imágenes se desplazan con la salida.
- **Aplicación independiente**. ConsoleCrypt Terminal tiene su propio icono de escudo con una T. Se corrigió un cierre al abrir la aplicación desde Finder. En la paleta de comandos, usa las flechas e Intro para dividir paneles, buscar, cambiar la codificación o abrir los ajustes.

### ConsoleCrypt

- **Terminal y navegación**. El terminal integrado ofrece los mismos paneles, atajos e imágenes. La barra de desplazamiento está en el borde derecho de cada panel. La transparencia del fondo llega al 75 %. Busca ajustes por nombre o ábrelos con `⌘,` en Mac. Mantén pulsada ⌘ o Ctrl para ver los números asignados en el menú lateral. Acerca de enlaza al sitio web, Telegram y el código fuente.
- **Automatización**. Elige hosts y grupos de ConsoleCrypt o un inventario INI/YAML. Los controles del Runner, el playbook y los parámetros son más compactos. El registro queda en la parte inferior. Selecciona `check` o `apply`. Tras una comprobación correcta puedes ejecutar con los mismos parámetros. PLAY RECAP muestra los contadores a cero como 0.
- **Reconexión del Runner local**. El cliente intenta reconectarse si pierde la comunicación al validar o leer el registro. La lectura continúa desde el último evento. Si se perdió la respuesta al iniciar una tarea, consulta Tareas antes de volver a iniciarla.
- **Editor**. Activa el guardado automático en los ajustes del editor y elige un intervalo de 1 a 30 minutos. Está desactivado inicialmente. Al activarlo, el intervalo es de cinco minutos. Tab aplica sangría al texto y a los playbooks. En Mac puedes crear una carpeta en el selector. Puedes seleccionar y copiar el nombre en la ficha de un host.
- **Linux ARM64**. Paquetes DEB y RPM experimentales para ARM Linux de 64 bits con glibc 2.39 o posterior. Raspberry Pi requiere un sistema de 64 bits compatible con escritorio gráfico. Instala las actualizaciones ARM64 desde la página de descargas.

![ConsoleCrypt 1.4.2](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.4.2/docs/public/release-covers/1.4.2.png)

## 简体中文

在同一个终端标签页中打开多个独立会话，对一组主机检查 Ansible playbook，再用相同参数执行。Linux ARM64 新增实验性 DEB 和 RPM 软件包。

### ConsoleCrypt Terminal

- **窗格和快捷键**。将当前窗格向右或向下拆分，即可并排查看日志和命令行。每个标签页最多容纳九个会话，可拖动分隔线调整大小。在 Mac 上用 ⌘[、⌘] 和 ⌘W 拆分或关闭窗格。在 Windows 和 Linux 上使用 Ctrl 配合同样的按键。
- **终端内图片**。macOS 和 Linux 本地终端支持 `imgcat` 和 `kitten icat`。如果工具支持 `--legacy`，bash 和 zsh 中的 `imgcat` 会自动选择快速传输。Windows 版自带 `imgcat`，可在 PowerShell 和命令提示符中使用。图片会随输出滚动。
- **独立应用**。ConsoleCrypt Terminal 使用带 T 字母的盾牌图标。修复了从 Mac 访达打开时可能崩溃的问题。在命令面板中使用方向键和回车，可拆分窗格、搜索、更改编码或打开设置。

### ConsoleCrypt

- **终端和导航**。内置终端同样支持窗格、快捷键和图片。滚动条位于每个窗格右侧。背景透明度最高可设为 75%。可以按名称搜索设置，在 Mac 上按 `⌘,` 即可打开。按住 ⌘ 或 Ctrl 可查看侧栏各项绑定的数字。“关于”页面提供官网、Telegram 和源代码链接。
- **自动化**。从 ConsoleCrypt 主机和分组或 INI/YAML 清单中选择目标。Runner、playbook 和运行参数采用紧凑布局，日志固定在底部。主动选择 `check` 或 `apply`。检查成功后，可以使用相同参数执行。PLAY RECAP 中的零值显示为 0。
- **本地 Runner 重连**。验证任务或读取日志时，如果本地 Runner 失去连接，客户端会尝试重连。日志从上次读取的事件继续。如果提交任务后的响应丢失，请在再次运行前查看任务列表。
- **编辑器**。在编辑器设置中启用自动保存并选择 1 至 30 分钟的间隔。此功能默认关闭，启用时默认为五分钟。Tab 可缩进文本和 playbook。在 Mac 的文件夹选择器中可以新建文件夹，在主机详情中可以选中并复制名称。
- **Linux ARM64**。为采用 glibc 2.39 或更高版本的 64 位 ARM Linux 提供实验性 DEB 和 RPM 软件包。Raspberry Pi 需要兼容的 64 位系统和图形桌面。请通过下载页面获取 ARM64 更新。

![ConsoleCrypt 1.4.2](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.4.2/docs/public/release-covers/1.4.2.png)
