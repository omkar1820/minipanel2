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
PAYLOAD_SHA256="e420c1ab36e3fdb1188d09ed7b4b3177166b1f793a12d9db7957039a899586ba"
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
t8+3z7fPt8+3z7fPt8///s//Ax5coLUAkAEA
