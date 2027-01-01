# Custom Tools Video

A simple switcher control surface for church booths, for a Blackmagic ATEM or OBS Studio,
with PTZ camera control and live camera previews. Innovation Church's own version, built on open source software
under the Apache 2.0 license (see NOTICE). Native macOS 14+, SwiftUI.

- `Sources/CueATEM`: the shared engine. `ATEM.swift` speaks the ATEM network
  protocol (UDP 9910) with two-way state; `PTZ.swift` drives Canon cameras over
  Canon's HTTP control and VISCA cameras (VISCA over IP UDP 52381, or VISCA over
  TCP 5678); `CameraLogin.swift` keeps the cameras' admin login in the Keychain.
  Meant to be used by Innovation Screens (slide actions) and Custom Tools Cues too.
- `Sources/NDIBridge`: copied from Innovation Screens; loads the NDI runtime at run time.
- `Sources/CueVideo`: the app.
  - One window with two views, switched in the top bar or the View menu:
    - **Operator** (⌘1, where it always opens), for the booth volunteer: Next and
      Live monitors, the source row, then exposure, saved shots, the joystick and
      Fade / Cut / Black / key buttons. Camera controls always act on the camera on Next.
    - **Engineer** (⌘2), for whoever sets the system up, with a page each for Stage
      scan (⇧⌘S), Routing (⇧⌘R), the Full switcher (⇧⌘K: keys, DSKs, styles, T-bar,
      macros, aux), Setup (⌘,: switcher, source row, key buttons, cameras and their
      shots, the camera admin login) and Status (a log of every command sent). A strip
      across the top shows what's Live and Next. Space, Return, the number keys and
      the arrows do nothing here.
  - Menu bar: **View** (Operator, Engineer), **Switcher** (Cut, Fade, Fade to Black,
    key buttons), **Camera** (Track ⌘T, Stop All Tracking ⌘., Follow by Name, Focus
    ⇧⌘F) and **Engineer** (its pages). Switcher and Camera only act from the Operator view.
- `Sources/CueVideoMCP`: the MCP server Claude uses (see below).

Build: `./build.sh` (or `./build.sh debug`) makes `Custom Tools Video.app`. Inside it, the
executable is still `CueVideo` and the bundle ID is `org.innovationlife.video`, and
the Swift package, targets and folders keep their CueVideo names, so existing setups,
permissions and scripts keep working.

## OBS Studio as the switcher

This fork can run OBS Studio in place of an ATEM, for churches where OBS does the live
stream and recording. Custom Tools Video runs on a Mac next to the OBS computer (Windows or
Mac) and talks to OBS over the network with obs-websocket 5, which is built into OBS Studio
28 and later. Nothing is installed on the OBS computer and no other service is needed.

Set it up:

1. In OBS: Tools > WebSocket Server Settings > Enable WebSocket server. Note the port
   (4455) and the password (Show Connect Info shows both).
2. In Custom Tools Video: Setup > Switcher > Address, type `obs://` and the OBS computer's
   address, such as `obs://192.168.1.50` (add `:4455` only if you changed the port), and
   press Connect. Type the password in the OBS password row and press Save. It's kept in
   this Mac's Keychain, never in the setup file.
3. Each OBS scene becomes a source. Add the ones volunteers use to Setup > Volunteer source
   row, and set each camera's switcher input to the scene that shows it.

What works:

- **Next and Live.** Live is OBS's program scene. With Studio Mode on in OBS, Next is OBS's
  preview scene, so both screens agree. With Studio Mode off, Next is kept in this app and
  Cut or Fade puts it on Live; what was Live comes back to Next, as on a hardware panel.
- **Cut and Fade** use OBS's Cut and Fade transitions (whatever they are named). OBS's
  transition menu shows the one used last.
- **Fade to Black** fades to a scene named `Black` (make an empty one), and pressing it again
  fades back to what was Live.
- **T-bar** (Engineer > Full switcher) moves OBS's T-bar in Studio Mode.
- **Stream and Record** start and stop OBS's stream and recording, and show their state.
- **Claude (MCP)** tools work the same way, so Claude can run OBS through this app.
- Cameras, NDI and RTSP previews, auto tracking and stage scan are unchanged. Any NDI
  source on the network, such as a phone running NDI HX Camera that OBS also takes in
  through DistroAV, can be the picture for its scene's tile (needs NDI Tools on this Mac).

Not with OBS: upstream keys, DSKs, aux outputs and macros (OBS has none of these over this
connection), so those controls stay hidden.

Scene numbers stay put: a scene keeps its number when scenes are moved or renamed in OBS,
so tiles and cameras keep pointing at the right scene. New scenes take the next free number.

