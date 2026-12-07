// hiddenrun.cs - ClaudeGuard 的輔助程式
//
// 以 GUI 子系統編譯（csc /target:winexe），排程器啟動時不會閃出主控台視窗。
// 必須是 C# 5 語法（Windows 內建 .NET Framework 4.x 的 csc.exe 只支援到 C# 5）。
//
// 模式：
//   run      [--wait] [--timeout 秒] [--cwd 目錄] -- <exe> [參數...]   隱藏執行
//   gate     --dir <inbox> [--timeout 秒] -- <exe> [參數...]            inbox 有項目才執行（否則幾毫秒內結束）
//   exec     --spec <spec 檔>                                           監督模式：隱藏啟動子程序、收集輸出、結束就依退避重啟
//   ctrlc    <pid> [--wait 秒]                                          對主控台程序送 Ctrl+C（優雅停止）
//   rmclose  <pid> [<pid>...]                                           用 Restart Manager 送「系統要求關閉」訊號（等同安裝程式更新時的關機請求）
//   close    <pid> [--endsession]                                       對視窗送 WM_CLOSE，或 WM_QUERYENDSESSION/WM_ENDSESSION
//   jsoncheck <檔案> [--out 結果檔] [--max-mb N]                         唯讀檢查檔案是不是完整的 JSON（串流，大檔也不吃記憶體；不修改檔案）
//   selftest                                                            自我測試（引號處理、spec 解析、inbox 過濾、JSON 檢查）
//
// 結束碼：0 成功；1 等待逾時（jsoncheck：不是合法 JSON）；2 附加主控台失敗（jsoncheck：檔案不存在）；
//        3 jsoncheck 讀不了或太大；64 參數錯；99 例外；124 執行逾時。

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace ClaudeGuard
{
    internal static class HiddenRun
    {
        private static string _selfLog;
        private static readonly object SelfLogLock = new object();

        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                _selfLog = Path.Combine(Path.Combine(GuardHome(), "logs"), "hiddenrun.log");
                if (args.Length == 0)
                {
                    Log("沒有參數");
                    return 64;
                }
                string mode = args[0].ToLowerInvariant();
                List<string> rest = new List<string>(args);
                rest.RemoveAt(0);
                switch (mode)
                {
                    case "run": return ModeRun(rest, false);
                    case "gate": return ModeGate(rest);
                    case "exec": return ModeExec(rest);
                    case "ctrlc": return ModeCtrlC(rest);
                    case "rmclose": return ModeRmClose(rest);
                    case "close": return ModeClose(rest);
                    case "jsoncheck": return ModeJsonCheck(rest);
                    case "selftest": return SelfTest();
                    default:
                        Log("未知模式: " + mode);
                        return 64;
                }
            }
            catch (Exception ex)
            {
                Log("例外: " + ex);
                return 99;
            }
        }

        // ---------------------------------------------------------------- 共用

        internal static string GuardHome()
        {
            string h = Environment.GetEnvironmentVariable("CLAUDEGUARD_HOME");
            if (!string.IsNullOrEmpty(h)) return h;
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrEmpty(local)) local = Path.GetTempPath();
            return Path.Combine(local, "ClaudeGuard");
        }

        internal static void Log(string msg)
        {
            try
            {
                lock (SelfLogLock)
                {
                    string dir = Path.GetDirectoryName(_selfLog);
                    if (!Directory.Exists(dir)) Directory.CreateDirectory(dir);
                    RotateIfLarge(_selfLog, 1);
                    File.AppendAllText(_selfLog,
                        DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [" + Process.GetCurrentProcess().Id + "] " + msg + "\r\n",
                        new UTF8Encoding(false));
                }
            }
            catch
            {
                // 記錄失敗不影響主流程
            }
        }

        internal static long Now()
        {
            return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
        }

        internal static int ParseInt(string s, int def)
        {
            int v;
            if (s != null && int.TryParse(s, out v)) return v;
            return def;
        }

        internal static void SplitAtDashDash(List<string> a, out List<string> opts, out List<string> cmd)
        {
            opts = new List<string>();
            cmd = new List<string>();
            int i = a.IndexOf("--");
            if (i < 0)
            {
                opts.AddRange(a);
                return;
            }
            opts.AddRange(a.GetRange(0, i));
            cmd.AddRange(a.GetRange(i + 1, a.Count - i - 1));
        }

        internal static string Opt(List<string> opts, string name)
        {
            int i = opts.IndexOf(name);
            if (i >= 0 && i + 1 < opts.Count) return opts[i + 1];
            return null;
        }

        internal static bool Flag(List<string> opts, string name)
        {
            return opts.Contains(name);
        }

        // Windows 命令列引號規則（CommandLineToArgvW / MSVCRT）。
        internal static string QuoteArg(string arg)
        {
            if (arg == null) arg = "";
            if (arg.Length > 0 && arg.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0) return arg;
            StringBuilder sb = new StringBuilder();
            sb.Append('"');
            int i = 0;
            while (true)
            {
                int backslashes = 0;
                while (i < arg.Length && arg[i] == '\\')
                {
                    i++;
                    backslashes++;
                }
                if (i >= arg.Length)
                {
                    sb.Append('\\', backslashes * 2);
                    break;
                }
                if (arg[i] == '"')
                {
                    sb.Append('\\', backslashes * 2 + 1);
                    sb.Append('"');
                }
                else
                {
                    sb.Append('\\', backslashes);
                    sb.Append(arg[i]);
                }
                i++;
            }
            sb.Append('"');
            return sb.ToString();
        }

        internal static string JoinArgs(IList<string> args)
        {
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < args.Count; i++)
            {
                if (i > 0) sb.Append(' ');
                sb.Append(QuoteArg(args[i]));
            }
            return sb.ToString();
        }

        internal static ProcessStartInfo MakePsi(string exe, IList<string> args)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            string ext = (Path.GetExtension(exe) ?? "").ToLowerInvariant();
            if (ext == ".cmd" || ext == ".bat")
            {
                // npm 的 claude.cmd 之類：交給 cmd.exe，整串用 /s 外層引號包住
                psi.FileName = Path.Combine(Environment.SystemDirectory, "cmd.exe");
                psi.Arguments = "/d /s /c \"" + QuoteArg(exe) + (args.Count > 0 ? " " + JoinArgs(args) : "") + "\"";
            }
            else
            {
                psi.FileName = exe;
                psi.Arguments = JoinArgs(args);
            }
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            return psi;
        }

        internal static void RotateIfLarge(string path, int maxMb)
        {
            try
            {
                if (string.IsNullOrEmpty(path) || !File.Exists(path)) return;
                long max = Math.Max(1, maxMb) * 1024L * 1024L;
                if (new FileInfo(path).Length <= max) return;
                RotateNow(path);
            }
            catch
            {
            }
        }

        internal static void RotateNow(string path)
        {
            try
            {
                string old = path + ".1";
                if (File.Exists(old)) File.Delete(old);
                if (File.Exists(path)) File.Move(path, old);
            }
            catch
            {
            }
        }

        internal static void KillTree(int pid)
        {
            try
            {
                ProcessStartInfo psi = MakePsi(Path.Combine(Environment.SystemDirectory, "taskkill.exe"),
                    new List<string> { "/PID", pid.ToString(), "/T", "/F" });
                Process p = Process.Start(psi);
                if (p != null) p.WaitForExit(15000);
            }
            catch (Exception ex)
            {
                Log("taskkill 失敗 pid=" + pid + ": " + ex.Message);
            }
        }

        internal static bool IsAlive(int pid)
        {
            try
            {
                Process p = Process.GetProcessById(pid);
                return !p.HasExited;
            }
            catch
            {
                return false;
            }
        }

        internal static bool WaitExit(int pid, int seconds)
        {
            DateTime until = DateTime.UtcNow.AddSeconds(seconds);
            while (DateTime.UtcNow < until)
            {
                if (!IsAlive(pid)) return true;
                Thread.Sleep(500);
            }
            return !IsAlive(pid);
        }

        // ---------------------------------------------------------------- run / gate

        private static int ModeRun(List<string> a, bool forceWait)
        {
            List<string> opts, cmd;
            SplitAtDashDash(a, out opts, out cmd);
            if (cmd.Count == 0)
            {
                Log("run: 缺少要執行的指令");
                return 64;
            }
            bool wait = forceWait || Flag(opts, "--wait");
            int timeout = ParseInt(Opt(opts, "--timeout"), 0);
            ProcessStartInfo psi = MakePsi(cmd[0], cmd.GetRange(1, cmd.Count - 1));
            string cwd = Opt(opts, "--cwd");
            if (!string.IsNullOrEmpty(cwd)) psi.WorkingDirectory = cwd;
            Process p = Process.Start(psi);
            if (p == null) return 99;
            if (!wait) return 0;
            if (timeout > 0)
            {
                if (!p.WaitForExit(timeout * 1000))
                {
                    Log("run: 逾時，結束 pid=" + p.Id);
                    KillTree(p.Id);
                    return 124;
                }
            }
            else
            {
                p.WaitForExit();
            }
            return p.ExitCode;
        }

        private static int ModeGate(List<string> a)
        {
            List<string> opts, cmd;
            SplitAtDashDash(a, out opts, out cmd);
            string dir = Opt(opts, "--dir");
            if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return 0;
            if (!HasCommandEntries(dir)) return 0;
            List<string> runArgs = new List<string> { "--wait", "--timeout", (Opt(opts, "--timeout") ?? "1800"), "--" };
            runArgs.AddRange(cmd);
            return ModeRun(runArgs, true);
        }

        internal static bool HasCommandEntries(string dir)
        {
            try
            {
                foreach (string e in Directory.EnumerateFileSystemEntries(dir))
                {
                    if (!IsIgnoredEntry(e)) return true;
                }
            }
            catch (Exception ex)
            {
                Log("gate: 列舉失敗 " + ex.Message);
            }
            return false;
        }

        // 與 guard.ps1 的 Test-IgnoredInboxEntry 規則一致
        internal static bool IsIgnoredEntry(string path)
        {
            string name = Path.GetFileName(path);
            if (string.IsNullOrEmpty(name)) return true;
            if (name.StartsWith(".") || name.StartsWith("~")) return true;
            string lower = name.ToLowerInvariant();
            if (lower == "desktop.ini" || lower == "thumbs.db" || lower == ".ds_store") return true;
            if (lower.EndsWith(".tmp") || lower.EndsWith(".partial") || lower.EndsWith(".crdownload") || lower.EndsWith(".download")) return true;
            try
            {
                FileAttributes at = File.GetAttributes(path);
                if ((at & (FileAttributes.Hidden | FileAttributes.System)) != 0) return true;
            }
            catch
            {
            }
            return false;
        }

        // ---------------------------------------------------------------- exec（監督）

        internal sealed class Spec
        {
            public string Exe;
            public string Cwd;
            public string LogPath;
            public string StopFile;
            public string RunFile;
            public string KickFile;
            public bool Restart;
            public bool Console;            // true：用 conhost --headless 給子程序真正的主控台（不收集輸出）
            public string Stdin = "close";  // close：stdin 立刻 EOF；keep：保持開啟但不寫入
            public int MaxLogMb = 5;
            public List<int> Backoff = new List<int> { 5, 15, 60, 300 };
            public List<string> Args = new List<string>();
            public List<string> Unset = new List<string>();
            public List<string> Rotate = new List<string>();
            public List<KeyValuePair<string, string>> Env = new List<KeyValuePair<string, string>>();

            public static Spec Parse(string text)
            {
                Spec s = new Spec();
                bool backoffSet = false;
                foreach (string raw in text.Split('\n'))
                {
                    string line = raw.TrimEnd('\r');
                    if (line.Length == 0 || line.TrimStart().StartsWith("#")) continue;
                    int eq = line.IndexOf('=');
                    if (eq <= 0) continue;
                    string key = line.Substring(0, eq).Trim().ToLowerInvariant();
                    string val = line.Substring(eq + 1);
                    switch (key)
                    {
                        case "exe": s.Exe = val.Trim(); break;
                        case "cwd": s.Cwd = val.Trim(); break;
                        case "log": s.LogPath = val.Trim(); break;
                        case "stopfile": s.StopFile = val.Trim(); break;
                        case "runfile": s.RunFile = val.Trim(); break;
                        case "kickfile": s.KickFile = val.Trim(); break;
                        case "restart": s.Restart = val.Trim() == "1" || val.Trim().ToLowerInvariant() == "true"; break;
                        case "console": s.Console = val.Trim() == "1" || val.Trim().ToLowerInvariant() == "true"; break;
                        case "stdin": s.Stdin = val.Trim().ToLowerInvariant() == "keep" ? "keep" : "close"; break;
                        case "maxlogmb": s.MaxLogMb = ParseInt(val.Trim(), 5); break;
                        case "backoff":
                            if (!backoffSet)
                            {
                                s.Backoff.Clear();
                                backoffSet = true;
                            }
                            foreach (string part in val.Split(','))
                            {
                                int b = ParseInt(part.Trim(), -1);
                                if (b >= 0) s.Backoff.Add(b);
                            }
                            break;
                        case "arg": s.Args.Add(val); break;
                        case "unset": s.Unset.Add(val.Trim()); break;
                        case "rotate": s.Rotate.Add(val.Trim()); break;
                        case "env":
                            int e2 = val.IndexOf('=');
                            if (e2 > 0) s.Env.Add(new KeyValuePair<string, string>(val.Substring(0, e2).Trim(), val.Substring(e2 + 1)));
                            break;
                    }
                }
                if (s.Backoff.Count == 0) s.Backoff.Add(30);
                return s;
            }

            public static Spec Load(string path)
            {
                return Parse(File.ReadAllText(path, Encoding.UTF8));
            }
        }

        internal sealed class LineLog
        {
            private static readonly Regex Ansi = new Regex(@"\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07\x1B]*(\x07|\x1B\\)|\x1B[@-Z\\-_]|\r", RegexOptions.Compiled);
            private readonly object _lock = new object();
            private readonly string _path;
            private readonly long _max;
            private StreamWriter _w;

            public LineLog(string path, int maxMb)
            {
                _path = path;
                _max = Math.Max(1, maxMb) * 1024L * 1024L;
                Open();
            }

            private void Open()
            {
                if (string.IsNullOrEmpty(_path)) return;
                try
                {
                    string dir = Path.GetDirectoryName(_path);
                    if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                    RotateIfLarge(_path, (int)(_max / 1024 / 1024));
                    FileStream fs = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
                    _w = new StreamWriter(fs, new UTF8Encoding(false));
                    _w.AutoFlush = true;
                }
                catch (Exception ex)
                {
                    Log("無法開啟輸出記錄 " + _path + ": " + ex.Message);
                    _w = null;
                }
            }

            public static string Clean(string line)
            {
                return Ansi.Replace(line ?? "", "");
            }

            public void Write(string line)
            {
                lock (_lock)
                {
                    if (_w == null) return;
                    try
                    {
                        _w.WriteLine(DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + Clean(line));
                        if (_w.BaseStream.Length > _max)
                        {
                            _w.Dispose();
                            _w = null;
                            RotateNow(_path);
                            Open();
                        }
                    }
                    catch
                    {
                    }
                }
            }

            public void Close()
            {
                lock (_lock)
                {
                    if (_w != null)
                    {
                        try
                        {
                            _w.Dispose();
                        }
                        catch
                        {
                        }
                        _w = null;
                    }
                }
            }
        }

        private static int ModeExec(List<string> a)
        {
            string specPath = Opt(a, "--spec");
            if (string.IsNullOrEmpty(specPath))
            {
                Log("exec: 缺少 --spec");
                return 64;
            }
            IntPtr job = CreateKillOnCloseJob();
            int backoffIdx = -1;
            int restarts = 0;
            int lastExit = int.MinValue;
            long lastExitAt = 0;
            while (true)
            {
                Spec spec;
                try
                {
                    spec = Spec.Load(specPath);
                }
                catch (Exception ex)
                {
                    Log("exec: 讀取 spec 失敗 " + specPath + ": " + ex.Message);
                    Thread.Sleep(60000);
                    continue;
                }
                if (!string.IsNullOrEmpty(spec.StopFile) && File.Exists(spec.StopFile))
                {
                    WriteRun(spec, "stopped", 0, 0, restarts, lastExit, lastExitAt, 0);
                    return 0;
                }
                foreach (string r in spec.Rotate) RotateIfLarge(r, spec.MaxLogMb);
                LineLog logw = new LineLog(spec.LogPath, spec.MaxLogMb);
                Process child = null;
                long startedAt = Now();
                try
                {
                    child = StartChild(spec, logw);
                }
                catch (Exception ex)
                {
                    logw.Write("=== [exit] 啟動失敗: " + ex.Message + " ===");
                }
                bool stopping = false;
                if (child != null)
                {
                    if (job != IntPtr.Zero)
                    {
                        try
                        {
                            AssignProcessToJobObject(job, child.Handle);
                        }
                        catch
                        {
                        }
                    }
                    logw.Write("=== [start] 已啟動 pid=" + child.Id + " exe=" + spec.Exe + " ===");
                    WriteRun(spec, "running", child.Id, startedAt, restarts, lastExit, lastExitAt, 0);
                    while (!child.WaitForExit(1000))
                    {
                        if (!stopping && !string.IsNullOrEmpty(spec.StopFile) && File.Exists(spec.StopFile))
                        {
                            stopping = true;
                            logw.Write("=== 收到停止要求，送 Ctrl+C ===");
                            GracefulStop(child.Id, logw);
                        }
                    }
                    child.WaitForExit();
                    try
                    {
                        lastExit = child.ExitCode;
                    }
                    catch
                    {
                        lastExit = -1;
                    }
                    lastExitAt = Now();
                    long ran = lastExitAt - startedAt;
                    logw.Write("=== [exit] 已結束 code=" + lastExit + " 執行 " + ran + " 秒 ===");
                    if (stopping || !spec.Restart)
                    {
                        WriteRun(spec, "stopped", 0, startedAt, restarts, lastExit, lastExitAt, 0);
                        logw.Close();
                        return stopping ? 0 : lastExit;
                    }
                    backoffIdx = ran >= 600 ? 0 : Math.Min(backoffIdx + 1, spec.Backoff.Count - 1);
                }
                else
                {
                    backoffIdx = Math.Min(backoffIdx + 1, spec.Backoff.Count - 1);
                    if (!spec.Restart)
                    {
                        logw.Close();
                        return 99;
                    }
                }
                restarts++;
                int wait = spec.Backoff[Math.Max(0, backoffIdx)];
                WriteRun(spec, "backoff", 0, startedAt, restarts, lastExit, lastExitAt, Now() + wait);
                logw.Write("=== " + wait + " 秒後重啟 ===");
                logw.Close();
                if (SleepUnlessStopOrKick(spec, wait))
                {
                    WriteRun(spec, "stopped", 0, startedAt, restarts, lastExit, lastExitAt, 0);
                    return 0;
                }
            }
        }

        // 回傳 true 表示收到停止要求
        private static bool SleepUnlessStopOrKick(Spec spec, int seconds)
        {
            for (int i = 0; i < seconds; i++)
            {
                if (!string.IsNullOrEmpty(spec.StopFile) && File.Exists(spec.StopFile)) return true;
                if (!string.IsNullOrEmpty(spec.KickFile) && File.Exists(spec.KickFile))
                {
                    try
                    {
                        File.Delete(spec.KickFile);
                    }
                    catch
                    {
                    }
                    return false;
                }
                Thread.Sleep(1000);
            }
            return false;
        }

        // 主控台模式：conhost --headless 讓子程序有真正的主控台（isatty 為真），但沒有視窗
        internal static ProcessStartInfo MakeConsolePsi(string exe, IList<string> args)
        {
            ProcessStartInfo inner = MakePsi(exe, args);
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = Path.Combine(Environment.SystemDirectory, "conhost.exe");
            psi.Arguments = "--headless " + QuoteArg(inner.FileName) + (inner.Arguments.Length > 0 ? " " + inner.Arguments : "");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            return psi;
        }

        private static Process StartChild(Spec spec, LineLog logw)
        {
            if (string.IsNullOrEmpty(spec.Exe)) throw new InvalidOperationException("spec 缺少 exe");
            ProcessStartInfo psi = spec.Console ? MakeConsolePsi(spec.Exe, spec.Args) : MakePsi(spec.Exe, spec.Args);
            if (!string.IsNullOrEmpty(spec.Cwd))
            {
                if (!Directory.Exists(spec.Cwd)) Directory.CreateDirectory(spec.Cwd);
                psi.WorkingDirectory = spec.Cwd;
            }
            if (!spec.Console)
            {
                psi.RedirectStandardInput = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.StandardOutputEncoding = new UTF8Encoding(false);
                psi.StandardErrorEncoding = new UTF8Encoding(false);
            }
            foreach (string u in spec.Unset)
            {
                if (psi.EnvironmentVariables.ContainsKey(u)) psi.EnvironmentVariables.Remove(u);
            }
            foreach (KeyValuePair<string, string> kv in spec.Env) psi.EnvironmentVariables[kv.Key] = kv.Value;
            Process p = new Process();
            p.StartInfo = psi;
            if (!spec.Console)
            {
                p.OutputDataReceived += delegate (object s, DataReceivedEventArgs e) { if (e.Data != null) logw.Write(e.Data); };
                p.ErrorDataReceived += delegate (object s, DataReceivedEventArgs e) { if (e.Data != null) logw.Write("[err] " + e.Data); };
            }
            p.Start();
            if (spec.Console)
            {
                logw.Write("=== 主控台模式（conhost --headless）：輸出不收集，請看 debug log ===");
                return p;
            }
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            if (spec.Stdin != "keep")
            {
                try
                {
                    p.StandardInput.Close();   // stdin 立刻 EOF（等同 /dev/null）：互動提問不會卡住
                }
                catch
                {
                }
            }
            // keep：保留寫入端不關閉（Process 物件持有），子程序讀 stdin 只會等待、不會收到 EOF
            return p;
        }

        private static void GracefulStop(int pid, LineLog logw)
        {
            try
            {
                string self = Process.GetCurrentProcess().MainModule.FileName;
                ProcessStartInfo psi = MakePsi(self, new List<string> { "ctrlc", pid.ToString(), "--wait", "20" });
                Process h = Process.Start(psi);
                if (h != null) h.WaitForExit(25000);
            }
            catch (Exception ex)
            {
                logw.Write("=== Ctrl+C 失敗: " + ex.Message + " ===");
            }
            if (IsAlive(pid))
            {
                logw.Write("=== Ctrl+C 後仍在執行，強制結束 ===");
                KillTree(pid);
            }
        }

        private static void WriteRun(Spec spec, string state, int pid, long started, int restarts, int lastExit, long lastExitAt, long next)
        {
            if (string.IsNullOrEmpty(spec.RunFile)) return;
            try
            {
                StringBuilder sb = new StringBuilder();
                sb.Append("state=").Append(state).Append("\r\n");
                sb.Append("pid=").Append(pid).Append("\r\n");
                sb.Append("started=").Append(started).Append("\r\n");
                sb.Append("restarts=").Append(restarts).Append("\r\n");
                sb.Append("lastexit=").Append(lastExit == int.MinValue ? "" : lastExit.ToString()).Append("\r\n");
                sb.Append("lastexitat=").Append(lastExitAt).Append("\r\n");
                sb.Append("next=").Append(next).Append("\r\n");
                sb.Append("supervisor=").Append(Process.GetCurrentProcess().Id).Append("\r\n");
                sb.Append("updated=").Append(Now()).Append("\r\n");
                string tmp = spec.RunFile + ".tmp";
                File.WriteAllText(tmp, sb.ToString(), new UTF8Encoding(false));
                if (File.Exists(spec.RunFile))
                {
                    // Replace 為原子替換，讀取端不會看到檔案暫時消失
                    try
                    {
                        File.Replace(tmp, spec.RunFile, null);
                    }
                    catch
                    {
                        File.Delete(spec.RunFile);
                        File.Move(tmp, spec.RunFile);
                    }
                }
                else
                {
                    File.Move(tmp, spec.RunFile);
                }
            }
            catch (Exception ex)
            {
                Log("寫 runfile 失敗: " + ex.Message);
            }
        }

        // ---------------------------------------------------------------- ctrlc / rmclose / close

        private static int ModeCtrlC(List<string> a)
        {
            if (a.Count == 0) return 64;
            int pid = ParseInt(a[0], -1);
            if (pid <= 0) return 64;
            int wait = ParseInt(Opt(a, "--wait"), 0);
            if (!IsAlive(pid)) return 0;
            FreeConsole();
            // 目標本身沒有主控台時（例如主控台模式下的 conhost），改附加到它的子程序的主控台
            List<int> targets = new List<int> { pid };
            targets.AddRange(ChildPids(pid));
            int attached = 0;
            foreach (int t in targets)
            {
                if (AttachConsole((uint)t))
                {
                    attached = t;
                    break;
                }
            }
            if (attached == 0)
            {
                Log("ctrlc: AttachConsole 失敗 pid=" + pid + " err=" + Marshal.GetLastWin32Error());
                return 2;
            }
            bool ok;
            try
            {
                SetConsoleCtrlHandler(IntPtr.Zero, true);   // 自己忽略 Ctrl+C
                ok = GenerateConsoleCtrlEvent(0 /* CTRL_C_EVENT */, 0);
                Thread.Sleep(300);
            }
            finally
            {
                FreeConsole();
                SetConsoleCtrlHandler(IntPtr.Zero, false);
            }
            if (!ok) Log("ctrlc: GenerateConsoleCtrlEvent 失敗 err=" + Marshal.GetLastWin32Error());
            else if (attached != pid) Log("ctrlc: 經由子程序 " + attached + " 的主控台送出");
            if (wait > 0) return WaitExit(pid, wait) ? 0 : 1;
            return ok ? 0 : 3;
        }

        // 直接子程序（Toolhelp 快照）；排除建立時間早於父程序者（PID 重用）
        internal static List<int> ChildPids(int parent)
        {
            List<int> res = new List<int>();
            IntPtr snap = IntPtr.Zero;
            try
            {
                snap = CreateToolhelp32Snapshot(0x2 /* TH32CS_SNAPPROCESS */, 0);
                if (snap == IntPtr.Zero || snap == new IntPtr(-1)) return res;
                long parentCreated;
                bool haveParent = TryGetCreationTime(parent, out parentCreated);
                PROCESSENTRY32 pe = new PROCESSENTRY32();
                pe.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
                if (Process32First(snap, ref pe))
                {
                    do
                    {
                        int id = (int)pe.th32ProcessID;
                        if ((int)pe.th32ParentProcessID == parent && id != 0 && id != parent)
                        {
                            long created;
                            if (haveParent && TryGetCreationTime(id, out created) && created < parentCreated) continue;
                            res.Add(id);
                        }
                    }
                    while (Process32Next(snap, ref pe));
                }
            }
            catch (Exception ex)
            {
                Log("列舉子程序失敗: " + ex.Message);
            }
            finally
            {
                if (snap != IntPtr.Zero && snap != new IntPtr(-1)) CloseHandle(snap);
            }
            return res;
        }

        private static int ModeRmClose(List<string> a)
        {
            List<int> pids = new List<int>();
            foreach (string s in a)
            {
                int p = ParseInt(s, -1);
                if (p > 0 && IsAlive(p)) pids.Add(p);
            }
            if (pids.Count == 0) return 0;
            uint handle;
            StringBuilder key = new StringBuilder(64);
            int r = RmStartSession(out handle, 0, key);
            if (r != 0)
            {
                Log("rmclose: RmStartSession=" + r);
                return 10;
            }
            try
            {
                List<RM_UNIQUE_PROCESS> list = new List<RM_UNIQUE_PROCESS>();
                foreach (int pid in pids)
                {
                    long created;
                    if (!TryGetCreationTime(pid, out created)) continue;
                    RM_UNIQUE_PROCESS up = new RM_UNIQUE_PROCESS();
                    up.dwProcessId = pid;
                    up.ProcessStartTime.dwLowDateTime = (int)(created & 0xFFFFFFFF);
                    up.ProcessStartTime.dwHighDateTime = (int)(created >> 32);
                    list.Add(up);
                }
                if (list.Count == 0) return 0;
                r = RmRegisterResources(handle, 0, null, (uint)list.Count, list.ToArray(), 0, null);
                if (r != 0)
                {
                    Log("rmclose: RmRegisterResources=" + r);
                    return 11;
                }
                r = RmShutdown(handle, 0 /* 不強制 */, IntPtr.Zero);
                Log("rmclose: RmShutdown=" + r + " pids=" + string.Join(",", pids.ConvertAll<string>(delegate (int x) { return x.ToString(); }).ToArray()));
                return r == 0 ? 0 : 12;
            }
            finally
            {
                RmEndSession(handle);
            }
        }

        private static bool TryGetCreationTime(int pid, out long created)
        {
            created = 0;
            IntPtr h = OpenProcess(0x1000 /* PROCESS_QUERY_LIMITED_INFORMATION */, false, (uint)pid);
            if (h == IntPtr.Zero) return false;
            try
            {
                long exit, kernel, user;
                return GetProcessTimes(h, out created, out exit, out kernel, out user);
            }
            finally
            {
                CloseHandle(h);
            }
        }

        private static int ModeClose(List<string> a)
        {
            if (a.Count == 0) return 64;
            int pid = ParseInt(a[0], -1);
            if (pid <= 0) return 64;
            bool endSession = Flag(a, "--endsession");
            List<IntPtr> wins = new List<IntPtr>();
            EnumWindows(delegate (IntPtr hwnd, IntPtr lp)
            {
                uint wp;
                GetWindowThreadProcessId(hwnd, out wp);
                if (wp == (uint)pid && GetWindow(hwnd, 4 /* GW_OWNER */) == IntPtr.Zero) wins.Add(hwnd);
                return true;
            }, IntPtr.Zero);
            int sent = 0;
            foreach (IntPtr w in wins)
            {
                IntPtr res;
                if (endSession)
                {
                    // ENDSESSION_CLOSEAPP(1)：「有檔案需要更新，請關閉」
                    SendMessageTimeout(w, 0x0011 /* WM_QUERYENDSESSION */, IntPtr.Zero, new IntPtr(1), 0x0002 /* SMTO_ABORTIFHUNG */, 5000, out res);
                    SendMessageTimeout(w, 0x0016 /* WM_ENDSESSION */, new IntPtr(1), new IntPtr(1), 0x0002, 5000, out res);
                }
                else
                {
                    PostMessage(w, 0x0010 /* WM_CLOSE */, IntPtr.Zero, IntPtr.Zero);
                }
                sent++;
            }
            Log("close: pid=" + pid + " 視窗數=" + sent + (endSession ? " (endsession)" : ""));
            return sent > 0 ? 0 : 1;
        }

        // ---------------------------------------------------------------- 工作物件：監督程式結束時子程序一併結束（避免同目錄重複伺服器）

        private static IntPtr CreateKillOnCloseJob()
        {
            try
            {
                IntPtr job = CreateJobObject(IntPtr.Zero, null);
                if (job == IntPtr.Zero) return IntPtr.Zero;
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                info.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
                int len = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
                IntPtr ptr = Marshal.AllocHGlobal(len);
                try
                {
                    Marshal.StructureToPtr(info, ptr, false);
                    if (!SetInformationJobObject(job, 9 /* JobObjectExtendedLimitInformation */, ptr, (uint)len))
                    {
                        Log("SetInformationJobObject 失敗 err=" + Marshal.GetLastWin32Error());
                    }
                }
                finally
                {
                    Marshal.FreeHGlobal(ptr);
                }
                return job;
            }
            catch (Exception ex)
            {
                Log("建立工作物件失敗: " + ex.Message);
                return IntPtr.Zero;
            }
        }

        // ---------------------------------------------------------------- 自我測試（可在 mono 上跑）

        internal static List<string> SplitArgs(string cmd)
        {
            List<string> res = new List<string>();
            StringBuilder cur = new StringBuilder();
            bool inQ = false, any = false;
            int i = 0;
            while (i < cmd.Length)
            {
                char c = cmd[i];
                if (c == '\\')
                {
                    int n = 0;
                    while (i < cmd.Length && cmd[i] == '\\')
                    {
                        n++;
                        i++;
                    }
                    if (i < cmd.Length && cmd[i] == '"')
                    {
                        cur.Append('\\', n / 2);
                        if (n % 2 == 1)
                        {
                            cur.Append('"');
                            i++;
                        }
                    }
                    else
                    {
                        cur.Append('\\', n);
                    }
                    any = true;
                    continue;
                }
                if (c == '"')
                {
                    if (inQ && i + 1 < cmd.Length && cmd[i + 1] == '"')
                    {
                        cur.Append('"');
                        i += 2;
                        any = true;
                        continue;
                    }
                    inQ = !inQ;
                    any = true;
                    i++;
                    continue;
                }
                if (!inQ && (c == ' ' || c == '\t'))
                {
                    if (any)
                    {
                        res.Add(cur.ToString());
                        cur.Length = 0;
                        any = false;
                    }
                    i++;
                    continue;
                }
                cur.Append(c);
                any = true;
                i++;
            }
            if (any) res.Add(cur.ToString());
            return res;
        }

        // ---------------------------------------------------------------- jsoncheck（唯讀的 JSON 完整性檢查）

        private static int ModeJsonCheck(List<string> a)
        {
            string path = null;
            string outPath = null;
            int maxMb = 256;
            for (int i = 0; i < a.Count; i++)
            {
                if (a[i] == "--out" && i + 1 < a.Count) outPath = a[++i];
                else if (a[i] == "--max-mb" && i + 1 < a.Count) maxMb = ParseInt(a[++i], 256);
                else if (path == null) path = a[i];
            }
            if (path == null)
            {
                Log("jsoncheck: 缺少檔案路徑");
                return 64;
            }
            string msg;
            int code = JsonCheckFile(path, maxMb, out msg);
            if (outPath != null)
            {
                try
                {
                    File.WriteAllText(outPath, msg, new UTF8Encoding(false));
                }
                catch
                {
                    // 結果檔寫不出去時，仍以結束碼回報
                }
            }
            return code;
        }

        // 0 合法；1 不合法（msg 以 "unexpected end" 開頭代表檔案被截斷）；2 不存在；3 讀不了或太大
        internal static int JsonCheckFile(string path, int maxMb, out string msg)
        {
            msg = "";
            FileStream fs = null;
            try
            {
                if (!File.Exists(path))
                {
                    msg = "missing";
                    return 2;
                }
                fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 65536);
                if (fs.Length == 0)
                {
                    msg = "unexpected end of file: the file is empty (0 bytes)";
                    return 1;
                }
                if (fs.Length > (long)maxMb * 1024 * 1024)
                {
                    msg = "too big: " + (fs.Length / 1048576) + " MB";
                    return 3;
                }
                long size = fs.Length;
                using (StreamReader sr = new StreamReader(fs, new UTF8Encoding(false, false), true, 65536))
                {
                    JsonChecker jc = new JsonChecker(sr);
                    string err = jc.Check();
                    if (err != null)
                    {
                        msg = err;
                        return 1;
                    }
                    msg = "ok root=" + jc.RootType + " keys=" + jc.RootKeys + " bytes=" + size;
                    return 0;
                }
            }
            catch (IOException ex)
            {
                msg = "unreadable: " + ex.Message;
                return 3;
            }
            catch (UnauthorizedAccessException ex)
            {
                msg = "unreadable: " + ex.Message;
                return 3;
            }
            finally
            {
                if (fs != null) fs.Dispose();
            }
        }

        // 嚴格的 JSON（RFC 8259）驗證器：不接受註解、尾端逗號、單引號、字串內的控制字元
        internal sealed class JsonChecker
        {
            private const int MaxDepth = 400;
            private readonly TextReader _r;
            private int _c;
            private long _line = 1;
            private long _col = 1;
            private int _depth;
            internal string RootType = "";
            internal long RootKeys;

            private sealed class JsonErr : Exception
            {
                internal JsonErr(string m) : base(m)
                {
                }
            }

            internal JsonChecker(TextReader r)
            {
                _r = r;
            }

            internal string Check()
            {
                try
                {
                    _c = _r.Read();
                    SkipWs();
                    if (_c < 0) throw Eof("a value");
                    if (_c == '{') RootType = "object";
                    else if (_c == '[') RootType = "array";
                    else RootType = "value";
                    ParseValue();
                    SkipWs();
                    if (_c >= 0) throw Fail("unexpected content after the end of the JSON value");
                    return null;
                }
                catch (JsonErr e)
                {
                    return e.Message;
                }
            }

            private void Next()
            {
                if (_c == '\n')
                {
                    _line++;
                    _col = 1;
                }
                else
                {
                    _col++;
                }
                _c = _r.Read();
            }

            private static string Printable(int c)
            {
                if (c < 0x20 || c == 0x7F) return "\\u" + c.ToString("x4");
                return ((char)c).ToString();
            }

            private JsonErr Fail(string what)
            {
                return new JsonErr("line " + _line + " col " + _col + ": " + what + (_c >= 0 ? " (found '" + Printable(_c) + "')" : ""));
            }

            private JsonErr Eof(string expected)
            {
                return new JsonErr("unexpected end of file at line " + _line + " col " + _col + ": expected " + expected);
            }

            private void SkipWs()
            {
                while (_c == ' ' || _c == '\t' || _c == '\n' || _c == '\r') Next();
            }

            private static bool IsHex(int c)
            {
                return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
            }

            private void ParseValue()
            {
                if (_c < 0) throw Eof("a value");
                switch (_c)
                {
                    case '{':
                        ParseObject();
                        return;
                    case '[':
                        ParseArray();
                        return;
                    case '"':
                        ParseString();
                        return;
                    case 't':
                        Literal("true");
                        return;
                    case 'f':
                        Literal("false");
                        return;
                    case 'n':
                        Literal("null");
                        return;
                    default:
                        if (_c == '-' || (_c >= '0' && _c <= '9'))
                        {
                            ParseNumber();
                            return;
                        }
                        throw Fail("unexpected character");
                }
            }

            private void ParseObject()
            {
                if (++_depth > MaxDepth) throw Fail("nesting is too deep");
                bool root = (_depth == 1);
                Next();
                SkipWs();
                if (_c == '}')
                {
                    Next();
                    _depth--;
                    return;
                }
                while (true)
                {
                    SkipWs();
                    if (_c < 0) throw Eof("an object key");
                    if (_c != '"') throw Fail("expected a string key");
                    ParseString();
                    SkipWs();
                    if (_c < 0) throw Eof("':'");
                    if (_c != ':') throw Fail("expected ':'");
                    Next();
                    SkipWs();
                    ParseValue();
                    if (root) RootKeys++;
                    SkipWs();
                    if (_c < 0) throw Eof("',' or '}'");
                    if (_c == ',')
                    {
                        Next();
                        continue;
                    }
                    if (_c == '}')
                    {
                        Next();
                        _depth--;
                        return;
                    }
                    throw Fail("expected ',' or '}'");
                }
            }

            private void ParseArray()
            {
                if (++_depth > MaxDepth) throw Fail("nesting is too deep");
                Next();
                SkipWs();
                if (_c == ']')
                {
                    Next();
                    _depth--;
                    return;
                }
                while (true)
                {
                    SkipWs();
                    ParseValue();
                    SkipWs();
                    if (_c < 0) throw Eof("',' or ']'");
                    if (_c == ',')
                    {
                        Next();
                        continue;
                    }
                    if (_c == ']')
                    {
                        Next();
                        _depth--;
                        return;
                    }
                    throw Fail("expected ',' or ']'");
                }
            }

            private void ParseString()
            {
                Next();
                while (true)
                {
                    if (_c < 0) throw Eof("the end of a string");
                    if (_c == '"')
                    {
                        Next();
                        return;
                    }
                    if (_c < 0x20) throw Fail("control character inside a string");
                    if (_c == '\\')
                    {
                        Next();
                        if (_c < 0) throw Eof("an escape sequence");
                        switch (_c)
                        {
                            case '"':
                            case '\\':
                            case '/':
                            case 'b':
                            case 'f':
                            case 'n':
                            case 'r':
                            case 't':
                                Next();
                                break;
                            case 'u':
                                Next();
                                for (int i = 0; i < 4; i++)
                                {
                                    if (_c < 0) throw Eof("a unicode escape");
                                    if (!IsHex(_c)) throw Fail("bad \\u escape");
                                    Next();
                                }
                                break;
                            default:
                                throw Fail("bad escape sequence");
                        }
                        continue;
                    }
                    Next();
                }
            }

            private void ParseNumber()
            {
                if (_c == '-') Next();
                if (_c == '0')
                {
                    Next();
                }
                else if (_c >= '1' && _c <= '9')
                {
                    while (_c >= '0' && _c <= '9') Next();
                }
                else
                {
                    throw (_c < 0 ? Eof("a digit") : Fail("bad number"));
                }
                if (_c == '.')
                {
                    Next();
                    if (!(_c >= '0' && _c <= '9')) throw (_c < 0 ? Eof("a digit") : Fail("bad number"));
                    while (_c >= '0' && _c <= '9') Next();
                }
                if (_c == 'e' || _c == 'E')
                {
                    Next();
                    if (_c == '+' || _c == '-') Next();
                    if (!(_c >= '0' && _c <= '9')) throw (_c < 0 ? Eof("a digit") : Fail("bad number"));
                    while (_c >= '0' && _c <= '9') Next();
                }
            }

            private void Literal(string word)
            {
                for (int i = 0; i < word.Length; i++)
                {
                    if (_c < 0) throw Eof(word);
                    if (_c != word[i]) throw Fail("bad literal");
                    Next();
                }
            }
        }

        private static int SelfTest()
        {
            int fail = 0;
            string[][] cases = new string[][]
            {
                new string[] { "plain" },
                new string[] { "with space", "C:\\Program Files\\x\\" },
                new string[] { "", "a\"b", "back\\\\slash\\", "\\\\server\\share\\" },
                new string[] { "--name", "DESKTOP-ABC main", "--debug-file", "C:\\Users\\me\\AppData\\Local\\ClaudeGuard\\rc\\main.debug.log" },
                new string[] { "中文 路徑", "[ClaudeGuard 連線測試 abc] 請把 abc 寫入 C:\\x\\y.pong" },
                new string[] { "tab\there", "quote\"", "\"", "\\\"" }
            };
            foreach (string[] c in cases)
            {
                string joined = JoinArgs(new List<string>(c));
                List<string> back = SplitArgs(joined);
                bool ok = back.Count == c.Length;
                for (int i = 0; ok && i < c.Length; i++) ok = back[i] == c[i];
                if (!ok)
                {
                    fail++;
                    Console.WriteLine("FAIL quote: " + joined);
                }
            }
            Spec s = Spec.Parse("# c\r\nexe=C:\\a\\claude.exe\r\ncwd=D:\\w\r\nrestart=1\r\nbackoff=1, 2,3\r\narg=remote-control\r\narg=--name\r\narg=DESK main\r\nunset=ANTHROPIC_API_KEY\r\nenv=NO_COLOR=1\r\nenv=A=b=c\r\nmaxlogmb=7\r\n");
            if (s.Exe != "C:\\a\\claude.exe" || s.Cwd != "D:\\w" || !s.Restart || s.Backoff.Count != 3 || s.Backoff[2] != 3
                || s.Args.Count != 3 || s.Args[2] != "DESK main" || s.Unset[0] != "ANTHROPIC_API_KEY" || s.Env.Count != 2
                || s.Env[1].Key != "A" || s.Env[1].Value != "b=c" || s.MaxLogMb != 7 || s.Console || s.Stdin != "close")
            {
                fail++;
                Console.WriteLine("FAIL spec");
            }
            Spec s2 = Spec.Parse("exe=x\nstdin=KEEP\nconsole=1\n");
            if (!s2.Console || s2.Stdin != "keep")
            {
                fail++;
                Console.WriteLine("FAIL spec stdin/console");
            }
            ProcessStartInfo cpsi = MakeConsolePsi("C:\\Users\\me\\.local\\bin\\claude.exe", new List<string> { "remote-control", "--name", "PC main" });
            List<string> cargs = SplitArgs(cpsi.Arguments);
            if (cargs.Count != 5 || cargs[0] != "--headless" || cargs[1] != "C:\\Users\\me\\.local\\bin\\claude.exe" || cargs[4] != "PC main"
                || !cpsi.FileName.EndsWith("conhost.exe"))
            {
                fail++;
                Console.WriteLine("FAIL console psi: " + cpsi.FileName + " " + cpsi.Arguments);
            }
            string[] ignored = { ".hidden", "~$tmp.docx", "desktop.ini", "Thumbs.db", "x.tmp", "y.partial" };
            foreach (string n in ignored)
            {
                if (!IsIgnoredEntry(Path.Combine(Path.GetTempPath(), n)))
                {
                    fail++;
                    Console.WriteLine("FAIL ignore " + n);
                }
            }
            string[] kept = { "restart", "restart.txt", "newproj-demo", "pause@tok" };
            foreach (string n in kept)
            {
                if (IsIgnoredEntry(Path.Combine(Path.GetTempPath(), n)))
                {
                    fail++;
                    Console.WriteLine("FAIL keep " + n);
                }
            }
            if (LineLog.Clean("\x1B[32mgreen\x1B[0m done\r") != "green done")
            {
                fail++;
                Console.WriteLine("FAIL ansi");
            }
            string[] jsonOk =
            {
                "{}", "[]", " {\"a\": 1 } ", "{\"a\":[1,2.5,-3e+2,{\"b\":null,\"c\":true,\"d\":false}],\"e\":\"x\\u00e9\\n\\\"q\\\"\"}",
                "{\"k\":\"中文\"}", "{\"a\":0,\"b\":-0.5E-3}", "[[[]]]", "\"s\"", "12"
            };
            foreach (string j in jsonOk)
            {
                JsonChecker jc = new JsonChecker(new StringReader(j));
                string err = jc.Check();
                if (err != null)
                {
                    fail++;
                    Console.WriteLine("FAIL json valid: " + j + " -> " + err);
                }
            }
            JsonChecker rk = new JsonChecker(new StringReader("{\"a\":{\"x\":1,\"y\":2},\"b\":[{\"z\":1}],\"c\":3}"));
            if (rk.Check() != null || rk.RootType != "object" || rk.RootKeys != 3)
            {
                fail++;
                Console.WriteLine("FAIL json root keys: " + rk.RootKeys);
            }
            // 不合法；第二欄 true 代表應被判成「檔案被截斷」
            object[][] jsonBad =
            {
                new object[] { "", true }, new object[] { "{", true }, new object[] { "{\"a\":1", true }, new object[] { "[1,2", true },
                new object[] { "{\"a\":\"x", true }, new object[] { "{\"a\":", true }, new object[] { "{\"a\":1,", true }, new object[] { "{\"a\":tru", true },
                new object[] { "{\"a\":1,}", false }, new object[] { "{\"a\":}", false }, new object[] { "[1,]", false }, new object[] { "{'a':1}", false },
                new object[] { "{\"a\":01}", false }, new object[] { "{\"a\":1}{}", false }, new object[] { "{\"a\":\"x\ny\"}", false },
                new object[] { "{\"a\":1} // c", false }, new object[] { "{\"a\" 1}", false }, new object[] { "{\"a\":\"\\q\"}", false },
                new object[] { "{\"a\":1}\0\0\0", false }, new object[] { "nul", true }
            };
            foreach (object[] b in jsonBad)
            {
                string text = (string)b[0];
                bool truncated = (bool)b[1];
                JsonChecker jc = new JsonChecker(new StringReader(text));
                string err = (text.Length == 0) ? "unexpected end of file" : jc.Check();
                bool gotTruncated = err != null && err.StartsWith("unexpected end");
                if (err == null || gotTruncated != truncated)
                {
                    fail++;
                    Console.WriteLine("FAIL json invalid: [" + text.Replace("\0", "\\0").Replace("\n", "\\n") + "] -> " + (err ?? "(accepted)"));
                }
            }
            string tmpJson = Path.Combine(Path.GetTempPath(), "hiddenrun-selftest-" + Process.GetCurrentProcess().Id + ".json");
            try
            {
                File.WriteAllText(tmpJson, "{\"a\":1,\"b\":{\"c\":[1,2,3]}}", new UTF8Encoding(true));
                string m1;
                int c1 = JsonCheckFile(tmpJson, 8, out m1);
                if (c1 != 0 || !m1.StartsWith("ok root=object keys=2")) { fail++; Console.WriteLine("FAIL jsoncheck file ok: " + c1 + " " + m1); }
                File.WriteAllText(tmpJson, "{\"a\":1,\"b\":{\"c\":[1,2,", new UTF8Encoding(false));
                int c2 = JsonCheckFile(tmpJson, 8, out m1);
                if (c2 != 1 || !m1.StartsWith("unexpected end")) { fail++; Console.WriteLine("FAIL jsoncheck file truncated: " + c2 + " " + m1); }
                File.WriteAllText(tmpJson, "", new UTF8Encoding(false));
                int c3 = JsonCheckFile(tmpJson, 8, out m1);
                if (c3 != 1) { fail++; Console.WriteLine("FAIL jsoncheck empty: " + c3); }
                File.Delete(tmpJson);
                int c4 = JsonCheckFile(tmpJson, 8, out m1);
                if (c4 != 2) { fail++; Console.WriteLine("FAIL jsoncheck missing: " + c4); }
            }
            catch (Exception ex)
            {
                fail++;
                Console.WriteLine("FAIL jsoncheck file: " + ex.Message);
            }
            finally
            {
                try
                {
                    if (File.Exists(tmpJson)) File.Delete(tmpJson);
                }
                catch
                {
                    // 暫存檔刪不掉不影響結果
                }
            }
            Console.WriteLine(fail == 0 ? "selftest OK" : ("selftest FAILED: " + fail));
            return fail == 0 ? 0 : 1;
        }

        // ---------------------------------------------------------------- P/Invoke

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct PROCESSENTRY32
        {
            public uint dwSize;
            public uint cntUsage;
            public uint th32ProcessID;
            public IntPtr th32DefaultHeapID;
            public uint th32ModuleID;
            public uint cntThreads;
            public uint th32ParentProcessID;
            public int pcPriClassBase;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExeFile;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct RM_UNIQUE_PROCESS
        {
            public int dwProcessId;
            public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
        {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IO_COUNTERS
        {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AttachConsole(uint dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FreeConsole();

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetConsoleCtrlHandler(IntPtr handlerRoutine, bool add);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GenerateConsoleCtrlEvent(uint dwCtrlEvent, uint dwProcessGroupId);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, uint cbInfoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr h);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessTimes(IntPtr hProcess, out long creation, out long exit, out long kernel, out long user);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "Process32FirstW")]
        private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "Process32NextW")]
        private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);

        [DllImport("user32.dll")]
        private static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);

        [DllImport("user32.dll")]
        private static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, StringBuilder strSessionKey);

        [DllImport("rstrtmgr.dll")]
        private static extern int RmEndSession(uint pSessionHandle);

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames, uint nApplications,
            [In] RM_UNIQUE_PROCESS[] rgApplications, uint nServices, string[] rgsServiceNames);

        [DllImport("rstrtmgr.dll")]
        private static extern int RmShutdown(uint pSessionHandle, uint lActionFlags, IntPtr fnStatus);
    }
}
