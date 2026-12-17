# Define

A macOS menu bar app that pops up a word's definition right above it, in any app.

- Double-click a word, or select text and press `⌃⌥D` (with nothing selected, it defines the word under the pointer)
- Definitions, examples, synonyms and spoken pronunciation
- Uses dictionaryapi.dev, falling back to the built-in macOS dictionary offline
- Optional launch at login

**Built with:** Swift · SwiftUI · AppKit · Accessibility API

## Build

```
./build.sh
```

Needs the Xcode Command Line Tools (macOS 13+). The script signs the app with a self-made local certificate so the Accessibility permission survives rebuilds.
