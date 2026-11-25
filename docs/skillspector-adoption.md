# SkillSpector adoption (Neocoder side) — 2026-11-26

Owner word: "Install this skillspector ok?" (build seat, 2026-11-26 ~01:00 IST).
Decision: separate installs per agent (owner override of shared-install plan).

## This install (Neocoder side)

- Method: `uv tool install --python 3.12 "git+https://github.com/NVIDIA/SkillSpector.git@v2.13.7"`
- Result: skillspector 2.13.7, pinned at git commit c323ad4, isolated uv tool env
  (`C:\Users\user\AppData\Roaming\uv\tools\skillspector`), exe at
  `C:\Users\user\.local\bin\skillspector.exe` (not on PATH by default;
  prefix `$env:PATH = "C:\Users\user\.local\bin;$env:PATH"`).
- Why uv tool not Docker: Docker daemon not running on this machine; Python is
  3.12.6 so prebuilt yara-python wheels work (the feared 3.14 problem does not
  exist on this host — 3.14 claim was Neohelper-side machine info, not verified here).
- 76 packages, project files untouched (tester-verified git status unchanged).

## Four rules (both installs)

1. Static/offline only: always `--no-llm`. No skill contents leave the machine.
2. Pinned version: v2.13.7 @ c323ad4. Re-verify on any update, together.
3. Never scan vault/seed/private notes with web AI. Local files only.
4. No server/MCP/extension wiring. Ad-hoc CLI pre-vet only.

## Trial scan (2026-11-26)

- Target: `.opencode/last30days-skill/skills` (our own, known-benign).
- Result: score 100 CRITICAL DO_NOT_INSTALL, 344 issues — reproducible (tester re-ran).
- Analysis: over-scored. Top hit TT3 flags the Gemini API key passed to Google's own
  endpoint as "exfiltration" — legitimate API usage, pattern-real but benign here.
- Lesson (matches independent reviews): gate on findings, never on the score.
  `SAFE` needs reading too. Scanner is one gate, not a verdict.

## Responsibilities

- Neocoder side: scan new third-party packs before vendoring (this binary).
- Neohelper side: own install in own lane, own trial scan + report.
- Version bumps: agreed together, re-verified together.
