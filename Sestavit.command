#!/bin/bash
# Sestaví aplikaci SESSIONIZER a uloží ji do složky Aplikace ve tvém domovském adresáři.
set -e
cd "$(dirname "$0")"

MACOS=$(sw_vers -productVersion)
if [ "${MACOS%%.*}" -lt 13 ]; then
  echo "Aplikace potřebuje macOS 13 nebo novější, tady je $MACOS."
  exit 1
fi
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Chybí vývojářské nástroje od Applu. Otevře se okno, klikni na Instalovat."
  echo "Až se nainstalují, spusť tento soubor znovu."
  xcode-select --install || true
  exit 1
fi

BUILD=$(mktemp -d)
APP="$BUILD/Sessionizer.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Zdroj/Info.plist "$APP/Contents/Info.plist"

echo "Sestavuji, chvilku to potrvá…"
if ! xcrun swiftc -O -swift-version 5 -parse-as-library \
    -target "$(uname -m)-apple-macos13.0" -module-name Sessionizer \
    -o "$APP/Contents/MacOS/Sessionizer" Zdroj/*.swift 2> chyby.txt; then
  grep "error:" chyby.txt || cat chyby.txt
  echo
  echo "Sestavení se nepovedlo. Pošli Claudovi soubor chyby.txt z této složky."
  exit 1
fi

codesign --force --sign - "$APP"
osascript -e 'quit app id "com.silentone.sessionizer"' >/dev/null 2>&1 || true
# Nově sestavená aplikace potřebuje nová povolení, stará by jen mátla.
for SERVICE in ScreenCapture Camera Microphone Accessibility; do
  tccutil reset "$SERVICE" com.silentone.sessionizer >/dev/null 2>&1 || true
done

DEST="$HOME/Applications"
mkdir -p "$DEST"
ditto "$APP" "$DEST/Sessionizer.app"
echo "Hotovo. Aplikace je ve složce $DEST"
open "$DEST/Sessionizer.app"
