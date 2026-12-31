# Dynamic Bags

A GTA VI story mode mod for loot bags. Throw the bag you carry to your crew or straight into an open trunk, see it lie there, and merge half-full bags.

**Support my mods: [patreon.com/XmanStudios](https://www.patreon.com/cw/XmanStudios)**

## Features

- Throw your loot bag with one button. It stays visible from your hand to where it lands.
- Crew members catch it, and throw it back when you ask for it.
- Throw a bag into an open trunk. It counts in the game's own trunk counter, and you take it out with the game's own option.
- Stowed bags are visible in the trunk.
- Your crew picks up loot bags left nearby and loads them into an open trunk.
- Bags have weight. Heavier loot slows down whoever carries it and doesn't fly as far.
- Pick up a second bag and its loot goes into the one you carry, as far as it fits.
- Bag places for more than 130 of the game's vehicles. Others are measured when the trunk opens.

## Requirements

- Game build 1.0.2.1, offline story mode
- [ViceHook](https://github.com/0x000NULL/vicehook/releases) 0.31.0 or newer

## Installation

1. Install ViceHook and start the game once to see that it works.
2. Close the game.
3. Download `dynamic-bags-1.0.31.zip` from [Releases](../../releases) and drop it on ViceHook's `install.bat`. Don't unzip it first.

By hand: copy `BagRoom.asi` from the zip's `asi` folder into your mods folder, next to `ViceHook.dll`, and copy `scripts\dynamic-bags` into `mods\scripts`.

To remove it, delete `BagRoom.asi` and `scripts\dynamic-bags`.

## Controls

| | |
|---|---|
| Controller | L1 / LB |
| Keyboard | G or Page Down |

## Settings

- `scripts/dynamic-bags/loot.lua`: how much fits in one bag
- `scripts/dynamic-bags/settings.lua`: throw help at trunks, and the log

## What is in here

- `scripts/dynamic-bags`: the mod, in Lua. `main.lua` loads the rest, `mod.lua` ties it together.
- `plugin`: the source of `BagRoom.asi`, a small ViceHook plugin in C for what Lua can't do. It changes how the running game handles bags in memory, only on build 1.0.2.1, and never touches the game's files. `build.sh` builds it.

## Known limits

- Missions: bags go back to the game's own rules during missions. This has not been tested in a real mission yet.
- Some trunks are too small to show a bag. It is still stowed.

To report a problem, set `log = true` in `settings.lua`, do it again, and send `ViceHook.log` along.

## Credits

- Dynamic Bags by XmanStudios
- [ViceHook](https://github.com/0x000NULL/vicehook) by 0x000NULL: the script hook this mod runs on. It is not included.
- Rockstar Games: the bag, its animations and the vehicles. The mod plays the game's own animations. `curves.lua`, `picks.lua`, `downs.lua`, `stows.lua` and `places.lua` hold positions measured from the game's animations and vehicle models. No game files are included.

## License

All rights reserved. You can read the code and use the mod, but not reupload it or reuse it without permission. See [LICENSE](LICENSE).

Not affiliated with or endorsed by Rockstar Games or Take-Two Interactive.
