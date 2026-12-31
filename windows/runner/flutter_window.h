#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <optional>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void SetFullscreen(bool fullscreen);
  void NotifyFullscreen();
  void EnterFullscreen();
  void CoverMonitor(const RECT& bounds);
  void RestoreWindowPlacement();
  // Turns this window into a small one above all others, and back into what it
  // was: its place, size, maximized or full screen, and whether it was on top.
  bool EnterPictureInPicture(double aspect_ratio);
  void ExitPictureInPicture();
  void NotifyPictureInPicture();
  // Gives the Flutter view the size of the window.
  void FitView();
  void ApplyFrameTheme();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> chrome_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      fullscreen_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> pip_channel_;
  // Follows the App's theme, not the system's, once the App reports it.
  std::optional<bool> frame_dark_;
  bool maximized_ = false;
  bool fullscreen_ = false;
  // The window in full screen, also while picture in picture replaces it.
  RECT fullscreen_bounds_ = {0, 0, 0, 0};
  bool pip_ = false;
  bool pip_from_fullscreen_ = false;
  bool changing_placement_ = false;
  // The window outside full screen and picture in picture.
  LONG_PTR windowed_style_ = 0;
  bool windowed_topmost_ = false;
  WINDOWPLACEMENT windowed_placement_ = {sizeof(WINDOWPLACEMENT)};
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
