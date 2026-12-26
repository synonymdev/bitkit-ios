import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time
import urllib.request


root = Path(os.environ["RUNNER_TEMP"]) / "regtest"
logs = root / "logs"
loopback = "127.0.0.1"


def start(name, *args, cwd=root, **env):
    with (logs / f"{name}.log").open("w") as log:
        child = subprocess.Popen(
            args, cwd=cwd, env={**os.environ, **env}, start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
        )
    (root / f"{name}.pid").write_text(str(child.pid))
    return child


def stop():
    for name in ("lnd", "electrs", "backup", "fees", "bitcoin"):
        pidfile = root / f"{name}.pid"
        if not pidfile.exists():
            continue
        pid = int(pidfile.read_text())
        try:
            os.kill(pid, signal.SIGTERM)
            for _ in range(50):
                time.sleep(0.1)
                os.kill(pid, 0)
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        pidfile.unlink()


def wait_for(child, name, check):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if child.poll() is not None:
            raise RuntimeError(f"{name} exited with status {child.returncode}")
        try:
            if check():
                print(f"{name} ready", flush=True)
                return
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
        time.sleep(1)
    raise TimeoutError(f"{name} not ready after 120 seconds")


def electrum_rpc(method, params):
    with socket.create_connection((loopback, 60001), timeout=3) as sock:
        request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
        sock.sendall(json.dumps(request).encode() + b"\n")
        response = json.loads(sock.makefile().readline())
        if response.get("error") or response.get("result") is None:
            raise ValueError(f"{method} failed")
        return response["result"]


def electrum_ready():
    return electrum_rpc("blockchain.headers.subscribe", []).get("height", 0) >= 101


def check_fees():
    for attempt in range(1, 4):
        started = time.monotonic()
        try:
            with urllib.request.urlopen("http://127.0.0.1:23080/btc-fee-estimates.json", timeout=3) as response:
                if not json.load(response).get("fee_by_block_target"):
                    raise ValueError("Missing fee fixture")
            relay = electrum_rpc("blockchain.relayfee", [])
            estimate = electrum_rpc("blockchain.estimatefee", [2])
            # A fresh regtest chain can legitimately report -1 (insufficient history).
            if not isinstance(estimate, (int, float)) or not isinstance(relay, (int, float)):
                raise ValueError("Invalid Electrum fee response")
            print(f"Fee probes ready in {time.monotonic() - started:.2f}s: relay={relay}, estimate={estimate}")
            return
        except (OSError, ValueError) as error:
            print(f"Fee probe {attempt} failed: {error}", flush=True)
            if attempt == 3:
                raise
            time.sleep(1)


