#!/usr/bin/env bash
# ============================================================================
#  CP Tunnel — نصب خودکار دو سرور (ایران + خارج)
#
#  این اسکریپت را روی «سرور ایران» با کاربر root اجرا کنید:
#     sudo bash auto-install.sh
#
#  چه کاری انجام می‌دهد:
#    ۱) بستهٔ رسمی را دانلود و امضای آن را بررسی می‌کند
#    ۲) از شما چند سؤال ساده می‌پرسد (IP سرور خارج، سه دامنه)
#    ۳) گواهی TLS را روی هر دو سرور می‌گیرد
#    ۴) پروفایل جفت را می‌سازد و گرهٔ خروج را روی سرور خارج نصب می‌کند
#    ۵) گرهٔ آپلود را روی همین سرور (ایران) نصب می‌کند
#    ۶) مسیر پنل را ثبت و همه‌چیز را تست می‌کند
#
#  هیچ بخشی از برنامهٔ CP Tunnel تغییر نمی‌کند؛ فقط ابزار رسمی خودش صدا زده
#  می‌شود: cptunnel init → install.sh install → cptunnel panel add
# ============================================================================
set -Eeuo pipefail

REPO='amir12120/cp-tunnel-standalone'
RELEASE='v1.0.2'
FINGERPRINT='3cc3ca28c9931e499ceb2d5f4a8166a7203e96d7d14431c8377823d57f3bfa10'
PANEL_PATH='/connect/shop'
PANEL_INBOUND='127.0.0.1:19101'

C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_D=$'\033[2m'; C_0=$'\033[0m'
if [[ ! -t 1 ]]; then C_R=''; C_G=''; C_Y=''; C_B=''; C_D=''; C_0=''; fi
if [[ -z "${TERM:-}" || "${TERM:-}" == dumb ]]; then C_R=''; C_G=''; C_Y=''; C_B=''; C_D=''; C_0=''; fi

say()   { printf '\n%s\n' "${C_B}$*${C_0}"; }
ok()    { printf '%s\n' "${C_G}✓ $*${C_0}"; }
warn()  { printf '%s\n' "${C_Y}! $*${C_0}" >&2; }
die()   { printf '\n%s\n\n' "${C_R}✗ $*${C_0}" >&2; exit 1; }
note()  { printf '%s\n' "${C_D}  $*${C_0}"; }
step()  { printf '\n%s\n' "${C_B}▸ $*${C_0}"; }



# ---------------------------------------------------------------- ورودی‌ها --
ask() {
  local prompt=$1 default=${2:-} answer
  while :; do
    if [[ -n $default ]]; then
      read -r -p "${C_Y}?${C_0} $prompt [$default]: " answer </dev/tty
      answer=${answer:-$default}
    else
      read -r -p "${C_Y}?${C_0} $prompt: " answer </dev/tty
    fi
    [[ -n $answer ]] && { printf '%s' "$answer"; return 0; }
    printf '%s\n' "  این مقدار لازم است." >&2
  done
}

ask_secret() {
  local prompt=$1 answer
  while :; do
    read -r -s -p "${C_Y}?${C_0} $prompt (تایپ می‌کنید، نمایش داده نمی‌شود): " answer </dev/tty
    printf '\n' >/dev/tty
    [[ -n $answer ]] && { printf '%s' "$answer"; return 0; }
    printf '%s\n' "  این مقدار لازم است." >&2
  done
}

yesno() {
  local prompt=$1 default=${2:-n} answer
  read -r -p "${C_Y}?${C_0} $prompt (y/n): " answer </dev/tty
  answer=${answer:-$default}
  [[ $answer == y || $answer == Y ]]
}

valid_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
valid_domain() { [[ $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]]; }
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

split_list() { printf '%s' "$1" | tr -d ' ' | tr ',' '\n' | sed '/^$/d'; }

