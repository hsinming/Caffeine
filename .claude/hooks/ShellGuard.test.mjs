// ShellGuard.mjs on real past commands. Run: node --test .claude\hooks\ShellGuard.test.mjs
// A public repo copies this file: file and repo names in the commands are neutral stand-ins.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { decide } from './ShellGuard.mjs';
const rule = (tool, command) => decide(tool, command)?.permissionDecisionReason?.match(/^ShellGuard ([\w-]+)/)?.[1] ?? null;

test('denies the commands that broke before', () => {
  // 2026-12-02: wrote a literal "\r\n" into a .ahk file.
  assert.equal(rule('Bash', `for f in tools/Probe.ahk; do powershell -NoProfile -Command "\\$p='$f'; \\$t=[IO.File]::ReadAllText(\\$p); \\$n=[regex]::Replace(\\$t, '(\\}\\r\\n)\\r\\n', '\\$1\\r\\n'); [IO.File]::WriteAllText(\\$p, \\$n)"; done`), 'nested-powershell');
  // 2026-12-01: sed -i turned CRLF .ahk files into LF.
  assert.equal(rule('Bash', `sed -i 's/old/new/' App/main.ahk`), 'sed-in-place');
  // 2026-12-02 handoff -c: a .Replace() with a backtick newline stripped every newline from AGENTS.md.
  assert.equal(rule('PowerShell', '$t = [IO.File]::ReadAllText($p); [IO.File]::WriteAllText($p, $t.Replace("x`n", "y"))'), 'shell-replace-write');
  assert.equal(rule('PowerShell', '(Get-Content a.md -Raw) -replace "a", "b" | Set-Content a.md'), 'shell-replace-write');
  // 2026-12-02 handoff -e: git took the piped message as a pathspec.
  assert.equal(rule('PowerShell', "@'\nFix x\n'@ | git commit -F -"), 'git-message-pipe');
  // 2026-12-02: "options '-m' and '-F' cannot be used together".
  assert.equal(rule('Bash', 'git commit -q -am x -F "$TEMP/msg2.txt"'), 'git-message-pipe');
  // 2026-12-06: #Warn dialogs opened on the user's desktop, and hung /Validate processes had to be killed.
  assert.equal(rule('PowerShell', `& 'C:\\Program Files\\AutoHotkey\\v2\\AutoHotkey64.exe' /ErrorStdOut /Validate main.ahk 2>&1 | Out-String; "exit=$LASTEXITCODE"`), 'raw-ahk-interpreter');
  assert.equal(rule('PowerShell', `$ahk='C:\\Program Files\\AutoHotkey\\v2\\AutoHotkey64.exe'; $files = git ls-files -- '*.ahk' | Where-Object { $_ -notmatch '^Lib/' }; foreach($f in $files){ $o = & $ahk /ErrorStdOut /Validate $f 2>&1 | Out-String }`), 'raw-ahk-interpreter');
  assert.equal(rule('Bash', `MSYS_NO_PATHCONV=1 timeout 15 "C:\\Program Files\\AutoHotkey\\v2\\AutoHotkey64.exe" tools/Tool.ahk`), 'raw-ahk-interpreter');
  // 2026-12-22: junctions left in the scratchpad; the logoff of 2026-12-26 emptied the repos they pointed to.
  assert.equal(rule('PowerShell', 'foreach ($k in $map.Keys) { if (-not (Test-Path "$root\\$k")) { New-Item -ItemType Junction -Path "$root\\$k" -Target "$pp\\$($map[$k])" | Out-Null } }'), 'directory-link');
  assert.equal(rule('PowerShell', "New-Item -Path link -Target ..\\repo -ItemType 'SymbolicLink'"), 'directory-link');
  assert.equal(rule('PowerShell', 'ni -Path link `\n  -Type:Junction `\n  -Target ..\\repo'), 'directory-link');
  assert.equal(rule('PowerShell', 'cmd /c mklink /J "$env:TEMP\\repo" ..\\repo'), 'directory-link');
  assert.equal(rule('Bash', 'cmd //c mklink //D link target'), 'directory-link');
});

test('passes the supported ways', () => {
  for (const [tool, c] of [
    ['Bash', 'pwsh -NoProfile -File tools/Edit-Literal.ps1 -Path App/a.ahk -Spec "$TEMP/s.txt"'],
    ['Bash', 'powershell -NoProfile -File test/run-tests.ps1 -Filter test_Example.ahk 2>&1 | tail -6'],
    ['Bash', 'git commit -q -F "$TEMP/m1.txt" && git log --oneline -1'],
    ['Bash', 'sed -n 1,40p App/Reader.ahk'],
    ['PowerShell', '$text = [IO.File]::ReadAllText($path); ([regex]::Matches($text, "`r`n")).Count'],
    ['PowerShell', 'git log --oneline -5 -i --grep="Replace("'],
    ['PowerShell', '& .\\.claude\\skills\\ahk-ctx-script-debugging\\scripts\\Invoke-AhkProbe.ps1 -Script main.ahk -Mode Validate'],
    ['PowerShell', '.\\run-tests.ps1 -Pattern test_Example 2>&1 | Select-Object -Last 4'],
    ['PowerShell', '$p = Get-CimInstance Win32_Process -Filter "Name LIKE \'AutoHotkey%\'"; (Get-Command AutoHotkey64.exe).Source'],
    ['PowerShell', 'New-Item -ItemType Directory -Force $root | Out-Null; Get-ChildItem $root | Where-Object LinkType -eq Junction'],
    ['PowerShell', "Select-String -Path *.md -Pattern 'mklink|ItemType Junction'"],
    ['Bash', 'grep -rn mklink /d/work/repo'],
  ]) assert.equal(decide(tool, c), null, c);
});

test('an exception with a reason asks the user', () => {
  const d = decide('Bash', `powershell -NoProfile -Command "Get-Date" # shell-guard: allow one-off date check, no file written`);
  assert.equal(d.permissionDecision, 'ask');
  assert.match(d.permissionDecisionReason, /one-off date check/);
  // 2026-12-06: the raw-ahk-interpreter rule denied a documented screen capture, which must run on the user's desktop.
  const capture = decide('PowerShell', `AutoHotkey64.exe /ErrorStdOut tools\\Capture.ahk "state"  # shell-guard: allow screen capture on the user's desktop`);
  assert.equal(capture.permissionDecision, 'ask');
});

// A public repo copies these files byte for byte (home-repo tools\Check-ForkSync.ps1).
test('the hook and its test hold no machine path', () => {
  for (const f of ['ShellGuard.mjs', 'ShellGuard.test.mjs']) {
    const text = fs.readFileSync(new URL(f, import.meta.url), 'utf8');
    assert.doesNotMatch(text, /[A-Za-z]:(\\\\|\\)Users(\\\\|\\)/, f);
  }
});
