"""MFC Miner session supervisor.

The first argument is the private, per-user data directory.  The remaining
arguments use ``threads [address]`` for CPU mining and
``threads address --metal helper load`` or ``--cuda helper load`` for GPU mining.
"""
import datetime
import errno
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from contextlib import contextmanager, nullcontext


WINDOWS = os.name == "nt"
LINUX = sys.platform.startswith("linux")
if WINDOWS:
    # -I drops the script directory from sys.path. Load our adjacent helper
    # by its exact path while keeping the embedded interpreter isolated.
    module_spec = importlib.util.spec_from_file_location(
        "windows_process", Path(__file__).with_name("windows_process.py")
    )
    windows_process = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(windows_process)
else:
    import fcntl

CONTENTS = Path(__file__).resolve().parents[2]
NODE = CONTENTS / "Helpers" / ("mfc-node.exe" if WINDOWS else "mfc-node")
SPEC = CONTENTS / "Resources" / "chain-spec.raw.json"
CURL = str(Path(os.environ["SystemRoot"]) / "System32" / "curl.exe") if WINDOWS else "/usr/bin/curl"
QUIET_PROCESS = {"creationflags": subprocess.CREATE_NO_WINDOW} if WINDOWS else {}
MINING_PROCESS = windows_process.hidden_console() if WINDOWS else {}
GPU_BACKEND = "CUDA" if WINDOWS or LINUX else "Metal"
GPU_OPTION = "--" + GPU_BACKEND.lower()
GPU_BACKENDS = {GPU_OPTION: GPU_BACKEND}
if WINDOWS:
    GPU_BACKENDS["--opencl"] = "OpenCL"
NODE_NAME = {"win32": "mfc-windows-miner", "linux": "mfc-linux-miner"}.get(
    sys.platform, "mfc-mac-miner"
)
MAINNET_GENESIS = "0x1a468127d7396489006914e0b82cbf7638f0447b044b41e0b64a456e1be2be7e"
STATUS_URL = "https://mf.life/api/mainnet/network-status"
CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
CHARSET_INDEX = {c: i for i, c in enumerate(CHARSET)}
GENERATORS = (0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)
BECH32M = 0x2BC830A3
MFC_ADDRESS = re.compile(r"mfcx1[023456789acdefghjklmnpqrstuvwxyz]{59}")
PUBLIC_KEY = re.compile(r"0x[0-9a-f]{64}")
HASHRATE_SAMPLE = re.compile(r"^MFC_HASHRATE threads=(\d+) hps=(\d+)$")
BLOCK_FOUND = re.compile(r"MFC_BLOCK_FOUND height=([1-9][0-9]{0,9}) hash=(0x[0-9a-f]{64})")
BLOCK_HASH = re.compile(r"0x[0-9a-f]{64}")
GPU_LOAD_LEVELS = (25, 50, 75, 100)
RPC_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def emit(state, **fields):
    print(json.dumps({"state": state, **fields}, ensure_ascii=False), flush=True)


def _polymod(values):
    checksum = 1
    for value in values:
        top = checksum >> 25
        checksum = ((checksum & 0x1FFFFFF) << 5) ^ value
        for index, generator in enumerate(GENERATORS):
            if (top >> index) & 1:
                checksum ^= generator
    return checksum & 0xFFFFFFFF


def _convert_bits(values, from_bits, to_bits, pad):
    accumulator = bits = 0
    output = []
    max_value = (1 << to_bits) - 1
    max_accumulator = (1 << (from_bits + to_bits - 1)) - 1
    for value in values:
        if value < 0 or value >> from_bits:
            raise ValueError("Invalid address payload")
        accumulator = ((accumulator << from_bits) | value) & max_accumulator
        bits += from_bits
        while bits >= to_bits:
            bits -= to_bits
            output.append((accumulator >> bits) & max_value)
    if pad:
        if bits:
            output.append((accumulator << (to_bits - bits)) & max_value)
    elif bits >= from_bits or ((accumulator << (to_bits - bits)) & max_value):
        raise ValueError("Invalid address padding")
    return output


def _hrp_expand(hrp):
    return [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp]