# ------------------------------------------------------------- ابزار کمکی --
dns_ip() {
  local dom=$1 ip=''
  if command -v getent >/dev/null; then
    ip=$(getent ahostsv4 "$dom" 2>/dev/null | awk 'NR==1{print $1}')
  fi
  if [[ -z $ip ]] && command -v dig >/dev/null; then
    ip=$(dig +short A "$dom" 2>/dev/null | awk 'NF && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print; exit}')
  fi
  if [[ -z $ip ]] && command -v python3 >/dev/null; then
    ip=$(python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$dom" 2>/dev/null || true)
  fi
  printf '%s' "$ip"
}

port_busy_local() { ss -H -lnt 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"; }

WORK=''
cleanup() {
  local rc=$?
  if ((rc != 0)); then
    printf '\n%s\n\n' "${C_R}نصب کامل نشد (کد $rc، خط $LINENO).${C_0} خروجی خطا را برای پشتیبانی بفرستید. اگر نصب نیمه‌کاره ماند، همان مرحله را دوباره اجرا کنید." >&2
  fi
  if [[ -n $WORK && -d $WORK ]]; then rm -rf -- "$WORK"; fi
  return $rc
}
trap 'cleanup' EXIT

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=15)
EXIT_PASS=''
EXIT_USER='root'
EXIT_PORT='22'
SUDO=''
RSH_OPTS=("${SSH_OPTS[@]}" -p "$EXIT_PORT")

rsh() { # rsh <ip> <command...>
  local ip=$1; shift
  if [[ -n $EXIT_PASS ]]; then
    sshpass -p "$EXIT_PASS" ssh "${RSH_OPTS[@]}" "$EXIT_USER@$ip" "$@"
  else
    ssh "${RSH_OPTS[@]}" "$EXIT_USER@$ip" "$@"
  fi
}

rsh_tty() {
  local ip=$1; shift
  if [[ -n $EXIT_PASS ]]; then
    sshpass -p "$EXIT_PASS" ssh -tt "${RSH_OPTS[@]}" "$EXIT_USER@$ip" "$@"
  else
    ssh -tt "${RSH_OPTS[@]}" "$EXIT_USER@$ip" "$@"
  fi
}

rput() { # rput <src> <ip> <dest>
  local src=$1 ip=$2 dest=$3
  if [[ -n $EXIT_PASS ]]; then
    sshpass -p "$EXIT_PASS" scp -r -q -P "$EXIT_PORT" "${SSH_OPTS[@]}" "$src" "$EXIT_USER@$ip:$dest"
  else
    scp -r -q -P "$EXIT_PORT" "${SSH_OPTS[@]}" "$src" "$EXIT_USER@$ip:$dest"
  fi
}

# ============================================================== شروع کار ====
clear 2>/dev/null || true
cat <<EOF
${C_B}
  ┌──────────────────────────────────────────────────┐
  │        CP Tunnel — نصب خودکار دو سرور            │
  │        سرور ایران  ⇄  سرور خارج                  │
  └──────────────────────────────────────────────────┘${C_0}

این برنامه روی ${C_G}سرور ایران${C_0} اجرا می‌شود و از راه SSH سرور خارج را هم می‌چیند؛
اطلاعات ورود SSH سرور خارج را همین برنامه از شما می‌پرسد.

قبل از شروع مطمئن شوید این‌ها را دارید:
  ۱) IP سرور ایران (همین سرور) و IP سرور خارج
  ۲) نام کاربری، رمز و پورت SSH سرور خارج
  ۳) سه نام دامنه در کلادفلر:
       • دامنهٔ آپلود  →  به IP ایران
       • دامنهٔ دانلود →  به IP خارج
       • دامنهٔ اتصال  →  به IP خارج  (فقط DNS، بدون پروکسی)
  ۴) در فایروال/پنل هر دو سرویس‌دهنده، پورت‌های 443 و 80 باز باشند

اگر دامنه‌ای برای دانلود پشت ابر نارنجی کلادفلر باشد، کار نمی‌کند؛
باید خاکستری (DNS only) شود.

EOF
if ! yesno "همه‌چیز آماده است، شروع کنم؟" y; then
  echo "باشه. هر وقت آماده بودید دوباره اجرا کنید."
  exit 0
fi

# ------------------------------------------------------------ ۱) پیش‌بررسی --
step "۱/۸ — بررسی سرور ایران"

