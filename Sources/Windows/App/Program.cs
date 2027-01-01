using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Net.Http.Json;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace MFCMiner;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        using var instanceMutex = new Mutex(true, "Local\\MFCMiner", out var firstInstance);
        if (!firstInstance) return;
        ApplicationConfiguration.Initialize();
        SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
        Application.Run(new MinerContext());
    }
}

internal static class TrayGlyph
{
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(nint handle);

    public static Icon Create(bool active)
    {
        var size = SystemInformation.SmallIconSize;
        using var bitmap = new Bitmap(size.Width, size.Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.Clear(Color.Transparent);
            graphics.ScaleTransform(size.Width / 32f, size.Height / 32f);
            using var hammer = new GraphicsPath();
            hammer.AddPolygon(new PointF[] {
                new(4, 5), new(15, 4), new(20, 8), new(17, 12),
                new(13, 11), new(27, 24), new(24, 28), new(10, 15),
                new(7, 17), new(3, 12)
            });
            using var border = new Pen(Color.FromArgb(30, 30, 32), 4) { LineJoin = LineJoin.Round };
            using var outline = new Pen(Color.WhiteSmoke, 1.8f) { LineJoin = LineJoin.Round };
            graphics.DrawPath(border, hammer);
            if (active) graphics.FillPath(Brushes.WhiteSmoke, hammer);
            graphics.DrawPath(outline, hammer);
        }
        var handle = bitmap.GetHicon();
        try
        {
            using var trayIcon = Icon.FromHandle(handle);
            return (Icon)trayIcon.Clone();
        }
        finally
        {
            DestroyIcon(handle);
        }
    }
}

internal sealed class MinerContext : ApplicationContext
{
    private enum MiningDevice { Cpu, Cuda, OpenCl }

    private sealed class Update
    {
        public string? State { get; set; }
        public int? Height { get; set; }
        public int? Threads { get; set; }
        public int? Blocks { get; set; }
        public int? ConfirmedBlocks { get; set; }
        public ulong? HashesPerSecond { get; set; }
        public int? GpuLoad { get; set; }
        public string? Log { get; set; }
        public string? Message { get; set; }
        public string? Address { get; set; }
        public string? RecoveryPhrase { get; set; }
    }

    private sealed class Schedule
    {
        public bool Enabled { get; set; } = true;
        public int DayStart { get; set; } = 480;
        public int NightStart { get; set; } = 1320;
        public int DayLoad { get; set; } = 75;

        public bool IsValid => DayStart is >= 0 and < 1440 && NightStart is >= 0 and < 1440 &&
            DayStart != NightStart && LoadLevels.Contains(DayLoad);

        public int? CurrentLoad(DateTime now)
        {
            if (!Enabled || !IsValid) return null;
            var minute = now.Hour * 60 + now.Minute;
            var day = DayStart < NightStart
                ? minute >= DayStart && minute < NightStart
                : minute >= DayStart || minute < NightStart;
            return day ? DayLoad : 100;
        }
    }

