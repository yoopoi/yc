#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wrl/client.h>

#include <algorithm>
#include <cwctype>

#include "chat_drag.h"
#include "native_bridge.h"
#include "utils.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;
using Channel = flutter::MethodChannel<Value>;
using Microsoft::WRL::ComPtr;

std::wstring Argument(const Value* value) {
  if (!value) return {};
  const auto* text = std::get_if<std::string>(value);
  if (!text || text->empty()) return {};
  const int count = static_cast<int>(text->size());
  int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(),
                                 count, nullptr, 0);
  std::wstring result(size, 0);
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(), count,
                      result.data(), size);
  return result;
}

HRESULT Choose(HWND window, bool folder, List* files) {
  ComPtr<IFileOpenDialog> dialog;
  HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
  if (FAILED(hr)) return hr;
  DWORD flags = FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_DONTADDTORECENT |
                FOS_NOCHANGEDIR | FOS_NODEREFERENCELINKS;
  flags |= folder ? FOS_PICKFOLDERS : (FOS_FILEMUSTEXIST | FOS_ALLOWMULTISELECT);
  hr = dialog->SetOptions(flags);
  if (FAILED(hr)) return hr;
  hr = dialog->Show(window);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return S_OK;
  if (FAILED(hr)) return hr;
  ComPtr<IShellItemArray> items;
  hr = dialog->GetResults(&items);
  if (FAILED(hr)) return hr;
  DWORD count = 0;
  hr = items->GetCount(&count);
  if (FAILED(hr)) return hr;
  for (DWORD i = 0; i < count; ++i) {
    ComPtr<IShellItem> item;
    hr = items->GetItemAt(i, &item);
    if (FAILED(hr)) return hr;
    PWSTR path = nullptr;
    hr = item->GetDisplayName(SIGDN_FILESYSPATH, &path);
    if (FAILED(hr)) return hr;
    files->emplace_back(Utf8FromUtf16(path));
    CoTaskMemFree(path);
  }
  return S_OK;
}

List Adapters(const std::string& kind) {
  ULONG size = 15000;
  std::vector<BYTE> data(size);
  IP_ADAPTER_ADDRESSES* first = nullptr;
  for (;;) {
    first = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(data.data());
    ULONG result = GetAdaptersAddresses(
        AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                     GAA_FLAG_SKIP_DNS_SERVER,
        nullptr, first, &size);
    if (result == ERROR_BUFFER_OVERFLOW) {
      data.resize(size);
      continue;
    }
    if (result != NO_ERROR) return {};
    break;
  }
  List cards;
  for (auto* a = first; a; a = a->Next) {
    if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK)
      continue;
    std::wstring desc = a->Description ? a->Description : L"";
    std::transform(desc.begin(), desc.end(), desc.begin(), towlower);
    auto has = [&desc](const wchar_t* s) {
      return desc.find(s) != std::wstring::npos;
    };
    if (kind == "bluetooth" &&
        !(has(L"bluetooth") || has(L"蓝牙") || has(L"bthpan"))) continue;
    if (kind == "usb" &&
        !(has(L"rndis") || has(L"remote ndis") || has(L"远程 ndis") ||
          has(L"ncm") || has(L"mobile device ethernet") ||
          (has(L"usb") && (has(L"tether") || has(L"共享"))))) continue;
    for (auto* ip = a->FirstUnicastAddress; ip; ip = ip->Next) {
      auto* addr = reinterpret_cast<sockaddr_in*>(ip->Address.lpSockaddr);
      const ULONG prefix = ip->OnLinkPrefixLength;
      if (!addr || addr->sin_family != AF_INET || prefix > 32) continue;
      IN_ADDR mask{};
      mask.S_un.S_addr = htonl(prefix == 0 ? 0 : INADDR_NONE << (32 - prefix));
      char address[INET_ADDRSTRLEN]{}, subnet[INET_ADDRSTRLEN]{};
      if (!InetNtopA(AF_INET, &addr->sin_addr, address, sizeof(address)) ||
          !InetNtopA(AF_INET, &mask, subnet, sizeof(subnet))) continue;
      if (kind == "interfaces") {
        cards.emplace_back(Map{
            {Value("name"), Value(Utf8FromUtf16(a->FriendlyName))},
            {Value("ip"), Value(address)}, {Value("mask"), Value(subnet)}});
      } else {
        cards.emplace_back(address);
      }
    }
  }
  return cards;
}

std::string Hardware(const wchar_t* key, const wchar_t* field) {
  wchar_t value[512]{};
  DWORD size = sizeof(value);
  RegGetValueW(HKEY_LOCAL_MACHINE, key, field, RRF_RT_REG_SZ, nullptr, value, &size);
  return Utf8FromUtf16(value);
}

uint64_t Ticks(FILETIME time) {
  return (uint64_t(time.dwHighDateTime) << 32) | time.dwLowDateTime;
}

