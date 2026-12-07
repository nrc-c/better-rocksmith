#!/bin/zsh
# brs.zsh - the windowless half of Better Rocksmith (BRs). The app (BRs.app)
# runs this script and shows what it prints. It combines the former RSAnyInput,
# RSBypass and RSFastIntro installers, and installs everything at once:
#
#   brs.zsh status  <Rocksmith2014 folder>
#   brs.zsh install <Rocksmith2014 folder> <fast intro: 0|1>
#   brs.zsh restore <Rocksmith2014 folder>
#   brs.zsh rsbypass <RSBypass.zip>   (a copy the user chose: kept if it's the official 1.9)
#
# Output: "key=value" lines (status) and "MSG text" (message for the user).
# Exit code: 0 = ok, 1 = error (nothing was changed unless the message says so).
#
# RULES
#  - Executable backup: taken whenever the executable is CLEAN (no mod).
#    A modded executable never goes into the backup.
#  - Install builds the new executable from the clean backup, in a temporary
#    copy: links RSAnyInput (patch_exe.py), then RSBypass (insert_dylib), and
#    only replaces the game's file if both links check out.
#  - RSBypass isn't shipped with the app (it has no license that allows it):
#    Install downloads the official RSBypass 1.9 release from aik002's GitHub,
#    checks its SHA-256, and keeps it in ~/Library/Application Support/Better
#    Rocksmith (not in Caches, which macOS may empty), so later installs work
#    even if the download goes away. If the download fails, the app lets the
#    user choose an RSBypass.zip, which must be that same official file.
#  - The executable is NOT re-signed (codesign): the original is unsigned and
#    runs that way; re-signing broke Steam's DRM in an earlier test.
#  - Fast intro only touches cache.psarc (its own backup: _backup/cache.psarc).
#  - Restore copies the original executable and cache.psarc back and deletes
#    both libraries.

emulate -L zsh
RES="${0:A:h}"
PY=/usr/bin/python3
SPEED=3          # intro 3x faster (tested). 20x froze the game while loading.

CMD="$1"; GAME="${2%/}"; WANT_FI="${3:-1}"
MACOS="$GAME/Rocksmith2014.app/Contents/MacOS"
EXE="$MACOS/Rocksmith2014"
CACHE="$GAME/cache.psarc"
BACKUP="$GAME/_backup"
AI=libRSAnyInput.dylib
BP=libRSBypass.dylib
INI=RSAnyInput.ini
RSB_URL=https://github.com/aik002/RSBypass/releases/download/1.9/RSBypass.zip
RSB_SHA=63d8f1f45496d8adf9d8f6cad5b8febe421f64053a76de2b1975972c75f20017
RSB_ZIP="$HOME/Library/Application Support/Better Rocksmith/RSBypass-1.9.zip"
RSB_OLD="$HOME/Library/Caches/local.brs.app/RSBypass-1.9.zip"   # where 1.0 kept it

msg()  { print -r -- "MSG ${1//$'\n'/\\n}"; }
fail() { msg "$1"; exit 1; }

has()      { [ -f "$1" ] && /usr/bin/otool -L "$1" 2>/dev/null | grep -q "$2"; }
is_clean() { [ -f "$1" ] && ! /usr/bin/otool -L "$1" 2>/dev/null | grep -qE "$AI|$BP"; }
running()  { pgrep -x Rocksmith2014 >/dev/null; }
# python3 only really exists with the Command Line Tools (without them,
# /usr/bin/python3 opens the installer prompt). Fast intro needs lzma.
has_py()   { /usr/bin/xcode-select -p >/dev/null 2>&1 && $PY -c 'import lzma' >/dev/null 2>&1; }
fi_state() { [ -f "$1" ] && $PY -I "$RES/fastintro.py" status "$1" 2>/dev/null; }  # original | patched <v> | unknown

exe_state() {
  [ -f "$EXE" ] || { print missing; return; }
  local a=0 b=0
  has "$EXE" "$AI" && a=1
  has "$EXE" "$BP" && b=1
  if   (( a && b )); then print installed
  elif (( a || b )); then print partial
  else                    print original
  fi
}

VERIFY="in Steam, right-click Rocksmith 2014 > Properties > Installed Files > Verify integrity of game files."
PY_HINT="The macOS Command Line Tools (python3) are missing. In Terminal, run:  xcode-select --install  then try again."