Before using it in a service, run it side by side with the way OBS is switched today, and
try every button against `Tools/fake_obs.py` (below) or a copy of OBS that isn't live.

## Runs in the background

Closing the window doesn't quit Custom Tools Video. It keeps running, connected to the
switcher (ATEM or OBS), the cameras, Claude and any button panels. A camera icon in the
menu bar shows whether the switcher is connected, recording and streaming, and opens the
window again (clicking the Dock icon does too). Turn on **Open at Login** in that menu so
it starts with the Mac. To stop it, use Quit in that menu or press Command-Q.

## Sermon buttons (OBS)

**Start sermon** and **End sermon** make the sermon its own recording file, so nobody has
to cut it by hand. Start sermon tells OBS to end the current recording file and carry on
in a new one with no gap (and starts the recording first if it isn't running). End sermon
does it again. The file in between is the sermon. Each sermon is listed with its title,
preacher, times and file in `~/Library/Application Support/CueVideo/sermons.json`. A
chapter mark is also added when OBS records Hybrid MP4.

In OBS (30.2 or later): Settings > Output, Output Mode **Advanced**, Recording tab, turn on
**Automatic File Splitting** and choose to split manually. Without it, Start sermon says so.

Before the service, type the title and preacher in the **Sermon** button at the top of the
window (it shows when OBS is the switcher). The same button starts and ends the sermon.
Claude can use `set_sermon_details`, `start_sermon`, `end_sermon` and `sermon_status`.

**Bitfocus Companion buttons**, when Companion runs on the same Mac as Custom Tools Video:
add the Generic HTTP connection, then on each button a POST action to
`http://127.0.0.1:9911/call` with body `{"name": "start_sermon"}` (or `end_sermon`),
content type `application/json`, and header `{"x-cuevideo-token": "<key>"}`, where the key
is the text in `~/Library/Application Support/CueVideo/control-token`. The app only accepts
these from the same Mac.

**Full service file.** When OBS stops recording after a sermon, the app joins the part
before the sermon, the sermon and the part after into one file, `<date> Full service.mp4`,
next to them. So each Sunday gives two recordings: the full service and the sermon alone.
The three part files are kept. Joining copies the video and sound as they are, with no
re-encoding, and uses only macOS's own video tools. It needs:

- OBS's recordings folder shared from the OBS computer and connected on this Mac (in
  Finder, Go > Connect to Server), then chosen in Setup > Switcher > Recordings folder
  (`recordingsFolder` in the setup file).
- OBS recording in MP4, Hybrid MP4 or MOV (Settings > Output > Recording Format), which
  macOS can read. MKV can't be joined.

If joining couldn't run (folder not connected, files still copying), `sermon_status` says why
and `join_service` runs it again.

Uploading the sermon to YouTube and the church app is the next step.

## Setup file

Everything set up in the app is saved as plain JSON in
`~/Library/Application Support/CueVideo/config.json`: the switcher address, the
M/E volunteers run, the source row, key buttons, cameras and each camera's saved
shots. The app picks up edits to the file within a second, so a person or Claude
can set Custom Tools Video up by editing it. The camera admin login is never in this file.

## Claude (MCP)

`Custom Tools Video.app/Contents/MacOS/cuevideo-mcp` is an MCP server with a tool for every
action in the app (status, Next/Live/Cut/Fade/Black, keys, record and stream,
camera moves, exposure, shots and presets, the full switcher, setup). It passes
calls to the running app over 127.0.0.1:9911, using the key in
`~/Library/Application Support/CueVideo/control-token`. Calling a tool opens
Custom Tools Video if it isn't running; listing the tools (which every Claude session does
when it starts) does not. `.mcp.json` registers it for Claude Code sessions in this folder.

**Connecting Claude on a church's Mac:** Setup > AI assistant > **Connect Claude** adds a
`custom-tools-video` entry to the Claude desktop app's `claude_desktop_config.json` (everything
else in that file is kept, and a copy of it is saved first). After Claude restarts, asking it
to "help me set up Custom Tools Video" works: `find_devices` finds the ATEM (UDP 9910 hello to
the local /24), Canon cameras (their HTTP page) and anything on Bonjour (NDI sources,
Blackmagic devices, web pages), and `update_config` saves what the person confirms.
ChatGPT's desktop app can't use local MCP servers, so this is Claude only for now.
Camera tools refuse a camera that's on Live unless the call says `allow_live: true`.

## Safeguards

