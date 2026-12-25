# Setting up games

This page covers VR mods for flat games, [Linux and Android versions from Steam](#linux-and-android-versions-from-steam) and [recommended settings](#games-with-vr-of-their-own) for games with VR of their own.

## VR mods for flat games

Threshold XR can add a VR mod to a flat Steam game and start it in VR or flat. Only mods we made or tested ourselves are offered. Each has a recipe in `Sources/ThresholdCore/Resources/GameRecipes`.

| Game | Mod | Tested game build | Published |
| --- | --- | --- | --- |
| Viewfinder (Windows, through NotProton) | Stereograph 0.1.0 | 20950646 | Not yet |
| Return of the Obra Dinn (Mac) | Obra Dinn VR 0.1.0 | 9550393 | Not yet: the original author hasn't agreed to it being shared |

A mod that isn't published is only listed with developer options on, or once it is set up.

### For players

In **Applications**, choose **Set Up VR…** beside the game, then **Install**. After that:

- **Play in VR** and **Play Flat** start the game that way once.
- For a Windows game, **Play in Steam starts** (under **VR Mod…**) chooses what Steam's own Play button does. It is flat unless you change it.
- Steam can stay open, and its launch options are not changed. Anything you set there yourself is used instead of our setting.
- **Remove Mod…** takes the mod's files out. Your saves and the mod's own settings file stay.
- A Mac game gets a separate VR copy, so Steam's Play is always flat and your Steam copy isn't changed. Its VR saves are separate too: your desktop saves are copied when you first install, and removing the mod keeps the VR ones.

If a Windows game updates to a version we haven't tested, VR is unavailable and the mod is left asleep, but the game still plays flat. If another mod already uses the same file names, Threshold XR leaves it alone and doesn't install.

For Windows games, VR needs a NotProton that knows which game is starting before it chooses a plugin's files. NotProton 1.3.3 doesn't, so for now this needs our build of it. Setup says so if yours can't do it.

### How mods work

#### Windows games

The mod's files sit beside the game and do nothing until `THRESHOLD_XR_MODE` is `vr`. NotProton reads two files each time a game starts, which is why Steam doesn't need restarting:

- `plugins/threshold-xr-games.conf` has one entry for VR and one for flat, each limited to the game's Steam app ID. The VR entry repeats what the installed Threshold XR plugin needs and adds the recipe's settings.
- `plugin-defaults` says which entry is on.

A play button turns on the entry it needs, starts the game through Steam, and puts Steam's choice back once the game itself is running. If Threshold XR quits before then, it does this the next time it opens. The entries are rewritten before each start and whenever the plugin changes.

NotProton lets a plugin's settings win over `NOTPROTON_ENV_…` launch options, so Threshold XR reads the launch options and leaves out anything set there.

#### Mac games

The recipe's `mac_copy` section describes a copy called `NAME VR (Threshold XR)`, made beside the game. On an APFS drive it shares the game's storage, so it is quick and takes almost no extra space. Threshold XR checks the game's own files, applies the mod's patches with macOS's `bspatch`, adds the mod's files, gives the copy its own bundle ID, and checks every result before the copy is put in place. Players don't need Mono or developer tools.

The copy runs directly, with Steam open, using the OpenXR runtime built for the game's processor type. `{data}` in a recipe's settings becomes the game's folder in Threshold XR's data, which holds its saves and logs. A later game update doesn't affect a copy that is already installed.

#### Both

The record of what was installed is in `~/Library/Application Support/Threshold XR/Game Mods`. Files are checked against the recipe's SHA-256 before anything in the game's folder changes, and a failed install puts everything back.

### Adding a game

1. Make sure we may distribute the mod. A Windows mod must do nothing without `THRESHOLD_XR_MODE`; a Mac mod must keep its saves where its recipe says.
2. Publish its files on a GitHub release. They must be separate files, not an archive.
3. Add a recipe with the app ID, the Steam build IDs you tested (`buildid` in `appmanifest_<appid>.acf`), and each file's size and SHA-256. An entry can have at most 16 `env` lines, including the plugin's own.
4. For a Mac game, make the patches from the original files with a bsdiff tool. The mod's changes have to come out the same every time. ObraDinnVR's `scripts/macOS-Patch.sh` is an example.
5. Set `released` to `false` until the mod is published.
6. Test VR, flat, removal and a second install.

Before a release is public, turn on developer options and use **Use Local Files…** to install from a folder. The files must still match the recipe.

To try a recipe on a copy of a home folder, set `THRESHOLD_GAME_SETUP_HOME` to the copy and `THRESHOLD_GAME_SETUP_FILES` to the mod's folder, then run `swift test --filter setsUpACopyOfARealGame`. For a Mac game, `THRESHOLD_GAME_SETUP_RUNTIME` (an OpenXR runtime manifest) also starts the VR copy for 40 seconds.

## Linux and Android versions from Steam

Some VR games have no Mac version, but have a Linux or Android version for Valve's Steam Frame that Threshold XR can run. Steam downloads it, keeps it up to date and starts it from its own Play button. The list is `Sources/ThresholdCore/Resources/SteamVersions/steam-versions.json`.

| Game | Version | Tested |
| --- | --- | --- |
| SUPERHOT VR | Android | 25 December 2026: played in a headset, about 86 fps |
| Pistol Whip (trial) | Android | 25 December 2026: played in a headset. Its sound fix is still to be heard in one |
| Half-Life: Alyx (trial) | Linux | 24 December 2026: started from Steam's folder. Steam's Play button is still to be confirmed in a headset |

A trial game is only listed with developer options on, or once it is set up. These games are VR only, so there is no flat choice.

### Setting one up

In **Applications**, choose **Set Up…** beside the game, then **Set Up**. The game is listed as soon as it is in your Steam library, because Steam can't install it before this. If it isn't listed, open your library in Steam once, then choose **Reload**. If Steam is open, it quits and opens again, so let downloads finish and quit any running game first. Then install the game in Steam, or let it replace the version you have.

Alyx also needs some Linux libraries. Setup downloads them from Debian and checks each one.

**Stop Using…** goes back to what Steam used for the game before. The game and its saves stay.

### Saves

Alyx uses Steam Cloud. Steam doesn't sync the Android versions' saves on a Mac, so Threshold XR backs them up before and after each game and keeps the last 10 different ones. Under **Setup and Saves…** you can go back to one, or keep the backups in iCloud Drive as well to carry on from another Mac.

### How Steam starts them

Steam needs two things, and reads both only when it starts:

- A compatibility tool that says it runs Linux or Android games. Setup copies it from the selected stack to `compatibilitytools.d/threshold-xr`. It looks up the stack's runner at every start, so changing stacks doesn't need Steam to restart. Threshold XR updates the copy when it opens and when the stack changes.
- The choice of that tool for the game, in `config/config.vdf`. Setup changes only that entry, while Steam is closed, and keeps the earlier file in `~/Library/Application Support/Threshold XR/Backups/Steam`.

A tool folder with a `config.json` belongs to a developer: it names another runner, and Threshold XR uses it without changing it. The stack needs a runtime that includes `steam-tool`. With an older one, these games are only listed with developer options on.

To try setup on a copy of a home folder, run `THRESHOLD_STEAM_VERSIONS_HOME=<copy> swift test --filter setsUpACopyOfAHome`.

## Games with VR of their own

A Windows game that already supports VR still needs the right NotProton options for its graphics, OpenVR and foveation. For the games we've tested, Threshold XR turns these on by itself, so there is nothing to type into Steam's launch options. The list is `Sources/ThresholdCore/Resources/VRGames/vr-games.json`.

| Game | Settings | Last seen working |
| --- | --- | --- |
| Google Earth VR | OpenVR, OpenGL through Zink, foveation, WinINet fix. Needs CrossOver 26.3 | 18 December 2026: five minutes at a steady 60 fps |
| Half-Life 2: VR Mod | OpenVR, Vulkan, foveation that follows your gaze | 17 December 2026: started and rendered five times out of five |

They apply whether the game is started from Steam or Threshold XR, with Steam open. In **Applications**, the line under the game says which settings the next start uses, and its **VR Settings** menu turns the recommendation or its foveation off.

If the game's launch options already choose Threshold XR's options, or you saved a Windows XR preset for it, yours are used and ours are turned off. Clear them to use the recommended ones. A single variable set there, such as `NOTPROTON_ENV_XRT_ASW`, replaces only that one.

Each option becomes its own entry in `plugins/threshold-xr-games.conf`, copied from the installed plugin and limited to the game, because one entry can't hold them all. They are rewritten when Threshold XR opens, when it starts the game, and when the plugin changes. Changing launch options in Steam therefore needs Threshold XR to be opened once before our entries follow.

### Trial games

A game marked `"trial": true` hasn't been confirmed in a headset with these settings. It is off, and only listed with developer options on, until someone turns on **Use Recommended Settings (Trial)**.

| Game | Settings | Still to confirm |
| --- | --- | --- |
| EXD - Extra Dimensional | DXMT, OpenVR, stronger foveation, started with its own OpenXR choice | It crashed with foveation on 14 December 2026 and hasn't been tried since |
| The Talos Principle VR | OpenVR, Vulkan, foveation, half eye resolution | Portals, and whether the frame rate holds over a long run |

### Games that need start arguments

An entry can't supply arguments, but two other things can:

- `steam_choice` names one of the game's own start choices in Steam. EXD's **OpenXR (DirectX 11)** choice carries all the arguments it needs. Threshold XR asks Steam for it; a player who starts EXD from Steam picks it there.
- `settings_file` adds lines to a script the game runs at startup. Talos needs `gfx_strAPI = "Vulkan"` in its `UserCfg.lua`. Our lines go first, so the player's own still win, and are taken out when the settings are turned off. Talos also remembers Vulkan in its saved settings, so it stays on Vulkan until changed in the game.

### Adding settings for a game

First play it in a headset with only launch options. Then list the same options in `vr-games.json`, and say in `tested` what you saw. To write the entries into a copy of a home folder, set `THRESHOLD_VR_GAMES_HOME` to it and run `swift test --filter writesEntriesIntoACopy`.
