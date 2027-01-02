// Types the cases of tests/fixtures/e2e-cases.txt into a real fcitx5 with
// the addon, a real Emacs and DDSKK, and compares what an application and
// the input panel show. No desktop needed: fcitx5's test frontend stands
// in for the application. Run by tests/run-fcitx5-test.sh.
//
// Unlike ddskk-cli, which starts an Emacs for each case, all cases go to
// one Emacs, each in an input context of its own.
//
// With --script it types the files the TSF test has besides (crates/
// tsf-harness), the same way: <kill-emacs> and <restart-emacs> between
// keys, other settings (--reset: the keys back to ASCII input) and
// password fields (--password). --features FILE is features-cases.txt, with
// settings and dictionaries of its own, and a new Emacs, for each case.

#include <algorithm>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

#include <fcitx-config/rawconfig.h>
#include <fcitx-utils/event.h>
#include <fcitx-utils/key.h>
#include <fcitx-utils/log.h>
#include <fcitx-utils/utf8.h>
#include <fcitx/action.h>
#include <fcitx/addonmanager.h>
#include <fcitx/candidatelist.h>
#include <fcitx/inputcontextmanager.h>
#include <fcitx/inputmethodgroup.h>
#include <fcitx/inputmethodmanager.h>
#include <fcitx/inputpanel.h>
#include <fcitx/instance.h>
#include <fcitx/userinterfacemanager.h>
#include <clipboard_public.h>
#include <testfrontend_public.h>

using namespace fcitx;
using Clock = std::chrono::steady_clock;

namespace {

constexpr char IM[] = "ddskkbridge";
constexpr auto START_LIMIT = std::chrono::seconds(60);

double ms(Clock::duration d) {
    return std::chrono::duration<double, std::milli>(d).count();
}

/// Emacs-like notation, as ddskk-cli reads it.
std::vector<Key> parseKeys(const std::string &notation) {
    static const std::map<std::string, KeySym> names = {
        {"SPC", FcitxKey_space},         {"RET", FcitxKey_Return},
        {"DEL", FcitxKey_BackSpace},     {"TAB", FcitxKey_Tab},
        {"ESC", FcitxKey_Escape},        {"<escape>", FcitxKey_Escape},
        {"<left>", FcitxKey_Left},       {"<right>", FcitxKey_Right},
        {"<up>", FcitxKey_Up},           {"<down>", FcitxKey_Down},
        {"<home>", FcitxKey_Home},       {"<end>", FcitxKey_End},
        {"<delete>", FcitxKey_Delete},   {"<henkan>", FcitxKey_Henkan},
        {"<muhenkan>", FcitxKey_Muhenkan}, {"<f13>", FcitxKey_F13},
        {"BS", FcitxKey_BackSpace},      {"<backspace>", FcitxKey_BackSpace},
    };
    std::vector<Key> keys;
    std::istringstream words(notation);
    for (std::string word; words >> word;) {
        KeyStates states;
        if (word.size() > 2 && word.starts_with("C-")) {
            states = KeyState::Ctrl;
            word = word.substr(2);
        } else if (word.size() > 2 && word.starts_with("S-")) {
            states = KeyState::Shift;
            word = word.substr(2);
        }
        if (const auto it = names.find(word); it != names.end()) {
            keys.emplace_back(it->second, states);
            continue;
        }
        for (const char c : word) {
            auto with = states;
            if (c >= 'A' && c <= 'Z') {
                with |= KeyState::Shift;
            }
            keys.emplace_back(
                Key::keySymFromUnicode(static_cast<unsigned char>(c)), with);
        }
    }
    return keys;
}

/// As Rust's {:?} writes it.
std::string quote(const std::string &text) {
    std::string out = "\"";
    for (const char c : text) {
        if (c == '\n') {
            out += "\\n";
        } else if (c == '\t') {
            out += "\\t";
        } else {
            if (c == '"' || c == '\\') {
                out += '\\';
            }
            out += c;
        }
    }
    return out + "\"";
}

struct Options {
    bool script = false;
    bool password = false;
    bool features = false;
    /// With --features, only every `shards`th case, from `shard` on.
    size_t shard = 0;
    size_t shards = 1;
    std::string reset = "C-j C-l"; // as in examples/user-init.el
    std::vector<std::string> files;
};

class Test {
public:
    Test(Instance &instance, Options options)
        : instance_(instance), options_(std::move(options)) {
        commit_ = instance_.watchEvent(
            EventType::InputContextCommitString, EventWatcherPhase::PostInputMethod,
            [this](Event &event) {
                insert(static_cast<CommitStringEvent &>(event).text());
            });
        commitWithCursor_ = instance_.watchEvent(
            EventType::InputContextCommitStringWithCursor,
            EventWatcherPhase::PostInputMethod, [this](Event &event) {
                auto &e = static_cast<CommitStringWithCursorEvent &>(event);
                insert(e.text());
                after_ += e.text().size() -
                          utf8::ncharByteLength(e.text().begin(), e.cursor());
            });
        forward_ = instance_.watchEvent(
            EventType::InputContextForwardKey, EventWatcherPhase::PostInputMethod,
            [this](Event &event) {
                auto &e = static_cast<ForwardKeyEvent &>(event);
                if (!e.isRelease() && e.rawKey().check(FcitxKey_Left)) {
                    size_t at = text_.size() - after_;
                    while (at > 0 && (text_[--at] & 0xc0) == 0x80) {
                    }
                    after_ = text_.size() - at;
                }
            });
        step_ = instance_.eventLoop().addTimeEvent(
            // An accuracy of 0 would be sd-event's default, 250 ms.
            CLOCK_MONOTONIC, now(CLOCK_MONOTONIC), 1,
            [this](EventSourceTime *timer, uint64_t) {
                if (options_.script ? script() : run()) {
                    timer->setNextInterval(10000);
                    timer->setOneShot();
                } else {
                    instance_.exit();
                }
                return true;
            });
    }

