#!/bin/bash
# Prepares a machine: --member sets up a developer Mac, --server installs k3s on a
# Linux host. The server mode runs over ssh through sudo, with every answer in the
# environment; see usage(). This repo is PUBLIC — nothing secret goes in it.
# No pipefail: ~27 pipelines rely on the first command being allowed to fail.
set -eu

GITHUB_OWNER="${GITHUB_OWNER:-mc2-development}"

# A non-login root environment can leave $HOME unset, and `set -u` aborts.
: "${HOME:=/root}"

WORK_DIR="$HOME/Work"
MC2_DIR="$WORK_DIR/mc2"
REPOS=(mc2-wrappers mc2-k8s mc2-core mc2-python mc2-rust mc2-gateway mc2-account-api mc2-platform-api mc2-crons mc2-operation-api mc2-accounting-api mc2-agent-api mc2-mailer-api mc2-webhooks mc2-payments-api mc2-activity-api mc2-realtime mc2-operation-frontend mc2-accounting-frontend mc2-platform-frontend mc2-ui)

# The default name, so ssh finds it with no ~/.ssh/config. Overridable, because a Mac
# with a work and a personal GitHub account has one key each and the default name is
# usually the personal one: MC2_SSH_KEY=~/.ssh/id_work ./bootstrap.sh --member
SSH_KEY="${MC2_SSH_KEY:-$HOME/.ssh/id_ed25519}"

# --- server mode settings -----------------------------------------------------

# An accident guard, not a security control. Change it: printf '%s' 'x' | shasum -a 256
SERVER_PASSPHRASE_SHA256="f8c87098a3fdd32415f48701a4d497433f0beaad98654a873b8755d424158ded"

# Named for the role, not the vendor: the last rename touched five files in four repos.
KUBECONFIG_OUT="/root/mc2-server.kubeconfig"
KUBE_CONTEXT_NAME="mc2-server"

# Unattended there is no terminal, so this is the only record of the run.
SERVER_LOG="/var/log/mc2-bootstrap.log"

# Pinned so a rebuild reproduces THIS cluster, not whatever "stable" means today.
K3S_VERSION="v1.36.4+k3s1"

# Server mode sets it: no spinner, since it animates into the log with \r forever.
UNATTENDED=""

# Every mc2-dev.com hostname resolves to this tailnet device.
MC2_TS_HOSTNAME="${MC2_TS_HOSTNAME:-mc2}"

# Advertised to the tailnet; must match mc2-k8s/overlays/<env>/data/clusterips.yaml.
K3S_SERVICE_CIDR="10.43.0.0/16"
# The tailnet's control plane. Ours since tailscale's trial ended; mc2-k8s/tools/headscale
# serves it, and it is the one mc2 hostname that answers on the public address.
MC2_LOGIN_SERVER="${MC2_TS_LOGIN_SERVER:-https://headscale.mc2-dev.com:8443}"

MODE="member"
IP_OVERRIDE=""
NO_TAILNET=""
usage() {
  cat <<'EOF'
Usage: bootstrap.sh [--member | --server] [options]

Modes:
  --member          Set up a developer Mac (default). Repos, GitHub SSH, CLI tools.
  --server          Set up a Linux k3s host. Installs k3s only — no repos, no SSH keys.

Options:
  --ip <address>    Server mode: the address k3s serves on. Detected when omitted;
                    behind a router, pass the LAN address.
  --no-tailnet      Server mode: k3s first, on a box whose tailnet does not exist yet
                    (headscale runs in this cluster). A later --server run without it
                    joins the tailnet and adds its address to the API certificate.
  -h, --help        Show this message.

Server mode takes every answer from the environment and asks nothing. sudo drops the
caller's environment, so pass the values through it:

  sudo env MC2_SERVER_PASSPHRASE=... MC2_CONFIRM_HOSTNAME=$(hostname) ... bash bootstrap.sh --server

A value that is missing is a refusal, not a default — a guard that defaults is not one.
Everything is tee'd to /var/log/mc2-bootstrap.log.

  MC2_SERVER_PASSPHRASE=...   The accident guard.
  MC2_CONFIRM_HOSTNAME=...    Must equal `hostname`: names the target in advance.
  MC2_TS_AUTHKEY=...          Pre-authorized, tagged, single-use (mc2 ops --tailnet key server).
  MC2_TS_LOGIN_SERVER=...     The headscale URL the key belongs to.
  MC2_DISABLE_UFW=1           Required only when ufw is active: it breaks pod networking.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --server)
      MODE="server"
      shift
      ;;
    --member)
      MODE="member"
      shift
      ;;
    --ip)
      IP_OVERRIDE="$2"
      shift 2
      ;;
    --no-tailnet)
      NO_TAILNET=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      echo ""
      usage
      exit 1
      ;;
  esac
done

