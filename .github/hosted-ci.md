# Before accepting public pull requests

Workflow labels are not an access control. A pull request can change its own workflow before any
check runs. Keep public contributions closed until you verify these settings:

- Allow the standard GitHub-hosted images used by [CI](workflows/ci.yml), the pinned actions and the
  public shared workflows: Ubuntu x64 and Ubuntu arm64. A waiting Mac or arm64 job is not a pass.
- Keep private and signing runner access disabled, including repository runners. The private
  documentation hub pulls changes; this repository does not send rebuild requests.
- Require approval for all outside collaborators. Keep fork tokens read-only, with no secrets or
  write access. Check that no deployment identity trusts pull request refs.
- Keep `ci-success` and `pr-metadata-success` required. Require `Trusted workflow lint` from
  [Workflow policy](workflows/workflow-policy.yml) in an active ruleset for `main`, with GitHub
  Actions as the source. Keep actionlint and zizmor enforcing. A required status name alone can be
  copied, so check an outside contributor's workflow diff against the protected base before
  approving a run.
- Use [CODEOWNERS](CODEOWNERS) to request review for changes under `.github/`. Do not require
  code-owner approval while the sole maintainer is the only person with write access.

The workflow policy accepts a shared workflow by its contents. A pull request that only moves the pins
passes while each audited file is unchanged and the pinned commit is on the hub's `main`. When the
policy says a file needs a new audit, read its diff at the new commit. Check that `runs-on` still
comes only from the caller's input and that the token stays read-only. Then add the file's Git blob
id to `audited_workflows` in [the policy file](workflow-policy/policy.json), and remove an old id
once nothing pins it. A job on a hosted image other than `ubuntu-24.04` is named under `runners` in
the same file. The check reads that file from the base branch, so merge its change before the pin
bump or job that needs it. The engine beside the file is synced from `rknightion/.github`; change it
there.

Verify on a workflow-changing pull request. Check the dependency policy, the manifest parse and both Linux Swift builds (amd64 and arm64). Confirm the runner environments in the job
logs, and check metadata and the enforced workflow on the same head. Repeat with an approved fork
and confirm that a lint error blocks merging even if the proposed workflow omits the check. Do not
grant private runner access to clear a queue.