    int failures() const { return failures_; }

private:
    void setUp() {
        auto group = instance_.inputMethodManager().currentGroup();
        group.inputMethodList().clear();
        group.inputMethodList().emplace_back(IM);
        group.setDefaultInputMethod(IM);
        instance_.inputMethodManager().setGroup(group);
        frontend_ = instance_.addonManager().addon("testfrontend", true);
        enter();
    }

    /// One key or the like of the files with --script. Unlike `typeCases` it
    /// returns to fcitx5 after each, which Emacs starting and what
    /// shows up late (annotations) need. Returns whether to be called again.
    bool script() {
        if (!started_) {
            setUp();
            if (options_.features) {
                readFeatures();
            } else {
                readSteps();
            }
            // Starts Emacs, whatever key the settings have for it.
            started_ = Clock::now();
            press(Key(FcitxKey_j, KeyState::Ctrl));
            check("C-j starts Emacs",
                  below().find("起動しています") != std::string::npos);
            return true;
        }
        // The user waits for Emacs too: keys typed meanwhile go to the
        // application. The message goes away before a slow Emacs is there.
        if (below().find("起動しています") != std::string::npos) {
            starting_ = true;
        }
        if (starting_ && std::filesystem::exists(discovery()) &&
            below().find("起動しています") == std::string::npos) {
            starting_ = false;
            // The addon looks for the file every now and then.
            settled_ = Clock::now() + std::chrono::milliseconds(300);
        }
        if (starting_ ||
            (old_ && below().find("再起動しました") == std::string::npos)) {
            if (Clock::now() - *started_ < START_LIMIT) {
                return true;
            }
            check("Emacs starts: " + below(), false);
            return false;
        }
        old_ = 0;
        if (Clock::now() < settled_) {
            return true;
        }
        if (stopped_) {
            // The launcher takes the file away: then it is done with the
            // Emacs that is gone.
            if (std::filesystem::exists(discovery())) {
                if (Clock::now() - *started_ < START_LIMIT) {
                    return true;
                }
                check("the launcher sees Emacs end", false);
                return false;
            }
            stopped_ = false;
        }
        if (next_ == steps_.size()) {
            leave();
            return false;
        }
        const auto &step = steps_[next_++];
        started_ = Clock::now();
        switch (step.kind) {
        case Step::Begin:
            leave();
            fresh();
            taken_ = false;
            break;
        case Step::Type:
            press(step.key);
            break;
        case Step::Settle:
            settled_ = Clock::now() + step.wait;
            break;
        case Step::Settings:
            // Before it could save anything.
            kill(emacs(), SIGKILL);
            stopped_ = true;
            leave();
            configure(features_[step.feature]);
            enter();
            break;
        case Step::Kill:
            kill(emacs(), SIGKILL);
            settled_ = Clock::now() + std::chrono::milliseconds(300);
            break;
        case Step::Restart:
            old_ = emacs();
            instance_.userInterfaceManager()
                .lookupAction("ddskk-bridge-restart")
                ->activate(ic_);
            break;
        case Step::Compare:
            compare(step.keys, step.expected);
            if (options_.password) {
                check("  without the input method",
                      !taken_ && instance_.inputMethod(ic_) != IM);
            }
            break;
        }
        return true;
    }

