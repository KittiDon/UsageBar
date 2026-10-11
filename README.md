# UsageBar

A loading bar in the menu bar that fills up as you use your Claude **5-hour limit**.

![Bar at a few levels, dark and light menu bar](bar-preview.png)

The number is the same one the Claude apps show under Settings › Usage. UsageBar
reads it from claude.ai, using a claude.ai session kept in a hidden web view
(you sign in once). It checks every minute, when you open the menu, after the
Mac wakes, and right after the window resets.

- **Bar + %:** how much of the current 5-hour window is used
- **`?`:** signed out. Click › Sign in to Claude…
- **Dimmed:** couldn't reach claude.ai; the bar shows the last good reading
- **Click:** the details (reset countdown and time), Refresh Now, Open Usage on
  claude.ai, Sign in/out, Open at Login, Quit
- **Opens at login** by itself on first launch (turn it off from the menu)

## Build

```bash
./build.sh
open ~/Applications/UsageBar.app
```

On first launch a window opens for the claude.ai sign-in. Use the same account
as your Claude app. After that it stays hidden.

## Debugging

```bash
USAGEBAR_DEBUG=1 ~/Applications/UsageBar.app/Contents/MacOS/UsageBar
```

Then type `!poll` (fetch and print the reading), `!icon` (print the menu bar
title and tooltip), or any JavaScript function body to run it in the parked
claude.ai page. Use this if claude.ai changes its usage endpoint.

`USAGEBAR_RENDER=<dir>` writes `bar-preview.png` and quits.
