# ConsoleCrypt 1.5.6

## Русский

У прямого APK для Android новая подпись. Перед удалением старой версии сохраните зашифрованную резервную копию вне приложения и проверьте, что можете её восстановить. Установите 1.5.6 заново и восстановите данные. Если вы установили приложение из RuStore, обновите его через магазин. После обрыва связи вернитесь к той же SSH-сессии или откройте результат задания Ansible. В чате можно попросить ИИ проверить сервер через `$cc-cli`. Вы выбираете хосты, права и срок доступа.

- **Собственный агент SSH-сессий**. На Linux агент хранит именованные сессии и журнал вывода. Оставьте процесс в фоне и подключитесь с другого устройства под тем же пользователем Linux. Агент использует один псевдотерминал на оболочку. После перезагрузки сервера процесс нужно запустить заново.
- **Автоматизация**. Агент автоматизации работает вместе с агентом SSH-сессий. Запущенные на агенте задания Ansible продолжают выполняться без клиента. В разделе «Задания» проверьте журнал и код завершения перед повторным запуском.
- **Runner на другом устройстве**. Синхронизируются имя, тип и привязка к SSH-хосту. Пароли, ключи и права на запуск в этот список не входят. Проверьте агент по SSH и добавьте его без переустановки.
- **CLI и ИИ**. Установите скилл `cc-cli` в настройках CLI или вызовите его в чате ConsoleCrypt. Попросите проверить загрузку сервера, службы и логи. Перед запуском скрипта или развёртыванием контейнера проверьте и подтвердите действие. Версия встроенного скилла теперь включает номер сборки клиента.
- **Проекты и терминал**. Создавайте проекты через меню «+» при открытом проекте. Убирайте записи из библиотеки с сохранением файлов и истории заданий. Кнопка восстановления вкладки агента переехала на панель терминала.
- **Windows и WSLc**. Добавлена поддержка событий образов WSLc 3.1.0 Preview. Сохранена совместимость с версиями 3.0.1–3.0.5.
- **Безопасность**. Обновлены криптографические зависимости и усилены проверки прав доступа и изоляции заданий.

![ConsoleCrypt 1.5.6](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.5.6/docs/public/release-covers/1.5.6-ru.png)

## English

The direct Android APK has a new signing key. Before uninstalling the old direct APK, save an encrypted backup outside the app and verify you can restore it. Install 1.5.6 and restore your data. If you installed via RuStore, update through the store. Pick up the same SSH session after a disconnect or check how an Ansible job finished. Ask AI to inspect a server with `$cc-cli` in chat. You choose the hosts, permissions and time limit.

- **SSH session agent**. The ConsoleCrypt agent keeps named sessions and output history on Linux. Leave a process running and reconnect from another device with the same Linux account. Each shell uses one pseudoterminal. A server reboot stops the process.
- **Ansible automation**. The automation agent works alongside the SSH session agent. Jobs started on the agent keep running after you disconnect. Open Jobs to check the log and exit code before retrying.
- **Runners across devices**. Sync the runner name, type and SSH host reference. Passwords, keys and execution permissions stay out of this list. Verify the agent over SSH and add it without reinstalling.
- **CLI and AI**. Install the cc-cli skill in CLI settings or use it in ConsoleCrypt chat. Ask about server load, services and logs. Review and confirm actions such as running a script or deploying a container. The bundled skill version now includes the client build number.
- **Projects and terminal tabs**. Create a project from the + menu while another is open. Remove a library entry and keep its files and job history. Restore an agent tab from the terminal toolbar.
- **Windows and WSLc**. ConsoleCrypt now handles image events in WSLc 3.1.0 Preview and retains support for 3.0.1 through 3.0.5.
- **Security**. We updated cryptographic dependencies and tightened permission and job isolation checks.

![ConsoleCrypt 1.5.6](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.5.6/docs/public/release-covers/1.5.6.png)

## Español

