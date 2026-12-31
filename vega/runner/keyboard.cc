#include "keyboard.h"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <sstream>
#include <thread>
#include <utility>

#include <apmf/apmf_base.h>
#include <apmf/array.h>
#include <apmf/data_object.h>
#include <apmf/process.h>
#include <apmf/string_view.h>
#include <apmf/iface/com/amazon/apmf/Locale.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/AutoCapMode.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/Capability.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/EditorInfo.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IAttributedText.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/IIMModule.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/ITextStyleSpan.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputAction.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputFieldId.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputFlag.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputType.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputUiMode.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/InputUiStatus.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/Rect.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/SurroundingText.h>
#include <apmf/iface/com/amazon/kepler/intl/input_method/Theme.h>

#include "log.h"

namespace openplayx {

namespace ki = apmf::iface::com::amazon::kepler::intl::input_method;

namespace {

std::string ToString(apmf::StringView text) {
  return std::string(text.data(), text.size());
}

const std::string& Text(const Value& value) {
  static const std::string empty;
  auto const* const text = std::get_if<std::string>(&value.data);
  return text ? *text : empty;
}

// Moves a cut inside a UTF-8 character to its start.
size_t CharacterStart(const std::string& text, size_t at) {
  while (at > 0 && at < text.size() &&
         (static_cast<unsigned char>(text[at]) & 0xc0) == 0x80) {
    --at;
  }
  return at;
}

}  // namespace

// What the keyboard's own threads use. It outlives the Keyboard as long as the
// service holds a callback.
struct Keyboard::Shared {
  Host host;
  std::thread::id const platform_thread = std::this_thread::get_id();

  std::mutex mutex;  // guards the members below; not held during calls
  std::condition_variable answered;
  bool alive = true;
  bool open = false;   // asked for and not closed since
  bool shown = false;  // the service reported it on the screen
  bool taking_back = false;
  int64_t session = 0;
  int64_t edits = 0;     // sent to Dart
  int64_t answers = 0;   // the last one Dart applied
  std::string text;
  int64_t start = 0;
  int64_t end = 0;

  void Post(std::function<void()> run) {
    std::lock_guard<std::mutex> lock(mutex);
    if (alive) host.post(std::move(run));
  }

  // Passes an edit on to Dart, in the order they come.
  void Edit(const char* method, Value::Map arguments) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!alive || !open) return;
    arguments["edit"] = Value(++edits);
    arguments["session"] = Value(session);
    host.post([this, method, arguments = Value(std::move(arguments))] {
      host.invoke(method, arguments);
    });
  }

  // Platform thread. Tells Dart once that the keyboard is gone.
  void Closed() {
    int64_t closed;
    {
      std::lock_guard<std::mutex> lock(mutex);
      if (!open) return;
      open = shown = false;
      closed = session;
    }
    answered.notify_all();
    host.invoke("closed", Value(Value::Map{{"session", Value(closed)}}));
    host.closed();
  }
};

namespace {

using SharedPtr = std::shared_ptr<Keyboard::Shared>;

struct Client : apmf::ApmfBase<Client, ki::IIMClient> {
  explicit Client(SharedPtr shared) : shared_(std::move(shared)) {}

  void setComposingText(apmf::StringView const text) {
    shared_->Edit("compose", {{"text", Value(ToString(text))}});
  }
  void setAttributedComposingText(
      apmf::View<ki::IAttributedText> const text) {
    shared_->Edit("compose", {{"text", Value(ToString(text->text()))}});
  }
  void commitText(apmf::StringView const text) {
    shared_->Edit("commit", {{"text", Value(ToString(text))}});
  }
  void setComposingRegion(int32_t const before, int32_t const after) {
    shared_->Edit("composeRegion", {{"before", Value(int64_t{before})},
                                    {"after", Value(int64_t{after})}});
  }
  void finishComposingText() { shared_->Edit("finishComposing", {}); }
  void deleteSurroundingText(int32_t const before, int32_t const after) {
    shared_->Edit("delete", {{"before", Value(int64_t{before})},
                             {"after", Value(int64_t{after})}});
  }
  void setSelection(int32_t const start, int32_t const end) {
    shared_->Edit("select", {{"start", Value(int64_t{start})},
                             {"end", Value(int64_t{end})}});
  }