    private static readonly int[] LoadLevels = [25, 50, 75, 100];
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private readonly string dataRoot = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MFC Miner");
    private readonly string baseDirectory = AppContext.BaseDirectory;
    private readonly NotifyIcon icon;
    private readonly Icon idleIcon = TrayGlyph.Create(false);
    private readonly Icon activeIcon = TrayGlyph.Create(true);
    private readonly ContextMenuStrip menu = new();
    private readonly ToolStripMenuItem statusItem = new("MFC Miner · stopped");
    private readonly ToolStripMenuItem balanceItem = new("Balance · loading…");
    private readonly ToolStripMenuItem blocksFoundItem = new("Blocks found · 0");
    private readonly ToolStripMenuItem blocksConfirmedItem = new("Blocks confirmed · 0");
    private readonly ToolStripMenuItem hashrateItem = new("Hashrate · —");
    private readonly ToolStripMenuItem logItem = new("Open mining log");
    private readonly ToolStripMenuItem toggleItem = new("Start mining");
    private readonly ToolStripMenuItem modeItem = new("Device");
    private readonly ToolStripMenuItem cpuItem = new("CPU");
    private readonly ToolStripMenuItem cudaItem = new("CUDA (NVIDIA GPU)");
    private readonly ToolStripMenuItem openClItem = new("AMD (OpenCL)");
    private readonly ToolStripMenuItem scheduleItem = new("GPU schedule…");
    private readonly ToolStripMenuItem manualLoadItem = new("Manual GPU load");
    private readonly ToolStripMenuItem walletItem = new("Wallet");
    private readonly ToolStripMenuItem linkWalletItem = new("Connect wallet…");
    private readonly ToolStripMenuItem createWalletItem = new("Create wallet…");
    private readonly ToolStripMenuItem copyWalletItem = new("Copy address");
    private readonly System.Windows.Forms.Timer refreshTimer = new() { Interval = 5000 };
    private readonly HttpClient http = new(new HttpClientHandler { AllowAutoRedirect = false })
        { Timeout = TimeSpan.FromSeconds(8) };
    private readonly SynchronizationContext ui = SynchronizationContext.Current!;
    private Process? worker;
    private Guid workerId;
    private StreamWriter? workerInput;
    private Task? workerExit;
    private Task? stoppingTask;
    private string? workerError;
    private string? sessionLog;
    private string? payoutAddress;
    private string? phase;
    private string state = "Mining stopped";
    private int blocks;
    private int confirmedBlocks;
    private ulong? hashrate;
    private int selectedThreads = Math.Min(2, Environment.ProcessorCount);
    private MiningDevice device = MiningDevice.Cuda;
    private int selectedLoad = 75;
    private int? requestedLoad;
    private int? activeLoad;
    private Schedule schedule = new();
    private bool exiting;
    private bool shutdownStarted;
    private bool stopping;
    private bool balanceRequest;
    private bool walletBusy;
    private readonly Dictionary<int, ToolStripMenuItem> threadItems = new();
    private readonly Dictionary<int, ToolStripMenuItem> loadItems = new();
    private readonly ToolStripMenuItem threadMenu = new("CPU threads");

    private string PreferencesPath => Path.Combine(dataRoot, "settings.json");

    private sealed class Settings
    {
        public string? Address { get; set; }
        public int Threads { get; set; }
        public string? Device { get; set; }
        // Kept for older releases. A missing Device uses this value.
        public bool Cuda { get; set; }
        public int Load { get; set; }
        public Schedule Schedule { get; set; } = new();
    }

    public MinerContext()
    {
        Directory.CreateDirectory(dataRoot);
        LoadSettings();
        cpuItem.Click += (_, _) => SelectDevice(MiningDevice.Cpu);
        cudaItem.Click += (_, _) => SelectDevice(MiningDevice.Cuda);
        openClItem.Click += (_, _) => SelectDevice(MiningDevice.OpenCl);
        toggleItem.Click += (_, _) => ToggleMining();
        scheduleItem.Click += (_, _) => EditSchedule();
        linkWalletItem.Click += (_, _) => _ = ConnectWalletAsync();
        createWalletItem.Click += (_, _) => _ = CreateWalletAsync();
        copyWalletItem.Click += (_, _) => CopyAddress();
        logItem.Click += (_, _) => OpenLog();
        for (var count = 1; count <= Math.Max(1, Environment.ProcessorCount); count++)
        {
            var item = new ToolStripMenuItem($"{count} thread{(count == 1 ? "" : "s")}") { Tag = count };
            item.Click += (_, _) =>
            {
                selectedThreads = (int)item.Tag!;
                if (device == MiningDevice.Cpu && worker is not null) SendSetting(selectedThreads);
                SaveSettings();
                RefreshMenu();
            };
            threadItems[count] = item;
            threadMenu.DropDownItems.Add(item);
        }
        foreach (var load in LoadLevels)
        {
            var item = new ToolStripMenuItem($"{load}%") { Tag = load };
            item.Click += (_, _) => { selectedLoad = (int)item.Tag!; ApplySchedule(); SaveSettings(); RefreshMenu(); };
            loadItems[load] = item;
            manualLoadItem.DropDownItems.Add(item);
        }
        modeItem.DropDownItems.Add(threadMenu);
        modeItem.DropDownItems.Add(manualLoadItem);
        modeItem.DropDownItems.AddRange([cpuItem, cudaItem, openClItem]);
        walletItem.DropDownItems.AddRange([linkWalletItem, createWalletItem, copyWalletItem]);
        menu.Items.AddRange([statusItem, balanceItem, blocksFoundItem, blocksConfirmedItem, hashrateItem,
            new ToolStripSeparator(), toggleItem, modeItem, scheduleItem,
            walletItem, logItem, new ToolStripSeparator(), new ToolStripMenuItem("Exit", null, (_, _) => ExitThread())]);
        foreach (var item in new[] { statusItem, balanceItem, blocksFoundItem, blocksConfirmedItem, hashrateItem })
            item.Enabled = false;
        menu.Opening += (_, _) => RefreshMenu();
        icon = new NotifyIcon { Icon = idleIcon, Text = "MFC Miner", ContextMenuStrip = menu, Visible = true };
        icon.DoubleClick += (_, _) => menu.Show(Cursor.Position);
        refreshTimer.Tick += async (_, _) => { ApplySchedule(); await RefreshBalance(); RefreshMenu(); };
        refreshTimer.Start();
        RefreshMenu();
        _ = RefreshBalance();
    }

