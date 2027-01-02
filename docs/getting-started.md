# Getting started

This guide takes you from a new installation to your first VR game. You don't need any developer knowledge, except to build the app until there is a ready-made download.

## 1. Check what you need

- A Mac with Apple Silicon and macOS 26 or later. macOS 14 and 15 should run [fewer games](tested-games.md#macos-14-and-15), but we haven't tried them yet.
- A PlayStation VR2 and its PC adapter. It is the only headset Threshold XR is tested with.
- A game from the [tested games](tested-games.md). Others may work, but these are the ones we've tried.

Only Windows games need more:

| You need | Where to get it |
| --- | --- |
| Steam for Mac | [Steam](https://store.steampowered.com/about/) |
| CrossOver 26.3 or later | [CodeWeavers](https://www.codeweavers.com/crossover). It is paid, with a free trial |
| NotProton 1.3.0 or later | [NotProton](https://github.com/NotProtonNot/NotProton/releases) |
| Rosetta and Apple's command line tools | Set Up helps you install both |

## 2. Install Threshold XR

There is no download yet. To build the app, install Xcode 16 or later, download this repository and run this in its folder:

```bash
SKIP_HOME=1 scripts/make-app.zsh && open "build/Threshold XR.app"
```

Then drag **Threshold XR** from the `build` folder to Applications.

## 3. Follow Set Up

**Set Up** opens by itself when something required is missing. It lists each part and shows a button for what to do next.

1. Beside **VR components**, choose **Install…**. If there is no stable set yet, choose **Use Experimental** first.
2. Beside **Default VR runtime**, choose **Use Threshold XR** if it asks.
3. Beside **Your eye height**, enter the distance from the floor to your eyes, about 11 cm less than your height. Games use it to find the floor.
4. For Windows games, turn on **I want to play Windows VR games from Steam** and work through the extra steps. Restart Steam at the end.

You can finish setup without the headset.

## 4. Connect the headset

Connect the PS VR2 through its PC adapter: USB and the display connection both have to reach the Mac. **Home** says **Ready to Play** when everything is in place. The VR service starts by itself when a game needs it.

The Pico Neo 3 Link and Oculus Rift S are experimental: we have written support for them but not yet tried it on the headsets. Both need DisplayPort and USB. macOS hides the Rift S's display until you choose **Show Display…** on the **Headset** page, which needs an administrator's password. The Rift S finds your head and controllers with its own cameras, so your Mac asks whether Monado may use the camera. It may ask again after an update. If you don't allow it, games can tell which way your head and controllers point, but not where they are.

A Pico Neo 3 or a Quest can also play over Wi-Fi, which is experimental too: we have only tried it with a pretend headset. Put the ALVR app, version 20.14.1, on the headset. Then, on the **Headset** page:

1. Turn on **Play over Wi-Fi** and save.
2. Choose **Look for Headsets**, and open ALVR on the headset. If your Mac asks whether Monado may find devices on your network, allow it.
3. When the headset's name appears, choose **Allow**.

Sound comes from your Mac, because it can't be sent to the headset yet. Close other copies of ALVR on your Mac first.

The **Headset** page has the brightness, refresh rate, passthrough, play area and sound. If the controllers feel slightly out of place, choose **Calibrate Controllers** there.

## 5. Play

Open **Applications** and look at the button beside your game:

| Button | What it does |
| --- | --- |
| **Launch** | Starts the game |
| **Set Up…** | Prepares a Linux or Android version, which Steam then downloads. If Steam is open, it restarts |
| **Set Up VR…** | Adds a VR mod to a game that isn't in VR |
| **Play in VR** and **Play Flat** | Start a game that has a VR mod either way |

For a Windows game that isn't on the tested list, open its **Properties → Compatibility** in Steam, choose your NotProton tool, then turn on **OpenXR (Threshold XR)** under **Developer**.

## If something goes wrong

- **The headset isn't found.** Check both connections and the adapter's power, then look at **Home** again.
- **A game doesn't appear in the headset.** Quit it, make sure **Home** says **Ready to Play**, and start it again.
- **A Windows game stopped working after an update.** Open **Set Up**. It says if CrossOver, NotProton or our plugin no longer match.
- **A new set of components made things worse.** Under **Components**, choose **Roll Back or Switch Stack…**.
- **Still stuck?** Choose **Copy Report** under **Diagnostics**, check it for personal details, and [report the problem](https://github.com/NikNakk/threshold-xr/issues).

## Removing Threshold XR

1. Under **Applications**, use **Remove Mod…** and **Stop Using…** for any game you set up. This puts the game and Steam back as they were.
2. If you want to keep saves from Android games, copy `~/Library/Application Support/Threshold XR/Backups/Saves` somewhere else.
3. Quit your VR games, Steam, NotProton and Threshold XR.
4. In Finder, choose **Go → Go to Folder…** and move these to the Bin, if they are there:

   | What | Where |
   | --- | --- |
   | The VR service | `org.freedesktop.monado.service.plist` and `org.freedesktop.monado.client-environment.plist` in `~/Library/LaunchAgents` |
   | The default VR runtime | `active_runtime.json` and `active_runtime.aarch64.json` in `~/.config/openxr/1` |
   | The NotProton plugin | Files starting with `threshold-xr` in `~/Library/Application Support/notproton/plugins` and `~/Library/Application Support/notproton/variants` |
   | Components, settings, Android and Mac VR saves | `~/Library/Application Support/Threshold XR` |
   | Logs | `Threshold XR`, `ThresholdXR` and `Monado` in `~/Library/Logs` |

5. Move the app to the Bin and restart the Mac.

If you chose to use Threshold XR for every user on the Mac, also remove `active_runtime.json` and `active_runtime.aarch64.json` from `/usr/local/share/openxr/1`.