def up(stack, backup=None):
    logs.mkdir(parents=True)
    bitcoin = root / "bitcoin"
    bitcoin.mkdir()
    (bitcoin / "bitcoin.conf").write_text(
        "regtest=1\nserver=1\ntxindex=1\nmaxmempool=500\nkeypool=100\n"
        "rpcuser=polaruser\nrpcpassword=polarpass\n[regtest]\n"
        "rpcport=43782\nport=39388\nbind=127.0.0.1:39388\n"
        f"fallbackfee={os.environ['BITCOIN_FALLBACK_FEE']}\n"
        "zmqpubrawblock=tcp://127.0.0.1:28334\n"
        "zmqpubrawtx=tcp://127.0.0.1:28335\n"
        "zmqpubhashblock=tcp://127.0.0.1:28336\n"
    )
    daemon = start("bitcoin", "bitcoind", f"-datadir={bitcoin}", "-printtoconsole")

    def cli(*args):
        return subprocess.check_output(
            ["bitcoin-cli", f"-datadir={bitcoin}", *args], timeout=30, text=True,
        ).strip()

    wait_for(daemon, "Bitcoin RPC", lambda: cli("-rpcwait", "-rpcwaittimeout=10", "getblockcount") == "0")
    cli("createwallet", "regtest")
    cli("-generate", "101")
    balance = float(cli("getbalance"))
    if balance <= 0:
        raise RuntimeError("Regtest wallet has no mature funds")
    print(f"Spendable balance: {balance} regtest BTC")

    (root / "electrs.toml").write_bytes((stack / "electrs.toml").read_bytes())
    electrs = start(
        "electrs", "electrs", "--network", "regtest", "--daemon-dir", str(bitcoin),
        "--daemon-rpc-addr", "127.0.0.1:43782", "--daemon-p2p-addr", "127.0.0.1:39388",
        "--electrum-rpc-addr", "127.0.0.1:60001",
    )
    www = root / "www"
    www.mkdir()
    fixture = "btc-fee-estimates.json"
    (www / fixture).write_bytes((stack / fixture).read_bytes())
    if backup is not None:
        (www / "api").mkdir()
        (www / "api/info").write_text(json.dumps({
            "onchain": {"network": "regtest", "feeRates": {"fast": 10, "mid": 7, "slow": 3}},
        }))
    fees = start("fees", sys.executable, "-m", "http.server", "23080", "--bind", loopback, cwd=www)
    fee_url = f"http://{loopback}:23080/{fixture}"
    wait_for(fees, "Fee server", lambda: urllib.request.urlopen(fee_url, timeout=2).status == 200)

    if backup is None:
        wait_for(electrs, "Electrum height >= 101", electrum_ready)
        check_fees()
        return

    import yaml

    services = yaml.safe_load((stack / "docker-compose.yml").read_text())["services"]
    keys = services["ldk-backup-server"]["environment"]
    server = start("backup", "node", "index.js", cwd=backup, HOST=loopback, PORT="23003",
                   SECRET_KEY=keys["SECRET_KEY"], PUBLIC_KEY=keys["PUBLIC_KEY"])
    wait_for(server, "LDK backup", lambda: urllib.request.urlopen(
        "http://127.0.0.1:23003/v1/status", timeout=2).status == 200)

    lnd_dir = root / "lnd"
    lnd = start(
        "lnd", "lnd", f"--lnddir={lnd_dir}", "--noseedbackup", "--alias=lnd",
        "--bitcoin.active", "--bitcoin.regtest", "--bitcoin.node=bitcoind",
        "--bitcoind.rpchost=127.0.0.1:43782", "--bitcoind.rpcuser=polaruser",
        "--bitcoind.rpcpass=polarpass", "--bitcoind.zmqpubrawblock=tcp://127.0.0.1:28334",
        "--bitcoind.zmqpubrawtx=tcp://127.0.0.1:28335", f"--feeurl={fee_url}",
        "--externalip=127.0.0.1:23735", "--listen=127.0.0.1:23735",
        "--rpclisten=127.0.0.1:23009", "--restlisten=127.0.0.1:23180",
        "--protocol.option-scid-alias", "--protocol.zero-conf",
    )
    wait_for(electrs, "Electrum height >= 101", electrum_ready)
    cert = lnd_dir / "tls.cert"
    macaroon = lnd_dir / "data/chain/bitcoin/regtest/admin.macaroon"

    def lnd_ready():
        if not cert.is_file() or not macaroon.is_file():
            return False
        info = subprocess.check_output([
            "lncli", "--network=regtest", "--rpcserver=127.0.0.1:23009",
            f"--tlscertpath={cert}", f"--macaroonpath={macaroon}", "getinfo",
        ], timeout=5, stderr=subprocess.PIPE)
        return json.loads(info)["synced_to_chain"]

    wait_for(lnd, "LND chain sync", lnd_ready)
    with open(os.environ["GITHUB_ENV"], "a") as env:
        print(f"LND_TLS_PATH={cert}\nLND_MACAROON_PATH={macaroon}", file=env)


if __name__ == "__main__":
    if sys.argv[1] == "check-fees":
        check_fees()
    elif sys.argv[1] == "stop":
        stop()
    elif sys.argv[1] == "start":
        up(Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
    elif sys.argv[1] == "start-chain":
        up(Path(sys.argv[2]).resolve())
    else:
        raise SystemExit("Expected start, start-chain, check-fees or stop")
