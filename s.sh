#!/usr/bin/env bash
# Plotham server setup (task 1.1). Run once on a fresh OVHcloud VPS with Ubuntu 24.04,
# from the KVM console of the OVHcloud Control Panel:
#
#   curl -fsSL https://mmccolt-afc.github.io/eu-pdf-demo/s.sh | sudo bash
#
# It updates the system; leaves open only SSH (keys only), HTTP and HTTPS; turns on
# automatic security updates and fail2ban; adds the user "plotham" with its own rootless
# Docker; installs Caddy for HTTPS; and installs a timer that pulls new versions of the
# code from GitHub with a read-only key and deploys them (deploy/server/pull.sh).
# Secrets are generated here and never leave the server. Safe to run again.
#
# The published file is built by deploy/server/make_setup.py, which puts pull.sh and the
# Caddyfile in place of the two @@...@@ markers below. Test mode (PLOTHAM_SETUP_TEST=1,
# used by .github/workflows/server-setup.yml): no firewall, SSH or swap changes, and Caddy
# uses local certificates.
set -euo pipefail

DOMAIN=${PLOTHAM_DOMAIN:-plotham.com}
REPO=${PLOTHAM_REPO:-git@github.com:mmccolt-afc/eu-pdf.git}
OPS_REPO=${PLOTHAM_OPS_REPO:-git@github.com:mmccolt-afc/plotham-ops.git}
TEST=${PLOTHAM_SETUP_TEST:-0}
APP_USER=plotham
APP_HOME=/home/$APP_USER

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root: curl -fsSL https://mmccolt-afc.github.io/eu-pdf-demo/s.sh | sudo bash" >&2
    exit 1
fi
. /etc/os-release
if [ "${ID:-}" != ubuntu ]; then
    echo "This script is for Ubuntu (found: ${ID:-unknown})." >&2
    exit 1
fi
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
# A fresh server may still be updating itself: wait for the package lock instead of failing.
apt() { apt-get -qq -o DPkg::Lock::Timeout=900 "$@"; }

say "1/9 System update and packages (a few minutes)"
apt update
# The test runner has hundreds of preinstalled packages; only a real server upgrades them all.
if [ "$TEST" != 1 ]; then
    apt -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade >/dev/null
fi
apt -y install acl ca-certificates curl gnupg git jq rsync openssl ufw fail2ban \
    unattended-upgrades uidmap dbus-user-session slirp4netns >/dev/null
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
    | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
chmod a+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o /etc/apt/sources.list.d/caddy-stable.list
chmod a+r /etc/apt/sources.list.d/caddy-stable.list
apt update
apt -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
    docker-compose-plugin docker-ce-rootless-extras caddy >/dev/null
# Only the rootless Docker of the user "plotham" runs on this server.
systemctl disable --now docker.service docker.socket >/dev/null 2>&1 || true
if [ "$TEST" != 1 ] && ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap -q /swapfile
    swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

say "2/9 Firewall and SSH"
if [ "$TEST" != 1 ]; then
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    for rule in 22/tcp 80/tcp 443/tcp 443/udp; do ufw allow "$rule" >/dev/null; done
    ufw --force enable >/dev/null
    # "00-" so it wins over 50-cloud-init.conf: sshd keeps the first value it reads.
    cat > /etc/ssh/sshd_config.d/00-plotham.conf <<'EOF'
# Plotham: SSH with keys only. The KVM console of OVHcloud still accepts the password.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
    # Ubuntu 24.04 starts sshd on the first connection, and only then creates /run/sshd,
    # without which "sshd -t" fails.
    install -d -m 0755 /run/sshd
    sshd -t
    systemctl try-reload-or-restart ssh
fi

say "3/9 Automatic security updates and fail2ban"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52plotham-unattended-upgrades <<'EOF'
// Plotham: restart at night when an update needs it; the containers start again by themselves.
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "03:30";
EOF
systemctl enable --now fail2ban >/dev/null 2>&1 || true

