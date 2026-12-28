import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "native-regtest"))
from backend import check_fees, electrum_rpc, root


def wait_for_boost(txid, timeout=120, *, funding=False):
    if not re.fullmatch(r"[a-f0-9]{64}", txid):
        raise ValueError("Invalid Boost transaction ID")
    deadline = time.monotonic() + timeout
    consecutive = 0
    while time.monotonic() < deadline:
        started = time.monotonic()
        try:
            query = ["getrawtransaction", txid, "true"] if funding else ["getmempoolentry", txid]
            result = subprocess.run(
                ["bitcoin-cli", f"-datadir={root / 'bitcoin'}", *query],
                capture_output=True, timeout=3, check=True,
            )
            raw = electrum_rpc("blockchain.transaction.get", [txid])
            if not isinstance(raw, str) or not raw:
                raise ValueError("Missing Electrum transaction")
            if funding:
                transaction = json.loads(result.stdout)
                if transaction.get("confirmations", 0) < 1 or transaction.get("hex") != raw:
                    raise ValueError("Funding transaction not confirmed or mismatched")
            relay = electrum_rpc("blockchain.relayfee", [])
            estimate = electrum_rpc("blockchain.estimatefee", [2])
            if not all(isinstance(value, (int, float)) for value in (relay, estimate)):
                raise ValueError("Invalid Electrum fees")
            if time.monotonic() - started > 2:
                raise TimeoutError("Incomplete readiness window")
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"Boost readiness interrupted: {type(error).__name__}", flush=True)
            consecutive = 0
        else:
            consecutive += 1
            if consecutive == 5 and time.monotonic() < deadline:
                stage = "confirmed funding" if funding else "unconfirmed transaction"
                print(f"Boost ready: {stage} and Electrum fees verified")
                return
        time.sleep(2)
    raise TimeoutError("Boost backend not ready; confirmation not submitted")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("txid")
    parser.add_argument("--funding", action="store_true")
    args = parser.parse_args()
    check_fees()
    wait_for_boost(args.txid, funding=args.funding)
