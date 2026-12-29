#include "chat_capture.h"

#include <dwmapi.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <string>
#include <utility>

namespace {
using Microsoft::WRL::ComPtr;
constexpr wchar_t kClass[] = L"SyncDesk_ChatCapture";
constexpr COLORREF kClear = RGB(0, 255, 0);

// Both points are inclusive physical pixels on the PerMonitorV2 virtual
// desktop. RECT's bottom and right edges are exclusive.
RECT Selection(POINT a, POINT b, const RECT& desktop) {
  RECT area{std::min(a.x, b.x), std::min(a.y, b.y), std::max(a.x, b.x) + 1,
            std::max(a.y, b.y) + 1};
  RECT clipped{};
  IntersectRect(&clipped, &area, &desktop);
  return clipped;
}

HRESULT EncodePng(HBITMAP image, std::vector<uint8_t>* bytes) {
  ComPtr<IWICImagingFactory> factory;
  HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
  ComPtr<IWICBitmap> source;
  if (SUCCEEDED(hr))
    hr = factory->CreateBitmapFromHBITMAP(image, nullptr, WICBitmapIgnoreAlpha,
                                         &source);
  ComPtr<IStream> stream;
  if (SUCCEEDED(hr)) hr = CreateStreamOnHGlobal(nullptr, TRUE, &stream);
  ComPtr<IWICBitmapEncoder> encoder;
  if (SUCCEEDED(hr))
    hr = factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder);
  if (SUCCEEDED(hr)) hr = encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache);
  ComPtr<IWICBitmapFrameEncode> frame;
  if (SUCCEEDED(hr)) hr = encoder->CreateNewFrame(&frame, nullptr);
  if (SUCCEEDED(hr)) hr = frame->Initialize(nullptr);
  if (SUCCEEDED(hr)) hr = frame->WriteSource(source.Get(), nullptr);
  if (SUCCEEDED(hr)) hr = frame->Commit();
  if (SUCCEEDED(hr)) hr = encoder->Commit();
  STATSTG stat{};
  if (SUCCEEDED(hr)) hr = stream->Stat(&stat, STATFLAG_NONAME);
  if (SUCCEEDED(hr)) hr = stream->Seek({}, STREAM_SEEK_SET, nullptr);
  if (FAILED(hr)) return hr;
  if (!stat.cbSize.QuadPart || stat.cbSize.QuadPart > 128 * 1024 * 1024)
    return E_FAIL;
  const ULONG size = stat.cbSize.LowPart;
  bytes->resize(size);
  ULONG read = 0;
  hr = stream->Read(bytes->data(), size, &read);
  return SUCCEEDED(hr) && read == size ? S_OK : E_FAIL;
}

HBITMAP ReadArea(const RECT& rect) {
  const LONG width = rect.right - rect.left;
  const LONG height = rect.bottom - rect.top;
  if (width < 2 || height < 2 || int64_t(width) * height > 32 * 1024 * 1024)
    return nullptr;
  HDC screen = GetDC(nullptr);
  if (!screen) return nullptr;
  HDC memory = CreateCompatibleDC(screen);
  HBITMAP bitmap = CreateCompatibleBitmap(screen, width, height);
  HGDIOBJ old = memory && bitmap ? SelectObject(memory, bitmap) : nullptr;
  const bool ok = old && BitBlt(memory, 0, 0, width, height, screen, rect.left,
                                rect.top, SRCCOPY | CAPTUREBLT);
  if (old) SelectObject(memory, old);
  if (memory) DeleteDC(memory);
  ReleaseDC(nullptr, screen);
  if (!ok && bitmap) DeleteObject(bitmap);
  return ok ? bitmap : nullptr;
}
}  // namespace

ChatCapture::~ChatCapture() {
  // During engine shutdown there is no Dart caller left to reply to.
  if (overlay_) {
    SetWindowLongPtrW(overlay_, GWLP_USERDATA, 0);
    DestroyWindow(overlay_);
  }
}

void ChatCapture::Start(HWND owner, Reply reply) {
  if (overlay_ || GetForegroundWindow() != owner || !IsWindowVisible(owner) ||
      IsIconic(owner) || !GetCursorPos(&cursor_))
    return reply(S_FALSE, {});
  WNDCLASSW wc{};
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = kClass;
  wc.hCursor = LoadCursorW(nullptr, IDC_CROSS);
  wc.lpfnWndProc = WindowProc;
  if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
    return reply(E_FAIL, {});
  const int x = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int y = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
  const int height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  desktop_ = {x, y, x + width, y + height};
  overlay_ = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_LAYERED,
                             kClass, L"硬传截图", WS_POPUP, x, y, width, height,
                             nullptr, nullptr, wc.hInstance, nullptr);
  if (!overlay_ || !SetLayeredWindowAttributes(overlay_, kClear, 145,
                                               LWA_ALPHA | LWA_COLORKEY)) {
    if (overlay_) DestroyWindow(overlay_);
    overlay_ = nullptr;
    return reply(E_FAIL, {});
  }
  owner_ = owner;
  reply_ = std::move(reply);
  dragging_ = false;
  SetWindowLongPtrW(overlay_, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
  ShowWindow(overlay_, SW_SHOW);
  SetForegroundWindow(overlay_);
  if (GetForegroundWindow() != overlay_) return Finish(false);
  SetFocus(overlay_);
  ShowWindow(owner_, SW_HIDE);
  UpdateWindow(overlay_);
  DwmFlush();
}