    struct Feature {
        std::string name{};
        std::string init{";;; -*- lexical-binding: t; -*-\n"};
        std::string jisyo{};
        std::string extra{};
        std::string clipboard{};
    };

    void configure(const Feature &feature) {
        const std::filesystem::path home(std::getenv("HOME"));
        const auto base = home / ".ddskk-bridge";
        for (const auto &path : {base / "user", base / "jisyo"}) {
            std::filesystem::remove_all(path);
            std::filesystem::create_directory(path);
        }
        // What the addon knows of the settings before Emacs runs.
        std::filesystem::remove(home / ".local/state/ddskk-bridge/settings.json");
        std::ofstream(base / "user/init.el") << feature.init;
        if (!feature.jisyo.empty()) {
            std::ofstream(base / "user/jisyo") << feature.jisyo;
        }
        if (!feature.extra.empty()) {
            std::ofstream(base / "jisyo/extra") << feature.extra;
        }
        instance_.addonManager()
            .addon("clipboard", true)
            ->call<IClipboard::setClipboard>("", feature.clipboard);
    }

    /// The format is described in features-cases.txt.
    void readFeatures() {
        std::ifstream file(options_.files.front());
        size_t cases = 0;
        bool known = true;
        for (std::string line; std::getline(file, line);) {
            const auto rest = [&line](const std::string &mark) {
                return line.substr(mark.size());
            };
            if (line.empty() || line[0] == '#') {
                continue;
            }
            if (line[0] == '[') {
                features_.push_back({line});
            } else if (features_.empty()) {
                known = false;
            } else if (line.starts_with("init: ")) {
                features_.back().init += rest("init: ") + "\n";
            } else if (line.starts_with("jisyo: ")) {
                features_.back().jisyo += rest("jisyo: ") + "\n";
            } else if (line.starts_with("extra: ")) {
                features_.back().extra += rest("extra: ") + "\n";
            } else if (line.starts_with("clipboard: ")) {
                auto text = rest("clipboard: ");
                for (const auto &[from, to] :
                     {std::pair("\\r", "\r"), std::pair("\\n", "\n")}) {
                    for (size_t at; (at = text.find(from)) != text.npos;) {
                        text.replace(at, 2, to);
                    }
                }
                features_.back().clipboard = text;
            } else if (const auto tab = line.find('\t'); tab != line.npos) {
                if (cases++ % options_.shards != options_.shard) {
                    continue;
                }
                steps_.push_back({Step::Settings});
                steps_.back().feature = features_.size() - 1;
                const auto keys = line.substr(0, tab);
                for (const auto &key : parseKeys(keys)) {
                    steps_.push_back({Step::Type, key});
                }
                steps_.push_back({Step::Settle});
                // An annotation comes after skk-annotation-delay, a second.
                steps_.back().wait = std::chrono::milliseconds(
                    features_.back().init.find("skk-show-annotation") !=
                            std::string::npos
                        ? 1300
                        : 100);
                steps_.push_back({Step::Compare, Key(),
                                  features_.back().name + " " + keys,
                                  line.substr(tab + 1)});
            } else {
                known = false;
            }
        }
        check("the features can be read", known && cases > 0);
    }

    static std::string discovery() {
        return std::string(std::getenv("XDG_RUNTIME_DIR")) +
               "/ddskk-bridge/server.json";
    }