def encode_address(hrp, account_id):
    if hrp not in ("mfcx", "tmfcx") or not re.fullmatch(r"0x[0-9a-fA-F]{64}", account_id):
        raise ValueError("Invalid account id")
    payload = [0] + list(bytes.fromhex(account_id[2:]))
    data = _convert_bits(payload, 8, 5, True)
    checksum = _polymod(_hrp_expand(hrp) + data + [0] * 6) ^ BECH32M
    check = [(checksum >> (5 * (5 - i))) & 31 for i in range(6)]
    return hrp + "1" + "".join(CHARSET[x] for x in data + check)


def decode_address(address):
    if not isinstance(address, str) or any(ord(c) < 33 or ord(c) > 126 or c.isupper() for c in address):
        raise ValueError("Invalid address characters")
    separator = address.rfind("1")
    hrp, encoded = address[:separator], address[separator + 1:]
    if hrp not in ("mfcx", "tmfcx") or len(address) != len(hrp) + 60:
        raise ValueError("Invalid address length or network")
    try:
        data = [CHARSET_INDEX[c] for c in encoded]
    except KeyError:
        raise ValueError("Invalid address character") from None
    if _polymod(_hrp_expand(hrp) + data) != BECH32M:
        raise ValueError("Invalid address checksum")
    payload = _convert_bits(data[:-6], 5, 8, False)
    if len(payload) != 33 or payload[0] != 0:
        raise ValueError("Invalid address payload")
    return hrp, "0x" + bytes(payload[1:]).hex()


def payout_key(address):
    try:
        hrp, key = decode_address(address)
        if hrp != "mfcx" or not PUBLIC_KEY.fullmatch(key):
            raise ValueError
    except (TypeError, ValueError):
        raise RuntimeError("Enter a valid public MFC Main Net wallet address.") from None
    return key


def create_wallet():
    try:
        account = json.loads(subprocess.check_output(
            [str(NODE), "key", "generate", "--scheme", "sr25519", "--output-type", "json", "--words", "12"],
            cwd=CONTENTS, timeout=10, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **QUIET_PROCESS,
        ))
        key, phrase = account["publicKey"].lower(), account["secretPhrase"]
        if not PUBLIC_KEY.fullmatch(key) or not re.fullmatch(r"[a-z]+(?: [a-z]+){11}", phrase):
            raise ValueError
        address = encode_address("mfcx", key)
        decode_address(address)
        return address, phrase
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        raise RuntimeError("Could not create an MFC wallet.") from None


def rpc(port, method, params=None):
    query = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or []}).encode()
    request = urllib.request.Request(f"http://127.0.0.1:{port}", data=query, headers={"Content-Type": "application/json"})
    with RPC_OPENER.open(request, timeout=4) as response:
        payload = json.load(response)
    if "error" in payload:
        raise RuntimeError(f"Local RPC {method} failed")
    return payload["result"]


def local_status(port):
    health = rpc(port, "system_health")
    return int(rpc(port, "chain_getHeader")["number"], 16), health


def remote_head(timeout=3):
    # Use the system curl for the platform trust store.
    output = subprocess.check_output(
        [CURL, "--disable", "-fSs", "--proto", "=https", "--max-time", str(timeout), STATUS_URL],
        stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=timeout + 2, **QUIET_PROCESS,
    )
    payload = json.loads(output)
    if payload.get("status") != "synced" or "Mainnet MFC20" not in payload.get("chain", ""):
        raise RuntimeError("The public Main Net reference is not synced")
    return int(payload["bestBlock"])


def reserve_local_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def stop_process(process):
    if process.poll() is not None:
        return
    if WINDOWS:
        if windows_process.interrupt_console(process, timeout=25):
            return
    else:
        process.send_signal(signal.SIGINT)
        try:
            process.wait(timeout=25)
            return
        except subprocess.TimeoutExpired:
            pass
    process.terminate()
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=10)


