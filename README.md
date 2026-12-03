<div align="center">

<img src=".github/icon.png" width="128" height="128" alt="Pocket3Bar app icon">

# Pocket3Bar

**Turn a DJI Osmo Pocket 3 into a smart webcam on your Mac.**

A native macOS menu bar app that drives the gimbal while the Pocket is plugged in as a webcam.<br>
Follow me keeps you in shot, hand gestures and shortcuts move it, and it sets itself up when a meeting starts.<br>
Only the standard USB webcam (UVC) controls: no DJI software, no firmware changes, no Bluetooth.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](#requirements)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](https://swift.org)
[![Version](https://img.shields.io/badge/version-1.0-blue)](app/Info.plist)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![CI](https://github.com/filippocappa/pocket3bar/actions/workflows/ci.yml/badge.svg)](https://github.com/filippocappa/pocket3bar/actions/workflows/ci.yml)

</div>

> **Experimental, and feedback is very welcome.** I've only tried this on my own Pocket 3, my own Mac and my own room. Nobody else has used it yet. Features marked *experimental* below are the newest or the most likely to behave differently in your setup. If you try it, please [open an issue](https://github.com/filippocappa/pocket3bar/issues) with what worked, what didn't, your macOS version and the camera firmware (the menu warns you if it's one I haven't tested). The logs in `~/Library/Logs/Pocket3Bar*.log` help a lot.
>
> Not affiliated with or endorsed by DJI. Built with Claude. Treat it as a hobby project.

This started as a fork of [Travis Oberlander's pocket3bar](https://github.com/travisoberlander/pocket3bar), which worked out how to drive the Pocket 3's gimbal over plain UVC and built the first menu bar app around it (see [Credits](#credits)). Since then it has grown to about five times its size, and most of the features below were added here.

---

## Features

| | |
| --- | --- |
| **Frame everyone** *(new, experimental)* | With two or more people in view, Follow me aims at the middle of the group and zooms out until everyone's in shot. When the others have left (4 s), it zooms back in on you. Faces less than half the size of the nearest one don't count, so a photo on the wall or someone across the room won't trigger it. Off in Settings |
| **Cinematic moves** *(new, experimental)* | A slow, smooth move (easing in and out) to a saved shot, from one saved shot to another, or a slow zoom in or out that keeps the aim, over anything from 10 s to 30 min. Good for B-roll and timelapses: start recording in any app, then start the move. **Slow move** under Saved shots, right-click a shot › Glide here slowly, or a `pocket3bar://move` link. Touching the joystick stops it |
| **Meeting actions** *(new, experimental)* | When a meeting turns the camera on (Zoom, Meet, Teams, FaceTime, any app), it can turn on Follow me or go to a saved shot. When the meeting ends (camera off for 5 s), it can stop Follow me, turn away to the ceiling, or go back to how it was before. Settings › When a meeting starts / When it ends |
| **Framing** | Three modes: **Follow me** (face tracking that keeps panning with your body when you look away, hurries when you near the edge of the picture, keeps pace with how fast you're moving across the room and up or down, and if you walk out of it keeps going the way you were heading for a moment; if you're still gone, it turns back to where it last saw you and waits there), **Hold shot** (stays where you point it) and **Free** (the camera moves on its own). Settings › Debug windows shows the camera picture with every face, body and hand it finds, and why |
| **Gimbal** | DJI-style joystick (drag the knob; further out turns faster; double-click to straighten), **Level** (straight ahead, back to the horizon setting Find the horizon found), and turning between front and selfie |
| **Find the horizon** *(experimental)* | In the Debug window's Horizon tab: zooms out and measures the tilt from the room's vertical edges (door frames, furniture, corners) a little either side, then adjusts the horizon until it's within half a degree. Level and Re-centre keep that setting; Reset to 0° forgets it. If your eye disagrees (it's good to about a degree), right-click Tilt horizon in the menu › Use this as level |
| **Room view** *(experimental: only ever tried in one room)* | The Debug window's Room tab: **Scan the room** looks all the way round (about half a minute, then the camera goes back) and lays the views side by side with the straight edges it found. **Build 3D** turns the scan into a point cloud you can turn and zoom, using a Core ML build of Microsoft's MoGe-2 (small, MIT licence), downloaded once (36 MB) to `~/Library/Application Support/Pocket3Bar/models/`. It finds the floor, the walls, recesses and a sloping ceiling, and paints the photos onto them, saying what it's doing as it goes. **Cancel scan** stops a scan (so do Turn away and pointing the camera). While the 3D view is open it shows live where the camera points and a dot where you are, from the size of your face (from your body when you look away; faded where you were last seen once you're out of sight). The camera only turns, it can't measure distance, so the depth is the model's guess: the shape is right, not the size |
| **Click to point** | Click anywhere in the menu's preview, the Debug window or the room map, and the camera turns to put that spot in the middle |
| **Turn away** | ⌃⌥H (or "Turn away for a moment" in the menu) points the camera straight up at the ceiling and then zooms all the way in, for a quick break; again to come back to the same shot, zoom and Follow me. The menu bar icon shows an eye with a slash meanwhile |
| **Lens** | Zoom 1–4× and **Tilt horizon** (roll, shown from level: 0° is level even when the camera itself needs 1° to look straight; snaps to level when you slide back towards it). Click a slider's name to reset it |
| **Saved shots** | Four slots that remember where the camera points (not screenshots), each with a small picture to recognise it. Click an empty one to save the current shot, click a saved one and the camera glides back to it (pan, tilt, zoom and horizon together, easing in and out). ⌥-click to replace, hover and click × (or right-click) to delete |
| **Face tracking** | Follows the point between your eyes and glides there smoothly; keeps running with the menu closed |
| **Hand gestures** *(zoom and point are new and experimental)* | Hold your hand up, clear of your face, and keep it still. **Open hand**, palm to the camera (1.5 s): Follow me on or off. **Index finger up** (1 s): zoom in, again every moment you keep it up. **Raised fist**: zoom out, the same way. **Point sideways** (0.6 s): the camera turns that way until your hand comes down. A wave, or your chin on your hand, doesn't count. Thumbs up or down and the peace sign are ignored on purpose, because macOS uses them for video reactions. Watched only while the camera is on anyway: in a call, with Follow me, or with the preview. Off in Settings (zoom and point can be turned off on their own) |
| **Shortcuts** | Global ⌃⌥ shortcuts that work in any app, plus `pocket3bar://` links for the Shortcuts app and Stream Deck (below) |
| **Settings** | Joystick speed, tracking pace, eye line, live preview, open at login, open when a meeting starts, web panel (Settings at the bottom of the menu) |
| **Live preview** | 16:9 preview with the face box and eye line |
| **Meeting auto-open** | When Zoom, Meet, FaceTime or any other app turns the camera on, the menu pops open |
| **Web panel** | The same controls in a browser at `http://localhost:8765` (Settings › Web panel), with the same joystick and arrow keys |

## Requirements

- macOS 14 or later (built and tested on macOS 15, Apple silicon)
- Apple's Command Line Tools: `xcode-select --install`
- Python 3 (the Command Line Tools include one; Homebrew's works too). The server uses only the standard library.
- A DJI Osmo Pocket 3 connected over USB-C and switched to webcam mode

## Build and install

There's no download yet: you build it yourself from source, which takes about a minute.

```bash
git clone https://github.com/filippocappa/pocket3bar.git
cd pocket3bar
./scripts/make-signing-identity.sh   # optional, once: keeps the camera permission across rebuilds
./build.sh --install                 # builds and copies Pocket3Bar.app to ~/Applications
open ~/Applications/Pocket3Bar.app
```

- The first time you turn on the preview or tracking, macOS asks for camera access. Allow it.
- To start it with your Mac, turn on **Open at login** in Settings (at the bottom of the menu).
- Without the signing identity the app is signed ad-hoc, which works, but macOS asks for camera access again after every rebuild.
- To update: `git pull`, then `./build.sh --install` again.
- To remove it: quit it from the menu, delete `~/Applications/Pocket3Bar.app`, and optionally `~/Library/Application Support/Pocket3Bar/` (saved shots, room scan, the depth model) and `~/Library/Logs/Pocket3Bar*.log`.

## Using it

- **Before you start:** turn **ActiveTrack off on the camera**, or it will fight the Mac's tracking and any position you hold.
- **Front / selfie:** **Turn to selfie / Turn to front** swings the gimbal round. Pan covers about −35° to 215° (the gimbal has a hard stop, so no full circle).
- **Keep the body fairly upright:** if the camera body leans far forward (roughly past 45°), the camera can flip itself from selfie to front.
- **Hold shot vs Free:** the gimbal only stays where you point it in **Hold shot**. **Free** hands framing back to the camera, which is the smoothest choice if you use the Pocket's own ActiveTrack. Pointing the camera by hand ends Follow me and holds the new shot.
- **Pace** (Settings) sets how fast Follow me catches up with you: gentle is calmer, quick keeps up with fast moves.
- **Eye line** (Settings) sets where Follow me keeps your eyes: higher is the classic portrait look (38% from the top), towards the middle is easier to stay in. 42% by default.
- **Portrait:** if the Pocket 3's screen is turned vertical it sends portrait video, and most apps show only its middle strip. Tracking accounts for that, but turning the screen horizontal gives meetings the full picture.
- **Keyboard shortcuts** work in any app, so you can reframe without leaving the meeting. A small note under the menu bar icon confirms each one. Turn them off in Settings.

  | Keys | Does |
  | --- | --- |
  | ⌃⌥ ← ↑ ↓ → | Point the camera (hold the keys) |
  | ⌃⌥⇧ ↑ / ↓ | Zoom in / out |
  | ⌃⌥ 1–4 | Go to a saved shot |
  | ⌃⌥⇧ 1–4 | Save the shot |
  | ⌃⌥ T | Follow me on / off |
  | ⌃⌥ L | Level |
  | ⌃⌥ F | Turn round |
  | ⌃⌥ H | Turn away, and back |
  | ⌃⌥ P | Open the menu |

- **Links** do the same from the Shortcuts app ("Open URLs"), a Stream Deck ("Website" action, or "System › Open" with `open pocket3bar://…`), or a script:

  | Link | Does |
  | --- | --- |
  | `pocket3bar://shot/1` … `/4` | Go to a saved shot |
  | `pocket3bar://save/1` … `/4` | Save the shot |
  | `pocket3bar://follow` · `hold` · `free` | Framing mode (`toggle-follow` switches Follow me) |
  | `pocket3bar://level` · `flip` · `privacy` | Level, turn round, turn away (and back) |
  | `pocket3bar://zoom/in` · `zoom/out` · `zoom/2.5` | Zoom |
  | `pocket3bar://move/3/60` · `move/1/3/600` | Slow move to shot 3 over 60 s; from shot 1 to shot 3 over 10 min |
  | `pocket3bar://push/in/30` · `push/out/30` | Slow zoom all the way in or out over 30 s, keeping the aim |
  | `pocket3bar://stop` | Stop a slow move where it is |
  | `pocket3bar://show` · `settings` | Open the menu, or its settings |
  | `pocket3bar://debug` | Open the Debug window: tabs for Follow me, Hands, Horizon and Room (also Settings › Debug windows) |
  | `pocket3bar://horizon` | Find the horizon: look around a little and straighten the picture |
  | `pocket3bar://room` · `scan` · `build3d` | Open the room view, scan the room, build the 3D view |

  `pocket3bar://track` and `track-off` still work too.

## How it works

```
Pocket3Bar (SwiftUI menu bar app)
 ├─ video  ← AVFoundation from the Pocket 3 → Vision face landmarks → eye point
 ├─ HTTP   → panel server (Python, 127.0.0.1:8765, bundled in the app)
 │            └─ runs uvcctl (C, IOKit) → UVC control requests over USB → gimbal / zoom / roll
 └─ meeting watch: AVCaptureDevice.isInUseByAnotherApplication → pop the menu open
```

- **Holding a position:** the Pocket 3 only holds a commanded position while it keeps receiving it, so the server re-sends the target about 6 times a second.
- **Smooth tracking:** the app sends a pan/tilt *speed* about 10 times a second. The server eases between speeds and moves the gimbal in small sub-degree steps about 25 times a second.
- **Data and logs:** presets are saved to `~/Library/Application Support/Pocket3Bar/`. Logs go to `~/Library/Logs/Pocket3Bar.log` and `Pocket3Bar-server.log`.

Notes on what we found about the camera, including what didn't work, are in [docs/FINDINGS.md](docs/FINDINGS.md).

- **Firmware check:** none of this is documented by DJI, so on connect the server compares the camera's USB release number and control ranges with the ones Pocket3Bar was tested on. If a firmware update changed them, the menu shows a warning. Once a new firmware is tested, add it to `TESTED_FIRMWARE` in `server/server.py`.

## Tests

```bash
python3 -m unittest discover -s tests
```

No camera needed: the server runs against `tests/fake_uvcctl.py`, which acts like a Pocket 3. The tests cover gimbal limits, glides, presets, the firmware check, which requests the server accepts, helper restarts, and `uvcctl`'s input checks (compiled with clang). GitHub Actions builds the app and runs them on every push.

## Repository layout

```
app/        Pocket3Bar.swift (the whole menu bar app), Info.plist
server/     server.py (panel server + API), panel.html (web panel), uvcctl.c (USB helper)
tests/      test_server.py, fake_uvcctl.py (a pretend camera)
scripts/    make-signing-identity.sh
build.sh    builds build/Pocket3Bar.app (--install copies it to ~/Applications)
```

## Feedback

This is a side project tested on one setup, so reports from other setups are the most useful thing you can send. [Open an issue](https://github.com/filippocappa/pocket3bar/issues) for bugs, setups where it misbehaves (lighting, rooms, other Macs, other firmware), or ideas. Pull requests are welcome too: `python3 -m unittest discover -s tests` should pass, and the README should say what changed.

## Credits

- [Travis Oberlander](https://github.com/travisoberlander) wrote the original [pocket3bar](https://github.com/travisoberlander/pocket3bar). It found that the Pocket 3 takes pan, tilt, zoom and roll over standard UVC in webcam mode, and it included the `uvcctl` USB helper, the panel server and web panel, the first face tracking and the meeting auto-open. This project builds on that work.
- The room view's depth comes from [MoGe-2](https://github.com/microsoft/MoGe) by Microsoft (MIT).

## License

MIT, like the original. See [LICENSE](LICENSE).