# --- RSBypass: the official 1.9 release, downloaded once ----------------------
sha_ok() { [ -f "$1" ] && [ "$(/usr/bin/shasum -a 256 "$1" | cut -d' ' -f1)" = "$RSB_SHA" ]; }
rsb_ok() { sha_ok "$RSB_ZIP"; }
rsb_get() {   # unpacks RSBypass into the folder $1; downloads it first if needed
  if ! rsb_ok && sha_ok "$RSB_OLD"; then mkdir -p "${RSB_ZIP:h}" && cp "$RSB_OLD" "$RSB_ZIP"; fi
  if ! rsb_ok; then
    mkdir -p "${RSB_ZIP:h}" || return 1
    /usr/bin/curl -fsSL --max-time 120 -o "$RSB_ZIP.part" "$RSB_URL" || { rm -f "$RSB_ZIP.part"; return 1; }
    mv -f "$RSB_ZIP.part" "$RSB_ZIP"
    rsb_ok || { rm -f "$RSB_ZIP"; return 2; }
  fi
  /usr/bin/unzip -q -o "$RSB_ZIP" -x '__MACOSX/*' -d "$1"
}

# --- rsbypass: keep a copy of RSBypass.zip that the user chose ----------------
if [ "$CMD" = rsbypass ]; then
  sha_ok "$2" || fail "That isn't the official RSBypass 1.9 file (RSBypass.zip from aik002's GitHub page), so it wasn't used."
  mkdir -p "${RSB_ZIP:h}" && cp "$2" "$RSB_ZIP.part" && mv -f "$RSB_ZIP.part" "$RSB_ZIP" \
    || fail "Couldn't save the RSBypass file."
  print ok=1
  exit 0
fi

# --- status -----------------------------------------------------------------
if [ "$CMD" = status ]; then
  if [ ! -f "$EXE" ]; then print game=0; exit 0; fi
  print game=1
  running && print running=1 || print running=0
  print exe=$(exe_state)
  [ -f "$BACKUP/Rocksmith2014" ] && is_clean "$BACKUP/Rocksmith2014" && print backup=1 || print backup=0
  if has_py; then
    print python=1
    st=$(fi_state "$CACHE"); print fastintro=${st%% *}
  else
    print python=0; print fastintro=unknown
  fi
  exit 0
fi

[ -f "$EXE" ] || fail "Rocksmith 2014 isn't in this folder."
running && fail "Quit Rocksmith first."

# --- fast intro (used by install and restore) -------------------------------
fi_install() {   # prints one result line; never aborts the rest
  local st; st=$(fi_state "$CACHE")
  case "$st" in
    patched*) print "Fast intro: already on."; return 0 ;;
    original) ;;
    *) print "Fast intro: this game version's cache.psarc isn't recognized, so it was left alone."; return 1 ;;
  esac
  # the current file is the original -> it becomes the backup (covers game updates)
  cp -p "$CACHE" "$BACKUP/.tmp.psarc" && mv -f "$BACKUP/.tmp.psarc" "$BACKUP/cache.psarc" \
    || { print "Fast intro: couldn't back up cache.psarc, so it was left alone."; return 1; }
  local tmp="$GAME/.cache.psarc.new"
  if ! $PY -I "$RES/fastintro.py" patch "$CACHE" "$tmp" "$SPEED" >/dev/null 2>&1 || [ ! -s "$tmp" ]; then
    rm -f "$tmp"; print "Fast intro: couldn't apply it, so it was left alone."; return 1
  fi
  mv -f "$tmp" "$CACHE" || { rm -f "$tmp"; print "Fast intro: couldn't write cache.psarc, so it was left alone."; return 1; }
  if [ "$(fi_state "$CACHE")" = "patched $SPEED" ]; then
    print "Fast intro: on (${SPEED}x)."
  else
    cp -p "$BACKUP/cache.psarc" "$CACHE"
    print "Fast intro: the final check failed, so the original was put back."; return 1
  fi
}

fi_restore() {
  local st; st=$(fi_state "$CACHE")
  case "$st" in
    original) return 0 ;;
    patched*)
      if [ -f "$BACKUP/cache.psarc" ] && [ "$(fi_state "$BACKUP/cache.psarc")" = original ]; then
        cp -p "$BACKUP/cache.psarc" "$GAME/.cache.psarc.new" && mv -f "$GAME/.cache.psarc.new" "$CACHE" \
          && { print "Fast intro: off."; return 0; }
        print "Fast intro: couldn't restore cache.psarc."; return 1
      fi
      print "Fast intro: no original backup found. To undo it, $VERIFY"; return 1 ;;
    *) return 0 ;;
  esac
}

