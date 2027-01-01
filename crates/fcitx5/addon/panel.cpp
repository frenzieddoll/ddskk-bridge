#include "panel.h"

#include <cstdlib>
#include <filesystem>
#include <set>
#include <sstream>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

#include <fcitx-config/iniparser.h>
#include <fcitx-config/rawconfig.h>
#if __has_include(<fcitx-utils/standardpaths.h>)
#include <fcitx-utils/standardpaths.h>
#else
#include <fcitx-utils/standardpath.h>
#endif
#include <fcitx/addoninstance.h>
#include <fcitx/addonmanager.h>

using namespace fcitx;

namespace {

constexpr char THEME[] = "ddskk-bridge";
constexpr char STATE[] = "conf/ddskkbridge-panel.conf";
/// What `ddskk-bridge-panel-font-percent` is relative to, in points: the
/// size of Windows's message font.
constexpr double PERCENT_BASE = 9;

std::string value(const RawConfig &config, const std::string &path) {
    const auto *found = config.valueByPath(path);
    return found ? *found : "";
}

/// "HackGen 14" as ("HackGen", 14); the size is 0 if there is none.
std::pair<std::string, double> splitFont(const std::string &font) {
    const auto space = font.find_last_of(' ');
    if (space != std::string::npos) {
        char *end = nullptr;
        const double size = std::strtod(font.c_str() + space + 1, &end);
        if (*end == '\0' && size > 0) {
            return {font.substr(0, space), size};
        }
    }
    return {font, 0};
}

/// `base` with what the settings say about the font.
std::string fontFrom(const std::string &base, const DdskkPanel &panel) {
    if (!panel.font && panel.font_percent == 0) {
        return base;
    }
    auto [family, size] = splitFont(base);
    if (panel.font) {
        const auto [name, own] = splitFont(panel.font);
        family = name;
        size = own > 0 ? own : size;
    }
    if (panel.font_percent > 0) {
        size = PERCENT_BASE * panel.font_percent / 100;
    }
    std::ostringstream font;
    font << family << ' ' << (size > 0 ? size : 10);
    return font.str();
}

/// Copy the images of the theme `base` to ours.
void copyImages(const std::string &base) {
    namespace fs = std::filesystem;
#if __has_include(<fcitx-utils/standardpaths.h>)
    const auto &paths = StandardPaths::global();
    const auto type = StandardPathsType::PkgData;
#else
    const auto &paths = StandardPath::global();
    const auto type = StandardPath::Type::PkgData;
#endif
    const fs::path config =
        paths.locate(type, "themes/" + base + "/theme.conf");
    const fs::path user = paths.userDirectory(type);
    if (config.empty() || user.empty()) {
        return;
    }
    const auto to = user / "themes" / THEME;
    std::error_code error; // Without an image the theme still works.
    fs::create_directories(to, error);
    for (const auto &entry :
         fs::directory_iterator(config.parent_path(), error)) {
        if (entry.is_regular_file(error) &&
            entry.path().filename() != "theme.conf") {
            fs::copy_file(entry.path(), to / entry.path().filename(),
                          fs::copy_options::overwrite_existing, error);
        }
    }
}

/// Keep the desktop's accent color from replacing what `fields` names.
void withoutAccent(RawConfig &theme, const std::set<std::string> &fields) {
    std::vector<std::string> kept;
    if (const auto list = theme.get("AccentColorField")) {
        for (const auto &item : list->subItems()) {
            const auto name = value(*list, item);
            if (!fields.count(name)) {
                kept.push_back(name);
            }
        }
    }
    theme.remove("AccentColorField");
    for (size_t i = 0; i < kept.size(); i++) {
        theme.setValueByPath("AccentColorField/" + std::to_string(i), kept[i]);
    }
}

/// Make our theme: `base` with the colors of the settings.
bool makeTheme(AddonInstance *ui, const std::string &base,
               const DdskkPanel &panel) {
    const auto *config = ui->getSubConfig("theme/" + base);
    if (!config) {
        return false;
    }
    RawConfig theme;
    config->save(theme);
    theme.setValueByPath("Metadata/Name", "DDSKK Bridge");
    const auto set = [&theme](const char *path, const char *color) {
        if (color) {
            theme.setValueByPath(path, color);
        }
    };
    std::set<std::string> fields;
    if (panel.foreground || panel.background) {
        fields.insert("Input Panel Background");
    }
    set("InputPanel/NormalColor", panel.foreground);
    if (panel.background) {
        set("InputPanel/Background/Color", panel.background);
        set("InputPanel/Background/Image", "");
    }
    // An optional value has a level more.
    set("InputPanel/CandidateLabelColor/Value", panel.key_foreground);
    if (panel.key_foreground || panel.key_background) {
        // For the registration's prompt, which is shown highlighted.
        fields.insert("Input Panel Background");
        fields.insert("Input Panel Highlight");
        const auto normal = value(theme, "InputPanel/NormalColor");
        set("InputPanel/HighlightColor",
            panel.key_foreground ? panel.key_foreground : normal.c_str());
        set("InputPanel/HighlightBackgroundColor",
            panel.key_background ? panel.key_background : "#00000000");
    }
    withoutAccent(theme, fields);
    copyImages(base);
    ui->setSubConfig(std::string("theme/") + THEME, theme);
    return true;
}

} // namespace

void applyPanel(Instance *instance, const DdskkPanel &panel) {
    auto *ui = instance->addonManager().addon("classicui");
    const auto *config = ui ? ui->getConfig() : nullptr;
    if (!config) {
        return;
    }
    RawConfig now;
    config->save(now);
    RawConfig before;
    readAsIni(before, STATE);
    RawConfig state;
    RawConfig change;
    bool changed = false;
    const auto put = [&](const char *path, const std::string &to) {
        change.setValueByPath(path, to);
        changed = true;
    };

    // What is not as we left it, the user has changed since: that is the
    // one to come back to.
    const auto font = value(now, "Font");
    const auto own_font = value(before, "Font");
    const auto base_font = !own_font.empty() && font == own_font
                               ? value(before, "BaseFont")
                               : font;
    const auto new_font = fontFrom(base_font, panel);
    if (new_font != base_font) {
        state.setValueByPath("BaseFont", base_font);
        state.setValueByPath("Font", new_font);
    }
    if (new_font != font) {
        put("Font", new_font);
    }

    const bool ours = value(now, "Theme") == THEME;
    auto base = ours ? value(before, "BaseTheme") : value(now, "Theme");
    if (base.empty() || base == THEME) {
        base = "default";
    }
    auto dark = ours ? value(before, "BaseUseDarkTheme")
                     : value(now, "UseDarkTheme");
    if (dark.empty()) {
        dark = "False";
    }
    std::string colors;
    for (const auto *color : {panel.foreground, panel.background,
                              panel.key_foreground, panel.key_background}) {
        colors += std::string(color ? color : "-") + " ";
    }
    if (panel.foreground || panel.background || panel.key_foreground ||
        panel.key_background) {
        const bool made = ours && value(before, "Colors") == colors;
        if (made || makeTheme(ui, base, panel)) {
            state.setValueByPath("BaseTheme", base);
            state.setValueByPath("BaseUseDarkTheme", dark);
            state.setValueByPath("Colors", colors);
            if (!made) {
                put("Theme", THEME);
                put("UseDarkTheme", "False");
            }
        }
    } else if (ours) {
        put("Theme", base);
        put("UseDarkTheme", dark);
    }

    if (changed) {
        // First how to go back.
        safeSaveAsIni(state, STATE);
        ui->setConfig(change);
    }
}
