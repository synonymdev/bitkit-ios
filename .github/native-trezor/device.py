import json
import os
import signal
import sys
import time
from urllib.parse import quote

import requests
from mnemonic import Mnemonic
from trezorlib import btc, debuglink, messages
from trezorlib.tools import parse_path
from trezorlib.transport.bridge import BridgeException, BridgeTransport
from trezorlib.transport.udp import UdpTransport


def check_app_transport():
    # Bitkit's URLSession sends no Origin header, unlike trezorlib.
    def post(path, body=None):
        response = requests.post(
            f"http://127.0.0.1:21325/{path}", data=body, timeout=5,
            headers={"Content-Type": "text/plain"} if body else {},
        )
        response.raise_for_status()
        return response

    device, = post("enumerate").json()
    path = quote(device["path"], safe="")
    session = post(f"acquire/{path}/null").json()["session"]
    try:
        # Empty Initialize frame must return Features (message 17).
        if not post(f"call/{session}", "000000000000").text.startswith("0011"):
            raise RuntimeError("Bridge did not return Features for Initialize")
    finally:
        post(f"release/{session}")


def approve_send():
    debug = debuglink.DebugLink(UdpTransport("127.0.0.1:21325"))
    try:
        previous = None
        while True:
            layout = debug.read_layout(wait=False)
            title = layout.title()
            if (
                "ButtonPage" in layout.all_components()
                and title in ("Recipient #1", "Amount #1", "Confirm Locktime", "Summary")
                and title != previous
            ):
                print(f"Approving emulator prompt: {title}", flush=True)
                debug.press_yes(wait=False)
                previous = title
            time.sleep(0.2)
    finally:
        debug.close()


def seed_emulator():
    for _ in range(60):
        devices = list(UdpTransport.enumerate())
        if devices:
            break
        time.sleep(0.25)
    transport, = devices
    with transport, debuglink.TrezorTestContext(
        transport, debug_transport=UdpTransport("127.0.0.1:21325")
    ) as context:
        mnemonic = (
            " ".join(["all"] * 12)
            if os.environ.get("TREZOR_SIGNING_SMOKE_TEST") == "1"
            else Mnemonic("english").generate(strength=128)
        )
        debuglink.load_device(
            context.get_session(passphrase=None), mnemonic,
            pin=None, passphrase_protection=False, label="Bitkit Test Trezor",
        )


def fixture(start):
    for _ in range(60 if start else 1):
        devices = list(BridgeTransport.enumerate())
        if devices:
            break
        time.sleep(0.25)
    if len(devices) != 1:
        raise RuntimeError(f"Expected one Trezor emulator, got {len(devices)}. Check bridge.log and emulator.log")
    transport, = devices
    path = "m/84h/1h/0h/0/0"
    with transport, debuglink.TrezorTestContext(
        transport, debug_transport=UdpTransport("127.0.0.1:21325")
    ) as context:
        with context.get_session() as session:
            address = btc.get_address(
                session, "Regtest", parse_path(path),
                script_type=messages.InputScriptType.SPENDWITNESS,
            )
    if not address.startswith("bcrt1"):
        raise ValueError("Expected a regtest address")
    print(json.dumps({
        "bridgeUrl": "http://127.0.0.1:21325", "dashboardUrl": "", "mnemonic": None,
        "address": {"coin": "Regtest", "path": path, "value": address},
    }))


if sys.argv[1] == "seed":
    signal.alarm(150)
    seed_emulator()
elif sys.argv[1] == "approve-send":
    signal.alarm(180)
    approve_send()
elif sys.argv[1] in ("start", "status"):
    signal.alarm(150 if sys.argv[1] == "start" else 45)
    try:
        fixture(sys.argv[1] == "start")
    except BridgeException as error:
        # A failed release can mask the original read error during context teardown.
        cause = error
        while sys.argv[1] == "start" and isinstance(cause, BridgeException):
            if cause.status == 400 and cause.message == "A transfer error has occurred.":
                print(f"Bridge startup transfer failed: {cause.path}", file=sys.stderr)
                sys.exit(os.EX_TEMPFAIL)
            cause = cause.__context__
        raise
    if sys.argv[1] == "start":
        check_app_transport()
else:
    raise SystemExit("Unknown emulator command")
