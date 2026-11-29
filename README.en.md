# Ganpi

[日本語](README.md)

**For You. Not for Everyone.**<br>
**No nags. No noise. Just text.**

Ganpi is a text editor for macOS users, built for one thing: making text do exactly what you intend.

No wizards. No hand-holding. No “smart” guesses getting between you and the page. Ganpi keeps the UI quiet, the editing predictable, and the response immediate—so you stay in control and in flow.

Ganpi is a macOS-only application written in Swift, with custom editing and rendering engines for precise control over text handling, editing behavior, and performance.

If you are looking for an editor that puts text editing first, give Ganpi a try.

![Ganpi main window](images/ganpi-main.png)

**Supported macOS:** 14.6 or later  
**Website:** https://drycarbon.com/ganpi/index.html

## Overview

Ganpi is a keyboard-first, highly customizable plain-text editor for macOS.

Ganpi is designed around reconfigurable editing behavior. Key bindings are not just assignable—they are composable. You can bind arbitrary keystroke sequences to built-in actions, string insertion, file insertion, tag insertion, or external script execution, and combine them into a single workflow. The same action sequences can also be assigned to custom menu items with user-defined names and shortcuts.

Three base key binding schemes are available: Ganpi's original scheme, vi-style, and Emacs-style. Ganpi also supports switching between input mode and editing mode. Ganpi's original scheme includes vi-style key bindings in editing mode by default. Users can extend and override these predefined key bindings to suit their preferences.

Ganpi also provides several distinctive editing features:

- **Grid Jump**: Move the caret anywhere visible on screen with two keystrokes.
- **Yank Pop**: Cycle backward through clipboard history.
- **Bracket Pair Selection**: Repeatedly select the inside or outside of matching brackets.
- **ExCommand**: Perform search, replace, and line extraction without opening the standard search panel.

Alongside these, Ganpi includes the core capabilities expected of a plain-text editor: automatic detection of text encoding, line endings, and document type; unlimited undo/redo; syntax coloring and outline menus for supported languages; and word completion.

Ganpi's original key bindings are based on YooEdit, a text editor the author used extensively in the KanjiTalk era. Ganpi also inherits its design philosophy from KEdit for MacOSX, a text editor previously released by the same author. Although everything has been rebuilt from scratch, some users may find its almost excessively simple appearance rather nostalgic.

Ganpi is structured as a Cocoa document-based application, but uses custom TextView and TextStorage components designed specifically for plain-text editing.

## License

Released under the MIT License.

This means you are free to use, modify, and redistribute the software under the terms of the license.

Ganpi is an author-led personal project; the official version is not developed as a community-driven project.