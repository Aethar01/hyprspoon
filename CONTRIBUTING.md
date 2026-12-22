# Contributing

Bug reports and pull requests are welcome.

## Setup

Clone the repo into your Spoons folder so Hammerspoon runs your working
copy, and build the native modules:

```sh
git clone https://github.com/Aethar01/hyprspoon ~/.hammerspoon/Spoons/hyprspoon.spoon
make -C ~/.hammerspoon/Spoons/hyprspoon.spoon/hyprspoon/native
```

Reload Hammerspoon to pick up changes, including rebuilt native modules.

## Layout

- `init.lua`: the Spoon: the public API, `start`, `stop` and the hotkeys.
- `hyprspoon/*.lua`: the modules. The header of `init.lua` says what each
  one does.
- `hyprspoon/state.lua`: every option, with its default and documentation.
- `hyprspoon/hooks.lua`: event delivery and the `query()` snapshot. Keep its
  field comments and the README shape in sync.
- `examples/`: a Hammerspoon config and a SketchyBar snippet with its plugin.
- `hyprspoon/native/`: optional C and Objective-C modules. Each one has a
  Lua path that keeps the basics working without it; borders and slides
  are disabled when their modules are absent. `frames.c`, `drag.c` and
  `focus.c` build into `frames.so`. Its `liveIDs()` query confirms closure
  across Spaces; without it, workspace sync and `rescue()` keep uncertain IDs.
  `border.m` draws rings and experimental masks; `events.c` filters the
  extra mask notifications on their shared WindowServer connection.
  Rebuild both when updating.

## Tests

```sh
tests/run.sh        # unit tests, plain Lua 5.4+, no Hammerspoon needed
SIM_SEEDS=500 tests/run.sh                    # more of the simulator's sequences
SANITIZE=address,undefined tests/run.sh       # the native tests, for memory errors
SANITIZE=thread tests/run.sh                  # and for races
```

`run.sh` first fails on any undeclared global: a local used above its
declaration reads as nil, and only on the path that gets there.

`tests/e2e_simulator_test.lua` runs hundreds of random operations over the
real modules and checks after each that no window is lost. When a sequence
fails, `SIM_SEED=<n> lua tests/e2e_simulator_test.lua` repeats it.

`tests/native_lifecycle_test.m` opens and closes every native module as
reloads do. Modules stay in memory afterwards (`luaKeepLoaded` in
`luacall.h`), so a new one has to call that from its `luaopen_*` and reset
its statics there.

`tests/performance.lua` is a live benchmark that runs inside Hammerspoon
(see its header). With borders and `experimental.borderMask` enabled,
its `border.mask` case measures a fresh snapshot and full mask rebuild.
Try 10 and 30 windows, including overlapping floats; the target is 0.5ms
per update with 30 windows, not a measured guarantee.

`tests/opaque_probe.m` is a standalone macOS diagnostic for window alpha
and the private opaque flag. Build and run it from the repo root:

```sh
clang -fobjc-arc -framework AppKit -framework Foundation -framework CoreGraphics \
    tests/opaque_probe.m -o /tmp/opaque_probe
/tmp/opaque_probe
```

It is read-only by default. `-s` also creates, changes and closes an
off-screen test window. See its header for options and output columns.
It is separate from the unit tests and needs no Hammerspoon reload.

`tests/tabs_probe.m` shows how native tabs look to WindowServer and the
accessibility API: on-screen state, Space, frame and alpha of each window,
and each window's tab bar. Build and run it the same way:

```sh
clang -fobjc-arc -framework AppKit -framework ApplicationServices \
    tests/tabs_probe.m -o /tmp/tabs_probe
/tmp/tabs_probe            # Finder TextEdit Terminal Ghostty Preview Xcode
/tmp/tabs_probe -w 2000 TextEdit   # print changes for 2s while you switch tabs
```

It is read-only. The tab bar part needs the Accessibility permission for
the terminal running it, and titles need Screen Recording. Without
them, `tests/tabs_probe.lua` shows the accessibility side from inside
Hammerspoon (see its header). Its `press` presses a tab button, so only
use it on windows you opened for the test.

Window management depends on timing, so also try a change live: tiling on
and off, several displays if you have them, full-screen windows, and
switching workspaces while windows open and close.

## Style

- Match the surrounding code: 4-space indents, `local` everything, and
  modules that register themselves in `package.loaded` before requiring
  others.
- Comments explain why, in plain sentences.
- Don't add delays to window placement; responsiveness comes first.
- One change per commit, with a message that says what it does.