- **A camera is never left moving.** If Next is cut to Live while the joystick or an arrow key is held, the camera that was moving is stopped. Quitting Custom Tools Video stops every camera it is moving, tracking included. Arrow keys let go when another window or app comes to the front. A stop that is waiting for a Canon camera is kept and re-sent if the request before it fails.
- **Keys only work in the main window.** Space, Return, the number keys and the arrows do nothing in Setup, Video Routing, the Full Switcher, or while a dialog or popover is open.
- **The setup file is protected.** Every setup that loads or saves cleanly is copied to `config.last-good.json`. If `config.json` has a mistake when Custom Tools Video opens, it runs on that copy and says so on the main screen. Before Custom Tools Video saves over a file it couldn't read, it keeps that file as `config.unreadable-<date>.json`.
- **Claude's tools don't guess.** `set_recording` and `set_streaming` need a clear `on: true` or `on: false`. A part of a name is accepted only when it fits exactly one source, screen or routing button.

`swift test` runs the camera code against pretend cameras on this Mac and checks the stops go out.

## Camera speed, exposure and color matching

- **Manual speed:** a tortoise-to-hare dial under the joystick (0.25× to 2×) sets how fast the joystick, zoom and arrow keys move every camera (config `ptzSpeed`).
- **Tracking speed:** auto tracking works in real angles. It reads each camera's angle of view and position about four times a second. It drives the camera at the person's own speed plus a correction toward the framing mark, and speeds up sharply near the frame edge. It also learns how fast the camera really turns for the speed it was asked for, so zoomed-in shots, or camera modes that slow panning at tele, still keep up.
- **White balance:** a row under gain, shutter and iris. Cooler and warmer step the color temperature, and the middle picks auto, daylight, tungsten, 3200, 4300 or 5600 K, or matches another camera. Exposure shots save white balance too.
- **For Claude:**
  - `set_exposure` takes `white_balance`.
  - `match_exposure` copies gain, shutter, iris and white balance from one camera to the others, snapped to each model's values.
  - `camera_snapshots` returns a picture from each camera with color measurements (average RGB, red÷green and blue÷green cast, brightness, clipping), so cameras can be compared and matched.

## Video routing

**Engineer → Routing** (⇧⌘R) shows how pictures reach the screens:

- **Mixes:** what each M/E is for (M/E 1 the live stream, M/E 2 the side screens), what's on it, and quick buttons to switch the mix the volunteer doesn't run.
- **Screens and outputs:** every aux output, as picture → aux → the screen it feeds and how it's wired. Pick a new picture from the menu and it changes right away. Linked auxes (such as a pair of lobby TVs) switch together. Outputs that feed encoders, recorders or the patch bay can be hidden from volunteers.
- **Volunteer routing buttons:** route the screens the way you want, then save that as a button. The buttons sit in the bottom right of the main window, work like macros (one press can change several screens), and light up while the screens match them. Below them, a short summary says what each volunteer-facing screen is showing.

In the config file, this is `mixNames`, `screens` and `routes`. Claude can use `get_routing`, `route_screen` and `run_route_button`. `route_screen` refuses hidden outputs, such as the stream encoder, unless the call says `allow_hidden: true`.

## Graphics and lower thirds previews (NDI)

