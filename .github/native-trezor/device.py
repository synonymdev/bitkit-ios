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
from trezorlib.transport.bridge import BridgeTransport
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
        if start:
            mnemonic = (
                " ".join(["all"] * 12)
                if os.environ.get("TREZOR_SIGNING_SMOKE_TEST") == "1"
                else Mnemonic("english").generate(strength=128)
            )
            debuglink.load_device(
                context.get_session(passphrase=None), mnemonic,
                pin=None, passphrase_protection=False, label="Bitkit Test Trezor",
            )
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


if sys.argv[1] == "check-app-transport":
    check_app_transport()
elif sys.argv[1] == "send-json":
    signal.alarm(3)
    if json.loads(sys.argv[2])["type"] != "emulator-press-yes":
        raise ValueError("Unsupported DebugLink command")
    debug = debuglink.DebugLink(UdpTransport("127.0.0.1:21325"))
    try:
        debug.press_yes()
    finally:
        debug.close()
else:
    signal.alarm(45)
    fixture(sys.argv[1] == "start")
