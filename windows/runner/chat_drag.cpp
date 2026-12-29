#include "chat_drag.h"

#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>

#include <memory>
#include <utility>

HGLOBAL BuildFileDrop(const std::vector<std::wstring>& paths) {
  if (paths.empty() || paths.size() > 512) return nullptr;
  size_t chars = 1;  // Final extra NUL in a Unicode DROPFILES path list.
  for (const auto& path : paths) {
    if (path.empty() || path.size() >= 32767 ||
        path.find(L'\0') != std::wstring::npos) return nullptr;
    chars += path.size() + 1;
  }
  auto handle = GlobalAlloc(GHND, sizeof(DROPFILES) + chars * sizeof(wchar_t));
  if (!handle) return nullptr;
  auto* drop = static_cast<DROPFILES*>(GlobalLock(handle));
  if (!drop) {
    GlobalFree(handle);
    return nullptr;
  }
  drop->pFiles = sizeof(DROPFILES);
  drop->fWide = TRUE;
  auto* out = reinterpret_cast<wchar_t*>(drop + 1);
  for (const auto& path : paths) {
    memcpy(out, path.c_str(), (path.size() + 1) * sizeof(wchar_t));
    out += path.size() + 1;
  }
  *out = L'\0';
  GlobalUnlock(handle);
  return handle;
}

namespace {
// DoDragDrop runs a nested OLE message loop on the runner's existing STA.
// Never accept this application's own outbound CF_HDROP as a new import.
thread_local bool dragging = false;
using FileRef = std::unique_ptr<void, decltype(&CloseHandle)>;

bool PrimaryHeld() {
  return GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON
                                                          : VK_LBUTTON) < 0;
}

bool ChatPath(const std::wstring& root, const std::wstring& path) {
  if (path.size() <= root.size() + 130 || path.size() >= 32760 ||
      path.find(L'\0') != std::wstring::npos ||
      CompareStringOrdinal(root.c_str(), static_cast<int>(root.size()),
                           path.c_str(), static_cast<int>(root.size()), TRUE) !=
          CSTR_EQUAL) return false;
  size_t at = root.size();
  for (int level = 0; level < 2; ++level) {
    if (path.find_first_not_of(L"0123456789abcdef", at) != at + 64 ||
        path[at + 64] != L'\\') return false;
    at += 65;
  }
  return path.find_first_of(L"\\/:", at) == std::wstring::npos &&
         path.back() != L'.' && path.back() != L' ';
}

// Re-check at the native boundary, then deny writes and deletion during
// OLE negotiation. A replaced parent, hard link or reparse point is invalid.
bool HoldFiles(const std::vector<std::wstring>& paths,
               std::vector<FileRef>* handles) {
  if (paths.empty() || paths.size() > 512) return false;
  std::wstring root(32768, 0);
  const DWORD length = GetEnvironmentVariableW(L"APPDATA", root.data(),
                                                 static_cast<DWORD>(root.size()));
  if (length < 3 || length >= root.size() || root[1] != L':' ||
      root[2] != L'\\') return false;
  root.resize(length);
  if (root.back() != L'\\') root += L'\\';
  root += L"SyncDesk\\Chats\\Files\\";
  std::wstring actual(32768, 0);
  for (const auto& path : paths) {
    if (!ChatPath(root, path)) return false;
    const auto extended = L"\\\\?\\" + path;
    HANDLE raw = CreateFileW(extended.c_str(), GENERIC_READ, FILE_SHARE_READ,
                             nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT,
                             nullptr);
    if (raw == INVALID_HANDLE_VALUE) return false;
    handles->emplace_back(raw, CloseHandle);
    BY_HANDLE_FILE_INFORMATION info{};
    if (GetFileType(raw) != FILE_TYPE_DISK ||
        !GetFileInformationByHandle(raw, &info) || info.nNumberOfLinks != 1 ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY |
                                  FILE_ATTRIBUTE_REPARSE_POINT))) return false;
    const auto n = GetFinalPathNameByHandleW(
        raw, actual.data(), static_cast<DWORD>(actual.size()), FILE_NAME_NORMALIZED);
    if (n != extended.size() ||
        CompareStringOrdinal(actual.c_str(), static_cast<int>(n),
                             extended.c_str(), -1, TRUE) != CSTR_EQUAL) return false;
  }
  return true;
}

