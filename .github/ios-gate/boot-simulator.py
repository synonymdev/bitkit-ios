import json
import os
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path
from uuid import UUID


SERVICES = ("com.apple.apsd", "com.apple.PosterBoard")


def simctl(*args, timeout=60):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True, timeout=timeout)


def select_device(devices, version, name):
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")
    device, = [d for d in devices[runtime] if d["name"] == name]
    return str(UUID(device["udid"])).upper(), device["state"]


def configure(directory):
    # launchd_sim reads this per-device override store before starting simulator services.
    directory.mkdir(mode=0o700, exist_ok=True)
    store = directory / "disabled.plist"
    overrides = plistlib.loads(store.read_bytes()) if store.exists() else {}
    overrides.update(dict.fromkeys(SERVICES, True))
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as tmp:
        plistlib.dump(overrides, tmp)
    os.replace(tmp.name, store)


def verify(udid):
    def launchctl(*args):
        return subprocess.check_output(
            ["xcrun", "simctl", "spawn", udid, "launchctl", *args],
            stderr=subprocess.STDOUT, text=True, timeout=60,
        )

    def disabled():
        return set(re.findall(r'"([^"]+)"\s*=>\s*(?:true|disabled)\b',
                              launchctl("print-disabled", "system")))

    def loaded():
        return set(SERVICES).intersection(
            line.split()[-1] for line in launchctl("list").splitlines() if line.strip()
        )

    missing = set(SERVICES) - disabled()
    for label in sorted(missing):
        launchctl("disable", "system/" + label)
    active = loaded()
    for label in sorted(active):
        try:
            launchctl("bootout", "system/" + label)
        except subprocess.CalledProcessError as error:
            if error.returncode != 3:
                raise
    if (missing and not disabled().issuperset(SERVICES)) or (active and loaded()):
        raise RuntimeError("Simulator did not apply service overrides")
    print("Disabled on simulator:", ", ".join(SERVICES))


def main():
    if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        raise RuntimeError("Expected a disposable GitHub-hosted simulator")
    devices = json.loads(simctl("list", "devices", "available", "-j"))["devices"]
    udid, state = select_device(devices, os.environ["SIMULATOR_OS_VERSION"], os.environ["SIMULATOR_NAME"])
    if state == "Shutdown":
        configure(Path("/private/var/tmp") / f"com.apple.CoreSimulator.SimDevice.{udid}")
    elif state != "Booted":
        raise RuntimeError(f"Unexpected simulator state: {state}")
    print(simctl("bootstatus", udid, "-b", timeout=540))
    verify(udid)
    with open(os.environ["GITHUB_ENV"], "a") as env:
        print(f"SIMULATOR_UDID={udid}", file=env)


if __name__ == "__main__":
    main()