# Runs a command with a spinner, or plain lines when there is no terminal.
run_with_spinner() {
  local msg="$1"
  shift

  # \r frames would turn the log into megabytes of carriage returns.
  if [[ -n "$UNATTENDED" || ! -t 1 ]]; then
    echo "      · $msg"
    if "$@" >>"${SERVER_LOG:-/dev/null}" 2>&1; then
      echo "      ✓ $msg"
      return 0
    fi
    echo "      ✗ $msg (failed)"
    tail -40 "${SERVER_LOG:-/dev/null}" 2>/dev/null || true
    exit 1
  fi

  local log
  log="$(mktemp)"
  "$@" >"$log" 2>&1 &
  local pid=$!
  local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    printf "\r      %s %s" "${frames:$i:1}" "$msg"
    i=$(((i + 1) % ${#frames}))
    sleep 0.1
  done
  # `wait` under `set -e` would abort before the failure branch could print the log.
  local status=0
  wait "$pid" || status=$?
  if [[ $status -eq 0 ]]; then
    printf "\r      ✓ %s\n" "$msg"
  else
    printf "\r      ✗ %s (failed)\n" "$msg"
    cat "$log"
    rm -f "$log"
    exit 1
  fi
  rm -f "$log"
}

# Arrow-key menu; already-cloned repos are locked on. Result in $CHECKED_ITEMS.
checkbox_menu() {
  set +e
  local items=("$@")
  local n=${#items[@]}
  local checked=() locked=()
  local i cur key key2

  for ((i = 0; i < n; i++)); do
    checked[i]=1
    if [[ -d "$MC2_DIR/${items[i]}" ]]; then locked[i]=1; else locked[i]=0; fi
  done

  cur=-1
  for ((i = 0; i < n; i++)); do
    if [[ ${locked[i]} -eq 0 ]]; then
      cur=$i
      break
    fi
  done

  draw() {
    for ((i = 0; i < n; i++)); do
      if [[ ${locked[i]} -eq 1 ]]; then
        printf "\r\033[K    \033[2m[x] %s (already installed)\033[0m\n" "${items[i]}"
        continue
      fi
      local mark=" "
      [[ ${checked[i]} -eq 1 ]] && mark="x"
      if [[ $i -eq $cur ]]; then
        printf "\r\033[K  > [%s] %s\n" "$mark" "${items[i]}"
      else
        printf "\r\033[K    [%s] %s\n" "$mark" "${items[i]}"
      fi
    done
  }

  if [[ $cur -eq -1 ]]; then
    draw
    CHECKED_ITEMS=("${items[@]}")
    set -e
    return
  fi

  tput civis 2>/dev/null
  draw
  while true; do
    IFS= read -rsn1 key
    if [[ $key == $'\x1b' ]]; then
      read -rsn2 key2
      if [[ $key2 == "[A" ]]; then
        for ((i = cur - 1; i >= 0; i--)); do
          [[ ${locked[i]} -eq 0 ]] && {
            cur=$i
            break
          }
        done
      elif [[ $key2 == "[B" ]]; then
        for ((i = cur + 1; i < n; i++)); do
          [[ ${locked[i]} -eq 0 ]] && {
            cur=$i
            break
          }
        done
      fi
    elif [[ $key == " " ]]; then
      if [[ ${checked[cur]} -eq 1 ]]; then checked[cur]=0; else checked[cur]=1; fi
    elif [[ -z $key ]]; then
      break
    fi
    printf "\033[%dA" "$n"
    draw
  done
  tput cnorm 2>/dev/null

  CHECKED_ITEMS=()
  for ((i = 0; i < n; i++)); do
    [[ ${checked[i]} -eq 1 ]] && CHECKED_ITEMS+=("${items[i]}")
  done
  set -e
}

banner() {
  cat <<'EOF'
                            ░██████
                           ░██   ░██
░█████████████   ░███████        ░██
░██   ░██   ░██ ░██    ░██   ░█████
░██   ░██   ░██ ░██         ░██
░██   ░██   ░██ ░██    ░██ ░██
░██   ░██   ░██  ░███████  ░████████
EOF
  echo ""
  echo "$1"
  echo "--------------------"
  echo ""
}

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  else
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  fi
}

# ==============================================================================
# SERVER MODE
# ==============================================================================
run_server_bootstrap() {
  # The first run and a repair pass the same variables over ssh, so there is no
  # interactive path: a missing value is a refusal.
  UNATTENDED=1
  banner "Server bootstrap (k3s)"

  # Before the guards: a refusal is what someone reads the log for.
  mkdir -p "$(dirname "$SERVER_LOG")"
  exec > >(tee -a "$SERVER_LOG") 2>&1
  echo "=== bootstrap.sh --server $(date -u +%FT%TZ) ==="

  # --- guard 1: platform -------------------------------------------------------
  # Before the passphrase: --server on a Mac deserves better than "wrong passphrase".
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "Refusing: --server provisions a Linux k3s host, but this is $(uname -s)."
    echo "Did you mean --member (the developer Mac setup)?"
    exit 1
  fi

  if [[ "$EUID" -ne 0 ]]; then
    echo "Refusing: --server needs root (it installs k3s as a systemd service)."
    echo "  Run it through sudo, passing the variables: sudo env MC2_...=... bash bootstrap.sh --server"
    exit 1
  fi

  # --- guard 2: passphrase -----------------------------------------------------
  local supplied="${MC2_SERVER_PASSPHRASE:-}"
  if [[ -z "$supplied" ]]; then
    echo "Refusing: MC2_SERVER_PASSPHRASE is not set. Pass it through sudo — see usage (--help)."
    exit 1
  fi

  if [[ "$(sha256_of "$supplied")" != "$SERVER_PASSPHRASE_SHA256" ]]; then
    echo "Refusing: passphrase does not match."
    exit 1
  fi
  unset supplied MC2_SERVER_PASSPHRASE
  echo "      ✓ Passphrase accepted"
  echo ""

  # --- detect identity ---------------------------------------------------------
  local hostname_here public_ip
  hostname_here="$(hostname)"
  if [[ -n "$IP_OVERRIDE" ]]; then
    public_ip="$IP_OVERRIDE"
  else
    # No provider metadata probe: it cost three seconds of timeout on every other host.
    public_ip="$(curl -sf --max-time 5 https://ifconfig.me 2>/dev/null || true)"
    [[ -z "$public_ip" ]] && public_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')"
  fi

  if [[ -z "$public_ip" ]]; then
    echo "Could not determine this machine's address. Pass it explicitly: --ip <address>"
    exit 1
  fi

  # --- guard 3: confirmation ---------------------------------------------------
  echo "About to install k3s on:"
  echo ""
  echo "      hostname   $hostname_here"
  echo "      address    $public_ip"
  [[ -n "$NO_TAILNET" ]] && echo "      tailnet    not yet (--no-tailnet)"
  echo ""
  echo "This installs a Kubernetes control plane and its bundled Traefik."

  # The machine is named in advance, by whoever runs the command.
  local typed="${MC2_CONFIRM_HOSTNAME:-}"
  if [[ -z "$typed" ]]; then
    echo "Refusing: MC2_CONFIRM_HOSTNAME is not set."
    echo "  Set it to this machine's hostname ('$hostname_here') to confirm the target."
    exit 1
  fi
  echo "      confirmed by MC2_CONFIRM_HOSTNAME=$typed"
  if [[ "$typed" != "$hostname_here" ]]; then
    echo "Refusing: '$typed' does not match '$hostname_here'."
    exit 1
  fi
  echo ""

  # --- [1/3] prerequisites -----------------------------------------------------
  echo "[1/3] Checking prerequisites"
  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=("curl")
  command -v systemctl >/dev/null 2>&1 || missing+=("systemd (systemctl)")
  # The API certificate is checked with it once k3s is up; missing then, it reads as a bad SAN.
  command -v openssl >/dev/null 2>&1 || missing+=("openssl")
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "      Missing: ${missing[*]}"
    echo "      Install these first, then re-run."
    exit 1
  fi
  echo "      ✓ curl, systemd and openssl present"

  # Before k3s, so the API certificate carries the tailnet address from the start; with
  # only headscale's port forwarded, the tunnel is the only route in from outside.
  if [[ -n "$NO_TAILNET" ]]; then
    # A node already on a tailnet would get a certificate without its tailnet address.
    if tailscale status >/dev/null 2>&1; then
      echo "Refusing: --no-tailnet, but this machine is already on a tailnet."
      echo "  Run --server without it, so the tailnet address goes into the certificate."
      exit 1
    fi
    echo "      · tailscale skipped (--no-tailnet): headscale runs in the cluster this installs"
  elif ! command -v tailscale >/dev/null 2>&1; then
    echo "      Installing tailscale (the only way into this host once the firewall is closed)"
    # The vendor script adds the signing key and the release channel; apt alone cannot.
    run_with_spinner "curl tailscale.com/install.sh | sh" \
      bash -c 'curl -fsSL https://tailscale.com/install.sh | sh'
  else
    echo "      ✓ tailscale already installed ($(tailscale version 2>/dev/null | head -1))"
  fi

  # Before `tailscale up`: without it the route is advertised by a node that cannot
  # carry it, and tailscale only warns. In sysctl.d, so a reboot keeps it.
  echo "      Enabling IP forwarding (a subnet router cannot work without it)"
  printf 'net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n' >/etc/sysctl.d/99-tailscale.conf
  sysctl --system >/dev/null 2>&1 || true
  if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" == "1" ]]; then
    echo "      ✓ net.ipv4.ip_forward = 1 (persisted in /etc/sysctl.d/99-tailscale.conf)"
  else
    echo "      ! IP forwarding is still off — the subnet route will be advertised but"
    echo "        carry no traffic, and tailscale will only warn about it."
  fi

  # Tailscale caps throughput without it, and warns in every future log.
  _iface="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
  if [[ -n "$_iface" ]] && command -v ethtool >/dev/null 2>&1; then
    ethtool -K "$_iface" rx-udp-gro-forwarding on rx-gro-list off >/dev/null 2>&1 \
      && echo "      ✓ UDP GRO forwarding tuned on $_iface"
  fi

  # Without a key this blocks on a browser URL, so it is never spinner-wrapped.
  # --accept-dns=false is not optional: tailnet DNS rewrites the resolv.conf CoreDNS
  # forwards to.
  _ts_routes="$(tailscale debug prefs 2>/dev/null | grep -A2 '"AdvertiseRoutes"' | grep -c "$K3S_SERVICE_CIDR" || true)"
  if [[ -n "$NO_TAILNET" ]]; then
    :
  elif tailscale status >/dev/null 2>&1 && [[ "${_ts_routes:-0}" -gt 0 ]]; then
    echo "      ✓ tailscale up, already advertising $K3S_SERVICE_CIDR"
  else
    echo ""
    # The control plane is ours: headscale, in the cluster this script is about to
    # install. That is less circular than it reads — headscale only has to be reachable
    # when a node registers, and on a rebuild it is already running from the PVC.
    _ts_login=()
    [[ -n "${MC2_TS_LOGIN_SERVER:-}" ]] && _ts_login=(--login-server="$MC2_TS_LOGIN_SERVER")
    if [[ -n "${MC2_TS_AUTHKEY:-}" ]]; then
      if [[ -z "${MC2_TS_LOGIN_SERVER:-}" ]]; then
        echo "Refusing: MC2_TS_AUTHKEY is set but MC2_TS_LOGIN_SERVER is not."
        echo "  A headscale key is not a tailscale key. Without the login server this"
        echo "  would be offered to tailscale.com, which rejects it — and the node would"
        echo "  join nothing while reporting success."
        exit 1
      fi
      echo "      Bringing tailscale up with a pre-authorized key as '$MC2_TS_HOSTNAME'."
      echo "      Control plane: $MC2_TS_LOGIN_SERVER"
      tailscale up \
        "${_ts_login[@]}" \
        --authkey="$MC2_TS_AUTHKEY" \
        --hostname="$MC2_TS_HOSTNAME" \
        --advertise-routes="$K3S_SERVICE_CIDR" \
        --accept-dns=false
      echo ""
      echo "      ✓ tailscale up as '$MC2_TS_HOSTNAME', advertising $K3S_SERVICE_CIDR"
      echo "        The route is approved by the tailnet policy (autoApprovers for"
      echo "        tag:server), which mc2-k8s/tools/headscale owns. Nothing to click."
    else
      echo "Refusing: MC2_TS_AUTHKEY is not set."
      echo "  Without a key 'tailscale up' blocks on a browser URL nobody is watching."
      echo "  Mint one: mc2 ops --tailnet key server --dev"
      echo "  No headscale yet (a new cluster)? Run with --no-tailnet first."
      exit 1
    fi
  fi

  # Resolved once: two later steps read it, and on a re-run an unset value silently
  # rewrote a working kubeconfig to a blocked address.
  ts_ip="$(tailscale ip -4 2>/dev/null | head -1 || true)"

  # ufw filters flannel VXLAN and the pod/service CIDRs: the cluster looks healthy and
  # DNS quietly fails. Firewall in front of the host instead: the provider's, or a router.
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    echo ""
    echo "      ! ufw is active. k3s needs it off, or explicitly opened for the"
    echo "        pod (10.42.0.0/16) and service (10.43.0.0/16) CIDRs — otherwise"
    echo "        pod networking and CoreDNS break in ways that look like app bugs."
    echo ""
    echo "        Recommended: disable ufw and firewall in front of the host — the"
    echo "        provider's firewall, or a router forwarding only 8443/tcp and 3478/udp."
    echo ""
    if [[ -z "${MC2_DISABLE_UFW:-}" ]]; then
      echo "Refusing: ufw is active and MC2_DISABLE_UFW is not set."
      echo "  Leaving ufw on breaks pod networking and CoreDNS in ways that look like"
      echo "  application bugs, so this is not something to decide by defaulting."
      exit 1
    fi
    ufw --force disable
    echo "      ✓ ufw disabled (MC2_DISABLE_UFW)"
  else
    echo "      ✓ ufw not active"
  fi

  # 128 instances is a desktop default and kubelet alone holds 25-40; past it a watcher
  # fails with "too many open files" and nothing crashes. OpenShift's numbers.
  echo ""
  echo "      Raising inotify limits (128 instances is a desktop default)"
  _sysctl_file=/etc/sysctl.d/99-mc2-inotify.conf
  printf 'fs.inotify.max_user_instances = 8192\nfs.inotify.max_user_watches = 524288\n' >"$_sysctl_file"
  sysctl --system >/dev/null 2>&1 || true
  _inst="$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo 0)"
  _watch="$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null || echo 0)"
  if [[ "$_inst" -ge 8192 ]]; then
    echo "      ✓ inotify: $_inst instances, $_watch watches (persisted in $_sysctl_file)"
  else
    echo "      ! inotify still reports $_inst instances after applying $_sysctl_file."
    echo "        Something else is overriding it — check /etc/sysctl.conf and"
    echo "        /etc/sysctl.d/*. Leaving it will cost you pod logs, silently."
  fi

  # /var also holds every image, the BuildKit cache and the datastore, and Alloy ships
  # the logs to Loki anyway. A drop-in, because upgrades rewrite the main config.
  echo "      Capping the systemd journal (default is 10% of /var)"
  mkdir -p /etc/systemd/journald.conf.d
  printf '[Journal]\nSystemMaxUse=500M\nSystemKeepFree=2G\n' >/etc/systemd/journald.conf.d/99-mc2.conf
  systemctl restart systemd-journald >/dev/null 2>&1 || true
  echo "      ✓ journal capped at 500M (/etc/systemd/journald.conf.d/99-mc2.conf)"

  # A machine that sleeps takes the whole cluster with it, and a laptop lid or a desktop
  # power profile does that by default. A VPS never had either, so this costs nothing there.
  echo "      Keeping the machine awake (no suspend, hibernate or lid action)"
  systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true
  mkdir -p /etc/systemd/logind.conf.d
  printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\nIdleAction=ignore\n' >/etc/systemd/logind.conf.d/99-mc2.conf
  systemctl reload systemd-logind >/dev/null 2>&1 || true
  echo "      ✓ sleep targets masked, lid ignored (/etc/systemd/logind.conf.d/99-mc2.conf)"

  # Image GC does not count the BuildKit cache PVC, so the defaults fill the disk before
  # it acts. In config.yaml, not INSTALL_K3S_EXEC, so a re-run fixes an existing node —
  # the API certificate's addresses too, which is how the tailnet one is added later.
  echo "      Writing the k3s config (certificate addresses, image GC, snapshots)"
  mkdir -p /etc/rancher/k3s
  _k3s_cfg=/etc/rancher/k3s/config.yaml
  if [[ -f "$_k3s_cfg" ]] && ! grep -q "image-gc-high-threshold" "$_k3s_cfg" 2>/dev/null; then
    echo "      ! $_k3s_cfg already exists and does not set image-gc thresholds."
    echo "        Not overwriting it — merge these by hand:"
    echo "          tls-san:"
    echo "            - \"$public_ip\""
    [[ -n "$ts_ip" ]] && echo "            - \"$ts_ip\""
    echo "          kubelet-arg:"
    echo "            - \"image-gc-high-threshold=70\""
    echo "            - \"image-gc-low-threshold=60\""
    echo "          etcd-snapshot-schedule-cron: \"0 */6 * * *\""
    echo "          etcd-snapshot-retention: 20"
  else
    # Snapshots stay local: off-server upload needs credentials, and this repo is public.
    {
      echo "tls-san:"
      echo "  - \"$public_ip\""
      if [[ -n "$ts_ip" ]]; then echo "  - \"$ts_ip\""; fi
      printf 'kubelet-arg:\n  - "image-gc-high-threshold=70"\n  - "image-gc-low-threshold=60"\netcd-snapshot-schedule-cron: "0 */6 * * *"\netcd-snapshot-retention: 20\n'
    } >"$_k3s_cfg"
    echo "      ✓ certificate for $public_ip${ts_ip:+ and $ts_ip}; image GC at 70%/60%;"
    echo "        etcd snapshots every 6h keeping 20 ($_k3s_cfg)"
    if systemctl is-active --quiet k3s 2>/dev/null; then
      echo "      ! k3s is already running and reads this file at startup. An address"
      echo "        missing from the API certificate is applied below with a restart;"
      echo "        any other change waits for:  systemctl restart k3s"
      echo "        (brief API-server outage; running pods are not restarted)"
    fi
  fi
  echo ""

  # --- [2/3] k3s ---------------------------------------------------------------
  echo "[2/3] Installing k3s"
  wait_ready() {
    for _ in $(seq 1 60); do
      /usr/local/bin/k3s kubectl get nodes 2>/dev/null | grep -q " Ready " && return 0
      sleep 2
    done
    return 1
  }
  # Exact, not a prefix: 100.114.126.1 must not match a stale 100.114.126.12.
  cert_names() {
    openssl s_client -connect 127.0.0.1:6443 </dev/null 2>/dev/null \
      | openssl x509 -noout -ext subjectAltName 2>/dev/null \
      | grep -qE "IP Address:${1//./\\.}(,|\$)"
  }
  # Read from the live certificate, not from what config.yaml just gained: a run cut off
  # before its restart, or a changed --ip, must still end with every address served.
  _wanted=("$public_ip")
  if [[ -n "$ts_ip" ]]; then _wanted+=("$ts_ip"); fi
  if systemctl is-active --quiet k3s 2>/dev/null; then
    _unnamed=()
    for _addr in "${_wanted[@]}"; do
      cert_names "$_addr" || _unnamed+=("$_addr")
    done
    if [[ ${#_unnamed[@]} -gt 0 ]]; then
      # The serving certificate is reconciled against tls-san at startup; the check
      # below is what proves it, since the k3s docs do not promise it.
      run_with_spinner "restarting k3s to add ${_unnamed[*]} to the API certificate" \
        systemctl restart k3s
      run_with_spinner "waiting for the node to become Ready" wait_ready
    else
      echo "      ✓ k3s already running, its certificate names ${_wanted[*]} — leaving it alone"
    fi
  else
    if [[ -n "$ts_ip" ]]; then
      echo "      ✓ tailscale detected ($ts_ip) — it is in the API certificate"
    elif [[ -z "$NO_TAILNET" ]]; then
      # Not silently: a cluster nobody can reach over the tailnet looks finished.
      echo "      ✗ tailscale is installed but has no IPv4 address."
      echo "        Fix it, then re-run:  tailscale up --login-server=\$MC2_TS_LOGIN_SERVER --advertise-routes=$K3S_SERVICE_CIDR --accept-dns=false"
      echo "        Or, on a new cluster whose headscale does not exist yet: --no-tailnet"
      exit 1
    fi
    # Two install-time-only decisions: --secrets-encryption (or a stolen snapshot hands
    # over every password) and --cluster-init (SQLite has no snapshot mechanism at all).
    run_with_spinner "curl get.k3s.io | sh ($K3S_VERSION)" \
      env INSTALL_K3S_VERSION="$K3S_VERSION" \
      INSTALL_K3S_EXEC="--secrets-encryption --cluster-init" \
      bash -c 'curl -sfL https://get.k3s.io | sh -'

    run_with_spinner "waiting for the node to become Ready" wait_ready
  fi

  for _addr in "${_wanted[@]}"; do
    if cert_names "$_addr"; then
      echo "      ✓ the API certificate names $_addr"
    else
      echo "      ✗ the API certificate does not name $_addr."
      echo "        First, $_k3s_cfg must list it under tls-san. If it does, k3s"
      echo "        keeps the certificate in the kube-system/k3s-serving secret and"
      echo "        /var/lib/rancher/k3s/server/tls/dynamic-cert.json; with both removed,"
      echo "        a restart issues a new one from tls-san. Then re-run this script."
      exit 1
    fi
  done
  echo ""

  # Absolute path: /usr/local/bin is not always on root's PATH in a non-login shell,
  # and a swallowed command-not-found would report a false negative.
  if /usr/local/bin/k3s secrets-encrypt status 2>/dev/null | grep -qi "enabled"; then
    echo "      ✓ secrets encrypted at rest"
  else
    echo "      ! secrets-at-rest encryption is NOT active. Check: k3s secrets-encrypt status"
    echo "        If k3s pre-dated this script, enabling it needs a restart:"
    echo "        add 'secrets-encryption: true' to /etc/rancher/k3s/config.yaml && systemctl restart k3s"
  fi

  # The only signal that --cluster-init took: a SQLite cluster looks healthy and simply
  # has no backup mechanism.
  if /usr/local/bin/k3s etcd-snapshot ls >/dev/null 2>&1; then
    echo "      ✓ datastore is etcd — k3s etcd-snapshot works"
  else
    echo "      ! datastore is NOT etcd, so no snapshot mechanism exists at all."
    echo "        On an existing node: add 'cluster-init: true' to"
    echo "        /etc/rancher/k3s/config.yaml and restart k3s, which migrates in place."
  fi
  echo ""

  # --- [3/3] kubeconfig --------------------------------------------------------
  echo "[3/3] Writing a remote-ready kubeconfig"
  # k3s names cluster, context and user all "default", which is how you deploy to the
  # wrong cluster. The address is the tailnet one; nothing else reaches 6443.
  if [[ -z "$ts_ip" ]]; then
    echo "      ! No tailscale address yet — this kubeconfig points at $public_ip, which"
    echo "        answers only where that address is reachable (the LAN, behind a router)."
    echo "        The run without --no-tailnet rewrites it to the tailnet address."
  fi
  kube_addr="${ts_ip:-$public_ip}"
  sed -e "s|https://127.0.0.1:6443|https://${kube_addr}:6443|" \
    -e "s|name: default|name: ${KUBE_CONTEXT_NAME}|g" \
    -e "s|cluster: default|cluster: ${KUBE_CONTEXT_NAME}|g" \
    -e "s|user: default|user: ${KUBE_CONTEXT_NAME}|g" \
    -e "s|current-context: default|current-context: ${KUBE_CONTEXT_NAME}|g" \
    /etc/rancher/k3s/k3s.yaml >"$KUBECONFIG_OUT"
  chmod 600 "$KUBECONFIG_OUT"
  echo "      ✓ $KUBECONFIG_OUT (context: $KUBE_CONTEXT_NAME)"

  # Root logs in over ssh nowhere it should, so the copy goes to whoever ran sudo.
  kube_user="root"
  kube_file="$KUBECONFIG_OUT"
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    _home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    if [[ -n "$_home" ]]; then
      kube_user="$SUDO_USER"
      kube_file="$_home/$(basename "$KUBECONFIG_OUT")"
      install -m 600 -o "$SUDO_USER" -g "$(id -gn "$SUDO_USER")" "$KUBECONFIG_OUT" "$kube_file"
      echo "      ✓ $kube_file (a copy $SUDO_USER can fetch)"
    fi
  fi
  echo ""

  echo "--------------------"
  echo "k3s is up. What is left, and who does it:"
  echo ""
  echo "1. Fetch the kubeconfig — its own file, never merged into ~/.kube/config:"
  echo ""
  echo "     scp ${kube_user}@${kube_addr}:${kube_file} ~/.kube/${KUBE_CONTEXT_NAME}.yaml"
  echo "     export KUBECONFIG=~/.kube/${KUBE_CONTEXT_NAME}.yaml && kubectl get nodes"
  echo ""
  echo "2. The inbound firewall sits in front of this host — a provider's, or a router"
  echo "   forwarding only 8443/tcp and 3478/udp. mc2-terraform/README.md says how to"
  echo "   verify it without locking yourself out."
  echo ""
  if [[ -n "$NO_TAILNET" ]]; then
    echo "3. Bring the platform up from mc2-k8s — see docs/05-production-server.md. Once"
    echo "   headscale answers, mint a key (mc2 ops --tailnet key server --dev) and run"
    echo "   this again without --no-tailnet: it joins the tailnet, adds that address to"
    echo "   the API certificate and rewrites the kubeconfig."
  else
    echo "3. Bring the platform up from mc2-k8s — see docs/05-production-server.md."
    echo "   The order there is a dependency chain, not a preference, and secrets now"
    echo "   come from Infisical rather than a laptop."
  fi
}

# ==============================================================================
# MEMBER MODE
# ==============================================================================
run_member_bootstrap() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Refusing: --member sets up a developer Mac, but this is $(uname -s)."
    echo "Did you mean --server (the k3s host setup)?"
    exit 1
  fi

  banner "Local dev bootstrap"

  # Before prerequisites: the answer decides which toolchains are installed.
  echo "[1/5] What will you be working on?"
  echo ""
  echo "  1) Frontend   — the three apps and the shared UI layer. No backend, no database."
  echo "  2) Backend    — the APIs, the gateway, migrations and the shared Python library."
  echo "  3) Everything — the whole platform."
  echo "  4) Choose repositories myself"
  echo ""
  read -rp "  Select [1-4]: " _role
  echo ""

  BASE_REPOS=(mc2-wrappers mc2-k8s)
  FRONTEND_REPOS=(mc2-ui mc2-operation-frontend mc2-accounting-frontend mc2-platform-frontend)
  # mc2-rust is not optional, the Rust services declare it as a path dependency.
  BACKEND_REPOS=(mc2-core mc2-python mc2-rust mc2-gateway mc2-account-api mc2-platform-api mc2-mailer-api mc2-webhooks mc2-payments-api mc2-activity-api mc2-realtime mc2-operation-api mc2-accounting-api mc2-agent-api mc2-crons)

  ROLE="everything"
  case "$_role" in
    1)
      ROLE="frontend"
      REPOS=("${BASE_REPOS[@]}" "${FRONTEND_REPOS[@]}")
      ;;
    2)
      ROLE="backend"
      REPOS=("${BASE_REPOS[@]}" "${BACKEND_REPOS[@]}")
      ;;
    3) REPOS=("${BASE_REPOS[@]}" "${FRONTEND_REPOS[@]}" "${BACKEND_REPOS[@]}") ;;
    4)
      echo "  (↑/↓ move, space toggle, enter confirm)"
      echo ""
      checkbox_menu "${REPOS[@]}"
      REPOS=("${CHECKED_ITEMS[@]}")
      ROLE="custom"
      ;;
    *)
      echo "  Unrecognised choice — cloning everything."
      REPOS=("${BASE_REPOS[@]}" "${FRONTEND_REPOS[@]}" "${BACKEND_REPOS[@]}")
      ;;
  esac
  echo "  Selected: $ROLE (${#REPOS[@]} repositories)"
  echo ""

  # Derived from the repos, not the role label, so "choose myself" behaves like a preset.
  NEEDS_PYTHON=false
  NEEDS_RUST=false
  NEEDS_NODE=false
  for repo in "${REPOS[@]}"; do
    case "$repo" in
      mc2-operation-api | mc2-accounting-api | mc2-agent-api | mc2-crons | mc2-python) NEEDS_PYTHON=true ;;
      mc2-gateway | mc2-account-api | mc2-platform-api | mc2-mailer-api | mc2-webhooks | mc2-payments-api | mc2-activity-api | mc2-realtime | mc2-core | mc2-rust) NEEDS_RUST=true ;;
      mc2-ui | mc2-operation-frontend | mc2-accounting-frontend | mc2-platform-frontend) NEEDS_NODE=true ;;
    esac
  done
  # Cargo.toml and pyproject.toml only; a frontend checkout has no TOML at all.
  NEEDS_TOML=false
  [[ "$NEEDS_PYTHON" == true || "$NEEDS_RUST" == true ]] && NEEDS_TOML=true
  # Only a backend checkout runs a local cluster. A frontend-only Mac runs against the
  # deployed dev, and needs kubectl and yq only to read that tier's settings from mc2-k8s.
  NEEDS_CLUSTER=false
  [[ "$NEEDS_PYTHON" == true || "$NEEDS_RUST" == true ]] && NEEDS_CLUSTER=true

  echo "[2/5] Installing the tools"

  if ! command -v brew >/dev/null 2>&1; then
    read -rp "      Homebrew isn't installed, and every tool below comes through it. Install it now? [Y/n] " ans
    if [[ "$ans" =~ ^[Nn]$ ]]; then
      echo "      Nothing can be installed without it: https://brew.sh, then re-run this script."
      exit 1
    fi
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    if [[ -x /opt/homebrew/bin/brew ]]; then
      eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [[ -x /usr/local/bin/brew ]]; then
      eval "$(/usr/local/bin/brew shellenv)"
    fi
    echo ""
  fi

  # A GUI app installed by hand puts no command on PATH until it is opened once, and a
  # cask over an existing app fails the whole bundle.
  present() {
    case "$1" in
      tailscale) command -v tailscale >/dev/null 2>&1 || [[ -d /Applications/Tailscale.app ]] ;;
      docker) command -v docker >/dev/null 2>&1 || [[ -d /Applications/Docker.app ]] ;;
      # The formula ships no `nss` command; certutil is what mkcert uses from it.
      nss) command -v certutil >/dev/null 2>&1 ;;
      *) command -v "$1" >/dev/null 2>&1 ;;
    esac
  }

  # One list for the role, installed on one answer: a tool declined on its own left a Mac
  # that failed its first real command, with nothing saying which tool was missing.
  WANT_NAMES=()
  WANT_WHY=()
  BREWFILE=""
  want() { # command  brewfile-line  why
    present "$1" && return 0
    WANT_NAMES+=("$1")
    WANT_WHY+=("$3")
    BREWFILE+="$2"$'\n'
  }

  want tailscale 'cask "tailscale-app"' "the dev tier answers only on the tailnet"
  want gitleaks 'brew "gitleaks"' "pre-commit: refuses a commit that stages a credential"
  want shellcheck 'brew "shellcheck"' "pre-push: lints the shell scripts"
  want shfmt 'brew "shfmt"' "pre-commit: formats the shell scripts"
  want yamlfmt 'brew "yamlfmt"' "pre-commit: formats YAML"
  if [[ "$NEEDS_NODE" == true ]]; then
    want node 'brew "node"' "runs the Nuxt apps"
    # packageManager in each package.json pins the version; pnpm switches to it itself.
    want pnpm 'brew "pnpm"' "installs and runs every JS repo"
    want mkcert 'brew "mkcert"' "a trusted certificate for a frontend on the dev tier"
    want nss 'brew "nss"' "lets Firefox trust that certificate"
    # The cluster block below adds both for a backend checkout; listed once either way.
    if [[ "$NEEDS_CLUSTER" != true ]]; then
      want kubectl 'brew "kubectl"' "reads a frontend's tier settings from mc2-k8s"
      want yq 'brew "yq"' "reads a frontend's tier settings from mc2-k8s"
    fi
  fi
  if [[ "$NEEDS_TOML" == true ]]; then
    want taplo 'brew "taplo"' "pre-commit: formats Cargo.toml and pyproject.toml"
  fi
  if [[ "$NEEDS_PYTHON" == true ]]; then
    want uv 'brew "uv"' "the Python toolchain; installs the interpreter each repo asks for"
  fi
  if [[ "$NEEDS_RUST" == true ]]; then
    want cargo-deny 'brew "cargo-deny"' "pre-push: the advisory and licence check CI fails on"
    want watchexec 'brew "watchexec"' "hot reload for the Rust services"
    want sqruff 'brew "sqruff"' "pre-commit: formats the SQL migrations"
  fi
  if [[ "$NEEDS_CLUSTER" == true ]]; then
    want docker 'cask "docker-desktop"' "runs the local cluster"
    want kubectl 'brew "kubectl"' "talks to the cluster"
    want helm 'brew "helm"' "installs Traefik locally"
    want yq 'brew "yq"' "renders each service's settings from mc2-k8s"
    # Its own tap: `brew install infisical` finds an unrelated formula.
    want infisical $'tap "infisical/get-cli"\nbrew "infisical/get-cli/infisical"' "hands each service its credentials at start"
    want argo 'brew "argo"' "reads the build pipeline"
    want argocd 'brew "argocd"' "reads what is deployed"
    want hl 'brew "hl"' "renders the services' JSON logs readably"
    # Its own tap, like infisical.
    want stripe $'tap "stripe/stripe-cli"\nbrew "stripe/stripe-cli/stripe"' "forwards Stripe's test events to mc2-webhooks on this Mac"
  fi
  # Neither has a formula: the rustup formula is keg-only and ships no rustup-init.
  NEEDS_RUSTUP=false
  # Every role, not only backend: mc2 itself is built with cargo.
  if ! command -v cargo >/dev/null 2>&1; then
    NEEDS_RUSTUP=true
    WANT_NAMES+=(rust)
    WANT_WHY+=("the Rust toolchain, from rustup.rs; each repo pins its version")
  fi
  NEEDS_MACHETE=false
  if [[ "$NEEDS_RUST" == true ]] && ! command -v cargo-machete >/dev/null 2>&1; then
    NEEDS_MACHETE=true
    WANT_NAMES+=(cargo-machete)
    WANT_WHY+=("pre-push: a dependency declared and never used")
  fi

  if [[ ${#WANT_NAMES[@]} -eq 0 ]]; then
    echo "      ✓ every tool for $ROLE is already here"
  else
    echo "      This machine needs:"
    echo ""
    for i in "${!WANT_NAMES[@]}"; do
      printf '        %-14s %s\n' "${WANT_NAMES[i]}" "${WANT_WHY[i]}"
    done
    echo ""
    read -rp "      Install all of it now? [Y/n] " ans
    if [[ "$ans" =~ ^[Nn]$ ]]; then
      echo ""
      echo "      Nothing installed. This is the list, for doing it by hand:"
      echo ""
      printf '%s' "$BREWFILE" | sed 's/^/        /'
      [[ "$NEEDS_RUSTUP" == true ]] && echo "        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
      [[ "$NEEDS_MACHETE" == true ]] && echo "        cargo install cargo-machete"
      exit 1
    fi
    echo ""
    # Not under the spinner: the casks ask for the macOS password, and a hidden prompt hangs.
    if [[ -n "$BREWFILE" ]]; then
      _brewfile="$(mktemp)"
      printf '%s' "$BREWFILE" >"$_brewfile"
      brew bundle install --file="$_brewfile"
      rm -f "$_brewfile"
    fi
    if [[ "$NEEDS_RUSTUP" == true ]]; then
      run_with_spinner "rustup (the stable toolchain)" \
        bash -c "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
    fi
    # PATH for the rest of this script; rustup wrote it into the shell profile for later.
    if [[ -f "$HOME/.cargo/env" ]]; then
      # shellcheck source=/dev/null
      source "$HOME/.cargo/env"
    fi
    if [[ "$NEEDS_MACHETE" == true ]]; then
      run_with_spinner "cargo install cargo-machete" cargo install --locked cargo-machete
    fi
  fi
  echo ""

  # Installed is not joined, and the difference is invisible until a request times out.
  # The client is tailscale's; the control plane is not, so there is no tailscale.com
  # account to sign into — the app has to be pointed at ours first.
  TAILNET_UP=false
  if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
    TAILNET_UP=true
  else
    echo "      ! tailscale is not joined yet. This tailnet is coordinated by headscale:"
    echo "          1. Open Tailscale (approve its system extension if macOS asks) ->"
    echo "             Log in -> the ⋯ menu -> 'Use custom coordination server' ->"
    echo "             $MC2_LOGIN_SERVER"
    echo "          2. The app shows a URL ending /register/<id>. Send that id to an"
    echo "             admin, who runs:  mc2 ops --tailnet register <id> <user>"
    echo "        Verify with:  tailscale status"
    echo ""
  fi

  # Exits 0 either way, so the check reads the output. One login per machine; the domain
  # is remembered in the profile. Infisical answers only on the tailnet.
  if [[ "$NEEDS_CLUSTER" == true ]] && command -v infisical >/dev/null 2>&1 \
    && infisical profile list 2>&1 | grep -q 'No login profiles found'; then
    if [[ "$TAILNET_UP" == true ]]; then
      read -rp "      infisical isn't logged in. Sign in now (opens a browser)? [Y/n] " ans
      if [[ ! "$ans" =~ ^[Nn]$ ]]; then
        infisical login --domain https://infisical.mc2-dev.com || true
      fi
    fi
    if infisical profile list 2>&1 | grep -q 'No login profiles found'; then
      echo "      ! Not logged in to Infisical, which answers only on the tailnet. Once joined:"
      echo "          infisical login --domain https://infisical.mc2-dev.com"
      echo "        Until then no backend service can start: its credentials live there."
      echo ""
    fi
  fi

  # The pass that proves the install worked: a bundle that failed partway still exits here
  # with the exact command for whatever did not land.
  MISSING=()
  command -v git >/dev/null 2>&1 || MISSING+=("git — xcode-select --install")
  for i in "${!WANT_NAMES[@]}"; do
    case "${WANT_NAMES[i]}" in
      rust) command -v cargo >/dev/null 2>&1 || MISSING+=("cargo — curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh") ;;
      *) present "${WANT_NAMES[i]}" || MISSING+=("${WANT_NAMES[i]} — see the brew output above") ;;
    esac
  done
  if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "      Still missing:"
    for m in "${MISSING[@]}"; do echo "        - $m"; done
    echo ""
    echo "      Fix these, then re-run this script; it picks up where it stopped."
    exit 1
  fi
  echo "      ✓ every tool for $ROLE is installed"

  if [[ "$NEEDS_CLUSTER" == true ]] && ! kubectl config get-contexts docker-desktop >/dev/null 2>&1; then
    echo "      ! Docker Desktop's Kubernetes isn't on yet — the one step no script can take:"
    echo "        open Docker Desktop -> Settings -> Kubernetes -> Enable Kubernetes"
  fi
  echo ""

  echo "[3/5] Setting up SSH access to GitHub"
  if [[ -f "$SSH_KEY" ]]; then
    echo "      ✓ Found existing key at $SSH_KEY"
  else
    read -rp "      Email for the SSH key comment: " SSH_EMAIL
    echo ""
    ssh-keygen -t ed25519 -C "$SSH_EMAIL" -f "$SSH_KEY" -N ""
    echo ""
    echo "      Key generated. Add the public key below to GitHub:"
    echo "      https://github.com/settings/ssh/new"
    echo ""
    cat "$SSH_KEY.pub"
    echo ""
    read -rp "      Press enter once you've added it..." _
  fi

  # Reaching a private repo, not merely authenticating. Every valid GitHub key passes
  # "successfully authenticated", so the old check went green on a personal account
  # with no access here and the run failed at the clone, blaming the repository.
  whoami_gh() {
    ssh -T git@github.com -o IdentitiesOnly=yes -i "$SSH_KEY" 2>&1 \
      | sed -n 's/^Hi \([^!]*\)!.*/\1/p'
  }

  echo "      Testing access with $SSH_KEY"
  until GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes" \
    git ls-remote "git@github.com:${GITHUB_OWNER}/mc2-wrappers.git" >/dev/null 2>&1; do
    _who="$(whoami_gh)"
    echo ""
    if [[ -n "$_who" ]]; then
      echo "      This key authenticates as '$_who', which cannot see ${GITHUB_OWNER}'s"
      echo "      repositories. Either that account needs an invitation, or this is the"
      echo "      wrong key — a Mac with a work and a personal account has one of each:"
      echo ""
      echo "        MC2_SSH_KEY=~/.ssh/id_work ./bootstrap.sh --member"
    else
      echo "      Couldn't authenticate. Add this public key to the GitHub account that"
      echo "      belongs to ${GITHUB_OWNER} (https://github.com/settings/ssh/new):"
      echo ""
      cat "$SSH_KEY.pub"
    fi
    echo ""
    read -rp "      Press enter to retry..." _
  done
  echo "      ✓ access confirmed as $(whoami_gh)"
  echo ""

  echo "[4/5] Cloning into $MC2_DIR"
  # Finder writes .DS_Store into every folder it opens. Ignored once per machine, in the
  # file git reads by default (or the one core.excludesFile names), so no repo carries
  # the entry and no commit ever picks one up.
  GIT_IGNORE="$(git config --global --get core.excludesFile || echo "$HOME/.config/git/ignore")"
  GIT_IGNORE="${GIT_IGNORE/#\~/$HOME}"
  if ! grep -qx '.DS_Store' "$GIT_IGNORE" 2>/dev/null; then
    mkdir -p "$(dirname "$GIT_IGNORE")"
    echo '.DS_Store' >>"$GIT_IGNORE"
    echo "      ✓ .DS_Store ignored machine-wide ($GIT_IGNORE)"
  fi
  mkdir -p "$MC2_DIR"
  for repo in "${REPOS[@]}"; do
    dest="$MC2_DIR/$repo"
    [[ -d "$dest" ]] && continue
    GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes" \
      run_with_spinner "$repo" git clone --quiet "git@github.com:${GITHUB_OWNER}/${repo}.git" "$dest"
  done
  echo ""

  echo "[5/5] Installing mc2"
  # One Rust binary for every tool, built once into ~/.cargo/bin rather than on every run.
  MC2_BIN="${CARGO_HOME:-$HOME/.cargo}/bin/mc2"
  if [[ ! -f "$MC2_DIR/mc2-wrappers/Cargo.toml" ]]; then
    echo "      ! mc2-wrappers was not cloned: 'mc2' will not exist until it is cloned and this"
    echo "        script re-run."
  elif ! command -v cargo >/dev/null 2>&1; then
    echo "      ! mc2 is a Rust CLI and cargo is not installed. Install Rust from rustup.rs, then:"
    echo "        cargo install --locked --path $MC2_DIR/mc2-wrappers"
  else
    run_with_spinner "mc2 (cargo install)" cargo install --locked --quiet --path "$MC2_DIR/mc2-wrappers"
    echo "        into ~/.cargo/bin; re-run after pulling mc2-wrappers to update it"
  fi
  echo ""

  if [[ -x "$MC2_BIN" ]]; then
    # Git hooks, tab completion for every shell, and the old bash commands' links removed.
    echo "      Installing git hooks and tab completion"
    "$MC2_BIN" virtualize --install-shell 2>&1 | sed 's/^/      /'
    echo ""
    # Docker Desktop's ClusterIPs are unreachable from the host, unlike dev and prod where
    # the node advertises the service CIDR. The agent keeps that tunnel up across reboots.
    if [[ "$NEEDS_CLUSTER" == true ]]; then
      "$MC2_BIN" virtualize --fwd install >/dev/null 2>&1 \
        && echo "      ✓ local forwards installed (starts at login; mc2 virtualize --fwd)" \
        || echo "      ! could not install the local forward agent: mc2 virtualize --fwd install"
    fi
  fi
  echo ""

  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ "$SCRIPT_DIR" == "$MC2_DIR/mc2-bootstrap" ]]; then
    : # already in place
  elif [[ -d "$MC2_DIR/mc2-bootstrap" ]]; then
    echo "Note: $MC2_DIR/mc2-bootstrap already exists — leaving $SCRIPT_DIR where it is."
  elif [[ "$(basename "$SCRIPT_DIR")" != "mc2-bootstrap" || ! -d "$SCRIPT_DIR/.git" ]]; then
    # This script gets copied around on its own, so $SCRIPT_DIR is often /tmp or
    # ~/Downloads; moving that would drag every unrelated file with it.
    echo "Note: $SCRIPT_DIR is not an mc2-bootstrap checkout — leaving it where it is."
    echo "      Clone it properly if you want it alongside the other repos:"
    echo "        git clone git@github.com:${GITHUB_OWNER}/mc2-bootstrap.git $MC2_DIR/mc2-bootstrap"
  else
    mv "$SCRIPT_DIR" "$MC2_DIR/mc2-bootstrap"
    echo "✓ Moved mc2-bootstrap into $MC2_DIR/mc2-bootstrap, alongside the other repos"
  fi
  echo ""

  echo "--------------------"
  # Keyed on what was cloned, not the preset: advice that cannot work is worse than none.
  if [[ "$NEEDS_CLUSTER" == false ]]; then
    # Nothing here depends on a cluster, so the rest is done rather than described.
    if [[ -x "$MC2_BIN" ]]; then
      "$MC2_BIN" virtualize --setup
      "$MC2_BIN" virtualize --doctor || true
    fi
    _example_app="mc2-platform-frontend"
    _example_port=":3001"
    for _candidate in mc2-platform-frontend mc2-operation-frontend mc2-accounting-frontend mc2-ui; do
      if [[ -d "$MC2_DIR/$_candidate" ]]; then
        _example_app="$_candidate"
        case "$_candidate" in
          mc2-platform-frontend) _example_port=":3001" ;;
          mc2-operation-frontend) _example_port=":3000" ;;
          mc2-accounting-frontend) _example_port=":3002" ;;
          mc2-ui) _example_port=":6006, Storybook" ;;
        esac
        break
      fi
    done
    echo "You're set up. Start an app against the deployed dev tier:"
    echo ""
    echo "  mc2 virtualize -p $_example_app --start   # $_example_port"
  else
    echo "You're set up. These bring the local cluster up — they need Docker"
    echo "Desktop's Kubernetes switched on and the tailnet joined:"
    echo ""
    echo "  mc2 ops --install            # one-time: Traefik and the secrets operator"
    echo "  mc2 ops --secrets"
    echo "  mc2 ops --reboot"
    echo "  mc2 virtualize --setup       # dependencies, IDE run configs, forwards"
    echo ""
    echo "Then 'mc2 virtualize --doctor' should be all green, and a service starts with:"
    echo ""
    echo "  mc2 virtualize -p mc2-gateway --start      # or the Run button its IDE config calls"
    echo ""
    echo "Or just 'mc2' for the interactive app."
  fi
  echo ""
  echo "Open a project in the IDE you prefer: --setup writes run configurations for"
  echo "JetBrains and VS Code alike."
}

if [[ -n "$NO_TAILNET" && "$MODE" != "server" ]]; then
  echo "--no-tailnet belongs to --server."
  exit 1
fi

case "$MODE" in
  server) run_server_bootstrap ;;
  *) run_member_bootstrap ;;
esac
