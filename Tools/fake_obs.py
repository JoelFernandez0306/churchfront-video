#!/usr/bin/env python3
"""A pretend OBS Studio WebSocket server (obs-websocket 5), for testing Custom Tools Video
with OBS as the switcher, with no OBS installed.

    python3 Tools/fake_obs.py [port] [--password PASSWORD] [--studio] [--no-split] [--host ADDRESS]

Then set the switcher address in Setup to obs://127.0.0.1 (add :port if not 4455) and,
with --password, save the same password under it. Speaks enough of obs-websocket 5 to
log in (with or without a password), list scenes, switch preview and program (with or
without studio mode), run transitions, and start and stop streaming and recording. Prints
every request. Recordings can be split into a new file (as with OBS's Automatic File
Splitting set to split manually); --no-split answers as an OBS with splitting turned off.
File names are made up and nothing is written. Listens on 127.0.0.1 unless --host says
otherwise. Standard library only.
"""
import base64, hashlib, json, os, socket, struct, sys, threading, time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

args = sys.argv[1:]
PORT = int(args[0]) if args and args[0].isdigit() else 4455
PASSWORD = args[args.index("--password") + 1] if "--password" in args else ""
HOST = args[args.index("--host") + 1] if "--host" in args else "127.0.0.1"

# Top to bottom, as OBS's Scenes list shows them.
SCENES = ["Center Camera", "Left Camera", "Right Camera", "ProPresenter", "Baptism Phone", "Walk-in Loop", "Black"]
TRANSITIONS = [("Cut", "cut_transition"), ("Fade", "fade_transition")]