class SessionOutput:
    def __init__(self, log, use_gpu, gpu_backend=GPU_BACKEND):
        self.log = log
        self.use_gpu = use_gpu
        self.gpu_hashrate_sample = re.compile(
            rf"^MFC_{gpu_backend.upper()}_HASHRATE(?: load=(\d+))? hps=(\d+)$"
        )
        self.lock = threading.Lock()
        self.found = set()
        self.pending = {}
        self.confirmed = 0
        self.sample = None
        self.error = None

    def collect(self, stream, *, gpu):
        # The supervisor writes the log. Redirecting two independent append
        # handles to the same file can overwrite output on Windows.
        try:
            with stream:
                for line in stream:
                    with self.lock:
                        self.log.write(line)
                        if not gpu and line.startswith("MFC_BLOCK_FOUND "):
                            event = BLOCK_FOUND.fullmatch(line.rstrip())
                            if event and event[2] not in self.found and int(event[1]) <= 0xFFFFFFFF:
                                self.found.add(event[2])
                                self.pending[event[2]] = int(event[1])
                        if gpu == self.use_gpu:
                            pattern = self.gpu_hashrate_sample if gpu else HASHRATE_SAMPLE
                            match = pattern.fullmatch(line.rstrip())
                            if match:
                                self.sample = (int(match[1] or 100), int(match[2]), time.monotonic())
        except (OSError, ValueError) as error:
            with self.lock:
                self.error = error

    def update_confirmations(self, port):
        # A local import can lose a fork. Only settle its hash once the
        # finalized head has reached its height. Never block the log readers.
        with self.lock:
            if not self.pending:
                return
            pending = list(self.pending.items())
        try:
            head = rpc(port, "chain_getFinalizedHead")
            if not isinstance(head, str) or not BLOCK_HASH.fullmatch(head):
                return
            header = rpc(port, "chain_getHeader", [head])
            if not re.fullmatch(r"0x[0-9a-f]{1,8}", header["number"]):
                return
            finalized = int(header["number"], 16)
            for block_hash, height in pending:
                if height > finalized:
                    continue
                canonical = rpc(port, "chain_getBlockHash", [height])
                if not isinstance(canonical, str) or not BLOCK_HASH.fullmatch(canonical):
                    continue
                with self.lock:
                    if self.pending.pop(block_hash, None) is None:
                        continue
                    if canonical == block_hash:
                        self.confirmed += 1
                    result = "CONFIRMED" if canonical == block_hash else "ORPHANED"
                    self.log.write(f"MFC_BLOCK_{result} height={height} hash={block_hash}\n")
        except (OSError, http.client.HTTPException, RuntimeError, KeyError, TypeError, ValueError):
            # Keep unresolved imports queued across RPC outages and sync.
            return

    @contextmanager
    def track_finality(self, port):
        stop = threading.Event()

        def watch():
            while not stop.wait(3):
                self.update_confirmations(port)

        watcher = threading.Thread(target=watch, daemon=True)
        watcher.start()
        try:
            yield
        finally:
            stop.set()
            watcher.join(timeout=1)

    def stats(self, active, active_since):
        with self.lock:
            if self.error is not None:
                raise RuntimeError(f"Could not read or record miner output: {self.error}") from self.error
            if active and self.sample is not None:
                setting, rate, received = self.sample
                if setting == active and received >= active_since and time.monotonic() - received <= 12:
                    return len(self.found), self.confirmed, rate
            return len(self.found), self.confirmed, None


@contextmanager
def run_worker(command, cwd, output, *, gpu=False, env=None):
    process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               encoding="utf-8", errors="replace", **MINING_PROCESS)
    drain = threading.Thread(target=output.collect, args=(process.stdout,), kwargs={"gpu": gpu}, daemon=True)
    try:
        drain.start()
        yield process
    finally:
        try:
            stop_process(process)
        finally:
            if drain.ident is None:
                process.stdout.close()
            else:
                drain.join(timeout=3)


def run_node(data_root, port, output, public_key, gate, *, threads):
    data_root.mkdir(mode=0o700, parents=True, exist_ok=True)
    command = [str(NODE), "--chain", str(SPEC), "--base-path", str(data_root / "node-data"),
               "--rpc-port", str(port), "--rpc-methods", "safe", "--listen-addr", "/ip4/127.0.0.1/tcp/0",
               "--no-mdns", "--no-prometheus", "--no-telemetry", "--offchain-worker", "never",
               "--name", NODE_NAME,
               "--validator", "--pow-mining-threads", str(threads),
               "--pow-payout-account", public_key, "--network-backend", "libp2p"]
    env = os.environ.copy()
    env["MFCOIN_MINING_GATE"] = str(gate)
    return run_worker(command, CONTENTS, output, env=env)


def read_control_chunk():
    if not select.select([sys.stdin.fileno()], [], [], 1)[0]:
        return None
    return os.read(sys.stdin.fileno(), 4096)