    private void LoadSettings()
    {
        try
        {
            var settings = JsonSerializer.Deserialize<Settings>(File.ReadAllText(PreferencesPath), JsonOptions);
            if (settings is null) return;
            payoutAddress = ValidAddress(settings.Address) ? settings.Address : null;
            selectedThreads = Math.Clamp(settings.Threads, 1, Math.Max(1, Environment.ProcessorCount));
            device = settings.Device?.ToLowerInvariant() switch
            {
                "cpu" => MiningDevice.Cpu,
                "cuda" => MiningDevice.Cuda,
                "opencl" => MiningDevice.OpenCl,
                _ => settings.Cuda ? MiningDevice.Cuda : MiningDevice.Cpu
            };
            if (LoadLevels.Contains(settings.Load)) selectedLoad = settings.Load;
            if (settings.Schedule is { IsValid: true }) schedule = settings.Schedule;
        }
        catch (IOException) { }
        catch (JsonException) { }
    }

    private void SaveSettings()
    {
        var settings = new Settings { Address = payoutAddress, Threads = selectedThreads,
            Device = device switch { MiningDevice.Cpu => "cpu", MiningDevice.OpenCl => "opencl", _ => "cuda" },
            Cuda = device == MiningDevice.Cuda, Load = selectedLoad, Schedule = schedule };
        var temporary = PreferencesPath + ".tmp";
        try
        {
            File.WriteAllText(temporary, JsonSerializer.Serialize(settings, JsonOptions));
            File.Move(temporary, PreferencesPath, true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            WriteFailure(error.Message);
            MessageBox.Show("Could not save your settings.", "MFC Miner");
        }
    }

    private static bool ValidAddress(string? address) => address is not null &&
        System.Text.RegularExpressions.Regex.IsMatch(address, "^mfcx1[023456789acdefghjklmnpqrstuvwxyz]{59}$");

    private void SelectDevice(MiningDevice selectedDevice)
    {
        if (worker is not null) return;
        device = selectedDevice;
        SaveSettings();
        RefreshMenu();
    }

    private void ToggleMining()
    {
        if (worker is null) StartMining(); else _ = StopMiningAsync();
    }

    private void StartMining()
    {
        if (stopping || exiting || walletBusy) return;
        if (!ValidAddress(payoutAddress)) { _ = ConnectWalletAsync(); return; }
        var python = Path.Combine(baseDirectory, "Python", "python.exe");
        var session = Path.Combine(baseDirectory, "Resources", "Session", "miner_session.py");
        if (!File.Exists(python) || !File.Exists(session)) { MessageBox.Show("The bundled mining session is missing.", "MFC Miner"); return; }
        var startInfo = new ProcessStartInfo(python) { UseShellExecute = false, RedirectStandardOutput = true,
            RedirectStandardError = true, RedirectStandardInput = true, CreateNoWindow = true,
            WorkingDirectory = dataRoot, StandardOutputEncoding = System.Text.Encoding.UTF8 };
        startInfo.ArgumentList.Add("-I"); startInfo.ArgumentList.Add("-B"); startInfo.ArgumentList.Add("-u");
        startInfo.ArgumentList.Add(session); startInfo.ArgumentList.Add(dataRoot);
        startInfo.ArgumentList.Add(selectedThreads.ToString(CultureInfo.InvariantCulture));
        startInfo.ArgumentList.Add(payoutAddress!);
        requestedLoad = null;
        if (device != MiningDevice.Cpu)
        {
            var useCuda = device == MiningDevice.Cuda;
            var helperName = useCuda ? "MFCCudaMiner.exe" : "MFCOpenClMiner.exe";
            var helper = Path.Combine(baseDirectory, "Helpers", helperName);
            if (!File.Exists(helper))
            {
                MessageBox.Show($"{helperName} is missing from the Helpers folder.", "MFC Miner");
                return;
            }
            startInfo.ArgumentList.Add(useCuda ? "--cuda" : "--opencl"); startInfo.ArgumentList.Add(helper);
            requestedLoad = schedule.CurrentLoad(DateTime.Now) ?? selectedLoad;
            startInfo.ArgumentList.Add(requestedLoad.Value.ToString(CultureInfo.InvariantCulture));
        }
        var process = new Process { StartInfo = startInfo };
        try
        {
            var id = Guid.NewGuid();
            process.OutputDataReceived += (_, e) => { if (e.Data is not null) ui.Post(_ => ParseUpdate(e.Data, id), null); };
            process.ErrorDataReceived += (_, e) =>
            {
                if (!string.IsNullOrWhiteSpace(e.Data)) ui.Post(_ => { if (id == workerId) WriteFailure(e.Data); }, null);
            };
            process.Start();
            worker = process; workerId = id; workerInput = process.StandardInput;
            workerError = null;
            activeLoad = null;
            blocks = 0;
            confirmedBlocks = 0;
            hashrate = null;
            sessionLog = null;
            stoppingTask = null;
            state = "Connecting to Main Net";
            phase = "connecting";
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
            workerExit = ObserveWorkerAsync(process, id);
            RefreshMenu();
        }
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception or IOException)
        {
            WriteFailure(error.Message);
            if (ReferenceEquals(worker, process))
            {
                workerError = "Could not start miner";
                workerExit = ObserveWorkerAsync(process, workerId);
                _ = StopMiningAsync();
            }
            else process.Dispose();
            MessageBox.Show(error.Message, "Could not start miner");
        }
    }