    void readSteps() {
        for (const auto &[keys, expected] : readCases()) {
            steps_.push_back({Step::Begin});
            std::istringstream words(keys);
            for (std::string word; words >> word;) {
                if (word == "<kill-emacs>") {
                    steps_.push_back({Step::Settle});
                    steps_.push_back({Step::Kill});
                } else if (word == "<restart-emacs>") {
                    steps_.push_back({Step::Settle});
                    steps_.push_back({Step::Restart});
                } else {
                    for (const auto &key : parseKeys(word)) {
                        steps_.push_back({Step::Type, key});
                    }
                }
            }
            steps_.push_back({Step::Settle});
            steps_.push_back({Step::Compare, Key(), keys, expected});
        }
    }

    /// Returns whether to be called again.
    bool run() {
        if (!started_) {
            setUp();
            check("the input method is there",
                  instance_.inputMethod(ic_) == IM);
            started_ = Clock::now();
            press(Key(FcitxKey_j, KeyState::Ctrl));
            const double blocked = ms(Clock::now() - *started_);
            check("the key that starts Emacs does not block (" +
                      std::to_string(blocked) + " ms)",
                  blocked < 100);
            check("it says so", below().find("起動しています") != std::string::npos);
            press(Key(FcitxKey_x));
            check("typing goes on meanwhile", text_ == "x");
            return true;
        }
        if (restarting_) {
            if (below().find("再起動しました") == std::string::npos) {
                if (Clock::now() - *started_ < START_LIMIT) {
                    return true;
                }
                check("Emacs restarts: " + below(), false);
                return false;
            }
            restarting_ = false;
            if (hung_) {
                check("the menu restarts an Emacs that hangs, in " +
                          std::to_string(ms(Clock::now() - *started_)) + " ms",
                      emacs() != old_);
                type("C-j");
                check("without them the panel has its theme and the user's font",
                      look("Font=\"Other 11\"") &&
                          !look("Theme=ddskk-bridge"));
                leave();
                crash();
                return true;
            }
            check("/@restart starts another Emacs in " +
                      std::to_string(ms(Clock::now() - *started_)) + " ms",
                  emacs() != old_);
            check("it tells what is wrong with init.el",
                  below().find("個人設定に問題があります") !=
                          std::string::npos &&
                      below().find("no-such-function") != std::string::npos);
            // fcitx5 cuts all but the first line of the other places.
            check("each of its lines is one of the list's",
                  ic_->inputPanel().auxDown().empty() &&
                      ic_->inputPanel().candidateList() &&
                      ic_->inputPanel().candidateList()->size() > 2 &&
                      ic_->inputPanel().candidateList()->layoutHint() ==
                          CandidateLayoutHint::Vertical);
            leave();
            enter("/usr/bin/remote-desktop");
            type("C-j ka");
            check("a disabled application gets every key", text_ == "ka");
            leave();
            enter();
            type("C-j ka");
            const auto theme =
                read("/.local/share/fcitx5/themes/ddskk-bridge/theme.conf");
            check("the panel has the font and the colors of init.el",
                  look("Font=\"Test Sans 18\"") &&
                      look("Theme=ddskk-bridge") &&
                      theme.find("NormalColor=#112233") != std::string::npos &&
                      theme.find("Color=#445566") != std::string::npos &&
                      theme.find("[InputPanel/CandidateLabelColor]") !=
                          std::string::npos &&
                      theme.find("Value=#4682b4") != std::string::npos);
            check("the desktop's accent color leaves these alone",
                  theme.find("=\"Input Panel Border\"") != std::string::npos &&
                      theme.find("=\"Input Panel Highlight\"") ==
                          std::string::npos);
            check("its theme has the images of the one before",
                  !read("/.local/share/fcitx5/themes/ddskk-bridge/arrow.svg")
                       .empty());
            // The user changes the font in fcitx5's own settings.
            RawConfig font;
            font.setValueByPath("Font", "Other 11");
            instance_.addonManager().addon("classicui")->setConfig(font);
            check("which works elsewhere", text_ == "か" && mode() == "あ");
            instance_.userInterfaceManager()
                .lookupAction("ddskk-bridge-version")
                ->activate(ic_);
            versions_ = true;
            started_ = Clock::now();
            return true;
        }
        if (versions_) {
            if (below().find("Daredevil SKK") == std::string::npos &&
                Clock::now() - *started_ < std::chrono::seconds(10)) {
                return true;
            }
            versions_ = false;
            check("the menu shows the versions and the application",
                  below().find("Daredevil SKK") != std::string::npos &&
                      below().find("アプリ: testapp") != std::string::npos);
            hang();
            return true;
        }
        if (mode() != "あ") {
            if (Clock::now() - *started_ < START_LIMIT) {
                return true;
            }
            check("Emacs starts: " + below(), false);
            return false;
        }
        if (crashed_) {
            // init.el is still wrong.
            check("C-j starts Emacs again",
                  below().starts_with("個人設定に問題があります"));
            type("ka");
            check("and it works", text_ == "bか");
            leave();
            return false;
        }
        std::cout << "      Emacs started in " << ms(Clock::now() - *started_)
                  << " ms" << std::endl;
        check("the message is gone", below().empty());
        leave();
        // From here on the server is there, and everything is synchronous.
        typeCases();
        resets();
        mouse();
        focusMoves();
        latency();
        paste();
        restart();
        return true;
    }

