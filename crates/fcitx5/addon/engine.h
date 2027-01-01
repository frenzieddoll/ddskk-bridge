#ifndef DDSKK_ENGINE_H
#define DDSKK_ENGINE_H

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include <fcitx-utils/event.h>
#include <fcitx-utils/trackableobject.h>
#include <fcitx/action.h>
#include <fcitx/addonfactory.h>
#include <fcitx/addonmanager.h>
#include <fcitx/inputcontext.h>
#include <fcitx/inputmethodengine.h>
#include <fcitx/instance.h>
#include <fcitx/menu.h>

#include "ddskk_bridge.h"

/// Passes fcitx5's events to the Rust side and shows what it says.
class DdskkEngine : public fcitx::InputMethodEngineV2 {
public:
    explicit DdskkEngine(fcitx::Instance *instance);

    void activate(const fcitx::InputMethodEntry &entry,
                  fcitx::InputContextEvent &event) override;
    void deactivate(const fcitx::InputMethodEntry &entry,
                    fcitx::InputContextEvent &event) override;
    void reset(const fcitx::InputMethodEntry &entry,
               fcitx::InputContextEvent &event) override;
    void keyEvent(const fcitx::InputMethodEntry &entry,
                  fcitx::KeyEvent &event) override;
    std::string subModeLabelImpl(const fcitx::InputMethodEntry &entry,
                                 fcitx::InputContext &ic) override;

    /// Choose candidate `index` with the mouse.
    void select(fcitx::InputContext *ic, size_t index);

private:
    FCITX_ADDON_DEPENDENCY_LOADER(clipboard, instance_->addonManager());

    void makeMenu();
    static const char *readClipboard(void *engine);
    void focus(fcitx::InputContext *ic);
    void leave();
    /// Commit the texts and show the view in the focused input context.
    void render();
    /// Have the timer call the Rust side when it asked for it.
    void schedule();

    struct Free {
        void operator()(DdskkSession *session) const { ddskk_free(session); }
    };

    fcitx::Instance *instance_;
    /// What readClipboard returned last.
    std::string clipboard_;
    std::unique_ptr<DdskkSession, Free> session_;
    /// The input context that has the focus.
    fcitx::TrackableObjectReference<fcitx::InputContext> ic_;
    std::string mode_ = "A";
    /// The settings have colors for keys and prompts.
    bool key_colors_ = false;
    std::unique_ptr<fcitx::EventSourceTime> timer_;
    std::vector<std::unique_ptr<fcitx::SimpleAction>> items_;
    fcitx::Menu menu_;
    fcitx::SimpleAction action_;
};

class DdskkEngineFactory : public fcitx::AddonFactory {
public:
    fcitx::AddonInstance *create(fcitx::AddonManager *manager) override {
        return new DdskkEngine(manager->instance());
    }
};

#endif
