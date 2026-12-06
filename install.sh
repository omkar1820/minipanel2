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
PAYLOAD_SHA256="9127a96253ae69e9c6986f7d40dcc431169e893a96a8734abcfc3f69a4a79c0b"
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
GhE2SHw8aXeS9yaFz6Ii9Ygbd93bczVccdsIWv3UEQAFENu/FPCFi9JdQno4G/6bRGJ5tEjlLnO0Yz5pjOgi5/KN89VEj7SmkRI2
spq/sBPkhNnlSOAo5Fz0EBadIpLO7bTkCuGZ3P8rFBMHYyqGX9LQS5F3mGVEZBwXZGg2LZekPfCqhWUajI3a0sg9xEb3/7vduXTk
cTAIc4lbGLLo3YNFh860P7pk01nmhAhQzxxrSCmRX6yBoMXPQ1PRZsM7cwQFondFHJPFWuI1tCz/u0JTgnjswsKdlsvSMVj6Pdk2
4lG9O6oiPKKOZUl4Zz7vup+MOK7yo5Hn5R91bQo3T6L3zmjge1BcMBtpsiA7D+Zl4m6ukwzXGblnq861xUf66h0cSFDnAmJwTEm5
w8umpLCflXCQK4xnDbCx2V4D1Tg2fPkb94FSnm1vm12q2fYbSAxLJ6YJKekciHl+2qysqpUEgrNtMAr6WufqSmQTOuIGxFiYEwA8
YzIKcA+OEayajgyI1ji15x8sij3JzbeHjLz6wzmKEf1Clf1P35F0/7v/3f/uf/e/+9/97/53/7v/3f/uf/e/+9/97/53/7v/3f/u
f/e/+9/97/53/7v/3f/uf/e/+9/97/53/7v//W/9/V++9NcZAEABAA==
