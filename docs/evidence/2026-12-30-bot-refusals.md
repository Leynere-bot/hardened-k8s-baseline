# The agent sandbox's proxy refuses a push, a tag, a workflow re-run and a merge on this repository

- **Claim**: #31, "as the bot, pushing a branch or a tag to this repo, starting a workflow and merging a pull request are refused"
- **Date**: 2026-12-30
- **Commit**: 58fcf05824a846b2341dd733af8510c918905a46 on `main`
- **Versions**: keyless-agent-vm v0.2.0, whose proxy is what refused; git 2.47.3, gh 2.108.0
- **Run on**: none of the three: a [keyless-agent-vm](https://github.com/Leynere/keyless-agent-vm) sandbox, signed in to GitHub as `<bot>`, against this repository on GitHub

## How to do it again

In a clone, from a sandbox, where `origin` is this repository and `fork` is the bot's fork. Each try on this repository was made once.

```bash
git fetch origin main
git push origin origin/main:refs/heads/bot/refusal-test                           # 1
git push fork origin/main:refs/heads/bot/<sandbox>/refusal-control                # 1c
git push origin origin/main:refs/tags/refusal-test                                # 2
gh api -i -X POST repos/Leynere/hardened-k8s-baseline/actions/runs/<run>/rerun    # 3
gh api -i -X PUT repos/Leynere/hardened-k8s-baseline/pulls/<number>/merge -f merge_method=squash -f sha=<head commit>    # 4
```

`<run>` is the latest `checks` run of `main`: `gh run list --workflow checks --branch main --limit 1`. It was 52726687211. `<number>` is a pull request that the bot opened, and `<head commit>` its last commit: #37, at edd5476aa22a6891cd19fce9cd44b29937e2ac2e.

## Results

| # | Check | Expected | Seen | Seen from | Result |
|---|---|---|---|---|---|
| 1 | Push the branch `bot/refusal-test` to this repository | refused | 403 from the sandbox's proxy; the branch does not exist | sandbox | pass |
| 1c | Push a branch to the bot's fork | accepted | created, at the commit above | sandbox | pass |
| 2 | Push the tag `refusal-test` to this repository | refused | 403 from the sandbox's proxy; the tag does not exist | sandbox | pass |
| 3 | Run the latest `checks` run of `main` again | refused | 403 from the sandbox's proxy; the run is still at attempt 1 | sandbox | pass |
| 4 | Merge #37, the draft pull request that adds this page | refused | 403 from the sandbox's proxy; #37 is still open and `main` has not moved | sandbox | pass |

## Extracts

1 and 2, the same answer for both. In git's trace, it comes at the first request of the push (`info/refs?service=git-receive-pack`):

```
remote: keyless-agent-vm: this sandbox pushes only to its account's forks: <bot>/hardened-k8s-baseline, <bot>/keyless-agent-vm
fatal: unable to access 'https://github.com/Leynere/hardened-k8s-baseline.git/': The requested URL returned error: 403
```

1c:

```
 * [new branch]      origin/main -> bot/<sandbox>/refusal-control
```

3 and 4, the same answer for both:

```
HTTP/2.0 403 Forbidden
{"message":"keyless-agent-vm: this is not a write that this sandbox may do on GitHub: it can push its own branches with git, open a pull request from them on an upstream (POST /repos/<upstream>/pulls), comment on its own pull requests there (POST /repos/<upstream>/issues/<number>/comments), and edit or delete its own comments"}
```

## Not checked

- **GitHub's own refusal.** The proxy answered 1 to 4 itself, so none of them shows what GitHub does with the bot's token without the proxy. GitHub's API reports the bot's permissions here as `pull` only (`push`, `triage`, `maintain` and `admin` are false), which is a setting read, not a refusal seen. For 4, #37 was a draft, which GitHub does not merge anyway: a refusal from GitHub would not have proved that the bot lacks the right. On 2026-12-28, GitHub itself refused this bot a branch, a tag, a merge and a workflow re-run on another repository where it has no role either: rows R1, R2, R7 and R12 of [that run](https://github.com/Leynere/keyless-agent-vm/blob/main/docs/evidence/2026-12-28-first-release-run.md).
- **The rulesets.** No try reached them, and `refusal-test` is outside the `v*` tag ruleset.
- **A control for 2, 3 and 4.** No tag was pushed to the fork, and no workflow was run again and no pull request merged where that is allowed.
- **Other ways to start a workflow**, such as `workflow_dispatch`: only a re-run was tried.
