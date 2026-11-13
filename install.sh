#!/usr/bin/env bash
#
# Install CorneaTeam on a fresh Ubuntu server (13 Nov 2026).
#
#   curl -fsSL https://raw.githubusercontent.com/dvali/corneateam-install/main/install.sh | sudo bash -s -- --domain app.example.ro
#
# Downloaded from the public repo dvali/corneateam-install, which holds only these
# files: deploy/release copies web/install there from the private repo at each
# release. Nothing comes from any clinic's server, app.drdinu.ro included.
#
# What it does here, on the server:
#   - Docker, a firewall (SSH, HTTP, HTTPS only), automatic security updates
#   - a `maintainer` user with Dr Dinu's SSH key, for support
#   - /opt/corneateam: the compose file, the HTTPS proxy, the updater (it looks for
#     new versions; the owner installs one with Update on Admin)
#   - the install page at https://<domain>/setup, and a one-time link to it
#
# What it deliberately does not ask for: the download token and the owner's Google
# account. Both are pasted into that page, so neither is ever typed into a terminal
# or left in a shell history (bootstrap.py says what happens to them).
#
# Run it again at any time: before the app is installed it prints a new link (the old
# one stops working); after, it asks the app for a new setup code, or says setup is
# finished.
set -euo pipefail

SOURCE=${CORNEATEAM_SOURCE:-https://raw.githubusercontent.com/dvali/corneateam-install/main}
DIR=/opt/corneateam
MAINTAINER_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOAoZmO0tL98YWbJyKzZO5c5BpLQaOcvwvTHxWhZwS1v dr-dinu-maintainer"

say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31m%s\033[0m\n' "$*" >&2; exit 1; }

domain=""
while [ $# -gt 0 ]; do
  case "$1" in
    --domain) domain=${2:-}; shift 2 ;;
    --domain=*) domain=${1#*=}; shift ;;
    *) fail "Unknown option: $1  (the line takes only --domain app.example.ro)" ;;
  esac
done
domain=$(printf '%s' "$domain" | tr 'A-Z' 'a-z')

[ "$(id -u)" = 0 ] || fail "Run it with sudo, as the line shows."
[[ $domain =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] \
  || fail "Give the app's address: --domain app.example.ro"
command -v apt-get >/dev/null || fail "This installer is for Ubuntu (24.04)."

print_link() {
  printf '\n\033[1;32mOpen this link in a browser to finish:\033[0m\n\n'
  printf '    https://%s/setup?code=%s\n\n' "$domain" "$1"
  printf 'Keep it private: it works once, until the owner first signs in.\n\n'
}

# ── already installed: the app's own code ────────────────────────────────────
if [ -f "$DIR/.installed" ]; then
  cd "$DIR"
  if code=$(docker compose exec -T app python -m app.setup code 2>/dev/null); then
    say "The app is installed. A new setup link (the old one no longer works):"
    print_link "$code"
  else
    say "The app is installed and set up. Its owner signs in at https://$domain"
  fi
  exit 0
fi

say "1/6  System packages, firewall and automatic security updates"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl python3 ufw unattended-upgrades >/dev/null
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
# SSH stays open on whatever port it is on, so this cannot lock anybody out.
for port in $(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'); do
  ufw allow "$port/tcp" >/dev/null
done
ufw allow OpenSSH >/dev/null 2>&1 || true
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 443/udp >/dev/null
ufw --force enable >/dev/null

say "2/6  Docker"
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh >/dev/null
fi
systemctl enable --now docker >/dev/null

say "3/6  The maintainer's access"
if ! id maintainer >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash maintainer
fi
usermod -aG sudo,docker maintainer
install -d -m 700 -o maintainer -g maintainer /home/maintainer/.ssh
grep -qxF "$MAINTAINER_KEY" /home/maintainer/.ssh/authorized_keys 2>/dev/null \
  || printf '%s\n' "$MAINTAINER_KEY" >>/home/maintainer/.ssh/authorized_keys
chown maintainer:maintainer /home/maintainer/.ssh/authorized_keys
chmod 600 /home/maintainer/.ssh/authorized_keys
# It has no password, so sudo must not ask for one.
printf 'maintainer ALL=(ALL) NOPASSWD:ALL\n' >/etc/sudoers.d/maintainer
chmod 440 /etc/sudoers.d/maintainer

say "4/6  The app's files in $DIR"
install -d -m 755 "$DIR" "$DIR/caddy"
for f in compose.yml bootstrap.py update.sh Caddyfile.bootstrap Caddyfile.app; do
  curl -fsSL "$SOURCE/$f" -o "$DIR/$f.new" || fail "Could not download $SOURCE/$f"
  mv "$DIR/$f.new" "$DIR/$f"
done
chmod 755 "$DIR/update.sh" "$DIR/bootstrap.py"
if [ -f "$DIR/.env" ]; then
  sed -i "s|^DOMAIN=.*|DOMAIN=$domain|" "$DIR/.env"
  grep -q '^DOMAIN=' "$DIR/.env" || printf 'DOMAIN=%s\n' "$domain" >>"$DIR/.env"
else
  printf 'DOMAIN=%s\n' "$domain" >"$DIR/.env"
fi
chmod 600 "$DIR/.env"
cp "$DIR/Caddyfile.bootstrap" "$DIR/caddy/Caddyfile"

cat >/etc/systemd/system/corneateam-bootstrap.service <<EOF
[Unit]
Description=CorneaTeam install page (until the app is installed)
After=network-online.target docker.service

[Service]
ExecStart=/usr/bin/python3 $DIR/bootstrap.py serve
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
# The look-for-updates timer and the Update button's watcher; nothing installs itself.
"$DIR/update.sh" units >/dev/null

say "5/6  The install page and its HTTPS certificate"
code=$(python3 "$DIR/bootstrap.py" new-code)
ping=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ping"])' "$DIR/bootstrap.json")
systemctl enable corneateam-bootstrap >/dev/null 2>&1
systemctl restart corneateam-bootstrap
(cd "$DIR" && docker compose up -d caddy >/dev/null 2>&1) \
  || fail "The HTTPS proxy did not start: cd $DIR && docker compose up caddy"

say "6/6  Checking that $domain reaches this server"
reached=no
for _ in $(seq 1 40); do
  if [ "$(curl -fsS --max-time 5 "https://$domain/bootstrap/ping" 2>/dev/null)" = "$ping" ]; then
    reached=yes; break
  fi
  sleep 3
done

if [ "$reached" = no ]; then
  addrs=$(getent ahostsv4 "$domain" | awk '{print $1}' | sort -u | tr '\n' ' ' || true)
  printf '\n\033[1;33m%s\033[0m\n' "https://$domain does not reach this server yet."
  printf '  The address %s points at: %s\n' "$domain" "${addrs:-nothing (no DNS record yet)}"
  printf '  Check that its DNS A record is this server'"'"'s public address, and that\n'
  printf '  ports 80 and 443 are open in the hosting company'"'"'s firewall panel.\n'
  printf '  The page keeps trying to get its certificate; the link below works as\n'
  printf '  soon as the address does (DNS changes can take an hour).\n'
fi

print_link "$code"
