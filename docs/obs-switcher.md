# OBS Studio as the switcher

What was built: Churchfront Video can use OBS Studio as its switcher in place of a Blackmagic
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
