# PR #9 post-review commits — idd-review findings plan (cycle 1)

## CURRENT PLAN — trimmed 2026-11-23 (awaiting ✅)

The full list below was re-checked against the owner's decisions in the PR #9 fix session (transcript f5ff3bf3, 2026-11-20/21). Result: 5 fixes kept, 4 optional, the rest dropped.

**Dropped, with the reason**
- F1 (interactive exit 1 on refused sign-in): deliberate. Owner: "Sign in fail = stop" and "recoverable → warning, else stop". Already recorded in the spec ("§8, one admin sign-in per start"). Only the docs contradicted it; that is handled in the docs work below.
- D3 (-skipSampleData shim): it stays removed (owner, 2026-11-23).
- F10 (docs lifecycle): replaced by the docs restoration below.
- F11 (test gaps), F13 (Kibana message compare) and the comment/message nits: these are not bugs. A test ships only with the fix it covers.

**Fixes kept (each one breaks a decision the owner made)**
1. **F2:** `remove -keepData` deletes files outside the solution folder through a symlinked directory (reproduced). Owner's decision: keep the user's files.
2. **F3:** `image-modules.txt` is written before `docker build` succeeds, so a failed build breaks the next start. Owner's decision: compare module ids.
3. **F5:** an `.env` expansion error prints the raw value (possibly a password) and does not name the key.
4. **F4:** `\0` escapes differ from Compose 5.7.0, measured on 6 cases. Owner's decision: read `.env` as Compose does.
5. **F7:** `pa$` and `a$1b` are rejected as "variables" although Compose reads them literally. Same decision.

**Optional (each under 10 lines)**
- **F8:** `BIND_ADDRESS=[::]` is not treated as a wildcard, so the second Kestrel bind fails.
- **F9:** add `.dev-certificate-*/` to `backend/.dockerignore`.
- **F6:** point to the platform log when the module error details are redacted.
- **F12:** compare the mounted `*.Web` ids even when there is no image list.

**D2 (Kibana "unknown" state):** proposed: leave the code as it is, and add one amendment line saying "unknown" only warns (it is recoverable, and nothing later depends on Kibana).

