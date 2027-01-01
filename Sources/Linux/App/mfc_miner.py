#!/usr/bin/env python3
"""Small native Linux tray front end for the shared MFC Miner session.

The Debian package supplies PyGObject and AyatanaAppIndicator from the
distribution.  No Python packages are downloaded at runtime.
"""
import fcntl
import json
import os
from pathlib import Path
import queue
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.request

try:
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Gdk", "3.0")
    from gi.repository import Gtk, GLib, Gdk, Gio
    try:
        gi.require_version("AyatanaAppIndicator3", "0.1")
        from gi.repository import AyatanaAppIndicator3 as AppIndicator
    except (ImportError, ValueError):
        gi.require_version("AppIndicator3", "0.1")
        from gi.repository import AppIndicator3 as AppIndicator
except (ImportError, ValueError) as error:  # useful when run from a terminal
    print("MFC Miner requires python3-gi and gir1.2-ayatanaappindicator3.", file=sys.stderr)
    raise SystemExit(2) from error


# In the source tree this is MFCMiner/Sources/Linux/App; the Debian package
# installs the same file under /usr/lib/mfc-miner/Resources/App.
ROOT = Path(__file__).resolve().parents[2]
SESSION = ROOT / "Resources" / "Session" / "miner_session.py"
NODE = ROOT / "Helpers" / "mfc-node"
CUDA = ROOT / "Helpers" / "MFCCudaMiner"
NAME = "mfc-miner"
LOADS = (25, 50, 75, 100)
CPU_COUNT = os.cpu_count() or 1
ADDRESS = re.compile(r"mfcx1[023456789acdefghjklmnpqrstuvwxyz]{59}")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


HTTP = urllib.request.build_opener(NoRedirect())


def xdg_dir(name, fallback):
    value = os.environ.get(name)
    return Path(value) if value else Path.home() / fallback


DATA = xdg_dir("XDG_DATA_HOME", ".local/share") / "mfc-miner"
CONFIG = xdg_dir("XDG_CONFIG_HOME", ".config") / "mfc-miner"
LOG_DIR = DATA / "logs"
SETTINGS = CONFIG / "settings.json"


class Schedule:
    def __init__(self, value=None):
        value = value if isinstance(value, dict) else {}
        self.enabled = bool(value.get("enabled", True))
        self.day_start = value.get("dayStart", 480)
        self.night_start = value.get("nightStart", 1320)
        self.day_load = value.get("dayLoad", 75)
        if not self.valid():
            self.day_start, self.night_start, self.day_load = 480, 1320, 75

    def valid(self):
        return (type(self.day_start) is int and type(self.night_start) is int and
                0 <= self.day_start < 1440 and 0 <= self.night_start < 1440 and
                self.day_start != self.night_start and self.day_load in LOADS)

    def current(self):
        if not self.enabled or not self.valid():
            return None
        now = time.localtime()
        minute = now.tm_hour * 60 + now.tm_min
        daytime = ((self.day_start < self.night_start and self.day_start <= minute < self.night_start) or
                   (self.day_start > self.night_start and (minute >= self.day_start or minute < self.night_start)))
        return self.day_load if daytime else 100

    def json(self):
        return {"enabled": self.enabled, "dayStart": self.day_start,
                "nightStart": self.night_start, "dayLoad": self.day_load}


