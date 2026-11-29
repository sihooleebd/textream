#!/bin/bash
# Builds Textream.app with only the Command Line Tools (no Xcode):
# swiftc + a hand-assembled bundle, ad-hoc signed for this Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT="$ROOT/build/local"
APP="$OUT/Textream.app"
SDK="${SDK:-$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk | sort -V | tail -1)}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "🔨 Compiling with $(basename "$SDK")…"
swiftc -O -parse-as-library -module-name Textream \
  -sdk "$SDK" -target "$(uname -m)-apple-macos15.0" \
  -swift-version 5 -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature MemberImportVisibility \
  "$ROOT"/Textream/*.swift -o "$APP/Contents/MacOS/Textream"

echo "📦 Assembling bundle…"
VERSION=$(grep -m1 'MARKETING_VERSION' "$ROOT/Textream.xcodeproj/project.pbxproj" | sed 's/.*= *\(.*\);/\1/')
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
PLIST="$APP/Contents/Info.plist"
put() { plutil -replace "$1" "-$2" "$3" "$PLIST"; }
put CFBundleExecutable string Textream
put CFBundleIdentifier string dev.fka.textream.local
put CFBundleName string Textream
put CFBundleDisplayName string Textream
put CFBundlePackageType string APPL
put CFBundleShortVersionString string "${VERSION:-1.0}"
put CFBundleVersion string 1
put CFBundleIconFile string AppIcon
put LSMinimumSystemVersion string 15.0
put NSPrincipalClass string NSApplication
put NSHighResolutionCapable bool YES
put LSApplicationCategoryType string public.app-category.utilities
put NSMicrophoneUsageDescription string "Textream listens to your speech to highlight words as you read them."
put NSSpeechRecognitionUsageDescription string "Textream uses speech recognition to follow along as you read."
put NSLocalNetworkUsageDescription string "Textream lets nearby devices view or control your teleprompter over your local network."

cp "$ROOT"/Textream/Fonts/*.ttf "$APP/Contents/Resources/"

ICONSET="$OUT/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
cp "$ROOT"/Textream/Assets.xcassets/AppIcon.appiconset/icon_*.png "$ICONSET/"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

echo "🖋️  Ad-hoc signing…"
codesign --force --sign - --entitlements "$ROOT/Textream/Textream.entitlements" "$APP"

echo "✅ $APP"
