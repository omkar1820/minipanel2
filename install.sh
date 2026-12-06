#!/usr/bin/env bash
# minipanel installer for Ubuntu, Debian, Amazon Linux and other systemd Linux servers.
# Install or update:  sudo bash install.sh [--domain panel.example.com] [--email you@example.com] [--dir /opt/minipanel]
# Remove:             sudo bash install.sh uninstall [--purge]   (--purge also deletes deployed apps and all data)

# One-command install (curl ... | sudo bash): bash is reading this script from a pipe, so capture the
# rest of it (including the embedded files) into a temp file and run that instead.
if [ ! -f "$0" ] || [ "$(basename "$0")" = bash ]; then
  _self=$(mktemp /tmp/minipanel-install.XXXXXX)
  cat > "$_self"
  exec bash "$_self" "$@"
fi
case "$0" in /tmp/minipanel-install.*) trap 'rm -f "$0"' EXIT ;; esac

set -euo pipefail

DIR=/opt/minipanel; DOMAIN=""; EMAIL=""; CMD=install; PURGE=0
while [ $# -gt 0 ]; do
  case "$1" in
    uninstall) CMD=uninstall ;;
    --purge) PURGE=1 ;;
    --domain) DOMAIN="${2:?--domain needs a value}"; shift ;;
    --email) EMAIL="${2:?--email needs a value}"; shift ;;
    --dir) DIR="${2:?--dir needs a value}"; shift ;;
    -h|--help)
      echo "Install/update: sudo bash install.sh [--domain panel.example.com] [--email you@example.com] [--dir /opt/minipanel]"
      echo "Remove:         sudo bash install.sh uninstall [--purge]"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mNote:\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root: sudo bash $0"
[ "$(uname -s)" = Linux ] || die "Linux only."
[ -n "$DIR" ] && [ "$DIR" != "/" ] || die "Invalid --dir."

# ---------- uninstall ----------
if [ "$CMD" = uninstall ]; then
  [ -d "$DIR" ] || die "$DIR not found."
  cd "$DIR"
  if [ "$PURGE" = 1 ]; then
    say "Removing the panel, deployed apps and all data"
    docker compose down -v || true
    docker ps -aq --filter label=panel.managed=true | xargs -r docker rm -f
    docker volume ls -q | grep '^panel-' | xargs -r docker volume rm || true
    cd / && rm -rf "$DIR"
  else
    say "Stopping the panel (apps you deployed keep running, data is kept)"
    docker compose down
  fi
  say "Done."
  exit 0
fi

# ---------- checks ----------
[ -n "$DOMAIN" ] && ! printf '%s' "$DOMAIN" | grep -Eq '^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}$' && die "Invalid domain: $DOMAIN"
[ -f "$0" ] && grep -q '^__PAYLOAD__$' "$0" || die "The embedded files are missing. The download may be incomplete, so fetch the installer again."
PAYLOAD_SHA256="8c4e660d8e2f8feda2f1b12748ad0d3332ec2d712771504cf4586eeb66d71546"
[ "$(sed '1,/^__PAYLOAD__$/d' "$0" | tr -d '\r' | sha256sum | cut -d' ' -f1)" = "$PAYLOAD_SHA256" ] \
  || die "install.sh is incomplete or damaged. This usually happens when the file is pasted into an editor. Copy it with scp instead (see the instructions)."
command -v curl >/dev/null || die "curl is required. Install it first (apt-get install -y curl  or  dnf install -y curl)."
mem_mb=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
[ "$mem_mb" -ge 900 ] || warn "Only ${mem_mb} MB RAM. Use at least 2 GB (t3.small or bigger on AWS) or builds may fail."

# ---------- docker ----------
install_docker() {
  say "Installing Docker"
  . /etc/os-release
  if [ "${ID:-}" = amzn ]; then
    dnf install -y docker || yum install -y docker
  else
    curl -fsSL https://get.docker.com | sh
  fi
}
install_compose() {
  say "Installing the Docker Compose plugin"
  mkdir -p /usr/local/lib/docker/cli-plugins
  curl -fsSL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)" \
    -o /usr/local/lib/docker/cli-plugins/docker-compose
  chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
}
command -v docker >/dev/null || install_docker
systemctl enable --now docker >/dev/null 2>&1 || true
docker info >/dev/null 2>&1 || { sleep 3; docker info >/dev/null 2>&1; } || die "Docker is installed but not running."
docker compose version >/dev/null 2>&1 || install_compose