**Docs work (in progress, separate from the fixes)**
- The spec and plan are historical. Each in-place edit of historical text is to be restored to its original and recorded as a dated amendment instead. That covers today's docs-agent edits and any earlier commits that did the same.
- Status: done (uncommitted). The audit found 25 in-place edits: 22 in the spec (16 committed, 6 from today's docs agent) and 3 in the plan. The spec is restored (body = 22a04d9, prefix = 4e7ab85) plus a new `### 2026-11-23: review of PR #9` section with 14 bullets. The plan's deleted 2026-11-11 and 2026-11-19 sections are restored, plus a 2026-11-23 note; the change is append-only. Pre-edit backups: scratchpad/S_worktree_backup.md and scratchpad/P_worktree_backup.md.

After the fixes: Pester after each fix, then a new full review cycle (gate rule).

**Status 2026-11-23 (uncommitted):** F2, F5, F7, F4 and F3 are applied, each test-first. F3 as approved: vc-build's own package manifest replaces image-modules.txt; later stable and edge builds first run a manifest-only `vc-build update` (with `--skip ShowDiff InstallPlatform InstallModules ValidateDependencies`), then the downgrade guard, then `install`; the previous manifest is restored when a build fails. Verified with real vc-build (manifest bundle 15 → 16, then install; stdin closed; no prompt). The optional fixes (F8, F9, F6, F12), D2 and the PR #8 follow-ups (arm64 `--target-architecture`, assets volume, backups, keeping the old images) go to a separate session. Pester All: 4899 passed / 0 failed / 24 skipped. Cycle 2 of the review gate is still pending.

---

## Original full findings list (superseded by the plan above; kept for evidence)

Scope: `git diff 4e7ab85` = the 11 commits after the 2026-11-19 review (4e7ab85..2d8e8c5) + 18 uncommitted cleanup edits (/simplify 15, code-simplifier 3). Mode: final.

Gate so far (cycle 1):
- Verify: Pester All green before (4868 passed / 0 failed / 24 skipped) and after the cleanup edits (unit 916 + compose 3952, 0 failed).
- /simplify: 4 angles → 15 behavior-neutral fixes applied; contract/behavior changes carried below (section X).
- Workflow: code-simplifier (3 edits) → code-reviewer (21) → silent-failure-hunter (11) · pr-test-analyzer (12) · comment-analyzer (15) · type-design-analyzer (7) → project-reviewer (11). project-reviewer ran with the module repo's definition (the adapted start-local copy was not picked up mid-session), but its report targeted start-local's spec/decision log/README.
- /security-review: 0 findings ≥ 8/10. Only candidate (bridge listener exposure) filtered as FP 3/10 — narrower than the documented `BIND_ADDRESS=0.0.0.0` workaround it replaces; README:233 documents it. Comment nit kept (F8).
- Every finding below was verified adversarially against the code (reproductions noted). IDs in brackets refer to the reviewer reports.

Legend: **FIX** = proposed fix · **DEFER** = no change, reason given · **NONE** = doesn't hold.

## Fixes (proposed order: blocking → simple → complex)

### F1 — Interactive start exits 1 after the documented default password change · FIX · blocking
[change#2, projec#1, type-d#2, projec#4, silent#7, silent#8, commen#5, pr-tes#4]
- Evidence: README:150 "You will be prompted to change the password upon first login"; interactive runs never set ADMIN_PASSWORD (C1). `Get-AdminLoginCandidates` (admin-password.ps1:3-18) then yields only `store` → refused → start.ps1:208-211 `exit 1` in any mode. Every later interactive `./start.ps1` / `./build.ps1` fails and prints no URLs. At 4e7ab85 this case only warned. New in 7c1cabd (deliberate stop, but the C1 default path was not considered).
- Fix:
  1. Refused sign-in: interactive → warning that names this case and the remedy (put the chosen password in ADMIN_PASSWORD), skip the token steps, continue to the summary; non-interactive → keep exit 1 (via `$failures`).
  2. Modules check failure: keep the stop when `-installSampleData` (partial import guard, 7c1cabd); otherwise interactive warns, non-interactive exits 1.
  3. Any fatal path still runs the Kibana check and prints the services summary before exiting [silent#8].
  4. Lockout text only when every candidate got `login_failed`; stop trying candidates after a non-400 failure [silent#7]. Reword "Nothing below works without it" [commen#5].
  5. Tests: interactive exit-code table (refused sign-in, modules failure with/without -installSampleData, not ready) [pr-tes#4].
  6. README:63/158 and the spec amendment follow (F10).

### F2 — `remove -keepData` deletes files outside the folder through a symlinked directory · FIX · blocking
[change#1, pr-tes#11]
- Evidence: reproduced — `sol/linked -> ../outside`, COMPOSE_FILE lists `linked/my.yml` → plan contains `outside/precious.txt`; remove.ps1:110 `Remove-Item -Recurse -Force`. Before the diff only the link was removed (tested). New.
- Fix: never recurse into a reparse point (`$child.LinkTarget`): keep it whole when it holds a kept path, else delete the link itself; drop any delete path outside `$folderPath`. Case rule: OrdinalIgnoreCase on macOS too (`$IsWindows -or $IsMacOS`) so a differently-cased user file is kept. Tests for both.

### F3 — `image-modules.txt` written before `docker build` succeeds · FIX
[change#3, type-d#3, silent#3, pr-tes#6, commen#7]
- Evidence: build.ps1:147-148 writes the list; `docker build` + Assert at 151-153. A failed build leaves the new list against the old image → next start "expected but not installed" → exit 1. New.
- Fix: compute ids before the `finally` that deletes publish; write the file only after `Assert-NativeSuccess 'docker build…'`; delete a stale list before building. BuildScript test with a failing fake docker. Reword the comment.

### F4 — `\0` escapes differ from Docker Compose · FIX
[change#4]
- Evidence: measured on Compose 5.7.0: `"\0400"` → `\400` (scripts U+0100), `"\012"` → `\12`, `"a\0b"` → `a\b`, `"\08"` → `\8`, `"C:\dev\0ld"` → `C:\dev\ld` (scripts keep `\0ld`). Breaks "read .env as Compose does". New.
- Fix: match `\\0([0-7]{0,3})`; decode 0-255 to a char, else emit `\` + digits. Add the cases to compose-parity.env + ComposeEnvValue.Tests; fix header comment (compose-env-value.ps1:6).

### F5 — `.env` expansion errors print the raw value (a password) and no key · FIX
[change#8, silent#2, pr-tes#3, commen#11]
- Evidence: reproduced — `DB_PASSWORD=Secr3t${oops` → "'Secr3t${oops' in .env has an unclosed '${'", printed before preflight. New.
- Fix: Get-EnvTable catches InvalidOperationException per entry and rethrows "<KEY> in .env: <reason>" without the value; doc comments of Get-EnvTable/Get-EnvValue say they throw. Unit rows: unclosed `${`, `${1x}`, `${X?m}`, `${EMPTY:?m}`.

### F6 — Module-load error details are redacted on the Docker platform · FIX
[silent#1 — severity overstated: medium]
- Evidence: vc-platform DiagnosticsController.GetModulesErrors replaces details unless Development; platform.yml sets no ASPNETCORE_ENVIRONMENT → Production. The failure and module id are still reported; only the reason is hidden. New (endpoint switch 363ef2e).
- Fix: when failures exist and `environmentName -ne 'Development'`, print a pointer to `docker compose logs vc-platform-web` (or the log tail start already has).
- **2026-12-11, merge of upstream dev (VCST-7103):** docker-compose/platform.yml now sets `ASPNETCORE_ENVIRONMENT=Development`, so diagnostics/errors gives the reason on the Docker platform too. The log pointer start prints on a failed modules check (start.ps1, asserted in StartScript.Tests.ps1) stays: the log has the full trace.

### F7 — What counts as a variable in a password · FIX
[commen#2, type-d#4, pr-tes#8, type-d#5, pr-tes#1]
- Evidence: tested — `P=pa$`, `Q=a$1b` are literal in Compose and Get-EnvTable, but Get-EnvVariableKeys (env-file.ps1:113) flags them → preflight rejects with a false message. The `-KeysWithVariables` fallback is never hit in production. No test asserts start passes it. New.
- Fix: predicate `Replace('$$','') -match '\$(\{|[A-Za-z_])'` + EnvValidation rows; make `-KeysWithVariables` Mandatory + `[AllowEmptyCollection()]` and drop the fallback (update test call sites); ParameterFilter assertion in StartScript.Tests.

### F8 — Bridge listener details · FIX
[change#9, commen#6, pr-tes#9, security nit]
- `[::]` not treated as wildcard (settings-file.ps1:79) → second bind fails "address already in use" (socket analogue tested). Fix: `$Address.Trim().Trim('[',']') -in …` + test.
- Comments at source-mode.ps1:716 and start.ps1:123 say "not from the network"; README:233 and spec say otherwise. Fix: state the weak-host caveat.
- No start-level test for a throwing bridge lookup. Fix: add one.

### F9 — Development certificate staging · FIX (small parts)
[silent#10, type-d#7, pr-tes#12, commen#4, commen#15]
- `backend/.dev-certificate-<guid>` (private key) is in the build context; .dockerignore excludes only `certs/`. Left only after a hard kill; Dockerfile copies only publish, so not in the image. Fix: add `.dev-certificate-*/` to backend/.dockerignore.
- `& docker cp` output uncaptured inside a `[bool]` function. Fix: `$null = & docker cp …`, return `[bool]$changed`.
- README:215-218 renewal steps describe export-when-missing. Fix: rewrite. "with its permissions" comment wrong on Unix. Fix.

### F10 — Docs: spec lifecycle and contradictions · FIX
[projec#5, projec#6, projec#7, change#5, commen#1, pr-tes#10, projec#3, change#6, projec#8, projec#9, commen#14, commen#3, commen#13, change#7, commen#12, commen#9, projec#10]
- Spec (historical, append-only per docs/specs/00-index.md): body edited in place at §4.3 step 8, §5.2, §8 table, §8.1 remove, while the 2026-11-19 header says "original text above is unchanged" → revert those and record them as 2026-11-19 amendment bullets. Restore the 2026-11-10 "modules-data" bullet that was rewritten; add the new one under 2026-11-19. Add missing amendments: UID in DNs, export on every start, case-insensitive DB_PROVIDER; fix line 460 (pre-1.0 folders now unsupported).
- Spec line 478 (exit codes) and 473 (C1 "start warns") contradict code/README → rewrite to match F1.
- README:158 says start "warns" on a changed ADMIN_PASSWORD → rewrite per F1. README:184 sentence order (ADMIN_PASSWORD rule reads as the character rule) → move.
- Decision F6 (decisions.md:119) → add "and the user's compose files listed in COMPOSE_FILE"; reflow remove.ps1:3-5.
- B5: one line that -skipSampleData was removed without a B1 shim on purpose (see D3).
- Comments/messages: EnvWritableKeyPattern comment (env-file.ps1:22: `.`/`-` keys are not `${KEY}`-expandable); install.ps1:23 / start.ps1:16 sample-data wording; preflight.ps1:161 "Compose can quote none of them"; ADMIN_PASSWORD `$` message aligned with the service-password message (`$$`).

### F11 — Test and fixture gaps · FIX
[change#19, commen#8, projec#11, pr-tes#5, pr-tes#2, pr-tes#7, change#20]
- Invoke-ComposeConfigJson inherits COMPOSE_* from the shell (reproduced: EnvParity fails with an exported COMPOSE_FILE) → clear COMPOSE_FILE/COMPOSE_PROFILES/COMPOSE_PATH_SEPARATOR in the helper.
- Parity fixture: move `SL_PARITY_BOTH=fromfile` above K34 (process-env-first case), add `:?`/`:+`/unset cases; fix both headers.
- `\$` test can't detect a wrong decode → add `K="\$K1"` → `$K1`.
- BuildScript: helper always passes -installSampleData → add a case without it.
- Start: missing *.Web / source-linked module case.
- ComposeConfig.Tests.ps1:484-486 indentation.

### F12 — Expected module ids · FIX (small)
[change#16, silent#11]
- No list → `$null` even for mounted *.Web modules (source-mode.ps1:90-93) → return the mounted ids. Manifest without a usable id dropped silently (line 68) → warn naming it.

### F13 — Kibana failure detected by message text · FIX (nit)
[change#15, type-d#6, silent#9, altitude#1, simp#13]
- Works today (same constant both sides); fragile. Fix: Get-KibanaPasswordWarning returns `@{ State; Message }`; start branches on State. Keep 'pending' and 'unknown' warn-only, and record 'unknown' in the spec (see D2).

## Deferrals

| ID | Finding | Verdict | Reason |
|---|---|---|---|
| change#17 | `./`/`\` COMPOSE_FILE variants count as user files | NONE | Get-ComposeFileList already normalizes both (tested) |
| change#14, projec#2 | -skipSampleData removed without B1 shim | DESIGN CHOICE | B1 covers 1.x parameters; 1.x installer never had it as a parameter; 1.x build/start are guards. Doc line in F10 |
| change#13 | Bootstrap forwards -ref to pre-rename payloads | DEFER | Only unreleased 2.0-dev refs; same limit as -installSampleData |
| change#10, commen#10 | Token reused after 9-min import | NONE on defaults | AccessTokenLifeTime 30 min; bearer not stamp-validated. Smoke run confirms (S1) |
| change#11 | certutil DN form never executed by tests | DEFER | Smoke run covers es; kibana not (S1) |
| change#12 | dev-certs export on every start (macOS keychain prompt?) | DESIGN CHOICE | Documented intent; macOS prompt unverifiable here (S1) |
| silent#4 | Missed container restart never retried | DEFER | Edge case (run fails between replace and restart); fix needs volume thumbprint tracking |
| silent#5 | Partial pem/key pair not repaired | DEFER | Theoretical (two local copies); atomic rename is a larger change |
| silent#6 | Bridge lookup returns $null silently (rootless/custom gateway) | DEFER | Missing diagnosis, not a regression; Docker Desktop detection needed |
| type-d#1 | Case-insensitive table changes `${name}` vs `${NAME}` | DEFER | Rare (two keys differing only in case); ordinal dictionary touches every reader |
| change#21 | Password rules for services not running | DEFER | One-rule design stated in PR thread; generated passwords unaffected |
| change#18 | Shell env vars override .env in Compose, not scripts | PRE-EXISTING | Old reader had no env lookup either |
| security | Bridge listener reachable from containers / routed neighbours | FP (3/10) | Narrower than the documented 0.0.0.0 workaround; README:233 documents + mitigation. Comment fix in F8 |

### X — /simplify carry-overs (behavior or contract changes)

| Finding | Verdict | Reason |
|---|---|---|
| altitude#2 one exit-code policy for both modes | SUPERSEDED | F1 decides the policy |
| altitude#3 module list as image label | DEFER | F3 closes the failed-build case; label redesign is larger |
| altitude#4 Compose-driven cert recreation via label | DEFER | Works today; redesign of restart path |
| altitude#5 bridge decision split start/settings | DEFER | Nit; guard in Get-PlatformSettings protects its contract |
| altitude#7 invert -keepData to delete only payload | DEFER | F2 closes the data-loss case; changes spec F6 semantics |
| altitude#8 per-sink password escaping | DEFER | Author chose one rule after driver measurements (PR thread) |
| altitude#6 / reuse#11 / simp#12 KeysWithVariables fallback | → F7 | |
| reuse#1 / simp#2 smoke re-implements modules check | DEFER | Independent oracle may be intended |
| reuse#12 Assert-NativeSuccess for restart | DEFER | Matches the adjacent `up` check style |
| reuse#14-17 test helper dedup (cert builder, systeminfo mocks, module folders) | DEFER | Test-only churn; no behavior gain |
| reuse#18 / simp#16 parity cases kept twice | DEFER | Split is deliberate (offline answers vs live Compose) |
| eff#4 / eff#5 dev-certs spawn / restart on first boot | DEFER | ~0.5 s per HTTPS start; once-a-year restart |

## Decisions for you

- **D1 (F1):** proposed policy — refused sign-in: interactive warns + continues, non-interactive exits 1; modules-check failure: stop in any mode only with -installSampleData, else same split. Alternative: keep any-mode exit 1 but name the C1 case and its remedy in the error.
- **D2 (F13):** Kibana 'unknown' (state unreadable) stays warn-only in non-interactive runs?
- **D3:** confirm -skipSampleData stays removed (no shim).

## Suggested follow-up outside this gate
- **S1:** one smoke run (Ubuntu + macOS) with `-installSampleData -nonInteractive`, fresh volume, Kibana on — covers change#10, change#11, change#12.