El APK de descarga directa para Android cambia de firma. Antes de desinstalar la versión anterior, guarda una copia de seguridad cifrada fuera de la aplicación y comprueba que puedes restaurarla. Instala la versión 1.5.6 y recupera tus datos. Si instalaste la aplicación desde RuStore, actualízala en la tienda. Retoma la misma sesión SSH tras un corte de conexión o consulta el resultado de una tarea de Ansible. Pide a la IA que revise un servidor con `$cc-cli` en el chat. Tú eliges los equipos, los permisos y el plazo de acceso.

- **Agente de sesiones SSH**. El agente de ConsoleCrypt guarda las sesiones con nombre y el historial de salida en Linux. Deja un proceso en segundo plano y vuelve a conectarte desde otro dispositivo con la misma cuenta de Linux. Cada shell usa un pseudoterminal. Al reiniciar el servidor se detiene el proceso.
- **Automatización con Ansible**. El agente de automatización trabaja junto al de sesiones SSH. Las tareas iniciadas en el agente siguen en ejecución aunque se pierda la conexión. Consulta el registro y el código de salida antes de volver a lanzarlas.
- **Runners en otros dispositivos**. La lista sincroniza el nombre, el tipo y la referencia al host SSH. Excluye contraseñas, claves y permisos de ejecución. Verifica el agente por SSH y añádelo sin reinstalarlo.
- **CLI e IA**. Instala la habilidad `cc-cli` en los ajustes de la CLI o úsala en el chat de ConsoleCrypt. Consulta la carga, los servicios y los registros del servidor. Revisa y confirma la ejecución de scripts o el despliegue de contenedores. La versión de la habilidad incluye el número de compilación del cliente.
- **Proyectos y terminal**. Crea un proyecto desde el menú + con otro ya abierto. Retira una entrada de la biblioteca sin perder archivos ni historial. Restaura una pestaña del agente desde la barra del terminal.
- **Windows y WSLc**. Se admiten los eventos de imágenes de WSLc 3.1.0 Preview y se mantiene la compatibilidad con las versiones 3.0.1 a 3.0.5.
- **Seguridad**. Actualizamos las dependencias criptográficas y reforzamos las comprobaciones de permisos y aislamiento de tareas.

![ConsoleCrypt 1.5.6](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.5.6/docs/public/release-covers/1.5.6.png)

## 简体中文

Android 直装 APK 已更换签名。卸载旧版前，请将加密备份保存在应用之外，并确认备份可以恢复。重新安装 1.5.6 后恢复数据。通过 RuStore 安装的用户请在商店内更新。 断线后可以重新进入原来的 SSH 会话，也可以查看 Ansible 任务的结果。在聊天中使用 `$cc-cli` 请 AI 检查服务器。由你选择主机、权限和访问时限。

- **SSH 会话代理**。ConsoleCrypt 自带的代理在 Linux 主机上保存命名会话和输出记录。让进程在后台运行，然后用同一个 Linux 账号从另一台设备重新连接。每个 Shell 使用一个伪终端。重启服务器后需要重新启动进程。
- **Ansible 自动化**。自动化代理与 SSH 会话代理协同工作。断开连接后，已在代理上启动的任务会继续运行。重试前请在任务列表中查看日志和退出码。
- **跨设备使用 Runner**。列表只同步名称、类型和 SSH 主机引用，不包含密码、密钥或执行权限。通过 SSH 验证代理后即可添加，无需重新安装。
- **CLI 与 AI**。在 CLI 设置中安装 `cc-cli` 技能，或在 ConsoleCrypt 聊天中使用它。让 AI 检查服务器负载、服务和日志。执行脚本或部署容器前，请先检查并确认操作。内置技能的版本现已包含客户端构建号。
- **项目与终端**。打开项目时也可以从 + 菜单新建项目。从库中移除条目时保留文件和任务历史。可通过终端工具栏恢复代理标签页。
- **Windows 与 WSLc**。支持 WSLc 3.1.0 Preview 的镜像事件，同时兼容 3.0.1 至 3.0.5 版本。
- **安全性**。更新了加密依赖项，加强了权限检查和任务隔离检查。

![ConsoleCrypt 1.5.6](https://raw.githubusercontent.com/evsikovas/consolecrypt-client/refs/tags/v1.5.6/docs/public/release-covers/1.5.6.png)
