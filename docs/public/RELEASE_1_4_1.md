# ConsoleCrypt 1.4.1

## Русский

В ConsoleCrypt 1.4.1 одну вкладку терминала можно разделить на несколько сессий. Держите вывод команды перед глазами, пока в соседней панели смотрите журнал или запускаете следующую команду.

### ConsoleCrypt Terminal

- **Отдельное приложение.** У ConsoleCrypt Terminal появился собственный значок — щит с буквой T. Исправлен сбой, из-за которого приложение могло закрываться при запуске из Finder на macOS.
- **Панели и клавиатура.** Делите активную панель вправо или вниз кнопками верхней панели. В одной вкладке можно открыть до девяти сессий и перетаскивать границы между ними. На Mac работают ⌘[, ⌘] и ⌘W, на Windows и Linux — Ctrl с теми же клавишами.
- **Вывод изображений.** В локальных оболочках macOS и Linux можно просматривать изображения через `imgcat` и `kitten icat`. В локальных zsh и bash команда `imgcat` сама выбирает быструю передачу, если утилита поддерживает `--legacy`. Настраивать алиас не требуется. Картинка прокручивается вместе с выводом, а ввод продолжается под ней.
- **Палитра команд.** Разделение, поиск по терминалу, кодировка и настройки доступны из палитры. Выбирайте действие стрелками и нажимайте Enter. На Mac настройки также открываются сочетанием Command + запятая.

### ConsoleCrypt

- **Встроенный терминал.** Те же разделения, сочетания клавиш и просмотр изображений в локальной оболочке доступны в основном приложении. В каждой разделённой панели полоса прокрутки теперь у правой кромки, под крестиком закрытия. В обоих приложениях можно настроить прозрачность фона терминала до 75%, сохранив текст непрозрачным.
- **Поиск по настройкам.** Введите часть названия в шапке настроек и выберите результат. Приложение раскроет нужный раздел и прокрутит его к параметру. В ConsoleCrypt Terminal поиск охватывает все вкладки его собственных настроек.
- **О программе.** Описание теперь охватывает серверы, терминалы, файлы, базы данных, контейнеры и Kubernetes. Сайт, Telegram, почта автора и исходный код клиента открываются по нажатию. В синхронизируемом профиле также открывается ссылка на код сервера, если он её предоставляет.

## English

ConsoleCrypt 1.4.1 lets you split one terminal tab into several sessions. Keep a command’s output visible while you check a log or run the next command in the pane beside it.

### ConsoleCrypt Terminal

- **Standalone app.** ConsoleCrypt Terminal has its own shield icon with a T. Fixed a crash that could occur when opening the app from Finder on macOS.
- **Panes and shortcuts.** Use the toolbar to split the active pane to the right or below. Each tab holds up to nine sessions, with draggable dividers. On Mac use ⌘[, ⌘] and ⌘W. On Windows and Linux use Ctrl with the same keys.
- **Inline images.** Local macOS and Linux shells display images from `imgcat` and `kitten icat`. In local zsh and bash sessions, `imgcat` automatically uses the faster transfer mode when the utility supports `--legacy`. No alias is needed. Pictures scroll with the output and the prompt returns underneath.
- **Command palette.** Choose split actions, terminal search, encoding or settings using the arrow keys and Enter. On Mac, press Command + comma to open settings directly.

### ConsoleCrypt

- **Built-in terminal.** The main app now shares pane layouts, shortcuts and inline image support in local shells. Each split pane has its scrollbar on the right, below the close button. Both apps support up to 75% terminal background transparency with opaque text.
- **Settings search.** Type part of a name in the Settings header. Choosing a result opens its section and scrolls to the control. Standalone Terminal also searches across its own settings tabs.
- **About.** The new description covers servers, terminals, files, databases, containers and Kubernetes. Open the website, Telegram, author email or client source code with a click. Synced profiles also link to the server source code when the server supplies a URL.

## Español

ConsoleCrypt 1.4.1 permite dividir una pestaña del terminal en varias sesiones. Mantén a la vista la salida de un comando mientras consultas un registro o ejecutas el siguiente comando en el panel contiguo.

