# 🎵 MaliMusicPlayer

![Version](https://img.shields.io/badge/version-1.3.2-8a4fd0) ![WoW Forever](https://img.shields.io/badge/WoW-Forever-4a2a5e) ![License: MIT](https://img.shields.io/badge/license-MIT-1f7a45)

**Your music. Your adventures. Your soundtrack.**

Swap WoW's background music for your own MP3 collection, or dive into the game's own soundtrack: capital themes, zone music, dungeon scores and tavern tunes, all sorted and ready to play. 🎧

A full player when you want it, a slim compact bar when you don't, and a look you can make your own.

## 🙋 Who's it for?

Anyone with a music collection they'd love to quest to. And anyone who's ever wanted the Ironforge theme without flying to Ironforge. 🍺

<p align="center"><img src="docs/screenshots/game-music.png" alt="MaliMusicPlayer playing the game's own music"></p>

## ✨ Features

- 💿 **Your own music, built in.** Got MP3s? Drop them in and they play right inside the game. Shuffle, loop a favorite, and no extra app running in the background.
- 🧭 **Minimap button** and **/mmp** to pop it open anytime.
- 🔎 **Instant search.** Type a track, a place or a category and the list follows along.

- 🗺️ **Game Music browser** *(WoW Forever)*. More than 400 of the game's music tracks, organized into Capitals, World Zones, Dungeons & Raids, Taverns & Inns and more. Intros and stingers sit right where they belong.

- 📻 **Compact player.** A slim bar with the track, time, progress and controls. Drag the corner to size it.

<p align="center"><img src="docs/screenshots/compact-player.png" alt="Compact player"></p>

- 🎨 **Themes.** 12 color presets, from the default warlock Soulstone to Jazz 92 and Rave 99, plus your own saved color profiles, with a live preview as you tweak. Each flavor brings its own color sweep to the progress bar.

<p align="center"><img src="docs/screenshots/flavor.png" alt="Flavor tab on Rave 99"></p>

## 🚀 Getting started

1. **Install it** with the CurseForge app. By hand, drop the **MaliMusicPlayer** folder into your game's **AddOns** folder.
2. **Add your MP3s** to **Interface/AddOns/MaliMusic/mp3**. Create the **MaliMusic** and **mp3** folders if they aren't there yet. Subfolders are fine.
3. **Run the updater** from the **MaliMusicPlayer** folder:
   - 🪟 **Windows:** double-click **UpdateLibrary.cmd**
   - 🍎 **macOS:** double-click **UpdateLibrary.command** (first time, right-click it and choose **Open**)
   - 🐧 **Linux:** run **./UpdateLibrary.sh**
4. **Play.** Restart WoW, make sure **MaliMusic** is enabled in the AddOns list, and type **/mmp**. 🎶

Game Music needs no setup at all.

### 🛡️ Your music is safe from updates

Add-on managers replace the whole **MaliMusicPlayer** folder on every update, so your music and playlist live next door in **MaliMusic**, which updates never touch.

```text
Interface/AddOns/
├── MaliMusicPlayer/   ← the add-on (updates replace this)
└── MaliMusic/         ← yours, never touched by updates
    ├── mp3/           ← your music
    └── Library.lua    ← your playlist
```

Coming from a version before 1.0.1? Those kept music in **MaliMusicPlayer/mp3**, so back it up before updating, then move it into **MaliMusic/mp3** and run the updater.

WoW can't scan folders on its own, so run the updater whenever you add, remove or rename music. The macOS and Linux updaters only need Python 3.8 or newer, and **GenerateLibrary.py** works on Windows too.

## 🎛️ Everyday use

**Add MP3s → Run the updater →** **/reload** **→ Play**

- Added new songs? Run the updater, then type **/reload**. No need to restart WoW.
- Songs missing? Run the updater again and type **/reload**.
- The player uses WoW's music channel, so keep music on with the volume up. If it's off, the speaker button turns red; click it to switch music back on.
- Song titles in Chinese, Japanese or Korean show in WoW's own font, since Inter doesn't include those characters.

### Game Music tips

- Click a category or place to open it. The player remembers what you left open.
- Previous, Next, Shuffle and Repeat stay within the place you're listening to, like a mini playlist.
- Shared themes like Forest, Jungle and Mystery appear under every place that uses them.

### Slash commands

| Command | What it does |
| --- | --- |
| **/mmp** | Open or close the player |
| **/mmp full** · **/mmp compact** | Open the full or compact player |
| **/mmp game** | Open the Game Music tab |
| **/mmp play** · **/mmp stop** · **/mmp next** · **/mmp prev** | Playback controls |
| **/mmpdiag on** · **off** · **status** · **dump** | Audio diagnostics for bug reports |
| **/mmpdiag fonts** | Lists any text that isn't drawing, for bug reports |

**Minimap button:** left-click for the full player, right-click for the compact player, drag to move it.

## ❓ Why no pause or seek?

WoW lets add-ons start and stop sounds, but not pause them or skip to a position. So **Stop** ends a track and **Play** starts it from the top.

💜 Part of the **Mali family** of addons for WoW Forever, alongside [Mali Fishing](https://www.curseforge.com/wow/addons/malifishing), [Mali's Tavern](https://www.curseforge.com/wow/addons/malitavern), [Mali Shards](https://www.curseforge.com/wow/addons/malishards) and [Mali Auto Open](https://www.curseforge.com/wow/addons/maliautoopen).

## 🙏 Thanks

- 🧭 **[wago.tools](https://wago.tools/)**, for its game data exports. The Game Music list was built from them.
- 🔤 **[The Inter typeface](https://rsms.me/inter/)**, by Rasmus Andersson.

The typeface is under the [SIL Open Font License](https://openfontlicense.org/).

Game music and a few textures from the game client are © Blizzard Entertainment. The add-on doesn't include any of Blizzard's audio. It plays the music that's already in your game.

MaliMusicPlayer is a fan-made add-on, not affiliated with or endorsed by Blizzard Entertainment.

## 🔓 Open source

MaliMusicPlayer is open source under the MIT license. If you're making an addon of your own, you're welcome to learn from the code or build on it. If you do, a nod in my direction is always appreciated.

The license covers MaliMusicPlayer's own code, icons and sounds, not your music or the game's.