    /// The contents of `path` in the home directory.
    static std::string read(const std::string &path) {
        std::ifstream file(std::getenv("HOME") + path);
        return {std::istreambuf_iterator<char>(file), {}};
    }

    static bool look(const std::string &setting) {
        return read("/.config/fcitx5/conf/classicui.conf").find(setting) !=
               std::string::npos;
    }

    /// The process of Emacs.
    static pid_t emacs() {
        std::ifstream file(discovery());
        std::string json(std::istreambuf_iterator<char>(file), {});
        return std::stoi(json.substr(json.find("\"pid\":") + 6));
    }

    void paste() {
        fresh();
        auto *clipboard = instance_.addonManager().addon("clipboard", true);
        check("there is a clipboard", clipboard != nullptr);
        if (clipboard) {
            clipboard->call<IClipboard::setClipboard>("", "怪綺談\nほか");
        }
        type("C-j Nurupo SPC SPC C-v");
        check("the clipboard's first line goes into a registration",
              ic_->inputPanel().preedit().toString() == "怪綺談");
        type("RET");
        check("and is registered", text_ == "怪綺談");
        leave();
    }

    /// `run` sees Emacs come back.
    void restart() {
        fresh();
        type("C-j /@restart SPC RET");
        check("/@restart asks first",
              ic_->inputPanel().auxUp().toString().find("再起動しますか") !=
                  std::string::npos);
        init_ = read("/.ddskk-bridge/user/init.el");
        std::ofstream(std::string(std::getenv("HOME")) +
                          "/.ddskk-bridge/user/init.el",
                      std::ios::app)
            << "(setq ddskk-bridge-panel-font \"Test Sans\"\n"
               "      ddskk-bridge-panel-font-percent 200)\n"
               "(set-face-attribute 'ddskk-bridge-panel nil"
               " :foreground \"#112233\" :background \"#445566\")\n"
               "(set-face-attribute 'ddskk-bridge-panel-key nil"
               " :foreground \"SteelBlue\")\n"
               "(add-to-list 'ddskk-bridge-disabled-applications \"^remote\")\n"
               "(no-such-function)\n";
        old_ = emacs();
        started_ = Clock::now();
        type("yes RET");
        const double blocked = ms(Clock::now() - *started_);
        check("a restart does not block (" + std::to_string(blocked) + " ms)",
              blocked < 500);
        check("and it says so",
              below().find("再起動しています") != std::string::npos);
        press(Key(FcitxKey_x));
        check("typing goes on meanwhile", text_ == "x");
        text_.clear();
        restarting_ = true;
    }

    /// `run` sees Emacs come back.
    void hang() {
        // Without the looks, still with an error.
        std::ofstream(std::string(std::getenv("HOME")) +
                      "/.ddskk-bridge/user/init.el")
            << init_ << "(no-such-function)\n";
        old_ = emacs();
        kill(old_, SIGSTOP);
        started_ = Clock::now();
        instance_.userInterfaceManager()
            .lookupAction("ddskk-bridge-restart")
            ->activate(ic_);
        const double blocked = ms(Clock::now() - *started_);
        check("that blocks for a moment at most (" + std::to_string(blocked) +
                  " ms)",
              blocked < 3500);
        restarting_ = true;
        hung_ = true;
    }