### ConsoleCrypt Terminal

- **Aplicación independiente.** ConsoleCrypt Terminal tiene su propio icono, un escudo con una T. Se corrigió un fallo que podía cerrar la aplicación al abrirla desde Finder en macOS.
- **Paneles y atajos.** Divide el panel activo hacia la derecha o hacia abajo desde la barra superior. Abre hasta nueve sesiones por pestaña y arrastra los separadores para ajustar el tamaño. En Mac usa ⌘[, ⌘] y ⌘W. En Windows y Linux usa Ctrl con las mismas teclas.
- **Imágenes en el terminal.** En los terminales locales de macOS y Linux puedes mostrar imágenes con `imgcat` y `kitten icat`. En sesiones locales de zsh y bash, `imgcat` elige automáticamente la transferencia rápida si la utilidad admite `--legacy`. No hace falta un alias. La imagen se desplaza junto con la salida y puedes seguir escribiendo debajo.
- **Paleta de comandos.** Usa las flechas e Intro para dividir paneles, buscar en el terminal, cambiar la codificación o abrir los ajustes. En Mac también puedes abrir los ajustes con Comando + coma.

### ConsoleCrypt

- **Terminal integrado.** La aplicación principal incorpora la misma división de paneles, los atajos y las imágenes en el terminal local. La barra de desplazamiento está debajo del botón de cierre, en el borde derecho de cada panel dividido. En ambas aplicaciones puedes ajustar la transparencia del fondo hasta el 75 % y mantener el texto opaco.
- **Búsqueda en ajustes.** Escribe parte del nombre de un ajuste y selecciona el resultado. La sección se abre y se desplaza hasta el control correspondiente. El terminal independiente también busca en sus demás pestañas de ajustes.
- **Acerca de.** La descripción ahora incluye servidores, terminales, archivos, bases de datos, contenedores y Kubernetes. Puedes abrir el sitio web, el canal de Telegram, el correo del autor y el código del cliente. Los perfiles sincronizados también muestran un enlace al código fuente si lo proporciona el servidor.

## 中文

ConsoleCrypt 1.4.1 支持在一个终端标签页中打开多个会话。保留上一条命令的输出，同时在相邻窗格中查看日志或运行下一条命令。

### ConsoleCrypt Terminal

- **独立应用。** ConsoleCrypt Terminal 使用带 T 字母的盾牌图标。修复了在 macOS 上从访达打开应用时可能发生的崩溃。
- **窗格与快捷键。** 在顶部工具栏中向右或向下拆分当前窗格。一个标签页最多可有九个会话，拖动分隔线可调整大小。Mac 使用 ⌘[、⌘] 和 ⌘W，Windows 和 Linux 使用 Ctrl 配合同样的键。
- **终端内图片。** 在 macOS 和 Linux 本地终端中，可通过 `imgcat` 和 `kitten icat` 显示图片。在本地 zsh 和 bash 中，如果工具支持 `--legacy`，直接运行 `imgcat` 就会自动使用更快的传输方式，无需设置别名。图片随输出滚动，显示后可在图片下方继续输入命令。
- **命令面板。** 用方向键和回车选择拆分、终端内搜索、编码或设置。在 Mac 上，也可按 Command + 逗号键打开设置。

### ConsoleCrypt

- **内置终端。** 主程序也支持相同的分屏、快捷键和本地终端内图片。每个拆分窗格的滚动条都位于右侧关闭按钮下方。两个应用都能将终端背景透明度调至最高 75%，文字仍然不透明。
- **设置搜索。** 在设置顶部输入部分名称并选择结果，应用会展开对应分区并滚动到控件。独立终端也支持跨设置标签页搜索。
- **关于。** 新版介绍涵盖服务器、终端、文件、数据库、容器和 Kubernetes。点击即可打开官网、Telegram、作者邮箱或客户端源代码。如果同步服务器提供了源代码链接，同步配置文件也会显示该链接。
