#include "flutter_window.h"

#include <optional>
#include <shlguid.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <string>
#include <wrl/client.h>
#include <flutter/standard_method_codec.h>
#include <flutter/method_result_functions.h>

#include "flutter/generated_plugin_registrant.h"

namespace {
HRESULT RecycleFile(const std::string& path) {
  const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                        path.c_str(), -1, nullptr, 0);
  if (length <= 1 || path.find('\0') != std::string::npos) return E_INVALIDARG;
  std::wstring wide(length, L'\0');
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.c_str(), -1,
                          wide.data(), length) != length) return E_INVALIDARG;
  const DWORD attributes = GetFileAttributesW(wide.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    return HRESULT_FROM_WIN32(GetLastError());
  }
  if (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) {
    return E_INVALIDARG;
  }

  Microsoft::WRL::ComPtr<IShellItem> source, parent, bin, recycled;
  Microsoft::WRL::ComPtr<ITransferSource> transfer;
  HRESULT hr = SHCreateItemFromParsingName(wide.c_str(), nullptr,
                                           IID_PPV_ARGS(source.GetAddressOf()));
  if (FAILED(hr)) return hr;
  hr = source->GetParent(parent.GetAddressOf());
  if (FAILED(hr)) return hr;
  hr = parent->BindToHandler(nullptr, BHID_Transfer,
                             IID_PPV_ARGS(transfer.GetAddressOf()));
  if (FAILED(hr)) return hr;
  hr = SHGetKnownFolderItem(FOLDERID_RecycleBinFolder, KF_FLAG_DEFAULT,
                            nullptr, IID_PPV_ARGS(bin.GetAddressOf()));
  if (FAILED(hr)) return hr;
  hr = transfer->RecycleItem(source.Get(), bin.Get(), TSF_NORMAL,
                             recycled.GetAddressOf());
  if (FAILED(hr)) return hr;
  return recycled.Get() != nullptr ? S_OK : E_FAIL;
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  lifecycle_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "shipian/lifecycle",
      &flutter::StandardMethodCodec::GetInstance());
  recycle_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "shipian/recycle",
      &flutter::StandardMethodCodec::GetInstance());
  recycle_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "recycleFile") {
      result->NotImplemented();
      return;
    }
    const auto* path = call.arguments() ? std::get_if<std::string>(call.arguments()) : nullptr;
    const HRESULT hr = path ? RecycleFile(*path) : E_INVALIDARG;
    if (SUCCEEDED(hr)) {
      result->Success();
    } else {
      result->Error("recycle", "HRESULT " + std::to_string(hr));
    }
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    recycle_channel_.reset();
    lifecycle_channel_.reset();
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_CLOSE: {
      if (!may_close_ && lifecycle_channel_) {
        if (close_pending_) return 0;
        close_pending_ = true;
        auto complete = [this, hwnd](bool saved) {
          close_pending_ = false;
          if (saved) { may_close_ = true; PostMessage(hwnd, WM_CLOSE, 0, 0); }
          else { MessageBoxW(hwnd, L"任务未能保存，请检查磁盘后重试。", L"拾片", MB_OK | MB_ICONWARNING); }
        };
        lifecycle_channel_->InvokeMethod("prepareToClose", nullptr,
          std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
            [complete](const flutter::EncodableValue* value) { complete(value && std::holds_alternative<bool>(*value) && std::get<bool>(*value)); },
            [complete](const std::string&, const std::string&, const flutter::EncodableValue*) { complete(false); },
            [complete]() { complete(false); }));
        return 0;
      }
      break;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
