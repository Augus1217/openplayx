#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include <apmf/ptr.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IConnectionListener.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IIMClient.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IIMService.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IInputUiListener.h>

#include "standard_codec.h"
#include "vega_window.h"

namespace openplayx {

// The system's on-screen keyboard for Flutter's text fields. The text and what
// an edit does to it belong to lib/platform/vega/vega_text_input.dart; this
// passes both on. Typed text must never reach the log.
//
// Everything runs on the platform thread, except OnBack.
class Keyboard {
 public:
  static constexpr char kChannel[] = "openplayx/vega_keyboard";

  struct Host {
    std::function<void(const std::string& method, const Value& arguments)>
        invoke;
    // Runs a function on the platform thread; callable from any thread.
    std::function<void(std::function<void()>)> post;
    // The keyboard is gone; the app's window takes the keys again.
    std::function<void()> closed;
  };

  explicit Keyboard(Host host);
  ~Keyboard();

  // Returns the encoded answer; empty means "not implemented".
  std::vector<uint8_t> OnMethodCall(const uint8_t* message, size_t size);

  // Back closes an open keyboard instead of the page. Any thread.
  bool OnBack(KeyAction action);

  // The service serves only the app in the foreground.
  void Disconnect();

  struct Shared;

 private:
  void Open();
  void Close();
  void Release();
  bool IsOpen();
  void SendMirror();

  std::shared_ptr<Shared> shared_;
  Value editor_;  // the arguments of the last "open"
  bool connecting_ = false;
  bool connected_ = false;
  apmf::Ptr<apmf::iface::com::amazon::kepler::intl::input_method::IIMService>
      service_;
  // The service may keep no reference to these.
  apmf::Ptr<
      apmf::iface::com::amazon::kepler::intl::input_method::IConnectionListener>
      connection_listener_;
  apmf::Ptr<
      apmf::iface::com::amazon::kepler::intl::input_method::IInputUiListener>
      ui_listener_;
  apmf::Ptr<apmf::iface::com::amazon::kepler::intl::input_method::IIMClient>
      client_;
};

}  // namespace openplayx