say "4/9 User $APP_USER with rootless Docker"
id "$APP_USER" >/dev/null 2>&1 || adduser --disabled-password --gecos "" "$APP_USER" >/dev/null
uid=$(id -u "$APP_USER")
# No inherited ACLs in the user's files: rootless Docker cannot copy them into containers.
setfacl -R -b -k "$APP_HOME"
# Memory and CPU limits of the containers need these cgroup controllers in the user session.
mkdir -p /etc/systemd/system/user@.service.d
cat > /etc/systemd/system/user@.service.d/delegate.conf <<'EOF'
[Service]
Delegate=cpu cpuset io memory pids
EOF
systemctl daemon-reload
loginctl enable-linger "$APP_USER"
systemctl start "user@$uid.service"
# Ubuntu 24.04 lets programs create user namespaces only with an AppArmor profile; the
# apparmor package ships one for rootlesskit, this adds it if missing.
if ! grep -rqs '/usr/bin/rootlesskit' /etc/apparmor.d/; then
    cat > /etc/apparmor.d/usr.bin.rootlesskit <<'EOF'
abi <abi/4.0>,
include <tunables/global>

/usr/bin/rootlesskit flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.rootlesskit>
}
EOF
    systemctl reload apparmor 2>/dev/null || systemctl restart apparmor
fi
# Runs a command as the user with a clean environment of its own (nothing of root's).
as_user() {
    runuser -u "$APP_USER" -- env -i HOME="$APP_HOME" USER="$APP_USER" LOGNAME="$APP_USER" \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"
}
for _ in $(seq 30); do [ -S "/run/user/$uid/bus" ] && break; sleep 1; done
if ! as_user systemctl --user is-active --quiet docker; then
    if ! as_user dockerd-rootless-setuptool.sh install >/dev/null; then
        journalctl --no-pager -n 40 _UID="$uid" || true
        exit 1
    fi
fi
as_user systemctl --user enable --now docker 2>/dev/null
if ! grep -q DOCKER_HOST "$APP_HOME/.bashrc"; then
    cat >> "$APP_HOME/.bashrc" <<EOF
export XDG_RUNTIME_DIR=/run/user/$uid
export DOCKER_HOST=unix:///run/user/$uid/docker.sock
EOF
fi
for _ in $(seq 30); do
    as_user env DOCKER_HOST="unix:///run/user/$uid/docker.sock" docker info >/dev/null 2>&1 && break
    sleep 2
done
as_user env DOCKER_HOST="unix:///run/user/$uid/docker.sock" docker info --format 'Docker {{.ServerVersion}}, rootless'

say "5/9 Keys of the server"
install -d -m 700 -o "$APP_USER" -g "$APP_USER" "$APP_HOME/.ssh"
for key in deploy ops; do
    file=$APP_HOME/.ssh/${key}_key
    [ -f "$file" ] || as_user ssh-keygen -q -t ed25519 -N "" -C "plotham-server-$key" -f "$file"
done
# GitHub's SSH host keys from its HTTPS API: no "trust on first use".
curl -fsS https://api.github.com/meta | jq -r '.ssh_keys[] | "github.com " + .' > "$APP_HOME/.ssh/known_hosts_github"
[ -s "$APP_HOME/.ssh/known_hosts_github" ]
chown "$APP_USER:$APP_USER" "$APP_HOME/.ssh/known_hosts_github"

say "6/9 Secrets (they stay on this server)"
install -d -m 700 -o "$APP_USER" -g "$APP_USER" "$APP_HOME/env"
env_file=$APP_HOME/env/staging.env
if [ ! -f "$env_file" ]; then
    (
        umask 077
        for name in POSTGRES_PASSWORD PLOTHAM_SIGNING_SECRET PLOTHAM_RENDERER_TOKEN PLOTHAM_CHARTS_TOKEN; do
            echo "$name=$(openssl rand -hex 32)"
        done > "$env_file"
    )
    chown "$APP_USER:$APP_USER" "$env_file"
fi

