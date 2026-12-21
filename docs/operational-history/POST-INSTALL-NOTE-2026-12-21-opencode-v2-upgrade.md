# Post-install note: OpenCode v2.6.6 upgrade (2026-12-20/21)

Decision record: `docs/adrs/ADR-012-opencode-v2-native-migration.md`.
Memory anchor: `opencode-v2-upgrade-decision-2026-10-20` (48+ observations,
Phases 0–6). This note is the runbook for the one remaining test + rollback.

## Where things stand

- Plain `opencode` = **v2.6.6** (`@opencode/cli` via npm, installed
  2026-12-21 ~00:59). Direct exe check:
  `C:\Users\user\AppData\Roaming\npm\node_modules\@opencode\cli\bin\opencode.exe --version`
  → `opencode v2.6.6`. (Some git-bash shells lack coreutils `sed/dirname` —
  launch from PowerShell or use the direct exe path there. Not an app fault.)
- Config native V2 in workspace `opencode.json` + global
  `~/.config/opencode/opencode.jsonc`; global `cli.json` auto-migrated
  (theme `opencode`, slim 3.0.9 plugin entry, sidebar/auto settings).
- Plugins live: superpowers (SHA `522986d…`), envsitter-guard 0.1.1,
  ponytail 5.4.0 (workspace); slim 3.0.9 + auto-vision 1.1.0 (global);
  local ports `.opencode/plugins/opencode-eyesight` + `opencode-notify`.
- MCPs: 16 in config, all connected (`mcp list`; slim adds `gh_grep` at
  runtime). **Sentry REMOVED 2026-12-21** (user decision after evidence
  review: portal SDK wiring exists but no DSN set in Vercel env → dormant;
  MCP entry deleted from `mcp.servers`, backup
  `.opencode/backups/pre-v2-final-2026-12-21/opencode.json.pre-sentry-removal`).
  To revive later: set `NEXT_PUBLIC_SENTRY_DSN` in Vercel dashboard, re-add
  the MCP entry, `opencode mcp auth sentry`.
- Git (branch `fix/neocoder-eval-runner`): freeze `9c3b115`, pins `1932e84`,
  ports `e965bf2`, conversion `4bdc5ac` — all pushed. Finish-plan commit on
  top of `4bdc5ac` (see git log).

## Backups / rollback (do not delete until user says so)

- Outside: `F:\CD\opencode-v1-backup-2026-12-20\` (workspace + global +
  localshare incl. sign-in material + history DB snapshot 10,070,515,712
  bytes; `manifest.txt` with SHA-256s; `workshop\` holds converter,
  pre-conversion configs `*.v1-preconversion`, `phase4-replace.ps1` +
  `README-phase4.txt`, `opencode.db.prereplace-snapshot`).
- Inside: `.opencode/backups\pre-v2-upgrade-2026-12-20\` (no sign-in
  material, by design) and `.opencode/backups\pre-v2-final-2026-12-21\`
  (pre-lockback expanded config).
- Rollback (per README-phase4): close ALL opencode windows → separate
  terminal → `npm uninstall -g @opencode/cli; npm install -g opencode-ai@1.19.0`
  (zip-overwrite fallback if the exe silently fails to replace) → restore
  pre-conversion configs if V1 misbehaves on converted files → restore
  prereplace DB only if history looks broken (service stopped). User envs
  `OPENCODE_CONFIG`/`OPENCODE_CONFIG_DIR` are STILL SET, so the old
  `setx` restore steps are unnecessary today.

## REMAINING: full-restart test (next session, ~10 min, user closes apps)

Why: workshop evidence says the two User env vars can REPLACE the global
config layer on a fresh service start (global slim/auto-vision missing),
while sub-projects need them for inheritance. Today's running service
(already loaded, global plugins present) cannot prove a cold start.

1. Close ALL OpenCode windows/TUI/Desktop/browser UI. Confirm no
   `opencode.exe`/`bun.exe` left running (Task Manager) — wait a minute if
   `bun.exe` lingers after Desktop close (known, normal).
2. Reopen plain `opencode` from a NORMAL new PowerShell (envs present).
3. Check: Tab cycles to **Orchestrator** (slim loaded); `/ponytail` menu
   opens; paste a picture → described (eyesight/auto-vision);
   `opencode plugin list` + `opencode mcp list` from workspace (expect the
   union of workspace+global plugins at runtime; static list may omit
   global entries — Tab/ping is the runtime proof).
4. From `F:\CD\Opencode\Projects\smoke-test`: `opencode mcp list` → expect
   all 16 connected (Sentry removed 2026-12-21). Proves inheritance path.
   Note: CLI-started services may show none here while TUI windows in the
   folder work fine (proven 2026-12-21) — TUI runtime is ground truth.
5. Desktop app: open, confirm v2.6.6 + same session list.
6. Dispatch `fixer` tiny write-test → must be DENIED (lock-back still live
   after restart). Dispatch `explorer` git-log → must succeed.

Decision tree after the test:

- Slim loads + sub-project inherits → keep envs as-is; record PASS in memory.
- Slim missing after normal reopen, sub-project OK → start service once
  env-free (new PowerShell: remove the two vars for that window only, launch
  opencode, leave service running) OR retire User envs ONLY with a
  sub-project inheritance replacement plan (per-project configs). Ask user.
- Sub-project broken with envs on (unexpected) → stop-and-ask; rollback
  configs available above.

## Known quirks (not faults)

- Static `plugin list`/`mcp list` output is scope-quirky in some contexts;
  runtime behaviour (Tab agents, live dispatches, service logs) is
  authoritative — established in Phase 2 workshop.
- Tester agent reports `python --version` differently per PATH
  (3.12.6 system vs 3.14.7 in its shell) — harmless PATH ordering.
- `memory.jsonl` is tracked-but-policy-gitignored; never stage it in normal
  commits (weekly backup job owns it).
