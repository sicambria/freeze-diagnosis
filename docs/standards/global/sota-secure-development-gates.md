# SOTA Secure Development Gates

**Status:** Normative baseline
**Reviewed:** 2026-11-23
**Scope:** Local agent-driven development, Git hooks, CI, and repository publication

## Standard

### Secret prevention and detection

1. Run a staged-change secret scan before creating a commit. The scan must inspect the staged content (including staged edits and renames), not only the current working tree. Use a maintained, broad-pattern scanner such as Gitleaks where the environment supports it.
2. Run a repository or history scan in CI or before publication. A staged scan does not detect credentials already present in tracked history or untouched files. Scanner scope and exclusions must be reported; an unavailable required scanner or failed inventory must block the gate.
3. If an environment cannot install the primary scanner, name and explicitly configure a real fallback detector. A fallback must never become a no-op; record its coverage limits and retain a broader CI or hosting-side scan. Do not silently downgrade when the primary scanner is missing.
4. Redact detected values in terminal, test, and CI logs. Report file, line, rule, and a stable fingerprint rather than the full credential.
5. Make suppressions finding-specific and reviewable. Prefer stable fingerprints; require a reason, owner, and expiry for temporary exceptions. Expired or malformed exceptions fail the gate. Re-scan an exception after edits to ensure it still identifies the intended content.
6. A suspected credential leak is a credential incident: revoke or rotate the credential, remove it from active content and reachable history where feasible, and inspect access logs. Deleting the visible line alone does not invalidate a credential.

### CI credentials and publication controls

1. Avoid passing application runtime credentials through CI when the deployed service can retrieve them directly. Where CI must access a secret manager, prefer job-scoped short-lived workload identity over static bootstrap credentials and grant only the permissions required for that job.
2. Enable hosting-provider push protection where available, alongside repository scans. Treat bypasses as auditable security decisions with a reason and follow-up; hosting protection does not replace local and CI scans.
3. Keep the detector usable: give developers a clear finding, safe redacted diagnostics, and a documented remediation path. Do not train users to bypass the gate to complete routine work.

## Acceptance rubric

| Dimension | Required evidence | Reject when |
|---|---|---|
| Commit coverage | Regression proves staged secrets block commits and clean staged changes pass | Gate scans only the worktree or is absent from the active hook chain |
| Publication coverage | CI or pre-publication run scans tracked content/history; scope and exclusions are stated | Scanner failure, missing inventory, or unavailable required tool yields success |
| Fallback integrity | Explicitly selected fallback has adversarial fixtures and documented detection limits | Missing primary scanner silently changes behavior or fallback is a no-op |
| Suppression governance | Finding-level fingerprint, reason, owner, expiry, and expiration tests | Broad path suppression, permanent unowned exception, or expired allowlist passes |
| Diagnostic safety | Captured failure output contains location and fingerprint but not the secret value | Any test or gate prints the full detected value |
| Credential response | Runbook includes revoke/rotate, history remediation, and access review | Response stops after deleting a line |
| CI identity | Job credentials are least-privilege and short-lived where supported | Long-lived broad credential is required without documented constraint |

All applicable rows must pass for a SOTA claim. Report provider settings that cannot be verified from repository evidence as unverified, not enabled.

## Basis and sources

- OWASP, [Secrets Management Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Secrets_Management_Cheat_Sheet.html), especially CI/CD secret exposure, short-lived workload identity, least privilege, and secret-access attribution (reviewed 2026-11-23).
- Gitleaks, [official repository and pre-commit guidance](https://github.com/gitleaks/gitleaks), describing scans of current and past content and supported local hook / GitHub Action integrations (reviewed 2026-11-23).
- GitHub, [Push protection](https://docs.github.com/en/enterprise-cloud@latest/code-security/concepts/secret-security/push-protection), describing prevention at push time, coverage controls, and auditable bypasses (reviewed 2026-11-23).

This document states reusable controls. A repository's selected scanner, hook commands, CI coverage, provider settings, and residual limits belong in that repository's evidence record.
