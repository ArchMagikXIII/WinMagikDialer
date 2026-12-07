// Single-file installer for the Windows desktop app.
//
// windows\make-installer.ps1 compiles this with the built app folder embedded
// as `payload.zip`. Run the result on a machine that has never seen the
// checkout: it installs into %LOCALAPPDATA%\Programs\VoIPDialer, keeps an
// existing dialer.toml, adds the Start Menu shortcut and the Apps entry, and
// starts the app. `-Uninstall` removes all of that and keeps the config.
//
//   MagikDialer.exe                       install (or upgrade) and launch
//   MagikDialer.exe -NoLaunch             install without starting the app
//   MagikDialer.exe -Desktop              also put a shortcut on the desktop
//   MagikDialer.exe -Dir "D:\Apps\Dialer"  install somewhere other than
//                                         %LOCALAPPDATA%\Programs\VoIPDialer
//   MagikDialer.exe -WithFfmpeg           download ffmpeg for video without
//                                         asking the question below
//   MagikDialer.exe -NoFfmpeg             never download ffmpeg (installers
//                                         that must not show a dialog)
//   MagikDialer.exe -Uninstall            remove the app, shortcuts and Apps
//                                         entry (the folder is whatever the
//                                         Apps entry recorded)
//
// Video pipes frames through ffmpeg, and ffmpeg.exe plus ffplay.exe are about
// 213 MB - over GitHub's 100 MB limit for a file - so they cannot ride along
// in this one. The installer offers to download them instead (or does it
// without asking with -WithFfmpeg) and writes them beside the dialer, where
// util.toolBesideExe looks before PATH. Calls without video need neither.

using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

static class Program
{
    const string DisplayName = "VoIP Dialer";
    const string AppExeName = "VoIPDialer.exe";
    const string InstallerName = "MagikDialer.exe";
    const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\VoIPDialer";
    // The build the CI job installs too: ffmpeg, ffplay and ffprobe in one zip.
    const string FfmpegUrl = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip";

    // Chosen in Main: -Dir, or the folder an earlier install recorded in the
    // Apps entry, or the per-user default.
    static string TargetDir;
    static bool DesktopShortcutWanted;
    static bool FfmpegWanted;
    static bool FfmpegRefused;

    static string AppExe
    {
        get { return Path.Combine(TargetDir, AppExeName); }
    }