// Publish only real file paths and the COPY hint. No move bookkeeping, shell
// verbs, clipboard mutation or filesystem writes occur on this code path.
class ChatDrag final : public IDataObject, public IDropSource {
 public:
  ChatDrag(HWND owner, std::vector<std::wstring> paths)
      : owner_(owner), paths_(std::move(paths)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void** result) override {
    if (!result) return E_POINTER;
    *result = nullptr;
    if (id == IID_IUnknown || id == IID_IDataObject) {
      *result = static_cast<IDataObject*>(this);
    } else if (id == IID_IDropSource) {
      *result = static_cast<IDropSource*>(this);
    } else {
      return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs_); }
  ULONG STDMETHODCALLTYPE Release() override {
    const LONG refs = InterlockedDecrement(&refs_);
    if (!refs) delete this;
    return refs;
  }
  HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape, DWORD keys) override {
    if (escape || !IsWindow(owner_) || GetAsyncKeyState(VK_ESCAPE) < 0)
      return DRAGDROP_S_CANCEL;
    if ((keys & MK_LBUTTON) || PrimaryHeld()) return S_OK;
    POINT cursor{};
    if (!GetCursorPos(&cursor) ||
        GetAncestor(WindowFromPoint(cursor), GA_ROOT) == owner_)
      return DRAGDROP_S_CANCEL;
    return DRAGDROP_S_DROP;
  }
  HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override {
    return DRAGDROP_S_USEDEFAULTCURSORS;
  }

  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* f) override {
    if (!f) return E_POINTER;
    if (f->cfFormat != CF_HDROP && f->cfFormat != preferred_) return DV_E_FORMATETC;
    if (!(f->tymed & TYMED_HGLOBAL)) return DV_E_TYMED;
    if (f->dwAspect != DVASPECT_CONTENT) return DV_E_DVASPECT;
    if (f->lindex != -1) return DV_E_LINDEX;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* f, STGMEDIUM* out) override {
    if (!out) return E_POINTER;
    *out = {};
    HRESULT hr = QueryGetData(f);
    if (FAILED(hr)) return hr;
    if (f->cfFormat == CF_HDROP) {
      out->hGlobal = BuildFileDrop(paths_);
    } else {
      out->hGlobal = GlobalAlloc(GHND, sizeof(DWORD));
      if (out->hGlobal) {
        auto* effect = static_cast<DWORD*>(GlobalLock(out->hGlobal));
        if (!effect) {
          GlobalFree(out->hGlobal);
          out->hGlobal = nullptr;
          return E_OUTOFMEMORY;
        }
        *effect = DROPEFFECT_COPY;
        GlobalUnlock(out->hGlobal);
      }
    }
    if (!out->hGlobal) return E_OUTOFMEMORY;
    out->tymed = TYMED_HGLOBAL;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD direction,
                                           IEnumFORMATETC** result) override {
    if (direction != DATADIR_GET) return E_NOTIMPL;
    FORMATETC formats[] = {
        {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL},
        {preferred_, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL}};
    return SHCreateStdEnumFmtEtc(preferred_ ? 2 : 1, formats, result);
  }
  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetData(FORMATETC*, STGMEDIUM*, BOOL) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC* f) override {
    if (!f) return E_POINTER;
    f->ptd = nullptr;
    return DATA_S_SAMEFORMATETC;
  }
  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }

 private:
  LONG refs_ = 1;
  HWND owner_;
  const std::vector<std::wstring> paths_;
  const CLIPFORMAT preferred_ = static_cast<CLIPFORMAT>(
      RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT));
};
}  // namespace

bool ChatDragInProgress() { return dragging; }

HRESULT DragChatFiles(HWND owner, std::vector<std::wstring> paths, bool* copied) {
  *copied = false;
  if (dragging || !PrimaryHeld() || GetForegroundWindow() != owner)
    return DRAGDROP_S_CANCEL;
  std::vector<FileRef> handles;
  if (!HoldFiles(paths, &handles)) return E_ACCESSDENIED;
  if (!PrimaryHeld() || GetForegroundWindow() != owner) return DRAGDROP_S_CANCEL;
  auto* drag = new ChatDrag(owner, std::move(paths));
  dragging = true;
  DWORD effect = DROPEFFECT_NONE;
  const HRESULT hr = DoDragDrop(drag, drag, DROPEFFECT_COPY, &effect);
  dragging = false;
  drag->Release();
  *copied = hr == DRAGDROP_S_DROP && effect == DROPEFFECT_COPY;
  return hr;
}