Tiles and the Next and Live monitors can show any NDI source, typically an Innovation Screens screen with an NDI output added. In Setup, under Volunteer source row, pick the NDI picture for a non-camera source such as Graphics. Under Key buttons, pick an NDI source with alpha (such as Innovation Screens' lower thirds sent with alpha). It is laid over the Next and Live pictures when the key is on them: on Live when it's on air, and on Next when it will be on air after the next Cut or Fade (a tied DSK or a key selected in the next transition).

Previews use NDI's low-bandwidth preview stream, so they cost little network or processor time. They need the NDI runtime on this Mac (NDI Tools). In the config file, it's the `ndi` field on a source or key, with the exact name from Setup or Claude's `list_ndi_sources`. The preview shows what Innovation Screens is drawing, not the switcher's actual output.

## Camera pictures over RTSP

Each camera's picture can come over RTSP (Setup, Cameras, Picture), which works with PTZOptics, OBSBOT and most IP cameras with no NDI license. Custom Tools Video speaks RTSP itself (`Sources/CueVideo/RTSPFeed.swift`): it asks for the video over the RTSP connection (TCP), reassembles H.264 or H.265 from RTP, and decodes each picture on the Mac's hardware decoder the moment it arrives. There is no buffering and no third-party library. Tiles, tracking and snapshots use the sub stream. The Next and Live monitors use the main stream. A dropped stream shows Offline with the reason and reconnects on its own (2 s, backing off to 10). In the config file, a camera takes `"video": "rtsp"` and, optionally, `rtspMain`, `rtspSub` (default `rtsp://host:554/1` and `/2`), `rtspTiles` and `rtspMonitors`. `CUEVIDEO_RTSPTEST=url,url` checks streams headlessly and only watches video.

## Auto tracking

**Track** (under the joystick) makes the Canon camera on Next follow the person nearest the middle of its shot. Click a person on the Next picture to follow them instead. Custom Tools Video finds people and their body landmarks (eyes, shoulders, hips, ankles) in the camera's preview picture with Apple's Vision framework. It works out whether the shot is **shoulders up**, **waist up** or **full length**, and frames it the way a broadcast operator would:

- Eyes near the upper third line, with headroom to suit the shot size.
- Frame edges between joints: mid-chest, just below the waist, or a little room under the feet.
- Lead room on the side the person faces or walks toward.
- A dead zone, so the camera doesn't chase small moves, with eased starts and stops.
- Slow zooms that hold the shot size as the person comes nearer or moves away.

The Close / Waist / Full buttons under Track reframe the shot. Zooming by hand keeps tracking going and holds the new size. Moving the joystick, recalling a shot or preset, or clicking the badge on a monitor stops tracking. The person being followed is outlined on every picture of that camera, and tracking carries on when the camera goes Live.

The preview runs slightly behind real time, so tracking suits someone walking the stage, not running. Follow speed (0.5 to 2), tilt on/off and zoom-to-hold-size are in Setup and the config file (`trackSpeed`, `trackTilt`, `trackZoom`). The framing numbers live in `ShotSize` in `Tracker.swift`. Claude can use `start_tracking`, `set_tracking_shot` and `stop_tracking`.

### Telling people apart

Tracking keeps to one person by what they look like (clothes, build and colouring, worked out on this Mac with Apple's Vision framework), as well as by where they were. When two people cross it stays with the one it was following. After losing sight it waits for that person and does not pick up whoever is nearest; the badge says "Lost them, looking" until they're back, and clicking a person on the picture follows them instead. It is not face recognition and stores nothing between runs. People dressed alike are harder to tell apart: then it carries on by position while they're in sight.

## Stage scan

**Engineer → Stage scan** (⇧⌘S), for before a service with everyone in place (rehearsal or soundcheck):

1. Each Canon camera that isn't on Live, tracking or held by another controller goes to a wide shot, and comes back afterwards. The wide shot is that camera's shot named **Stage** or **Wide** if it has one (worth making: frame the stage as tightly as covers everyone, so people are bigger in the picture). Otherwise it's where the camera points now, zoomed all the way out.
2. Custom Tools Video finds the people in each wide shot and works out the shot that frames each one from that camera (waist up by default), from the camera's own angles and angle of view.
3. It shows a small picture of each person per camera. A letter marks its guess at the same person on another camera. Type a name or role under one and the others with that letter fill in; fix any it got wrong.
4. **Save shots and names** adds a shot per labelled person to each camera's row in the shot grid (replacing the last scan's; shots made by hand are kept, and marked `"auto": true` in the config file), and remembers each person's look. Under Track, **Follow by name** then follows that person wherever they are in the shot. Names last until Custom Tools Video quits.

The shots are for where people stood during the scan. Claude can use `scan_stage`, `label_stage_scan` and `start_tracking` with `person`.

## Canon cameras take one controller at a time

Only one session controls a Canon camera at a time. If another controller (another
copy of Custom Tools Video or Custom Tools Cues, a Companion Canon connection, an RC-IP100) keeps
claiming the same cameras, the two trade control and the joystick seems broken.
Custom Tools Video shows "waiting for control" when this happens; close the other one.

## Testing without hardware

`python3 Tools/fake_atem.py 9910 --cams` starts a pretend ATEM and three pretend
VISCA cameras, then
`CUEVIDEO_HOST=127.0.0.1 CUEVIDEO_FAKECAMS=127.0.0.1 CUEVIDEO_SELFTEST=1 CUEVIDEO_SNAPSHOT=<folder> "./Custom Tools Video.app/Contents/MacOS/CueVideo"`
runs every command, prints the state after each, and writes screenshots. Self-tests
never write to the setup file. Never run the self-test against a switcher that is
live on a service.

For OBS, `python3 Tools/fake_obs.py [port] [--password PASSWORD] [--studio]` starts a
pretend OBS (obs-websocket 5) on 127.0.0.1 with seven scenes, including `Black`. Set the
switcher address to `obs://127.0.0.1` (plus `:port` if not 4455). It prints every request.
`swift test` also runs the OBS client against it (`Tests/CueATEMTests/OBSTests.swift`).

Keys: 1 to 0 put that source-row tile on Next, Shift plus a number cuts it to Live,
Space cuts, Return fades, arrows move the camera on Next.

## License

Apache License 2.0 (see `LICENSE` and `NOTICE`). The bundled Figtree font is under the SIL Open Font License 1.1 (`Resources/OFL.txt`). The Custom Tools name and logo are trademarks of Custom Tools LLC and aren't covered by the license. Test with your own gear before using it in a service; it's provided as is.
