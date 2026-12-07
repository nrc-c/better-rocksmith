Better Rocksmith
================

A Mac app for Rocksmith 2014 (the Steam version). It does three things to
the game, all from one window:

  - Audio input fix: play with any audio interface, not only the Real Tone Cable.
  - Custom songs: the game plays custom DLC (CDLC) made by the community.
  - Fast intro: the startup logos play faster (about 25 s down to 8 s).

It also has a song library: see every song you have, add new ones by
dropping the files on the window (PC songs are converted to Mac), fix a
custom song's title, artist, album, year or cover, and find duplicates.


WHAT YOU NEED
  - macOS 12 (Monterey) or newer.
  - Rocksmith 2014 Remastered from Steam, installed on this Mac.
  - Apple's Command Line Tools (free). If they're missing, the app tells you
    how to install them: open Terminal and run  xcode-select --install
  - An internet connection the first time you click Install: the app
    downloads RSBypass (for custom songs) from its author's GitHub page and
    keeps it. If the download doesn't work, the app lets you choose the
    RSBypass.zip file (version 1.9) yourself.


OPENING IT THE FIRST TIME
Better Rocksmith isn't from the App Store, so macOS asks before opening it.

  1. Move BRs.app to your Applications folder and double-click it.
  2. If macOS says it can't check the app, click Done (or Cancel).
  3. Open System Settings > Privacy & Security, scroll down and click
     "Open Anyway" next to the message about BRs. Confirm.

You only do this once. (On macOS 14 and older you can also right-click the
app and choose Open.)


USING IT
  1. Quit Rocksmith.
  2. Open Better Rocksmith and click Install. Fast intro has its own switch.
  3. Start Rocksmith from Steam as usual.

To add songs, drop the .psarc files on the Songs tab (or click +).
Custom songs: https://ignition4.customsforge.com

To undo everything, click Restore: the original game files come back from
the backup that Install made (the _backup folder in the game folder).

After Steam's "Verify integrity of game files" or a game update, open
Better Rocksmith and click Install again.

The About tab in the app explains how each part works.


CREDITS
  - RSBypass by aik002 (https://github.com/aik002/RSBypass), based on
    RSInjector-Mac by rscustom: makes custom songs play.
  - insert_dylib by Tyilo (https://github.com/Tyilo/insert_dylib).
  - RS Convert by glebb and pyrocksmith by 0x0L, which showed how a PC song
    becomes a Mac song.
  - CustomsForge and its Ignition library, where custom songs are shared.


Rocksmith 2014 is a Ubisoft game. Better Rocksmith is an unofficial fan
project, not affiliated with Ubisoft. Use it with your own copy of the game.