    private Task StopMiningAsync()
    {
        if (worker is not { } process || workerExit is not { } done) return Task.CompletedTask;
        return stoppingTask ??= StopWorkerAsync(process, done);
    }

    private async Task StopWorkerAsync(Process process, Task done)
    {
        stopping = true;
        RefreshMenu();
        try { workerInput?.Close(); }
        catch (IOException error) { WriteFailure(error.Message); }
        workerInput = null;
        try { await done.WaitAsync(TimeSpan.FromSeconds(80)); }
        catch (TimeoutException)
        {
            if (ReferenceEquals(worker, process) && !process.HasExited)
            {
                WriteFailure("Timed out waiting for the mining supervisor to exit.");
                process.Kill(entireProcessTree: true);
            }
            await done;
        }
    }

    private async Task ObserveWorkerAsync(Process process, Guid id)
    {
        await process.WaitForExitAsync();
        if (!ReferenceEquals(worker, process) || id != workerId) return;
        state = workerError ?? (stopping || process.ExitCode == 0 ? "Mining stopped" : $"Miner exited ({process.ExitCode})");
        workerInput?.Dispose();
        process.Dispose();
        workerInput = null;
        worker = null;
        workerId = Guid.Empty;
        workerExit = null;
        phase = null;
        hashrate = null;
        activeLoad = null;
        stopping = false;
        if (exiting) return;
        RefreshMenu();
        _ = RefreshBalance();
    }

