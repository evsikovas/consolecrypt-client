#include <windows.h>
#include <wincrypt.h>

#include <algorithm>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <string_view>
#include <vector>

namespace {
constexpr size_t kMaxImageBytes = 16 * 1024 * 1024;

bool Write(HANDLE out, const std::string& data) {
  DWORD written = 0;
  return WriteFile(out, data.data(), static_cast<DWORD>(data.size()), &written,
                   nullptr) && written == data.size();
}

size_t ChunkBytes() {
  // The inbox ConPTY before build 20348 can drop OSCs longer than 256
  // characters. 174 bytes leaves room for the FilePart prefix and BEL.
  OSVERSIONINFOEXW version{};
  version.dwOSVersionInfoSize = sizeof(version);
  version.dwBuildNumber = 20348;
  return VerifyVersionInfoW(&version, VER_BUILDNUMBER,
                            VerSetConditionMask(0, VER_BUILDNUMBER, VER_GREATER_EQUAL))
             ? 12 * 1024 : 174;
}

bool Show(const wchar_t* path, HANDLE out, size_t chunk) {
  std::ifstream input(std::filesystem::path(path), std::ios::binary | std::ios::ate);
  const std::streamoff length = input.tellg();
  if (length <= 0 || length > static_cast<std::streamoff>(kMaxImageBytes)) {
    std::fwprintf(stderr, L"imgcat: cannot read an image of 1 byte to 16 MiB from %ls\n", path);
    return false;
  }
  input.seekg(0);
  std::vector<BYTE> bytes(static_cast<size_t>(length));
  if (!input.read(reinterpret_cast<char*>(bytes.data()), length)) {
    std::fwprintf(stderr, L"imgcat: cannot read %ls\n", path);
    return false;
  }
  if (!Write(out, "\x1b]1337;MultipartFile=inline=1\x07")) return false;
  for (size_t pos = 0; pos < bytes.size(); pos += chunk) {
    const auto count = static_cast<DWORD>((std::min)(chunk, bytes.size() - pos));
    DWORD capacity = 4 * ((count + 2) / 3) + 1;
    std::string encoded(capacity, '\0');
    if (!CryptBinaryToStringA(bytes.data() + pos, count,
                              CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF,
                              encoded.data(), &capacity)) return false;
    encoded.resize(capacity);
    if (!Write(out, "\x1b]1337;FilePart=" + encoded + "\x07")) return false;
  }
  return Write(out, "\x1b]1337;FileEnd\x07\r\n");
}
}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc < 2 || std::wstring_view(argv[1]) == L"--help") {
    std::fputs("Usage: imgcat IMAGE [IMAGE ...]\n", argc < 2 ? stderr : stdout);
    return argc < 2 ? 2 : 0;
  }
  const HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
  DWORD original = 0;
  const bool console = GetConsoleMode(out, &original) != 0;
  if (console && !SetConsoleMode(out, original | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING)) {
    std::fputs("imgcat: terminal output is unavailable\n", stderr);
    return 1;
  }
  const size_t chunk = ChunkBytes();
  bool ok = true;
  for (int i = 1; i < argc; ++i) {
    if (!Show(argv[i], out, chunk)) {
      ok = false;
      break;
    }
  }
  if (console) SetConsoleMode(out, original);
  return ok ? 0 : 1;
}