    /// Emacs dies in the middle of a word; `run` sees it start again.
    void crash() {
        fresh();
        type("C-j Kanji");
        kill(emacs(), SIGKILL);
        press(Key(FcitxKey_a));
        check("Emacs dying ends the composition",
              preedit().empty() && text_.empty());
        press(Key(FcitxKey_b));
        check("typing goes on without it", text_ == "b" && mode() == "A");
        crashed_ = true;
        started_ = Clock::now();
        press(Key(FcitxKey_j, KeyState::Ctrl));
    }

    /// The keys and what is expected of them.
    std::vector<std::pair<std::string, std::string>> readCases() {
        std::vector<std::pair<std::string, std::string>> cases;
        for (const auto &name : options_.files) {
            std::ifstream file(name);
            check("the cases can be read", file.good());
            for (std::string line; std::getline(file, line);) {
                const auto tab = line.find('\t');
                if (!line.empty() && line[0] != '#' &&
                    tab != std::string::npos) {
                    cases.emplace_back(line.substr(0, tab),
                                       line.substr(tab + 1));
                }
            }
        }
        check("there are cases", !cases.empty());
        return cases;
    }

    void compare(const std::string &keys, const std::string &expected) {
        const auto actual = describe();
        check(keys, actual == expected);
        if (actual != expected) {
            std::cout << "  expected: " << expected << "\n  actual:   "
                      << actual << std::endl;
        }
    }

    void typeCases() {
        for (const auto &[keys, expected] : readCases()) {
            fresh();
            type(keys);
            compare(keys, expected);
            leave();
        }
    }

    void resets() {
        fresh();
        type("C-j Kanji");
        frontend_->call<ITestFrontend::sendKeyEvent>(
            uuid_, Key(FcitxKey_Control_L), false);
        check("a modifier alone changes nothing", preedit() == "▽かんじ");
        ic_->reset();
        check("a reset by the application drops the composition",
              preedit().empty());
        type("ka");
        check("and typing goes on", text_ == "か" && preedit().empty());
        leave();
    }

    void mouse() {
        fresh();
        type("C-j Kanji SPC SPC SPC SPC SPC");
        auto list = ic_->inputPanel().candidateList();
        check("there is a list", list && list->size() > 1);
        if (list && list->size() > 1) {
            const auto expected = list->candidate(1).text().toString();
            list->candidate(1).select(ic_);
            check("a click chooses a candidate", text_ == expected);
        }
        leave();
    }

    void focusMoves() {
        fresh();
        type("C-j Kanji");
        ic_->focusOut();
        check("losing the focus commits the reading without ▽",
              text_ == "かんじ" && preedit().empty());
        ic_->focusIn();
        text_.clear();
        type("Kanji SPC");
        // Which candidate comes first depends on the tests before.
        const auto converted = preedit();
        ic_->focusOut();
        check("and the candidate without ▼ (" + converted + ", " + text_ + ")",
              converted.starts_with("▼") && !text_.empty() &&
                  converted == "▼" + text_ && preedit().empty());
        ic_->focusIn();
        text_.clear();
        type("Kanji");
        auto *first = ic_;
        const auto firstId = uuid_;
        enter();
        check("moving the focus ends the composition",
              first->inputPanel().clientPreedit().empty() && text_.empty());
        check("the mode stays", mode() == "あ");
        type("ka");
        check("the other field gets the text", text_ == "か");
        frontend_->call<ITestFrontend::destroyInputContext>(firstId);
        type("ki");
        check("closing the first changes nothing", text_ == "かき");
        leave();
    }

    void latency() {
        fresh();
        type("C-j");
        std::vector<double> times;
        for (int i = 0; i < 100; i++) {
            for (const auto &key : parseKeys("Kanji SPC RET")) {
                const auto start = Clock::now();
                press(key);
                times.push_back(ms(Clock::now() - start));
            }
        }
        check("each was converted", utf8::length(text_) == 200);
        std::ranges::sort(times);
        std::cout << "      " << times.size() << " keys: median "
                  << times[times.size() / 2] << " ms, p99 "
                  << times[times.size() * 99 / 100] << " ms, max "
                  << times.back() << " ms" << std::endl;
        leave();
    }

