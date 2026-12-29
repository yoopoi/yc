#ifndef RUNNER_CHAT_CAPTURE_H_
#define RUNNER_CHAT_CAPTURE_H_

#include <windows.h>

#include <cstdint>
#include <functional>
#include <vector>

// Keep the normal Flutter event loop running while the user selects an area.
// No pixels leave the screen until the user completes a drag.
class ChatCapture {
 public:
  using Reply = std::function<void(HRESULT, std::vector<uint8_t>)>;
  ~ChatCapture();
  void Start(HWND owner, Reply reply);

 private:
  static LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
  void Paint() const;
  void Finish(bool accept);

  HWND owner_ = nullptr;
  HWND overlay_ = nullptr;
  Reply reply_;
  bool dragging_ = false;
  POINT anchor_{};
  POINT cursor_{};
  RECT desktop_{};
};

#endif  // RUNNER_CHAT_CAPTURE_H_
