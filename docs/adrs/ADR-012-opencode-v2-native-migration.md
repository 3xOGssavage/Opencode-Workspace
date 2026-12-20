# ADR-012: OpenCode v2 native migration (v2.6.6 daily driver)

Status: Accepted 2026-12-21. Executed 2026-12-20/21 (Phases 0–6). Supersedes the
"defer v2 migration" stance in AGENTS.md (v2 beta note, Oct 2026). Detailed
evidence + restart-test checklist:
`docs/operational-history/POST-INSTALL-NOTE-2026-12-21-opencode-v2-upgrade.md`.

## Context

- 2026-10-13: V1 1.19.0 showed the OpenCode 2.0 major-upgrade popup
  (`autoupdate: "notify"`). Audit vs official migrate-v1 docs found exactly 3
  intentional breaks: plugin API, server API/clients, `tui.json` → global
  `cli.json`. User (non-coder) decisions 2026-10-20 (memory:
  `opencode-v2-upgrade-decision-2026-10-20`): wait 2–3 weeks, safety copies in
  BOTH places, fix all 7 plugins before daily use, everything must work after,
  convert to native V2 shape now, stop-and-ask on any failure.
- 2026-12-20 execution (goal correction: make latest stable usable as daily
  driver at any cost, safely):
  - Phase 0 freeze `9c3b115` pushed. Snapshots both places
    (`F:\CD\opencode-v1-backup-2026-12-20\` incl. sqlite-Backup-API history DB
    10,070,515,712 bytes / 41 tables + sign-in material outside-only;
    `.opencode/backups\pre-v2-upgrade-2026-12-20\` inside, sign-in excluded by
    design) with SHA-256 manifests.
  - Phase 0.5 fleet to muse-ember-1.1 + Phase 1 exact plugin pins `1932e84`
    (superpowers SHA `522986d…`, envsitter-guard 0.1.1, ponytail 5.4.0;
    global slim 3.0.9 + auto-vision 1.1.0).
  - Phase 2 separate workshop install (@opencode/cli@2.6.6, test DB): headless
    passes, PTY user-segment (paste→vision TEST42, slim sidebar, orchestrator
    delegation, /ponytail), snapshot-glitch repair (`git hash-object -w`).
    Root cause found: `OPENCODE_CONFIG{,_DIR}` User envs REPLACE the global
    layer under V2 in workshop runs (runtime logs authoritative; static
    plugin/mcp lists are scope-quirky).
  - Phase 5 local ports `e965bf2`: `.opencode/plugins/opencode-eyesight`
    (vision subagent + context-hook transcription) and `opencode-notify`
    (powertoast; PS7 portable prerequisite) — both live-proven.
  - Phase 3 native conversion `4bdc5ac` (dry-run-verified python transform,
    deep-equal validated, reviewer APPROVE; workshop re-validated CONV-OK).
  - Phase 4 in-place replace: plain `opencode` = `@opencode/cli` 2.6.6
    (npm, installed 2026-12-21 00:59); shared DB migrated in place
    (`session_v2` present, 617 rows at 2026-12-21 check; pre-replace snapshot
    retained in backup workshop folder + `phase4-replace.ps1`/README).
- 2026-12-21 finish plan found an uncommitted post-conversion expansion of
  `opencode.json` (1874 → 4479 lines): every subagent mirrors the top-level
  allowlist after a `shell * deny` head (last-match-wins per v2 docs), except
  fixer/designer whose trailing edit rule flipped deny→allow, and
  security-auditor gained `npm audit *` with no auto-fix deny. Live tests:
  architect write denied, explorer/tester allowed commands worked, fixer
  write SUCCEEDED (hole proven). Council + oracle: keep expansion.
  Security-auditor: FAIL on the flip.

## Decision

1. **Keep the expanded per-agent permissions, with full lock-back**
   (user choice 2026-12-21): fixer/designer edit `*` allow→deny (their only
   edit rule, last in array); security-auditor gains appended trailing denies
   `npm audit *fix*` and `*--fix*`. Tester test-runner allows kept (trailing
   `*--fix*`/`*>*` denies mitigate). Verified by deep-equal transform check
   (only those rules differ) + standalone fresh-load fixer test (file
   creation failed, dummy absent). Pre-lockback backup:
   `.opencode/backups/pre-v2-final-2026-12-21/opencode.json.live-expanded-prelockback`
   (SHA-256 `13A6C345…86`); post-lockback live file SHA-256 `770CA6CE…DF`.
2. **Native V2 config shapes** (committed `4bdc5ac` + lock-back): `plugins`
   (exact pins + local eyesight/notify package entries), `agents` ×17 with
   ordered `permissions` (bash→shell; top-level 127 incl. protected-file edit
   denies + `external_directory *` ask), `mcp.servers` ×17 (none disabled),
   `providers` (aihubmix/hcnsec via `@ai-sdk/openai-compatible`, `settings`),
   `snapshots`, `skills` array, `compaction {keep.tokens: 8000, buffer: 40000}`,
   `experimental.todo`. `lsp` dropped (V2 runs no language servers — use
   lint/typecheck). File-based agents/commands/skills left V1-shape
   (officially supported); global `cli.json` auto-migrated.
3. **Retain `OPENCODE_CONFIG` / `OPENCODE_CONFIG_DIR` User envs**
   (user choice 2026-12-21: test-restart-first). Proven: with envs, a
   `Projects/*` sub-project inherits all 17 MCPs; without envs it gets none
   (own `.git` stops walk-up). Tradeoff: workshop evidence says envs can
   suppress global-layer plugins on fresh service starts. Retirement is
   deferred to the post-restart test (install note checklist); do NOT retire
   blindly — sub-project inheritance breaks without a replacement.
4. **Sentry**: remains `needs_auth` — user chose skip (2026-12-21). Vercel
   reconnected automatically (16/17 connected). Re-auth later:
   `opencode mcp auth sentry`.

## Consequences

- [+] Daily driver = v2.6.6; config native; all 7 plugins live (5 pinned
  packages + 2 local ports); 16/17 MCPs connected; sub-project inheritance
  intact with envs; history DB migrated with pre-replace snapshot retained.
- [+] Read-only subagents are default-deny with explicit read allowlists
  (stronger than V1 destructive-command blocklists). Last-match-wins ordering
  confirmed against official permissions docs.
- [−] Permission duplication (~40 rules/agent, tester ~60) is maintenance
  debt: future allowlist changes must be repeated per agent (council note).
- [−] Residual bypass surface (oracle): allowed tools such as git pagers /
  external helpers; mitigated by `*>*` denies and command allowlists, not
  eliminated. Explorer narrowed from unrestricted bash to read allowlist
  (intended, safer; flag if a workflow needs more).
- [−] Two open verifications: (a) full-restart test — after close-all/reopen,
  confirm slim + auto-vision load from a normal env-present launch and from a
  sub-project; then decide env retirement with evidence; (b) Desktop app
  check at that same restart. Until then the undo path stays in place.
- [Rollback] Close all → `npm i -g opencode-ai@1.19.0` (or zip overwrite if
  the Windows binary silently fails to replace) → restore pre-conversion
  configs (`workshop\*.v1-preconversion`) and, only if history looks broken,
  `opencode.db.prereplace-snapshot`; full restore point =
  `F:\CD\opencode-v1-backup-2026-12-20\` (manifest + hashes). Env vars are
  still set, so no env restore step is needed today.

## Verification evidence (2026-12-21 finish plan)

- Step 1 live tests: architect write denied; explorer `git log` allowed;
  tester `node/python --version` allowed.
- Security-auditor diff audit: edit-flip FAIL → user full lock-back → applied,
  deep-equal verified, standalone retest: fixer file creation failed (absent).
- Precedence: official v2 permissions docs via librarian — last match wins.
- Ping-all-agents: oracle, librarian, council, designer, reviewer,
  code-reviewer, test-engineer, web-perf-auditor, observer, fixer, architect,
  explorer, tester, security-auditor all responded (15 dispatches).
- Smoke-test `/verify`: typecheck clean, tests 5/5 pass.
- Envsitter guard: dummy `.env` write blocked, file absent.
- MCP: `mcp list` 16 connected + sentry `needs_auth` (workspace and
  sub-project with envs; sub-project without envs = none — see Decision 3).
- Binary: direct exe `opencode v2.6.6`; npm `opencode.cmd` shim points at
  `@opencode/cli/bin/opencode.exe` (some git-bash shells lack coreutils —
  use PowerShell or the direct exe path there).
