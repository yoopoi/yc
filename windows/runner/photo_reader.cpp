// Windows.Graphics.Imaging uses Windows Imaging Component (WIC) and installed
// camera/HEIF extensions. Keep codec faults, blocking calls and pixels out of
// the Flutter process. No shell handlers, path arguments or output files.
#include <windows.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Streams.h>

#include <algorithm>
#include <cstdint>
#include <string>

namespace {
using namespace winrt;
using namespace Windows::Graphics::Imaging;
using namespace Windows::Storage;
using namespace Windows::Storage::Streams;

constexpr uint32_t kMaxSide = 4096;
constexpr uint32_t kMaxOutput = 32u << 20;

bool ReadExact(void* data, DWORD remaining) {
  auto bytes = static_cast<BYTE*>(data);
  while (remaining) {
    DWORD count = 0;
    if (!ReadFile(GetStdHandle(STD_INPUT_HANDLE), bytes, remaining, &count,
                  nullptr) || !count) {
      return false;
    }
    remaining -= count;
    bytes += count;
  }
  return true;
}

bool WritePreview(const BitmapDecoder& decoder, uint32_t side) {
  const auto width = decoder.PixelWidth();
  const auto height = decoder.PixelHeight();
  if (!width || !height || width > 65535 || height > 65535 ||
      uint64_t{width} * height > 128000000) {
    return false;
  }
  const auto edge = std::max(width, height);
  const auto fit = [edge, side](uint32_t value) {
    return edge <= side ? value : std::max(1u, (value * side + edge / 2) / edge);
  };
  uint32_t w = fit(width), h = fit(height);
  BitmapTransform transform;
  transform.ScaledWidth(w);
  transform.ScaledHeight(h);
  transform.InterpolationMode(BitmapInterpolationMode::Fant);
  auto bitmap = decoder.GetPixelDataAsync(
      BitmapPixelFormat::Bgra8, BitmapAlphaMode::Ignore, transform,
      ExifOrientationMode::RespectExifOrientation,
      ColorManagementMode::ColorManageToSRgb).get();
  if (decoder.OrientedPixelWidth() != width) std::swap(w, h);
  auto pixels = bitmap.DetachPixelData();
  if (pixels.size() != uint64_t{w} * h * 4) return false;

  // Encode fresh pixels only. The source EXIF (including GPS) stays private.
  InMemoryRandomAccessStream output;
  auto encoder = BitmapEncoder::CreateAsync(BitmapEncoder::JpegEncoderId(),
                                             output).get();
  encoder.SetPixelData(BitmapPixelFormat::Bgra8, BitmapAlphaMode::Ignore,
                       w, h, 96, 96, pixels);
  encoder.FlushAsync().get();
  if (output.Size() < 4 || output.Size() > kMaxOutput) return false;
  const auto size = static_cast<uint32_t>(output.Size());
  DataReader reader(output.GetInputStreamAt(0));
  if (reader.LoadAsync(size).get() != size) return false;
  com_array<uint8_t> bytes(size);
  reader.ReadBytes(bytes);
  DWORD sent = 0;
  return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), bytes.data(), size, &sent,
                   nullptr) && sent == size;
}

int Decode() {
  uint32_t header[2] = {};
  if (!ReadExact(header, sizeof(header)) || !header[0] || header[0] > kMaxSide ||
      header[1] < 4 || header[1] > 32767) return 1;
  std::wstring path(header[1], L'\0');
  if (!ReadExact(path.data(), header[1] * 2) || path[1] != L':' ||
      path[2] != L'\\' || path.find(L'\0') != std::wstring::npos) return 1;
  const auto file = StorageFile::GetFileFromPathAsync(path).get();
  const auto input = file.OpenReadAsync().get();
  if (!input.Size() || input.Size() > (512ull << 20)) return 1;
  const auto decoder = BitmapDecoder::CreateAsync(input).get();
  try {
    if (WritePreview(decoder, header[0])) return 0;
  } catch (const hresult_error&) {
    // Some camera codecs offer an independent, lower-resolution preview.
  }
  const auto preview = decoder.GetPreviewAsync().get();
  if (!preview || !preview.Size() || preview.Size() > (64ull << 20)) return 1;
  return WritePreview(BitmapDecoder::CreateAsync(preview).get(), header[0]) ? 0 : 1;
}
}  // namespace

int main() {
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
  // Best effort under hosts which already put the child in a restricted job.
  winrt::handle job(CreateJobObjectW(nullptr, nullptr));
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_PROCESS_MEMORY;
  limits.ProcessMemoryLimit = 640u << 20;
  if (job && SetInformationJobObject(job.get(), JobObjectExtendedLimitInformation,
                                     &limits, sizeof(limits))) {
    AssignProcessToJobObject(job.get(), GetCurrentProcess());
  }
  try {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    const int status = Decode();
    winrt::uninit_apartment();
    return status;
  } catch (...) {
    return 1;
  }
}
