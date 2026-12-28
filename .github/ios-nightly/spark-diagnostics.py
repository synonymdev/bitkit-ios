import re
import sys
from collections import deque
from pathlib import Path


events = re.compile(
    r"disconnect\w*|reconnect\w*|peer connected|timed? ?out|connection (?:error|refused|reset)"
    r"|insufficient (?:funds|balance|capacity|liquidity)|channel unavailable|route not found"
    r"|no route|failed to find a route|route not available|failed to send|payment (?:failed|sent)"
    r"|invoice expired|invalid invoice|duplicate payment|channel closed|htlc (?:failed|rejected)"
    r"|outbound capacity|chain sync|failed to poll|unavailable|panic|fatal|error",
    re.I,
)
timestamp = re.compile(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?")
for service in ("alice", "lightning", "channel", "sspd", "operator-0", "operator-1", "operator-2"):
    path = Path(sys.argv[1]) / f"{service}.log"
    if not path.is_file():
        continue
    recent = deque(maxlen=150)
    with path.open(errors="replace") as log:
        for line in log:
            matches = events.findall(line)
            if matches:
                time = timestamp.search(line)
                recent.append((time.group() if time else "-", ", ".join(dict.fromkeys(matches))))
    for time, labels in recent:
        print(time, service, labels)
