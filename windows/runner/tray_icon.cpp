#include "tray_icon.h"

#include <shellapi.h>
#include <windowsx.h>

#include "resource.h"

namespace {
constexpr UINT kNotify = WM_APP + 118;
constexpr UINT kIconId = 1;
constexpr UINT kOpen = 1;
constexpr UINT kExit = 2;

NOTIFYICONDATAW IconData(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = kIconId;
  return data;
}
}  // namespace

void TrayIcon::Attach(HWND window) {
  window_ = window;
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  EnsureIcon();
}

bool TrayIcon::EnsureIcon() {
  auto data = IconData(window_);
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kNotify;
  data.hIcon = static_cast<HICON>(LoadImageW(
      GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_SHARED));
  if (!data.hIcon) return false;
  wcscpy_s(data.szTip, L"硬传");
  // Recheck before hiding: Explorer can disappear between creation and close.
  if (installed_ && Shell_NotifyIconW(NIM_MODIFY, &data)) return true;
  installed_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  if (!installed_) return false;
  data.uVersion = NOTIFYICON_VERSION_4;
  version4_ = Shell_NotifyIconW(NIM_SETVERSION, &data) != FALSE;
  return true;
}

void TrayIcon::Detach() {
  if (installed_) {
    auto data = IconData(window_);
    Shell_NotifyIconW(NIM_DELETE, &data);
  }
  *this = TrayIcon{};
}

void TrayIcon::Restore(HWND window) {
  if (IsIconic(window)) {
    ShowWindow(window, SW_RESTORE);
  } else if (!IsWindowVisible(window)) {
    // SW_SHOW preserves maximized windows and their previous coordinates.
    ShowWindow(window, SW_SHOW);
  }
  const HWND popup = GetLastActivePopup(window);
  SetForegroundWindow(popup && IsWindowVisible(popup) ? popup : window);
}

void TrayIcon::Menu(POINT position) {
  const HMENU menu = CreatePopupMenu();
  if (!menu) return;
  AppendMenuW(menu, MF_STRING, kOpen, L"打开硬传");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kExit, L"退出");
  SetMenuDefaultItem(menu, kOpen, FALSE);
  SetForegroundWindow(window_);
  const UINT command = TrackPopupMenuEx(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN,
      position.x, position.y, window_, nullptr);
  DestroyMenu(menu);
  if (!window_) return;
  // Return control to the shell so subsequent menus dismiss on outside clicks.
  PostMessageW(window_, WM_NULL, 0, 0);
  if (command == kOpen) {
    Restore(window_);
  } else if (command == kExit) {
    // Flutter sends a follow-up WM_CLOSE after the Dart exit handler finishes
    // flushing pending transfers and SQLite. Let both messages pass through.
    exiting_ = PostMessageW(window_, WM_CLOSE, 0, 0) != FALSE;
  }
}

bool TrayIcon::Handle(UINT message, WPARAM wp, LPARAM lp) {
  if (!window_) return false;
  if (message == WM_QUERYENDSESSION) {
    ending_session_ = true;
  } else if (message == WM_ENDSESSION) {
    if (wp) Detach();
    ending_session_ = false;
  }
  if (exiting_ || ending_session_ || !window_) return false;
  if (message == WM_CLOSE) {
    // If no tray is available, keep the ordinary Flutter close path.
    if (!EnsureIcon()) {
      exiting_ = true;
      return false;
    }
    ShowWindow(window_, SW_HIDE);
    return true;
  }
  if (taskbar_created_ && message == taskbar_created_) {
    if (!EnsureIcon() && !IsWindowVisible(window_)) Restore(window_);
    return true;
  }
  if (message != kNotify) return false;
  const auto icon_id = version4_ ? HIWORD(lp) : wp;
  if (icon_id != kIconId) return false;
  const auto event = LOWORD(lp);
  if (event == NIN_SELECT || event == NIN_KEYSELECT ||
      event == WM_LBUTTONUP || event == WM_LBUTTONDBLCLK) {
    Restore(window_);
  } else if (event == WM_CONTEXTMENU || (!version4_ && event == WM_RBUTTONUP)) {
    POINT at{GET_X_LPARAM(wp), GET_Y_LPARAM(wp)};
    if (!version4_ || (at.x == -1 && at.y == -1)) GetCursorPos(&at);
    Menu(at);
  }
  return true;
}
