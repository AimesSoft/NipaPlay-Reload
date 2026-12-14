#include "launch_at_login.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shlobj.h>
#include <wrl/client.h>

#include <optional>
#include <string>

namespace {

// Use the current user's Startup folder. Only manage a shortcut pointing to
// this installation, without arguments. Never replace a different shortcut.
HRESULT UpdateShortcut(const std::wstring& path, const std::wstring& exe,
                       std::optional<bool> requested, bool* enabled) {
  using Microsoft::WRL::ComPtr;
  const DWORD attributes = GetFileAttributesW(path.c_str());
  const bool exists = attributes != INVALID_FILE_ATTRIBUTES;
  if (!exists) {
    const DWORD error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
      return HRESULT_FROM_WIN32(error);
    }
    if (!requested.value_or(false)) {
      *enabled = false;
      return S_OK;
    }
  } else if (attributes &
             (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) {
    return HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS);
  }

  ComPtr<IShellLinkW> link;
  HRESULT hr = CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&link));
  if (FAILED(hr)) return hr;
  ComPtr<IPersistFile> file;
  hr = link.As(&file);
  if (FAILED(hr)) return hr;
  if (exists) {
    hr = file->Load(path.c_str(), STGM_READ);
    if (FAILED(hr)) return hr;
    wchar_t target[MAX_PATH] = {};
    wchar_t args[MAX_PATH] = {};
    hr = link->GetPath(target, MAX_PATH, nullptr, SLGP_RAWPATH);
    if (FAILED(hr)) return hr;
    hr = link->GetArguments(args, MAX_PATH);
    if (FAILED(hr)) return hr;
    if (_wcsicmp(target, exe.c_str()) != 0 || args[0] != L'\0') {
      return HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS);
    }
    if (requested == false && !DeleteFileW(path.c_str())) {
      return HRESULT_FROM_WIN32(GetLastError());
    }
  } else {
    hr = link->SetPath(exe.c_str());
    if (FAILED(hr)) return hr;
    const auto directory = exe.substr(0, exe.find_last_of(L'\\') + 1);
    hr = link->SetWorkingDirectory(directory.c_str());
    if (FAILED(hr)) return hr;
    hr = file->Save(path.c_str(), TRUE);
    if (FAILED(hr)) return hr;
  }
  *enabled = requested.value_or(exists);
  return S_OK;
}

HRESULT LaunchAtLogin(std::optional<bool> requested, bool* enabled) {
  wchar_t exe[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, exe, MAX_PATH);
  if (!length) return HRESULT_FROM_WIN32(GetLastError());
  if (length >= MAX_PATH) return HRESULT_FROM_WIN32(ERROR_FILENAME_EXCED_RANGE);

  PWSTR folder = nullptr;
  const DWORD flags =
      requested.value_or(false) ? KF_FLAG_CREATE : KF_FLAG_DONT_VERIFY;
  const HRESULT hr =
      SHGetKnownFolderPath(FOLDERID_Startup, flags, nullptr, &folder);
  if (FAILED(hr)) {
    CoTaskMemFree(folder);
    return hr;
  }
  const std::wstring path = std::wstring(folder) + L"\\NipaPlay (Login).lnk";
  CoTaskMemFree(folder);
  return UpdateShortcut(path, exe, requested, enabled);
}

}  // namespace

void RegisterLaunchAtLoginChannel(flutter::BinaryMessenger* messenger) {
  // The messenger owns the registered handler. The runner initializes COM
  // on this thread before creating the Flutter window.
  flutter::MethodChannel<> channel(messenger, "nipaplay/launch_at_login",
                                  &flutter::StandardMethodCodec::GetInstance());
  channel.SetMethodCallHandler([](const auto& call, auto result) {
    std::optional<bool> requested;
    if (call.method_name() == "setEnabled") {
      const auto* value = call.arguments()
                              ? std::get_if<bool>(call.arguments())
                              : nullptr;
      if (!value) {
        result->Error("invalid_argument", "Expected a boolean.");
        return;
      }
      requested = *value;
    } else if (call.method_name() != "isEnabled") {
      result->NotImplemented();
      return;
    }
    bool enabled = false;
    const HRESULT hr = LaunchAtLogin(requested, &enabled);
    if (FAILED(hr)) {
      result->Error("startup_shortcut", "Cannot access the startup shortcut.",
                    flutter::EncodableValue(static_cast<int>(hr)));
      return;
    }
    result->Success(flutter::EncodableValue(enabled));
  });
}
