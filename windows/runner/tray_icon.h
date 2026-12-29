#ifndef RUNNER_TRAY_ICON_H_
#define RUNNER_TRAY_ICON_H_

#include <windows.h>

// Owned by the main Flutter window and used only on the window thread.
class TrayIcon {
 public:
  void Attach(HWND window);
  void Detach();
  bool Handle(UINT message, WPARAM wp, LPARAM lp);
  static void Restore(HWND window);

 private:
  bool EnsureIcon();
  void Menu(POINT position);

  HWND window_ = nullptr;
  UINT taskbar_created_ = 0;
  bool installed_ = false;
  bool version4_ = false;
  bool exiting_ = false;
  bool ending_session_ = false;
};

#endif  // RUNNER_TRAY_ICON_H_
