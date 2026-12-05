using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace NetBoostPro
{
    static class Program
    {
        private const string EXPECTED_VERSION = "2.0.0";

        [STAThread]
        static void Main(string[] args)
        {
            string appDir = AppDomain.CurrentDomain.BaseDirectory;
            string scriptPath = Path.Combine(appDir, @"scripts\desktop-agent.ps1");
            string distPath = Path.Combine(appDir, @"dist\index.html");
            string installDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "NetBoostPro");
            string versionStampFile = Path.Combine(installDir, "version.txt");

            // Self-contained deployment / auto-upgrade if running outside dev repo or version changed
            if (!File.Exists(scriptPath) || !File.Exists(distPath))
            {
                string installedVer = File.Exists(versionStampFile) ? File.ReadAllText(versionStampFile).Trim() : "";
                scriptPath = Path.Combine(installDir, @"scripts\desktop-agent.ps1");
                distPath = Path.Combine(installDir, @"dist\index.html");

                if (!File.Exists(scriptPath) || !File.Exists(distPath) || installedVer != EXPECTED_VERSION)
                {
                    ExtractEmbeddedPayload(installDir);
                    try { File.WriteAllText(versionStampFile, EXPECTED_VERSION); } catch { }
                }
                appDir = installDir;
            }

            // Choose target port: prefer 48123 if already running v2.0.0 Admin or free;
            // otherwise shut down legacy agent or failover cleanly to 48125..48135.
            bool amIAdmin = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
            int targetPort = 48123;
            string runningSpecs = FetchSpecsJson(48123);

            if (!string.IsNullOrEmpty(runningSpecs))
            {
                bool runningIsCurrent = runningSpecs.Contains(EXPECTED_VERSION);
                bool runningIsAdmin = runningSpecs.Contains("\"isAdmin\":true") || runningSpecs.Contains("\"isAdmin\": true");
                if (!runningIsCurrent || (amIAdmin && !runningIsAdmin))
                {
                    ShutdownOldAgent(48123);
                    Thread.Sleep(500);
                }
            }

            // Verify whether 48123 is free or already running the right v2.0.0 Admin agent
            string afterCheck = FetchSpecsJson(48123);
            if (!string.IsNullOrEmpty(afterCheck))
            {
                bool okVersion = afterCheck.Contains(EXPECTED_VERSION);
                bool okAdmin = !amIAdmin || afterCheck.Contains("\"isAdmin\":true") || afterCheck.Contains("\"isAdmin\": true");
                if (!okVersion || !okAdmin)
                {
                    // Legacy listener refused to exit; pick first available port in 48125..48135
                    for (int candidate = 48125; candidate <= 48135; candidate++)
                    {
                        string cSpecs = FetchSpecsJson(candidate);
                        if (string.IsNullOrEmpty(cSpecs))
                        {
                            targetPort = candidate;
                            break;
                        }
                        if (cSpecs.Contains(EXPECTED_VERSION) && (!amIAdmin || cSpecs.Contains("\"isAdmin\":true") || cSpecs.Contains("\"isAdmin\": true")))
                        {
                            targetPort = candidate;
                            break;
                        }
                    }
                }
            }

            // 1. Start elevated backend agent on targetPort if not already running cleanly
            if (!IsBackendRunning(targetPort))
            {
                if (File.Exists(scriptPath))
                {
                    ProcessStartInfo psi = new ProcessStartInfo
                    {
                        FileName = "powershell.exe",
                        Arguments = string.Format("-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File \"{0}\" -Port {1}", scriptPath, targetPort),
                        WorkingDirectory = appDir,
                        CreateNoWindow = true,
                        UseShellExecute = false
                    };
                    try { Process.Start(psi); } catch { }
                }
            }

            // Wait up to 8 seconds for backend listener
            for (int i = 0; i < 40; i++)
            {
                if (IsBackendRunning(targetPort)) break;
                Thread.Sleep(200);
            }

            // 2. Launch Dedicated Desktop Window via Edge App Mode
            string edgePath = @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe";
            if (!File.Exists(edgePath))
            {
                edgePath = @"C:\Program Files\Microsoft\Edge\Application\msedge.exe";
            }

            string targetUrl = string.Format("http://127.0.0.1:{0}/", targetPort);
            string userProfile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NetBoostPro", "WindowProfile");

            if (File.Exists(edgePath))
            {
                ProcessStartInfo edgePsi = new ProcessStartInfo
                {
                    FileName = edgePath,
                    Arguments = string.Format("--app=\"{0}\" --user-data-dir=\"{1}\" --window-size=1280,840 --app-id=\"com.netboostpro.app\"", targetUrl, userProfile),
                    UseShellExecute = true
                };
                try { Process.Start(edgePsi); } catch { Process.Start(targetUrl); }
            }
            else
            {
                Process.Start(targetUrl);
            }
        }

        static void ExtractEmbeddedPayload(string targetDirectory)
        {
            try
            {
                if (!Directory.Exists(targetDirectory)) Directory.CreateDirectory(targetDirectory);
                Assembly asm = Assembly.GetExecutingAssembly();
                using (Stream stream = asm.GetManifestResourceStream("Payload"))
                {
                    if (stream != null)
                    {
                        using (ZipArchive archive = new ZipArchive(stream))
                        {
                            foreach (ZipArchiveEntry entry in archive.Entries)
                            {
                                string fullPath = Path.Combine(targetDirectory, entry.FullName);
                                if (string.IsNullOrEmpty(entry.Name))
                                {
                                    Directory.CreateDirectory(fullPath);
                                }
                                else
                                {
                                    string dir = Path.GetDirectoryName(fullPath);
                                    if (!Directory.Exists(dir)) Directory.CreateDirectory(dir);
                                    entry.ExtractToFile(fullPath, true);
                                }
                            }
                        }
                    }
                }
            }
            catch { }
        }

        static string FetchSpecsJson(int port)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(string.Format("http://127.0.0.1:{0}/api/get_system_specs", port));
                req.Method = "POST";
                req.Timeout = 800;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (StreamReader sr = new StreamReader(resp.GetResponseStream()))
                {
                    return sr.ReadToEnd();
                }
            }
            catch
            {
                return null;
            }
        }

        static void ShutdownOldAgent(int port)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(string.Format("http://127.0.0.1:{0}/api/shutdown", port));
                req.Method = "POST";
                req.Timeout = 600;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse()) { }
            }
            catch { }

            Thread.Sleep(300);

            // If a legacy v1.0 agent ignored /api/shutdown, terminate its powershell process cleanly
            if (IsBackendRunning(port))
            {
                try
                {
                    string psCmd = "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | Where-Object { $_.ProcessId -ne $PID -and ($_.CommandLine -like '*desktop-agent*' -or $_.CommandLine -like '*48123*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }";
                    string b64 = Convert.ToBase64String(Encoding.Unicode.GetBytes(psCmd));
                    ProcessStartInfo killPsi = new ProcessStartInfo
                    {
                        FileName = "powershell.exe",
                        Arguments = string.Format("-NoProfile -WindowStyle Hidden -EncodedCommand {0}", b64),
                        CreateNoWindow = true,
                        UseShellExecute = false
                    };
                    Process p = Process.Start(killPsi);
                    if (p != null) p.WaitForExit(4000);
                    Thread.Sleep(400);
                }
                catch { }
            }
        }

        static bool IsBackendRunning(int port)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(string.Format("http://127.0.0.1:{0}/api/get_system_specs", port));
                req.Method = "POST";
                req.Timeout = 800;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                    return resp.StatusCode == HttpStatusCode.OK;
                }
            }
            catch
            {
                return false;
            }
        }
    }
}
