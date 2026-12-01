# CRT

Turn your whole Mac screen into a glowing 1990s CRT monitor. 11 channels, a Liquid Glass
remote you swipe and twist, and a screensaver that (eventually) hits the corner.

**Download:** https://crt-for-mac.vercel.app · macOS 26 Tahoe or later · Apple Silicon & Intel

## Channels

CRT Color · Green Terminal · Amber Terminal · VHS Tape · Neon Edges · ASCII · Night Vision ·
Thermal Camera · Handheld LCD · Hologram · Flashlight. Plus a TV wall that shows all of them
at once, and a bouncing-logo screensaver.

## The remote

Hover the notch (or click the Dock icon) and a glass remote drops down.

- **Swipe** on the trackpad: change channel
- **Twist** two fingers: turn the tuning knob (with haptic clicks)
- **Pinch**: intensity, from Clean to Arcade
- **Press hard** (Force Touch): degauss

Keys (⌃⌥⌘): **C** power · **M** next channel · **W** TV wall · **S** screensaver ·
**R** remote · **V** record a demo · **Q** emergency off

Right-click the Dock icon for the screensaver timer and battery saver.

**Curve** (off by default) bends the picture like real glass. CRT draws over your screen and clicks go to the real, flat position, so with Curve on your pointer won't line up near the edges.

## Privacy

CRT is one Swift file you can read in a few minutes: [`main.swift`](main.swift).

- It captures your screen with Apple's ScreenCaptureKit, runs each frame through a Metal
  shader on your GPU, and draws the result in a click-through window. Frames live in GPU
  memory only and are thrown away immediately.
- **It has no networking code.** Nothing is sent anywhere. No analytics, no accounts, no updates check.
- The only time it writes anything to disk is when *you* press Record, which saves an MP4 to
  your Movies folder.
- It needs the *Screen & System Audio Recording* permission because redrawing your screen
  requires seeing it. It does not use audio.

## Safety

CRT covers your screen, so it is built to get out of the way if anything goes wrong:

- **⌃⌥⌘Q** quits instantly, from anywhere.
- A watchdog thread quits the app if it ever freezes for 3 seconds.
- If capture stalls, the overlay hides at once rather than showing a frozen frame.
- If the GPU can't keep up, it drops to 30 fps, then half resolution, then switches itself off.
- After any bad exit, it starts next time with the effect off.

## Build it yourself

Requires Xcode 26 (or its command-line tools) on macOS 26+.

```bash
./build.sh
open CRT.app
```

`build.sh` compiles a universal binary with `swiftc`, draws the app icon, and ad-hoc signs
the bundle. No Xcode project, no dependencies.

## Install notes

The download isn't notarized by Apple, so the first launch is blocked. Either go to
**System Settings → Privacy & Security → Open Anyway**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/CRT.app
```

Then allow CRT under **Screen & System Audio Recording** and reopen it.

## License

MIT
