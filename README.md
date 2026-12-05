# mc2-bootstrap

Prepares a machine for mc2: a developer machine (tools, repositories, CLIs) or the
k3s server. Two implementations live here while one replaces the other:

| | |
|---|---|
| `mc2-bootstrap` | The Rust CLI, a full-screen wizard for macOS, Linux and Windows. **In progress** |
| `bootstrap.sh` | The bash script it replaces. Still the one that installs anything, and the one the server runs |

This repo is public so a fresh machine can fetch it without credentials. **Nothing
secret may ever be added to it.**

## `mc2-bootstrap`

```bash
cargo run                # the wizard
cargo run -- --help      # every flag
```

A binary of its own rather than `mc2 bootstrap`: it runs before mc2-wrappers is cloned,
and `mc2`, the daily CLI, is mc2-wrappers' own binary.

No release binaries yet; each target will be built on its own OS's runner.

### What works today

| | |
|---|---|
| Detecting the machine | OS and version, architecture, hostname, admin, desktop or headless, package manager, cloned repositories, installed tools |
| Developer and server setup | Suggested from the machine: only a headless Linux box run as root is taken for a server |
| GitHub sign-in | SSH key, the account it signs in as, and whether that account reaches `mc2-development` |
| The plan | Which repositories would be cloned and which tools are missing, and why each is needed |
| Server checks | The guards `bootstrap.sh --server` refuses on |
| Developer run | Installs the tools, clones the repositories, builds `mc2`, sets the machine and the agent up |

The server half still only checks: installing k3s is `bootstrap.sh --server`.

### Running the developer setup

Start in the wizard, or `--role`/`--repos` with one confirmation (`--yes` skips it), runs seven
steps on the terminal. Each skips what is already done, so running again resumes after a
failure:

1. The package manager: Homebrew on macOS and Linux (after Linux's compilers, from apt, dnf or
   pacman), Scoop on Windows, with Git, the Visual Studio C++ build tools when Rust is needed,
   and a check for Developer Mode.
2. The tools the repositories need, each from the source in `src/backend/models/package.rs`:
   formulas and casks, Scoop apps and buckets, winget for Windows apps, `cargo install` for
   what no package manager carries, rustup.rs for Rust. Then every tool is checked again.
3. GitHub: the SSH key, created when missing, and access to `mc2-development`.
4. The clones into `~/Work/mc2`.
5. `mc2`, built from mc2-wrappers into `~/.cargo/bin`.
6. `mc2 virtualize --install-shell`, then `--fwd install` on a cluster machine or `--setup`
   on a frontend one.
7. `mc2 agent --role`, `--memory-link <GitHub login>` and `--skills`.

What no program can do is listed at the end: joining the tailnet, Infisical's login, Docker
Desktop's Kubernetes, Developer Mode, Docker Desktop on Linux.

Every package name was checked against its registry: several obvious ones install another
program (`hl` on crates.io, `yq` in older apt) or do not exist (`kubectl` in Homebrew is
`kubernetes-cli`).

### Developer setup

It opens on the GitHub sign-in, since every repository is private. `s` signs in with
GitHub's device flow: a code to enter at `github.com/login/device`, after which the key
is created if missing and added to the account. The token is dropped afterwards. This
needs the mc2 OAuth App's client ID in `src/backend/services/github.rs`, which is not
registered yet.

Then a role, or the repositories ticked by hand. The tools follow the repositories, never
the role name:

| Role | Repositories |
|---|---|
| Frontend | Base + Frontend |
| Backend | Base + Backend |
| DevOps | Base + Infra |
| Everything | all of them |
| Choose repositories | whatever is ticked; already-cloned ones stay ticked |

The role is also what `mc2 agent --role` records for the coding agent: Frontend, Backend and
DevOps as themselves, Everything as `fullstack`; ticked repositories name none, so the person
picks one.

| Group | Repositories |
|---|---|
| Base | `mc2-wrappers`, `mc2-k8s`, `mc2-skills` (the agent's house rules), `mc2-memory` (each developer's agent memory) |
| Frontend | `mc2-ui` and the three apps |
| Backend | the APIs, `mc2-gateway`, `mc2-core`, `mc2-keycloak`, `mc2-python`, `mc2-rust`, `mc2-webhooks`, `mc2-realtime` |
| Infra | `mc2-terraform`, `mc2-actions`, `mc2-bootstrap` |

Each tool is tagged in the wizard with what brought it in (`frontend`, `rust`,
`cluster`, `infra`, …). `MC2_SSH_KEY` points at a key other than `~/.ssh/id_ed25519`.

### Server setup

Locked behind the server passphrase, unless `MC2_SERVER_PASSPHRASE` already matches.
It reads the same variables as `bootstrap.sh --server` and shows each check with its
fix. With no terminal it prints the checks and exits non-zero if any fails. `--ip`
overrides the detected address; `--no-tailnet` checks the first run on a new cluster.

### Layout

