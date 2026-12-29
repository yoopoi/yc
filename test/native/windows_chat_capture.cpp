// From the repository root in x64 MSVC Developer PowerShell
// New-Item -ItemType Directory -Force .tmp | Out-Null; cl.exe /nologo /EHsc /W4 /WX /std:c++17 /utf-8 /DUNICODE /D_UNICODE /DNOMINMAX /Fo:.tmp\windows_chat_capture.obj /Fe:.tmp\windows_chat_capture.exe test\native\windows_chat_capture.cpp /link user32.lib gdi32.lib windowscodecs.lib ole32.lib uuid.lib dwmapi.lib; if ($LASTEXITCODE -eq 0) { & .\.tmp\windows_chat_capture.exe }
// Synthetic pixels only. Never show an overlay or read the desktop.
#include "../../windows/runner/chat_capture.cpp"

#include <cassert>
#include <cstdio>

int main() {
  const RECT desktop{-2560, -180, 1920, 1080};
  const RECT reverse = Selection({1620, 100}, {-50, -80}, desktop);
  assert(reverse.left == -50 && reverse.right == 1621 && reverse.top == -80 &&
         reverse.bottom == 101);
  const RECT clipped = Selection({-3000, -500}, {1919, 1079}, desktop);
  assert(EqualRect(&clipped, &desktop));
  const RECT click = Selection({75, 522}, {75, 522}, desktop);
  assert(click.right - click.left == 1 && click.bottom - click.top == 1);
  assert(SUCCEEDED(OleInitialize(nullptr)));
  {
    DWORD pixels[] = {0xff0011, 0x443322, 0x888888,
                      0xffeeee, 0x654321, 0x333222};
    auto image = CreateBitmap(3, 2, 1, 32, pixels);
    assert(image);
    std::vector<uint8_t> png;
    assert(EncodePng(image, &png) == S_OK);
    DeleteObject(image);
    assert(png.size() > 32 && png[0] == 137 && png[1] == 'P' &&
           png[2] == 'N' && png[3] == 'G');
    assert(png[19] == 3 && png[23] == 2);

    // GDI's unused high byte must not become zero opacity.
    ComPtr<IWICImagingFactory> factory;
    assert(SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                      CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))));
    ComPtr<IWICStream> stream;
    assert(SUCCEEDED(factory->CreateStream(&stream)));
    assert(SUCCEEDED(stream->InitializeFromMemory(png.data(), ULONG(png.size()))));
    ComPtr<IWICBitmapDecoder> decoder;
    assert(SUCCEEDED(factory->CreateDecoderFromStream(
        stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &decoder)));
    ComPtr<IWICBitmapFrameDecode> frame;
    assert(SUCCEEDED(decoder->GetFrame(0, &frame)));
    ComPtr<IWICBitmapSource> rgba;
    assert(SUCCEEDED(WICConvertBitmapSource(GUID_WICPixelFormat32bppRGBA,
                                             frame.Get(), &rgba)));
    BYTE output[24]{};
    assert(SUCCEEDED(rgba->CopyPixels(nullptr, 12, sizeof(output), output)));
    for (int i = 3; i < 24; i += 4) assert(output[i] == 255);
  }
  OleUninitialize();
  std::puts("Synthetic capture bounds, PNG encoding and opacity passed.");
}
