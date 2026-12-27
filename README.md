# FindWindow

Too many open windows on your Mac? Press ⌘⇧Y, type the window name, press Enter. The window comes to the front.

![FindWindow](screenshot.png)

## Install

```sh
brew install --cask tenox7/tap/findwindow
```

Or download the notarized DMG from [Releases](https://github.com/tenox7/findwindow/releases). It needs macOS 14 or newer.

At the first start, macOS asks for the Accessibility permission. Set it to on.

## Use

| Key | Action |
|---|---|
| ⌘⇧Y | Open or close the search box. The menu bar icon opens it too. |
| Enter | Go to the window. In an empty box: go to the previous window. |
| ↑ ↓ | Select a different window |
| Esc | Close the box |

It finds windows on other Spaces, full-screen windows, minimized windows and Terminal tabs. A small typo is OK.
It does not find browser tabs.

To start it at login, select Start at Login in the menu bar menu.

## Build

```sh
make            # FindWindow.app
make install    # copy it to /Applications and open it
```

To change the hotkey, edit the top of `App.swift`.

## License

[MIT](LICENSE)