class MinerApp:
    def __init__(self):
        DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
        CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
        LOG_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.settings = self.load_settings()
        self.proc = None
        self.worker_id = 0
        self.stopping = False
        self.reader = None
        self.events = queue.Queue()
        self.state = "stopped"
        self.height = None
        self.blocks = 0
        self.confirmed_blocks = 0
        self.hashrate = None
        self.log_name = None
        self.message = ""
        self.balance = None
        self.last_balance = 0.0
        self.last_load = None
        self.busy_wallet = False
        self.refreshing = False
        self.quitting = False
        self.menu = Gtk.Menu()
        self.build_menu()
        self.indicator = AppIndicator.Indicator.new(NAME, NAME, AppIndicator.IndicatorCategory.APPLICATION_STATUS)
        self.indicator.set_status(AppIndicator.IndicatorStatus.ACTIVE)
        self.indicator.set_menu(self.menu)
        self.window = None
        self.tray_watch = Gio.bus_watch_name(
            Gio.BusType.SESSION, "org.kde.StatusNotifierWatcher", Gio.BusNameWatcherFlags.NONE,
            self.tray_available, self.tray_missing,
        )
        GLib.timeout_add(500, self.tick)
        self.refresh()

    def tray_available(self, *_):
        if self.window is not None:
            self.window.hide()

    def tray_missing(self, *_):
        if self.quitting:
            return
        if self.window is None:
            self.window = Gtk.Window(title="MFC Miner", default_width=320, default_height=120)
            self.window.connect("delete-event", self.close_window)
            button = Gtk.MenuButton.new()
            button.set_label("MFC Miner controls")
            button.set_popup(self.menu)
            self.window.add(button)
        self.window.show_all()

    def close_window(self, *_):
        self.quit()
        return True

    def load_settings(self):
        defaults = {"address": "", "threads": min(2, CPU_COUNT), "cuda": False,
                    "load": 75, "schedule": Schedule().json()}
        try:
            with SETTINGS.open() as stream:
                value = json.load(stream)
            if isinstance(value, dict):
                defaults.update(value)
        except (OSError, ValueError, TypeError):
            pass
        threads = defaults["threads"]
        defaults["threads"] = max(1, min(CPU_COUNT, threads)) if type(threads) is int else min(2, CPU_COUNT)
        defaults["load"] = defaults["load"] if type(defaults["load"]) is int and defaults["load"] in LOADS else 75
        address = defaults["address"]
        defaults["address"] = address if isinstance(address, str) and ADDRESS.fullmatch(address) else ""
        defaults["cuda"] = bool(defaults["cuda"]) and CUDA.is_file()
        defaults["schedule"] = Schedule(defaults.get("schedule")).json()
        return defaults

    def save(self):
        temporary = SETTINGS.with_suffix(".tmp")
        try:
            temporary.write_text(json.dumps(self.settings, indent=2) + "\n")
            temporary.replace(SETTINGS)
        except OSError:
            pass

    def item(self, label, callback=None, sensitive=True):
        item = Gtk.MenuItem.new_with_label(label)
        item.set_sensitive(sensitive)
        if callback:
            item.connect("activate", callback)
        self.menu.append(item)
        return item

    def build_menu(self):
        self.status_item = self.item("MFC Miner · stopped", sensitive=False)
        self.balance_item = self.item("Balance · —", sensitive=False)
        self.blocks_found_item = self.item("Blocks found · 0", sensitive=False)
        self.blocks_confirmed_item = self.item("Blocks confirmed · 0", sensitive=False)
        self.hashrate_item = self.item("Hashrate · —", sensitive=False)
        self.menu.append(Gtk.SeparatorMenuItem())
        self.toggle_item = self.item("Start mining", self.toggle)
        device = Gtk.MenuItem.new_with_label("Device")
        self.device_menu = Gtk.Menu()
        self.cpu_item = Gtk.CheckMenuItem.new_with_label("CPU")
        self.cuda_item = Gtk.CheckMenuItem.new_with_label("CUDA (NVIDIA GPU)")
        self.cpu_item.connect("activate", lambda *_: self.set_device(False))
        self.cuda_item.connect("activate", lambda *_: self.set_device(True))
        self.device_menu.append(self.cpu_item)
        self.device_menu.append(self.cuda_item)
        device.set_submenu(self.device_menu)
        self.menu.append(device)
        threads = Gtk.MenuItem.new_with_label("CPU threads")
        thread_menu = Gtk.Menu()
        self.thread_items = []
        for count in range(1, CPU_COUNT + 1):
            item = Gtk.CheckMenuItem.new_with_label(f"{count} thread" + ("s" if count != 1 else ""))
            item.connect("activate", self.set_threads, count)
            thread_menu.append(item)
            self.thread_items.append((count, item))
        threads.set_submenu(thread_menu)
        self.menu.append(threads)
        loads = Gtk.MenuItem.new_with_label("Manual GPU load")
        load_menu = Gtk.Menu()
        self.load_items = []
        for load in LOADS:
            item = Gtk.CheckMenuItem.new_with_label(f"{load}%")
            item.connect("activate", self.set_load, load)
            load_menu.append(item)
            self.load_items.append((load, item))
        loads.set_submenu(load_menu)
        self.menu.append(loads)
        self.schedule_item = self.item("GPU schedule…", self.edit_schedule)
        self.menu.append(Gtk.SeparatorMenuItem())
        wallet = Gtk.MenuItem.new_with_label("Wallet")
        wallet_menu = Gtk.Menu()
        for label, callback in (("Connect wallet…", self.connect_wallet), ("Create wallet…", self.create_wallet),
                                ("Copy address", self.copy_address)):
            sub = Gtk.MenuItem.new_with_label(label)
            sub.connect("activate", callback)
            wallet_menu.append(sub)
        wallet.set_submenu(wallet_menu)
        self.menu.append(wallet)
        self.item("Open mining log", self.open_log)
        self.menu.append(Gtk.SeparatorMenuItem())
        self.item("Exit", self.quit)
        self.menu.show_all()

    def refresh(self):
        self.refreshing = True
        running = self.proc is not None and self.proc.poll() is None
        label = "MFC Miner · " + (self.state if running else "stopped")
        self.status_item.set_label(label)
        self.toggle_item.set_label("Stop mining" if running else "Start mining")
        self.balance_item.set_label("Balance · choose a wallet" if not self.settings.get("address") else
                                    ("Balance · unavailable" if self.balance is None else f"Balance · {self.balance:g} MFC"))
        self.blocks_found_item.set_label(f"Blocks found · {self.blocks}")
        self.blocks_confirmed_item.set_label(f"Blocks confirmed · {self.confirmed_blocks}")
        self.hashrate_item.set_label("Hashrate · —" if self.hashrate is None else f"Hashrate · {self.hashrate / 1_000_000:.2f} MH/s")
        self.cpu_item.set_active(not self.settings.get("cuda", False))
        self.cuda_item.set_active(bool(self.settings.get("cuda", False)))
        self.cpu_item.set_sensitive(self.proc is None and not self.busy_wallet)
        self.cuda_item.set_sensitive(self.proc is None and not self.busy_wallet and CUDA.is_file())
        self.toggle_item.set_sensitive(not self.stopping and not self.busy_wallet)
        for count, item in self.thread_items:
            item.set_active(count == self.settings["threads"])
        for load, item in self.load_items:
            item.set_active(load == self.settings["load"])
            item.set_sensitive(not Schedule(self.settings.get("schedule")).enabled)
        if self.indicator is not None:
            self.indicator.set_icon("mfc-miner")
        self.refreshing = False

    def set_device(self, cuda):
        if self.refreshing or self.stopping or self.proc is not None or self.busy_wallet:
            return
        if cuda and not CUDA.is_file():
            self.info("CUDA is not available in this package on this architecture. CPU mining remains available.")
            self.settings["cuda"] = False
        else:
            self.settings["cuda"] = bool(cuda)
        self.save(); self.refresh()

    def set_threads(self, _item, count):
        if self.refreshing or self.stopping:
            return
        self.settings["threads"] = count
        self.save(); self.refresh()
        if self.proc and not self.settings.get("cuda"):
            self.send(str(count))

    def set_load(self, _item, load):
        if self.refreshing or self.stopping or Schedule(self.settings.get("schedule")).enabled:
            return
        self.settings["load"] = load
        self.save(); self.refresh()
        if self.proc and self.settings.get("cuda"):
            self.send(str(load))

    def toggle(self, *_):
        if self.stopping:
            return
        if self.proc and self.proc.poll() is None:
            self.stop()
        else:
            self.start()

    def start(self):
        if self.stopping or self.busy_wallet or (self.proc and self.proc.poll() is None):
            return
        address = self.settings.get("address", "").strip()
        if not address:
            self.info("Connect or create a wallet before starting mining.")
            return
        command = [sys.executable, "-I", "-B", "-u", str(SESSION), str(DATA), str(self.settings["threads"]), address]
        if self.settings.get("cuda"):
            if not CUDA.is_file() or not os.access(CUDA, os.X_OK):
                self.info("CUDA helper is not installed for this machine; choose CPU in Device.")
                return
            self.last_load = Schedule(self.settings["schedule"]).current() or self.settings["load"]
            command += ["--cuda", str(CUDA), str(self.last_load)]
        try:
            self.worker_id += 1
            worker_id = self.worker_id
            self.proc = subprocess.Popen(command, cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=subprocess.STDOUT, encoding="utf-8", errors="replace",
                                         bufsize=1, start_new_session=True)
        except OSError as error:
            self.info(f"Could not start miner: {error}"); return
        self.blocks = 0; self.confirmed_blocks = 0; self.hashrate = None; self.state = "connecting"; self.log_name = None
        self.last_load = None
        self.reader = threading.Thread(target=self.read_events, args=(worker_id, self.proc), daemon=True); self.reader.start()
        self.refresh()

    def read_events(self, worker_id, process):
        if not process or not process.stdout:
            return
        for line in process.stdout:
            try: self.events.put((worker_id, json.loads(line)))
            except ValueError: continue
        self.events.put((worker_id, {"state": "stopped"}))

    def send(self, value):
        if self.proc and self.proc.stdin:
            try: self.proc.stdin.write(value + "\n"); self.proc.stdin.flush()
            except OSError: pass

    def stop(self):
        process = self.proc
        if not process or self.stopping:
            return
        self.stopping = True
        try:
            if process.stdin:
                process.stdin.close()
        except OSError:
            pass

        def wait_for_exit():
            try:
                process.wait(timeout=30)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
            GLib.idle_add(self.finish_stop, process)

        threading.Thread(target=wait_for_exit, daemon=True).start()
        self.state = "stopping"
        self.hashrate = None
        self.refresh()

    def finish_stop(self, process):
        if self.proc is not process:
            return False
        self.proc = None
        self.stopping = False
        self.state = "stopped"
        self.hashrate = None
        self.refresh()
        return False

    def tick(self):
        while True:
            try:
                worker_id, event = self.events.get_nowait()
            except queue.Empty: break
            if worker_id is not None and worker_id != self.worker_id:
                continue
            self.state = event.get("state", self.state)
            if event.get("state") == "wallet" and event.get("address"):
                self.settings["address"] = event["address"]
                self.balance = None
                self.last_balance = 0.0
                self.save()
                self.busy_wallet = False
                phrase = event.get("recoveryPhrase")
                if phrase:
                    self.info("Write down this recovery phrase and keep it offline:\n\n" + phrase)
            self.height = event.get("height", self.height)
            found = event.get("blocks")
            if isinstance(found, int) and found >= 0:
                self.blocks = found
            confirmed = event.get("confirmedBlocks")
            if isinstance(confirmed, int) and confirmed >= 0:
                if confirmed > self.confirmed_blocks:
                    self.last_balance = 0
                self.confirmed_blocks = confirmed
            self.hashrate = event.get("hashesPerSecond", self.hashrate)
            self.log_name = event.get("log", self.log_name)
            self.message = event.get("message", self.message)
            if event.get("state") == "error":
                self.busy_wallet = False
                if worker_id is None:
                    self.info(self.message or "Wallet operation failed.")
                else:
                    self.info(self.message or "Mining session failed.")
                    self.stop()
        if self.proc and self.proc.poll() is not None and not self.stopping:
            self.finish_stop(self.proc)
        if self.proc and self.settings.get("cuda") and not self.stopping:
            desired = Schedule(self.settings.get("schedule")).current() or self.settings["load"]
            if desired != self.last_load:
                self.last_load = desired; self.send(str(desired))
        if self.settings.get("address") and time.monotonic() - self.last_balance > 15:
            self.last_balance = time.monotonic()
            threading.Thread(target=self.fetch_balance, daemon=True).start()
        self.refresh()
        return True

    def fetch_balance(self):
        address = self.settings.get("address", "")
        if not ADDRESS.fullmatch(address):
            return
        try:
            request = urllib.request.Request("https://mf.life/api/mainnet-explorer/accounts/" + address + "?limit=1")
            with HTTP.open(request, timeout=8) as response:
                payload = json.load(response)
            account = payload["account"]
            if account.get("address") != address:
                raise ValueError("address mismatch")
            amount = (int(account.get("free", "0")) + int(account.get("reserved", "0"))) / 1_000_000_000_000
            GLib.idle_add(self.set_balance, address, amount)
        except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError):
            GLib.idle_add(self.set_balance, address, None)

    def set_balance(self, address, amount):
        if self.settings.get("address") == address:
            self.balance = amount
        self.refresh()
        return False

    def wallet_process(self, args):
        def worker():
            try:
                process = subprocess.run([sys.executable, "-I", "-B", "-u", str(SESSION), str(DATA)] + args, cwd=ROOT,
                                         capture_output=True, text=True, timeout=20, check=False)
                event = json.loads(process.stdout.strip().splitlines()[-1])
                self.events.put((None, event))
            except (OSError, ValueError, IndexError, subprocess.SubprocessError) as error:
                self.events.put((None, {"state": "error", "message": f"Wallet operation failed: {error}"}))
        threading.Thread(target=worker, daemon=True).start()

    def connect_wallet(self, *_):
        dialog = Gtk.Dialog(title="Connect wallet", parent=None, flags=0)
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL); dialog.add_button("Connect", Gtk.ResponseType.OK)
        entry = Gtk.Entry(); entry.set_text(self.settings.get("address", "")); entry.set_activates_default(True)
        box = dialog.get_content_area(); box.set_spacing(8); box.pack_start(Gtk.Label(label="Public MFC address (mfcx…):"), False, False, 0); box.pack_start(entry, False, False, 0)
        dialog.set_default_response(Gtk.ResponseType.OK); dialog.show_all()
        if dialog.run() == Gtk.ResponseType.OK:
            value = entry.get_text().strip(); dialog.destroy()
            if self.proc or self.stopping or self.busy_wallet:
                return
            self.busy_wallet = True
            self.wallet_process(["--check-wallet", value])
        else: dialog.destroy()

    def create_wallet(self, *_):
        if self.proc or self.stopping or self.busy_wallet:
            return
        self.busy_wallet = True
        self.wallet_process(["--create-wallet"])

    def copy_address(self, *_):
        address = self.settings.get("address", "")
        if address:
            clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
            clipboard.set_text(address, -1)
            clipboard.store()

    def edit_schedule(self, *_):
        schedule = Schedule(self.settings.get("schedule"))
        dialog = Gtk.Dialog(title="GPU schedule", parent=None, flags=0)
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL); dialog.add_button("Save", Gtk.ResponseType.OK)
        grid = Gtk.Grid(column_spacing=8, row_spacing=8, margin=12)
        enabled = Gtk.CheckButton.new_with_label("Use schedule (08:00–22:00 by default)"); enabled.set_active(schedule.enabled)
        day = Gtk.SpinButton.new_with_range(0, 100, 1); day.set_value(schedule.day_load)
        start = Gtk.SpinButton.new_with_range(0, 23, 1); start.set_value(schedule.day_start // 60)
        start_minute = Gtk.SpinButton.new_with_range(0, 59, 1); start_minute.set_value(schedule.day_start % 60)
        finish = Gtk.SpinButton.new_with_range(0, 23, 1); finish.set_value(schedule.night_start // 60)
        finish_minute = Gtk.SpinButton.new_with_range(0, 59, 1); finish_minute.set_value(schedule.night_start % 60)
        grid.attach(enabled, 0, 0, 2, 1)
        grid.attach(Gtk.Label(label="Day starts (HH:MM)"), 0, 1, 1, 1); grid.attach(start, 1, 1, 1, 1); grid.attach(start_minute, 2, 1, 1, 1)
        grid.attach(Gtk.Label(label="Night starts (HH:MM)"), 0, 2, 1, 1); grid.attach(finish, 1, 2, 1, 1); grid.attach(finish_minute, 2, 2, 1, 1)
        grid.attach(Gtk.Label(label="Day load (%)"), 0, 3, 1, 1); grid.attach(day, 1, 3, 1, 1)
        dialog.get_content_area().add(grid); dialog.show_all()
        if dialog.run() == Gtk.ResponseType.OK:
            schedule.enabled = enabled.get_active(); schedule.day_load = int(day.get_value())
            schedule.day_start = int(start.get_value()) * 60 + int(start_minute.get_value())
            schedule.night_start = int(finish.get_value()) * 60 + int(finish_minute.get_value())
            if not schedule.valid():
                self.info("Choose different valid schedule times and a load of 25, 50, 75, or 100%.")
                dialog.destroy()
                return
            self.settings["schedule"] = schedule.json(); self.save()
        dialog.destroy()

    def open_log(self, *_):
        path = LOG_DIR / self.log_name if self.log_name else None
        if path and path.exists(): subprocess.Popen(["xdg-open", str(path)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else: self.info("No mining log is available yet.")

    def info(self, message):
        dialog = Gtk.MessageDialog(parent=None, flags=0, message_type=Gtk.MessageType.INFO, buttons=Gtk.ButtonsType.OK, text=message)
        dialog.run(); dialog.destroy()

    def quit(self, *_):
        self.quitting = True
        if self.proc and self.proc.poll() is None:
            self.stop()
            GLib.timeout_add(100, self.finish_quit)
        else:
            Gtk.main_quit()

    def finish_quit(self):
        if self.proc and self.proc.poll() is None:
            return True
        Gtk.main_quit()
        return False


if __name__ == "__main__":
    CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (CONFIG / "app.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("MFC Miner is already running.") from None
        app = MinerApp()
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, app.quit)
        Gtk.main()
