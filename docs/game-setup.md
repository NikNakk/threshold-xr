# VR mods for flat games

Threshold XR can add a VR mod to a flat Steam game and start it in VR or flat. Only mods we made or tested ourselves are offered. Each has a recipe in `Sources/ThresholdCore/Resources/GameRecipes`.

| Game | Mod | Tested game build |
| --- | --- | --- |
| Viewfinder (Windows, through NotProton) | Stereograph 0.1.0 | 20950646 |

## For players

In **Applications**, choose **Set Up VR…** beside the game, then **Install**. After that:

- **Play in VR** and **Play Flat** start the game that way once.
- **Play in Steam starts** (under **VR Mod…**) chooses what Steam's own Play button does. It is flat unless you change it.
- Steam can stay open, and its launch options are not changed. Anything you set there yourself is used instead of our setting.
- **Remove Mod…** takes the mod's files out. Your saves and the mod's own settings file stay.

If the game updates to a version we haven't tested, VR is unavailable and the mod is left asleep, but the game still plays flat. If another mod already uses the same file names, Threshold XR leaves it alone and doesn't install.

VR needs a NotProton that knows which game is starting before it chooses a plugin's files. NotProton 1.3.3 doesn't, so for now this needs our build of it. Setup says so if yours can't do it.

## How it works

The mod's files sit beside the game and do nothing until `THRESHOLD_XR_MODE` is `vr`. NotProton reads two files each time a game starts, which is why Steam doesn't need restarting:

- `plugins/threshold-xr-games.conf` has one entry for VR and one for flat, each limited to the game's Steam app ID. The VR entry repeats what the installed Threshold XR plugin needs and adds the recipe's settings.
- `plugin-defaults` says which entry is on.

A play button turns on the entry it needs, starts the game through Steam, and puts Steam's choice back once the game itself is running. If Threshold XR quits before then, it does this the next time it opens. The entries are rewritten before each start and whenever the plugin changes.

NotProton lets a plugin's settings win over `NOTPROTON_ENV_…` launch options, so Threshold XR reads the launch options and leaves out anything set there.

The record of what was installed is in `~/Library/Application Support/Threshold XR/Game Mods`. Files are checked against the recipe's SHA-256 before anything in the game's folder changes, and a failed install puts everything back.

## Adding a game

1. Make sure the mod does nothing without `THRESHOLD_XR_MODE`, and that we may distribute it.
2. Publish its files on a GitHub release. They must be separate files, not an archive.
3. Add a recipe with the app ID, the Steam build IDs you tested (`buildid` in `appmanifest_<appid>.acf`), and each file's size and SHA-256. An entry can have at most 16 `env` lines, including the plugin's own.
4. Test VR, flat, removal and a second install.

Before a release is public, turn on developer options and use **Use Local Files…** to install from a folder. The files must still match the recipe.

To try a recipe on a copy of a home folder, set `THRESHOLD_GAME_SETUP_HOME` to the copy and `THRESHOLD_GAME_SETUP_FILES` to the mod's folder, then run `swift test --filter setsUpACopyOfARealGame`.
