# Runs the smoke test and every tests\*_test.ahk headless, writes test-result.json,
# and exits 0 when everything passes, 1 otherwise.
# Each AutoHotkey process runs on a private desktop inside a kill-on-close Job Object, so the tray icon
# and any dialog stay off the user's screen (the method of Invoke-AhkProbe.ps1 in the
# ahk-ctx-script-debugging skill). A prelude sends #Warn warnings to stdout; each one is a failure.
$ErrorActionPreference = "Stop"

$Root       = $PSScriptRoot
$ResultPath = Join-Path $Root "test-result.json"
$TimeoutMs  = 30000

git -C $Root config core.hooksPath .githooks # activates the pre-commit Quality Gate

$Ahk = @(
    (Join-Path $env:ProgramFiles "AutoHotkey\v2\AutoHotkey64.exe"),
    (Join-Path $env:ProgramFiles "AutoHotkey\v2\AutoHotkey.exe"),
    (Join-Path $env:LocalAppData "Programs\AutoHotkey\v2\AutoHotkey64.exe"),
    (Join-Path $env:LocalAppData "Programs\AutoHotkey\v2\AutoHotkey.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $Ahk) {
    Write-Error "AutoHotkey v2 not found. Install AutoHotkey v2 first."
    exit 1
}

# Private desktop + kill-on-close Job Object (C# 5, so Windows PowerShell 5.1 compiles it too).
if (-not ('CaffeineTestSandbox' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.IO; using System.Runtime.InteropServices;
using System.Text; using System.Threading; using Microsoft.Win32.SafeHandles;

public sealed class CaffeineTestSandbox : IDisposable {
    [StructLayout(LayoutKind.Sequential)] struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError; }
    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [StructLayout(LayoutKind.Sequential)] struct JOB_BASIC { public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass, SchedulingClass; }
    [StructLayout(LayoutKind.Sequential)] struct IO_COUNTERS { public ulong a, b, c, d, e, f; }
    [StructLayout(LayoutKind.Sequential)] struct JOB_EXTENDED { public JOB_BASIC Basic; public IO_COUNTERS Io;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed; }
    delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CreatePipe(out IntPtr r, out IntPtr w, ref SECURITY_ATTRIBUTES sa, uint size);
    [DllImport("kernel32.dll")] static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint ResumeThread(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr h, out uint code);
    [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr sa, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int cls, ref JOB_EXTENDED info, int size);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateDesktopW(string name, IntPtr dev, IntPtr dm, uint flags, uint access, IntPtr sa);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr h);
    [DllImport("user32.dll")] static extern bool EnumDesktopWindows(IntPtr desk, EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);

    IntPtr hDesk, hJob, hProc; Thread outThread, errThread;
    readonly StringBuilder outBuf = new StringBuilder(), errBuf = new StringBuilder();
    public int Pid;

    public void Start(string exe, string args, string workDir) {
        string name = "caffeine-test-" + Guid.NewGuid().ToString("N").Substring(0, 8);
        hDesk = CreateDesktopW(name, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero);         // GENERIC_ALL
        if (hDesk == IntPtr.Zero) throw new InvalidOperationException("CreateDesktop failed: " + Marshal.GetLastWin32Error());
        hJob = CreateJobObjectW(IntPtr.Zero, null);
        var lim = new JOB_EXTENDED(); lim.Basic.LimitFlags = 0x2000;                                  // KILL_ON_JOB_CLOSE
        if (!SetInformationJobObject(hJob, 9, ref lim, Marshal.SizeOf(typeof(JOB_EXTENDED)))) throw new InvalidOperationException("SetInformationJobObject failed");

        var sa = new SECURITY_ATTRIBUTES(); sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)); sa.bInheritHandle = true;
        IntPtr outR, outW, errR, errW;
        if (!CreatePipe(out outR, out outW, ref sa, 0) || !CreatePipe(out errR, out errW, ref sa, 0)) throw new InvalidOperationException("CreatePipe failed");
        SetHandleInformation(outR, 1, 0); SetHandleInformation(errR, 1, 0);                           // read ends stay private

        var si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = 0x100; si.hStdOutput = outW; si.hStdError = errW; si.lpDesktop = "WinSta0\\" + name; // STARTF_USESTDHANDLES
        PROCESS_INFORMATION pi;
        var cmd = new StringBuilder("\"" + exe + "\" " + args);
        if (!CreateProcessW(null, cmd, IntPtr.Zero, IntPtr.Zero, true, 0x4 | 0x08000000, IntPtr.Zero, workDir, ref si, out pi))   // SUSPENDED | NO_WINDOW
            throw new InvalidOperationException("CreateProcess failed: " + Marshal.GetLastWin32Error());
        hProc = pi.hProcess; Pid = pi.dwProcessId;
        if (!AssignProcessToJobObject(hJob, hProc)) { TerminateProcess(hProc, 1); throw new InvalidOperationException("AssignProcessToJobObject failed: " + Marshal.GetLastWin32Error()); }
        ResumeThread(pi.hThread); CloseHandle(pi.hThread); CloseHandle(outW); CloseHandle(errW);

        outThread = new Thread(() => Pump(outR, outBuf)); outThread.IsBackground = true; outThread.Start();
        errThread = new Thread(() => Pump(errR, errBuf)); errThread.IsBackground = true; errThread.Start();
    }

    static void Pump(IntPtr h, StringBuilder buf) {
        using (var r = new StreamReader(new FileStream(new SafeFileHandle(h, true), FileAccess.Read, 4096, false), new UTF8Encoding(false))) {
            string line; while ((line = r.ReadLine()) != null) { lock (buf) buf.AppendLine(line); }
        }
    }

    public bool WaitExit(int ms) { return WaitForSingleObject(hProc, (uint)ms) == 0; }
    public int ExitCode() { uint c; GetExitCodeProcess(hProc, out c); return unchecked((int)c); }
    public void Kill() { TerminateProcess(hProc, 1); }
    public void Drain(int ms) { if (outThread != null) outThread.Join(ms); if (errThread != null) errThread.Join(ms); }
    public string Stdout() { lock (outBuf) return outBuf.ToString(); }
    public string Stderr() { lock (errBuf) return errBuf.ToString(); }

    // "class|title" of every visible window the target owns on its private desktop.
    public string[] OpenWindows() {
        var list = new List<string>(); int pid = Pid;
        EnumDesktopWindows(hDesk, (h, l) => {
            uint owner; GetWindowThreadProcessId(h, out owner);
            if (owner != (uint)pid || !IsWindowVisible(h)) return true;
            var c = new StringBuilder(128); GetClassNameW(h, c, 128);
            var t = new StringBuilder(256); GetWindowTextW(h, t, 256);
            list.Add(c + "|" + t); return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    public void Dispose() {
        if (hProc != IntPtr.Zero && WaitForSingleObject(hProc, 0) != 0) Kill();
        if (hJob != IntPtr.Zero) { CloseHandle(hJob); hJob = IntPtr.Zero; }        // kill-on-close ends any child process too
        if (hProc != IntPtr.Zero) { CloseHandle(hProc); hProc = IntPtr.Zero; }
        if (hDesk != IntPtr.Zero) { CloseDesktop(hDesk); hDesk = IntPtr.Zero; }
    }
}
'@
}

$Clock    = [Diagnostics.Stopwatch]::StartNew()
$Total    = 0
$Failures = New-Object System.Collections.ArrayList
$Syntax   = $null
$RunDir   = Join-Path ([IO.Path]::GetTempPath()) ("caffeine-tests-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $RunDir | Out-Null

function Add-Failure($suite, $test, $expected, $actual, $file, $line = $null) {
    [void]$Failures.Add([ordered]@{
        suite = $suite; test = $test; expected = $expected; actual = $actual
        file = $file; line = $line; stack = $null
    })
}

# Runs one AHK process in the sandbox; $script is the file reported when the process itself fails.
# $include, when given, is loaded before $script (the smoke test before the tray app).
function Invoke-Ahk($suite, $script, $include) {
    $prelude = Join-Path $RunDir "$suite.prelude.ahk"
    $text = "#Warn All, StdOut`r`n"
    if ($include) { $text += "#Include `"$include`"`r`n" }
    [IO.File]::WriteAllText($prelude, $text, (New-Object Text.UTF8Encoding $true))

    $sb = New-Object CaffeineTestSandbox
    try {
        $sb.Start($Ahk, "/ErrorStdOut=UTF-8 /include `"$prelude`" `"$script`"", $Root)
        $script:Total++
        if (-not $sb.WaitExit($TimeoutMs)) {
            $windows = @($sb.OpenWindows()) -join ", "
            $sb.Kill()
            $null = $sb.WaitExit(5000)
            Add-Failure $suite "(timeout)" "exit within $($TimeoutMs / 1000) s" "killed after $($TimeoutMs / 1000) s$(if ($windows) { "; open window: $windows" })" $script
            return
        }
        $sb.Drain(2000)
        $out = $sb.Stdout()
        $err = $sb.Stderr()
        $exitCode = $sb.ExitCode()
    } finally {
        $sb.Dispose()
    }

    if ($err -match '(?s)^(.+?) \((\d+)\) : ==> (.+)$') {
        if (-not $script:Syntax) {
            $script:Syntax = [ordered]@{ file = $Matches[1].Trim(); line = [int]$Matches[2]; message = ($Matches[3] -split "`r?`n")[0].Trim() }
        }
        return
    }

    # Stdout holds #Warn warnings ("path (line) : ==> Warning: ..." plus "Specifically: ...") and, last,
    # the JSON that Assert.ahk writes on exit (with no newline, so it may follow other text on its line).
    $reported = 0
    $rest = @()
    $lines = $out -split "\r?\n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(.+?) \((\d+)\) : ==> (Warning: .+)$') {
            $file = $Matches[1].Trim()
            $line = [int]$Matches[2]
            $what = $Matches[3].Trim()
            if ($i + 1 -lt $lines.Count -and $lines[$i + 1] -match '^\s+Specifically:') { $what += " " + $lines[$i + 1].Trim(); $i++ }
            $script:Total++
            Add-Failure $suite "(#Warn)" "no warning" $what $file $line
        } else {
            $rest += $lines[$i]
        }
    }
    $text = $rest -join "`n"
    $start = $text.IndexOf("{")
    if ($start -ge 0) {
        $r = $text.Substring($start) | ConvertFrom-Json
        $script:Total += $r.total - 1 # the process itself was counted above
        foreach ($f in $r.failures) { [void]$Failures.Add($f); $reported++ }
    } elseif ($exitCode -eq 0) {
        Add-Failure $suite "(no result)" "test results as JSON on stdout" "none: $($text.Trim())" $script
        return
    }
    if ($exitCode -ne 0 -and $reported -eq 0) {
        Add-Failure $suite "(process)" "exit code 0" "exit code ${exitCode}: $($err.Trim())" $script
    }
}

try {
    $Tray  = Join-Path $Root "caffeine.ahk"
    $Smoke = Join-Path $Root "tests\smoke.ahk"
    Invoke-Ahk "smoke" $Tray $Smoke

    foreach ($t in Get-ChildItem (Join-Path $Root "tests") -Filter "*_test.ahk") {
        Invoke-Ahk $t.BaseName $t.FullName $null
    }
} finally {
    Remove-Item -Recurse -Force $RunDir -ErrorAction SilentlyContinue
}

$Result = [ordered]@{
    passed      = (-not $Syntax) -and $Failures.Count -eq 0
    summary     = [ordered]@{ total = $Total; failed = $Failures.Count; durationMs = $Clock.ElapsedMilliseconds }
    syntaxError = $Syntax
    failures    = @($Failures)
}
[IO.File]::WriteAllText($ResultPath, (ConvertTo-Json $Result -Depth 5))

if ($Result.passed) {
    Write-Host "PASS: $Total tests. See $ResultPath"
    exit 0
}
Write-Host "FAIL: $($Failures.Count) of $Total failed$(if ($Syntax) { ', syntax error' }). See $ResultPath"
exit 1