say "7/9 Web server (Caddy)"
install -d -m 755 -o "$APP_USER" -g "$APP_USER" /srv/plotham /srv/plotham/public /srv/plotham/staging /srv/plotham/production
install -d -m 755 /usr/local/lib/plotham /etc/plotham
if [ "$TEST" = 1 ]; then touch /etc/plotham/test-mode; else rm -f /etc/plotham/test-mode; fi
{
    echo "# Plotham server ($(hostname)): public parts of its SSH keys, safe to publish."
    echo "# deploy: read-only deploy key of the repository eu-pdf"
    echo "# ops: deploy key with write access to the repository plotham-ops"
    for key in deploy ops; do
        printf '%s %s\n' "$key" "$(cat "$APP_HOME/.ssh/${key}_key.pub")"
    done
} > /srv/plotham/public/keys.txt
chmod 644 /srv/plotham/public/keys.txt
# Installs the Caddyfile and pull.sh from the deployed checkout (deploy.sh runs it through sudo).
cat > /usr/local/sbin/plotham-apply <<'EOF'
#!/bin/sh
# Plotham: install deploy/server/Caddyfile and deploy/server/pull.sh from the deployed
# checkout. The files are read as the user plotham, so they cannot point to root's files.
set -eu
src=/home/plotham/eu-pdf/deploy/server
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
runuser -u plotham -- cat "$src/Caddyfile" > "$tmp/Caddyfile"
runuser -u plotham -- cat "$src/pull.sh" > "$tmp/pull.sh"
if [ -e /etc/plotham/test-mode ]; then
    awk 'done == 0 && $0 == "{" { print; print "\tlocal_certs\n\tskip_install_trust"; done = 1; next } { print }' \
        "$tmp/Caddyfile" > "$tmp/Caddyfile.test"
    mv "$tmp/Caddyfile.test" "$tmp/Caddyfile"
fi
caddy validate --config "$tmp/Caddyfile" --adapter caddyfile >/dev/null
bash -n "$tmp/pull.sh"
install -m 644 "$tmp/Caddyfile" /etc/caddy/Caddyfile
install -m 755 "$tmp/pull.sh" /usr/local/lib/plotham/pull.sh
systemctl reload caddy
echo "installed: Caddyfile, pull.sh"
EOF
chmod 755 /usr/local/sbin/plotham-apply
echo "$APP_USER ALL=(root) NOPASSWD: /usr/local/sbin/plotham-apply" > /etc/sudoers.d/plotham-apply
chmod 440 /etc/sudoers.d/plotham-apply
visudo -cqf /etc/sudoers.d/plotham-apply
cat > /etc/caddy/Caddyfile <<'PLOTHAM_CADDYFILE_END'
# Caddy on the Plotham server (task 1.2): HTTPS with Let's Encrypt certificates.
# Installed by setup.sh, later versions by /usr/local/sbin/plotham-apply (deploy.sh).
# Production: plotham.com and its subdomains (127.0.0.1:8091). Staging:
# staging.plotham.com and *.staging.plotham.com (127.0.0.1:8090); staging is not for
# search engines, so every answer there carries X-Robots-Tag: noindex.
{
	servers {
		protocols h1 h2 h3
	}
}

