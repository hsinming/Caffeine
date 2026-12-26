// PreToolUse hook (matcher Bash|PowerShell): denies the shell shapes that corrupted text or failed in this workspace
// (2026-11 to 2026-12; AGENTS.md "Shell rules"), and names the supported way. Each reason is one line the agent acts on.
// Exception: put "shell-guard: allow <reason>" in the command; the hook then asks the user instead of denying.
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

const EDIT = 'Use the Edit tool, or write a spec with the Write tool and run '
  + 'pwsh -NoProfile -File <home-repo>\\tools\\Edit-Literal.ps1 -Path <file> -Spec <spec>: '
  + 'it keeps BOM and CRLF and writes nothing when an anchor is missing.';

// [name, test(tool, command), reason]
export const RULES = [
  ['sed-in-place', (tool, c) => tool === 'Bash' && /\b(sed|perl)\s+(-\w*\s+)*-\w*i/.test(c),
    'An in-place sed or perl edit turns CRLF into LF. ' + EDIT],
  ['nested-powershell', (tool, c) => tool === 'Bash' && /\b(powershell|pwsh)(\.exe)?\b[^|;&\n]*\s-(c|Command|EncodedCommand)\b/i.test(c),
    'A PowerShell script inside a Bash string is escaped by two shells (a literal "\\r\\n" was written to a file). '
    + 'Use the PowerShell tool, or write a .ps1 with the Write tool and run it with -File.'],
  ['shell-replace-write', (tool, c) => /\b(WriteAllText|WriteAllLines|Set-Content|Out-File|Add-Content)\b/i.test(c)
      && /(\.Replace\(|-c?replace\b|\$\w+\s*-c?replace)/i.test(c),
    'A replace written back from the command line lost newlines and text before (backtick escapes, flattened arrays). ' + EDIT],
  ['git-message-pipe', (tool, c) => /\bgit\b[^\n]*\bcommit\b/.test(c)
      && (/(\s-F\s*-(\s|$)|--file(=|\s+)-(\s|$))/.test(c) || (/\s-[a-z]*m\s/.test(c) &&/\s(-F|--file)\b/.test(c))),
    'git took a piped message as a pathspec, and -m with -F is refused. Write the message with the Write tool, then git commit -F <file>.'],
  ['raw-ahk-interpreter', (tool, c) => /AutoHotkey\w*\.exe/i.test(c)
      && /(^|[\s'",])\/(ErrorStdOut|Validate)\b|\.exe['"]?\s+['"]?[^\s'"|;]*\.ahk\b/i.test(c),
    'AutoHotkey run from the shell opened #Warn and error dialogs on the user\'s desktop. '
    + 'Run tests with the repo\'s test runner. Validate or run one script with '
    + '.claude\\skills\\ahk-ctx-script-debugging\\scripts\\Invoke-AhkProbe.ps1 -Script <file> -Mode Validate (or Run): '
    + 'it uses a hidden desktop and reports warnings as JSON. Validate the entry script, not every .ahk file.'],
  // Every link is denied, not only one in Temp: the path is often in a variable or relative to the current folder.
  ['directory-link', (tool, c) => /\b(New-Item|ni)\b[\s\S]*?\s-(ItemType|Type)[\s:]+['"]?(Junction|SymbolicLink)\b/i.test(c)
      || /\bmklink\b[^\n;|&]*\s\/{1,2}[jd](?=[\s"']|$)/i.test(c),
    'Windows empties the Temp folder at logoff and follows links in it: links left in a scratchpad wiped whole repos. '
    + 'Copy the files, or use git worktree add.'],
];

// The decision for one tool call: null to pass it, else {permissionDecision, permissionDecisionReason}.
export function decide(tool, command) {
  for (const [name, test, reason] of RULES) {
    if (!test(tool, command)) continue;
    const allow = command.match(/shell-guard:\s*allow\s+(\S.*?)\s*$/m);
    return allow
      ? { permissionDecision: 'ask', permissionDecisionReason: `ShellGuard ${name} exception: ${allow[1]}. Allow this one command?` }
      : { permissionDecision: 'deny', permissionDecisionReason: `ShellGuard ${name}: ${reason}` };
  }
  return null;
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const input = JSON.parse(fs.readFileSync(0, 'utf8'));
  const d = decide(String(input.tool_name ?? ''), String(input.tool_input?.command ?? ''));
  if (d) console.log(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PreToolUse', ...d } }));
}
