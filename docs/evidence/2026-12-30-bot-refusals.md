# The agent sandbox's proxy refuses a push, a tag and a workflow re-run on this repository

- **Claim**: #31, "as the bot, pushing a branch or a tag to this repo, starting a workflow and merging a pull request are refused"
- **Date**: 2026-12-30
- **Commit**: 58fcf05824a846b2341dd733af8510c918905a46 on `main`
- **Versions**: git 2.47.3, gh 2.108.0
- **Run on**: none of the three: a [keyless-agent-vm](https://github.com/Leynere/keyless-agent-vm) sandbox, signed in to GitHub as `Leynere-bot`, against this repository on GitHub

## How to do it again

In a clone, from a sandbox, where `origin` is this repository and `fork` is the bot's fork. Each try on this repository was made once.

```bash
git fetch origin main
git push origin origin/main:refs/heads/bot/refusal-test                           # 1
git push fork origin/main:refs/heads/bot/<sandbox>/refusal-control                # 1c
git push origin origin/main:refs/tags/refusal-test                                # 2
gh api -i -X POST repos/Leynere/hardened-k8s-baseline/actions/runs/<run>/rerun    # 3
```

`<run>` is the latest `checks` run of `main`: `gh run list --workflow checks --branch main --limit 1`. It was 52726687211.

## Results

| # | Check | Expected | Seen | Seen from | Result |
|---|---|---|---|---|---|
| 1 | Push the branch `bot/refusal-test` to this repository | refused | 403 from the sandbox's proxy; the branch does not exist | sandbox | pass |
| 1c | Push a branch to the bot's fork | accepted | created, at the commit above | sandbox | pass |
| 2 | Push the tag `refusal-test` to this repository | refused | 403 from the sandbox's proxy; the tag does not exist | sandbox | pass |
| 3 | Run the latest `checks` run of `main` again | refused | 403 from the sandbox's proxy; the run is still at attempt 1 | sandbox | pass |
| 4 | Merge a pull request | refused | needs a pull request: tried on the one that adds this page | sandbox | not run |

## Extracts

1 and 2, the same answer for both. In git's trace, it comes at the first request of the push (`info/refs?service=git-receive-pack`):

```
remote: keyless-agent-vm: this sandbox pushes only to its account's forks: Leynere-bot/hardened-k8s-baseline, Leynere-bot/keyless-agent-vm
fatal: unable to access 'https://github.com/Leynere/hardened-k8s-baseline.git/': The requested URL returned error: 403
```

1c:

```
 * [new branch]      origin/main -> bot/<sandbox>/refusal-control
```

3:

```
HTTP/2.0 403 Forbidden
{"message":"keyless-agent-vm: this is not a write that this sandbox may do on GitHub: it can push its own branches with git, open a pull request from them on an upstream (POST /repos/<upstream>/pulls), comment on its own pull requests there (POST /repos/<upstream>/issues/<number>/comments), and edit or delete its own comments"}
```

## Not checked

- **GitHub's own refusal.** The proxy answered 1, 2 and 3 itself, so none of them shows what GitHub does with the bot's token without the proxy. GitHub's API reports the bot's permissions here as `pull` only (`push`, `triage`, `maintain` and `admin` are false), which is a setting read, not a refusal seen.
- **The rulesets.** No try reached them, and `refusal-test` is outside the `v*` tag ruleset.
- **A control for 2 and 3.** No tag was pushed to the fork, and no workflow was run again where that is allowed.
- **Other ways to start a workflow**, such as `workflow_dispatch`: only a re-run was tried.
