# OBS Studio as the switcher

What was built: Custom Tools Video can use OBS Studio as its switcher in place of a Blackmagic
ATEM, over obs-websocket 5 (built into OBS Studio 28 and later). Setup and what works are in
the README under "OBS Studio as the switcher".

Code:

- `Sources/CueATEM/OBS.swift`: the OBS connection. It fills the same `ATEMState` the app
  already reads (M/E 1 only), so the views and MCP tools need no OBS-specific code.
- `Sources/CueATEM/ATEM.swift`: `connect` hands `obs://` addresses to OBS, and every
  switcher command goes to OBS when it is the switcher. Commands OBS can't do are logged as
  not sent.
- `Sources/CueVideo/SettingsView.swift`: the Switcher card takes `obs://` addresses and the
  OBS password (kept in the Keychain).
- `Tools/fake_obs.py`: a pretend OBS for testing, standard library only.
- `Tests/CueATEMTests/OBSTests.swift`: protocol checks and end-to-end runs against the pretend OBS.

How to test:

1. `swift build && swift test` on a Mac (the OBS tests start `Tools/fake_obs.py` themselves).
2. By hand: `python3 Tools/fake_obs.py --studio`, then `./build.sh` and open the app. In
   Setup > Switcher, type `obs://127.0.0.1` and press Connect. The source row lists seven
   scenes. Put one on Next, press Cut and Fade, Fade to Black twice, and Stream and Record.
   The fake prints each request. Try again without `--studio`, and with `--password test`
   (save `test` under OBS password).
3. Against real OBS on the booth PC, when it isn't live: enable the WebSocket server, connect
   with `obs://<PC address>`, add a scene named `Black`, and repeat step 2.

Not verified yet: a real OBS Studio install, and the Windows firewall on the OBS PC (it must
allow port 4455 from the Mac).

## Sermon buttons

Start sermon and End sermon split OBS's recording (obs-websocket `SplitRecordFile`) so the
sermon is its own file. OBS reports each new file with the `RecordFileChanged` event, and
the finished file in `RecordStateChanged` when recording stops. Code: `Sources/CueVideo/Sermon.swift`
(the sermon list and buttons), `SermonButton` in `ContentView.swift`, the `start_sermon`,
`end_sermon`, `set_sermon_details` and `sermon_status` tools, and `split`/`chapter` in `OBS.swift`.

How to test:

1. `python3 Tools/fake_obs.py`, connect to `obs://127.0.0.1`, open the Sermon button, type a
   title, press Start sermon (recording starts and the fake prints `SplitRecordFile`), then
   End sermon. `sermons.json` lists it with a file name like `2026-12-20 10-02-00.mp4`.
2. `python3 Tools/fake_obs.py --no-split`: Start sermon explains which OBS setting to turn on.
3. From the command line, as Companion would:
   `curl -X POST http://127.0.0.1:9911/call -H "x-cuevideo-token: $(cat ~/Library/Application\ Support/CueVideo/control-token)" -d '{"name":"start_sermon"}'`

## Full service file

When the recording stops after a sermon, `SermonDesk.joinService` finds the file before the
sermon (by name, same day), the sermon file and the file OBS saved at the stop, waits until
they stop growing, and joins them with AVFoundation (`AVMutableComposition` and a
passthrough export) into `<date> Full service.mp4` in the recordings folder. Code:
`Sources/CueVideo/ServiceJoin.swift`. Tests: `Tests/CueVideoTests/ServiceJoinTests.swift`
joins the three one-second clips in `Tests/Fixtures/recordings`.

How to test by hand: copy the three clips from `Tests/Fixtures/recordings` to a folder,
choose it as the recordings folder, and run the `join_service` tool after a sermon whose
file is `2026-12-20 10-02-00.mp4`, or play a whole service against real OBS with its
recordings folder shared to the Mac.
