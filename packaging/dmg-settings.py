# dmgbuild settings for the release DMG (used by scripts/make-dmg.sh):
#   dmgbuild -s packaging/dmg-settings.py -D app=path/Hoardscope.app -D icon=Support/AppIcon.icns "Hoardscope 1.0.0" out.dmg
#
# A drag-to-install window: the app on the left, Applications on the right, big icons, no toolbar.
# No background picture on purpose: Finder draws icon labels in the system appearance's color, so a
# light picture makes them unreadable in dark mode (and a dark one in light mode).
import os.path

application = defines["app"]
name = os.path.basename(application)

files = [application]
symlinks = {"Applications": "/Applications"}
icon = defines.get("icon")          # the volume's icon in Finder's sidebar and on the desktop
# No hide_extensions: it sets Finder info on the app bundle, which strict code-signature checks
# (and so Sparkle's) reject. Finder hides ".app" by default anyway.

format = "ULFO"                     # LZFSE: compact, and opens on every macOS the app runs on

# Tall enough for the labels even when Finder adds its tab bar, path bar and status bar: those are
# global Finder settings that override a DMG's own, and they take ~90 pt of the window's height.
window_rect = ((200, 120), (540, 420))
default_view = "icon-view"
show_toolbar = False
show_pathbar = False
show_status_bar = False
show_sidebar = False
show_tab_view = False

icon_size = 128
text_size = 14
icon_locations = {
    name: (140, 150),
    "Applications": (400, 150),
}
