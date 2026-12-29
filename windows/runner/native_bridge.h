#ifndef RUNNER_NATIVE_BRIDGE_H_
#define RUNNER_NATIVE_BRIDGE_H_

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

class NativeBridge {
 public:
  NativeBridge(HWND window, HWND view, flutter::BinaryMessenger* messenger);
  ~NativeBridge();

 private:
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  HWND target_ = nullptr;
};

#endif  // RUNNER_NATIVE_BRIDGE_H_