```
src/frontend/   the wizard: app, layouts, pages, components, composables, stores
src/backend/    models, services (what to do), clients (the OS, GitHub's API)
```

`?` opens the keymap.

## `bootstrap.sh`

One script, two modes, until `mc2-bootstrap` covers both.

| | |
|---|---|
| `--member` (default) | Developer Mac setup — clones the repos, symlinks `kube`/`virtualize` |
| `--server` | Installs k3s on a fresh Linux box. Needs no repos and no checkout |

### Member mode

```bash
git clone https://github.com/mc2-development/mc2-bootstrap.git
cd mc2-bootstrap && ./bootstrap.sh
```

Asks what you'll be working on, shows **one list** of every tool that answer needs and
this Mac lacks, and installs all of it on one yes — through Homebrew, which it installs
first if missing. Then it generates an SSH key if you have none and walks you through
adding it to GitHub, ignores `.DS_Store` machine-wide (`~/.config/git/ignore`, so no
repo needs the entry), clones the repos into `~/Work/mc2`, and symlinks the CLIs. A
frontend checkout finishes with `virtualize --setup` and `virtualize --doctor` run for
you; a backend one ends with the three commands that need Docker's Kubernetes on.

Declining installs nothing and prints the list, rather than leaving a half-built Mac
that fails its first real command. Re-running is safe: only what is missing is listed.

| Preset | Clones |
|---|---|
| Frontend | the three apps + `mc2-ui` |
| Backend | the APIs, gateway, migrator, both shared libs |
| Everything | all of the above |
| Choose myself | whatever you tick — the tools follow what was ticked |

The tools, and why each is on the list:

| Who | Tool | Why |
|---|---|---|
| everyone | `tailscale-app` (cask) | the dev tier answers only on the tailnet |
| everyone | `gitleaks`, `shellcheck`, `shfmt`, `yamlfmt` | the git hooks run them, and skip any that is missing — silently |
| frontend | `node`, `pnpm` | the Nuxt apps; `packageManager` pins pnpm's version. `virtualize -p mc2-ui --install` adds Chromium for its browser tests |
| frontend | `mkcert`, `nss` | the trusted certificate a frontend on the dev tier is served with (`https://platform-local.mc2-dev.com:3001`); `nss` lets Firefox trust it |
| frontend, no backend | `kubectl`, `yq` | read a frontend's tier settings from mc2-k8s (`kubectl kustomize`, no cluster) |
| Python or Rust | `taplo` | formats `pyproject.toml` and `Cargo.toml` |
| Python | `uv` | the toolchain; installs the interpreter each repo asks for |
| Rust | rustup (from rustup.rs), `cargo-deny`, `cargo-machete`, `cargo-watch` | the toolchain each repo pins; the advisory check CI fails on; unused dependencies; hot reload |
| backend | `docker-desktop` (cask), `kubectl`, `helm`, `yq`, `infisical`, `argo`, `argocd`, `hl`, `stripe` | the local cluster, its settings and credentials, the pipeline, readable logs, Stripe's test events forwarded to mc2-webhooks |

No IDE is installed: `virtualize --setup` writes run configurations for JetBrains and
VS Code alike, so the choice stays yours. Two steps stay manual because no script can
take them: switching on Kubernetes in Docker Desktop, and an admin registering this Mac
on the tailnet (`mc2 ops --tailnet register <id> <user>`).

**`tailscale` is checked for every preset, including Frontend.** Every
`mc2-dev.com` hostname resolves to the server's tailnet address and nothing else
answers from outside, so a machine that has not joined the tailnet cannot reach
the dev tier at all. Installed as a
cask (the macOS client is a GUI app that ships the CLI as a symlink); signing in
and being invited to the tailnet stay manual.

`mc2-rust` comes with the backend preset and is not optional there: the Rust
services declare it as a PATH dependency (`../mc2-rust`), so a checkout without
it fails at `cargo build` with a missing Cargo.toml rather than anything naming
the real problem. `mc2-python` is the same relationship for the FastAPI
services, resolved through uv rather than a path.

Frontend is deliberately the lighter path: those repos run against the deployed dev
tier, so that checkout needs no Docker, no kubectl and no kubeconfig — but it does
need tailscale, precisely *because* it runs against the deployed tier.

Doesn't touch the cluster. Afterwards (backend/everything), with Docker's Kubernetes on:

```bash
mc2 --install   # one-time
mc2 --reboot
virtualize --setup
```

### Server mode

Installs k3s on a fresh Linux box. Needs no repos and no checkout.

It runs on the box over ssh, as the account that logs in, through `sudo`. `sudo` drops
the caller's environment, so the variables go through `sudo env`. There are no prompts:
a missing variable is a refusal naming the fix rather than a default — a guard that
defaults is not a guard. This repo is public so a bare box can fetch it — **nothing
secret may ever be added to it**.

