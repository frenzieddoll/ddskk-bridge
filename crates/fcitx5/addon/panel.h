#ifndef DDSKK_PANEL_H
#define DDSKK_PANEL_H

#include <fcitx/instance.h>

#include "ddskk_bridge.h"

/// Give fcitx5's panel (the classic user interface) the font and the colors
/// of the personal settings.
///
/// fcitx5 has one look for all input methods, in conf/classicui.conf. Only
/// what the personal settings name is changed there; what was there before
/// is kept in conf/ddskkbridge-panel.conf and comes back when they name it
/// no more. The colors are in a theme of our own, a copy of the one in use.
void applyPanel(fcitx::Instance *instance, const DdskkPanel &panel);

#endif
