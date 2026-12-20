#include "flutter_window.h"

#include <algorithm>
#include <cstring>
#include <cwctype>
#include <optional>
#include <windows.h>
#include <dwmapi.h>
#include <objidl.h>
#include <shellapi.h>
#include <vector>

namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

#include "flutter/generated_plugin_registrant.h"

namespace {

bool IsSupportedImageExt(const std::wstring& path) {
  auto dot = path.find_last_of(L'.');
  if (dot == std::wstring::npos) return false;
  std::wstring ext = path.substr(dot);
  std::transform(ext.begin(), ext.end(), ext.begin(), ::towlower);
  return ext == L".png" || ext == L".jpg" || ext == L".jpeg" ||
         ext == L".webp" || ext == L".gif" || ext == L".bmp";
}

std::wstring Utf8ToWide(const std::string& str) {
  if (str.empty()) return {};
  int len = MultiByteToWideChar(CP_UTF8, 0, str.c_str(), -1, nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, str.c_str(), -1, out.data(), len);
  if (!out.empty() && out.back() == L'\0') out.pop_back();
  return out;
}

std::string WideToUtf8(const std::wstring& wstr) {
  if (wstr.empty()) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, wstr.c_str(), -1, nullptr, 0,
                                nullptr, nullptr);
  if (len <= 0) return {};
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wstr.c_str(), -1, out.data(), len, nullptr,
                      nullptr);
  if (!out.empty() && out.back() == '\0') out.pop_back();
  return out;
}

