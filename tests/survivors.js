// survivors.js: which of these processes still run, for the Windows tests that end a step by force.
// Usage: node survivors.js <file>...
// Prints one line for each that is still there. An id alone isn't enough: Windows can give the id of an ended
// process to a new one within seconds. So in <file>.pids, from fake-tree.js, a line is an id, and the process
// has to have <file> on its command line. In other files a line is an id and the exact start time, in ms since
// 1970, as Windows gave it.
'use strict';
const fs = require('fs');
const { execFileSync } = require('child_process');
const script = '$ErrorActionPreference = "Stop"; Get-CimInstance Win32_Process | Where-Object CreationDate | ' +
  'ForEach-Object { "$($_.ProcessId) $(([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds()) $($_.Name) $($_.CommandLine -replace "\\s+", " ")" }';
const now = new Map(execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', script],
  { encoding: 'utf8', windowsHide: true, maxBuffer: 1 << 26 }).split(/\r?\n/).filter(Boolean)
  .map((line) => { const [pid, started] = line.split(' '); return [pid, { started: Number(started), line }]; }));
const found = new Set();
for (const file of process.argv.slice(2)) {
  const beat = /[\\/]beat-[^\\/]*\.pids$/.test(file) && file.slice(0, -'.pids'.length).replace(/\\/g, '/');
  for (const line of fs.readFileSync(file, 'utf8').split(/\r?\n/).filter(Boolean)) {
    const [pid, started] = line.trim().split(/\s+/), there = now.get(pid);
    if (!beat && !Number(started)) throw new Error(`no start time in ${file}: ${line}`);
    if (there && (beat ? `${there.line.replace(/\\/g, '/')} `.replace(/"/g, ' ').includes(`${beat} `) : there.started === Number(started))) found.add(there.line);
  }
}
for (const line of found) console.log(line.slice(0, 300));
