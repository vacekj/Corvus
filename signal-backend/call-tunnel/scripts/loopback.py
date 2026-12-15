#!/usr/bin/env python3
"""Two signal-call-tunnel processes call each other on this machine; the signaling is relayed here.

    loopback.py [path/to/signal-call-tunnel] [seconds connected]

Checks what a real call needs from the tunnel (start, offer/answer, ICE, accept, CONNECTED, hangup)
without Signal's servers or another person. Exit code 0 when both sides reach CONNECTED.
"""
import base64, json, os, subprocess, sys, threading, time, queue

tunnel = sys.argv[1] if len(sys.argv) > 1 else "/Applications/Corvus.app/Contents/MacOS/signal-call-tunnel"
hold = float(sys.argv[2]) if len(sys.argv) > 2 else 3
CALL = 424242
keys = {"A": base64.b64encode(os.urandom(32)).decode(), "B": base64.b64encode(os.urandom(32)).decode()}
events = queue.Queue()

def spawn(name, outgoing, device):
    p = subprocess.Popen([tunnel], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    p.stdin.write(json.dumps({"call_id": CALL, "is_outgoing": outgoing, "local_device_id": device}) + "\n")
    def out():
        for l in p.stdout:
            events.put((name, l.strip()))
        events.put((name, None))
    def err():
        for l in p.stderr:
            sys.stderr.write(f"[{name} log] {l}")
    threading.Thread(target=out, daemon=True).start()
    threading.Thread(target=err, daemon=True).start()
    return p

procs = {"A": spawn("A", True, 1), "B": spawn("B", False, 2)}

def send(name, o):
    print(f"-> {name} {o['type']}", flush=True)
    procs[name].stdin.write(json.dumps(o) + "\n")
    procs[name].stdin.flush()

other = {"A": "B", "B": "A"}
state = {"A": "", "B": ""}
ready = set()
connected_at = None
deadline = time.time() + 40
ok = False
while time.time() < deadline:
    try:
        name, line = events.get(timeout=0.5)
    except queue.Empty:
        if connected_at and time.time() - connected_at > hold:
            send("A", {"type": "hangup"})
            ok = True
            break
        continue
    if line is None:
        print(f"<- {name} exited ({procs[name].wait()})", flush=True)
        break
    try:
        o = json.loads(line)
    except ValueError:
        print(f"<- {name} {line}"); continue
    t = o.get("type")
    print(f"<- {name} {t} {o.get('state', '')} {o.get('reason', '')} {o.get('message', '')}".rstrip(), flush=True)
    if t == "ready":
        ready.add(name)
        if name == "A":
            send("A", {"type": "createOutgoingCall", "callId": CALL, "peerId": "B"})
            send("A", {"type": "proceed", "callId": CALL, "hideIp": False, "iceServers": []})
    elif t == "sendOffer":
        send("B", {"type": "receivedOffer", "callId": CALL, "peerId": "A", "senderDeviceId": 1, "opaque": o["opaque"],
                   "age": 0, "senderIdentityKey": keys["A"], "receiverIdentityKey": keys["B"]})
        send("B", {"type": "proceed", "callId": CALL, "hideIp": False, "iceServers": []})
    elif t == "sendAnswer":
        send("A", {"type": "receivedAnswer", "opaque": o["opaque"], "senderDeviceId": 2,
                   "senderIdentityKey": keys["B"], "receiverIdentityKey": keys["A"]})
    elif t == "sendIce":
        dev = 1 if name == "A" else 2
        send(other[name], {"type": "receivedIce", "senderDeviceId": dev, "candidates": [c["opaque"] for c in o["candidates"]]})
    elif t == "sendHangup":
        # "accepted"/"declined"/"busy" with a device id tell the peer's *other* devices to stop ringing;
        # the device it names keeps the call (corvus-calls drops it the same way).
        if o.get("hangupType", "normal") == "normal" and not connected_at:
            send(other[name], {"type": "hangup"})
    elif t == "stateChange":
        state[name] = o.get("state", "")
        if name == "B" and state["B"] in ("LOCAL_RINGING", "RINGING_INCOMING", "Ringing", "LocalRinging"):
            send("B", {"type": "accept"})
        if state[name] in ("Ended", "Concluded") and not ok:
            break
        if state["A"].upper().startswith("CONNECTED") and state["B"].upper().startswith("CONNECTED") and not connected_at:
            connected_at = time.time()
            print("== both sides connected", flush=True)

for p in procs.values():
    try:
        p.stdin.close()
    except Exception:
        pass
time.sleep(1)
for p in procs.values():
    if p.poll() is None:
        p.terminate()
print("RESULT", "connected" if ok else f"failed (A={state['A']}, B={state['B']})")
sys.exit(0 if ok else 1)
