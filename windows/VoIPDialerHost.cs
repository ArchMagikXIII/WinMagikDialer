// Native Windows window for the voipdialer panel.
//
// The dialer itself is a console program; `voipdialer panel` serves the HTML
// panel on loopback. This host starts that process without a console window,
// waits for the URL it prints, and shows the panel in a WebView2 window. Closing
// the window asks the dialer to quit, so its child processes do not survive.
//
// Built by ..\build-windows.ps1 with the .NET Framework compiler and the
// Microsoft.Web.WebView2 SDK (managed DLLs + WebView2Loader.dll beside the exe).

using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace VoipDialerHost
{
    internal static class Program
    {
        [STAThread]
        private static int Main()
        {
            bool created;
            using (var mutex = new Mutex(true, "VoIPDialer.Desktop.SingleInstance", out created))
            {
                if (!created)
                {
                    MessageBox.Show("VoIP Dialer is already running.", "VoIP Dialer",
                        MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return 0;
                }

                NativeMethods.SetCurrentProcessExplicitAppUserModelID("Magik.VoIPDialer");
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                var form = new MainForm();
                Application.Run(form);
                // Non-zero when the window could not start, so `voipdialer gui`
                // and scripts see why it closed instead of a silent zero.
                return form.ExitCode;
            }
        }
    }

    internal sealed class MainForm : Form
    {
        private readonly WebView2 webView;
        private readonly Label status;
        private readonly TaskCompletionSource<string> urlReady = new TaskCompletionSource<string>();
        private readonly StringBuilder backendLog = new StringBuilder();
        private readonly object logLock = new object();

        private Process backend;
        private string panelUrl;
        private StreamWriter logFile;
        private bool closing;

        // Set when the window could not show the panel; Program.Main returns it.
        internal int ExitCode { get; private set; }

        public MainForm()
        {
            Text = "VoIP Dialer";
            ClientSize = new Size(400, 660);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Color.Black;
            AutoScaleMode = AutoScaleMode.Dpi;
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); }
            catch { }

            webView = new WebView2();
            webView.Dock = DockStyle.Fill;
            webView.DefaultBackgroundColor = Color.Black;
            webView.Visible = false;
            Controls.Add(webView);

            status = new Label();
            status.Dock = DockStyle.Fill;
            status.TextAlign = ContentAlignment.MiddleCenter;
            status.ForeColor = Color.FromArgb(244, 244, 245);
            status.BackColor = Color.Black;
            status.Text = "Starting VoIP Dialer...";
            Controls.Add(status);

            Shown += OnShown;
        }

        private static string AppDir
        {
            get { return Path.GetDirectoryName(Application.ExecutablePath); }
        }

        private static string DataDir
        {
            get
            {
                return Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "VoIPDialer");
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            // Dark title bar on Windows 10 1809+ (attribute 20) and 11.
            int enabled = 1;
            if (NativeMethods.DwmSetWindowAttribute(Handle, 20, ref enabled, sizeof(int)) != 0)
                NativeMethods.DwmSetWindowAttribute(Handle, 19, ref enabled, sizeof(int));

            // Solid black caption/border with white text on Windows 11. The
            // attributes are unsupported on 10, where the dark title bar above
            // is the best that the system offers.
            int caption = 0x00000000; // COLORREF
            int text = 0x00F5F5F5;
            int border = 0x001C1A1A;  // #1a1a1c
            NativeMethods.DwmSetWindowAttribute(Handle, 35, ref caption, sizeof(int));
            NativeMethods.DwmSetWindowAttribute(Handle, 36, ref text, sizeof(int));
            NativeMethods.DwmSetWindowAttribute(Handle, 34, ref border, sizeof(int));
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            base.OnFormClosing(e);
            if (closing)
                return;
            closing = true;
            Hide();
            StopBackend();
        }

        // Smoke test hook: a machine with the runtime installed cannot reach
        // the missing-runtime path otherwise. With VOIPDIALER_TEST_NO_WEBVIEW2
        // the host reports the runtime as missing and skips the modal box that
        // waits for a human, so the exit path can be checked unattended.
        private static bool TestNoWebView2
        {
            get
            {
                string value = Environment.GetEnvironmentVariable("VOIPDIALER_TEST_NO_WEBVIEW2");
                return value == "1" || string.Equals(value, "true", StringComparison.OrdinalIgnoreCase);
            }
        }

        private static bool HasWebView2Runtime()
        {
            if (TestNoWebView2)
                return false;
            try
            {
                return !string.IsNullOrEmpty(
                    CoreWebView2Environment.GetAvailableBrowserVersionString());
            }
            catch
            {
                return false;
            }
        }

        private void ShowMissingRuntime()
        {
            // No browser fallback: the window is the app, so without its
            // engine say so plainly instead of a raw COM exception or a
            // hidden backend left running behind an empty window.
            ExitCode = 1;
            LogLine("WebView2 runtime not found; the backend was not started");
            status.Text = "WebView2 Runtime is not installed.";
            if (!TestNoWebView2)
            {
                MessageBox.Show(this,
                    "VoIP Dialer needs Microsoft Edge WebView2 Runtime to show its window, " +
                    "and it is not installed on this computer.\n\n" +
                    "Install the WebView2 Runtime from Microsoft:\n" +
                    "https://developer.microsoft.com/microsoft-edge/webview2/\n\n" +
                    "Then start VoIP Dialer again.",
                    "VoIP Dialer", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
            Close();
        }

        private async void OnShown(object sender, EventArgs e)
        {
            try
            {
                if (!HasWebView2Runtime())
                {
                    ShowMissingRuntime();
                    return;
                }

                // The WebView2 runtime and the dialer are independent. Start
                // both now so the window is ready as soon as the panel URL
                // arrives instead of paying for them one after the other.
                string userData = Path.Combine(DataDir, "WebView2");
                Directory.CreateDirectory(userData);
                Task<CoreWebView2Environment> environment =
                    CoreWebView2Environment.CreateAsync(null, userData, null);

                panelUrl = await StartBackendAsync();
                try
                {
                    await InitializeWebViewAsync(panelUrl, await environment);
                }
                catch (Exception)
                {
                    // The runtime can disappear or fail to load after the check.
                    if (!HasWebView2Runtime())
                    {
                        ShowMissingRuntime();
                        return;
                    }
                    throw;
                }
                status.Visible = false;
                webView.Visible = true;
                webView.Focus();
            }
            catch (Exception ex)
            {
                // A failed start must not leave the backend running unseen.
                StopBackend();
                ExitCode = 1;
                status.Text = "Could not start VoIP Dialer.";
                MessageBox.Show(this, ex.Message, "VoIP Dialer",
                    MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private string FindBackend()
        {
            string[] names = { "voipdialer-backend.exe", "voipdialer.exe" };
            for (int i = 0; i < names.Length; i++)
            {
                string path = Path.Combine(AppDir, names[i]);
                if (File.Exists(path))
                    return path;
            }

            // Running the host straight from a build tree is handy while hacking
            // on it: dist\VoIPDialer -> ../../zig-out/bin.
            string dev = Path.GetFullPath(Path.Combine(AppDir, "..", "..", "zig-out", "bin", "voipdialer.exe"));
            if (File.Exists(dev))
                return dev;

            throw new FileNotFoundException(
                "voipdialer-backend.exe was not found next to VoIPDialer.exe.\n" +
                "Run build-windows.ps1 to create a complete app folder.");
        }

        private async Task<string> StartBackendAsync()
        {
            string exe = FindBackend();

            Directory.CreateDirectory(DataDir);
            try
            {
                logFile = new StreamWriter(Path.Combine(DataDir, "host.log"), false, Encoding.UTF8);
                logFile.AutoFlush = true;
            }
            catch
            {
                logFile = null;
            }

            var psi = new ProcessStartInfo(exe, "panel");
            psi.WorkingDirectory = AppDir;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;
            psi.EnvironmentVariables["VOIPDIALER_NO_BROWSER"] = "1";

            backend = new Process();
            backend.StartInfo = psi;
            backend.EnableRaisingEvents = true;
            backend.OutputDataReceived += delegate(object s, DataReceivedEventArgs a)
            {
                if (a.Data != null)
                    LogLine("out: " + a.Data);
            };
            backend.ErrorDataReceived += delegate(object s, DataReceivedEventArgs a)
            {
                if (a.Data == null)
                    return;
                LogLine("err: " + a.Data);
                // The panel URL carries a per-launch token in its path; that
                // whole URL is the capability, so it is parsed here but never
                // written to the log (LogLine redacts it).
                Match match = Regex.Match(a.Data, @"panel:\s+(http://127\.0\.0\.1:\d+/[0-9a-f]+/)");
                if (match.Success)
                    urlReady.TrySetResult(match.Groups[1].Value);
            };
            backend.Exited += delegate
            {
                try
                {
                    BeginInvoke(new Action(OnBackendExit));
                }
                catch
                {
                    // The form handle is already gone; nothing to report.
                }
            };

            try
            {
                backend.Start();
            }
            catch (Exception ex)
            {
                throw new InvalidOperationException("Could not start " + exe + ": " + ex.Message, ex);
            }

            LogLine("started " + exe + " (pid " + backend.Id + ")");
            backend.BeginOutputReadLine();
            backend.BeginErrorReadLine();

            Task finished = await Task.WhenAny(urlReady.Task, Task.Delay(15000));
            if (finished != urlReady.Task)
                throw new TimeoutException("The dialer did not start within 15 seconds." + TailLog());
            return await urlReady.Task;
        }

        private async Task InitializeWebViewAsync(
            string url, CoreWebView2Environment environment)
        {
            await webView.EnsureCoreWebView2Async(environment);

            CoreWebView2Settings settings = webView.CoreWebView2.Settings;
            settings.AreDefaultContextMenusEnabled = false;
            settings.AreDevToolsEnabled = false;
            settings.IsStatusBarEnabled = false;
            settings.AreBrowserAcceleratorKeysEnabled = false;
            settings.IsZoomControlEnabled = false;
            settings.IsPinchZoomEnabled = false;

            webView.CoreWebView2.NewWindowRequested += delegate(
                object s, CoreWebView2NewWindowRequestedEventArgs e)
            {
                e.Handled = true;
                try
                {
                    Process.Start(new ProcessStartInfo(e.Uri) { UseShellExecute = true });
                }
                catch { }
            };

            // Full-bleed black layout for the app window; a browser tab keeps
            // the floating card.
            webView.Source = new Uri(url + (url.IndexOf('?') >= 0 ? "&" : "?") + "app=1");
        }

        private void OnBackendExit()
        {
            if (closing)
                return;

            if (panelUrl == null)
            {
                urlReady.TrySetException(new InvalidOperationException(
                    "The dialer backend exited during startup." + TailLog()));
                return;
            }

            closing = true;
            MessageBox.Show(this, "The dialer backend stopped." + TailLog(), "VoIP Dialer",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            Close();
        }

        private void StopBackend()
        {
            if (backend == null)
                return;

            try
            {
                if (!backend.HasExited)
                {
                    // Ask the IPC loop to quit so the dialer can unregister and
                    // close its sockets; fall back to killing the process tree.
                    if (panelUrl != null)
                    {
                        try
                        {
                            var request = (HttpWebRequest)WebRequest.Create(panelUrl + "api/command");
                            request.Method = "POST";
                            request.ContentType = "text/plain";
                            request.Timeout = 1000;
                            request.ReadWriteTimeout = 1000;
                            byte[] body = Encoding.UTF8.GetBytes("quit");
                            request.ContentLength = body.Length;
                            using (Stream stream = request.GetRequestStream())
                                stream.Write(body, 0, body.Length);
                            using (var response = (HttpWebResponse)request.GetResponse())
                            {
                                using (response.GetResponseStream()) { }
                            }
                        }
                        catch { }
                    }

                    backend.WaitForExit(2500);
                }
            }
            finally
            {
                if (!backend.HasExited)
                {
                    try
                    {
                        var psi = new ProcessStartInfo("taskkill", "/PID " + backend.Id + " /T /F");
                        psi.UseShellExecute = false;
                        psi.CreateNoWindow = true;
                        Process.Start(psi);
                    }
                    catch { }
                }

                try
                {
                    if (logFile != null)
                        logFile.Dispose();
                }
                catch { }
                logFile = null;
            }
        }

        private static readonly Regex TokenUrl =
            new Regex(@"http://127\.0\.0\.1:\d+/[0-9a-fA-F]+/");

        private void EnsureLogFile()
        {
            // A missing runtime never reaches StartBackendAsync, which is the
            // other place that opens host.log; append here so that reason is
            // on disk for the smoke test and for whoever runs the app.
            if (logFile != null)
                return;
            try
            {
                Directory.CreateDirectory(DataDir);
                logFile = new StreamWriter(Path.Combine(DataDir, "host.log"), true, Encoding.UTF8);
                logFile.AutoFlush = true;
            }
            catch
            {
                logFile = null;
            }
        }

        private void LogLine(string line)
        {
            // Never persist the panel capability. The backend prints the
            // tokenized URL once on stderr; diagnostics only need the shape.
            line = TokenUrl.Replace(line, "http://127.0.0.1:<port>/<token>/");
            lock (logLock)
            {
                backendLog.AppendLine(line);
                if (backendLog.Length > 32768)
                    backendLog.Remove(0, backendLog.Length - 24576);
                try
                {
                    if (logFile == null)
                        EnsureLogFile();
                    if (logFile != null)
                        logFile.WriteLine(line);
                }
                catch { }
            }
        }

        private string TailLog()
        {
            lock (logLock)
            {
                if (backendLog.Length == 0)
                    return "";
                string text = backendLog.ToString();
                if (text.Length > 1800)
                    text = text.Substring(text.Length - 1800);
                return "\n\nBackend log:\n" + text;
            }
        }
    }

    internal static class NativeMethods
    {
        [DllImport("dwmapi.dll")]
        internal static extern int DwmSetWindowAttribute(
            IntPtr hwnd, int attribute, ref int value, int size);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        internal static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
    }
}
