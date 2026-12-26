import json
import math
import re
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path


def summary(values):
    ordered = sorted(values)
    return {
        "count": len(ordered),
        "totalMs": sum(ordered),
        "p95Ms": ordered[math.ceil(len(ordered) * 0.95) - 1],
        "p99Ms": ordered[math.ceil(len(ordered) * 0.99) - 1],
        "maxMs": ordered[-1],
    }


def host_samples(path):
    samples = {}
    if not path.exists():
        return samples
    for line in path.read_text(errors="replace").splitlines():
        if " UTC " in line:
            stamp = datetime.strptime(line, "%a %b %d %H:%M:%S UTC %Y")
            samples[stamp.replace(tzinfo=timezone.utc).timestamp()] = []
        elif samples and re.match(r"^\s*\d+\s+\d+\.\d+\s+\d+\s+", line):
            top = samples[next(reversed(samples))]
            if len(top) < 5:
                _, cpu, _, process = line.split(maxsplit=3)
                top.append({"process": Path(process).name, "cpuPercent": float(cpu)})
    return samples


response = re.compile(
    r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d:\d{3}) - .*?\[HTTP\] <-- \w+ "
    r"/session/[^/ ]+/(\w+)\S* \d{3} (\d+) ms"
)
commands = defaultdict(list)
slow = []
path = Path(sys.argv[1])
samples = host_samples(path.parent.parent / "host-resources.log")
windows = {}
markers = path.with_name("test-times.ndjson")
if markers.exists():
    for line in markers.read_text().splitlines():
        marker = json.loads(line)
        windows.setdefault(marker["id"], {})[marker["event"]] = marker["ms"]
tests = defaultdict(list)
with path.open(errors="replace") as log:
    for line in log:
        match = response.match(line)
        if not match:
            continue
        timestamp, command, duration = match.groups()
        ms = int(duration)
        commands[command].append(ms)
        end = datetime.strptime(timestamp, "%Y-%m-%d %H:%M:%S:%f").replace(tzinfo=timezone.utc)
        ended_ms = round(end.timestamp() * 1000)
        test = next((name for name, window in windows.items()
                     if window.get("start", math.inf) <= ended_ms <= window.get("end", -1)), None)
        if test:
            tests[test].append(ms)
        if ms >= 5000:
            entry = {"endedUtc": end.isoformat(), "command": command, "ms": ms, "test": test}
            if samples:
                middle = end.timestamp() - ms / 2000
                nearest = min(samples, key=lambda stamp: abs(stamp - middle))
                if abs(nearest - middle) <= 60:
                    entry["sampleUtc"] = datetime.fromtimestamp(nearest, timezone.utc).isoformat()
                    entry["topCpu"] = samples[nearest]
            slow.append(entry)

if not commands:
    raise SystemExit("No timestamped Appium responses found")
stats = {name: summary(values) for name, values in commands.items()}
print("Appium latency:", json.dumps(stats), file=sys.stderr)
per_test = {name: summary(values) for name, values in tests.items()}
if per_test:
    print("Appium commands by test:", json.dumps(per_test), file=sys.stderr)
json.dump({"commands": stats, "tests": per_test, "slow": slow}, sys.stdout, indent=2)
