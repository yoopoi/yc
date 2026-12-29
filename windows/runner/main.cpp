#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <algorithm>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // The profile contains a live SQLite database and a device identity. Only
  // one process in the Windows session should advertise it.
  HANDLE instance_lock = CreateMutexW(nullptr, FALSE, L"Local\\SyncDesk.Flutter");
  if (!instance_lock) return EXIT_FAILURE;
  if (GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = FindWindowW(L"SYNCDESK_FLUTTER_WINDOW", nullptr);
    if (existing) {
      if (IsIconic(existing)) ShowWindow(existing, SW_RESTORE);
      SetForegroundWindow(existing);
    }
    CloseHandle(instance_lock);
    return EXIT_SUCCESS;
  }
  // OLE also initializes the STA used by the file dialog and Explorer drops.
  if (FAILED(OleInitialize(nullptr))) {
    CloseHandle(instance_lock);
    return EXIT_FAILURE;
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  RECT area{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &area, 0);
  const auto dpi = GetDpiForSystem();
  const int width = MulDiv(area.right - area.left, 96, dpi);
  const int height = MulDiv(area.bottom - area.top, 96, dpi);
  Win32Window::Size size(std::clamp(width - 60, 520, 1090),
                         std::clamp(height - 60, 480, 760));
  Win32Window::Point origin(MulDiv(area.left, 96, dpi) +
                                std::max(0, width - int(size.width)) / 2,
                            MulDiv(area.top, 96, dpi) +
                                std::max(0, height - int(size.height)) / 2);
  if (!window.Create(L"硬传", origin, size)) {
    OleUninitialize();
    CloseHandle(instance_lock);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  OleUninitialize();
  CloseHandle(instance_lock);
  return EXIT_SUCCESS;
}
