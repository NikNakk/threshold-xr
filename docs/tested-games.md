# Tested games

These are the games we have run ourselves on a PS VR2. A game that isn't listed may still work. The app's **VR Catalogue** shows which games in your Steam library have VR support or a VR mod, and the full test records are in [`catalogue/compatibility`](../catalogue/compatibility).

Results come from the developer's own Mac. Yours may run slower or faster.

## Ready to try

Threshold XR uses the right settings for these by itself.

| Game | Version | What we saw |
| --- | --- | --- |
| SUPERHOT VR | Android, from Steam | Played through a session at about 86 fps. Needs a newer component set than the one published now |
| Google Earth VR | Windows | Five minutes at a steady 60 fps. Needs CrossOver 26.3 |
| Half-Life 2: VR Mod | Windows | Started and rendered five times out of five. A longer session is still to be done |

## Still being tested

These need **Show developer options** turned on in Settings.

| Game | Version | What to expect |
| --- | --- | --- |
| Pistol Whip | Android, from Steam | Playable, about 72 to 75 fps. The sound broke up; a fix is made but not yet heard in a headset |
| Half-Life: Alyx | Linux, from Steam | Long sessions at about 84 fps with our own copy. Steam's Play button is still to be tried in a headset. Some characters' eyes look wrong |
| EXD - Extra Dimensional | Windows | Played at length in November, then crashed in December with foveation on |
| The Talos Principle VR | Windows | Playable, but portals show artefacts and the frame rate can fall over a long run |
| Viewfinder | Windows, with our VR mod | Playable. The mod isn't published yet |
| Return of the Obra Dinn | Mac, with a VR mod | The mod can't be published until its original author agrees |

## macOS 14 and 15

We've only run Threshold XR on macOS 27 so far. On macOS 14 and 15 it uses a different graphics driver, MoltenVK, which can't run every game:

| Kind of game | macOS 14 and 15 | macOS 26 or later |
| --- | --- | --- |
| Mac games | Should work | Yes |
| Windows games that use DirectX 11, such as Viewfinder and EXD | Should work | Yes |
| Windows games that use Vulkan or OpenGL, such as Google Earth VR, Half-Life 2: VR Mod and The Talos Principle VR | No | Yes |
| Linux and Android versions, such as Half-Life: Alyx and SUPERHOT VR | No | Yes |

The app says so for the games it sets up itself. Other Steam games can still show **Launch** even if they won't work. If you update macOS after setting up, open **Set Up** and install the VR components again.

[Setting up games](game-setup.md) explains how each kind is set up.
