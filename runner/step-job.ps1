# step-job.ps1: run a factory step's worker or suite inside a Windows job object, so that it ends
# together with everything it starts. run-step.sh starts this on Windows; nothing else should.
#
# Usage: step-job.ps1 -Bash <bash.exe> -Script <file> -Runner <Windows process id of run-step.sh>
# It joins the job itself and then starts the script, so the script and all it starts are in the job
# from their first moment. Windows ends whatever is in the job when this process ends, however it ends.
#   stdout  one line: "ready" once it is in the job, or "failed: <reason>" (and it exits 1)
#   stdin   a byte: start the script. Closed: end everything.
# It also ends everything when the runner is gone. The runner only sends that byte after "ready", when
# its process is already open here, so its id can't have become another program's. (Its end of stdin
# closing isn't enough: a runner killed just as it starts a command leaves a copy of itself, stuck,
# that can hold it open.)
# Exits with the script's exit code. What the script left running then keeps running
# (after a failure: once the runner has been seen to go on for 2 s).
param([string]$Bash, [string]$Script, [int]$Runner)
$ErrorActionPreference = 'Stop'
try {
  $api = Add-Type -PassThru -Namespace Factory -Name Job -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr security, string name);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int kind, byte[] info, int size);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
[DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
static void Check(bool ok, string call) {
  if (!ok) throw new Exception(call + " failed: Windows error " + Marshal.GetLastWin32Error());
}
// Whether what is in the job ends when this process does (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).
public static void EndWithUs(IntPtr job, bool yes) {
  byte[] info = new byte[IntPtr.Size == 8 ? 144 : 112]; // JOBOBJECT_EXTENDED_LIMIT_INFORMATION, kind 9
  if (yes) info[17] = 0x20; // 0x2000 in LimitFlags, at byte 16
  Check(SetInformationJobObject(job, 9, info, info.Length), "SetInformationJobObject");
}
public static IntPtr Join() {
  IntPtr job = CreateJobObject(IntPtr.Zero, null);
  Check(job != IntPtr.Zero, "CreateJobObject");
  EndWithUs(job, true);
  Check(AssignProcessToJobObject(job, GetCurrentProcess()), "AssignProcessToJobObject");
  return job;
}
'@
  $job = $api::Join()
  $runnerProcess = [Diagnostics.Process]::GetProcessById($Runner)
  $null = $runnerProcess.Handle
} catch {
  [Console]::Out.WriteLine("failed: $($_.Exception.GetBaseException().Message)")
  exit 1
}
[Console]::Out.WriteLine('ready')

$stdin = [Console]::OpenStandardInput()
$byte = New-Object byte[] 1
if ($stdin.Read($byte, 0, 1) -eq 0) { exit 1 }
$start = New-Object Diagnostics.ProcessStartInfo $Bash, "`"$Script`""
$start.UseShellExecute = $false
# Its own stdin: a Git Bash program hangs at startup when it shares the pipe being read here.
$start.RedirectStandardInput = $true
$child = [Diagnostics.Process]::Start($start)
$child.StandardInput.Close()
$closed = $stdin.ReadAsync($byte, 0, 1)
while (-not $child.WaitForExit(100)) { if ($closed.IsCompleted -or $runnerProcess.HasExited) { exit 1 } }
# A failed script may be the first to go of a tree that is being killed (taskkill /T), with this process
# and the runner next. Only when the runner is still there after a while has the script ended by itself.
if ($child.ExitCode -ne 0 -and ($closed.Wait(2000) -or $runnerProcess.HasExited)) { exit 1 }
$api::EndWithUs($job, $false)
exit $child.ExitCode
