# Getting started

*Rocksmith 2014* is a Ubisoft game that teaches guitar and bass with a real instrument. You plug the instrument into the computer, play along with songs, and the game listens. In October 2023, Ubisoft removed it from all digital stores because the game's music licenses had expired.

***Better Rocksmith*** brings two *real* improvements and one small quality-of-life change to the Mac version of the game:

- **Audio input fix**: the game normally works only with the Real Tone Cable, this fix makes it accept common audio interfaces as a proper input.
- **Custom songs**: the game normally accepts only the songs it comes with and the official DLC, this fix makes it accept custom DLC songs made by the community (CDLC) too.
- **Fast intro**: the game normally takes about 25 seconds just to reach the first "press enter to play" screen, this fix plays the startup logos faster, dropping the delay to 8 seconds.

In the *Install* tab, click **Install** to turn on the first two. **Fast intro** has its own switch. **Restore** puts the game back as it was before the modifications.

***Better Rocksmith*** also makes it easier to add and manage all your songs, from the game, official DLC or custom, in the *Songs* tab:

- **Song library**: the game's own song list isn't very friendly to use, the *Songs* tab shows all your songs easily, you can search it, show or hide *Custom*, *DLC* and original *Game* songs, and sort it.
- **PC to Mac conversion**: each version of the game reads only its own song files (the Mac game reads files that end in `_m.psarc`, and the PC game reads `_p.psarc`), ***Better Rocksmith*** has a built-in converter so you don't need to worry about it.
- **Song editing**: if a custom song comes with the wrong title, artist, album, year or cover, click the pencil on it in the *Songs* tab and fix it. The game shows the changes too.

To add songs, drop the files on the *Songs* tab, or click **+** there or on the **Custom songs** card in the *Install* tab.

Have fun!!!

# Getting songs