def read_commands(read_chunk, buffer, selection, allowed_values):
    chunk = read_chunk()
    if chunk is None:
        return buffer, selection
    if not chunk:
        return None, selection
    *commands, partial = (buffer + chunk).split(b"\n")
    for command in commands:
        try:
            requested = int(command)
        except ValueError:
            continue
        if requested in allowed_values:
            selection = requested
    return partial, selection


def run_gpu(executable, port, gate, output):
    if executable is None:
        return nullcontext()
    if WINDOWS or LINUX:
        # CUDA and OpenCL use a fixed ASCII gate name, even in a Unicode profile.
        command = [str(executable), "--rpc", f"http://127.0.0.1:{port}", "--gate", gate.name]
        cwd = gate.parent
    else:
        command = [str(executable), str(port), str(gate)]
        cwd = CONTENTS
    return run_worker(command, cwd, output, gpu=True)


def ensure_node_key(data_root):
    node_data = data_root / "node-data"
    key_path = node_data / "chains" / "mfcoin2-mainnet-mfc20" / "network" / "secret_ed25519"
    if key_path.is_symlink():
        raise RuntimeError("The local node's network key must be stored in a regular file.")
    if key_path.exists():
        if not key_path.is_file() or (not WINDOWS and key_path.stat().st_mode & 0o077):
            raise RuntimeError("Only the owner may access the local node's network key.")
        return
    node_data.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        subprocess.run(
            [str(NODE), "key", "generate-node-key", "--chain", str(SPEC), "--base-path", str(node_data)],
            cwd=CONTENTS, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, timeout=15, check=True, **QUIET_PROCESS,
        )
    except (OSError, subprocess.SubprocessError):
        raise RuntimeError("Could not create the local node's network key.") from None
    if key_path.is_symlink() or not key_path.is_file() or (not WINDOWS and key_path.stat().st_mode & 0o077):
        raise RuntimeError("The local node could not save its private network key.")


def serve(data_root, threads, capacity, address=None, gpu_executable=None, gpu_load=100,
          gpu_backend=GPU_BACKEND):
    if not NODE.is_file() or not SPEC.is_file():
        raise RuntimeError("The app is missing the local node or its Main Net configuration.")
    use_gpu = gpu_executable is not None
    allowed = GPU_LOAD_LEVELS if use_gpu else range(1, capacity + 1)
    selection = gpu_load if use_gpu else threads
    read_chunk = windows_process.stdin_reader() if WINDOWS else read_control_chunk
    buffer, selection = read_commands(read_chunk, b"", selection, allowed)
    if buffer is None:
        return
    key = payout_key(address)
    runtime = data_root / "runtime"
    logs = data_root / "logs"
    runtime.mkdir(mode=0o700, parents=True, exist_ok=True)
    logs.mkdir(mode=0o700, parents=True, exist_ok=True)
    port = reserve_local_port()
    session = uuid.uuid4().hex[:8]
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    log = logs / f"menu-{stamp}-{session}.log"
    gate = runtime / f"menu-ready-{session}"
    temporary = runtime / f"{session}.tmp"
    emit("connecting", log=log.name)
    ensure_node_key(data_root)
    with log.open("a", encoding="utf-8", buffering=1) as stream:
        output = SessionOutput(stream, use_gpu, gpu_backend)
        with (
            run_node(data_root, port, output, key, gate, threads=0 if use_gpu else capacity) as process,
            run_gpu(gpu_executable, port, gate, output) as gpu,
            output.track_finality(port),
        ):
            try:
                last_state = None
                genesis_checked = False
                reference_height = None
                last_reference_check = float("-inf")
                active = 0
                active_since = 0
                while buffer is not None:
                    buffer, selection = read_commands(read_chunk, buffer, selection, allowed)
                    if buffer is None:
                        break
                    if process.poll() is not None:
                        raise RuntimeError(f"The local node exited with code {process.returncode}.")
                    if gpu is not None and gpu.poll() is not None:
                        raise RuntimeError(f"The {gpu_backend} miner exited with code {gpu.returncode}. Open the mining log for details.")
                    state = "connecting"
                    height = None
                    try:
                        if not genesis_checked:
                            if rpc(port, "chain_getBlockHash", [0]) != MAINNET_GENESIS:
                                raise RuntimeError("The local node reported an unexpected Main Net genesis block.")
                            genesis_checked = True
                        height, health = local_status(port)
                        peers = health.get("peers", 0)
                        if not peers:
                            reference_height = None
                        elif health.get("isSyncing") or not height:
                            state = "syncing"
                        else:
                            state = "syncing"
                            sync = rpc(port, "system_syncState")
                            highest = sync.get("highestBlock") or height
                            if height + 6 >= highest:
                                now = time.monotonic()
                                if reference_height is None and now - last_reference_check >= 5:
                                    last_reference_check = now
                                    try:
                                        reference_height = remote_head()
                                    except (OSError, ValueError, subprocess.SubprocessError,
                                            urllib.error.URLError, RuntimeError):
                                        pass
                                if reference_height is not None and height + 6 >= max(highest, reference_height):
                                    state = "mining"
                    except (urllib.error.URLError, TimeoutError, ConnectionError):
                        reference_height = None
                    wanted = selection if state == "mining" else 0
                    if wanted != active:
                        active_since = time.monotonic()
                        if wanted:
                            temporary.write_text(f"{wanted}\n")
                            temporary.replace(gate)
                        else:
                            gate.unlink(missing_ok=True)
                        active = wanted
                    blocks, confirmed, hashes_per_second = output.stats(active, active_since)
                    current = (state, height if state == "syncing" else None, active, blocks, confirmed, hashes_per_second)
                    if current != last_state:
                        emit(state, height=current[1], threads=None if use_gpu else active or None,
                             gpuLoad=active if use_gpu and active else None, blocks=blocks,
                             confirmedBlocks=confirmed, hashesPerSecond=hashes_per_second)
                        last_state = current
            finally:
                gate.unlink(missing_ok=True)
                temporary.unlink(missing_ok=True)


