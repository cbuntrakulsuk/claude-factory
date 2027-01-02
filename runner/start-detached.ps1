# start-detached.ps1: start a process that outlives the program that asked for it, on Windows.
# Used by the runner, scheduler and shutdown guard through common.js.
#
# Usage: start-detached.ps1 -CommandLine <command line> -Note <file> [-ModulePath <value>] [-Policy <value>]
#
# A terminal app can keep everything started in a window in a job object, and end the whole job when the
# window closes, detached processes included. So the process is started outside the caller's job. Where
# the job doesn't allow that, it is started inside. It gets this process's environment (never passed as
# text) and a console without a window.
#   stdout  one line: "started <process id>", or "failed: <reason>" (and it exits 1)
# Before the process does anything, -Note gets "outside", or "inside" if it is still in some job. (Asking
# later doesn't work: Node puts itself in a job of its own once it starts a program.)
# -ModulePath and -Policy are the caller's PSModulePath and PSExecutionPolicyPreference, which PowerShell
# changes for itself.
param([string]$CommandLine, [string]$Note, [string]$ModulePath, [string]$Policy)
$ErrorActionPreference = 'Stop'
try {
  $api = Add-Type -PassThru -Namespace Factory -Name Detached -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] struct StartupInfo {
  public int size; public IntPtr reserved, desktop, title; public int x, y, width, height, columns, rows, fill, flags;
  public short show, reserved2; public IntPtr reserved3, stdin, stdout, stderr; }
[StructLayout(LayoutKind.Sequential)] struct ProcessInfo { public IntPtr process, thread; public int id, threadId; }
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcess(
  string app, System.Text.StringBuilder command, IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags,
  IntPtr environment, string folder, ref StartupInfo startup, out ProcessInfo info);
[DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool inside);
[DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
[DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr process, uint code);
public static int Start(string command, string note) {
  StartupInfo startup = new StartupInfo(); startup.size = Marshal.SizeOf(startup); ProcessInfo info;
  uint flags = 0x08000004, outsideJob = 0x01000000; // CREATE_NO_WINDOW and CREATE_SUSPENDED, CREATE_BREAKAWAY_FROM_JOB
  if (!CreateProcess(null, new System.Text.StringBuilder(command), IntPtr.Zero, IntPtr.Zero, false, flags | outsideJob, IntPtr.Zero, null, ref startup, out info) &&
      !CreateProcess(null, new System.Text.StringBuilder(command), IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, null, ref startup, out info))
    throw new Exception("CreateProcess failed: Windows error " + Marshal.GetLastWin32Error());
  try {
    bool inside;
    if (!IsProcessInJob(info.process, IntPtr.Zero, out inside)) throw new Exception("IsProcessInJob failed: Windows error " + Marshal.GetLastWin32Error());
    System.IO.File.WriteAllText(note, inside ? "inside" : "outside");
    if (ResumeThread(info.thread) == 0xFFFFFFFF) throw new Exception("ResumeThread failed: Windows error " + Marshal.GetLastWin32Error());
  } catch { TerminateProcess(info.process, 1); throw; }
  finally { CloseHandle(info.thread); CloseHandle(info.process); }
  return info.id;
}
'@
  $api = $api | Where-Object { $_.Name -eq 'Detached' }
  $env:PSModulePath = $ModulePath
  $env:PSExecutionPolicyPreference = $Policy
  $line = "started $($api::Start($CommandLine, $Note))"
} catch {
  [Console]::Out.WriteLine("failed: $($_.Exception.GetBaseException().Message)")
  exit 1
}
[Console]::Out.WriteLine($line)