[[ $EUID -eq 0 ]] || die "این اسکریپت باید با sudo اجرا شود: sudo bash auto-install.sh"
[[ -f /etc/os-release ]] || die "این اسکریپت برای لینوکس با systemd نوشته شده است."
. /etc/os-release
ok "سیستم‌عامل: ${PRETTY_NAME:-$ID}"
systemctl show-environment >/dev/null 2>&1 || die "systemd در حال اجرا نیست."
ok "systemd فعال است"

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "معماری $(uname -m) پشتیبانی نمی‌شود (فقط AMD64 یا ARM64)." ;;
esac
ok "معماری: $ARCH"

for t in curl openssl tar awk ss; do
  command -v "$t" >/dev/null || die "ابزار $t نصب نیست. با apt install -y $t نصبش کنید."
done
if ! command -v getent >/dev/null && ! command -v dig >/dev/null && ! command -v python3 >/dev/null; then
  die "برای بررسی DNS یکی از ابزارهای getent، dig یا python3 لازم است."
fi
ok "ابزارهای پایه موجودند"

[[ -e /etc/cp-tunnel || -e /usr/local/bin/cptunnel ]] && die \
  "روی این سرور قبلاً CP Tunnel نصب شده است. این نصاب برای نصب تازه است.
برای نصب مجدد اول نصب قبلی را حذف کنید (بکاپ node.json را نگه دارید)."
ok "سرور ایران تازه است (نصب قبلی ندارد)"

# ------------------------------------------------------------- ۲) سؤال‌ها ---
step "۲/۸ — اطلاعات اتصال"

printf '\n%s\n' "IP سرور خارج همان سروری است که پنل/اینباند روی آن ساخته می‌شود."
EXIT_IP=$(ask "IP سرور خارج (مثال: 45.90.12.34)")
while ! valid_ipv4 "$EXIT_IP"; do EXIT_IP=$(ask "IP معتبر نیست، دوباره وارد کنید (مثال: 45.90.12.34)"); done

printf '\n%s\n' "حالا اطلاعات ورود SSH سرور خارج را بدهید. همین‌ها برای ساخت گرهٔ خارج استفاده می‌شود."
note "بیشتر سرویس‌دهنده‌ها کاربر root با پورت 22 دارند؛ اگر سرورتان کاربر دیگری دارد، همان را وارد کنید."
EXIT_USER=$(ask "نام کاربری SSH سرور خارج" root)
while ! [[ $EXIT_USER =~ ^[a-zA-Z0-9._-]+$ ]]; do EXIT_USER=$(ask "نام کاربری معتبر نیست، دوباره وارد کنید" root); done
EXIT_PORT=$(ask "پورت SSH سرور خارج" 22)
while ! valid_port "$EXIT_PORT"; do EXIT_PORT=$(ask "پورت معتبر نیست (1-65535)" 22); done
RSH_OPTS=("${SSH_OPTS[@]}" -p "$EXIT_PORT")
if [[ $EXIT_USER != root ]]; then
  SUDO='sudo -n'
  note "چون کاربر root نیست، دستورهای مدیریتی با sudo اجرا می‌شوند و باید بدون رمز مجاز باشد."
fi

IRAN_IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org 2>/dev/null || true)
if valid_ipv4 "$IRAN_IP"; then
  note "IP عمومی این سرور (ایران): $IRAN_IP"
else
  IRAN_IP=$(ask "IP عمومی سرور ایران (خودکار تشخیص داده نشد)")
  while ! valid_ipv4 "$IRAN_IP"; do IRAN_IP=$(ask "IP معتبر نیست، دوباره وارد کنید"); done
fi

printf '\n%s\n' "سه دامنه لازم است. همه را از قبل در کلادفلر ساخته باشید."
UP_DOMAIN=$(ask "دامنهٔ آپلود (به IP ایران می‌رسد، مثال: up.example.com)")
while ! valid_domain "$UP_DOMAIN"; do UP_DOMAIN=$(ask "دامنهٔ معتبر نیست، دوباره وارد کنید"); done
DOWN_DOMAIN=$(ask "دامنهٔ دانلود (به IP خارج می‌رسد، مثال: down.example.com)")
while ! valid_domain "$DOWN_DOMAIN"; do DOWN_DOMAIN=$(ask "دامنهٔ معتبر نیست، دوباره وارد کنید"); done
LINK_DOMAIN=$(ask "دامنهٔ اتصال بین دو سرور (به IP خارج می‌رسد، مثال: link.example.com)")
while ! valid_domain "$LINK_DOMAIN"; do LINK_DOMAIN=$(ask "دامنهٔ معتبر نیست، دوباره وارد کنید"); done

