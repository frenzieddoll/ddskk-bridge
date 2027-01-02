#include "engine.h"

#include <cstdlib>
#include <ctime>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>

#include <fcitx-utils/capabilityflags.h>
#include <fcitx-utils/key.h>
#include <fcitx-utils/utf8.h>
#include <fcitx/candidatelist.h>
#include <fcitx/event.h>
#include <fcitx/inputpanel.h>
#include <fcitx/statusarea.h>
#include <fcitx/text.h>
#include <fcitx/userinterface.h>
#include <fcitx/userinterfacemanager.h>

#include <clipboard_public.h>

#include "panel.h"

using namespace fcitx;

namespace {

class Candidate : public CandidateWord {
public:
    Candidate(DdskkEngine *engine, size_t index, std::string text)
        : CandidateWord(Text(std::move(text))), engine_(engine),
          index_(index) {}

    void select(InputContext *ic) const override {
        engine_->select(ic, index_);
    }

private:
    DdskkEngine *engine_;
    size_t index_;
};

const char *launcher() {
    const char *path = std::getenv("DDSKK_BRIDGE_SERVER");
    return path && *path ? path : DDSKK_BRIDGE_LAUNCHER;
}

/// `text` with the caret at byte `cursor`.
Text line(const char *text, size_t cursor) {
    Text result(text);
    result.setCursor(static_cast<int>(cursor));
    return result;
}

/// Move the caret of the application back by `count` characters.
void back(InputContext *ic, size_t count) {
    // With the key code (evdev's and 8), which Wayland needs.
    const Key left(FcitxKey_Left, KeyStates(), 113);
    for (size_t i = 0; i < count; i++) {
        ic->forwardKey(left, false);
        ic->forwardKey(left, true);
    }
}

/// The preedit in the application. What is not DontCommit is committed when
/// the focus is lost: ending the composition then does not reach the
/// application any more (KWin), and Chromium commits what it shows, ▽ and all,
/// if nothing else was committed.
Text composition(const std::string &text, size_t cursor) {
    size_t mark = 0;
    for (const std::string_view m : {"▽", "▼"}) {
        if (text.starts_with(m)) {
            mark = m.size();
        }
    }
    Text result;
    if (mark > 0) {
        result.append(text.substr(0, mark),
                      TextFormatFlags({TextFormatFlag::Underline,
                                       TextFormatFlag::DontCommit}));
    }
    if (mark < text.size()) {
        result.append(text.substr(mark), TextFormatFlag::Underline);
    }
    result.setCursor(static_cast<int>(cursor));
    return result;
}

} // namespace

DdskkEngine::DdskkEngine(Instance *instance)
    : instance_(instance), session_(ddskk_new(launcher())) {
    if (!session_) {
        throw std::runtime_error("ddskk-bridge: cannot make a session");
    }
    ddskk_set_clipboard(session_.get(), &DdskkEngine::readClipboard, this);
    makeMenu();
}

/// The same items as on Windows (crates/windows-tsf/src/tip/langbar.rs).
void DdskkEngine::makeMenu() {
    static constexpr std::pair<const char *, const char *> ITEMS[] = {
        {"restart", "Emacs を再起動（設定を読み直す）"},
        {"open-settings", "設定ファイルを開く（init.el）"},
        {"open-folder", "設定フォルダを開く"},
        {"merge", "個人辞書を取り込む…"},
        {"open-log", "ログを開く"},
        {"version", "バージョン情報"},
    };
    auto &ui = instance_->userInterfaceManager();
    for (const auto &[command, label] : ITEMS) {
        auto item = std::make_unique<SimpleAction>();
        item->setShortText(label);
        item->connect<SimpleAction::Activated>(
            [this, command](InputContext * /*ic*/) {
                ddskk_menu(session_.get(), command);
                render();
            });
        ui.registerAction(std::string("ddskk-bridge-") + command, item.get());
        menu_.addAction(item.get());
        items_.push_back(std::move(item));
    }
    action_.setShortText("DDSKK Bridge");
    action_.setIcon("ddskk-bridge");
    action_.setMenu(&menu_);
    ui.registerAction("ddskk-bridge", &action_);
}

const char *DdskkEngine::readClipboard(void *engine) {
    auto *self = static_cast<DdskkEngine *>(engine);
    self->clipboard_.clear();
    auto *ic = self->ic_.get();
    try {
        if (auto *clipboard = self->clipboard(); clipboard && ic) {
            self->clipboard_ = clipboard->call<IClipboard::clipboard>(ic);
        }
    } catch (...) {
        // Not into Rust.
    }
    return self->clipboard_.c_str();
}

void DdskkEngine::activate(const InputMethodEntry & /*entry*/,
                           InputContextEvent &event) {
    auto *ic = event.inputContext();
    ic->statusArea().addAction(StatusGroup::InputMethod, &action_);
    focus(ic);
}

void DdskkEngine::deactivate(const InputMethodEntry & /*entry*/,
                             InputContextEvent &event) {
    // Another input context may have been activated first.
    if (ic_.get() == event.inputContext()) {
        leave();
    }
}

void DdskkEngine::reset(const InputMethodEntry & /*entry*/,
                        InputContextEvent &event) {
    if (ic_.get() == event.inputContext()) {
        ddskk_reset(session_.get());
        render();
    }
}

void DdskkEngine::keyEvent(const InputMethodEntry & /*entry*/,
                           KeyEvent &event) {
    focus(event.inputContext());
    const Key key = event.rawKey();
    const uint32_t result = ddskk_key(
        session_.get(), static_cast<uint32_t>(key.sym()),
        Key::keySymToUnicode(key.sym()),
        static_cast<uint32_t>(key.states()), event.isRelease());
    // A text comes before a key given back to the application.
    if (result & DDSKK_CHANGED) {
        render();
    } else {
        schedule();
    }
    if (result & DDSKK_TAKEN) {
        event.filterAndAccept();
    }
}