    private void ParseUpdate(string line, Guid id)
    {
        if (id != workerId) return;
        try
        {
            var update = JsonSerializer.Deserialize<Update>(line, JsonOptions);
            if (update is null) return;
            phase = update.State;
            state = update.State switch { "mining" => device switch
                {
                    MiningDevice.Cuda => "Mining · CUDA",
                    MiningDevice.OpenCl => "Mining · AMD OpenCL",
                    _ => $"Mining · {update.Threads} threads"
                },
                "syncing" => update.Height is null ? "Synchronizing" : $"Synchronizing · block #{update.Height}",
                "connecting" => "Connecting to Main Net", "error" => update.Message ?? "Miner error", _ => state };
            if (update.State == "error")
            {
                workerError = update.Message ?? "Miner error";
                WriteFailure(workerError);
            }
            if (update.Blocks is { } count && count >= 0) blocks = count;
            if (update.ConfirmedBlocks is { } confirmed && confirmed >= 0)
            {
                if (confirmed > confirmedBlocks) _ = RefreshBalance();
                confirmedBlocks = confirmed;
            }
            hashrate = update.State == "mining" ? update.HashesPerSecond : null;
            activeLoad = update.GpuLoad;
            if (update.Log is { } log && Path.GetFileName(log) == log)
                sessionLog = Path.Combine(dataRoot, "logs", log);
            RefreshMenu();
        }
        catch (JsonException) { }
    }

    private void RefreshMenu()
    {
        var image = worker is not null && !stopping ? activeIcon : idleIcon;
        if (!ReferenceEquals(icon.Icon, image)) icon.Icon = image;
        statusItem.Text = "MFC Miner · " + (stopping ? "Stopping miner" : state);
        toggleItem.Text = worker is null ? "Start mining" : "Stop mining";
        toggleItem.Enabled = !exiting && !stopping && !walletBusy;
        blocksFoundItem.Text = $"Blocks found · {blocks}";
        blocksConfirmedItem.Text = $"Blocks confirmed · {confirmedBlocks}";
        hashrateItem.Text = "Hashrate · " + (stopping ? "—" : phase switch
        {
            "connecting" => "waiting for Main Net",
            "syncing" => "waiting for sync",
            "mining" when hashrate is { } rate => $"{rate / 1_000_000d:0.0} MH/s",
            "mining" => "measuring…",
            _ => "—"
        });
        var gpuDevice = device != MiningDevice.Cpu;
        var deviceName = device == MiningDevice.Cuda ? "CUDA" : "AMD OpenCL";
        modeItem.Text = gpuDevice ? $"Device · {deviceName} ({activeLoad ?? schedule.CurrentLoad(DateTime.Now) ?? selectedLoad}%)"
            : $"Device · CPU ({selectedThreads} threads)";
        cpuItem.Checked = device == MiningDevice.Cpu;
        cudaItem.Checked = device == MiningDevice.Cuda;
        openClItem.Checked = device == MiningDevice.OpenCl;
        cpuItem.Enabled = cudaItem.Enabled = openClItem.Enabled = worker is null && !walletBusy;
        threadMenu.Visible = !gpuDevice;
        threadMenu.Enabled = !stopping;
        manualLoadItem.Visible = gpuDevice;
        manualLoadItem.Enabled = !schedule.Enabled && !stopping;
        scheduleItem.Visible = gpuDevice;
        scheduleItem.Enabled = !stopping;
        foreach (var item in threadItems) item.Value.Checked = device == MiningDevice.Cpu && item.Key == selectedThreads;
        foreach (var item in loadItems) item.Value.Checked = item.Key == selectedLoad;
        scheduleItem.Text = $"GPU schedule · {(schedule.Enabled ? $"{schedule.DayLoad}% day / 100% night" : "off")}";
        walletItem.Text = payoutAddress is null ? "Wallet" : $"Wallet · {payoutAddress[..10]}…{payoutAddress[^6..]}";
        copyWalletItem.Enabled = payoutAddress is not null;
        linkWalletItem.Enabled = createWalletItem.Enabled = worker is null && !walletBusy;
        logItem.Enabled = sessionLog is not null || File.Exists(Path.Combine(dataRoot, "logs", "windows-errors.log"));
    }

