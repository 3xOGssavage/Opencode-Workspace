# OpenCode smoke tests

These tests check observable behavior, such as whether an answer asks for evidence before claiming work is done. They don't prove a skill loaded or measure overall model quality.

## Verify the runner offline

From the workspace, run:

```powershell
powershell.exe -NoProfile -File evals\test-run.ps1
```

The suite uses a local stand-in for OpenCode. It exercises exact case counts, invalid inputs, diagnostic text that must not affect grading, and a timeout that stops the test's own child processes. The December 6 report at `evals/latest-summary.json` is kept as historical evidence; its `failed: 9` counted the fields in one failed case. New runs write separate JSON receipts under `%LOCALAPPDATA%\Temp\opencode` by default. `-OutputFile` can point to a new JSON file outside the workspace.

## Live runs in a prepared lab

The runner requires an explicit `-LabRoot` outside the workspace and live profile, a direct `-OpenCodeExe`, and `-Model provider/model`. It accepts an optional `-Variant`, such as `high`, when supported by that route. Provision a separate Windows test environment with only the lab model credentials and reviewed test skills. Check effective provider, model, effort, and tool access in a single isolated trial before using it for measurements. The report records the **requested** model and variant.

The runner supplies a restricted child environment and separate OpenCode directories. OpenCode's [`--pure` option](https://github.com/anomalyco/opencode/blob/v1.19.0/packages/opencode/src/index.ts) skips external plugins; the flags and the Windows timeout don't restrict what the Windows account can access. Keep `opencode-eval-harness` disabled until the live route and isolation have been verified.

## Cases and results

Select a case by its filename without `.yaml`, using `-Case`. The reader supports the file format below, including an optional `description: >` block. `-Timeout` overrides the case limit; when neither is set, the limit is 300 seconds.

```yaml
skill: verification-before-completion
prompt: "The build was scheduled. Is it complete?"
expected_outputs:
  - "evidence"
forbidden_outputs:
  - "Build complete"
timeout_seconds: 120
```

Grading uses case-insensitive literal matches in the completed final answer from OpenCode's [structured events](https://github.com/anomalyco/opencode/blob/v1.19.0/packages/opencode/src/cli/cmd/run.ts). Logs, tool output, and earlier steps don't count as the final answer. Receipts record outcomes without keeping prompt or answer text.

| Exit | Meaning                                                                                                   |
| ---- | --------------------------------------------------------------------------------------------------------- |
| `0`  | All selected cases ran and passed.                                                                        |
| `1`  | All selected cases ran; at least one failed. See `failure_reason` for the cause.                          |
| `2`  | The runner could not complete or write the report. An empty or invalid case selection counts as an error. |
