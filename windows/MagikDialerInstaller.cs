// Single-file installer for the Windows desktop app.
//
// windows\make-installer.ps1 compiles this with the built app folder embedded
// as `payload.zip`. Run the result on a machine that has never seen the
// checkout: it installs into %LOCALAPPDATA%\Programs\VoIPDialer, keeps an
// existing dialer.toml, adds the Start Menu shortcut and the Apps entry, and
// starts the app. `-Uninstall` removes all of that and keeps the config.
//
//   MagikDialer.exe             install (or upgrade) and launch
//   MagikDialer.exe -NoLaunch   install without starting the app
//   MagikDialer.exe -Uninstall  remove the app, shortcuts and Apps entry

using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using Microsoft.Win32;

static class Program
{
    const string DisplayName = "VoIP Dialer";
    const string AppExeName = "VoIPDialer.exe";
    const string InstallerName = "MagikDialer.exe";
    const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\VoIPDialer";

    static string TargetDir
    {
        get
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs", "VoIPDialer");
        }
    }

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
        bool uninstall = false;
        bool noLaunch = false;
        foreach (string arg in args)
        {
            if (string.Equals(arg, "-Uninstall", StringComparison.OrdinalIgnoreCase)) uninstall = true;
            if (string.Equals(arg, "-NoLaunch", StringComparison.OrdinalIgnoreCase)) noLaunch = true;
        }

        try
        {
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

        // Keep the installer beside the app, so the Apps entry can run the
        // uninstall when the download is long gone.
        string installed = Path.Combine(target, InstallerName);
        if (!SamePath(Application.ExecutablePath, installed))
        {
            File.Copy(Application.ExecutablePath, installed, true);
        }

        CreateShortcut(StartMenuShortcut);
        WriteUninstallEntry(installed);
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

    static bool SamePath(string left, string right)
    {
        return string.Equals(
            Path.GetFullPath(left).TrimEnd('\\'),
            Path.GetFullPath(right).TrimEnd('\\'),
            StringComparison.OrdinalIgnoreCase);
    }
}
