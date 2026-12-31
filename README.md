# hardened-k8s-baseline

A hardened Kubernetes baseline on a single-node k3s cluster, managed end to end from Git: no open inbound port, OS and cluster pulled from signed commits, and CI that can trigger everything but holds no key to the server or the cluster.

**Work in progress.** The work is tracked in the issues and milestones; [`docs/plan.md`](docs/plan.md) is the frozen plan they were created from. Where an issue changed after the plan was frozen, such as #1 making the repository public early, the issue wins.

## Rules

1. **Personal values only in instance files, and some never at all.** The domain, emails and sizes live only in `terraform/`, `ansible/inventory/` and `manifests/overlays/`. They never appear in `ansible/roles/`, `manifests/base/` or `policies/`, so the reusable base can serve another deployment. The Access email and the host names of SSH and of the Kubernetes API come from variables, never in clear in the repository. The VPS IP, the OVH service name (`vps-….vps.ovh.net`) and the OVH and Cloudflare account IDs are never committed, not even in instance files: they come from the password manager.
2. **No secret, key, state, plan or kubeconfig in Git.** [`.gitignore`](.gitignore) keeps them out of the working tree, and gitleaks checks every commit locally (pre-commit hook) and the whole history in CI. It runs with [`.gitleaks.toml`](.gitleaks.toml), which keeps gitleaks' default rules and adds one for OVH service names.
3. **No repository secret, ever.** Any branch can rewrite a workflow file, and Renovate can edit workflows, so a repository secret is readable by anything that can push a branch. Tokens go only into environments that need the maintainer's approval, created with the workflows that use them (S7, #7; P1, #13). Until those workflows exist, `plan` and `apply` run from the maintainer's machine.
4. **Only `task merge` (#4) signs and writes `main`.** Agents commit unsigned on their branches.
5. **Public from the start.** Everything is public as soon as it is pushed: commits, workflow logs, pull request comments and issues. The `forbidden-values` pre-commit hook and the gitleaks rule guard rule 1; see [`THREAT_MODEL.md`](THREAT_MODEL.md#consequences) for their limits.

See [`THREAT_MODEL.md`](THREAT_MODEL.md) for the tokens and keys behind these rules.

## Layout

The target layout, from [`docs/plan.md`](docs/plan.md#target-layout), changed by [ADR 0001](docs/adr/0001-bootstrap.md): the server is rebuilt by a script (`task rebuild`, #4), not by a Terraform stack, by [ADR 0002](docs/adr/0002-order-by-hand.md): it is ordered by hand, and by [ADR 0003](docs/adr/0003-debian-and-collections.md): the Ansible collections are not copied into the repository, only their hashes. Each directory arrives with the issue that implements it.

```
hardened-k8s-baseline/
├── terraform/                # instance: my OVH and Cloudflare deployment
│   ├── root.hcl              # Terragrunt: R2 backend
│   ├── tunnel/               # named tunnel and its routes (from my machine only, state in the local-only bucket)
│   ├── vps-config/           # OVH network firewall (CI from S7, #7)
│   ├── cloudflare/           # DNS, WAF, Access (CI from S7, #7)
│   └── recovery-test/        # Public Cloud instance for the monthly recovery test
├── ansible/
│   ├── roles/                # base: os hardening, cloudflared, k3s, gvisor, ansible_pull
│   ├── inventory/            # instance: my values
│   ├── collections/          # installed by task collections, never committed
│   ├── test/                 # the Debian 13 image of task test-ansible
│   ├── site.yml
│   ├── requirements.yml      # devsec.hardening and other collections, pinned
│   └── requirements.sha256   # the SHA-256 of each collection's archive
├── bootstrap/                # dropped into /var/lib/rancher/k3s/server/manifests: Argo CD (vendored chart) and the root app
├── manifests/
│   ├── base/                 # base: platform components (Kustomize), standard Kubernetes only (no k3s or Traefik resources)
│   └── overlays/             # instance: prod, recovery-test
├── policies/                 # base: Kyverno policies and their tests (kyverno test)
├── .github/workflows/
├── docs/
│   ├── adr/
│   ├── evidence/             # what was tried for real, one page for each run
│   └── runbooks/             # recovery, incident, break-glass, token rotation, re-anchor, signing key loss
├── .mise.toml                # pinned tool versions
├── Taskfile.yml              # the same commands locally and in CI
├── README.md
├── THREAT_MODEL.md
├── SECURITY.md
└── CONTRIBUTING.md
```

Also at the root: `AGENTS.md` (instructions for coding agents; `CLAUDE.md` points to it), `ansible.cfg`, `.ansible-lint`, `.gitleaks.toml`, `.pre-commit-config.yaml`, `renovate.json5`, and `scripts/` for the scripts that the hooks and the tasks call, and their tests.

## Getting started

1. Install [mise](https://mise.jdx.dev/).
2. Activate mise in your shell, so that `task` and the tools the git hooks call are on your `PATH`: add `eval "$(mise activate bash)"` (or `zsh`, `fish`) to your shell's rc file, or put mise's shims directory on your `PATH` for non-interactive shells and git clients. Without it, prefix the commands below with `mise exec --`, for example `mise exec -- task setup`, and the git hooks fail with `command not found`.
3. In the clone, run `mise trust`, since an activated mise refuses a `.mise.toml` that is not trusted, then `mise install` to install the tool versions pinned in [`.mise.toml`](.mise.toml).
4. Run `task setup` to install the tools and the git hooks.
5. Maintainer only: create `.forbidden-values` at the repository root, one value per line (a line starting with `#` is a comment; nothing may follow a value, and the hook refuses every commit while a line holds a `#` or whitespace after a value): the VPS IP, the OVH service name, the account IDs, the personal email and the two host names of [Plan and apply](#plan-and-apply). Save it as plain UTF-8 text (a BOM and CRLF endings are fine): in Windows PowerShell 5.1, `>` and `Out-File` write UTF-16, which the hook refuses, so use `Set-Content -Encoding UTF8`. Git ignores it, and the `forbidden-values` hook refuses a commit whose file names or contents hold one of them, without printing the value. Create it in the main checkout only: in a linked worktree (`git worktree add`), the hook reads the main checkout's list.
6. Run `task ci` to run every pull request check locally. It needs Docker and the network, for `task test-ansible`. The Renovate check may print `WARN: RE2 not usable` and a stack trace: it has still passed if it ends with `Config validated successfully`.
7. Run `task --list` to see the other tasks. `test` and `merge` fail until the issue named in their description implements them.

## Plan and apply

From the maintainer's machine only, on Linux, in a terminal, with the `python3` of the system.

| Command | What it does |
|---|---|
| `task plan STACK=cloudflare` | Shows what would change. It takes no lock, so the read-only key of the `state` bucket is enough |
| `task apply STACK=cloudflare` | Shows the same, asks, then changes it for real |
| `task tf STACK=tunnel -- output` | Runs any other Terraform command on the stack |
| `task check-state` | Looks for a secret in each state of the `state` bucket, the ones that CI can read. The read-only key of that bucket is enough |

1. The task lists the values that the stack needs. Keep them in the password manager as notes: one for `tunnel`, and two for `cloudflare`, with the read-only token and key for `plan`, and the others for `apply`. A note has one `NAME=value` on each line, in any order, with no quotes and no empty line between them.
2. Wait for `Paste them`, paste the note, then press Enter twice. Nothing is shown. Ctrl+C stops.
3. When something is wrong, the task says which line, never what it holds, and nothing is run.

| Value | Stack |
|---|---|
| `CLOUDFLARE_API_TOKEN` | Both, with a token for each: only the one of `tunnel` has a right on the tunnel |
| `AWS_ENDPOINT_URL_S3` | Both: `https://<account ID>.r2.cloudflarestorage.com`, or the address of the bucket's jurisdiction |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | Both: the R2 key of the stack's bucket, `state-local` for `tunnel` and `state` for `cloudflare` |
| `TF_VAR_ssh_hostname`, `TF_VAR_api_hostname` | Both, the same in each: the full names of SSH and of the Kubernetes API, in small letters. The task refuses a name in `example.com`, and the same name given twice |
| `TF_VAR_account_id` | `tunnel` |
| `TF_VAR_zone_id`, `TF_VAR_access_email` | `cloudflare` |
| `TF_VAR_tunnel_id` | `cloudflare`: `task tf STACK=tunnel -- output -raw tunnel_id` shows it once `tunnel` is applied |

The prompt gives the values to the environment of Terraform, and puts them nowhere else: not in a file, an argument, the screen or the shell's history. What is left of a paste is thrown away until nothing has come for a second, or for up to ten when the terminal says that the paste is not over, so it reaches neither the shell nor Terraform's question. What you paste before or after the prompt is shown, as in any terminal.

**Run `task check-state` after each `apply`.** It asks for `AWS_ENDPOINT_URL_S3`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in the same prompt, and refuses any other line: keep them in a note of their own, with the read-only key of `state`. It keeps the states in memory only, and prints a name and a count for each one, never a match. It fails when it finds something, and when it could not check a state or found none. On a finding, replace that secret, since it has to count as leaked, then take it out of the state.

**One exception, when `apply` cannot save its state.** Terraform then writes it to `errored.tfstate`, in the folder of the stack's `.terragrunt-cache` where it runs. Git ignores that file, but it holds IDs, the host names, for `cloudflare` the Access email, and for `tunnel` the server's public address once it is connected. Do not run `apply` again, and do not delete `.terragrunt-cache`: it is the only record of what was just changed. Instead:

1. `task tf STACK=<stack> -- state push errored.tfstate`, as is: Terraform finds the file. If it says that the state is locked, and no other `apply` is running, run `task tf STACK=<stack> -- force-unlock <ID>` first, with the ID that it shows.
2. `task plan STACK=<stack>` shows no change.
3. `find terraform -name errored.tfstate -delete`.

**Never paste the output of `plan`, `apply` or `tf` in public**: it shows IDs, the host names and the Access email, and a plan of `tunnel` can show the server's public address once the server is connected. Do not save a plan (`-out`) either: the file holds the values.

Apply `tunnel` first, then `cloudflare`, to change a host name too. `task test-terraform` tests the stacks and the prompt without any account, and `task test-check-state` tests the check of the states on an invented bucket, without any account either.

## Ansible

The server runs Debian 13, with Debian's own `ansible-core`. [ADR 0003](docs/adr/0003-debian-and-collections.md) says why, and why the hashes of the collections are committed instead of the collections.

| Command | What it does |
|---|---|
| `task collections` | Downloads the collections of `ansible/requirements.yml`, checks their SHA-256, then installs them in `ansible/collections/` |
| `task update-collections` | Writes the SHA-256 of each archive in `ansible/requirements.sha256`, after a change of the versions |
| `task test-collections` | Tests that install on invented collections, without the network |
| `task test-ansible` | Installs the collections and runs `ansible/site.yml` in a Debian 13 container. Needs Docker and the network |

`task collections` installs nothing when a hash is wrong, missing or left over, and what was installed before stays. `task test-ansible` fails when a collection needs a newer Ansible than Debian's.

## Updates

Renovate opens grouped pull requests once a week (GitHub Actions, container images, Terraform providers, Ansible collections, tools), only for releases at least 7 days old, and never automerges them. Security fixes are the exception: when GitHub vulnerability alerts report an advisory for a pinned dependency, Renovate's `vulnerabilityAlerts` defaults open its pull request at once, on its own, whatever the release's age, so the 7-day delay does not guard it: check that release by hand before merging. The k3s version gets its own pull request, since a bump is a cluster upgrade. The configuration is in [`renovate.json5`](renovate.json5).

On a pull request of Ansible collections, run `task update-collections` on its branch and commit `ansible/requirements.sha256`: Renovate changes the versions, not the hashes. Until then, `task test-ansible` fails.

After merging a tools pull request, run `task setup` again. When the ansible-core pin in `.mise.toml` changed, it also reinstalls ansible-lint, because mise does not reinstall a tool when only its options change.
