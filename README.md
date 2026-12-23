# GestureManager

## A trackpad utility that works with AeroSpace and Rift

### Functionality
**3r** - move to the next non-empty aerospace workspace\
**3l** - move to the previous non-empty aerospace workspace\
**3u** - ignored (macos mission control)\
**3ds** - quick workspace switching (aerospace workspace-back-and-forth)\
**3dl** - show workspace switcher panel\
**4ds** - quick app switching (simulates cmd-tab behaviour)\
**4dl** - show app switcher panel\
**F+J (short press)** - quick app switching (simulates cmd-tab behaviour)\
**F+J (long press)** - show workspace switcher panel (trackpad swipe to navigate, release switches only if you navigated to another workspace)

*Notations in the format \[# of fingers\]\[direction\]\[long/short\]*

### Install
`brew install --cask seohakim158/gesturemanager/gesturemanager`

## Window manager
GestureManager can drive either **AeroSpace** or **Rift**. Pick the active one from the menu bar icon (`hand.draw`); the choice is remembered across launches, and on first launch it auto-selects Rift if Rift is running.
