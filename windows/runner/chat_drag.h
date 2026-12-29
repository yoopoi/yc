#ifndef RUNNER_CHAT_DRAG_H_
#define RUNNER_CHAT_DRAG_H_

#include <windows.h>

#include <string>
#include <vector>

// Ownership of a successful result passes to the clipboard or STGMEDIUM.
HGLOBAL BuildFileDrop(const std::vector<std::wstring>& paths);
bool ChatDragInProgress();
HRESULT DragChatFiles(HWND owner, std::vector<std::wstring> paths, bool* copied);

#endif  // RUNNER_CHAT_DRAG_H_