[CustomsForge Ignition](https://ignition4.customsforge.com) is the community's library of custom songs, with tens of thousands of them.

To add a song to your library:

1. Find the song on the Ignition website.
2. Download the song's file.
3. Drop the file on the *Songs* tab, or click **+** there or on the **Custom songs** card in the *Install* tab.
4. If the song is a Mac song file it goes straight into your library, if it is a PC song file ***Better Rocksmith*** asks if you want to **Convert and add to library** or not.
5. Done!

*Rocksmith 2014* reads the dlc folder when it starts. If the game is open, restart it to see the new songs.

# Good to know

- Steam's *Verify integrity of game files* and game updates put the original files back. If that happens, open ***Better Rocksmith*** and click **Install** again.
- ***Better Rocksmith*** needs the macOS Command Line Tools for python3. If they're missing, run `xcode-select --install` in Terminal.
- Bluetooth devices may add audio delay, which can affect the gameplay experience.

# Credits

- [RSBypass](https://github.com/aik002/RSBypass) by [aik002](https://github.com/aik002), which makes custom songs play. It's based on [RSInjector-Mac](https://github.com/rscustom/RSInjector-Mac) by [rscustom](https://github.com/rscustom).
- [insert_dylib](https://github.com/Tyilo/insert_dylib) by [Tyilo](https://github.com/Tyilo), which links RSBypass to the game.
- [CustomsForge](https://customsforge.com) and its [Ignition](https://ignition4.customsforge.com) library, where custom songs are shared.
- [RS Convert](https://github.com/glebb/rocksmithconvert) by [glebb](https://github.com/glebb) and [pyrocksmith](https://github.com/0x0L/rocksmith) by [0x0L](https://github.com/0x0L), which showed how a PC song becomes a Mac song.

# How it works

## Audio input fix (RSAnyInput)

Rocksmith only accepts the Real Tone Cable: a USB input running at 48 kHz. The audio input fix lets the game use any audio interface instead. If the interface can't run at 48 kHz, the audio is converted in real time. With no interface plugged in, the game gets no input and asks for the cable.

The fix is a library (`libRSAnyInput.dylib`) that the game loads at launch. It sits between Rocksmith and the macOS audio system and makes your interface look like the Real Tone Cable.

It also keeps the game from picking up the wrong input, such as the Mac's built-in microphone. By default it finds your external interface by itself. To choose the interface, the input channel or the sound output yourself, click the gear on the **Audio input fix** card in the *Install* tab. Your choices are saved to `RSAnyInput.ini` in the game folder, and each session is logged to `~/Library/Logs/RSAnyInput.log`.

## Custom songs (RSBypass)

Custom DLC songs made by the community show up in the game as a proper DLC song but never finish loading, because Rocksmith only plays songs signed by Ubisoft. Each time the game starts, RSBypass finds that signature check in memory and switches it off. Song files aren't modified.

The first time you click **Install**, ***Better Rocksmith*** downloads the official [RSBypass 1.9](https://github.com/aik002/RSBypass) release from aik002's GitHub, checks that it's exactly that release, and picks the right library for your macOS version and processor, the same way the official RSBypass installer does.

## Fast intro (RSFastIntro)

Fast intro plays the same startup logos, in the same order, three times faster, dropping the intro duration from 25 to 8 seconds. It changes one number, the playback speed of the intro animation, inside the game's `cache.psarc` file. The game executable isn't modified.

## Song library (Songs tab)

Each DLC song is a `.psarc` file in the game's dlc folder. The songs that come with the game are all in one file, `songs.psarc`, in the game folder. ***Better Rocksmith*** opens each file the way the game does it, decrypting the file's index, then reads only the song's manifests (title, artist, album, year, length and parts) and the album art. Song files aren't modified.

Official DLC has no `toolkit.version` file (the note the song tools add to custom songs), so it's marked *Official DLC*. Steam installs each official song twice, one file for Mac (`_m`) and one for PC (`_p`). PC files aren't listed, since the Mac game ignores them. The songs from `songs.psarc` are marked *Original song*. That file also holds a few test songs Ubisoft never released, and those aren't listed.

The filter button in the search field shows or hides *Custom DLC*, *Official DLC* and *Original songs*, and sorts the list by artist, title or most recent.

A song marked *Duplicate* is in two or more files, and a song marked *Error* is a file ***Better Rocksmith*** couldn't properly read. The tag **Needs revision** in the filter shows only these songs, so you can review them all at once. The details of each song say what's wrong.

The file with the songs from the first *Rocksmith* (`rs1compatibilitydlc`) isn't listed. It holds the charts and album art of 143 songs from the first game, but no audio. *Rocksmith 2014* only unlocks the ones you bought.

What was read is kept in `~/Library/Caches/local.brs.app`, so the tab opens right away. A file is read again only when it changes.

## PC to Mac conversion

A PC song and a Mac song hold the same audio, album art and charts. Three things differ: the folder names inside the file, the song data, which is encrypted with a different key on each platform, and a small index file that tags each part for its platform.

To convert, ***Better Rocksmith*** decrypts the song data with the PC key and encrypts it again with the Mac key, renames the folders and updates the index. Then it writes a new `_m.psarc` file and reads it back to check every part before putting it in the dlc folder. The PC file is never changed.

## Editing songs

The pencil on a custom song opens a form with its title, artist, album, year and album art. **Save** writes the changes into the song's file, so the game shows them too. Only those values change, in the song's manifests and header file. The rest of the file stays exactly as it was.

A new cover can be any picture. It's cropped to a square from the center and saved in the three sizes the game uses (64, 128 and 256 pixels), in the same format as the official songs.

The edited file is read back and checked before it replaces the old one, and it keeps its *Added* date. Official DLC and the songs that come with the game can't be edited, so their files stay as Ubisoft made them.

## The Install and Restore buttons

Before changing anything, **Install** copies the original executable and `cache.psarc` into a `_backup` folder inside the game folder. It only backs up files that have no mods in them, so the backup stays clean even if you click **Install** twice.

**Install** then builds a new executable from that clean copy, links both libraries to it, and checks the result before replacing the game's file. If a step fails, the game is left as it was.

**Restore** copies both files back from `_backup` and deletes the two libraries. Your audio settings stay in `RSAnyInput.ini` for the next time you click **Install**.
