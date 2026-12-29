// Standalone Windows integration test. From the repository root in x64 MSVC
// Developer PowerShell, run this single line (no Flutter build required):
// New-Item -ItemType Directory -Force .tmp | Out-Null; cl.exe /nologo /EHsc /W4 /WX /std:c++17 /utf-8 /DUNICODE /D_UNICODE /DNOMINMAX /Fo:.tmp\windows_chat_drop.obj /Fe:.tmp\windows_chat_drop.exe test\native\windows_chat_drop.cpp /link shell32.lib ole32.lib user32.lib uuid.lib; if ($LASTEXITCODE -eq 0) { & .\.tmp\windows_chat_drop.exe }
//
// Uses the real Windows Shell folder IDropTarget. No visible window, Explorer
// navigation, simulated input, clipboard writes, or DoDragDrop mouse loop.
#include <ole2.h>
#include <shlobj.h>
#include <windows.h>
#include <wrl/client.h>

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <stdexcept>

// Compile the production IDataObject and its read-only source handle checks.
// Do not enter an OLE mouse loop. The two calls are direct COM method calls.
#include "../../windows/runner/chat_drag.cpp"

namespace fs = std::filesystem;
using Microsoft::WRL::ComPtr;

static void Check(bool ok, const char* stage) {
  if (!ok) throw std::runtime_error(stage);
}
static void Hr(HRESULT hr, const char* stage) {
  if (FAILED(hr)) {
    std::fprintf(stderr, "%s: 0x%08lX\n", stage,
                 static_cast<unsigned long>(hr));
    throw std::runtime_error(stage);
  }
}

// Record individual entries before creating files. Cleanup only ever removes
// those exact entries, in reverse order, and never recursively deletes a tree.
class Fixture {
 public:
  fs::path root;
  fs::path peer;

  void Create() {
    const auto repo = fs::canonical(fs::current_path());
    Check(fs::is_regular_file(repo / L"test/native/windows_chat_drop.cpp") &&
              fs::is_regular_file(repo / L"windows/runner/chat_drag.cpp"),
          "run from the repository root");
    const auto base = repo / L".tmp";
    fs::create_directory(base);
    Check(IsLocalDirectory(base), "unlinked .tmp directory");
    GUID uuid{};
    Hr(CoCreateGuid(&uuid), "temporary directory ID");
    wchar_t id[40] = {};
    Check(StringFromGUID2(uuid, id, 40) > 0, "directory suffix");
    root = NewDirectory(base, L"drop-" + std::wstring(id + 1, 13));
    // Only this short-lived test process sees these environment variables.
    for (const auto* key :
         {L"APPDATA", L"LOCALAPPDATA", L"USERPROFILE", L"TEMP", L"TMP"}) {
      Check(SetEnvironmentVariableW(key, root.c_str()) != 0,
            "isolate process paths");
    }
    // Some Windows versions initialize this empty folder while binding the
    // Shell handler. Create and track it ourselves so it is removed safely.
    auto microsoft = NewDirectory(root, L"Microsoft");
    auto windows = NewDirectory(microsoft, L"Windows");
    NewDirectory(windows, L"Caches");
    auto store = NewDirectory(root, L"SyncDesk");
    auto chats = NewDirectory(store, L"Chats");
    auto files = NewDirectory(chats, L"Files");
    peer = NewDirectory(files, std::wstring(64, L'a'));
  }

  fs::path NewDirectory(const fs::path& parent, const std::wstring& name) {
    const auto dir = parent / name;
    Check(fs::create_directory(dir), "fresh fixture directory");
    created_.push_back(dir);
    Check(IsLocalDirectory(dir), "fixture directory was redirected");
    return dir;
  }

  void ExpectFile(const fs::path& file) {
    Check(file.native().size() < MAX_PATH &&
              fs::symlink_status(file).type() == fs::file_type::not_found,
          "new file with a Shell-compatible path (use a shorter checkout if "
          "needed)");
    created_.push_back(file);
  }

  bool Clean() const {
    bool cleaned = true;
    for (auto it = created_.rbegin(); it != created_.rend(); ++it) {
      if (!IsLocalDirectory(it->parent_path())) return false;
      const DWORD attributes = GetFileAttributesW(it->c_str());
      if (attributes == INVALID_FILE_ATTRIBUTES) {
        if (GetLastError() != ERROR_FILE_NOT_FOUND) cleaned = false;
        continue;
      }
      if (attributes & FILE_ATTRIBUTE_REPARSE_POINT) return false;
      std::error_code error;
      for (int tries = 0; tries < 20; ++tries) {
        if (fs::remove(*it, error) || !error) break;
        if (error.value() != ERROR_SHARING_VIOLATION) break;
        Sleep(25);
      }
      if (error) cleaned = false;
    }
    return cleaned;
  }

