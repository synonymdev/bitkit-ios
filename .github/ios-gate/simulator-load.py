import os
import re
import subprocess
import time
from pathlib import Path


def background_posters(processes):
    rows = {}
    for line in processes.splitlines():
        fields = line.split(maxsplit=3)
        if len(fields) == 4:
            pid, parent, nice, command = fields
            rows[int(pid)] = (int(parent), int(nice), Path(command).name.strip("()"))
    simulators = {pid for pid, (_, _, name) in rows.items() if name == "launchd_sim"}
    for pid, (parent, nice, name) in rows.items():
        if parent not in simulators or nice >= 15:
            continue
        if name in {"KaleidoscopePost", "ExtragalacticPos"} or re.fullmatch(r"\w+Poster(?:E|Ex|Ext|Exte|Exten|Extension)?", name):
            yield pid, name


if __name__ == "__main__":
    while True:
        processes = subprocess.check_output(["ps", "-axo", "pid=,ppid=,nice=,comm="], text=True)
        for pid, name in background_posters(processes):
            try:
                os.setpriority(os.PRIO_PROCESS, pid, 15)
                print(f"Lowered simulator wallpaper priority: {name} ({pid})", flush=True)
            except ProcessLookupError:
                continue
            except PermissionError:
                print(f"Cannot adjust simulator wallpaper priority: {name}", flush=True)
        time.sleep(15)
