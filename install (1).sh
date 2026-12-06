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
PAYLOAD_SHA256="6bd5c047d8beae40b6b6797e843d299eb7f28dd731daba0574e2d70307a7bd29"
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

public_ip() {
  local t hdr=()
  t=$(curl -fsS -m 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null || true)
  [ -n "$t" ] && hdr=(-H "X-aws-ec2-metadata-token: $t")
  curl -fsS -m 2 ${hdr[@]+"${hdr[@]}"} http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null \
    || curl -fsS -m 4 https://checkip.amazonaws.com 2>/dev/null | tr -d '\n' \
    || hostname -I | awk '{print $1}'
}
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
pl7gIAHL7X1J6luUe4kYuEuOLpxHfbYwttzP1QPbm6/N0IV9P7/BiVHJGWG5+ElmkaFlNVpUfqaBwkHz+VRpoKC+mdaXOiM5s/mb
KvK12YIxBJJDbgwBOK6/L6DQWxRV8x6WECLnDQugGt3y26F0LDpLDDrWDDTIjUBzWQ7MPhnoHDpDotwNEzYuAQTQiBn9V7O2nfPJ
gu1GM8aUxTXznJ+tsvLMazO55APZsnIH1AikG3SKUAtL9b6jJRhkpsTijyxUZblu19vJ8mFlX622LkZ1whN/KxuZXyQKX2wc0glj
CUI7YopqO057ps1mK4EL4sEZzRyMCLiFCgsrGpd9RputuIlc9O0nMcZzK7nznziCGtWSmqMhQUhnH7Gb+8ORH8E3rNmtUU3yNLfe
ghs+3zpmL9vOLxEQr0m1Uc3y7O2szTelNnsjnDf3RHIBFYEAJ+JbJBcU8K19cheWc1EklgzalKAhsZ/7JHqesXgVnWr5ozOFzKFY
EtBpZKuWOlXllq2VnIOL7vv2PjoiRPmtek+3togqhbq9O2DU6J7T5A0KBh+Itu/65t46uEL4lGPUwjye9AeJef47H7F1hvJWr0wX
T1mBneXz3CMSct4ksh4Tqx7wqdH4yzAbp/BXhfOmq1Fbe2R/kGERzN1p9MVbQC6Sw41pmCO0h/t5rpq9CebAzMucGflu1TiukyQg
R2urEjLyvzqE5cPv3/iZ+K828PJ/Qhu3x3999uTF0+1S/Ncn9PIQ//X/xS+7Yl1fY2aLuc/XN3/nkX7Ws3Ly1Ybezr93TEm+SaAz
wm05V9kodarAPoqbCe/5V75Qpu9+l5Q8x8z7mDbbzKLmbj657TTP1y+A0h+5NaTXaeuXrFwDO3d9xv0+hT7PPOlE1rkp5p+Msy4O
lQh/+PD+44mXeO/YBBJoLTAvxfzl61e+pSA/UMPncROvkNE5qUv5fd9k1uuVlmY331DA3qtjSxbuXyqVL35D+W5qC+JQ2udfjt4c
lgrl6SjAW5yWufIBDoxI1vEC7oY6B3m73vaL0DP7L/1uKictAt/t8hWuVj2DaCB8iCQFYv6Utv2CAw6T2oi7lXDsQkUoC9h1NiZ9
ERsUCr7gJsEO0UqwNpjp/VK4GblGsC+5Csr35naGSK2i8roEoOfAajYhFVWT5LjKTG4cpfq2t7Yuz1CB4yQhP+8i7Q4Aep5k4ISs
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