# --- install ----------------------------------------------------------------
if [ "$CMD" = install ]; then
  has_py || fail "$PY_HINT"

  # Same library choice as RSBypass's official RUN_PATCH_RS.command.
  VER=$(/usr/bin/sw_vers -productVersion)
  MAJ=${VER%%.*}
  ARM=$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || echo 0)
  if   (( MAJ >= 14 ));             then DIR=Sonoma
  elif [ "$ARM" = "1" ];            then DIR=ARM
  else                                   DIR=x64      # (the app itself needs macOS 12 or newer)
  fi
  for f in "$AI" "$INI" patch_exe.py fastintro.py; do
    [ -f "$RES/$f" ] || fail "Better Rocksmith is missing one of its files ($f). Download it again."
  done
  RSB=$(mktemp -d) || fail "Couldn't create a temporary folder."
  trap 'rm -rf "$RSB"' EXIT
  rsb_get "$RSB"; case $? in
    0) ;;
    2) print need_rsbypass=mismatch; fail "The RSBypass download didn't match the official release, so it wasn't used. Nothing was changed." ;;
    *) print need_rsbypass=download; fail "Couldn't download RSBypass (custom songs) from GitHub. Check your internet connection and try again. Nothing was changed." ;;
  esac
  [ -f "$RSB/$DIR/$BP" ] && [ -f "$RSB/insert_dylib" ] || fail "The RSBypass download is missing a file. Nothing was changed."

  # 1) executable backup: only when it is clean
  mkdir -p "$BACKUP" || fail "Better Rocksmith can't write to the game folder."
  if is_clean "$EXE"; then
    cp -p "$EXE" "$BACKUP/.tmp.exe" && mv -f "$BACKUP/.tmp.exe" "$BACKUP/Rocksmith2014" \
      || fail "Couldn't back up the game executable. Nothing was changed."
  elif ! is_clean "$BACKUP/Rocksmith2014"; then
    fail "The game already has a mod and there's no clean backup, so nothing was changed.

To start fresh, $VERIFY Then click Install in Better Rocksmith."
  fi

  # 2) libraries into the game folder (insert_dylib needs the file to exist)
  { cp "$RES/$AI" "$MACOS/.tmp.dylib" && mv -f "$MACOS/.tmp.dylib" "$MACOS/$AI" \
    && cp "$RSB/$DIR/$BP" "$MACOS/.tmp.dylib" && mv -f "$MACOS/.tmp.dylib" "$MACOS/$BP"; } \
    || fail "Couldn't copy the libraries into the game folder. The executable wasn't changed."
  /usr/bin/xattr -c "$MACOS/$AI" "$MACOS/$BP" 2>/dev/null
  [ -f "$GAME/$INI" ] || cp "$RES/$INI" "$GAME/$INI"

  # 3) new executable, built in a copy of the original
  TMP="$MACOS/.brs.tmp.exe"
  cp -p "$BACKUP/Rocksmith2014" "$TMP" || fail "Couldn't prepare the executable. Nothing was changed."
  OUT=$($PY -I "$RES/patch_exe.py" "$TMP" 2>&1) \
    || { rm -f "$TMP"; fail "Couldn't link the audio input fix. The executable wasn't changed.

Details: ${OUT[1,300]}"; }
  TMPD=$(mktemp -d) || { rm -f "$TMP"; fail "Couldn't create a temporary folder."; }
  cp "$RSB/insert_dylib" "$TMPD/insert_dylib" && /usr/bin/xattr -c "$TMPD/insert_dylib" 2>/dev/null
  chmod +x "$TMPD/insert_dylib"
  OUT=$("$TMPD/insert_dylib" --all-yes --inplace "$MACOS/$BP" "$TMP" </dev/null 2>&1)
  rm -rf "$TMPD"
  if ! has "$TMP" "$AI" || ! has "$TMP" "$BP"; then
    rm -f "$TMP"
    fail "Couldn't link custom songs. The executable wasn't changed.

Details: ${OUT[1,300]}"
  fi
  mv -f "$TMP" "$EXE" || { rm -f "$TMP"; fail "Couldn't write the game executable."; }

  # 4) fast intro (optional)
  if [ "$WANT_FI" = 1 ]; then FI=$(fi_install); else FI=$(fi_restore); fi

  SUMMARY="Audio input fix and custom songs are on (RSBypass library: $DIR)."
  [ -n "$FI" ] && SUMMARY="$SUMMARY $FI"
  msg "$SUMMARY"
  exit 0
fi

# --- restore original -------------------------------------------------------
if [ "$CMD" = restore ]; then
  NOTES=()
  if is_clean "$EXE"; then
    rm -f "$MACOS/$AI" "$MACOS/$BP"
  elif is_clean "$BACKUP/Rocksmith2014"; then
    cp -p "$BACKUP/Rocksmith2014" "$MACOS/.brs.tmp.exe" && mv -f "$MACOS/.brs.tmp.exe" "$EXE" \
      || fail "Couldn't restore the executable. Check the game folder's permissions."
    rm -f "$MACOS/$AI" "$MACOS/$BP"
  else
    # no clean backup: keep the libraries (the executable still loads them)
    fail "There's no clean backup of the executable, so nothing was changed.

To get the original back, $VERIFY"
  fi
  if has_py; then FI=$(fi_restore) || RC=1; [ -n "$FI" ] && NOTES+=("$FI"); fi
  msg "The game is back to its original files.${NOTES:+ ${NOTES[*]}} The _backup folder and your audio settings (RSAnyInput.ini) were kept."
  exit ${RC:-0}
fi

fail "Unknown command: $CMD"
