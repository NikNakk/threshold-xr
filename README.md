# Threshold XR

Threshold XR sets up and runs VR on Apple Silicon Macs. It installs the software a PC VR headset needs on macOS, checks that everything works together, and starts your VR games.

> **Early release.** The PS VR2 is the headset it is tested with. There is no ready-made download yet, so for now you build the app yourself. The component sets it installs are marked experimental.

## What it does

- **Set Up** installs a matching set of components, checks each part and shows the next thing to do.
- **Home** shows whether the VR service and the headset are ready, and starts or stops the service.
- **Applications** lists your VR games and apps, including Steam's, and starts them in the headset.
- **VR Catalogue** shows which games in your Steam library have VR support or a VR mod.
- **Headset** covers the display, passthrough, play area, floor level, controllers and headset audio.
- **Settings** covers updates, the app itself and options for the VR service.

Games keep running if you quit Threshold XR. It works with no headset connected too.

## What you need

- A Mac with Apple Silicon and macOS 26 or later. macOS 14 and 15 should run [fewer games](docs/tested-games.md#macos-14-and-15), but we haven't tried them yet.
- A PS VR2 with its PC adapter, connected to the Mac by USB and as a display.
- Xcode 16 or later, to build the app.
- For Windows VR games: [Steam](https://store.steampowered.com/about/), [CrossOver](https://www.codeweavers.com/crossover) (paid, with a free trial), [NotProton](https://github.com/NotProtonNot/NotProton), [Rosetta](https://support.apple.com/en-us/102527) and Apple's command line tools, which come with Xcode. Set Up checks for each of these. Mac and Quest apps need none of these.

## Get started

[Getting started](docs/getting-started.md) goes through this step by step, and [tested games](docs/tested-games.md) lists what we've run. In short:

1. Build the app and open it:

   ```bash
   SKIP_HOME=1 scripts/make-app.zsh && open "build/Threshold XR.app"
   ```

2. Open **Set Up** and follow the steps. It opens by itself if something required is missing.
3. Connect the headset, then choose a game under **Applications**.

If something doesn't work, **Diagnostics** has the logs and a report you can copy into [an issue](https://github.com/NikNakk/threshold-xr/issues). Check it for personal details first.

## Windows VR games in Steam

Threshold XR adds a plugin to [NotProton](https://github.com/NotProtonNot/NotProton), which runs Windows games from the Mac version of Steam using CrossOver.

1. Install CrossOver and NotProton, and follow NotProton's own setup.
2. In Threshold XR, open **Set Up**, turn on **I want to play Windows VR games from Steam** and follow the steps.
3. Restart Steam once.
4. In Steam, open the game's **Properties → Compatibility** and pick your NotProton tool. Then turn on **OpenXR (Threshold XR)** under **Developer**. [Games we've tested](docs/game-setup.md#games-with-vr-of-their-own) don't need that last step: Threshold XR turns on their settings itself.

The current component set was tested with CrossOver 27.0.0.41428 and NotProton 1.3.1. You need at least CrossOver 26.3 and NotProton 1.3.0. To choose components yourself, see [components and Windows setup](docs/components.md).

## Flat games with a VR mod

For games we have tested, Threshold XR can add a VR mod to your Steam copy. In **Applications**, choose **Set Up VR…** beside the game. You then get **Play in VR** and **Play Flat**, with recommended settings filled in. The first mods aren't published yet; see [VR mods for flat games](docs/game-setup.md#vr-mods-for-flat-games).

Threshold XR can also play the Linux or Android version of some VR games straight from Steam, starting with SUPERHOT VR. Choose **Set Up…** beside the game; see [Linux and Android versions from Steam](docs/game-setup.md#linux-and-android-versions-from-steam).

## More documentation

- [Getting started, troubleshooting and removing Threshold XR](docs/getting-started.md)
- [Tested games](docs/tested-games.md)
- [Mac games](docs/native-games.md) and [headset audio](docs/headset-audio.md)
- [Setting up games: VR mods, Linux and Android versions, and recommended settings](docs/game-setup.md)
- [Components, stacks and going back to an earlier one](docs/components.md)
- [VR game catalogue](docs/vr-catalogue.md)
- [Developing Threshold XR](docs/development.md), [design](docs/design.md) and [release procedure](docs/distribution.md)
- [Command line overrides for Windows builds](docs/notproton-overrides.md) and [smoke test without a headset](docs/developer-smoke.md)

## Licence

Threshold XR is released under the [MIT License](LICENSE). A few parts come from other projects and keep their own licences: see [third-party notices](THIRD-PARTY-NOTICES.md).
