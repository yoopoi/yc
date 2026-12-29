// From the repository root in x64 MSVC Developer PowerShell:
// New-Item -ItemType Directory -Force .tmp | Out-Null
// rc.exe /nologo /I windows/runner /fo .tmp/tray.res windows/runner/Runner.rc
// cl.exe /nologo /EHsc /W4 /WX /std:c++17 /utf-8 /DUNICODE /D_UNICODE /DNOMINMAX /Fo:.tmp\windows_tray.obj /Fe:.tmp\windows_tray.exe test/native/windows_tray.cpp .tmp/tray.res /link user32.lib
// if ($LASTEXITCODE -eq 0) { & .\.tmp\windows_tray.exe }
//
// A message-only window with real resources, menus and queue. Replace the
// Explorer and display calls so there is no interaction with the user's UI.
#include <windows.h>
#include <shellapi.h>
#include <windowsx.h>

#include <cassert>
#include <cstdio>

namespace {
HWND owner;
bool available = true, icon = false, modern = true;
bool visible = true, minimized = false;
UINT callback = 0, id = 0, choice = 0;
unsigned added = 0, removed = 0, menu_count = 0;
int last_show = -1;

BOOL Notify(DWORD op, NOTIFYICONDATAW* data) {
  assert(data->hWnd == owner && data->cbSize == sizeof(*data));
  if (!available) return FALSE;
  if (op == NIM_DELETE) {
    assert(icon && data->uID == id);
    icon = false;
    ++removed;
    return TRUE;
  }
  if (op == NIM_SETVERSION) {
    assert(icon && data->uID == id && data->uVersion == NOTIFYICON_VERSION_4);
    return modern;
  }
  assert(data->hIcon && !wcscmp(data->szTip, L"硬传"));
  assert((data->uFlags & (NIF_MESSAGE | NIF_ICON | NIF_TIP)) ==
         (NIF_MESSAGE | NIF_ICON | NIF_TIP));
  if (op == NIM_MODIFY) return icon;
  assert(op == NIM_ADD && !icon);
  icon = true;
  id = data->uID;
  callback = data->uCallbackMessage;
  ++added;
  return TRUE;
}

void Show(HWND hwnd, int op) {
  assert(hwnd == owner);
  last_show = op;
  visible = op != SW_HIDE;
  if (op == SW_RESTORE) minimized = false;
}

UINT MenuResult(HMENU menu, UINT flags, int x, int y, HWND hwnd,
                LPTPMPARAMS) {
  assert(hwnd == owner && (flags & TPM_RETURNCMD));
  assert(x == -224 && y == 100);
  assert(GetMenuItemCount(menu) == 3);
  wchar_t label[32]{};
  GetMenuStringW(menu, 0, label, 32, MF_BYPOSITION);
  assert(!wcscmp(label, L"打开硬传"));
  GetMenuStringW(menu, 2, label, 32, MF_BYPOSITION);
  assert(!wcscmp(label, L"退出"));
  ++menu_count;
  return choice == 0 ? 0 : GetMenuItemID(menu, choice - 1);
}
}  // namespace

#define Shell_NotifyIconW Notify
#define IsWindowVisible(hwnd) (visible)
#define IsIconic(hwnd) (minimized)
#define ShowWindow Show
#define SetForegroundWindow(hwnd) assert((hwnd) == owner)
#define TrackPopupMenuEx MenuResult
#define GetCursorPos(position) (*(position) = POINT{-224, 100})
#include "../../windows/runner/tray_icon.cpp"

int main() {
  owner = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                          nullptr, GetModuleHandleW(nullptr), nullptr);
  assert(owner);
  TrayIcon tray;
  auto close = [&]() { return tray.Handle(WM_CLOSE, 0, 0); };
  auto event = [&](UINT msg) {
    const auto coords = MAKELPARAM(-224, 100);
    assert(tray.Handle(callback, modern ? coords : id,
                       modern ? MAKELPARAM(msg, id) : msg));
  };
  const UINT taskbar = RegisterWindowMessageW(L"TaskbarCreated");
  tray.Attach(owner);
  assert(callback >= WM_APP && icon && added == 1);
  for (int i = 0; i < 10000; ++i) {
    assert(close() && !visible && icon);
    event(i % 2 ? NIN_SELECT : NIN_KEYSELECT);
    assert(visible && last_show == SW_SHOW);
  }
  assert(added == 1 && removed == 0);
  assert(close());
  event(WM_LBUTTONDBLCLK);
  assert(visible);
  assert(close());
  TrayIcon::Restore(owner);  // Second launch.
  assert(visible);
  minimized = true;
  TrayIcon::Restore(owner);
  assert(last_show == SW_RESTORE && !minimized);

  // Explorer restart. Rebuild the icon while leaving the main window hidden.
  assert(close());
  icon = false;
  assert(tray.Handle(taskbar, 0, 0));
  assert(icon && !visible && added == 2);
  event(WM_CONTEXTMENU);  // Dismiss menu without a selection.
  assert(!visible && menu_count == 1);
  choice = 1;
  event(WM_CONTEXTMENU);
  assert(visible && menu_count == 2);
  assert(close());
  choice = 3;
  event(WM_CONTEXTMENU);
  MSG msg{};
  assert(PeekMessageW(&msg, owner, WM_CLOSE, WM_CLOSE, PM_REMOVE));
  assert(!tray.Handle(msg.message, msg.wParam, msg.lParam));
  assert(!close());  // Flutter follows up after the asynchronous Dart exit.
  tray.Detach();
  tray.Detach();
  assert(!icon && removed == 1);

  modern = false;
  tray.Attach(owner);
  assert(close());
  choice = 1;
  event(WM_RBUTTONUP);
  assert(visible && menu_count == 4);
  assert(!tray.Handle(WM_QUERYENDSESSION, 0, 0) && !close());
  assert(!tray.Handle(WM_ENDSESSION, FALSE, 0) && close());
  assert(!tray.Handle(WM_QUERYENDSESSION, 0, 0));
  assert(!tray.Handle(WM_ENDSESSION, TRUE, 0) && !icon);
  tray.Attach(owner);
  assert(close());
  icon = available = false;
  assert(tray.Handle(taskbar, 0, 0) && visible);
  assert(!close() && visible);
  available = true;
  assert(!close());  // Do not swallow a pending Flutter exit after recovery.
  tray.Detach();
  assert(DestroyWindow(owner));
  std::puts("PASS: 10000 tray cycles, restore, menu, exit, session, shell recovery");
}