    private async Task RefreshBalance()
    {
        if (exiting || balanceRequest) return;
        var address = payoutAddress;
        if (!ValidAddress(address)) { balanceItem.Text = "Balance · choose a wallet"; return; }
        balanceRequest = true;
        try
        {
            var json = await http.GetFromJsonAsync<JsonElement>($"https://mf.life/api/mainnet-explorer/accounts/{address}?limit=1");
            var account = json.GetProperty("account");
            if (account.GetProperty("address").GetString() != address || json.GetProperty("finalized").GetProperty("number").GetInt64() < 0)
                throw new JsonException("Invalid balance snapshot.");
            var free = decimal.Parse(account.GetProperty("free").GetString()!, CultureInfo.InvariantCulture);
            var reserved = decimal.Parse(account.GetProperty("reserved").GetString()!, CultureInfo.InvariantCulture);
            if (!exiting && address == payoutAddress)
                balanceItem.Text = $"Balance · {(free + reserved) / 1_000_000_000_000m:0.############} MFC";
        }
        catch
        {
            if (!exiting && address == payoutAddress) balanceItem.Text = "Balance · unavailable";
        }
        finally { balanceRequest = false; }
    }

    private async Task ConnectWalletAsync()
    {
        if (worker is not null || walletBusy) return;
        using var form = new Form { Text = "Connect wallet", Width = 430, Height = 145, StartPosition = FormStartPosition.CenterScreen };
        var box = new TextBox { Left = 12, Top = 18, Width = 390, PlaceholderText = "mfcx1… public address" };
        var ok = new Button { Left = 240, Top = 55, Width = 76, Text = "Connect", DialogResult = DialogResult.OK };
        var cancel = new Button { Left = 326, Top = 55, Width = 76, Text = "Cancel", DialogResult = DialogResult.Cancel };
        form.Controls.AddRange([box, ok, cancel]); form.AcceptButton = ok; form.CancelButton = cancel;
        if (form.ShowDialog() != DialogResult.OK) return;
        var address = box.Text.Trim();
        walletBusy = true;
        RefreshMenu();
        try
        {
            if (!ValidAddress(address) || (await WalletCommandAsync("--check-wallet", address)).Address != address)
                throw new InvalidOperationException();
            UseWallet(address);
        }
        catch
        {
            if (!exiting) MessageBox.Show("Enter a valid public Main Net address starting with mfcx1.", "MFC Miner");
        }
        finally { walletBusy = false; if (!exiting) RefreshMenu(); }
    }

    private async Task CreateWalletAsync()
    {
        if (worker is not null || stopping || walletBusy) return;
        walletBusy = true;
        RefreshMenu();
        try
        {
            var update = await WalletCommandAsync("--create-wallet");
            if (!ValidAddress(update.Address) || update.RecoveryPhrase?.Split(' ').Length != 12)
                throw new InvalidOperationException();
            if (exiting) return;
            MessageBox.Show($"Address\n{update.Address}\n\nSave these recovery words before closing this window.\n\n{update.RecoveryPhrase}", "Wallet created");
            UseWallet(update.Address!);
        }
        catch
        {
            if (!exiting) MessageBox.Show("Could not create a wallet.", "MFC Miner");
        }
        finally { walletBusy = false; if (!exiting) RefreshMenu(); }
    }

    private void UseWallet(string address)
    {
        if (exiting) return;
        payoutAddress = address;
        balanceItem.Text = "Balance · loading…";
        SaveSettings();
        _ = RefreshBalance();
    }

    private void CopyAddress() { if (payoutAddress is not null) Clipboard.SetText(payoutAddress); }

    private void WriteFailure(string message)
    {
        try
        {
            Directory.CreateDirectory(Path.Combine(dataRoot, "logs"));
            File.AppendAllText(Path.Combine(dataRoot, "logs", "windows-errors.log"),
                $"{DateTimeOffset.UtcNow:O} {message}{Environment.NewLine}");
        }
        catch { }
    }

