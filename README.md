# ClownCam

## Build
1. The built-in covers, `Smiley.png` (default) and `Clown.png`, are in the `ClownCam` folder. Replace them there,
   or pick your own image in the app under Settings > Face cover.
2. Open `ClownCam.xcodeproj` in Xcode 26 or later.
3. Target > Signing & Capabilities: choose your Team and change the bundle identifier to something unique.
4. Plug in your iPhone (iOS 26+), turn on Developer Mode, press Run. The camera does not work in the Simulator.

## Cover images
Use a square-ish PNG that is solid where a face would be. Transparent areas in the middle will show the face.

## Not yet tested
This code has not been compiled or run on a device. Expect to fix some build errors.

## Check before relying on it
- Faces in profile, in low light, at a distance, partly covered, moving fast, or in mirrors and posters.
- A face can be uncovered for the first few frames before it is detected, and at high frame rates.
- Voices and surroundings are not hidden.

## Left out
Portrait, Cinematic, ProRAW/DNG (by request). Spatial photo/video, Apple Log, burst, QuickTake,
Lock Screen launch, and the level indicator are not built yet.

## Differences from Apple's Camera
- Styles, Night, Pano and Time-lapse are this app's own versions.
- Night saves at preview resolution. Live Photos have no sound.
- Quality is automatic: the largest photo size, and 4K 30 video (1080p 30 if unsupported or the phone is hot).
  Slo-mo is 1080p 120. Videos are saved as HEVC MP4 and photos as HEIC.
- Slo-mo saves a high-frame-rate file; check how Photos plays it.
- Screen light (Front Camera and Dual) turns the screen white at full brightness while capturing.
- Dual records 1080p at 30 fps, portrait orientation.
