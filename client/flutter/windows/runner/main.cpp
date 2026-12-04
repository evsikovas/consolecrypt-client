#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shobjidl.h>

#include <algorithm>

#include "flutter_window.h"
#include "resource.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  const bool terminal_only =
      std::find(command_line_arguments.begin(), command_line_arguments.end(), "--terminal-only") != command_line_arguments.end();
  if (terminal_only) {
    SetCurrentProcessExplicitAppUserModelID(L"io.consolecrypt.consolecrypt.terminal");
  }
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1440, 900);
  if (!window.Create(L"ConsoleCrypt", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  if (terminal_only) {
    HWND hwnd = window.GetHandle();
    for (int kind : {ICON_SMALL, ICON_BIG}) {
      const int icon_size = GetSystemMetrics(kind == ICON_SMALL ? SM_CXSMICON : SM_CXICON);
      HANDLE icon = LoadImageW(instance, MAKEINTRESOURCEW(IDI_TERMINAL_ICON),
                               IMAGE_ICON, icon_size, icon_size, LR_SHARED);
      if (icon) SendMessageW(hwnd, WM_SETICON, kind, reinterpret_cast<LPARAM>(icon));
    }
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