class OBS:
    def __init__(self):
        self.lock = threading.Lock()
        self.clients = []
        self.studio = "--studio" in args
        self.program = SCENES[0]
        self.preview = SCENES[1]
        self.transition = "Fade"
        self.streaming = False
        self.recording = False
        self.file_number = 0
        self.file = None

    def new_file(self):
        self.file_number += 1
        self.file = "C:\\Users\\Booth\\Videos\\2026-12-20 10-%02d-00.mp4" % self.file_number
        return self.file

    def scene_list(self):
        n = len(SCENES)
        return [{"sceneIndex": n - 1 - i, "sceneName": s, "sceneUuid": "uuid-%d" % i} for i, s in enumerate(SCENES)]

    def broadcast(self, event, data=None):
        msg = {"op": 5, "d": {"eventType": event, "eventIntent": 1, "eventData": data or {}}}
        for c in list(self.clients):
            c.send_json(msg)

    def go_live(self, scene):
        self.broadcast("SceneTransitionStarted", {"transitionName": self.transition})
        self.program = scene
        self.broadcast("CurrentProgramSceneChanged", {"sceneName": scene})
        self.broadcast("SceneTransitionEnded", {"transitionName": self.transition})

    def run(self, rtype, data):
        """Returns (ok, code, comment, responseData)."""
        print("request", rtype, json.dumps(data) if data else "", flush=True)
        with self.lock:
            if rtype == "GetVersion":
                return True, 100, None, {"obsVersion": "31.0.0", "obsWebSocketVersion": "5.5.4", "rpcVersion": 1}
            if rtype == "GetStudioModeEnabled":
                return True, 100, None, {"studioModeEnabled": self.studio}
            if rtype == "SetStudioModeEnabled":
                self.studio = bool(data.get("studioModeEnabled"))
                self.broadcast("StudioModeStateChanged", {"studioModeEnabled": self.studio})
                return True, 100, None, None
            if rtype == "GetSceneList":
                return True, 100, None, {"currentProgramSceneName": self.program,
                                         "currentPreviewSceneName": self.preview if self.studio else None,
                                         "scenes": self.scene_list()}
            if rtype == "GetSceneTransitionList":
                return True, 100, None, {"currentSceneTransitionName": self.transition,
                                         "transitions": [{"transitionName": n, "transitionKind": k, "transitionFixed": k == "cut_transition"} for n, k in TRANSITIONS]}
            if rtype == "SetCurrentSceneTransition":
                name = data.get("transitionName")
                if name not in [n for n, _ in TRANSITIONS]:
                    return False, 600, "No transition was found by the name of `%s`." % name, None
                self.transition = name
                return True, 100, None, None
            if rtype in ("SetCurrentProgramScene", "SetCurrentPreviewScene"):
                name = data.get("sceneName")
                if name not in SCENES:
                    return False, 600, "No source was found by the name of `%s`." % name, None
                if rtype == "SetCurrentPreviewScene":
                    if not self.studio:
                        return False, 506, "Studio mode is not active.", None
                    self.preview = name
                    self.broadcast("CurrentPreviewSceneChanged", {"sceneName": name})
                else:
                    self.go_live(name)
                return True, 100, None, None
            if rtype == "TriggerStudioModeTransition":
                if not self.studio:
                    return False, 506, "Studio mode is not active.", None
                old = self.program
                self.go_live(self.preview)
                self.preview = old
                self.broadcast("CurrentPreviewSceneChanged", {"sceneName": old})
                return True, 100, None, None
            if rtype == "SetTBarPosition":
                if not self.studio:
                    return False, 506, "Studio mode is not active.", None
                if data.get("release", True) and float(data.get("position", 0)) >= 0.999:
                    old = self.program
                    self.go_live(self.preview)
                    self.preview = old
                    self.broadcast("CurrentPreviewSceneChanged", {"sceneName": old})
                return True, 100, None, None
            if rtype in ("StartStream", "StopStream", "StartRecord", "StopRecord"):
                on = rtype.startswith("Start")
                if "Stream" in rtype:
                    if self.streaming == on:
                        return False, 500, "Stream is %s." % ("already active" if on else "not active"), None
                    self.streaming = on
                    if on:
                        self.broadcast("StreamStateChanged", {"outputActive": False, "outputState": "OBS_WEBSOCKET_OUTPUT_STARTING"})
                    self.broadcast("StreamStateChanged", {"outputActive": on, "outputState": "OBS_WEBSOCKET_OUTPUT_%s" % ("STARTED" if on else "STOPPED")})
                else:
                    if self.recording == on:
                        return False, 500 if on else 501, "Record is %s." % ("already active" if on else "not active"), None
                    self.recording = on
                    if on:
                        self.new_file()
                    self.broadcast("RecordStateChanged", {"outputActive": on, "outputState": "OBS_WEBSOCKET_OUTPUT_%s" % ("STARTED" if on else "STOPPED"),
                                                          "outputPath": None if on else self.file})
                return True, 100, None, None
            if rtype == "SplitRecordFile":
                if not self.recording:
                    return False, 501, "The record output is not running.", None
                if "--no-split" in args:
                    return False, 403, "The record output does not have file splitting enabled.", None
                self.broadcast("RecordFileChanged", {"newOutputPath": self.new_file()})
                return True, 100, None, None
            if rtype == "CreateRecordChapter":
                if not self.recording:
                    return False, 501, "The record output is not running.", None
                return True, 100, None, None
            if rtype == "GetStreamStatus":
                return True, 100, None, {"outputActive": self.streaming, "outputReconnecting": False}
            if rtype == "GetRecordStatus":
                return True, 100, None, {"outputActive": self.recording, "outputPaused": False}
            return False, 204, "Your request type is not valid.", None


obs = OBS()