bool GetPngEncoderClsid(CLSID* out_clsid) {
  UINT num = 0;
  UINT size = 0;
  Gdiplus::GetImageEncodersSize(&num, &size);
  if (size == 0) return false;
  std::vector<BYTE> buffer(size);
  auto* encoders = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buffer.data());
  if (Gdiplus::GetImageEncoders(num, size, encoders) != Gdiplus::Ok) {
    return false;
  }
  for (UINT i = 0; i < num; ++i) {
    if (wcscmp(encoders[i].MimeType, L"image/png") == 0) {
      *out_clsid = encoders[i].Clsid;
      return true;
    }
  }
  return false;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::SetWindowMode(const std::string& mode) {
  HWND hwnd = this->GetHandle();
  if (!hwnd) return;

  HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi = { sizeof(mi) };
  GetMonitorInfo(monitor, &mi);
  RECT workArea = mi.rcWork;

  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale = dpi / 96.0;

  if (mode == "bubble") {
    if (current_mode_ == "normal") {
      GetWindowRect(hwnd, &normal_rect_);
    }

    int bubbleSize = static_cast<int>(72 * scale);

    if (bubble_x_ < workArea.left || bubble_x_ + bubbleSize > workArea.right) {
      bubble_x_ = workArea.right - bubbleSize - static_cast<int>(24 * scale);
    }
    if (bubble_y_ < workArea.top || bubble_y_ + bubbleSize > workArea.bottom) {
      bubble_y_ = workArea.bottom - bubbleSize - static_cast<int>(60 * scale);
    }

    // Set borderless popup style and topmost
    SetWindowLongPtr(hwnd, GWL_STYLE, WS_POPUP | WS_VISIBLE);
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, WS_EX_TOPMOST | WS_EX_TOOLWINDOW);

    SetWindowPos(hwnd, HWND_TOPMOST, bubble_x_, bubble_y_, bubbleSize, bubbleSize,
                 SWP_FRAMECHANGED | SWP_SHOWWINDOW);

    // Circular region mask: outside corners are 100% transparent and pass-through
    HRGN rgn = CreateEllipticRgn(0, 0, bubbleSize, bubbleSize);
    SetWindowRgn(hwnd, rgn, TRUE);

    current_mode_ = "bubble";
  } else if (mode == "panel") {
    if (current_mode_ == "normal") {
      GetWindowRect(hwnd, &normal_rect_);
    }

    int panelWidth = static_cast<int>(360 * scale);
    int panelHeight = static_cast<int>(500 * scale);

    int px = bubble_x_;
    int py = bubble_y_;

    if (px < 0) {
      px = workArea.right - panelWidth - static_cast<int>(24 * scale);
    }
    if (py < 0) {
      py = workArea.bottom - panelHeight - static_cast<int>(60 * scale);
    }

    // Clamp inside screen bounds so panel NEVER clips or goes off-screen
    if (px + panelWidth > workArea.right) {
      px = workArea.right - panelWidth - static_cast<int>(12 * scale);
    }
    if (px < workArea.left) {
      px = workArea.left + static_cast<int>(12 * scale);
    }

    if (py + panelHeight > workArea.bottom) {
      py = workArea.bottom - panelHeight - static_cast<int>(12 * scale);
    }
    if (py < workArea.top) {
      py = workArea.top + static_cast<int>(12 * scale);
    }

    SetWindowLongPtr(hwnd, GWL_STYLE, WS_POPUP | WS_VISIBLE);
    LONG_PTR panelEx = WS_EX_TOOLWINDOW;
    if (is_always_on_top_) {
      panelEx |= WS_EX_TOPMOST;
    }
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, panelEx);

    SetWindowPos(hwnd, is_always_on_top_ ? HWND_TOPMOST : HWND_NOTOPMOST, px, py, panelWidth, panelHeight,
                 SWP_FRAMECHANGED | SWP_SHOWWINDOW);

    // Rounded rectangle region mask (radius 24)
    int radius = static_cast<int>(24 * scale);
    HRGN rgn = CreateRoundRectRgn(0, 0, panelWidth, panelHeight, radius, radius);
    SetWindowRgn(hwnd, rgn, TRUE);

    current_mode_ = "panel";
  } else {
    // "normal" mode
    SetWindowRgn(hwnd, nullptr, TRUE);

    LONG_PTR normalEx = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
    normalEx &= ~WS_EX_TOPMOST;
    normalEx &= ~WS_EX_TOOLWINDOW;
    normalEx |= WS_EX_APPWINDOW;
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, normalEx);
    SetWindowLongPtr(hwnd, GWL_STYLE, WS_OVERLAPPEDWINDOW | WS_VISIBLE);

    int nw = normal_rect_.right - normal_rect_.left;
    int nh = normal_rect_.bottom - normal_rect_.top;
    int nx = normal_rect_.left;
    int ny = normal_rect_.top;

    if (nw < static_cast<int>(600 * scale) || nh < static_cast<int>(400 * scale)) {
      nw = static_cast<int>(1024 * scale);
      nh = static_cast<int>(720 * scale);
      nx = workArea.left + (workArea.right - workArea.left - nw) / 2;
      ny = workArea.top + (workArea.bottom - workArea.top - nh) / 2;
    }

    if (nx + nw > workArea.right) nx = workArea.right - nw;
    if (nx < workArea.left) nx = workArea.left;
    if (ny + nh > workArea.bottom) ny = workArea.bottom - nh;
    if (ny < workArea.top) ny = workArea.top;

    SetWindowPos(hwnd, HWND_NOTOPMOST,
                 nx, ny, nw, nh, SWP_FRAMECHANGED | SWP_SHOWWINDOW);

    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    BringWindowToTop(hwnd);

    current_mode_ = "normal";
  }

  if (window_channel_) {
    window_channel_->InvokeMethod(
        "onWindowModeChanged",
        std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
            {flutter::EncodableValue("mode"),
             flutter::EncodableValue(current_mode_)}}));
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());


  // Window Management Channel
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.synctask/window",
          &flutter::StandardMethodCodec::GetInstance());

  window_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HWND hwnd = this->GetHandle();
    if (!hwnd) {
      result->Error("NO_WINDOW", "HWND is null");
      return;
    }
    if (call.method_name() == "setAlwaysOnTop") {
      bool always_on_top = true;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto it = args->find(flutter::EncodableValue("alwaysOnTop"));
        if (it != args->end() && std::holds_alternative<bool>(it->second)) {
          always_on_top = std::get<bool>(it->second);
        }
      }
      is_always_on_top_ = always_on_top;
      // Topmost only applies to floating panel and bubble, never to normal app window
      if (current_mode_ != "normal") {
        LONG_PTR exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
        if (always_on_top) {
          exStyle |= WS_EX_TOPMOST;
        } else {
          exStyle &= ~WS_EX_TOPMOST;
        }
        SetWindowLongPtr(hwnd, GWL_EXSTYLE, exStyle);
        SetWindowPos(hwnd, always_on_top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
      } else {
        // Enforce HWND_NOTOPMOST for normal mode
        LONG_PTR exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
        exStyle &= ~WS_EX_TOPMOST;
        SetWindowLongPtr(hwnd, GWL_EXSTYLE, exStyle);
        SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
      }
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "isAlwaysOnTop") {
      LONG_PTR exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
      bool isTopmost = (exStyle & WS_EX_TOPMOST) != 0;
      result->Success(flutter::EncodableValue(isTopmost));
    } else if (call.method_name() == "setWindowMode") {
      std::string mode = "normal";
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto it = args->find(flutter::EncodableValue("mode"));
        if (it != args->end() && std::holds_alternative<std::string>(it->second)) {
          mode = std::get<std::string>(it->second);
        }
      }
      this->SetWindowMode(mode);
      result->Success(flutter::EncodableValue(current_mode_));
    } else if (call.method_name() == "getWindowMode") {
      result->Success(flutter::EncodableValue(current_mode_));
    } else if (call.method_name() == "moveWindow") {
      double dx = 0.0;
      double dy = 0.0;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto itX = args->find(flutter::EncodableValue("dx"));
        if (itX != args->end()) {
          if (std::holds_alternative<double>(itX->second)) dx = std::get<double>(itX->second);
          else if (std::holds_alternative<int32_t>(itX->second)) dx = std::get<int32_t>(itX->second);
          else if (std::holds_alternative<int64_t>(itX->second)) dx = static_cast<double>(std::get<int64_t>(itX->second));
        }
        auto itY = args->find(flutter::EncodableValue("dy"));
        if (itY != args->end()) {
          if (std::holds_alternative<double>(itY->second)) dy = std::get<double>(itY->second);
          else if (std::holds_alternative<int32_t>(itY->second)) dy = std::get<int32_t>(itY->second);
          else if (std::holds_alternative<int64_t>(itY->second)) dy = static_cast<double>(std::get<int64_t>(itY->second));
        }
      }

      RECT rect;
      GetWindowRect(hwnd, &rect);
      HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      MONITORINFO mi = { sizeof(mi) };
      GetMonitorInfo(monitor, &mi);
      RECT workArea = mi.rcWork;

      UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
      double scale = dpi / 96.0;

      int newX = rect.left + static_cast<int>(dx * scale);
      int newY = rect.top + static_cast<int>(dy * scale);
      int w = rect.right - rect.left;
      int h = rect.bottom - rect.top;

      if (newX < workArea.left) newX = workArea.left;
      if (newX + w > workArea.right) newX = workArea.right - w;
      if (newY < workArea.top) newY = workArea.top;
      if (newY + h > workArea.bottom) newY = workArea.bottom - h;

      SetWindowPos(hwnd, nullptr, newX, newY, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);

      if (current_mode_ == "bubble") {
        bubble_x_ = newX;
        bubble_y_ = newY;
      }

      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "startDragging") {
      ReleaseCapture();
      SendMessage(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
      RECT rect;
      GetWindowRect(hwnd, &rect);
      bubble_x_ = rect.left;
      bubble_y_ = rect.top;
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "exitApp") {
      close_to_bubble_ = false;
      DestroyWindow(hwnd);
      PostQuitMessage(0);
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "setCloseToBubble") {
      bool enabled = true;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto it = args->find(flutter::EncodableValue("enabled"));
        if (it != args->end() && std::holds_alternative<bool>(it->second)) {
          enabled = std::get<bool>(it->second);
        }
      }
      close_to_bubble_ = enabled;
      result->Success(flutter::EncodableValue(true));
    } else {
      result->NotImplemented();
    }
  });

  // Windows Startup Channel
  startup_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.synctask/startup",
          &flutter::StandardMethodCodec::GetInstance());

  startup_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    HKEY hKey;
    const wchar_t* subKey = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";

    if (call.method_name() == "isEnabled") {
      if (RegOpenKeyExW(HKEY_CURRENT_USER, subKey, 0, KEY_READ, &hKey) == ERROR_SUCCESS) {
        DWORD type;
        DWORD size = 0;
        LONG res = RegQueryValueExW(hKey, L"SyncTask", nullptr, &type, nullptr, &size);
        RegCloseKey(hKey);
        result->Success(flutter::EncodableValue(res == ERROR_SUCCESS));
        return;
      }
      result->Success(flutter::EncodableValue(false));
    } else if (call.method_name() == "setEnabled") {
      bool enabled = false;
      bool bubble_mode = false;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto it = args->find(flutter::EncodableValue("enabled"));
        if (it != args->end() && std::holds_alternative<bool>(it->second)) {
          enabled = std::get<bool>(it->second);
        }
        auto itB = args->find(flutter::EncodableValue("bubbleMode"));
        if (itB != args->end() && std::holds_alternative<bool>(itB->second)) {
          bubble_mode = std::get<bool>(itB->second);
        }
      }
      if (RegOpenKeyExW(HKEY_CURRENT_USER, subKey, 0, KEY_SET_VALUE, &hKey) == ERROR_SUCCESS) {
        if (enabled) {
          wchar_t exePath[MAX_PATH];
          GetModuleFileNameW(nullptr, exePath, MAX_PATH);
          std::wstring cmd = L"\"" + std::wstring(exePath) + L"\"";
          if (bubble_mode) {
            cmd += L" --floating-bubble";
          }
          RegSetValueExW(hKey, L"SyncTask", 0, REG_SZ,
                         reinterpret_cast<const BYTE*>(cmd.c_str()),
                         static_cast<DWORD>((cmd.length() + 1) * sizeof(wchar_t)));
        } else {
          RegDeleteValueW(hKey, L"SyncTask");
        }
        RegCloseKey(hKey);
      }
      result->Success(flutter::EncodableValue(true));
    } else {
      result->NotImplemented();
    }
  });

  // Native Win32 Update Channel (Silent installer with zero cmd.exe window)
  update_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.synctask/native_update",
          &flutter::StandardMethodCodec::GetInstance());

  update_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    if (call.method_name() == "installUpdate") {
      std::string installer_path;
      bool is_zip = false;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto itPath = args->find(flutter::EncodableValue("installerPath"));
        if (itPath != args->end() && std::holds_alternative<std::string>(itPath->second)) {
          installer_path = std::get<std::string>(itPath->second);
        }
        auto itZip = args->find(flutter::EncodableValue("isZip"));
        if (itZip != args->end() && std::holds_alternative<bool>(itZip->second)) {
          is_zip = std::get<bool>(itZip->second);
        }
      }

      if (installer_path.empty()) {
        result->Error("BAD_ARGS", "Missing installerPath");
        return;
      }

      int len = MultiByteToWideChar(CP_UTF8, 0, installer_path.c_str(), -1, nullptr, 0);
      std::wstring wInstallerPath;
      if (len > 0) {
        wInstallerPath.resize(static_cast<size_t>(len));
        MultiByteToWideChar(CP_UTF8, 0, installer_path.c_str(), -1, &wInstallerPath[0], len);
        if (!wInstallerPath.empty() && wInstallerPath.back() == L'\0') {
          wInstallerPath.pop_back();
        }
      }

      if (!is_zip) {
        // Official Inno Setup installer execution: silent / non-intrusive setup
        HINSTANCE hInst = ShellExecuteW(
            nullptr,
            L"open",
            wInstallerPath.c_str(),
            L"/SILENT /SP- /SUPPRESSMSGBOXES /FORCECLOSEAPPLICATIONS /RESTARTAPPLICATIONS",
            nullptr,
            SW_SHOWNORMAL);

        if (reinterpret_cast<INT_PTR>(hInst) > 32) {
          result->Success(flutter::EncodableValue(true));
          HWND hwnd = this->GetHandle();
          if (hwnd) {
            DestroyWindow(hwnd);
          }
          PostQuitMessage(0);
          return;
        } else {
          DWORD err = GetLastError();
          result->Error("INSTALL_FAILED", "ShellExecuteW failed: " + std::to_string(err));
          return;
        }
      } else {
        wchar_t currentExe[MAX_PATH];
        GetModuleFileNameW(nullptr, currentExe, MAX_PATH);
        std::wstring exeDir = currentExe;
        size_t lastSlash = exeDir.find_last_of(L"\\/");
        if (lastSlash != std::wstring::npos) {
          exeDir = exeDir.substr(0, lastSlash);
        }

        std::wstring cmd = L"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \"Start-Sleep -Seconds 1; Expand-Archive -Path '" +
                           wInstallerPath + L"' -DestinationPath '" + exeDir + L"' -Force; Start-Process '" + currentExe + L"'\"";

        STARTUPINFOW si;
        ZeroMemory(&si, sizeof(si));
        si.cb = sizeof(si);
        si.dwFlags = STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_HIDE;

        PROCESS_INFORMATION pi;
        ZeroMemory(&pi, sizeof(pi));

        std::vector<wchar_t> cmdBuf(cmd.begin(), cmd.end());
        cmdBuf.push_back(0);

        if (CreateProcessW(nullptr, cmdBuf.data(), nullptr, nullptr, FALSE,
                           CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi)) {
          CloseHandle(pi.hProcess);
          CloseHandle(pi.hThread);
          result->Success(flutter::EncodableValue(true));
          HWND hwnd = this->GetHandle();
          if (hwnd) {
            DestroyWindow(hwnd);
          }
          PostQuitMessage(0);
          return;
        } else {
          result->Error("EXTRACT_FAILED", "CreateProcessW failed");
          return;
        }
      }
    } else {
      result->NotImplemented();
    }
  });

  // Native Win32 Settings Channel (Bluetooth, Wi-Fi, Hotspot)
  settings_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.synctask/native_settings",
          &flutter::StandardMethodCodec::GetInstance());

  settings_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    if (call.method_name() == "openBluetoothSettings") {
      ShellExecuteW(nullptr, L"open", L"ms-settings:bluetooth", nullptr, nullptr, SW_SHOWNORMAL);
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "openWifiSettings") {
      ShellExecuteW(nullptr, L"open", L"ms-settings:network-wifi", nullptr, nullptr, SW_SHOWNORMAL);
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "openHotspotSettings") {
      ShellExecuteW(nullptr, L"open", L"ms-settings:network-mobilehotspot", nullptr, nullptr, SW_SHOWNORMAL);
      result->Success(flutter::EncodableValue(true));
    } else if (call.method_name() == "isBluetoothEnabled") {
      result->Success(flutter::EncodableValue(true));
    } else {
      result->NotImplemented();
    }
  });

  // Initialize GDI+ for native clipboard image read/write (PNG <-> CF_DIB)
  Gdiplus::GdiplusStartupInput gdiplus_input;
  Gdiplus::GdiplusStartup(&gdiplus_token_, &gdiplus_input, nullptr);

  media_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.synctask/media_share",
          &flutter::StandardMethodCodec::GetInstance());

  media_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    if (call.method_name() == "getClipboardImage") {
      DWORD seq = GetClipboardSequenceNumber();
      if (seq != 0 && seq == last_clip_image_seq_) {
        if (last_clip_image_path_.empty()) {
          result->Success();
        } else {
          result->Success(flutter::EncodableValue(last_clip_image_path_));
        }
        return;
      }

      std::string out_path;
      bool clipboard_opened = false;
      for (int attempt = 0; attempt < 3; ++attempt) {
        if (OpenClipboard(this->GetHandle())) {
          clipboard_opened = true;
          break;
        }
        Sleep(15);
      }

      if (clipboard_opened) {
        if (IsClipboardFormatAvailable(CF_BITMAP)) {
          HBITMAP hbmp = static_cast<HBITMAP>(GetClipboardData(CF_BITMAP));
          if (hbmp && gdiplus_token_ != 0) {
            Gdiplus::Bitmap bmp(hbmp, nullptr);
            CLSID png_clsid;
            if (bmp.GetLastStatus() == Gdiplus::Ok &&
                GetPngEncoderClsid(&png_clsid)) {
              wchar_t temp_dir[MAX_PATH];
              DWORD dir_len = GetTempPathW(MAX_PATH, temp_dir);
              if (dir_len > 0 && dir_len < MAX_PATH) {
                std::wstring target =
                    std::wstring(temp_dir) + L"synctask_clip_in.png";
                if (bmp.Save(target.c_str(), &png_clsid, nullptr) ==
                    Gdiplus::Ok) {
                  out_path = WideToUtf8(target);
                }
              }
            }
          }
        } else if (IsClipboardFormatAvailable(CF_HDROP)) {
          HDROP hdrop = static_cast<HDROP>(GetClipboardData(CF_HDROP));
          if (hdrop && DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0) == 1) {
            wchar_t file_buf[MAX_PATH];
            if (DragQueryFileW(hdrop, 0, file_buf, MAX_PATH) > 0) {
              std::wstring dropped(file_buf);
              if (IsSupportedImageExt(dropped)) {
                out_path = WideToUtf8(dropped);
              }
            }
          }
        }
        CloseClipboard();
        // Only cache the sequence number when OpenClipboard actually succeeded;
        // otherwise a transient lock from Snipping Tool/Chrome would poison this image.
        last_clip_image_seq_ = seq;
        last_clip_image_path_ = out_path;
      }
      if (out_path.empty()) {
        result->Success();
      } else {
        result->Success(flutter::EncodableValue(out_path));
      }
    } else if (call.method_name() == "setClipboardImage") {
      bool ok = false;
      const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
      if (args && gdiplus_token_ != 0) {
        auto it = args->find(flutter::EncodableValue("filePath"));
        if (it != args->end()) {
          if (const auto* path_str = std::get_if<std::string>(&it->second)) {
            std::wstring wpath = Utf8ToWide(*path_str);
            std::unique_ptr<Gdiplus::Bitmap> bmp(
                Gdiplus::Bitmap::FromFile(wpath.c_str()));
            if (bmp && bmp->GetLastStatus() == Gdiplus::Ok) {
              UINT width = bmp->GetWidth();
              UINT height = bmp->GetHeight();
              if (width > 0 && height > 0 && width <= 16384 && height <= 16384) {
                Gdiplus::Rect rect(0, 0, static_cast<INT>(width),
                                   static_cast<INT>(height));
                Gdiplus::BitmapData data;
                if (bmp->LockBits(&rect, Gdiplus::ImageLockModeRead,
                                  PixelFormat32bppARGB, &data) == Gdiplus::Ok) {
                  SIZE_T row_bytes = static_cast<SIZE_T>(width) * 4;
                  SIZE_T pixel_bytes = row_bytes * static_cast<SIZE_T>(height);
                  SIZE_T total_bytes = sizeof(BITMAPINFOHEADER) + pixel_bytes;
                  HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, total_bytes);
                  if (hmem) {
                    BYTE* dst = static_cast<BYTE*>(GlobalLock(hmem));
                    if (dst) {
                      auto* bmi = reinterpret_cast<BITMAPINFOHEADER*>(dst);
                      ZeroMemory(bmi, sizeof(BITMAPINFOHEADER));
                      bmi->biSize = sizeof(BITMAPINFOHEADER);
                      bmi->biWidth = static_cast<LONG>(width);
                      bmi->biHeight = static_cast<LONG>(height);  // bottom-up
                      bmi->biPlanes = 1;
                      bmi->biBitCount = 32;
                      bmi->biCompression = BI_RGB;
                      bmi->biSizeImage = static_cast<DWORD>(pixel_bytes);

                      BYTE* pixels = dst + sizeof(BITMAPINFOHEADER);
                      const BYTE* src_base = static_cast<const BYTE*>(data.Scan0);
                      for (UINT y = 0; y < height; ++y) {
                        const BYTE* src_row =
                            src_base +
                            static_cast<ptrdiff_t>(y) * data.Stride;
                        BYTE* dst_row =
                            pixels +
                            static_cast<SIZE_T>(height - 1 - y) * row_bytes;
                        memcpy(dst_row, src_row, row_bytes);
                      }
                      GlobalUnlock(hmem);

                      if (OpenClipboard(this->GetHandle())) {
                        EmptyClipboard();
                        if (SetClipboardData(CF_DIB, hmem) != nullptr) {
                          ok = true;
                          hmem = nullptr;  // clipboard now owns memory
                          last_clip_image_seq_ = GetClipboardSequenceNumber();
                          last_clip_image_path_.clear();
                        }
                        CloseClipboard();
                      }
                    }
                    if (hmem) GlobalFree(hmem);
                  }
                  bmp->UnlockBits(&data);
                }
              }
            }
          }
        }
      }
      result->Success(flutter::EncodableValue(ok));
    } else {
      result->NotImplemented();
    }
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    window_channel_ = nullptr;
    startup_channel_ = nullptr;
    update_channel_ = nullptr;
    settings_channel_ = nullptr;
    media_channel_ = nullptr;
    flutter_controller_ = nullptr;
  }
  if (gdiplus_token_ != 0) {
    Gdiplus::GdiplusShutdown(gdiplus_token_);
    gdiplus_token_ = 0;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  static const UINT WM_SYNCTASK_RESTORE =
      ::RegisterWindowMessageW(L"SyncTask_Restore_Window_Normal");
  if (message == WM_SYNCTASK_RESTORE) {
    SetWindowMode("normal");
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    BringWindowToTop(hwnd);
    return 0;
  }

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
      if (close_to_bubble_) {
        SetWindowMode("bubble");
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