  apmf::Ptr<ki::SurroundingText> getSurroundingText(int32_t const max_before,
                                                    int32_t const max_after) {
    std::string text;
    int64_t start, end;
    {
      std::unique_lock<std::mutex> lock(shared_->mutex);
      // The keyboard may ask right after an edit that Dart has yet to apply.
      if (std::this_thread::get_id() != shared_->platform_thread) {
        shared_->answered.wait_for(
            lock, std::chrono::milliseconds(200),
            [this] {
              return !shared_->open || shared_->answers >= shared_->edits;
            });
      }
      text = shared_->text;
      start = shared_->start;
      end = shared_->end;
    }
    size_t from = 0;
    if (start > max_before) {
      from = static_cast<size_t>(start - std::max(max_before, 0));
      // Forward, to stay within the limit.
      while (CharacterStart(text, from) != from) ++from;
    }
    size_t const to = CharacterStart(
        text, std::min(text.size(),
                       static_cast<size_t>(end + std::max(max_after, 0))));
    return apmf::MakeBuilderFor<ki::SurroundingText>()
        ->text(text.substr(from, to - from))
        ->bytesSelStart(static_cast<int32_t>(start - from))
        ->bytesSelEnd(static_cast<int32_t>(end - from))
        ->build()
        .QueryInterface<ki::SurroundingText>();
  }

  void performEditorAction(ki::InputAction const action) {
    int64_t const code = action.value;
    std::lock_guard<std::mutex> lock(shared_->mutex);
    if (!shared_->alive || !shared_->open) return;
    shared_->host.post([shared = shared_, code, session = shared_->session] {
      shared->host.invoke("action",
                          Value(Value::Map{{"action", Value(code)},
                                           {"session", Value(session)}}));
    });
  }

  SharedPtr shared_;
};

struct ConnectionListener
    : apmf::ApmfBase<ConnectionListener, ki::IConnectionListener> {
  explicit ConnectionListener(std::function<void(bool)> changed)
      : changed_(std::move(changed)) {}
  void onConnected() { changed_(true); }
  void onDisconnected() { changed_(false); }
  void onError(apmf::StringView const message) {
    OPX_ERROR << "Keyboard service: " << ToString(message);
    changed_(false);
  }
  std::function<void(bool)> changed_;
};

struct UiListener : apmf::ApmfBase<UiListener, ki::IInputUiListener> {
  explicit UiListener(SharedPtr shared) : shared_(std::move(shared)) {}
  void onInputUiChanged(apmf::View<ki::EditorInfo> const,
                        apmf::View<ki::InputUiStatus> const status) {
    bool const visible = status->visible();
    std::lock_guard<std::mutex> lock(shared_->mutex);
    if (!shared_->alive || !shared_->open) return;
    if (visible) {
      shared_->shown = true;
    } else if (shared_->shown) {
      // Hidden by the user, unless another field has opened it since. Not
      // shown yet is no reason to give up.
      shared_->shown = false;
      shared_->host.post([shared = shared_, session = shared_->session] {
        {
          std::lock_guard<std::mutex> lock(shared->mutex);
          if (shared->session != session) return;
        }
        shared->Closed();
      });
    }
  }
  SharedPtr shared_;
};

}  // namespace

Keyboard::Keyboard(Host host) : shared_(std::make_shared<Shared>()) {
  shared_->host = std::move(host);
}

Keyboard::~Keyboard() {
  {
    std::lock_guard<std::mutex> lock(shared_->mutex);
    shared_->alive = false;
  }
  Release();
}

std::vector<uint8_t> Keyboard::OnMethodCall(const uint8_t* message,
                                            size_t size) {
  try {
    auto const [method, arguments] = DecodeMethodCall(message, size);
    if (method == "close") {
      Close();
      return EncodeSuccess({});
    }
    if (method != "open" && method != "state") return {};
    {
      std::lock_guard<std::mutex> lock(shared_->mutex);
      shared_->text = Text(arguments["text"]);
      int64_t const length = static_cast<int64_t>(shared_->text.size());
      shared_->start =
          std::clamp<int64_t>(arguments["start"].Integer(), 0, length);
      shared_->end = std::clamp<int64_t>(arguments["end"].Integer(),
                                         shared_->start, length);
      if (method == "open") {
        shared_->session = arguments["session"].Integer();
        shared_->open = true;
      } else if (std::holds_alternative<int64_t>(arguments["edit"].data)) {
        shared_->answers = arguments["edit"].Integer();
      }
    }
    shared_->answered.notify_all();
    if (method == "open") {
      editor_ = arguments;
      Open();
    } else if (connected_ && IsOpen()) {
      if (arguments["changedByField"].Bool()) {
        service_->setSurroundingText(
            apmf::MakeBuilderFor<ki::SurroundingText>()
                ->text(shared_->text)
                ->bytesSelStart(static_cast<int32_t>(shared_->start))
                ->bytesSelEnd(static_cast<int32_t>(shared_->end))
                ->build()
                .QueryInterface<ki::SurroundingText>());
        service_->updateSelection(static_cast<int32_t>(shared_->start),
                                  static_cast<int32_t>(shared_->end));
      }
      SendMirror();
    }
    return EncodeSuccess({});
  } catch (std::exception const& e) {
    OPX_ERROR << "Keyboard: " << e.what();
    shared_->Closed();
    return EncodeSuccess({});
  }
}