UP_PORT=$(ask "پورت عمومی گره ایران" 443)
while ! valid_port "$UP_PORT"; do UP_PORT=$(ask "پورت معتبر نیست (1-65535)"); done
DOWN_PORT=$(ask "پورت عمومی گره خارج" 443)
while ! valid_port "$DOWN_PORT"; do DOWN_PORT=$(ask "پورت معتبر نیست (1-65535)"); done
LINK_PORT=$(ask "پورت اتصال بین دو سرور" 9443)
while ! valid_port "$LINK_PORT"; do LINK_PORT=$(ask "پورت معتبر نیست (1-65535)"); done

printf '\n%s\n' "حالا پورت‌هایی که باید تانل شوند را یک‌جا بدهید (اینباندهای پنل روی سرور خارج)."
note "چند پورت را با کاما جدا کنید، مثل: 19101,19102,2053 — یا فقط یکی."

PORTS_RAW=$(ask "پورت‌های اینباند (با کاما)" "${PANEL_INBOUND##*:}")
PANEL_PATHS=()
PANEL_PORTS=()
while IFS= read -r item; do
  valid_port "$item" || die "پورت نامعتبر در فهرست: $item (فقط عدد بین 1 تا 65535)"
  duplicate=0
  for existing in "${PANEL_PORTS[@]:-}"; do
    [[ $existing == "$item" ]] && duplicate=1
  done
  ((duplicate)) || PANEL_PORTS+=("$item")
