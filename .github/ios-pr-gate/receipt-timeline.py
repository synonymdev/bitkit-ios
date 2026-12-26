import re
import sys
from pathlib import Path


events = re.compile(
    r"Showing sheet (?:lnurlWithdraw|receivedTx|send)(?: after delay)?"
    r"|Hiding sheet (?:lnurlWithdraw|receivedTx|send)"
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


for case in Path(sys.argv[1]).glob("*lnurl*/failure"):
    print("LNURL failure: application receipt timeline")
    for time, event in timeline(case):
        print(time, event)