Map Stats(const std::wstring& root) {
  MEMORYSTATUSEX memory{};
  memory.dwLength = sizeof(memory);
  GlobalMemoryStatusEx(&memory);
  ULARGE_INTEGER available{}, total{};
  GetDiskFreeSpaceExW(root.c_str(), &available, &total, nullptr);
  static uint64_t previous_idle = 0, previous_total = 0;
  FILETIME idle{}, kernel{}, user{};
  Value load;
  if (GetSystemTimes(&idle, &kernel, &user)) {
    uint64_t elapsed = Ticks(kernel) + Ticks(user);
    if (previous_total && elapsed > previous_total) {
      double percent = static_cast<double>(Ticks(idle) - previous_idle) /
                       static_cast<double>(elapsed - previous_total);
      load = Value(std::clamp(1.0 - percent, 0.0, 1.0));
    }
    previous_idle = Ticks(idle);
    previous_total = elapsed;
  }
  static auto model = Hardware(L"HARDWARE\\DESCRIPTION\\System\\BIOS",
                               L"SystemProductName");
  static auto cpu = Hardware(
      L"HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", L"ProcessorNameString");
  return {{Value("model"), Value(model)}, {Value("cpu"), Value(cpu)},
          {Value("memory"), Value(int64_t(memory.ullTotalPhys))},
          {Value("available"), Value(int64_t(memory.ullAvailPhys))},
          {Value("free"), Value(int64_t(available.QuadPart))},
          {Value("total"), Value(int64_t(total.QuadPart))}, {Value("load"), load}};
}

List DropPaths(HDROP handle) {
  List paths;
  const UINT count = DragQueryFileW(handle, 0xffffffff, nullptr, 0);
  if (count > 512) return {};
  for (UINT i = 0; i < count; ++i) {
    UINT size = DragQueryFileW(handle, i, nullptr, 0);
    if (!size || size >= 32767) return {};
    std::wstring path(size + 1, 0);
    if (!DragQueryFileW(handle, i, path.data(), size + 1)) return {};
    paths.emplace_back(Utf8FromUtf16(path.c_str()));
  }
  return paths;
}

// File paths stay on the local machine. Explorer always sees a COPY, even
// when the user holds Shift, since chat stores a separate attachment.
class ExplorerTarget final : public IDropTarget {
 public:
  ExplorerTarget(HWND view, flutter::BinaryMessenger* messenger)
      : view_(view), channel_(messenger, "syncdesk/drop",
                              &flutter::StandardMethodCodec::GetInstance()) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
    if (!result) return E_POINTER;
    if (id != IID_IUnknown && id != IID_IDropTarget) {
      *result = nullptr;
      return E_NOINTERFACE;
    }
    *result = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs_); }
  ULONG STDMETHODCALLTYPE Release() override {
    LONG n = InterlockedDecrement(&refs_);
    if (!n) delete this;
    return n;
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* object, DWORD keys,
                                      POINTL point, DWORD* effect) override {
    accepts_ = !ChatDragInProgress() && object->QueryGetData(&format_) == S_OK;
    // Ask only for the item count on entry. Resolve the actual paths again on
    // drop, after the user commits the gesture and the active chat is known.
    count_ = 1;
    STGMEDIUM data{};
    if (accepts_ && SUCCEEDED(object->GetData(&format_, &data))) {
      count_ = DragQueryFileW(reinterpret_cast<HDROP>(data.hGlobal),
                              0xffffffff, nullptr, 0);
      ReleaseStgMedium(&data);
    }
    return DragOver(keys, point, effect);
  }
  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL point, DWORD* effect) override {
    *effect &= accepts_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (*effect) Send("over", point, {});
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragLeave() override {
    accepts_ = false;
    channel_.InvokeMethod("leave", nullptr);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* object, DWORD, POINTL point,
                                 DWORD* effect) override {
    STGMEDIUM data{};
    if (accepts_ && (*effect & DROPEFFECT_COPY) &&
        SUCCEEDED(object->GetData(&format_, &data))) {
      List paths = DropPaths(reinterpret_cast<HDROP>(data.hGlobal));
      ReleaseStgMedium(&data);
      accepts_ = false;
      *effect = paths.empty() ? DROPEFFECT_NONE : DROPEFFECT_COPY;
      Send("drop", point, std::move(paths));
      return S_OK;
    }
    *effect = DROPEFFECT_NONE;
    return DragLeave();
  }

 private:
  void Send(const char* operation, POINTL point, List paths) {
    POINT at{point.x, point.y};
    ScreenToClient(view_, &at);
    const double scale = 96.0 / GetDpiForWindow(view_);
    Map args{{Value("x"), Value(at.x * scale)}, {Value("y"), Value(at.y * scale)},
             {Value("count"), Value(int64_t(count_))}};
    if (!paths.empty()) args.emplace(Value("paths"), Value(std::move(paths)));
    channel_.InvokeMethod(operation, std::make_unique<Value>(std::move(args)));
  }

  HWND view_;
  Channel channel_;
  LONG refs_ = 1;
  UINT count_ = 1;
  bool accepts_ = false;
  FORMATETC format_{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
};

bool CopyFilePath(HWND window, const std::wstring& path) {
  const auto handle = BuildFileDrop({path});
  if (!handle) return false;
  if (OpenClipboard(window)) {
    bool copied = EmptyClipboard() && SetClipboardData(CF_HDROP, handle);
    CloseClipboard();
    if (copied) return true;
  }
  GlobalFree(handle);
  return false;
}
}  // namespace

