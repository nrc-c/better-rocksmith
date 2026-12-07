<p align="center"><img src="docs/logo.png" width="128" alt="Better Rocksmith logo"></p>

<h1 align="center">Better Rocksmith</h1>

<p align="center">A Mac app for <i>Rocksmith 2014</i>: any audio interface, custom songs, a faster startup and a song library, in one window.</p>

<p align="center"><a href="../../releases/latest"><b>Download the latest version</b></a> · macOS 12 or newer · Rocksmith 2014 Remastered (Steam) · Free</p>

<p align="center"><img src="docs/install.png" width="600" alt="Install tab"></p>

## What it does

- **Audio input fix.** The game normally accepts only the Real Tone Cable. Better Rocksmith makes your audio interface look like the cable to the game. It finds the interface by itself, converts the audio to 48 kHz in real time when the interface can't run at that rate, and ignores the Mac's built-in microphone. You can also pick the interface, the input channel and the sound output.
- **Custom songs.** Community-made songs (CDLC) load and play, using [RSBypass](https://github.com/aik002/RSBypass) by aik002.
- **Fast intro.** The startup logos play three times faster: about 8 seconds to the first screen instead of 25. Optional.

**Install** turns on the first two; **Restore** puts the original game files back.

## Song library

<p align="center"><img src="docs/songs.png" width="600" alt="Songs tab"></p>

- Every song in one list: custom songs, official DLC and the songs that come with the game. Search, filter by kind, sort by artist, title or date added.
- Drop `.psarc` files on the window to add them. PC song files (`_p.psarc`) are converted to the Mac format.
- Fix a custom song's title, artist, album, year or cover. The change is written into the song file, so the game shows it too.
- Songs that are in two files, and files that can't be read, are collected under **Needs revision**.

<p align="center"><img src="docs/pc-to-mac.png" width="400" alt="Adding a PC song"> <img src="docs/edit-song.png" width="400" alt="Editing a song"></p>

## Installing

1. Download `Better Rocksmith.zip` from the [latest release](../../releases/latest) and unzip it.
2. Move `BRs.app` to your Applications folder and open it.
3. macOS blocks it the first time, because it isn't from the App Store or signed with a paid Apple developer account. Open **System Settings › Privacy & Security**, scroll down and click **Open Anyway**.
4. Quit Rocksmith, click **Install**, and start the game from Steam as usual.

You also need Apple's free Command Line Tools (the app explains how to get them if they're missing) and an internet connection the first time you click Install, to download RSBypass.

After a game update or Steam's *Verify integrity of game files*, open Better Rocksmith and click Install again.

## How it works

The *About* tab in the app explains each part in detail ([About.md](recursos/About.md)). In short:

- **Install** backs up the clean game executable and `cache.psarc` to `Rocksmith2014/_backup`, builds the modified executable in a copy, links the audio fix and RSBypass to it, and only replaces the game's file if both links check out. The executable isn't re-signed.
- **RSBypass** isn't included in this repository or in the app: on the first Install the app downloads the official 1.9 release from aik002's GitHub, checks its SHA-256, and keeps it in `~/Library/Application Support/Better Rocksmith`. If the download fails, the app offers to use an `RSBypass.zip` the user already has, after checking that it's the same official file.
- **Fast intro** changes one number, the intro's playback speed, in `cache.psarc`.
- **Songs**: `.psarc` files are read, converted and edited in Swift (AES index, zlib blocks, manifests, DXT1 album art). Song files are only written when you convert or edit one, and every new file is read back and checked first.

## Building from source

Needs the Command Line Tools and macOS 14 or newer to build (the app itself runs on macOS 12).

```sh
./build.zsh                     # app + zip in ../compartilhar/
rsanyinput/build_dylib.zsh      # only after changing the audio fix (rsanyinput.c)
```

| Path | What it is |
|---|---|
| `BRs.swift` | The window, the Install and About tabs, dialogs, audio settings |
| `Songs.swift` | The Songs tab: `.psarc` reader and writer, PC-to-Mac converter, song editor, DXT1 encoder |
| `recursos/` | Copied into the app: the installer (`brs.zsh`), the audio fix library, `patch_exe.py`, `fastintro.py`, `About.md` |
| `rsanyinput/` | Source and tests of the audio fix library |
| `icone/` | The logo and the app icon (SVG) |
| `dist/README.txt` | The read-me that goes in the zip |
| `publicar.zsh` | Builds and publishes a GitHub release |

## Credits

- [RSBypass](https://github.com/aik002/RSBypass) by aik002, based on [RSInjector-Mac](https://github.com/rscustom/RSInjector-Mac) by rscustom: makes custom songs play. Downloaded from its author's release, not redistributed.
- [insert_dylib](https://github.com/Tyilo/insert_dylib) by Tyilo (comes with RSBypass): links RSBypass to the game.
- [RS Convert](https://github.com/glebb/rocksmithconvert) by glebb and [pyrocksmith](https://github.com/0x0L/rocksmith) by 0x0L, which showed how a PC song becomes a Mac song.
- [CustomsForge](https://customsforge.com) and its [Ignition](https://ignition4.customsforge.com) library, where custom songs are shared.

## License

The code in this repository is under the [MIT License](LICENSE). RSBypass belongs to its author and is not part of this repository.

*Rocksmith 2014 is a Ubisoft game. Better Rocksmith is an unofficial fan project, not affiliated with Ubisoft. Use it with your own copy of the game.*
