#!/bin/zsh
# Builds and tests with everything heavy kept on the external drive.
#   ./build.sh test        engine tests on the Mac
#   ./build.sh sim         build the app for the iPhone simulator
#   ./build.sh phone       build the app and put it on the connected iPhone (the signing team's id is read from .team)
#   ./build.sh ipa         build the app and package it as dist/FPVStudio.ipa (for AltStore, SideStore, Sideloadly)
#   ./build.sh open        open the project in Xcode
set -e
cd "${0:a:h}"
IMAGE=/Volumes/ExternalSSD/xcode-work/FPVBuild.sparseimage
WORK=/Volumes/FPVBuild
# Xcode cannot keep its build files on the drive itself (it is ExFAT), so they live in a disk image on it.
[[ -d $WORK ]] || hdiutil attach "$IMAGE" >/dev/null
export DEVELOPER_DIR=/Volumes/ExternalSSD/Applications/Xcode.app/Contents/Developer
case "${1:-test}" in
  test)
    F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
    L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
    DEVELOPER_DIR=/Library/Developer/CommandLineTools swift test --scratch-path $WORK/spm \
      -Xswiftc -F -Xswiftc $F -Xlinker -F -Xlinker $F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L ;;
  sim)
    xcodegen
    xcodebuild -project FPVStudio.xcodeproj -scheme FPVStudio -sdk iphonesimulator -configuration Debug \
      -derivedDataPath $WORK/DerivedData -destination 'generic/platform=iOS Simulator' build ;;
  phone)
    xcodegen
    xcodebuild -project FPVStudio.xcodeproj -scheme FPVStudio -configuration Release \
      -derivedDataPath $WORK/DerivedData -destination 'generic/platform=iOS' -allowProvisioningUpdates \
      DEVELOPMENT_TEAM=$(cat .team) build
    # Put it on the phone that is plugged in.
    PHONE=$(xcrun devicectl list devices | awk '$0 !~ /simulated/ && /UDID|ECID/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F-]{16,}$/) print $i}' | head -1)
    xcrun devicectl device install app --device "$PHONE" "$WORK/DerivedData/Build/Products/Release-iphoneos/FPV Studio.app" ;;
  ipa)
    xcodegen
    xcodebuild -project FPVStudio.xcodeproj -scheme FPVStudio -configuration Release \
      -derivedDataPath $WORK/DerivedData -destination 'generic/platform=iOS' -allowProvisioningUpdates \
      DEVELOPMENT_TEAM=$(cat .team) build
    STAGE=$(mktemp -d)
    mkdir -p "$STAGE/Payload" dist
    cp -R "$WORK/DerivedData/Build/Products/Release-iphoneos/FPV Studio.app" "$STAGE/Payload/"
    rm -f dist/FPVStudio.ipa
    (cd "$STAGE" && zip -qry "$OLDPWD/dist/FPVStudio.ipa" Payload)
    rm -rf "$STAGE"
    echo "dist/FPVStudio.ipa" ;;
  open)
    xcodegen
    defaults write com.apple.dt.Xcode IDECustomDerivedDataLocation $WORK/DerivedData
    open -a /Volumes/ExternalSSD/Applications/Xcode.app FPVStudio.xcodeproj ;;
esac
