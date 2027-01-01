# windows-check.ps1: what the ticket runner's tests need to ask Windows.
#   -Windows <process id>   prints "<n> checked, <m> with a window" for that process and all below it
#   -Job <yes|no> -Run <command line> -Until <file>
#       runs the command in a job that ends with this script, as a terminal window can, and leaves once the
#       file exists. yes/no: whether a process may be started outside the job.
param([int]$Windows, [string]$Job, [string]$Run, [string]$Until)
$ErrorActionPreference = 'Stop'
$api = Add-Type -PassThru -Namespace Factory -Name Check -MemberDefinition @'
[DllImport("kernel32.dll")] static extern IntPtr CreateJobObject(IntPtr security, string name);
[DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int kind, byte[] info, int size);
[DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
[DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
[DllImport("kernel32.dll")] static extern bool FreeConsole();
[DllImport("kernel32.dll")] static extern bool AttachConsole(int process);
[DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
public static bool Join(bool mayLeave) {
  IntPtr job = CreateJobObject(IntPtr.Zero, null);
  byte[] info = new byte[IntPtr.Size == 8 ? 144 : 112];
  info[17] = (byte)(mayLeave ? 0x28 : 0x20); // KILL_ON_JOB_CLOSE, and BREAKAWAY_OK
  return SetInformationJobObject(job, 9, info, info.Length) && AssignProcessToJobObject(job, GetCurrentProcess());
}
public static bool ConsoleVisible(int process) {
  FreeConsole();
  bool visible = AttachConsole(process) && IsWindowVisible(GetConsoleWindow());
  FreeConsole();
  return visible;
}
'@
if ($Windows) {
  $all = Get-CimInstance Win32_Process
  $ids = @($Windows)
  for ($i = 0; $i -lt $ids.Count; $i++) { $ids += @($all | Where-Object { $_.ParentProcessId -eq $ids[$i] } | ForEach-Object { [int]$_.ProcessId }) }
  $out = [Console]::Out
  $seen = @($ids | Where-Object {
    $p = Get-Process -Id $_ -ErrorAction SilentlyContinue
    ($p -and $p.MainWindowHandle -ne 0) -or $api::ConsoleVisible($_) })
  $out.WriteLine("$($ids.Count) checked, $($seen.Count) with a window")
} else {
  if (-not $api::Join($Job -eq 'yes')) { 'no job'; exit 1 }
  $start = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', "/d /s /c `"$Run`""
  $start.UseShellExecute = $false
  [Diagnostics.Process]::Start($start).WaitForExit()
  for ($i = 0; $i -lt 600 -and -not (Test-Path -LiteralPath $Until); $i++) { Start-Sleep -Milliseconds 200 }
}