    void enter(const std::string &program = "testapp") {
        uuid_ = frontend_->call<ITestFrontend::createInputContext>(program);
        ic_ = instance_.inputContextManager().findByUUID(uuid_);
        CapabilityFlags flags{CapabilityFlag::Preedit};
        // Few applications have it; the others get a key instead.
        if (options_.features) {
            flags |= CapabilityFlag::CommitStringWithCursor;
        }
        // Not the field that starts Emacs: it has to be there to see that
        // it gets nothing.
        if (options_.password && started_) {
            flags |= CapabilityFlag::Password;
        }
        ic_->setCapabilityFlags(flags);
        ic_->focusIn();
        text_.clear();
        after_ = 0;
    }

    void leave() {
        ic_ = nullptr;
        frontend_->call<ITestFrontend::destroyInputContext>(uuid_);
    }

    /// An empty field in ASCII input.
    void fresh() {
        enter();
        // Emacs is still in hiragana there: a key it got would show.
        if (!options_.password && mode() != "A") {
            type(options_.reset);
            text_.clear();
            FCITX_ASSERT(mode() == "A") << mode();
        }
    }

    void type(const std::string &keys) {
        for (const auto &key : parseKeys(keys)) {
            press(key);
        }
    }

    /// What an application without an input method does with a key.
    void press(const Key &key) {
        const bool taken = frontend_->call<ITestFrontend::sendKeyEvent>(
            uuid_, key, false);
        taken_ |= taken;
        if (!taken && !key.states().test(KeyState::Ctrl)) {
            if (key.sym() == FcitxKey_Return) {
                insert("\n");
            } else if (key.sym() == FcitxKey_BackSpace) {
                // A whole UTF-8 character.
                size_t end = text_.size() - after_;
                size_t start = end;
                while (start > 0 && (text_[--start] & 0xc0) == 0x80) {
                }
                text_.erase(start, end - start);
            } else if (const auto c = Key::keySymToUnicode(key.sym());
                       c >= 0x20 && c < 0x7f) {
                insert(std::string(1, static_cast<char>(c)));
            }
        }
        frontend_->call<ITestFrontend::sendKeyEvent>(uuid_, key, true);
    }

    void insert(const std::string &text) {
        text_.insert(text_.size() - after_, text);
    }

    std::string mode() { return instance_.inputMethodLabel(ic_); }
    std::string preedit() {
        return ic_->inputPanel().clientPreedit().toString();
    }
    /// The lines below: one, or several without a label in the list.
    std::string below() {
        auto text = ic_->inputPanel().auxDown().toString();
        if (const auto list = ic_->inputPanel().candidateList()) {
            for (int i = 0; i < list->size(); i++) {
                if (list->label(i).toString().empty()) {
                    text += (text.empty() ? "" : "\n") +
                            list->candidate(i).text().toString();
                }
            }
        }
        return text;
    }

    /// The last line of ddskk-cli, from what the panel shows.
    std::string describe() {
        auto &panel = ic_->inputPanel();
        std::string out = "document: " + quote(text_) + "  preedit: " +
                          quote(preedit());
        if (!panel.auxUp().empty()) {
            auto input = panel.preedit().toString();
            input.insert(static_cast<size_t>(panel.preedit().cursor()), "|");
            out += "  registration: " + panel.auxUp().toString() + input;
        }
        std::string message;
        std::string rest = " [rest 0]";
        std::istringstream lines(below());
        for (std::string line; std::getline(lines, line);) {
            const std::string mark = "[残り ";
            if (line.starts_with(mark)) {
                rest = " [rest " + line.substr(mark.size());
            } else {
                message += (message.empty() ? "" : "\n") + line;
            }
        }
        if (const auto list = panel.candidateList();
            list && !list->label(0).toString().empty()) {
            out += "  list:";
            for (int i = 0;
                 i < list->size() && !list->label(i).toString().empty(); i++) {
                auto label = list->label(i).toString();
                label.erase(label.find_last_not_of(' ') + 1);
                out += " " + label + ":" + list->candidate(i).text().toString();
            }
            out += rest;
        }
        if (!message.empty()) {
            out += "  message: " + message;
        }
        return out;
    }