class Client:
    def __init__(self, sock):
        self.sock = sock
        self.wlock = threading.Lock()
        self.identified = False
        self.salt = base64.b64encode(os.urandom(32)).decode()
        self.challenge = base64.b64encode(os.urandom(32)).decode()

    def frame(self, opcode, payload):
        n = len(payload)
        head = bytes([0x80 | opcode])
        if n < 126:
            head += bytes([n])
        elif n < 65536:
            head += bytes([126]) + struct.pack(">H", n)
        else:
            head += bytes([127]) + struct.pack(">Q", n)
        with self.wlock:
            try:
                self.sock.sendall(head + payload)
            except OSError:
                pass

    def send_json(self, msg):
        self.frame(0x1, json.dumps(msg).encode())

    def close(self, code, reason=""):
        print("closing with", code, reason, flush=True)
        self.frame(0x8, struct.pack(">H", code) + reason.encode())
        time.sleep(0.1)
        try:
            self.sock.close()
        except OSError:
            pass

    def read_exact(self, n):
        out = b""
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError
            out += chunk
        return out

    def read_frame(self):
        b0, b1 = self.read_exact(2)
        opcode, masked, n = b0 & 0x0F, b1 & 0x80, b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", self.read_exact(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", self.read_exact(8))[0]
        if n > 4 << 20:
            raise ConnectionError
        mask = self.read_exact(4) if masked else b"\0\0\0\0"
        data = bytes(c ^ mask[i % 4] for i, c in enumerate(self.read_exact(n)))
        return opcode, data

    def handshake(self):
        req = b""
        while b"\r\n\r\n" not in req:
            chunk = self.sock.recv(4096)
            if not chunk or len(req) > 16384:
                raise ConnectionError
            req += chunk
        key = ""
        for line in req.decode(errors="replace").split("\r\n"):
            if line.lower().startswith("sec-websocket-key:"):
                key = line.split(":", 1)[1].strip()
        accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
        self.sock.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           "Sec-WebSocket-Accept: %s\r\nSec-WebSocket-Protocol: obswebsocket.json\r\n\r\n" % accept).encode()
                          if b"obswebsocket.json" in req else
                          ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           "Sec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())

    def expected_auth(self):
        secret = base64.b64encode(hashlib.sha256((PASSWORD + self.salt).encode()).digest()).decode()
        return base64.b64encode(hashlib.sha256((secret + self.challenge).encode()).digest()).decode()

    def serve(self):
        try:
            self.handshake()
            hello = {"obsWebSocketVersion": "5.5.4", "rpcVersion": 1}
            if PASSWORD:
                hello["authentication"] = {"challenge": self.challenge, "salt": self.salt}
            self.send_json({"op": 0, "d": hello})
            while True:
                opcode, data = self.read_frame()
                if opcode == 0x8:
                    self.frame(0x8, data[:2])
                    break
                if opcode == 0x9:
                    self.frame(0xA, data)
                    continue
                if opcode not in (0x1, 0x2):
                    continue
                try:
                    msg = json.loads(data)
                    op, d = msg["op"], msg.get("d", {})
                except (ValueError, KeyError, TypeError):
                    self.close(4002, "Message could not be decoded")
                    return
                if not self.identified:
                    if op != 1:
                        self.close(4007, "Not identified")
                        return
                    if PASSWORD and d.get("authentication") != self.expected_auth():
                        self.close(4009, "Authentication failed.")
                        return
                    self.identified = True
                    print("client identified", flush=True)
                    self.send_json({"op": 2, "d": {"negotiatedRpcVersion": 1}})
                    obs.clients.append(self)
                    continue
                if op == 6:
                    ok, code, comment, resp = obs.run(d.get("requestType", ""), d.get("requestData") or {})
                    out = {"requestType": d.get("requestType"), "requestId": d.get("requestId"),
                           "requestStatus": {"result": ok, "code": code}}
                    if comment:
                        out["requestStatus"]["comment"] = comment
                    if resp is not None:
                        out["responseData"] = resp
                    self.send_json({"op": 7, "d": out})
                elif op == 8:
                    results = []
                    for r in d.get("requests", []):
                        ok, code, comment, resp = obs.run(r.get("requestType", ""), r.get("requestData") or {})
                        res = {"requestType": r.get("requestType"), "requestStatus": {"result": ok, "code": code}}
                        if comment:
                            res["requestStatus"]["comment"] = comment
                        if resp is not None:
                            res["responseData"] = resp
                        results.append(res)
                        if not ok and d.get("haltOnFailure"):
                            break
                    self.send_json({"op": 9, "d": {"requestId": d.get("requestId"), "results": results}})
        except (ConnectionError, OSError):
            pass
        finally:
            if self in obs.clients:
                obs.clients.remove(self)
            try:
                self.sock.close()
            except OSError:
                pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((HOST, PORT))
    srv.listen(8)
    print("fake OBS on %s:%d, password %s, studio mode %s" % (HOST, PORT, "on" if PASSWORD else "off", "on" if obs.studio else "off"), flush=True)
    while True:
        sock, _ = srv.accept()
        threading.Thread(target=Client(sock).serve, daemon=True).start()


if __name__ == "__main__":
    main()