std::string DdskkEngine::subModeLabelImpl(const InputMethodEntry & /*entry*/,
                                          InputContext & /*ic*/) {
    return mode_;
}

void DdskkEngine::select(InputContext *ic, size_t index) {
    if (ic_.get() == ic) {
        ddskk_select(session_.get(), index);
        render();
    }
}

void DdskkEngine::focus(InputContext *ic) {
    if (ic_.get() == ic) {
        return;
    }
    leave();
    ic_ = ic->watch();
    ddskk_focus_in(session_.get(), ic->program().c_str());
    render();
}

void DdskkEngine::leave() {
    ddskk_focus_out(session_.get());
    render();
    ic_.unwatch();
}

void DdskkEngine::render() {
    schedule();
    DdskkPanel look;
    if (ddskk_take_panel(session_.get(), &look)) {
        key_colors_ = look.key_foreground || look.key_background;
        applyPanel(instance_, look);
    }
    auto *ic = ic_.get();
    if (!ic) {
        return;
    }
    DdskkCommit commit;
    while (ddskk_take_commit(session_.get(), &commit)) {
        if (commit.cursor >= 0 && ic->capabilityFlags().test(
                                      CapabilityFlag::CommitStringWithCursor)) {
            ic->commitStringWithCursor(commit.text,
                                       static_cast<size_t>(commit.cursor));
        } else {
            ic->commitString(commit.text);
            if (commit.cursor >= 0) {
                // Most applications: the protocols of Wayland and XIM
                // have no place for the cursor, and the modules for GTK and
                // Qt do not say that they take it. So press the key, as on
                // Windows where TSF does not reach.
                // No preedit may be left then: GTK 3 would commit it, a
                // second time, when it sees the key.
                ic->inputPanel().setClientPreedit(Text());
                ic->updatePreedit();
                back(ic, utf8::length(std::string_view(commit.text)) -
                             static_cast<size_t>(commit.cursor));
            }
        }
    }

    DdskkView view;
    if (!ddskk_view(session_.get(), &view)) {
        return;
    }
    auto &panel = ic->inputPanel();
    panel.reset();
    const bool inline_preedit =
        ic->capabilityFlags().test(CapabilityFlag::Preedit);
    Text above;
    if (view.preedit) {
        if (inline_preedit) {
            panel.setClientPreedit(
                composition(view.preedit, view.preedit_cursor));
        } else if (view.prompt) {
            above.append(std::string(view.preedit) + "  ");
        } else {
            panel.setPreedit(line(view.preedit, view.preedit_cursor));
        }
    }
    if (view.prompt) {
        // fcitx5 draws a caret only in the preedit.
        above.append(view.prompt, key_colors_ ? TextFormatFlag::HighLight
                                              : TextFormatFlag::NoFlag);
        panel.setPreedit(line(view.input, view.input_cursor));
    }
    if (!above.empty()) {
        panel.setAuxUp(above);
    }

    std::vector<std::string> below;
    const auto add = [&below](const std::string &text) {
        std::istringstream lines(text);
        for (std::string line; std::getline(lines, line);) {
            below.push_back(line);
        }
    };
    if (view.help) {
        add(view.help);
    }
    if (view.message) {
        add(view.message);
    }
    if (view.candidates > 0 && (view.rest > 0 || view.more)) {
        add("[残り " + std::to_string(view.rest) + (view.more ? "+" : "") +
            "]");
    }
    // fcitx5 gives the text below the height of one line. More lines go
    // into the list, where each has its own.
    const bool in_list = below.size() > 1;
    if (view.candidates > 0 || in_list) {
        auto list = std::make_unique<CommonCandidateList>();
        list->setPageSize(static_cast<int>(
            view.candidates + (in_list ? below.size() : 0)));
        std::vector<std::string> labels;
        for (size_t i = 0; i < view.candidates; i++) {
            labels.push_back(std::string(view.candidate_keys[i]) + " ");
            list->append<Candidate>(this, i, view.candidate_items[i]);
        }
        if (in_list) {
            for (const auto &text : below) {
                labels.emplace_back();
                list->append<DisplayOnlyCandidateWord>(Text(text));
            }
            list->setLayoutHint(CandidateLayoutHint::Vertical);
        }
        list->setLabels(labels);
        panel.setCandidateList(std::move(list));
    }
    if (below.size() == 1) {
        panel.setAuxDown(Text(below.front()));
    }

    const bool mode_changed = mode_ != view.mode;
    mode_ = view.mode;
    ic->updatePreedit();
    ic->updateUserInterface(UserInterfaceComponent::InputPanel);
    if (mode_changed) {
        ic->updateUserInterface(UserInterfaceComponent::StatusArea);
    }
}

void DdskkEngine::schedule() {
    const int64_t wait = ddskk_next_tick_ms(session_.get());
    if (wait < 0) {
        timer_.reset();
        return;
    }
    const uint64_t due =
        now(CLOCK_MONOTONIC) + static_cast<uint64_t>(wait) * 1000;
    if (timer_) {
        timer_->setTime(due);
        timer_->setOneShot();
        return;
    }
    timer_ = instance_->eventLoop().addTimeEvent(
        CLOCK_MONOTONIC, due, 0, [this](EventSourceTime *, uint64_t) {
            // Not render() alone: it would show the same again every time.
            if (ddskk_tick(session_.get()) & DDSKK_CHANGED) {
                render();
            } else {
                schedule();
            }
            return true;
        });
}

FCITX_ADDON_FACTORY_V2(ddskkbridge, DdskkEngineFactory);