    private async Task<Update> WalletCommandAsync(params string[] arguments)
    {
        var startInfo = new ProcessStartInfo(Path.Combine(baseDirectory, "Python", "python.exe"))
        {
            UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = System.Text.Encoding.UTF8, CreateNoWindow = true, WorkingDirectory = dataRoot
        };
        var session = Path.Combine(baseDirectory, "Resources", "Session", "miner_session.py");
        foreach (var argument in new[] { "-I", "-B", "-u", session, dataRoot }.Concat(arguments))
            startInfo.ArgumentList.Add(argument);
        using var process = Process.Start(startInfo) ?? throw new InvalidOperationException();
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        try
        {
            await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(20));
        }
        catch (TimeoutException)
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            throw;
        }
        await error;
        var update = JsonSerializer.Deserialize<Update>(await output, JsonOptions);
        return process.ExitCode == 0 && update?.State == "wallet" ? update : throw new InvalidOperationException();
    }

    private void OpenLog()
    {
        var log = sessionLog ?? Path.Combine(dataRoot, "logs", "windows-errors.log");
        if (!File.Exists(log)) return;
        try { Process.Start(new ProcessStartInfo(log) { UseShellExecute = true })?.Dispose(); }
        catch (System.ComponentModel.Win32Exception error) { WriteFailure(error.Message); }
    }

    private void ApplySchedule()
    {
        if (device == MiningDevice.Cpu || workerInput is null || stopping) return;
        var load = schedule.CurrentLoad(DateTime.Now) ?? selectedLoad;
        if (load != requestedLoad && SendSetting(load)) requestedLoad = load;
    }

    private bool SendSetting(int value)
    {
        if (workerInput is null || stopping) return false;
        try
        {
            workerInput.WriteLine(value.ToString(CultureInfo.InvariantCulture));
            workerInput.Flush();
            hashrate = null;
            return true;
        }
        catch (IOException error)
        {
            WriteFailure(error.Message);
            return false;
        }
    }

    private void EditSchedule()
    {
        using var form = new Form { Text = "GPU schedule", Width = 350, Height = 265, StartPosition = FormStartPosition.CenterScreen };
        var enabled = new CheckBox { Text = "Enable schedule", Left = 15, Top = 15, Checked = schedule.Enabled };
        var day = new DateTimePicker { Left = 125, Top = 48, Width = 100, Format = DateTimePickerFormat.Time, ShowUpDown = true, Value = DateTime.Today.AddMinutes(schedule.DayStart) };
        var night = new DateTimePicker { Left = 125, Top = 82, Width = 100, Format = DateTimePickerFormat.Time, ShowUpDown = true, Value = DateTime.Today.AddMinutes(schedule.NightStart) };
        var load = new ComboBox { Left = 125, Top = 116, Width = 70, DropDownStyle = ComboBoxStyle.DropDownList };
        load.Items.AddRange([25, 50, 75, 100]); load.SelectedItem = schedule.DayLoad;
        form.Controls.AddRange([enabled, new Label { Text = "Day starts", Left = 15, Top = 51 }, day, new Label { Text = "Night starts", Left = 15, Top = 85 }, night, new Label { Text = "Day load %", Left = 15, Top = 119 }, load]);
        var ok = new Button { Text = "Save", Left = 150, Top = 150, DialogResult = DialogResult.OK }; form.Controls.Add(ok); form.AcceptButton = ok;
        if (form.ShowDialog() == DialogResult.OK)
        {
            var edited = new Schedule { Enabled = enabled.Checked, DayStart = day.Value.Hour * 60 + day.Value.Minute,
                NightStart = night.Value.Hour * 60 + night.Value.Minute, DayLoad = (int)load.SelectedItem! };
            if (!edited.IsValid)
            {
                MessageBox.Show("Choose different times for day and night.", "GPU schedule");
                return;
            }
            schedule = edited;
            ApplySchedule();
            SaveSettings();
            RefreshMenu();
        }
    }

    protected override void ExitThreadCore()
    {
        if (shutdownStarted) return;
        shutdownStarted = true; exiting = true; refreshTimer.Stop(); icon.Visible = false;
        _ = FinishShutdownAsync();
    }

    private async Task FinishShutdownAsync()
    {
        await StopMiningAsync();
        http.Dispose();
        refreshTimer.Dispose();
        icon.Dispose();
        idleIcon.Dispose();
        activeIcon.Dispose();
        base.ExitThreadCore();
    }
}
