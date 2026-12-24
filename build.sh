#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
cd "$PROJECT_ROOT"
if [[ ! -f Resources/StoryboardStyle.safetensors && -f ../LoRA/StoryboardStyle.safetensors ]]; then
  mkdir -p Resources
  cp ../LoRA/StoryboardStyle.safetensors Resources/StoryboardStyle.safetensors
fi
if [[ ! -f Resources/StoryboardStyle.safetensors ]]; then
  echo "Missing Resources/StoryboardStyle.safetensors" >&2
  exit 1
fi
for name in SceneLayoutAdapter.safetensors SceneLayoutAdapter.json; do
  if [[ ! -f "Resources/$name" && -f "../LoRA/$name" ]]; then
    cp "../LoRA/$name" "Resources/$name"
  fi
  if [[ ! -f "Resources/$name" ]]; then
    echo "Missing Resources/$name" >&2
    exit 1
  fi
done
EXPECTED_ADAPTER_SHA="640b437efcbd817ad0574f9ac95dbd07dbd288371ee5125602836ec902758428"
ACTUAL_ADAPTER_SHA="$(shasum -a 256 Resources/SceneLayoutAdapter.safetensors | awk '{print $1}')"
if [[ "$ACTUAL_ADAPTER_SHA" != "$EXPECTED_ADAPTER_SHA" ]]; then
  echo "SceneLayoutAdapter.safetensors does not match this version of the app (got $ACTUAL_ADAPTER_SHA)" >&2
  exit 1
fi
xcodegen generate
mkdir -p Storyboard.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Package.resolved Storyboard.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
# Keep derived data out of build/ itself: xcodebuild writes its own Info.plist there,
# which would replace the one xcodegen generates for the app.
BUILD_ROOT="${STORYBOARD_DERIVED_DATA:-$PROJECT_ROOT/build/DerivedData}"
PATH_MAPS="-ffile-prefix-map=\"$BUILD_ROOT\"=Build -ffile-prefix-map=\"$PROJECT_ROOT\"=SceneSketch"
xcodebuild -project Storyboard.xcodeproj -scheme Storyboard -configuration Release \
  -derivedDataPath "$BUILD_ROOT" -onlyUsePackageVersionsFromResolvedFile \
  -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO \
  "OTHER_CFLAGS=\$(inherited) $PATH_MAPS" "OTHER_CPLUSPLUSFLAGS=\$(inherited) $PATH_MAPS" build
APP_PATH="$BUILD_ROOT/Build/Products/Release/SceneSketch.app"
EXPECTED_VERSION="$(sed -n "s/.*CFBundleShortVersionString: '\\([0-9.]*\\)'.*/\\1/p" project.yml)"
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "$EXPECTED_VERSION" || "$BUILT_VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "Built app version '$BUILT_VERSION' does not match project.yml '$EXPECTED_VERSION'" >&2
  exit 1
fi
SIGN_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/storyboard-sign.XXXXXX")"
trap 'rm -rf "$SIGN_ROOT"' EXIT
STAGED_APP="$SIGN_ROOT/SceneSketch.app"
ditto --norsrc --noextattr "$APP_PATH" "$STAGED_APP"
xattr -cr "$STAGED_APP"
strip -S "$STAGED_APP/Contents/MacOS/SceneSketch"
SIGN_IDENTITY="${STORYBOARD_SIGN_IDENTITY:--}"
if [[ "${STORYBOARD_UNSIGNED:-0}" == 1 ]]; then
  if codesign -d "$STAGED_APP/Contents/MacOS/SceneSketch" 2>/dev/null; then
    codesign --remove-signature "$STAGED_APP/Contents/MacOS/SceneSketch"
  fi
elif [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$STAGED_APP"
else
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$STAGED_APP"
fi
if [[ "${STORYBOARD_UNSIGNED:-0}" != 1 ]]; then
  codesign --verify --deep --strict "$STAGED_APP"
fi
mkdir -p "$PROJECT_ROOT/dist"
ditto --norsrc --noextattr -c -k --keepParent "$STAGED_APP" "$PROJECT_ROOT/dist/SceneSketch.zip"
echo "Built $PROJECT_ROOT/dist/SceneSketch.zip"