def main():
    os.umask(0o077)
    arguments = sys.argv[1:]
    if not arguments or not Path(arguments[0]).is_absolute():
        raise RuntimeError("The miner requires an absolute path to its data folder.")
    data_root = Path(arguments.pop(0))
    data_root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if arguments == ["--create-wallet"]:
        address, phrase = create_wallet()
        emit("wallet", address=address, recoveryPhrase=phrase)
        return
    if len(arguments) == 2 and arguments[0] == "--check-wallet":
        payout_key(arguments[1])
        emit("wallet", address=arguments[1])
        return
    gpu_executable = None
    gpu_load = 100
    gpu_backend = GPU_BACKEND
    if len(arguments) in (4, 5) and arguments[2] in GPU_BACKENDS:
        gpu_backend = GPU_BACKENDS[arguments[2]]
        gpu_executable = Path(arguments[3])
        if (not gpu_executable.is_absolute() or not gpu_executable.is_file()
                or not os.access(gpu_executable, os.X_OK)):
            raise RuntimeError(f"The app could not start its {gpu_backend} miner executable.")
        if len(arguments) == 5:
            try:
                gpu_load = int(arguments[4])
            except ValueError:
                raise RuntimeError("Choose a GPU load of 25%, 50%, 75%, or 100%.") from None
        if gpu_load not in GPU_LOAD_LEVELS:
            raise RuntimeError("Choose a GPU load of 25%, 50%, 75%, or 100%.")
        arguments = arguments[:2]
    if not 1 <= len(arguments) <= 2:
        raise RuntimeError("Specify a thread count and a wallet address.")
    try:
        threads = int(arguments[0])
    except ValueError:
        raise RuntimeError("The thread count must be a whole number.") from None
    address = arguments[1] if len(arguments) == 2 else None
    capacity = os.cpu_count() or 1
    if not 1 <= threads <= capacity:
        raise RuntimeError(f"Choose between 1 and {capacity} CPU threads.")
    lock_path = data_root / "miner.lock"
    with lock_path.open("a+b") as lock:
        try:
            if WINDOWS:
                windows_process.lock_session(lock)
            else:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno in (errno.EACCES, errno.EAGAIN):
                raise RuntimeError("A mining session is already running.") from None
            raise
        if WINDOWS:
            windows_process.keep_children_in_job()
        serve(data_root, threads, capacity, address, gpu_executable, gpu_load, gpu_backend)


if __name__ == "__main__":
    def handle_termination(signum, frame):
        raise KeyboardInterrupt()

    signal.signal(signal.SIGTERM, handle_termination)
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt):
        sys.exit(0)
    except (OSError, ValueError, RuntimeError) as error:
        try:
            emit("error", message=str(error))
        except BrokenPipeError:
            pass
        sys.exit(1)