NativeBridge::NativeBridge(HWND window, HWND view,
                           flutter::BinaryMessenger* messenger)
    : channel_(messenger, "syncdesk/native",
               &flutter::StandardMethodCodec::GetInstance()) {
  auto* drop = new ExplorerTarget(view, messenger);
  if (SUCCEEDED(RegisterDragDrop(view, drop))) {
    target_ = view;
  } else if (SUCCEEDED(RegisterDragDrop(window, drop))) {
    target_ = window;
  }
  drop->Release();
  channel_.SetMethodCallHandler([this, window](const auto& call, auto result) {
    const auto& method = call.method_name();
    const auto arg = Argument(call.arguments());
    if (method == "downloads") {
      PWSTR path = nullptr;
      if (FAILED(SHGetKnownFolderPath(FOLDERID_Downloads, KF_FLAG_DEFAULT,
                                      nullptr, &path))) {
        return result->Error("path", "无法找到 Windows 下载文件夹");
      }
      auto name = Utf8FromUtf16(path);
      CoTaskMemFree(path);
      return result->Success(Value(name));
    }
    if (method == "chooseFiles" || method == "chooseFolder") {
      List paths;
      if (FAILED(Choose(window, method == "chooseFolder", &paths))) {
        return result->Error("picker", "无法选择文件或文件夹");
      }
      return result->Success(Value(std::move(paths)));
    }
    if (method == "captureChat") {
      std::shared_ptr<flutter::MethodResult<Value>> reply(std::move(result));
      capture_.Start(window, [reply](HRESULT hr, std::vector<uint8_t> png) {
        if (FAILED(hr))
          return reply->Error("capture", "截图失败，请缩小范围后重试");
        reply->Success(Value(std::move(png)));
      });
      return;
    }
    if (method == "interfaces" || method == "usb" || method == "bluetooth") {
      return result->Success(Value(Adapters(method)));
    }
    if (method == "stats") return result->Success(Value(Stats(arg)));
    if (method == "appearance") {
      BOOL dark = arg == L"dark";
      if (arg == L"system") {
        DWORD light = 1, size = sizeof(light);
        RegGetValueW(HKEY_CURRENT_USER,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &light, &size);
        dark = light == 0;
      }
      DwmSetWindowAttribute(window, 20, &dark, sizeof(dark));
      return result->Success();
    }
    if (method == "open" || method == "bluetoothSettings") {
      const auto path = method == "open" ? arg.c_str() : L"ms-settings:bluetooth";
      if (reinterpret_cast<INT_PTR>(ShellExecuteW(window, L"open", path, nullptr,
                                                 nullptr, SW_SHOWNORMAL)) <= 32)
        return result->Error("open", "无法打开文件，请检查系统默认应用");
      return result->Success();
    }
    if (method == "reveal") {
      auto item = ILCreateFromPathW(arg.c_str());
      if (!item) return result->Error("reveal", "无法定位文件");
      HRESULT hr = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
      ILFree(item);
      if (FAILED(hr)) return result->Error("reveal", "无法打开资源管理器");
      return result->Success();
    }
    if (method == "dragChatFiles") {
      const auto* list = call.arguments()
          ? std::get_if<List>(call.arguments()) : nullptr;
      if (!list || list->empty() || list->size() > 512)
        return result->Error("drag", "请选择已保存的附件");
      std::vector<std::wstring> paths;
      for (const auto& value : *list) paths.push_back(Argument(&value));
      bool copied = false;
      const auto hr = DragChatFiles(window, std::move(paths), &copied);
      if (FAILED(hr))
        return result->Error("drag", "附件不可用或无法开始拖出");
      return result->Success(Value(copied));
    }
    if (method == "copy") {
      if (!CopyFilePath(window, arg))
        return result->Error("clipboard", "无法写入剪贴板");
      return result->Success();
    }
    if (method == "paste") {
      if (!OpenClipboard(window))
        return result->Error("clipboard", "无法读取剪贴板");
      auto handle = reinterpret_cast<HDROP>(GetClipboardData(CF_HDROP));
      if (!handle && arg == L"chat" &&
          (IsClipboardFormatAvailable(RegisterClipboardFormatW(L"PNG")) ||
           IsClipboardFormatAvailable(RegisterClipboardFormatW(L"image/png")) ||
           IsClipboardFormatAvailable(CF_DIBV5) ||
           IsClipboardFormatAvailable(CF_BITMAP))) {
        // The isolated helper verifies this generation before reading pixels.
        const int64_t sequence = GetClipboardSequenceNumber();
        CloseClipboard();
        return result->Success(Value(sequence));
      }
      List paths = handle ? DropPaths(handle) : List{};
      CloseClipboard();
      return result->Success(Value(std::move(paths)));
    }
    return result->NotImplemented();
  });
}

NativeBridge::~NativeBridge() {
  if (target_) RevokeDragDrop(target_);
  channel_.SetMethodCallHandler(nullptr);
}
