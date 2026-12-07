# Mac games in the headset

Threshold XR can start some Mac games, made with Unreal Engine 4, with a library
that draws their views from OpenXR. The library and the game definitions come
from [threshold-native-xr](https://github.com/NikNakk/threshold-native-xr), as a
package. It is optional: without one, these games are not mentioned.

## The package

`scripts/package.py` in that repository builds `build/native-xr`;
`scripts/package.py --install` also puts it in
`~/Library/Application Support/Threshold XR/Native XR`. Its `native-xr.json`
(`threshold-xr/native-xr-package-1`) names the library and the games and has the
SHA-256 of every file. Threshold XR uses the first of:

1. the path set for Native Games on the Components screen
2. `native_xr` among the selected stack's native components, which a shared
   package provides with the binding `{"common": {"native_xr": "native-xr.json"}}`
3. the installed one
4. `threshold-native-xr/build/native-xr` in the developer workspace

A package that is found but cannot be used is reported; the next is not tried.

## Starting a game

`NativeGame` reads `games/ID.json` from the package. The game is the Steam app
with its `steam_app_id`. If Steam has no usable record of it, the app with its
bundle id in one of Steam's libraries is used, and the list says so. It is not
offered to start when the library or definition no longer matches the package,
when the app's UUID is not among the definition's builds, or when the selected
stack's runtime or loader is missing. Steam has to be running.

It opens through Launch Services, with the package's library inserted, and gets
only the variables the library needs rather than Threshold XR's environment. The
game's output goes to the launch log, which the library opens itself
(`THRESHOLD_NATIVE_LOG`). The game's files are not changed. Threshold Home lists
the same games and starts them in the same way.

## Settings

**Settings…** edits `Native Games/BUNDLE-ID.json` in the data folder, which the
game's headset menu also saves. The package's `settings/ID.json` says what there
is to set. Only changes from the defaults are stored, and anything else in the
file is kept. It cannot be saved while the game runs, or over a change made since
it was opened. The resolution is Threshold XR's own (`launch.resolution`).

## Checks

`NativeGameTests` covers this without a game. `startsARealGame` starts one
through `DirectLauncher` when `THRESHOLD_NATIVE_LIVE` names it; on 1 December 2026
Stray and Dead Island 2 each submitted 60 frames to a private simulator and quit
when stopped. Starting one from the app's window, from Threshold Home, or with
the headset has not been tried. `threshold-xr --snapshot DIR
--snapshot-native-games` draws the screens without starting the app's services.
