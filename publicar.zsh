#!/bin/zsh
# Publishes Better Rocksmith on GitHub, in one go:
#   1. builds the app (build.zsh)
#   2. saves the code in git and sends it to GitHub (creates the repository
#      the first time, public, named better-rocksmith)
#   3. creates the release v<VERSION> with "Better Rocksmith.zip" attached,
#      using release-notes/v<VERSION>.md as its text
#
# Once, before the first run:   brew install gh   and   gh auth login
# New version: change VERSION, write release-notes/v<VERSION>.md, run this again.
# Same version again: it offers to update that release (code, tag and zip).
# Usage:  ./publicar.zsh ["commit message"]
set -e
SRC="${0:A:h}"; cd "$SRC"
REPO=better-rocksmith
VERSION=$(<VERSION); TAG="v$VERSION"
ZIP="${SRC:h}/compartilhar/Better Rocksmith.zip"
NOTES="release-notes/$TAG.md"
MSG="${1:-Better Rocksmith $VERSION}"

command -v gh >/dev/null || { echo "GitHub CLI missing. Run:  brew install gh"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Not logged in to GitHub. Run:  gh auth login"; exit 1; }
[ -f "$NOTES" ] || { echo "Write the release text first: $NOTES"; exit 1; }
LOGIN=$(gh api user --jq .login); UID_GH=$(gh api user --jq .id)

UPDATE=0
if git rev-parse --git-dir >/dev/null 2>&1 && git remote get-url origin >/dev/null 2>&1 \
   && gh release view "$TAG" >/dev/null 2>&1; then
  UPDATE=1
  echo "Release $TAG is already on GitHub."
  echo "For a new version, change VERSION and add release-notes/v<new>.md, then run this again."
  read -q "?Or update $TAG itself with the current code and app? [y/N] " || { echo; echo "Nothing was changed."; exit 1; }
else
  echo "About to publish Better Rocksmith $VERSION as github.com/$LOGIN/$REPO (public)."
  read -q "?Continue? [y/N] " || { echo; echo "Nothing was published."; exit 1; }
fi
echo

echo "== Building"
./build.zsh

echo "== Saving the code"
if ! git rev-parse --git-dir >/dev/null 2>&1; then git init -q -b main; fi
# Commits show your GitHub user name and its private no-reply address, not your real e-mail.
git config user.name "$LOGIN"
git config user.email "$UID_GH+$LOGIN@users.noreply.github.com"
git add -A
git diff --cached --quiet || git commit -q -m "$MSG"

echo "== Sending to GitHub"
if ! git remote get-url origin >/dev/null 2>&1; then
  gh repo create "$REPO" --public --source . --remote origin --push \
    --description "Mac app for Rocksmith 2014: any audio interface, custom songs, fast intro and a song library"
  gh repo edit "$LOGIN/$REPO" --add-topic rocksmith --add-topic rocksmith2014 --add-topic macos --add-topic cdlc --add-topic swiftui >/dev/null
else
  git push -q origin main
fi

if (( UPDATE )); then
  echo "== Updating release $TAG"
  git tag -f "$TAG" >/dev/null && git push -q -f origin "$TAG"      # the release now points to this code
  gh release upload "$TAG" "$ZIP#Better Rocksmith.zip" --clobber
  gh release edit "$TAG" --notes-file "$NOTES" >/dev/null
else
  echo "== Creating release $TAG"
  gh release create "$TAG" "$ZIP#Better Rocksmith.zip" --title "Better Rocksmith $VERSION" --notes-file "$NOTES"
fi
echo
echo "Done:     https://github.com/$LOGIN/$REPO"
echo "Download: https://github.com/$LOGIN/$REPO/releases/latest"
