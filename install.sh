#!/usr/bin/env bash
set -euo pipefail
repo='amir12120/cp-tunnel-standalone'
version='v1.0.2'
fingerprint='3cc3ca28c9931e499ceb2d5f4a8166a7203e96d7d14431c8377823d57f3bfa10'
case "$(uname -s):$(uname -m)" in Linux:x86_64) arch=amd64;; Linux:aarch64|Linux:arm64) arch=arm64;; *) echo "Use a Linux AMD64 or ARM64 host." >&2; exit 1;; esac
for tool in curl openssl sha256sum tar awk; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
base="https://github.com/$repo/releases/download/$version"
asset="cp-tunnel-linux-$arch.tar.gz"
for file in release-public.pem SHA256SUMS SHA256SUMS.sig "$asset"; do
 curl --proto '=https' --proto-redir '=https' --fail --silent --show-error --location --retry 2 "$base/$file" -o "$tmp/$file"
done
test "$(openssl pkey -pubin -in "$tmp/release-public.pem" -outform DER | sha256sum | awk '{print $1}')" = "$fingerprint"
openssl dgst -sha256 -verify "$tmp/release-public.pem" -signature "$tmp/SHA256SUMS.sig" "$tmp/SHA256SUMS"
(cd "$tmp"; awk -v file="$asset" '$2==file' SHA256SUMS | sha256sum -c -)
tar -xzf "$tmp/$asset" -C "$tmp"
bin="$tmp/cp-tunnel-linux-$arch"
case "${1:-}" in
 upgrade)
  [[ $(id -u) == 0 ]] || { echo "Run upgrade with sudo." >&2; exit 1; }
  for tool in python3 systemctl flock install cp mv date; do command -v "$tool" >/dev/null || exit 1; done
  [[ -f /usr/local/bin/cptunnel && ! -L /usr/local/bin/cptunnel && -f /etc/cp-tunnel/node.json ]] || { echo "Standard CP Tunnel installation required." >&2; exit 1; }
  exec 9>/run/cp-tunnel-install.lock
  flock -n 9 || { echo "Another setup is running." >&2; exit 1; }
  python3 -c 'import subprocess; lines=subprocess.check_output(["systemctl","cat","cp-tunnel.service"],text=True).splitlines(); starts=[l.split("=",1)[1] for l in lines if l.startswith("ExecStart=") and l!="ExecStart="]; assert starts and starts[-1].strip()=="/usr/local/bin/cptunnel serve", "Custom service binary: upgrade its executable manually."'
  backup="/usr/local/bin/cptunnel.backup-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  cp -p /usr/local/bin/cptunnel "$backup"
  install -d -m 0700 "$backup.config"
  cp -p /etc/cp-tunnel/node.json "$backup.config/node.json"
  install -m 0755 "$bin/cptunnel" /usr/local/bin/cptunnel.new
  mv -f /usr/local/bin/cptunnel.new /usr/local/bin/cptunnel
  good=false
  if systemctl restart cp-tunnel; then
   for attempt in {1..15}; do
    if /usr/local/bin/cptunnel status >/dev/null 2>&1; then good=true; break; fi
    sleep 1
   done
  fi
  if [[ $good != true ]]; then
   cp -p "$backup" /usr/local/bin/cptunnel.new
   mv -f /usr/local/bin/cptunnel.new /usr/local/bin/cptunnel
   systemctl restart cp-tunnel || true
   echo "Readiness check failed. Previous executable restored." >&2
   exit 1
  fi
  echo "Upgrade complete. Backup: $backup"
  /usr/local/bin/cptunnel version
  ;;

 verify) "$bin/cptunnel" version;;
 init) shift; "$bin/cptunnel" init "$@" </dev/tty;;
 install) shift; bash "$bin/install.sh" "$@" </dev/tty;;
 *) echo "Use init, install ROLE_FOLDER FULLCHAIN PRIVATE_KEY, or upgrade."; exit 2;;
esac
