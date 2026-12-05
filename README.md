# FPV Studio for iPhone

Makes a day's FPV video on the phone, with no Mac: it reads the recordings where they are (a
card or drive plugged into the phone, or a folder in Files), makes the automatic edit, lets you
change it, and writes the finished video on the phone.

It is the on-device counterpart of `dji-fpv-pipeline` and `dji-video-studio`, and makes the same
decisions. It uses AVFoundation and Core Image only; there is no ffmpeg and nothing to install.

<p align="center">
  <img src="docs/screenshots/days.jpg" width="250" alt="Flying days and devices, copying from an Osmo 360">
  <img src="docs/screenshots/editor.jpg" width="250" alt="The editor: a flight with the goggles and Osmo 360 pictures, and the timeline">
  <img src="docs/screenshots/live.jpg" width="250" alt="Live: the goggle feed, watched in a browser, VLC or on a Chromecast">
</p>

## What it does

- Finds each flight and trims the dead time at its ends; drops clips with no flying.
- Pairs each flight with its goggle recording and lines the two up by their motion.
- Places the cameras on you (Action 4, Osmo 360) on the flights: the two cameras by sound, then
  against the quad by the sound of the motors starting at take-off.
- Three layouts (corners, side column, you in front), or a custom one: on the video, drag each
  picture where you want it and size it by a corner.
- Line-up buttons for each picture, a framing tool with key frames for the Osmo 360, trims, and
  a talking outro after a flight. The Osmo 360's two lenses are joined into the whole sphere around
  it, using the lens measurements the camera writes into each recording, and the view can look
  anywhere on it. D-Log M recordings are colour corrected with DJI's look.
- The picture in the editor is drawn live from the edit, so changes show at once. Nothing is
  rendered until you press Make the video.
- The goggle display or a camera can be left out for part of a flight: select its track on the
  timeline, Split it at the line and Hide that part. Where it is hidden the layout carries on as if
  it were not recording.

Not in it yet: vlogs, Shorts, music, blurring people, cuts inside a flight (the engine handles
cuts; there is no control for them).

## Copying recordings to the phone

Plug the quad, the goggles or a camera into the phone and add it once with "Add a card or device" (pick its folder in Files and name it). The app lists the days on it and copies the ones you tick into `Recordings/<day>/<device>/` in the app's folder, which shows in Files. After that, with the first screen open, plugging the same device in copies anything from the last copied day onward without asking. Files already on the phone are skipped, a file only gets its real name once it is copied whole, and nothing on the card is ever changed or removed. "On this phone" lists the copied days; tap one to make its video.

`fpvcli copy <card folder> <library folder> [day]` runs the same copying on the Mac.

## Layout

- `Sources/FPVKit`: the engine. `Logic.swift` holds the decisions as plain functions,
  `Signals.swift` reads motion and loudness out of recordings, `Scan.swift` makes the automatic
  edit, `Layout.swift` places the pictures, `Compose.swift` draws and exports, and `Osmo.swift` reads
  what the Osmo 360 writes about its colour and its lenses.
- `Sources/FPVUI`: the screens.
- `App`: the iOS app, a few lines around `FPVUI`.
- `Sources/fpvcli`: runs the engine on the Mac against real footage.

## Building

Xcode and all build files are on the external drive. Xcode cannot keep build files on the drive
itself, since it is ExFAT, so they are in a disk image on it
(`/Volumes/ExternalSSD/xcode-work/FPVBuild.sparseimage`, mounted as `/Volumes/FPVBuild`).

    ./build.sh test     # engine tests, on the Mac
    ./build.sh sim      # the app, for the simulator
    ./build.sh phone    # the app, for a connected iPhone
    ./build.sh open     # open in Xcode

Once, before the first build: `sudo DEVELOPER_DIR=/Volumes/ExternalSSD/Applications/Xcode.app/Contents/Developer xcodebuild -license`.

To try the engine on the Mac:

    swift build --scratch-path /Volumes/FPVBuild/spm --product fpvcli
    /Volumes/FPVBuild/spm/debug/fpvcli plan /tmp/s.json <folder>...
    /Volumes/FPVBuild/spm/debug/fpvcli export /tmp/s.json /tmp/out.mp4 column 120 130
    /Volumes/FPVBuild/spm/debug/fpvcli probe CAM_..._D.OSV          # its colour and lens measurements
    /Volumes/FPVBuild/spm/debug/fpvcli still CAM_..._D.OSV 20 /tmp/p.png [yaw pitch fov]

Some checks need real Osmo 360 recordings and are skipped without them; `Tests/FPVKitTests/FootageTests.swift`
says what to set (`FPV_OSMO`, `FPV_OSMO_LOOK`) and how to make the picture they compare against.

## Credits

The Osmo 360 work follows [OpenOSV](https://github.com/Kemerd/OpenOSV) (Apache-2.0): the layout of the camera's
metadata, its lens model and how a recording's picture sits in the lens measurements, and the D-Log M
to Rec.709 look, which is OpenOSV's own generated table
(`Sources/FPVKit/OpenOSV/DJI_Osmo_DLogM_to_Rec709_DJI_Look.cube`, with its LICENSE and NOTICE beside
it). None of OpenOSV's code is used, and no DJI file is included.