 private:
  static bool IsLocalDirectory(const fs::path& dir) {
    const DWORD attributes = GetFileAttributesW(dir.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES &&
           (attributes & FILE_ATTRIBUTE_DIRECTORY) &&
           !(attributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
           fs::canonical(dir) == dir;
  }
  std::vector<fs::path> created_;
};

static ComPtr<IDropTarget> DirectoryReceiver(const fs::path& dest) {
  PIDLIST_ABSOLUTE absolute = nullptr;
  Hr(SHParseDisplayName(dest.c_str(), nullptr, &absolute, 0, nullptr),
     "parse sandbox destination");
  struct Cleanup {
    PIDLIST_ABSOLUTE pidl;
    ~Cleanup() { ILFree(pidl); }
  } cleanup{absolute};
  ComPtr<IShellFolder> parent;
  PCUITEMID_CHILD item = nullptr;
  Hr(SHBindToParent(absolute, IID_PPV_ARGS(&parent), &item),
     "bind to sandbox parent folder");
  ComPtr<IDropTarget> receiver;
  Hr(parent->GetUIObjectOf(nullptr, 1, &item, IID_IDropTarget, nullptr,
                           reinterpret_cast<void**>(receiver.GetAddressOf())),
     "folder IDropTarget");
  return receiver;
}

static bool Matches(const fs::path& file, const std::string& expected) {
  if (!fs::is_regular_file(file) || fs::file_size(file) != expected.size())
    return false;
  std::ifstream input(file, std::ios::binary);
  std::string actual(expected.size(), 0);
  input.read(actual.data(), static_cast<std::streamsize>(actual.size()));
  return input.good() && actual == expected;
}

static void RunCase(Fixture& area, int count) {
  const auto target =
      area.NewDirectory(area.root, count == 1 ? L"single" : L"multiple");
  std::vector<std::wstring> paths;
  std::vector<std::string> bytes;
  for (int i = 0; i < count; ++i) {
    const auto folder = area.NewDirectory(
        area.peer, std::wstring(64, static_cast<wchar_t>(L'0' + count + i)));
    const auto file = folder / (i == 0   ? L"中文 示例.txt"
                                : i == 1 ? L"binary.bin"
                                         : L"photo-note.md");
    area.ExpectFile(file);
    area.ExpectFile(target / file.filename());
    std::string content = "SyncDesk: shell copy test\n";
    for (int j = 0; j < 260 + i * 37; ++j)
      content.push_back(static_cast<char>((j * 13 + i + count) % 256));
    std::ofstream out(file, std::ios::binary);
    out.write(content.data(), static_cast<std::streamsize>(content.size()));
    out.close();
    Check(out.good() && Matches(file, content), "fixture contents");
    paths.push_back(file.wstring());
    bytes.push_back(content);
  }
  std::vector<FileRef> locks;
  Check(HoldFiles(paths, &locks), "production source path and read locks");
  auto receiver = DirectoryReceiver(target);
  ComPtr<IDataObject> data;
  data.Attach(new ChatDrag(nullptr, paths));
  DWORD effect = DROPEFFECT_COPY;
  const POINTL point{};
  Hr(receiver->DragEnter(data.Get(), MK_LBUTTON | MK_CONTROL, point, &effect),
     "shell DragEnter");
  if (!(effect & DROPEFFECT_COPY)) {
    receiver->DragLeave();
    throw std::runtime_error("destination refused COPY on enter");
  }
  Check(fs::is_empty(target), "no early writes");
  effect = DROPEFFECT_COPY;
  Hr(receiver->Drop(data.Get(), MK_CONTROL, point, &effect), "shell Drop");
  Check(effect == DROPEFFECT_COPY, "Drop result must be COPY");
  for (size_t i = 0; i < paths.size(); ++i) {
    fs::path source(paths[i]);
    const fs::path output = target / source.filename();
    for (int wait = 0; !Matches(output, bytes[i]) && wait < 200; ++wait)
      Sleep(15);
    Check(Matches(output, bytes[i]), "copy byte equality");
    Check(Matches(source, bytes[i]), "original survived");
    Check(!fs::equivalent(source, output), "destination is a separate file");
  }
  Check(std::distance(fs::directory_iterator(target),
                      fs::directory_iterator()) == count,
        "destination count");
  std::printf(
      "PASS Windows Shell folder DragEnter/Drop: %d independent copies, "
      "original and copied bytes verified\n",
      count);
}

int wmain() {
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX |
               SEM_NOOPENFILEERRORBOX);
  Fixture area;
  bool ole = false;
  int result = 0;
  try {
    area.Create();
    Hr(OleInitialize(nullptr), "OLE initialization");
    ole = true;
    RunCase(area, 1);
    RunCase(area, 3);
  } catch (const std::exception& ex) {
    std::fprintf(stderr, "FAILED: %s\n", ex.what());
    result = 1;
  }
  if (ole) OleUninitialize();
  try {
    Check(area.Clean(), "fixture cleanup");
  } catch (const std::exception& ex) {
    std::fprintf(stderr, "FAILED: %s\n", ex.what());
    return 1;
  }
  return result;
}