    static string StartMenuShortcut
    {
        get
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.Programs),
                DisplayName + ".lnk");
        }
    }

    static string DesktopShortcut
    {
        get
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                DisplayName + ".lnk");
        }
    }

    [STAThread]
    static int Main(string[] args)
    {
        try
        {
            bool uninstall = false;
            bool noLaunch = false;
            string requestedDir = null;
            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (string.Equals(arg, "-Uninstall", StringComparison.OrdinalIgnoreCase)) uninstall = true;
                else if (string.Equals(arg, "-NoLaunch", StringComparison.OrdinalIgnoreCase)) noLaunch = true;
                else if (string.Equals(arg, "-Desktop", StringComparison.OrdinalIgnoreCase)) DesktopShortcutWanted = true;
                else if (string.Equals(arg, "-WithFfmpeg", StringComparison.OrdinalIgnoreCase)) FfmpegWanted = true;
                else if (string.Equals(arg, "-NoFfmpeg", StringComparison.OrdinalIgnoreCase)) FfmpegRefused = true;
                else if (string.Equals(arg, "-Dir", StringComparison.OrdinalIgnoreCase))
                {
                    if (i + 1 >= args.Length)
                    {
                        throw new InvalidOperationException(
                            "-Dir needs a folder: MagikDialer.exe -Dir \"D:\\Apps\\VoIP Dialer\"");
                    }
                    requestedDir = args[++i];
                }
            }

            TargetDir = ResolveTargetDir(requestedDir);
            string recorded = RecordedInstallDir();
            if (!uninstall && requestedDir != null && recorded != null && !SamePath(recorded, TargetDir))
            {
                throw new InvalidOperationException(
                    "VoIP Dialer is installed in " + recorded + ". Uninstall it first (" +
                    InstallerName + " -Uninstall) to move it to " + TargetDir + ".");
            }

            // A running app holds its own files open, so both directions need it
            // closed first - the same rule install-windows.ps1 enforces.
            if (Running())
            {
                throw new InvalidOperationException(
                    "VoIP Dialer is running. Close its window, then run this again.");
            }
            if (uninstall)
            {
                Uninstall();
                return 0;
            }
            Install();
            if (!noLaunch) Launch();
            return 0;
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, DisplayName + " installer",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    // -Dir, or the folder an earlier install recorded, or the per-user default.
    // A drive root is refused because uninstall empties this folder.
    static string ResolveTargetDir(string requested)
    {
        string dir = string.IsNullOrEmpty(requested) ? RecordedInstallDir() : requested;
        if (string.IsNullOrEmpty(dir))
        {
            dir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs", "VoIPDialer");
        }
        string full = Path.GetFullPath(dir);
        if (Path.GetFileName(full.TrimEnd(Path.DirectorySeparatorChar)).Length == 0)
        {
            throw new InvalidOperationException(
                "\"" + full + "\" is a drive root - pick a folder for the app, such as D:\\Apps\\VoIPDialer");
        }
        return full;
    }

    // The folder the Apps entry points at, so an upgrade lands on the copy that
    // is already there instead of a second one in the default place.
    static string RecordedInstallDir()
    {
        using (RegistryKey key = Registry.CurrentUser.OpenSubKey(UninstallKey))
        {
            if (key == null) return null;
            string recorded = key.GetValue("InstallLocation") as string;
            if (string.IsNullOrEmpty(recorded) || !Directory.Exists(recorded)) return null;
            return recorded;
        }
    }

    static bool Running()
    {
        foreach (string name in new string[] { "VoIPDialer", "voipdialer-backend" })
        {
            if (Process.GetProcessesByName(name).Length > 0) return true;
        }
        return false;
    }

    static void Install()
    {
        string target = TargetDir;
        Directory.CreateDirectory(target);

        // The folder owns the working config: a reinstall refreshes the app but
        // never overwrites the server address and password the user filled in.
        string configPath = Path.Combine(target, "dialer.toml");
        string existingConfig = File.Exists(configPath) ? File.ReadAllText(configPath) : null;

        Stream payload = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip");
        if (payload == null) throw new InvalidOperationException("this installer is missing its payload");
        using (payload)
        using (ZipArchive zip = new ZipArchive(payload, ZipArchiveMode.Read))
        {
            foreach (ZipArchiveEntry entry in zip.Entries)
            {
                if (entry.FullName.EndsWith("/")) continue;
                if (existingConfig != null && entry.FullName == "dialer.toml") continue;
                string path = Path.Combine(
                    target, entry.FullName.Replace('/', Path.DirectorySeparatorChar));
                string parent = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                entry.ExtractToFile(path, true);
            }
        }
        if (existingConfig != null) File.WriteAllText(configPath, existingConfig);

        // Only video needs the tools, so a machine that never enables it does
        // not pay for the download.
        if (FfmpegWanted) FetchFfmpeg();
        else if (!FfmpegRefused && !HasFfmpeg() && OfferFfmpeg()) FetchFfmpeg();

        // Keep the installer beside the app, so the Apps entry can run the
        // uninstall when the download is long gone.
        string installed = Path.Combine(target, InstallerName);
        if (!SamePath(Application.ExecutablePath, installed))
        {
            File.Copy(Application.ExecutablePath, installed, true);
        }

        CreateShortcut(StartMenuShortcut);
        if (DesktopShortcutWanted) CreateShortcut(DesktopShortcut);
        WriteUninstallEntry(installed);
    }

    // Both tools, either beside the app (where the dialer looks first) or on
    // PATH, which is where a system-wide ffmpeg install puts them.
    static bool HasFfmpeg()
    {
        string path = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (string name in new string[] { "ffmpeg.exe", "ffplay.exe" })
        {
            if (File.Exists(Path.Combine(TargetDir, name))) continue;
            bool found = false;
            foreach (string dir in path.Split(Path.PathSeparator))
            {
                if (dir.Length == 0) continue;
                try
                {
                    if (File.Exists(Path.Combine(dir, name))) { found = true; break; }
                }
                catch (ArgumentException) { }
            }
            if (!found) return false;
        }
        return true;
    }

    // Asked once per install: the download takes a while, and nothing changes
    // until a config turns video on.
    static bool OfferFfmpeg()
    {
        return MessageBox.Show(
            "Video calls need ffmpeg, which this machine does not have." +
            "\n\nDownload ffmpeg and ffplay now? They take about 213 MB on disk," +
            " and calls work without video either way.",
            DisplayName + " installer",
            MessageBoxButtons.YesNo,
            MessageBoxIcon.Question,
            MessageBoxDefaultButton.Button1) == DialogResult.Yes;
    }

    // VOIPDIALER_FFMPEG_URL points this at a mirror, or at a local file, which
    // is how CI and the suite check the extract without 213 MB of downloads.
    static void FetchFfmpeg()
    {
        string url = Environment.GetEnvironmentVariable("VOIPDIALER_FFMPEG_URL");
        if (string.IsNullOrEmpty(url)) url = FfmpegUrl;

        string zipPath = Path.Combine(
            Path.GetTempPath(), "voipdialer-ffmpeg-" + Guid.NewGuid().ToString("N") + ".zip");

        DownloadForm form = new DownloadForm();
        // The worker can finish before ShowDialog, so make the handle now.
        IntPtr handle = form.Handle;

        Exception failure = null;
        Thread worker = new Thread(delegate()
        {
            try
            {
                DownloadFfmpeg(url, zipPath, form);
            }
            catch (Exception error)
            {
                failure = error;
            }
            finally
            {
                try { form.BeginInvoke(new Action(form.Close)); }
                catch (InvalidOperationException) { }
            }
        });
        worker.IsBackground = true;
        worker.Start();
        form.ShowDialog();
        worker.Join();

        try { File.Delete(zipPath); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }

        if (failure != null)
        {
            throw new InvalidOperationException(
                "ffmpeg could not be downloaded, so video stays unavailable: " + failure.Message);
        }
    }

    static void DownloadFfmpeg(string url, string zipPath, DownloadForm form)
    {
        // .NET Framework negotiates the oldest protocol by default on an
        // older machine, which ffmpeg.org builds do not accept.
        ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
        using (WebClient client = new WebClient())
        {
            client.DownloadProgressChanged += delegate(object sender, DownloadProgressChangedEventArgs e)
            {
                form.Report(e.BytesReceived, e.TotalBytesToReceive);
            };
            client.DownloadFile(url, zipPath);
        }

        Directory.CreateDirectory(TargetDir);
        using (ZipArchive zip = ZipFile.OpenRead(zipPath))
        {
            foreach (string name in new string[] { "ffmpeg.exe", "ffplay.exe" })
            {
                ZipArchiveEntry found = null;
                foreach (ZipArchiveEntry entry in zip.Entries)
                {
                    if (string.Equals(Path.GetFileName(entry.FullName), name, StringComparison.OrdinalIgnoreCase))
                    {
                        found = entry;
                        break;
                    }
                }
                if (found == null)
                {
                    throw new InvalidOperationException("the download did not contain " + name);
                }
                string path = Path.Combine(TargetDir, name);
                found.ExtractToFile(path, true);
                // A stub, an error page or a chopped extract is no use, and
                // leaving it there would look like ffmpeg is installed.
                if (new FileInfo(path).Length < 512 * 1024)
                {
                    File.Delete(path);
                    throw new InvalidOperationException("the downloaded " + name + " is not the real tool");
                }
            }
        }
    }

    static void Uninstall()
    {
        DeleteShortcuts();

        using (RegistryKey key = Registry.CurrentUser.OpenSubKey(UninstallKey, true))
        {
            if (key != null) Registry.CurrentUser.DeleteSubKeyTree(UninstallKey, false);
        }

        string target = TargetDir;
        if (!Directory.Exists(target)) return;

        // Uninstalling keeps the one file with the user's server settings, the
        // same way install-windows.ps1 -Uninstall does.
        string configPath = Path.Combine(target, "dialer.toml");
        string savedConfig = File.Exists(configPath) ? File.ReadAllText(configPath) : null;
        string self = Application.ExecutablePath;

        foreach (string file in Directory.GetFiles(target, "*", SearchOption.AllDirectories))
        {
            if (SamePath(file, self)) continue;
            TryDelete(file);
        }
        foreach (string dir in Directory.GetDirectories(target))
        {
            try { Directory.Delete(dir, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
        if (savedConfig != null) File.WriteAllText(configPath, savedConfig);

        // The copy in the install folder cannot delete itself while it runs.
        if (SamePath(self, Path.Combine(target, InstallerName))) ScheduleSelfDelete(self);
    }

    static void DeleteShortcuts()
    {
        foreach (string shortcut in new string[] { StartMenuShortcut, DesktopShortcut })
        {
            if (File.Exists(shortcut)) TryDelete(shortcut);
        }
    }

    static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    static void ScheduleSelfDelete(string exe)
    {
        // Wait for this process to exit, then remove the file we were started
        // from: Windows refuses to delete a running image.
        ProcessStartInfo info = new ProcessStartInfo(
            "cmd.exe", "/c ping -n 3 127.0.0.1 >nul & del /f /q \"" + exe + "\"");
        info.CreateNoWindow = true;
        info.UseShellExecute = false;
        Process.Start(info);
    }

    static void CreateShortcut(string shortcut)
    {
        Type shellType = Type.GetTypeFromProgID("WScript.Shell");
        if (shellType == null)
        {
            throw new InvalidOperationException(
                "Windows Script Host is not available, so the Start Menu shortcut could not be made.");
        }
        string target = AppExe;
        object shell = Activator.CreateInstance(shellType);
        try
        {
            object link = shellType.InvokeMember(
                "CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { shortcut });
            Type linkType = link.GetType();
            linkType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, link, new object[] { target });
            linkType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, link, new object[] { TargetDir });
            linkType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, link, new object[] { target + ",0" });
            linkType.InvokeMember("Description", BindingFlags.SetProperty, null, link, new object[] { "SIP softphone" });
            linkType.InvokeMember("Save", BindingFlags.InvokeMethod, null, link, null);
            Marshal.ReleaseComObject(link);
        }
        finally
        {
            if (Marshal.IsComObject(shell)) Marshal.ReleaseComObject(shell);
        }
    }

    static void WriteUninstallEntry(string installerPath)
    {
        string version = FileVersionInfo.GetVersionInfo(AppExe).ProductVersion;
        if (string.IsNullOrEmpty(version)) version = "0.0.0";

        using (RegistryKey key = Registry.CurrentUser.CreateSubKey(UninstallKey))
        {
            key.SetValue("DisplayName", DisplayName);
            key.SetValue("DisplayVersion", version);
            key.SetValue("Publisher", "MagikXIII");
            key.SetValue("DisplayIcon", AppExe);
            key.SetValue("InstallLocation", TargetDir);
            key.SetValue("UninstallString", "\"" + installerPath + "\" -Uninstall");
            key.SetValue("NoModify", 1, RegistryValueKind.DWord);
            key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
            key.SetValue("EstimatedSize", EstimateSizeKb(), RegistryValueKind.DWord);
        }
    }

    static int EstimateSizeKb()
    {
        long total = 0;
        foreach (string file in Directory.GetFiles(TargetDir, "*", SearchOption.AllDirectories))
        {
            try { total += new FileInfo(file).Length; }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
        return (int)(total / 1024);
    }

    static void Launch()
    {
        ProcessStartInfo info = new ProcessStartInfo(AppExe);
        info.WorkingDirectory = TargetDir;
        info.UseShellExecute = true;
        Process.Start(info);
    }

    // A small bar so a multi-minute download does not look like a hung
    // installer. Objects here are touched only from the UI thread.
    sealed class DownloadForm : Form
    {
        readonly ProgressBar bar;

        public DownloadForm()
        {
            Text = DisplayName + " installer";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            StartPosition = FormStartPosition.CenterScreen;
            ControlBox = false;
            ShowInTaskbar = false;
            Width = 400;
            Height = 150;

            Label label = new Label();
            label.Text = "Downloading ffmpeg for video calls...";
            label.AutoSize = true;
            label.Left = 20;
            label.Top = 24;
            Controls.Add(label);

            bar = new ProgressBar();
            bar.Left = 22;
            bar.Top = 64;
            bar.Width = 340;
            bar.Height = 20;
            bar.Minimum = 0;
            bar.Maximum = 100;
            Controls.Add(bar);
        }

        public void Report(long received, long total)
        {
            if (IsDisposed || !IsHandleCreated) return;
            if (InvokeRequired)
            {
                BeginInvoke(new Action<long, long>(Report), received, total);
                return;
            }
            if (total <= 0) return;
            int percent = (int)Math.Min(100, received * 100 / total);
            if (percent > bar.Value) bar.Value = percent;
        }
    }

    static bool SamePath(string left, string right)
    {
        return string.Equals(
            Path.GetFullPath(left).TrimEnd('\\'),
            Path.GetFullPath(right).TrimEnd('\\'),
            StringComparison.OrdinalIgnoreCase);
    }
}