# ---------- files ----------
say "Installing files to $DIR"
mkdir -p "$DIR"
sed '1,/^__PAYLOAD__$/d' "$0" | tr -d '\r' | base64 -d | tar xz -C "$DIR"
[ "$0" -ef "$DIR/install.sh" ] || cp "$0" "$DIR/install.sh"
cd "$DIR"

set_env() { # KEY VALUE
  if grep -q "^$1=" .env 2>/dev/null; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}
get_env() { grep "^$1=" .env 2>/dev/null | head -n1 | cut -d= -f2- || true; }

touch .env && chmod 600 .env
if [ -z "$(get_env PANEL_TOKEN)" ]; then
  set_env PANEL_TOKEN "$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi
[ -n "$EMAIL" ] && set_env ACME_EMAIL "$EMAIL"
if [ -z "$(get_env ACME_EMAIL)" ]; then
  if { : </dev/tty; } 2>/dev/null; then
    read -r -p "Email for SSL certificates (Let's Encrypt): " EMAIL </dev/tty
    [ -n "$EMAIL" ] || die "An email is required."
    set_env ACME_EMAIL "$EMAIL"
  else
    die "No terminal to ask for an email. Add: bash -s -- --email you@example.com"
  fi
fi
[ -n "$DOMAIN" ] && set_env PANEL_DOMAIN "$DOMAIN"
DOMAIN="$(get_env PANEL_DOMAIN)"

if [ -n "$DOMAIN" ]; then
  set_env PANEL_BIND 127.0.0.1
  cat > docker-compose.override.yml <<EOF
services:
  panel:
    labels:
      - traefik.enable=true
      - traefik.docker.network=panel-net
      - traefik.http.routers.minipanel.rule=Host(\`$DOMAIN\`)
      - traefik.http.routers.minipanel.entrypoints=websecure
      - traefik.http.routers.minipanel.tls.certresolver=le
      - traefik.http.services.minipanel.loadbalancer.server.port=4000
EOF
else
  set_env PANEL_BIND 0.0.0.0
  rm -f docker-compose.override.yml
fi

# ---------- firewall (the AWS security group is separate, see the summary) ----------
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  for p in 80 443 3000; do ufw allow "$p/tcp" >/dev/null; done
elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
  for p in 80 443 3000; do firewall-cmd --permanent --add-port="$p/tcp" >/dev/null; done
  firewall-cmd --reload >/dev/null
fi

public_ip() {
  local t hdr=()
  t=$(curl -fsS -m 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null || true)
  [ -n "$t" ] && hdr=(-H "X-aws-ec2-metadata-token: $t")
  curl -fsS -m 2 ${hdr[@]+"${hdr[@]}"} http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null \
    || curl -fsS -m 4 https://checkip.amazonaws.com 2>/dev/null | tr -d '\n' \
    || hostname -I | awk '{print $1}'
}
set_env PUBLIC_IP "$(public_ip)"

# ---------- start ----------
say "Building and starting (the first run takes a minute or two)"
docker compose up -d --build

say "Waiting for the panel"
ok=0
for _ in $(seq 1 60); do
  curl -fsS -m 2 http://127.0.0.1:3000/health >/dev/null 2>&1 && { ok=1; break; }
  sleep 2
done
[ "$ok" = 1 ] || die "The panel did not start. Check: cd $DIR && docker compose logs"

IP="$(public_ip)"

echo
say "minipanel is running"
if [ -n "$DOMAIN" ]; then
  echo "  Panel:  https://$DOMAIN   (point a DNS A record for $DOMAIN to $IP; the certificate is issued on the first visit)"
else
  echo "  Panel:  http://$IP:3000"
  warn "Without --domain the sign-in token travels over plain HTTP. Re-run with --domain panel.yourdomain.com to get HTTPS."
fi
echo "  Token:  $(get_env PANEL_TOKEN)   (saved in $DIR/.env)"
echo
echo "  AWS: open these inbound ports in the instance's security group: 22, 80, 443$([ -z "$DOMAIN" ] && echo ', 3000')."
echo "  Update: run the install command again.   Remove: sudo bash $DIR/install.sh uninstall"
exit 0
__PAYLOAD__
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
73//G4e01KgAQAEA
