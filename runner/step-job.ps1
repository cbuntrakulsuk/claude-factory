# step-job.ps1: hold a factory step's child in a Windows job object, so that it and everything it
# starts can be ended together, however deep and whatever has exited in between. run-step.sh starts
# this for each worker and suite on Windows, before the child does any work.
#
# Usage: step-job.ps1 -Child <Windows pid> -Runner <Windows pid of run-step.sh> -Control <path prefix>
#   <Control>.ready   made here once the child is in the job
#   <Control>.stop    made by run-step.sh: end the job; removed here when that is done
#   <Control>.done    made by run-step.sh: the child finished; let go of the job without ending anything
# If the runner exits without either, the job is ended.
# Exits 1, with no .ready, when the job can't be set up.
param([int]$Child, [int]$Runner, [string]$Control)
$ErrorActionPreference = 'Stop'
try {
  # Handles, so a process id that is reused later can't be mistaken for these.
  $childProcess = [Diagnostics.Process]::GetProcessById($Child)
  $childHandle = $childProcess.Handle
  $runnerProcess = $null
  try { $runnerProcess = [Diagnostics.Process]::GetProcessById($Runner); $null = $runnerProcess.Handle } catch { }
  $api = Add-Type -PassThru -Namespace Factory -Name Job -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr CreateJobObject(IntPtr security, string name);
[DllImport("kernel32.dll")] public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
[DllImport("kernel32.dll")] public static extern bool TerminateJobObject(IntPtr job, uint exitCode);
'@
  $job = $api::CreateJobObject([IntPtr]::Zero, $null)
  if ($job -eq [IntPtr]::Zero -or -not $api::AssignProcessToJobObject($job, $childHandle)) { exit 1 }
  [IO.File]::WriteAllText("$Control.ready", '')
} catch { exit 1 }

while ($true) {
  $runnerGone = $null -eq $runnerProcess -or $runnerProcess.HasExited # before .done, which it makes first
  if ([IO.File]::Exists("$Control.done")) { break }
  if ($runnerGone -or [IO.File]::Exists("$Control.stop")) { $null = $api::TerminateJobObject($job, 1); break }
  Start-Sleep -Milliseconds 100
}
Remove-Item -Force -ErrorAction SilentlyContinue "$Control.ready", "$Control.done", "$Control.stop"
exit 0
