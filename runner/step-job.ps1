# step-job.ps1: run a factory step's worker or suite inside a Windows job object, so that it ends
# together with everything it starts. run-step.sh starts this on Windows; nothing else should.
#
# Usage: step-job.ps1 -Bash <bash.exe> -Script <file>
# It joins the job itself and then starts the script, so the script and all it starts are in the job
# from their first moment. Windows ends whatever is in the job when this process ends, however it ends.
#   stdout  one line: "ready" once it is in the job, or "failed: <reason>" (and it exits 1)
#   stdin   a byte: start the script. Closed: end everything. The runner holds the other end, so it
#           closes by itself when the runner is gone.
# Exits with the script's exit code. What the script left running then keeps running.
param([string]$Bash, [string]$Script)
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
} catch {
  [Console]::Out.WriteLine("failed: $($_.Exception.GetBaseException().Message)")
  exit 1
}
[Console]::Out.WriteLine('ready')

$runner = [Console]::OpenStandardInput()
$byte = New-Object byte[] 1
if ($runner.Read($byte, 0, 1) -eq 0) { exit 1 }
$start = New-Object Diagnostics.ProcessStartInfo $Bash, "`"$Script`""
$start.UseShellExecute = $false
# Its own stdin: a Git Bash program hangs at startup when it shares the pipe being read here.
$start.RedirectStandardInput = $true
$child = [Diagnostics.Process]::Start($start)
$child.StandardInput.Close()
$closed = $runner.ReadAsync($byte, 0, 1)
while (-not $child.WaitForExit(100)) { if ($closed.IsCompleted) { exit 1 } }
$api::EndWithUs($job, $false)
exit $child.ExitCode