done < <(split_list "$PORTS_RAW")
(( ${#PANEL_PORTS[@]} > 0 )) || die "حداقل یک پورت لازم است."

if (( ${#PANEL_PORTS[@]} == 1 )); then
  PATHS_RAW=$(ask "مسیر (path) این اینباند" "$PANEL_PATH")
else
  note "برای هر پورت یک مسیر لازم است. Enter بزنید تا پیش‌فرض ساخته شود."
  PATHS_RAW=$(ask "مسیرها به همان ترتیب، با کاما" "")
fi

PATHS=()
if [[ -n $PATHS_RAW ]]; then
  while IFS= read -r item; do PATHS+=("$item"); done < <(split_list "$PATHS_RAW")
  (( ${#PATHS[@]} == ${#PANEL_PORTS[@]} )) \
    || die "تعداد مسیرها (${#PATHS[@]}) با تعداد پورت‌ها (${#PANEL_PORTS[@]}) یکی نیست."
else
  index=0
  for item in "${PANEL_PORTS[@]}"; do
    if ((index == 0)); then PATHS+=("$PANEL_PATH"); else PATHS+=("$PANEL_PATH-$item"); fi
    index=$((index + 1))
  done
fi

for index in "${!PANEL_PORTS[@]}"; do
  route=${PATHS[$index]}
  [[ $route =~ ^/[A-Za-z0-9/_.-]*$ ]] || die "مسیر نامعتبر: $route (باید با / شروع شود و فاصله نداشته باشد)"
  PANEL_PATHS+=("$route")
  ok "تانل: $route → 127.0.0.1:${PANEL_PORTS[$index]}"
done

printf '\n%s\n' "برای نصب گرهٔ خارج به رمز همین کاربر نیاز داریم (فقط در همین اجرا استفاده و جایی ذخیره نمی‌شود)."
EXIT_PASS=$(ask_secret "رمز $EXIT_USER@$EXIT_IP")

if ! command -v sshpass >/dev/null; then
  printf '\n%s\n' "برای اتصال خودکار، بستهٔ کوچک sshpass لازم است."
  if yesno "نصب کنم؟ (apt install sshpass)" y; then
    export DEBIAN_FRONTEND=noninteractive
    (apt-get update -qq && apt-get install -y -qq sshpass) || die "نصب sshpass ناموفق بود. دستی نصب کنید: apt install sshpass"
    ok "sshpass نصب شد"
  else
    die "بدون sshpass نمی‌توان رمز را خودکار وارد کرد."
  fi
fi

printf '\n%s\n' "تست اتصال SSH به $EXIT_USER@$EXIT_IP:$EXIT_PORT …"
if ! rsh "$EXIT_IP" true 2>/dev/null; then
  warn "اتصال برقرار نشد. نام کاربری، رمز و پورت SSH را بررسی کنید."
  die "ورود SSH به سرور خارج ناموفق بود."
fi
ok "اتصال SSH برقرار شد"

if [[ $EXIT_USER != root ]]; then
  if ! rsh "$EXIT_IP" "sudo -n true" 2>/dev/null; then
    die "کاربر $EXIT_USER اجازهٔ sudo بدون رمز ندارد. با کاربر root وارد شوید یا برای این کاربر NOPASSWD تنظیم کنید."
  fi
  ok "کاربر $EXIT_USER با sudo بدون رمز تأیید شد"
fi

# --------------------------------------------------------- ۳) بررسی DNS ----
step "۳/۸ — بررسی دامنه‌ها"

dns_fail=0
check_dns() {
  local dom=$1 want=$2 label=$3 got
  got=$(dns_ip "$dom" || true)
  if [[ -z $got ]]; then
    warn "$label: $dom به هیچ IPای نمی‌رسد. رکورد A را در کلادفلر بسازید."
    dns_fail=1
  elif [[ $got == "$want" ]]; then
    ok "$label: $dom → $got"
  else
    warn "$label: $dom → $got (انتظار: $want)"
    note "اگر IP مال کلادفلر است، رکورد را خاکستری (DNS only) کنید."
    dns_fail=1
  fi
}
check_dns "$UP_DOMAIN"   "$IRAN_IP" "آپلود (ایران)"
check_dns "$DOWN_DOMAIN" "$EXIT_IP" "دانلود (خارج)"
check_dns "$LINK_DOMAIN" "$EXIT_IP" "اتصال (خارج)"

if ((dns_fail)); then
  printf '\n'
  warn "یکی از دامنه‌ها درست تنظیم نشده است."
  if ! yesno "با همین وضعیت ادامه بدهم؟ (معمولاً شکست می‌خورد)" n; then
    die "اول رکوردهای DNS را درست کنید (TTL پایین بگذارید) و بعد دوباره اجرا کنید."
  fi
fi

# --------------------------------------------------- ۴) فایروال و پورت‌ها --
step "۴/۸ — بررسی پورت‌ها"

if port_busy_local "$UP_PORT"; then
  ss -H -lntp 2>/dev/null | grep -E "[:.]$UP_PORT$" || true
  die "پورت $UP_PORT روی سرور ایران اشغال است. پورت دیگری انتخاب کنید یا سرویس مزاحم را ببندید."
fi
ok "پورت $UP_PORT روی ایران آزاد است"

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  warn "فایروال ufw روی ایران فعال است."
  if yesno "پورت‌های لازم را در ufw باز کنم؟ ($UP_PORT و 80)" y; then
    ufw allow "$UP_PORT"/tcp >/dev/null
    ufw allow 80/tcp >/dev/null
    ok "ufw به‌روز شد"
  fi
fi

note "اگر سرویس‌دهندهٔ ایران فایروال ابری دارد، پورت $UP_PORT و 80 را از پنلش هم باز کنید."

# --------------------------------------------------------- ۵) گواهی TLS ----
step "۵/۸ — گرفتن گواهی TLS"

issue_local() {
  local dom=$1
  if ! command -v certbot >/dev/null; then
    note "نصب certbot روی ایران…"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq certbot >/dev/null
  fi
  if port_busy_local 80; then
    ss -H -lntp 2>/dev/null | grep -E '[:.]80$' || true
    die "برای صدور گواهی، پورت 80 روی ایران باید آزاد باشد. سرویس اشغال‌کننده را موقتاً ببندید."
  fi
  certbot certonly --standalone -d "$dom" --non-interactive --agree-tos \
    --register-unsafely-without-email --keep-until-expiring \
    --deploy-hook 'systemctl restart cp-tunnel || true' >/dev/null 2>&1 \
    || die "صدور گواهی برای $dom ناموفق بود. لاگ: /var/log/letsencrypt/letsencrypt.log — معمولاً DNS یا پورت 80 مشکل دارد."
  [[ -s "/etc/letsencrypt/live/$dom/fullchain.pem" ]] || die "فایل گواهی $dom ساخته نشد."
}

issue_remote() {
  local dom=$1
  rsh "$EXIT_IP" "bash -s -- '$SUDO' '$dom'" <<'EOS' || die "صدور گواهی روی سرور خارج ناموفق بود (لاگ: /var/log/letsencrypt/letsencrypt.log)."
set -e
sudo=$1; dom=$2
export DEBIAN_FRONTEND=noninteractive
if ! command -v certbot >/dev/null; then $sudo apt-get update -qq; $sudo apt-get install -y -qq certbot; fi
if ss -H -lnt | awk '{print $4}' | grep -qE '[:.]80$'; then echo "PORT80_BUSY"; exit 3; fi
$sudo certbot certonly --standalone -d "$dom" --non-interactive --agree-tos \
  --register-unsafely-without-email --keep-until-expiring \
  --deploy-hook 'systemctl restart cp-tunnel || true' >/dev/null 2>&1
$sudo test -s "/etc/letsencrypt/live/$dom/fullchain.pem"
echo CERT_OK
EOS
}

printf '\n%s\n' "این مرحله ممکن است ۳۰ ثانیه طول بکشد."
issue_remote "$DOWN_DOMAIN"
ok "گواهی $DOWN_DOMAIN روی سرور خارج گرفته شد"
issue_local "$UP_DOMAIN"
ok "گواهی $UP_DOMAIN روی سرور ایران گرفته شد"

UP_FULL="/etc/letsencrypt/live/$UP_DOMAIN/fullchain.pem";   UP_KEY="/etc/letsencrypt/live/$UP_DOMAIN/privkey.pem"
DOWN_FULL="/etc/letsencrypt/live/$DOWN_DOMAIN/fullchain.pem"; DOWN_KEY="/etc/letsencrypt/live/$DOWN_DOMAIN/privkey.pem"

# ------------------------------------------- ۶) دانلود بسته و ساخت پروفایل -
step "۶/۸ — دانلود بستهٔ رسمی و ساخت پروفایل جفت"

WORK=$(mktemp -d /root/cp-setup.XXXXXX)
chmod 700 "$WORK"
cd "$WORK"

curl -fsSL --retry 2 -o cp-install.sh "https://raw.githubusercontent.com/$REPO/main/install.sh"
ok "اسکریپت نصب دریافت شد"

BASE="https://github.com/$REPO/releases/download/$RELEASE"
for f in release-public.pem SHA256SUMS SHA256SUMS.sig "cp-tunnel-linux-$ARCH.tar.gz"; do
  curl -fsSL --retry 2 "$BASE/$f" -o "$f" || die "دانلود $f ناموفق بود (اینترنت سرور را بررسی کنید)."
done

fp=$(openssl pkey -pubin -in release-public.pem -outform DER | sha256sum | awk '{print $1}')
[[ $fp == "$FINGERPRINT" ]] || die "اثرانگشت کلید عمومی نادرست است — بستهٔ دانلودشده قابل اعتماد نیست."
openssl dgst -sha256 -verify release-public.pem -signature SHA256SUMS.sig SHA256SUMS >/dev/null \
  || die "امضای فهرست هش نامعتبر است."
sha256sum --ignore-missing -c SHA256SUMS >/dev/null || die "هش بستهٔ دانلودشده نادرست است."
ok "امضا و هش بسته تأیید شد"

tar -xzf "cp-tunnel-linux-$ARCH.tar.gz"
BIN_DIR="$WORK/cp-tunnel-linux-$ARCH"

"$BIN_DIR/cptunnel" init \
  --upload "$UP_DOMAIN:$UP_PORT" \
  --download "$DOWN_DOMAIN:$DOWN_PORT" \
  --backhaul "$LINK_DOMAIN:$LINK_PORT" \
  --out "$WORK/cp-deployment" >/dev/null
ok "پروفایل جفت ساخته شد (upload برای ایران، exit برای خارج)"

# --------------------------------------------------- ۷) نصب روی دو سرور ----
step "۷/۸ — نصب روی سرورهای خارج و ایران"

printf '\n%s\n' "۱) آماده‌سازی سرور خارج…"
rsh "$EXIT_IP" "bash -s -- '$SUDO' '$LINK_PORT' '$DOWN_PORT' '$IRAN_IP'" <<'EOS' || die "آماده‌سازی سرور خارج ناموفق بود."
set -e
sudo=$1; link_port=$2; down_port=$3; iran_ip=$4
export DEBIAN_FRONTEND=noninteractive
missing=''
for t in curl openssl tar python3 systemctl; do command -v "$t" >/dev/null || missing="$missing $t"; done
if [ -n "$missing" ]; then echo "MISSING_TOOLS:$missing"; exit 5; fi
if ss -H -lnt | awk '{print $4}' | grep -qE "[:.]$down_port\$"; then echo "PORT_BUSY:$down_port"; exit 4; fi
if command -v ufw >/dev/null && $sudo ufw status 2>/dev/null | grep -q "Status: active"; then
  $sudo ufw allow "$down_port"/tcp >/dev/null
  $sudo ufw allow 80/tcp >/dev/null
  $sudo ufw allow from "$iran_ip" to any port "$link_port" proto tcp >/dev/null
fi
echo READY
EOS
ok "سرور خارج آماده است (پورت‌ها در ufw باز شد، اگر فعال بود)"

note "کپی پروفایل و اسکریپت نصب به سرور خارج…"
rsh "$EXIT_IP" "mkdir -p /tmp/cp-deployment" >/dev/null
rput "$WORK/cp-deployment/exit" "$EXIT_IP" "/tmp/cp-deployment/"
rput "$WORK/cp-install.sh" "$EXIT_IP" "/tmp/"
ok "فایل‌ها منتقل شدند"

printf '\n%s\n' "۲) نصب گرهٔ خروج روی سرور خارج (چند دقیقه طول می‌کشد)…"
note "اگر Xray نصب نباشد، نصاب نسخهٔ رسمی را دانلود و بررسی می‌کند."
rsh_tty "$EXIT_IP" "$SUDO bash /tmp/cp-install.sh install /tmp/cp-deployment/exit '$DOWN_FULL' '$DOWN_KEY'" \
  || die "نصب روی سرور خارج ناموفق بود. لاگ: journalctl -u cp-tunnel -n 40"
ok "گرهٔ خروج نصب شد"

printf '\n%s\n' "۳) نصب گرهٔ آپلود روی سرور ایران…"
bash "$WORK/cp-install.sh" install "$WORK/cp-deployment/upload" "$UP_FULL" "$UP_KEY" </dev/tty \
  || die "نصب روی سرور ایران ناموفق بود. لاگ: journalctl -u cp-tunnel -n 40"
ok "گرهٔ آپلود نصب شد"

# ------------------------------------------------------- ۸) پنل و تست‌ها ---
step "۸/۸ — ثبت مسیر پنل و تست نهایی"

for index in "${!PANEL_PATHS[@]}"; do
  route=${PANEL_PATHS[$index]}
  route_port=${PANEL_PORTS[$index]}
  if rsh "$EXIT_IP" "$SUDO cptunnel panel list 2>/dev/null | grep -q '$route'" 2>/dev/null; then
    note "مسیر $route روی خروج از قبل ثبت بود"
  else
    rsh "$EXIT_IP" "$SUDO cptunnel panel add '$route' '127.0.0.1:$route_port'" >/dev/null \
      || warn "ثبت مسیر $route روی خروج ناموفق بود"
  fi
  if cptunnel panel list 2>/dev/null | grep -q "$route"; then
    note "مسیر $route روی آپلود از قبل ثبت بود"
  else
    cptunnel panel add "$route" - >/dev/null || warn "ثبت مسیر $route روی آپلود ناموفق بود"
  fi
  ok "تانل $route → 127.0.0.1:$route_port ثبت شد"
done

systemctl restart cp-tunnel >/dev/null 2>&1 || true
rsh "$EXIT_IP" "$SUDO systemctl restart cp-tunnel" >/dev/null 2>&1 || true
sleep 3

fails=0
check() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else warn "$1 — ناموفق"; fails=$((fails+1)); fi; }

check "سرویس ایران فعال است"                "systemctl is-active --quiet cp-tunnel"
check "سرویس خارج فعال است"                 "rsh $EXIT_IP 'systemctl is-active --quiet cp-tunnel'"
check "هستهٔ Xray روی خارج فعال است"         "rsh $EXIT_IP 'systemctl is-active --quiet cp-tunnel-core'"
check "پورت $UP_PORT روی ایران گوش می‌دهد"   "ss -H -lnt | grep -qE '[:.]$UP_PORT\$'"
check "پورت اتصال $LINK_PORT از ایران پاسخ می‌دهد" "timeout 8 bash -c '</dev/tcp/$EXIT_IP/$LINK_PORT'"
check "TLS دامنهٔ آپلود سالم است"            "timeout 15 openssl s_client -connect $UP_DOMAIN:$UP_PORT -servername $UP_DOMAIN </dev/null 2>/dev/null | grep -q 'Verify return code: 0'"
check "TLS دامنهٔ دانلود سالم است"           "timeout 15 openssl s_client -connect $DOWN_DOMAIN:$DOWN_PORT -servername $DOWN_DOMAIN </dev/null 2>/dev/null | grep -q 'Verify return code: 0'"

printf '\n'
if ((fails == 0)); then
  ok "همهٔ تست‌ها موفق بودند."
else
  warn "$fails تست موفق نبود. اگر TLS یا پورت اتصال شکست خورد، Cloudflare/DNS/فایروال را بررسی کنید."
fi

# --------------------------------------------------------- تحویل و پایان ---
step "ساخت اولین کاربر"

LINK=$(
  rsh "$EXIT_IP" "$SUDO cptunnel user add first-user 2>/dev/null || true; $SUDO cptunnel user link first-user 2>/dev/null" \
    | tr -d '\r' | tail -1 || true
)

printf '\n%s\n' "${C_G}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_0}"
printf '%s\n' "${C_G}  نصب تمام شد${C_0}"
printf '\n%s\n' "  گرهٔ ایران (upload):  $UP_DOMAIN:$UP_PORT"
printf '%s\n'   "  گرهٔ خارج  (exit):   $DOWN_DOMAIN:$DOWN_PORT"
printf '%s\n'   "  اتصال داخلی:         $LINK_DOMAIN:$LINK_PORT"
for index in "${!PANEL_PATHS[@]}"; do
  printf '%s\n' "  اینباند تانل‌شده:      ${PANEL_PATHS[$index]} → 127.0.0.1:${PANEL_PORTS[$index]}"
done

if [[ -n ${LINK:-} ]]; then
  printf '\n%s\n' "  لینک اولین کاربر (در اپ کلاینت وارد کنید):"
  printf '%s\n\n' "${C_B}$LINK${C_0}"
else
  warn "ساخت لینک خودکار ممکن نشد. روی سرور خارج این را اجرا کنید:"
  printf '%s\n\n' "  sudo cptunnel user link first-user"
fi

cat <<EOF
${C_B}قدم‌های بعدی${C_0}

۱) دیدن داشبورد (از کامپیوتر خودتان):
   ssh -p $EXIT_PORT -N -L 19090:127.0.0.1:19080 $EXIT_USER@$EXIT_IP
   سپس در مرورگر: http://127.0.0.1:19090

۲) در پنل، اینباند XHTTP را روی همان مسیر و پورت ثبت‌شده بسازید
   (مثلاً مسیر /connect/shop و listen روی 127.0.0.1:19101).

۳) ساخت کاربر جدید (روی سرور خارج):
   sudo cptunnel user add NAME
   sudo systemctl restart cp-tunnel-core
   sudo cptunnel user link NAME

۴) حذف کاربر:
   sudo cptunnel user remove NAME
   sudo systemctl restart cp-tunnel-core

۵) ارتقا در آینده (روی هر دو سرور):
   curl -fL -o cp-install.sh https://raw.githubusercontent.com/$REPO/main/install.sh
   sudo bash cp-install.sh upgrade

۶) گواهی‌ها هر ۹۰ روز خودکار تمدید می‌شوند و سرویس ری‌استارت می‌شود.
   پوشهٔ /etc/letsencrypt و node.json را جای امن بکاپ بگیرید.

${C_D}پوشهٔ موقت حاوی کلیدها: $WORK  (در پایان خودکار پاک می‌شود)${C_0}
EOF
