import json
import re
import sys
from pathlib import Path


events = re.compile(
    r"Showing sheet (?:scanner|lnurlWithdraw|receivedTx|send)(?: after delay)?"
    r"|Hiding sheet (?:scanner|lnurlWithdraw|receivedTx|send)"
    r"|hideSheetIfActive skipped for (?:scanner|lnurlWithdraw|receivedTx) \(active: none\)"
    r"|Skipping received-transaction sheet while send is active"
    r"|LNURL withdraw completed"
    r"|Payment received: .*?amountMsat: (\d+)"
)
timestamp = re.compile(r"^\[([\d: .-]+ UTC)\]")


def timeline(directory):
    rows = set()
    for path in directory.rglob("bitkit_foreground*.log"):
        with path.open(errors="replace") as log:
            for line in log:
                time = timestamp.match(line)
                if not time:
                    continue
                for event in events.finditer(line):
                    amount = event.group(1)
                    label = f"Received {amount} msat" if amount else event.group()
                    rows.add((time.group(1), label))
    return sorted(rows)


def missing_receipt(case, rows):
    try:
        message = json.loads((case / "failure.json").read_text())["error"]["message"]
    except (OSError, ValueError, KeyError, TypeError):
        return False
    if not isinstance(message, str) or not re.search(
        r'element \("~ReceivedTransaction"\) still not displayed after \d+ms', message
    ):
        return False
    received = False
    for _, event in reversed(rows):
        if event.startswith("Showing sheet lnurlWithdraw"):
            return received
        if event.startswith("Received "):
            received = True
        if event == "Hiding sheet receivedTx" or event.startswith(("Showing sheet send", "Showing sheet scanner")):
            return False
    return False


if __name__ == "__main__":
    for case in Path(sys.argv[1]).glob("*lnurl*/failure"):
        print("LNURL failure: application receipt timeline")
        rows = timeline(case)
        for time, event in rows:
            print(time, event)
        if missing_receipt(case, rows):
            print("::warning title=LNURL receipt timeout (#1914)::Payment received but receipt not observed. "
                  "See https://github.com/synonymdev/bitkit-ios/issues/1914")
