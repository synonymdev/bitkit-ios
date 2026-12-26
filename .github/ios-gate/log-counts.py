from collections import Counter
import json
import os
import sys

processes = Counter()
subsystems = Counter()
for line in sys.stdin:
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if not isinstance(event, dict) or not event.get("processImagePath"):
        continue
    processes[os.path.basename(event["processImagePath"])] += 1
    subsystems[event.get("subsystem") or "(none)"] += 1

json.dump({
    "seconds": 30,
    "events": sum(processes.values()),
    "apsd": processes["apsd"],
    "wallpaper": sum(count for name, count in processes.items() if "Poster" in name),
    "processes": dict(processes.most_common(20)),
    "subsystems": dict(subsystems.most_common(20)),
    "bitkitConsole": subsystems["to.bitkit"],
}, sys.stdout, indent=2)