void ChatCapture::Finish(bool accept) {
  const bool active = GetForegroundWindow() == overlay_;
  const RECT rect = Selection(anchor_, cursor_, desktop_);
  SetWindowLongPtrW(overlay_, GWLP_USERDATA, 0);
  if (GetCapture() == overlay_) ReleaseCapture();
  ShowWindow(overlay_, SW_HIDE);
  DestroyWindow(overlay_);
  overlay_ = nullptr;

  HBITMAP image = nullptr;
  HRESULT hr = S_FALSE;
  if (accept && active && rect.right - rect.left >= 2 &&
      rect.bottom - rect.top >= 2) {
    // Wait for the compositor to remove the selection mask before copying.
    DwmFlush();
    image = ReadArea(rect);
    if (!image) hr = E_FAIL;
  }
  // Keep maximized/snapped placement and avoid stealing focus after Alt+Tab.
  if (IsWindow(owner_)) {
    SetWindowPos(owner_, nullptr, 0, 0, 0, 0, SWP_SHOWWINDOW | SWP_NOACTIVATE |
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER);
    if (active) SetForegroundWindow(owner_);
  }
  std::vector<uint8_t> bytes;
  if (image) {
    hr = EncodePng(image, &bytes);
    DeleteObject(image);
  }
  auto reply = std::move(reply_);
  reply(hr, std::move(bytes));
}

void ChatCapture::Paint() const {
  PAINTSTRUCT ps{};
  HDC dc = BeginPaint(overlay_, &ps);
  FillRect(dc, &ps.rcPaint, GetSysColorBrush(COLOR_3DDKSHADOW));
  std::wstring label = L"拖动框选截图    Esc 或右键取消";
  if (dragging_) {
    RECT r = Selection(anchor_, cursor_, desktop_);
    label = std::to_wstring(r.right - r.left) + L" × " +
            std::to_wstring(r.bottom - r.top);
    OffsetRect(&r, -desktop_.left, -desktop_.top);
    const auto brush = static_cast<HBRUSH>(GetStockObject(DC_BRUSH));
    SetDCBrushColor(dc, kClear);
    FillRect(dc, &r, brush);
    SetDCBrushColor(dc, RGB(43, 136, 255));
    InflateRect(&r, 2, 2);
    FrameRect(dc, &r, brush);
    InflateRect(&r, -1, -1);
    FrameRect(dc, &r, brush);
  }
  MONITORINFO monitor{};
  monitor.cbSize = sizeof(monitor);
  GetMonitorInfoW(MonitorFromPoint(cursor_, MONITOR_DEFAULTTONEAREST), &monitor);
  const int size = MulDiv(17, GetDpiForWindow(overlay_), 96);
  const auto font = CreateFontW(-size, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE,
                                FALSE, DEFAULT_CHARSET, 0, 0, DEFAULT_QUALITY,
                                DEFAULT_PITCH, L"Microsoft YaHei UI");
  const auto old = SelectObject(dc, font);
  SetBkColor(dc, RGB(0, 0, 0));
  SetTextColor(dc, RGB(255, 255, 255));
  RECT hint = monitor.rcMonitor;
  OffsetRect(&hint, -desktop_.left, -desktop_.top + size * 2);
  DrawTextW(dc, label.c_str(), -1, &hint, DT_CENTER | DT_TOP | DT_SINGLELINE);
  SelectObject(dc, old);
  DeleteObject(font);
  EndPaint(overlay_, &ps);
}

LRESULT CALLBACK ChatCapture::WindowProc(HWND hwnd, UINT msg, WPARAM wp,
                                         LPARAM lp) {
  auto* self = reinterpret_cast<ChatCapture*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (!self) return DefWindowProcW(hwnd, msg, wp, lp);
  switch (msg) {
    case WM_PAINT:
      self->Paint();
      return 0;
    case WM_LBUTTONDOWN:
      if (!GetCursorPos(&self->anchor_)) break;
      self->dragging_ = true;
      self->cursor_ = self->anchor_;
      SetCapture(hwnd);
      if (GetCapture() == hwnd) return 0;
      break;
    case WM_MOUSEMOVE:
      if (self->dragging_ && GetCursorPos(&self->cursor_))
        InvalidateRect(hwnd, nullptr, FALSE);
      return 0;
    case WM_LBUTTONUP:
      if (!self->dragging_) return 0;
      self->Finish(GetCapture() == hwnd && GetCursorPos(&self->cursor_));
      return 0;
    case WM_KEYDOWN:
      if (wp != VK_ESCAPE) return 0;
      break;
    case WM_ACTIVATE:
      if (LOWORD(wp) != WA_INACTIVE) return 0;
      // Do not destroy an HWND mid-activation.
      PostMessageW(hwnd, WM_CLOSE, 0, 0);
      return 0;
    case WM_CLOSE:
    case WM_RBUTTONDOWN:
    case WM_CANCELMODE:
    case WM_CAPTURECHANGED:
    case WM_DISPLAYCHANGE:
      break;
    default:
      return DefWindowProcW(hwnd, msg, wp, lp);
  }
  self->Finish(false);
  return 0;
}