**A new cluster is two runs**, because the tailnet's control plane, headscale, runs in
the cluster this script installs. The first run installs k3s with only the box's own
address in the API certificate; behind a router that is the LAN address, passed with
`--ip`:

```bash
scp bootstrap.sh <user>@<LAN_IP>:
ssh -t <user>@<LAN_IP> 'sudo env MC2_SERVER_PASSPHRASE=... MC2_CONFIRM_HOSTNAME=$(hostname) \
  bash bootstrap.sh --server --no-tailnet --ip <LAN_IP>'
```

Once mc2-k8s has headscale answering (`mc2-k8s/docs/05-production-server.md`), the
second run joins the tailnet with a key from `mc2 ops --tailnet key server --dev`, adds
the tailnet address to `tls-san`, restarts k3s and checks the live certificate names it:

```bash
ssh -t <user>@<LAN_IP> 'sudo env MC2_SERVER_PASSPHRASE=... MC2_CONFIRM_HOSTNAME=$(hostname) \
  MC2_TS_AUTHKEY=... MC2_TS_LOGIN_SERVER=https://headscale.mc2-dev.com:8443 \
  bash bootstrap.sh --server --ip <LAN_IP>'
```

Repairing an existing box is the second command again, over the tailnet. The key is
preauthorized, tagged and valid for 24 hours, so the node joins as `tag:server`, its subnet
route is auto-approved by the tailnet policy, and it has no key expiry to lock anyone
out. `MC2_DISABLE_UFW=1` is needed only when ufw is active. `/var/log/mc2-bootstrap.log`
keeps every run.

Guards on every run: refuses non-Linux, refuses non-root, requires the shared passphrase
(an accident guard, not a security control), and the hostname named in advance.
`--no-tailnet` also refuses on a box that is already on a tailnet.

#### What it does

**Tailscale before k3s, unless `--no-tailnet`.** With only headscale's ports reachable
from outside, the tunnel is the only route to the host. `--accept-dns=false` is not
optional on a Kubernetes node — accepting tailnet DNS rewrites `/etc/resolv.conf`,
which is what CoreDNS forwards to, so in-cluster resolution breaks in a way that looks
like a CoreDNS bug.

**The API certificate's addresses live in `tls-san` in `/etc/rancher/k3s/config.yaml`**,
not in install flags, so a re-run can add the tailnet address to a running cluster. k3s
reconciles its serving certificate against `tls-san` at startup, which its docs do not
spell out, so the script reads the live certificate with `openssl` after the restart and
refuses if the address is missing, naming the secret and file to remove.

**Then k3s**, pinned to `K3S_VERSION`, with two install-time-only decisions:

| flag | why it cannot wait |
|---|---|
| `--secrets-encryption` | Otherwise every Secret sits base64-encoded in the datastore, where a snapshot or cloned disk hands over every password. Enabling it later needs a restart. |
| `--cluster-init` | Embedded etcd instead of SQLite. SQLite has **no snapshot mechanism at all** — `k3s etcd-snapshot` does not apply to it — so losing `state.db` loses the cluster, not just the data. |

Bundled Traefik and servicelb are kept. The script verifies encryption and the etcd
datastore actually came up rather than assuming the flags took: a cluster that came up
on SQLite looks completely healthy and simply has no backups, which is worth finding
out now rather than at a restore.

It also writes snapshot and kubelet settings to `/etc/rancher/k3s/config.yaml`
(6-hourly snapshots keeping 20; image GC at 70%/60%, because the kubelet's defaults do
not count the BuildKit cache PVC and the disk fills before it acts), raises inotify
limits to 8192/524288 in `/etc/sysctl.d`, caps the journal at 500M, and masks the sleep
targets and ignores the lid in `/etc/systemd/logind.conf.d` — a box that suspends takes
the cluster with it. All of these are files rather than flags, so re-running fixes an
existing node. Off-server snapshot upload needs bucket credentials and is not written
here.

It disables `ufw` when `MC2_DISABLE_UFW=1` and refuses otherwise: ufw filters flannel
VXLAN and the pod/service CIDRs and breaks networking in ways that look like application
bugs. The inbound firewall sits in front of the host instead: behind a router, only
8443/tcp and 3478/udp (headscale) are forwarded, and machines on the same LAN still
reach 22, 6443, 80 and 443.

#### Afterwards

The kubeconfig lands at `/root/mc2-server.kubeconfig` with context `mc2-server` — named
for the role, not the vendor, because the previous `mc2-hetzner` pair turned a provider
change into a rename across five files in four repos. Run through sudo, a copy goes to
the caller's home, which is what the closing text's `scp` fetches:

```bash
scp <user>@<TAILNET_IP>:mc2-server.kubeconfig ~/.kube/mc2-server.yaml
export KUBECONFIG=~/.kube/mc2-server.yaml && kubectl get nodes
```

Keep it as its own file. After the first run of a new cluster it points at the LAN
address; the second run rewrites it to the tailnet one. Everything else is
`mc2-k8s/docs/05-production-server.md`.