void Keyboard::Open() {
  if (!service_) {
    service_ = apmf::GetProcessObject()
                   ->getComponent("/com.amazon.kepler.intl.input_method")
                   .QueryInterface<ki::IIMModule>()
                   ->getIMService();
    client_ = apmf::Ptr<Client>::Make(shared_);
    ui_listener_ = apmf::Ptr<UiListener>::Make(shared_);
    connection_listener_ = apmf::Ptr<ConnectionListener>::Make(
        [this, shared = shared_](bool connected) {
          // Posted work runs only while this Keyboard exists.
          shared->Post([this, connected] {
            connecting_ = false;
            connected_ = connected;
            if (!connected) {
              shared_->Closed();
            } else {
              try {
                // The service refuses listeners before it is connected.
                service_->addInputUiListener(ui_listener_);
                if (IsOpen()) Open();
              } catch (std::exception const& e) {
                OPX_ERROR << "Keyboard: " << e.what();
                shared_->Closed();
              }
            }
          });
        });
  }
  if (!connected_) {
    if (!connecting_) {
      connecting_ = true;
      service_->connect(connection_listener_, nullptr);
    }
    return;
  }

  apmf::Array<ki::InputFlag> flags;
  std::istringstream names(Text(editor_["flags"]));
  for (std::string name; std::getline(names, name, ',');) {
    flags.push_back(ki::InputFlag{name});
  }
  apmf::Array<ki::Capability> capabilities;
  capabilities.push_back(ki::Capability::COMMIT);
  capabilities.push_back(ki::Capability::COMPOSING);
  capabilities.push_back(ki::Capability::CONTEXTUAL);
  capabilities.push_back(ki::Capability::SELECTION);
  capabilities.push_back(ki::Capability::PERFORM_ACTIONS);
  service_->open(
      client_,
      apmf::MakeBuilderFor<ki::EditorInfo>()
          ->fieldId(ki::InputFieldId{
              static_cast<int16_t>(editor_["session"].Integer() & 0x7fff),
              "text"})
          ->preferredTheme(ki::Theme::SYSTEM_DEFAULT)
          ->inputType(ki::InputType{Text(editor_["type"])})
          ->inputFlags(flags)
          ->inputAction(ki::InputAction{
              static_cast<int32_t>(editor_["action"].Integer())})
          ->autoCapMode(ki::AutoCapMode{Text(editor_["capitals"])})
          ->inputUiMode(ki::InputUiMode::DEFAULT)
          ->inputUiRegion(ki::Rect{})
          ->capabilities(capabilities)
          ->preferredLanguages({})
          ->hintText("")
          ->auxOptions("")
          ->build()
          .QueryInterface<ki::EditorInfo>());
  SendMirror();
}

// A keyboard that covers the page shows the text itself.
void Keyboard::SendMirror() {
  service_->setMirroringText(apmf::MakeBuilderFor<ki::IAttributedText>()
                                 ->text(shared_->text)
                                 ->spans({})
                                 ->build()
                                 .QueryInterface<ki::IAttributedText>(),
                             static_cast<int32_t>(shared_->start),
                             static_cast<int32_t>(shared_->end), 0);
}

bool Keyboard::IsOpen() {
  std::lock_guard<std::mutex> lock(shared_->mutex);
  return shared_->open;
}

void Keyboard::Close() {
  if (service_ && connected_) {
    try {
      service_->close();
    } catch (std::exception const& e) {
      OPX_ERROR << "Keyboard: " << e.what();
    }
  }
  shared_->Closed();
}

bool Keyboard::OnBack(KeyAction action) {
  std::lock_guard<std::mutex> lock(shared_->mutex);
  if (action == KeyAction::kDown) {
    shared_->taking_back = shared_->alive && shared_->open;
    if (shared_->taking_back) shared_->host.post([this] { Close(); });
  }
  bool const taken = shared_->taking_back;
  if (action == KeyAction::kUp) shared_->taking_back = false;
  return taken;
}

void Keyboard::Disconnect() {
  Close();
  Release();
}

// Tells Dart nothing: also runs while this is being destroyed.
void Keyboard::Release() {
  if (!service_) return;
  try {
    // Connecting again adds the listener again.
    if (connected_) service_->removeInputUiListener(ui_listener_);
    if (connected_ || connecting_) service_->disconnect();
  } catch (std::exception const& e) {
    OPX_ERROR << "Keyboard: " << e.what();
  }
  connected_ = connecting_ = false;
}

}  // namespace openplayx