(common) {
	header {
		Strict-Transport-Security "max-age=31536000"
		X-Content-Type-Options "nosniff"
		Referrer-Policy "strict-origin-when-cross-origin"
		-Server
	}
	encode zstd gzip
	# Public parts of the server's keys and its short state (see pull.sh).
	handle_path /.well-known/plotham/* {
		root * /srv/plotham/public
		file_server
	}
}

(staging) {
	import common
	header X-Robots-Tag "noindex, nofollow"
}

# Production

plotham.com {
	import common
	handle {
		root * /srv/plotham/production/site
		file_server
	}
	handle_errors 404 {
		root * /srv/plotham/production/site
		rewrite * /404.html
		file_server
	}
}

www.plotham.com {
	import common
	redir https://plotham.com{uri} permanent
}

docs.plotham.com {
	import common
	handle {
		root * /srv/plotham/production/docs
		file_server
	}
	handle_errors 404 {
		root * /srv/plotham/production/docs
		rewrite * /404.html
		file_server
	}
}

api.plotham.com, app.plotham.com {
	import common
	handle {
		reverse_proxy 127.0.0.1:8091
	}
}

# Staging

staging.plotham.com {
	import staging
	handle {
		root * /srv/plotham/staging/site
		file_server
	}
	handle_errors 404 {
		root * /srv/plotham/staging/site
		rewrite * /404.html
		file_server
	}
}

docs.staging.plotham.com {
	import staging
	handle {
		root * /srv/plotham/staging/docs
		file_server
	}
	handle_errors 404 {
		root * /srv/plotham/staging/docs
		rewrite * /404.html
		file_server
	}
}

api.staging.plotham.com, app.staging.plotham.com {
	import staging
	handle {
		reverse_proxy 127.0.0.1:8090
	}
}

# Before the domain points here: keys and state by the server's address, plain HTTP.
http:// {
	handle_path /.well-known/plotham/* {
		root * /srv/plotham/public
		file_server
	}
	handle {
		respond 404
	}
}
PLOTHAM_CADDYFILE_END
if [ "$TEST" = 1 ]; then
    awk 'done == 0 && $0 == "{" { print; print "\tlocal_certs\n\tskip_install_trust"; done = 1; next } { print }' \
        /etc/caddy/Caddyfile > /etc/caddy/Caddyfile.test
    mv /etc/caddy/Caddyfile.test /etc/caddy/Caddyfile
fi
chmod 644 /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy

say "8/9 Automatic deployment from GitHub"
cat > /usr/local/lib/plotham/pull.sh <<'PLOTHAM_PULL_END'
#!/usr/bin/env bash
# Plotham: pull new versions from GitHub and deploy them (task 1.3).
#
# Runs every minute as the user "plotham" (plotham-pull.timer, see setup.sh). Staging
# follows main (~/eu-pdf); production runs the release named on main in
# deploy/server/production.version (~/eu-pdf-prod). The code comes with
# the read-only key ~/.ssh/deploy_key, so GitHub holds no secrets of the server. After
# each deployment or task the server pushes its logs and state to the private repository
# plotham-ops with ~/.ssh/ops_key; anyone can see only the short public state at
# /.well-known/plotham/status.json (staging) and production.json.
#
# One-off tasks: deploy/server/tasks/NNNN-name.sh run once each, as "plotham", and their
# output goes to plotham-ops too. A new version of this file is installed by
# /usr/local/sbin/plotham-apply when deploy.sh finds a change.
set -uo pipefail

REPO=${PLOTHAM_REPO:?}
OPS_REPO=${PLOTHAM_OPS_REPO:?}
home=${HOME:?}
src=$home/eu-pdf
prod=$home/eu-pdf-prod
state=$home/state
ops=$home/ops
public=/srv/plotham/public

mkdir -p "$state/logs"
exec 9>"$state/lock"
flock -n 9 || exit 0

stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# git over SSH with one of the server's keys and GitHub's published host keys.
git_with() {
    local key=$1
    shift
    GIT_SSH_COMMAND="ssh -i $home/.ssh/$key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$home/.ssh/known_hosts_github -o ConnectTimeout=20" \
        git "$@"
}

# What anyone may see: the state and the deployed version, no logs.
public_status() {
    local commit
    commit=$(head -c 12 "$state/deployed" 2>/dev/null || true)
    jq -n --arg state "$1" --arg commit "$commit" --arg at "$(stamp)" \
        '{environment: "staging", state: $state, commit: $commit, checked_at: $at}' \
        > "$public/.status.json" && mv "$public/.status.json" "$public/status.json"
}

# The same for production, with the name of its version.
production_status() {
    local commit version
    commit=$(head -c 12 "$state/production-deployed" 2>/dev/null || true)
    version=$(cat "$state/production-version" 2>/dev/null || true)
    jq -n --arg state "$1" --arg version "$version" --arg commit "$commit" --arg at "$(stamp)" \
        '{environment: "production", state: $state, version: $version, commit: $commit, checked_at: $at}' \
        > "$public/.production.json" && mv "$public/.production.json" "$public/production.json"
}

# Private report: new logs and the state of the server go to plotham-ops.
report() {
    touch "$state/unreported"
    if [ ! -d "$ops/.git" ]; then
        rm -rf "$ops"
        git_with ops_key clone -q "$OPS_REPO" "$ops" 2>"$state/ops-error.txt" || return 0
    fi
    (
        set -e
        cd "$ops"
        if git_with ops_key fetch -q origin 2>/dev/null && git rev-parse -q --verify origin/main >/dev/null; then
            git reset -q --hard origin/main
        fi
        mkdir -p logs
        for file in "$state"/logs/*.log; do
            [ -e "$file" ] || continue
            [ -e "logs/$(basename "$file")" ] || cp "$file" logs/
        done
        # Keep the last 100 logs.
        find logs -maxdepth 1 -name '*.log' | sort | head -n -100 | xargs -r rm -f
        {
            echo "updated:  $(stamp)"
            echo "deployed: $(cat "$state/deployed" 2>/dev/null || true)"
            echo "failed:   $(cat "$state/failed" 2>/dev/null || true)"
            echo "production: $(cat "$state/production-version" 2>/dev/null || true) $(cat "$state/production-deployed" 2>/dev/null || true)"
            echo "production failed: $(cat "$state/production-failed" 2>/dev/null || true)"
            echo
            uptime
            echo
            df -h /
            echo
            free -m
            echo
            docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>&1 || true
        } > status.txt
        git add -A
        git -c user.name="plotham server" -c user.email=server@plotham.invalid commit -qm "$1" || true
        git_with ops_key push -q origin HEAD:main
    ) >"$state/ops-error.txt" 2>&1 && rm -f "$state/unreported"
    return 0
}

# 1. The code of main.
if [ ! -d "$src/.git" ]; then
    rm -rf "$src"
    if ! git_with deploy_key clone -q --branch main "$REPO" "$src" 2>"$state/clone-error.txt"; then
        public_status waiting-for-key
        exit 0
    fi
fi
cd "$src" || exit 1
if ! git_with deploy_key fetch -q origin main 2>"$state/fetch-error.txt"; then
    public_status fetch-failed
    exit 0
fi
target=$(git rev-parse FETCH_HEAD)
deployed=$(cat "$state/deployed" 2>/dev/null || true)
failed=$(cat "$state/failed" 2>/dev/null || true)

# 2. Deploy a new version; a version that failed is tried again only with ~/state/force.
if [ "$target" != "$deployed" ] && { [ "$target" != "$failed" ] || [ -e "$state/force" ]; }; then
    rm -f "$state/force"
    git reset -q --hard "$target"
    log=$state/logs/$(date -u +%Y%m%dT%H%M%SZ)-deploy-${target:0:7}.log
    public_status deploying
    timeout 45m bash deploy/server/deploy.sh "$deployed" >"$log" 2>&1
    code=$?
    if [ "$code" -eq 0 ]; then
        echo "$target" > "$state/deployed"
        rm -f "$state/failed"
        public_status ok
        report "deploy ${target:0:7}: ok"
    else
        echo "exit code: $code" >>"$log"
        echo "$target" > "$state/failed"
        public_status failed
        report "deploy ${target:0:7}: failed (exit code $code)"
    fi
elif [ "$target" = "$failed" ]; then
    public_status failed
else
    public_status ok
fi

# 3. Production: the commit of main named in deploy/server/production.version (as the
# file is on main now), in its own checkout. As for staging, a version that failed is
# tried again only with ~/state/production-force. Nothing happens while the file is missing.
release=$(git show "$target:deploy/server/production.version" 2>/dev/null || true)
prod_version=$(printf '%s\n' "$release" | sed -n 's/^version=\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | tail -n 1)
prod_commit=$(printf '%s\n' "$release" | sed -n 's/^commit=\([0-9a-f]\{40\}\)$/\1/p' | tail -n 1)
if [ -n "$prod_version" ] && [ -n "$prod_commit" ]; then
    prod_deployed=$(cat "$state/production-deployed" 2>/dev/null || true)
    prod_failed=$(cat "$state/production-failed" 2>/dev/null || true)
    if [ "$prod_commit" != "$prod_deployed" ] \
        && { [ "$prod_commit" != "$prod_failed" ] || [ -e "$state/production-force" ]; }; then
        if [ ! -d "$prod/.git" ]; then
            rm -rf "$prod"
            git_with deploy_key clone -q --no-checkout "$REPO" "$prod" 2>"$state/production-fetch-error.txt"
        fi
        if ! cd "$prod" 2>/dev/null \
            || ! git_with deploy_key fetch -q origin main 2>"$state/production-fetch-error.txt"; then
            production_status fetch-failed
        elif ! git cat-file -e "$prod_commit^{commit}" 2>/dev/null; then
            production_status unknown-commit
        else
            rm -f "$state/production-force"
            git checkout -q -f --detach "$prod_commit"
            log=$state/logs/$(date -u +%Y%m%dT%H%M%SZ)-production-$prod_version.log
            production_status deploying
            PLOTHAM_ENV=production timeout 45m bash deploy/server/deploy.sh "$prod_deployed" >"$log" 2>&1
            code=$?
            if [ "$code" -eq 0 ]; then
                echo "$prod_commit" > "$state/production-deployed"
                echo "$prod_version" > "$state/production-version"
                rm -f "$state/production-failed"
                production_status ok
                report "production $prod_version (${prod_commit:0:7}): ok"
            else
                echo "exit code: $code" >>"$log"
                echo "$prod_commit" > "$state/production-failed"
                production_status failed
                report "production $prod_version (${prod_commit:0:7}): failed (exit code $code)"
            fi
        fi
        cd "$src" || exit 1
    elif [ "$prod_commit" = "$prod_failed" ]; then
        production_status failed
    else
        production_status ok
    fi
fi

# 4. One-off tasks from the repository, each once.
for task in deploy/server/tasks/[0-9]*.sh; do
    [ -e "$task" ] || continue
    name=$(basename "$task")
    grep -qxF "$name" "$state/tasks-done" 2>/dev/null && continue
    echo "$name" >> "$state/tasks-done"
    log=$state/logs/$(date -u +%Y%m%dT%H%M%SZ)-task-${name%.sh}.log
    timeout 15m bash "$task" >"$log" 2>&1
    echo "exit code: $?" >>"$log"
    report "task $name"
done

# 5. A report that could not be sent is sent again; the state goes out once a day.
if [ -e "$state/unreported" ]; then
    report "retry"
fi
if [ ! -e "$state/heartbeat" ] || [ -n "$(find "$state/heartbeat" -mmin +1440 2>/dev/null)" ]; then
    touch "$state/heartbeat"
    report "daily state"
fi
exit 0
PLOTHAM_PULL_END
chmod 755 /usr/local/lib/plotham/pull.sh
cat > /etc/plotham/pull.env <<EOF
PLOTHAM_REPO=$REPO
PLOTHAM_OPS_REPO=$OPS_REPO
EOF
cat > /etc/systemd/system/plotham-pull.service <<EOF
[Unit]
Description=Plotham: pull new versions from GitHub and deploy them
After=network-online.target user@$uid.service
Wants=network-online.target

[Service]
Type=oneshot
User=$APP_USER
Group=$APP_USER
EnvironmentFile=/etc/plotham/pull.env
Environment=HOME=$APP_HOME XDG_RUNTIME_DIR=/run/user/$uid DOCKER_HOST=unix:///run/user/$uid/docker.sock
ExecStart=/usr/local/lib/plotham/pull.sh
Nice=5
EOF
cat > /etc/systemd/system/plotham-pull.timer <<'EOF'
[Unit]
Description=Plotham: look for new versions on GitHub every minute

[Timer]
OnActiveSec=15s
OnBootSec=2min
OnUnitInactiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now plotham-pull.timer >/dev/null 2>&1

say "9/9 Done"
address=$(hostname -I | awk '{print $1}')
cat <<EOF

The server is ready.
  Keys for GitHub:  http://$address/.well-known/plotham/keys.txt
  State:            http://$address/.well-known/plotham/status.json
After the keys are added on GitHub, the server deploys main by itself within a minute
and then every new version of main (staging.$DOMAIN).
EOF