    void check(const std::string &what, bool ok) {
        std::cout << (ok ? "ok    " : "FAIL  ") << what << std::endl;
        failures_ += ok ? 0 : 1;
    }

    struct Step {
        enum Kind {
            Begin,
            Type,
            Settle,
            Kill,
            Restart,
            Settings,
            Compare
        } kind;
        Key key{};
        std::string keys{};
        std::string expected{};
        std::chrono::milliseconds wait{300};
        size_t feature = 0;
    };

    Instance &instance_;
    Options options_;
    std::vector<Step> steps_;
    std::vector<Feature> features_;
    /// A key had Emacs started, which is not there yet.
    bool starting_ = false;
    /// An Emacs was killed for other settings.
    bool stopped_ = false;
    size_t next_ = 0;
    Clock::time_point settled_{};
    /// The input method took a key of the case.
    bool taken_ = false;
    AddonInstance *frontend_ = nullptr;
    std::unique_ptr<HandlerTableEntry<EventHandler>> commit_;
    std::unique_ptr<HandlerTableEntry<EventHandler>> commitWithCursor_;
    std::unique_ptr<HandlerTableEntry<EventHandler>> forward_;
    std::unique_ptr<EventSourceTime> step_;
    std::optional<Clock::time_point> started_;
    bool crashed_ = false;
    bool restarting_ = false;
    bool versions_ = false;
    bool hung_ = false;
    pid_t old_ = 0;
    std::string init_;
    ICUUID uuid_{};
    InputContext *ic_ = nullptr;
    std::string text_;
    /// Bytes of `text_` after the caret.
    size_t after_ = 0;
    int failures_ = 0;
};

} // namespace

int main(int argc, char *argv[]) {
    Options options;
    for (int i = 1; i < argc; i++) {
        const std::string arg = argv[i];
        if (arg == "--script") {
            options.script = true;
        } else if (arg == "--features" && i + 2 < argc) {
            options.script = options.features = true;
            options.shard = std::stoul(argv[++i]);
            options.shards = std::stoul(argv[++i]);
        } else if (arg == "--password") {
            options.password = true;
        } else if (arg == "--reset" && i + 1 < argc) {
            options.reset = argv[++i];
        } else {
            options.files.push_back(arg);
        }
    }
    if (options.files.empty() || (options.password && !options.script)) {
        std::cerr << "usage: " << argv[0]
                  << " [--script [--password] [--reset KEYS]] CASES...\n"
                  << "       " << argv[0] << " --features SHARD SHARDS FILE"
                  << std::endl;
        return 2;
    }
    // As setupTestingEnvironmentPath does, except that fcitx5 can keep its
    // settings, in HOME (a temporary one).
    const std::string home = std::getenv("HOME");
    const std::pair<const char *, std::string> environment[] = {
        {"SKIP_FCITX_PATH", "1"},
        {"FCITX_ADDON_DIRS", BINARY_DIR ":" FCITX_ADDON_DIR},
        {"FCITX_DATA_DIRS",
         BINARY_DIR ":" FCITX_DATA_DIR "/testing:" FCITX_DATA_DIR},
        {"FCITX_CONFIG_HOME", home + "/.config/fcitx5"},
        {"FCITX_DATA_HOME", home + "/.local/share/fcitx5"},
    };
    for (const auto &[variable, value] : environment) {
        setenv(variable, value.c_str(), 1);
    }
    char name[] = "ddskk-fcitx5-type";
    char disable[] = "--disable=all";
    char enable[] = "--enable=testfrontend,clipboard,classicui,ddskkbridge";
    char *args[] = {name, disable, enable};
    Log::setLogRule("default=3");
    int failures = 0;
    {
        Instance instance(3, args);
        instance.addonManager().registerDefaultLoader(nullptr);
        Test test(instance, std::move(options));
        instance.exec();
        failures = test.failures();
    }
    std::cout << failures << " failures" << std::endl;
    return failures == 0 ? 0 : 1;
}
