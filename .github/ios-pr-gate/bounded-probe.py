import os
import signal
import subprocess
import sys


def main():
    timeout = int(sys.argv[1])
    command = sys.argv[2:]
    process = subprocess.Popen(command, start_new_session=True)
    try:
        return process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"::warning::Simulator probe ({command[0]}) timed out after {timeout}s", file=sys.stderr)
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait(timeout=5)
        return 124


if __name__ == "__main__":
    sys.exit(main())
