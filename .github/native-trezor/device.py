import json
import signal
import sys
import time

from trezorlib import btc, debuglink, messages
from trezorlib.tools import parse_path
from trezorlib.transport.bridge import BridgeTransport
from trezorlib.transport.udp import UdpTransport


def fixture(start):
    for _ in range(60 if start else 1):
        devices = list(BridgeTransport.enumerate())
        if devices:
            break
        time.sleep(0.25)
    transport, = devices
    path = "m/84h/1h/0h/0/0"
    with transport, debuglink.TrezorTestContext(
        transport, debug_transport=UdpTransport("127.0.0.1:21325")
    ) as context:
        if start:
            debuglink.load_device(
                context.get_session(passphrase=None), " ".join(["all"] * 12),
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


if sys.argv[1] == "send-json":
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
