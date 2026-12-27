#!/usr/bin/env bash
#===============================================================================
# hestia-standby.sh — държи този сървър като резервно копие на друг Hestia сървър
# Версия 1.0 (2026-12-27)
#
# Пуска се като root на РЕЗЕРВНИЯ сървър. Той сам дърпа от работещия през SSH:
# акаунтите и настройките им в Hestia, файловете на сайтовете, пощата и базите.
# На работещия сървър нищо не се променя — оттам само се чете.
#
# Употреба:
#   ./hestia-standby.sh                  меню
#   ./hestia-standby.sh setup            настройка: другият сървър, SSH ключ, проверки
#   ./hestia-standby.sh sync [акаунт…]   едно минаване (всички акаунти или само изброените)
#   ./hestia-standby.sh status           кога е последното копие и какво не е наред
#   ./hestia-standby.sh timer МИН|off    по график на всеки МИН минути / спиране на графика
#   ./hestia-standby.sh takeover         този сървър поема работата (превключване)
#   ./hestia-standby.sh cf-undo          връща последната смяна в Cloudflare
#   ./hestia-standby.sh standby          този сървър пак става резервен
#
# Опции за sync:
#   -n, --dry-run          само показва какво би се променило
#       --no-files         без файловете и пощата
#       --no-db            без базите
#       --force            прилага настройките и внася базите, дори да няма промяна
#       --allow-deletes    разрешава да се изтрият много домейни/бази наведнъж
#       --adopt            разрешава презаписване на акаунти, които вече ги има тук
#   -q, --quiet            извежда само проблемите (за пускане по график)
# Опции за takeover / cf-undo:
#       --cf-token-file ФАЙЛ   файл с API токена на Cloudflare (chmod 600)
#       --cf-old-ip АДРЕС      адресът на досегашния работещ сървър
#       --cf-new-ip АДРЕС      адресът на този сървър
#   -h, --help             тази помощ
#
# Настройките се пазят в /etc/hestia-standby.conf (прави го "setup"; може да се
# редактира на ръка). Пароли и токени в него НЯМА.
#
# Връщане след авария: същият скрипт се пуска на другия сървър — "setup" там го
# прави резервен на този, а "takeover" там връща работата обратно.
#===============================================================================

set -uo pipefail
# при пускане от cron пътят е къс, а nginx, useradd и подобни са в sbin
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

#------------------------------ Настройки --------------------------------------
CONF_FILE="${CONF_FILE:-/etc/hestia-standby.conf}"
STATE_DIR="${STATE_DIR:-/var/lib/hestia-standby}"
LOG_FILE="${LOG_FILE:-/var/log/hestia-standby.log}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/hestia-standby}"

# Това, което "setup" записва във файла с настройките. Стойност, подадена като
# променлива на средата, има предимство пред файла.
CONF_KEYS="SRC_HOST SRC_PORT SRC_USER SRC_KEY SRC_PUBLIC_IP DST_IP EXCLUDE_USERS ONLY_USERS SYNC_MAIL EXTRA_EXCLUDES MAX_DELETE MAX_OBJ_DELETE BWLIMIT DB_MIN_INTERVAL DB_QUICK_CHECK DB_FORCE_HOURS KEEP_DUMPS"
declare -A ENVSET=()
for _k in $CONF_KEYS; do
	if [ -n "${!_k+x}" ]; then ENVSET[$_k]="${!_k}"; fi
done
unset _k
SRC_HOST=""                 # адрес на работещия сървър
SRC_PORT="22"               # SSH порт там
SRC_USER="root"             # потребител там (трябва да е root)
SRC_KEY="/root/.ssh/hestia-standby_ed25519"   # ключът, с който този сървър влиза там
SRC_PUBLIC_IP=""            # публичният адрес на работещия сървър (за Cloudflare)
DST_IP=""                   # адресът на този сървър, на който се закачат сайтовете
EXCLUDE_USERS=""            # акаунти, които не се копират (admin не се копира никога)
ONLY_USERS=""               # ако не е празно — копират се само тези акаунти
SYNC_MAIL="yes"             # да се копират ли пощенските кутии
EXTRA_EXCLUDES=""           # още пътища спрямо /home/АКАУНТ, които да се пропускат (с интервал)
MAX_DELETE="20000"          # най-много изтрити файлове на акаунт за едно минаване
MAX_OBJ_DELETE="3"          # най-много изтрити домейни/бази на акаунт без --allow-deletes
BWLIMIT="0"                 # ограничение на скоростта за rsync в KB/s (0 = без)
DB_MIN_INTERVAL="0"         # базите се проверяват най-често на толкова минути (0 = всеки път)
DB_QUICK_CHECK="yes"        # пропуска дъмпа на бази, по които не е писано от последния път
DB_FORCE_HOURS="24"         # пълен дъмп поне веднъж на толкова часа, дори да изглежда непроменена
KEEP_DUMPS="yes"            # пази последния дъмп на всяка база и на този сървър

# За тестове и нестандартни инсталации (само като променливи на средата)
HESTIA="${HESTIA:-/usr/local/hestia}"
HOME_ROOT="${HOME_ROOT:-/home}"
R_HESTIA="${R_HESTIA:-/usr/local/hestia}"
R_HOME="${R_HOME:-/home}"
PHP_ETC="${PHP_ETC:-/etc/php}"
L_MYSQL="${L_MYSQL:-}"
R_MYSQL="${R_MYSQL:-}"
R_MYSQLDUMP="${R_MYSQLDUMP:-}"
WEB_TEST_CMD="${WEB_TEST_CMD:-}"
# Cloudflare: токенът се пита при нужда; може да дойде и от променливата CF_API_TOKEN
# или от файл (--cf-token-file). В скрипта и във файла с настройките токен НЕ се слага.
CF_API="${CF_API:-https://api.cloudflare.com/client/v4}"
CF_TOKEN_FILE="${CF_TOKEN_FILE:-}"
CF_OLD_IP="${CF_OLD_IP:-}"
CF_NEW_IP="${CF_NEW_IP:-}"
CF_TOKEN_ENV="${CF_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
unset CF_API_TOKEN CLOUDFLARE_API_TOKEN      # да не го наследяват пуснатите оттук програми
#-------------------------------------------------------------------------------

RE_USER='^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'
RE_DB='^[A-Za-z0-9_.-]{1,64}$'
RE_TPL='^[A-Za-z0-9._-]+$'
RE_OBJ="^[^[:space:]'\"/\\\\]+\$"
JSEP=$'\x1f'

QUIET="no"
DRY="no"
DO_FILES="yes"
DO_DB="yes"
FORCE="no"
ALLOW_DELETES="no"
ADOPT="no"
LOCKED="no"
TMPD=""
MASTER_UP="no"
RESTART_NEEDED="no"
N_OK=0 N_WARN=0 N_FAIL=0
CF_TOKEN="" CF_ASK="no" CF_HTTP="" CF_ERR=""
SELF=$(readlink -f "$0" 2> /dev/null || echo "$0")
declare -a PROBLEMS=() ARGS_USERS=() U_NOTES=() R_USERS=() SSH_OPTS=() SSH_BASE=()
declare -A L_CONF=() R_CONF=() L_IPNAT=() R_IPNAT=() CF_LOCAL=() CF_LMAIL=()
declare -a CF_ZONE_ID=() CF_ZONE_NAME=() CF_R_ZONE=() CF_R_ID=() CF_R_TYPE=() CF_R_NAME=() CF_R_C64=() CF_R_PROX=()
U_RESULT="ok"
DUMP_EXTRA="" R_SAME="no" R_DATADIR=""
L_DEF_IP="" R_DUMP="" R_SQL="" R_SQLVER="" R_RSYNC="no" R_SEEN="" L_SQL="" RSH_E="" ROOT_USER="admin" QC_OK="no" QC_PREFIX=""

if [ -t 1 ]; then
	C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_0=$'\e[0m'
else
	C_R="" C_G="" C_Y="" C_B="" C_0=""
fi

#------------------------------- Помощни ---------------------------------------
log() {
	{ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"; } 2> /dev/null
	return 0
}
info() {
	[ "$QUIET" = "yes" ] || printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"
	log "$*"
}
step() {
	[ "$QUIET" = "yes" ] || printf '  %s→%s %s\n' "$C_B" "$C_0" "$*"
	log "  $*"
}
ok() {
	[ "$QUIET" = "yes" ] || printf '  %s✓%s %s\n' "$C_G" "$C_0" "$*"
	log "OK: $*"
}
note() {
	[ "$QUIET" = "yes" ] || printf '    %s\n' "$*"
	log "    $*"
}
# При пускане по график проблемите се събират и се извеждат накрая — и то само
# ако са различни от тези при предишното минаване, за да не пристига едно и също писмо.
warn() {
	log "WARN: $*"
	if [ "$QUIET" = "yes" ]; then
		PROBLEMS+=("$*")
	else
		printf '%s!  %s%s\n' "$C_Y" "$*" "$C_0" >&2
	fi
}
err() {
	printf '%sГРЕШКА: %s%s\n' "$C_R" "$*" "$C_0" >&2
	log "ERROR: $*"
}
die() {
	err "$*"
	exit 1
}
# като die, но при пускане по график минава през същото "само ако е ново"
fatal() {
	[ "$QUIET" = "yes" ] || die "$@"
	log "ERROR: $*"
	PROBLEMS+=("$*")
	problems_flush
	exit 1
}
usage() { sed -n '2,/^#====/{/^#====/d; s/^# \{0,2\}//; p}' "$0"; }

# ask_yn "въпрос" y|n  → 0 = да, 1 = не
ask_yn() {
	local q="$1" def="${2:-n}" ans hint="[y/N]"
	[ "$def" = y ] && hint="[Y/n]"
	while true; do
		read -r -p "$q $hint " ans || exit 1
		case "${ans:-$def}" in
			y | Y | yes | YES | д | Д | да | Да | ДА) return 0 ;;
			n | N | no | NO | н | Н | не | Не | НЕ) return 1 ;;
		esac
	done
}
ask_val() { # ask_val "въпрос" "по подразбиране" → отговорът е в REPLY
	local a
	read -r -p "$1 [$2]: " a || exit 1
	REPLY="${a:-$2}"
}
human() {
	LC_ALL=C awk -v b="${1:-0}" 'BEGIN {
		split("B KB MB GB TB", u, " "); i = 1
		while (b >= 1024 && i < 5) { b /= 1024; i++ }
		if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
	}'
}
ago() { # секунди → "преди 5 мин"
	local s="$1"
	[ "$s" -ge 0 ] || s=0
	if [ "$s" -lt 90 ]; then
		printf 'преди %s сек' "$s"
	elif [ "$s" -lt 5400 ]; then
		printf 'преди %s мин' "$((s / 60))"
	elif [ "$s" -lt 172800 ]; then
		printf 'преди %s ч' "$((s / 3600))"
	else
		printf 'преди %s дни' "$((s / 86400))"
	fi
}
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
# допълва текст до дадена ширина, като брои знаци, а не байтове (за кирилицата),
# независимо от езиковите настройки на средата
pad() {
	local n
	n=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c)
	printf '%s%*s' "$1" "$(($2 > n ? $2 - n : 1))" ''
}
# Име на домейн във вида, в който го пазят DNS и папките с пощата (punycode), с малки букви.
# Име само с латински букви излиза същото.
to_idn() {
	local LC_ALL=C s="${1,,}" out="" pre=""
	if [[ "$s" == *[![:ascii:]]* ]] && command -v idn2 > /dev/null 2>&1; then
		if [[ "$s" == \*.* ]]; then
			pre="*."
			s="${s#\*.}"
		fi
		out=$(LC_ALL=C.UTF-8 idn2 --quiet -- "$s" 2> /dev/null) || out=$(LC_ALL=en_US.UTF-8 idn2 --quiet -- "$s" 2> /dev/null) || out=""
		[ -n "$out" ] && s="${out,,}"
		s="$pre$s"
	fi
	printf '%s' "$s"
}
conf_get() { sed -n "s/^$2='\(.*\)'.*/\1/p" "$1" 2> /dev/null | head -n1; }
kv() {
	local re="(^|[[:space:]])$1='([^']*)'"
	if [[ "$2" =~ $re ]]; then printf '%s' "${BASH_REMATCH[2]}"; fi
	return 0
}
# стойностите на първия ключ във всеки ред: objs web.conf DOMAIN
objs() {
	[ -f "$1" ] || return 0
	sed -n "s/^$2='\([^']*\)'.*/\1/p" "$1"
}
is_ipv4() {
	local o
	[[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
	for o in "${BASH_REMATCH[@]:1}"; do [ "$((10#$o))" -le 255 ] || return 1; done
	return 0
}
is_private_ip() {
	[[ "$1" =~ ^(10\.|127\.|0\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]
}
in_list() { # in_list дума "списък с интервали"
	local x
	local -a xs=()
	IFS=' ' read -ra xs <<< "$2"
	for x in ${xs[@]+"${xs[@]}"}; do [ "$x" = "$1" ] && return 0; done
	return 1
}
tmp_dir() {
	[ -n "$TMPD" ] && [ -d "$TMPD" ] && return 0
	TMPD=$(mktemp -d /tmp/hsb.XXXXXX) || die "Не мога да направя временна папка в /tmp."
	chmod 700 "$TMPD"
}
cleanup() {
	if [ "$MASTER_UP" = "yes" ]; then
		ssh "${SSH_OPTS[@]}" -O exit "$SRC_USER@$SRC_HOST" > /dev/null 2>&1
		# ако общата връзка не е излязла сама, спира се по нейния собствен, уникален път
		[ -n "$TMPD" ] && pkill -f -- "ControlPath=$TMPD/ctl " > /dev/null 2>&1
		MASTER_UP="no"
	fi
	[ -n "$TMPD" ] && [ -d "$TMPD" ] && rm -rf "$TMPD"
	return 0
}
trap cleanup EXIT
trap 'echo; err "Прекъснато."; exit 130' INT TERM
# Пуска действие от менюто в отделна обвивка, която сама затваря връзката си и чисти след себе си.
sub() { (
	trap cleanup EXIT
	trap 'echo; exit 130' INT TERM
	"$@"
); }

#------------------------------ Настройки: файл --------------------------------
config_load() {
	local line k v
	if [ -r "$CONF_FILE" ]; then
		while IFS= read -r line || [ -n "$line" ]; do
			[[ "$line" =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]] || continue
			k="${BASH_REMATCH[1]}"
			v="${BASH_REMATCH[2]}"
			v="${v%"${v##*[![:space:]]}"}"
			if [[ "$v" == \"*\" ]] || [[ "$v" == \'*\' ]]; then v="${v:1:${#v}-2}"; fi
			in_list "$k" "$CONF_KEYS" && printf -v "$k" '%s' "$v"
		done < "$CONF_FILE"
	fi
	for k in "${!ENVSET[@]}"; do printf -v "$k" '%s' "${ENVSET[$k]}"; done
	[ -r "$CONF_FILE" ]
}
config_check() {
	local k
	[ -n "$SRC_HOST" ] || die "Не е зададен адресът на работещия сървър — пусни: $SELF setup"
	[[ "$SRC_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "Невалиден адрес на работещия сървър: '$SRC_HOST'"
	[[ "$SRC_PORT" =~ ^[0-9]{1,5}$ ]] && [ "$SRC_PORT" -ge 1 ] && [ "$SRC_PORT" -le 65535 ] || die "Невалиден SSH порт: '$SRC_PORT'"
	[[ "$SRC_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Невалиден потребител: '$SRC_USER'"
	[[ "$SRC_KEY" =~ ^/[^[:space:]]+$ ]] || die "Пътят до SSH ключа трябва да е пълен и без интервали: '$SRC_KEY'"
	[[ "$STATE_DIR" =~ ^/[^[:space:]]+$ ]] || die "STATE_DIR трябва да е пълен път без интервали: '$STATE_DIR'"
	for k in MAX_DELETE MAX_OBJ_DELETE BWLIMIT DB_MIN_INTERVAL DB_FORCE_HOURS; do
		[[ "${!k}" =~ ^[0-9]{1,9}$ ]] || die "Настройката $k трябва да е число, а е '${!k}' ($CONF_FILE)"
	done
	for k in SYNC_MAIL DB_QUICK_CHECK KEEP_DUMPS; do
		[[ "${!k}" =~ ^(yes|no)$ ]] || die "Настройката $k трябва да е yes или no, а е '${!k}' ($CONF_FILE)"
	done
	if [ -n "$DST_IP" ] && ! is_ipv4 "$DST_IP"; then die "Невалиден адрес в DST_IP: '$DST_IP'"; fi
	return 0
}
config_save() {
	local tmp="$CONF_FILE.new"
	{
		echo "# Настройки на hestia-standby.sh — този сървър е резервно копие на SRC_HOST."
		echo "# Прави ги \"$SELF setup\"; може да се редактират на ръка. Коментарите са на отделен ред."
		echo "# Пароли и токени тук няма и не бива да има."
		echo
		echo "# Работещият сървър, от който се копира, и ключът за вход там"
		echo "SRC_HOST=\"$SRC_HOST\""
		echo "SRC_PORT=\"$SRC_PORT\""
		echo "SRC_USER=\"$SRC_USER\""
		echo "SRC_KEY=\"$SRC_KEY\""
		echo "# Публичният му адрес — него сменя \"takeover\" в Cloudflare"
		echo "SRC_PUBLIC_IP=\"$SRC_PUBLIC_IP\""
		echo "# Адресът на този сървър, на който се закачат сайтовете (празно = първият от Hestia)"
		echo "DST_IP=\"$DST_IP\""
		echo
		echo "# Акаунти, които не се копират (с интервал). Административният акаунт не се копира никога."
		echo "EXCLUDE_USERS=\"$EXCLUDE_USERS\""
		echo "# Ако не е празно — копират се само тези акаунти"
		echo "ONLY_USERS=\"$ONLY_USERS\""
		echo "# Пощенските кутии: yes или no"
		echo "SYNC_MAIL=\"$SYNC_MAIL\""
		echo "# Още папки спрямо /home/АКАУНТ, които да се пропускат (с интервал), напр. /web/*/public_html/cache/"
		echo "EXTRA_EXCLUDES=\"$EXTRA_EXCLUDES\""
		echo
		echo "# Предпазители: най-много изтрити файлове на акаунт за едно минаване (останалите — при следващото)"
		echo "MAX_DELETE=\"$MAX_DELETE\""
		echo "# ...и най-много изтрити домейни/бази на акаунт без изрично --allow-deletes"
		echo "MAX_OBJ_DELETE=\"$MAX_OBJ_DELETE\""
		echo "# Ограничение на скоростта на копиране в KB/s (0 = без)"
		echo "BWLIMIT=\"$BWLIMIT\""
		echo
		echo "# Бази: най-често на колко минути (0 = при всяко минаване)"
		echo "DB_MIN_INTERVAL=\"$DB_MIN_INTERVAL\""
		echo "# Да не се тегли дъмп на база, по която не е писано от последния път: yes или no"
		echo "DB_QUICK_CHECK=\"$DB_QUICK_CHECK\""
		echo "# Пълен дъмп поне веднъж на толкова часа"
		echo "DB_FORCE_HOURS=\"$DB_FORCE_HOURS\""
		echo "# Да се пази ли последният дъмп на всяка база в $STATE_DIR/db: yes или no"
		echo "KEEP_DUMPS=\"$KEEP_DUMPS\""
	} > "$tmp" || return 1
	chmod 600 "$tmp" && mv "$tmp" "$CONF_FILE"
}

state_init() {
	mkdir -p "$STATE_DIR" "$STATE_DIR/digest" "$STATE_DIR/failed" "$STATE_DIR/status" "$STATE_DIR/orig" "$STATE_DIR/db" "$STATE_DIR/prev" "$STATE_DIR/stage" "$STATE_DIR/partial" 2> /dev/null \
		|| die "Не мога да направя $STATE_DIR"
	chmod 700 "$STATE_DIR"
	if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE" 2> /dev/null || echo 0)" -gt 20000000 ]; then
		mv -f "$LOG_FILE" "$LOG_FILE.1" 2> /dev/null
	fi
	touch "$LOG_FILE" 2> /dev/null && chmod 600 "$LOG_FILE" 2> /dev/null
	return 0
}
# ролята на този сървър: standby (резервен), active (поел е работата) или none (не е настроен)
role_get() {
	local r="none"
	[ -r "$STATE_DIR/role" ] && IFS=' ' read -r r _ < "$STATE_DIR/role"
	case "$r" in standby | active) printf '%s' "$r" ;; *) printf 'none' ;; esac
}
role_since() {
	local t=""
	[ -r "$STATE_DIR/role" ] && IFS=' ' read -r _ t < "$STATE_DIR/role"
	[[ "$t" =~ ^[0-9]+$ ]] && date -d "@$t" '+%F %H:%M' 2> /dev/null
	return 0
}
role_set() { printf '%s %s\n' "$1" "$(date +%s)" > "$STATE_DIR/role"; }
lock_take() {
	[ "$LOCKED" = "yes" ] && return 0
	exec 9> "$STATE_DIR/lock" || die "Не мога да отворя $STATE_DIR/lock"
	if ! flock -n 9; then
		log "вече върви друго пускане — излизам"
		[ "$QUIET" = "yes" ] || err "Вече върви друго пускане на скрипта (синхронизация или превключване)."
		exit 3
	fi
	LOCKED="yes"
}

#----------------------------- Този сървър -------------------------------------
preflight() {
	local c
	[ "$(id -u)" = "0" ] || die "Скриптът се пуска като root."
	if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
		die "Трябва bash 4.4 или по-нов."
	fi
	[ -r "$HESTIA/conf/hestia.conf" ] && [ -d "$HESTIA/bin" ] || die "Не намирам Hestia в $HESTIA — скриптът се пуска на сървър с Hestia."
	for c in ssh rsync sha256sum flock gzip comm awk sed; do
		command -v "$c" > /dev/null 2>&1 || die "Липсва командата '$c' (apt install openssh-client rsync util-linux gzip coreutils)."
	done
}
local_facts() {
	local k f x nat
	L_CONF=() L_IPNAT=()
	for k in WEB_SYSTEM WEB_BACKEND PROXY_SYSTEM DNS_SYSTEM MAIL_SYSTEM DB_SYSTEM CRON_SYSTEM ROOT_USER VERSION BACKUP_SYSTEM; do
		L_CONF[$k]=$(conf_get "$HESTIA/conf/hestia.conf" "$k")
	done
	ROOT_USER="${L_CONF[ROOT_USER]:-admin}"
	for f in "$HESTIA"/data/ips/*; do
		[ -f "$f" ] || continue
		x="${f##*/}"
		is_ipv4 "$x" || continue
		nat=$(conf_get "$f" NAT)
		is_ipv4 "$nat" || nat=""
		L_IPNAT[$x]="$nat"
	done
	H_LC=""
	if [ "$(locale charmap 2> /dev/null)" != "UTF-8" ] && [ "$(LC_ALL=C.UTF-8 locale charmap 2> /dev/null)" = "UTF-8" ]; then H_LC="C.UTF-8"; fi
	if [ -z "$L_MYSQL" ]; then
		for x in mariadb mysql; do
			if command -v "$x" > /dev/null 2>&1; then
				L_SQL="$x"
				break
			fi
		done
	else
		L_SQL="$L_MYSQL"
	fi
	return 0
}
local_ip_valid() {
	local x
	[ -n "${L_IPNAT[$1]+x}" ] && return 0
	for x in "${!L_IPNAT[@]}"; do [ "${L_IPNAT[$x]}" = "$1" ] && return 0; done
	return 1
}
# Адресът, който получават сайтовете тук → L_DEF_IP (както го прави и ресторът на Hestia:
# публичният адрес, ако сървърът е зад NAT)
pick_dst_ip() {
	local x first="" pub=""
	L_DEF_IP=""
	if [ -n "$DST_IP" ] && local_ip_valid "$DST_IP"; then
		L_DEF_IP="$DST_IP"
		return 0
	fi
	while IFS= read -r x; do
		[ -n "$x" ] || continue
		[ -n "$first" ] || first="$x"
		if [ -z "$pub" ] && { ! is_private_ip "$x" || [ -n "${L_IPNAT[$x]}" ]; }; then pub="$x"; fi
	done < <(printf '%s\n' "${!L_IPNAT[@]}" | LC_ALL=C sort -t. -k1,1n -k2,2n -k3,3n -k4,4n)
	x="${pub:-$first}"
	[ -n "$x" ] || return 1
	L_DEF_IP="${L_IPNAT[$x]:-$x}"
	return 0
}

#----------------------------- Другият сървър ----------------------------------
ssh_setup() {
	local o
	tmp_dir
	# ssh взима първата стойност на всяка опция, затова ControlMaster стои най-отпред:
	# "no" за обикновените команди, "yes" само за общата връзка (SSH_BASE е без него)
	SSH_BASE=(-o "ControlPath=$TMPD/ctl" -p "$SRC_PORT" -i "$SRC_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15
		-o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=yes
		-o "UserKnownHostsFile=$STATE_DIR/known_hosts" -o GlobalKnownHostsFile=/dev/null -o LogLevel=ERROR)
	SSH_OPTS=(-o ControlMaster=no "${SSH_BASE[@]}")
	RSH_E="ssh"
	for o in "${SSH_OPTS[@]}"; do RSH_E+=" $o"; done
}
# командата нарочно се сглобява тук и се изпълнява там
# shellcheck disable=SC2029
rsh() { ssh "${SSH_OPTS[@]}" "$SRC_USER@$SRC_HOST" "$@"; }
# Отваря една обща връзка, през която минават всички следващи команди и rsync.
ssh_open() {
	[ "$MASTER_UP" = "yes" ] && return 0
	ssh_setup
	[ -r "$SRC_KEY" ] || {
		CONN_ERR="няма го ключа $SRC_KEY"
		return 1
	}
	if ssh -o ControlMaster=yes -o ControlPersist=no "${SSH_BASE[@]}" -N -f "$SRC_USER@$SRC_HOST" 9>&- 2> "$TMPD/ssh.err" < /dev/null; then
		MASTER_UP="yes"
		return 0
	fi
	CONN_ERR=$(tr -d '\r' < "$TMPD/ssh.err" | tail -n1)
	[ -n "$CONN_ERR" ] || CONN_ERR="няма отговор"
	return 1
}
CONN_ERR=""

# Какво има на работещия сървър: настройки на Hestia, адреси, акаунти, инструменти.
remote_facts() {
	local a b c mark rc
	local -a sv=()
	R_CONF=() R_IPNAT=() R_USERS=()
	R_DUMP="" R_SQL="" R_SQLVER="" R_RSYNC="no" R_SEEN="" R_SAME="no"
	# белег, по който се познава дали "другият" сървър не е всъщност този
	mark="$STATE_DIR/self.$$.$RANDOM"
	: > "$mark"
	rsh "R_HESTIA=$(q "$R_HESTIA") SELF_MARK=$(q "$mark") bash -s" > "$TMPD/facts" 2> "$TMPD/facts.err" << 'REMOTE'
H="$R_HESTIA"
[ -e "$SELF_MARK" ] && echo "SAME yes -"
if [ ! -r "$H/conf/hestia.conf" ]; then
	echo "NOHESTIA x x"
	exit 0
fi
for k in WEB_SYSTEM WEB_BACKEND PROXY_SYSTEM DNS_SYSTEM MAIL_SYSTEM DB_SYSTEM ROOT_USER VERSION; do
	v=$(sed -n "s/^$k='\(.*\)'.*/\1/p" "$H/conf/hestia.conf" | head -n1)
	echo "CONF $k ${v:--}"
done
for f in "$H"/data/ips/*; do
	[ -f "$f" ] || continue
	n=$(sed -n "s/^NAT='\(.*\)'.*/\1/p" "$f" | head -n1)
	echo "IP ${f##*/} ${n:--}"
done
for f in "$H"/data/users/*/user.conf; do
	[ -f "$f" ] || continue
	u="${f%/user.conf}"
	echo "USER ${u##*/} -"
done
command -v rsync > /dev/null 2>&1 && echo "RSYNC yes -"
for c in mariadb-dump mysqldump; do
	if command -v "$c" > /dev/null 2>&1; then
		echo "DUMP $c -"
		break
	fi
done
for c in mariadb mysql; do
	if command -v "$c" > /dev/null 2>&1; then
		echo "SQL $c -"
		break
	fi
done
echo "SEEN ${SSH_CLIENT%% *} -"
echo "END x x"
REMOTE
	rc=$?
	rm -f "$mark"
	if [ "$rc" -ne 0 ] || ! grep -q '^END ' "$TMPD/facts"; then
		CONN_ERR=$(tail -n1 "$TMPD/facts.err" 2> /dev/null)
		return 1
	fi
	if grep -q '^NOHESTIA ' "$TMPD/facts"; then
		CONN_ERR="на $SRC_HOST няма Hestia в $R_HESTIA"
		return 1
	fi
	while IFS=' ' read -r a b c; do
		[ "$c" = "-" ] && c=""
		case "$a" in
			CONF) R_CONF[$b]="$c" ;;
			IP) is_ipv4 "$b" && {
				is_ipv4 "$c" || c=""
				R_IPNAT[$b]="$c"
			} ;;
			USER) [[ "$b" =~ $RE_USER ]] && R_USERS+=("$b") ;;
			RSYNC) R_RSYNC="yes" ;;
			DUMP) R_DUMP="$b" ;;
			SQL) R_SQL="$b" ;;
			SEEN) R_SEEN="$b" ;;
			SAME) R_SAME="yes" ;;
		esac
	done < "$TMPD/facts"
	[ "${ALLOW_SAME_HOST:-no}" = "yes" ] && R_SAME="no"      # само за тестове на една машина
	[ -n "$R_MYSQLDUMP" ] && R_DUMP="$R_MYSQLDUMP"
	[ -n "$R_MYSQL" ] && R_SQL="$R_MYSQL"
	R_DATADIR=""
	if [ -n "$R_SQL" ]; then
		mapfile -t sv < <(rsh "$R_SQL -N -B -e 'SELECT VERSION(); SELECT @@datadir'" 2> /dev/null < /dev/null)
		R_SQLVER="${sv[0]:-}"
		R_DATADIR="${sv[1]:-}"
		R_DATADIR="${R_DATADIR%/}"
		[[ "$R_DATADIR" =~ ^/[^[:space:]\'\"]+$ ]] || R_DATADIR=""
	fi
	# бързата проверка "писано ли е по базата" е вярна само при MariaDB 10.2+ и MySQL 5.7+
	QC_OK="no" QC_PREFIX="" DUMP_EXTRA=""
	if [[ "$R_SQLVER" =~ ^([0-9]+)\.([0-9]+) ]]; then
		a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
		# при MySQL с включен GTID дъмпът иначе носи ред, който не може да се внесе тук
		if [[ "$R_SQLVER" != *MariaDB* ]] && { [ "$a" -ge 8 ] || { [ "$a" -eq 5 ] && [ "$b" -ge 6 ]; }; }; then
			DUMP_EXTRA="--set-gtid-purged=OFF"
		fi
		if [[ "$R_SQLVER" == *MariaDB* ]]; then
			if [ "$a" -gt 10 ] || { [ "$a" -eq 10 ] && [ "$b" -ge 2 ]; }; then QC_OK="yes"; fi
		elif [ "$a" -ge 8 ]; then
			QC_OK="yes"
			QC_PREFIX="SET SESSION information_schema_stats_expiry=0; "
		elif [ "$a" -eq 5 ] && [ "$b" -ge 7 ]; then
			QC_OK="yes"
		fi
	fi
	return 0
}
# Двата сървъра трябва да са с еднакъв уеб сървър — иначе настройките на сайтовете не се пренасят.
systems_match() {
	local k bad=""
	for k in WEB_SYSTEM WEB_BACKEND PROXY_SYSTEM; do
		[ "${L_CONF[$k]:-}" = "${R_CONF[$k]:-}" ] || bad+=" $k: там '${R_CONF[$k]:-няма}', тук '${L_CONF[$k]:-няма}';"
	done
	[ -z "$bad" ] && return 0
	SYS_DIFF="${bad%;}"
	return 1
}
SYS_DIFF=""

#--------------------------- Настройки на акаунт -------------------------------
u_note() {
	U_NOTES+=("$*")
	note "$*"
}
u_warn() {
	U_NOTES+=("$*")
	[ "$U_RESULT" = "fail" ] || U_RESULT="warn"
	warn "$U_NAME: $*"
}
u_fail() {
	U_NOTES+=("$*")
	U_RESULT="fail"
	warn "$U_NAME: $*"
}
U_NAME="" U_STALE="no" H_LC="" REBUILD_ERRS=""

hrun() {
	local cmd="$1" rc
	shift
	if [ ! -x "$HESTIA/bin/$cmd" ]; then
		log "няма я командата $cmd"
		return 127
	fi
	log "+ $cmd $*"
	# Hestia превръща имената на домейни с idn2, а то иска UTF-8; cron често пуска без него
	if [ -n "$H_LC" ]; then
		LC_ALL="$H_LC" "$HESTIA/bin/$cmd" "$@" >> "$LOG_FILE" 2>&1 < /dev/null
	else
		"$HESTIA/bin/$cmd" "$@" >> "$LOG_FILE" 2>&1 < /dev/null
	fi
	rc=$?
	[ "$rc" -eq 0 ] || log "  $cmd върна код $rc"
	return "$rc"
}
# замества адрес в текст, без да пипа по-дълги адреси, които го съдържат
replace_ip() {
	local old="${2//./\\.}" e
	e="s/(^|[^0-9.])$old([^0-9.]|\$)/\\1$3\\2/g"
	printf '%s' "$1" | sed -E -e "$e" -e "$e"
}
replace_ip_file() {
	local old="${2//./\\.}" e
	e="s/(^|[^0-9.])$old([^0-9.]|\$)/\\1$3\\2/g"
	sed -E -i -e "$e" -e "$e" "$1"
}
# IP='...' в web.conf/dns.conf: адрес, който го няма на този сървър, става L_DEF_IP
map_ip_file() {
	local f="$1" line ip a b
	[ -s "$f" ] || return 0
	: > "$f.tmp"
	while IFS= read -r line || [ -n "$line" ]; do
		ip=$(kv IP "$line")
		if [ -n "$ip" ] && ! local_ip_valid "$ip"; then
			a="IP='$ip'" b="IP='$L_DEF_IP'"
			line="${line/"$a"/$b}"
			OLD_IPS[$ip]=1
		fi
		printf '%s\n' "$line" >> "$f.tmp"
	done < "$f"
	cat "$f.tmp" > "$f" && rm -f "$f.tmp"
}
declare -A OLD_IPS=()

# Взима липсващ шаблон от работещия сървър (само ако тук го няма; нищо не се презаписва).
fetch_tpl() {
	local rel="$1" name="$2" dst="$HESTIA/data/templates/web/$1" there=""
	[ -d "$dst" ] && [[ "$name" =~ $RE_TPL ]] || return 1
	# входът е затворен: извиква се от цикъл, който чете файл, и ssh би изял остатъка му
	rsync -a --ignore-existing -e "$RSH_E" --include="/$name.tpl" --include="/$name.stpl" --exclude='*' \
		"$SRC_USER@$SRC_HOST:$R_HESTIA/data/templates/web/$rel/" "$dst/" >> "$LOG_FILE" 2>&1 < /dev/null
	# Скриптът към шаблона (.sh) Hestia го изпълнява като root, затова не се взима сам.
	if [ ! -e "$dst/$name.sh" ]; then
		there=$(rsync -n -a --out-format='%n' -e "$RSH_E" --include="/$name.sh" --exclude='*' \
			"$SRC_USER@$SRC_HOST:$R_HESTIA/data/templates/web/$rel/" "$dst/" 2> /dev/null < /dev/null)
	fi
	if grep -qxF -- "$name.sh" <<< "$there"; then
		u_warn "шаблонът $name ($rel) има на работещия сървър и скрипт $name.sh — той не се копира автоматично, защото се изпълнява като root. Ако е нужен, пренеси го на ръка в $dst/"
	fi
	return 0
}
# Проверява дали шаблон го има тук; ако не — взима го; ако и там го няма — "default".
need_tpl() { # ключ стойност папка разширения…
	local key="$1" val="$2" rel="$3" e missing="no" dir="$HESTIA/data/templates/web/$3"
	shift 3
	[ -n "$val" ] || return 0
	[ -n "${TPL_SEEN[$rel/$val]:-}" ] && return 0
	TPL_SEEN[$rel/$val]=1
	for e in "$@"; do [ -e "$dir/$val.$e" ] || missing="yes"; done
	[ "$missing" = "no" ] && return 0
	if [ "$DRY" = "yes" ]; then
		u_note "шаблонът $val ($rel) го няма тук — ще се вземе от работещия сървър"
		return 0
	fi
	if [[ "$val" =~ $RE_TPL ]]; then
		fetch_tpl "$rel" "$val"
		missing="no"
		for e in "$@"; do [ -e "$dir/$val.$e" ] || missing="yes"; done
	fi
	if [ "$missing" = "no" ]; then
		u_note "взет е шаблонът $val ($rel) от работещия сървър"
		return 0
	fi
	if [[ "$val" =~ $RE_TPL ]]; then
		sed -i "s/ $key='${val//./\\.}'/ $key='default'/" "$NEW/web.conf"
		u_warn "шаблонът $val ($rel) го няма нито тук, нито там — домейните с него минават на шаблон default"
	else
		u_warn "шаблон с необичайно име ($val) — домейните с него може да не се приложат"
	fi
}
NEW=""
declare -A TPL_SEEN=()

# Прави от суровото копие на настройките на акаунта това, което ще се приложи тук → $NEW
build_new() {
	local u="$1" raw="$STATE_DIR/stage/raw/$1" line d ip f v tpl proxy backend pkg
	local -a lines=()
	NEW="$STATE_DIR/stage/new/$u"
	OLD_IPS=() TPL_SEEN=()
	rm -rf "$NEW"
	mkdir -p "$NEW" && cp -a "$raw/." "$NEW/" || return 1
	mkdir -p "$NEW/ssl" "$NEW/dns" "$NEW/mail"
	for f in web.conf dns.conf mail.conf db.conf cron.conf; do [ -f "$NEW/$f" ] || : > "$NEW/$f"; done

	# бази от вид, който Hestia на този сървър няма (напр. PostgreSQL), се махат от списъка:
	# иначе пресъздаването на базите на акаунта спира с грешка
	for v in mysql pgsql; do
		if [[ ",${L_CONF[DB_SYSTEM]}," != *",$v,"* ]] && grep -q " TYPE='$v'" "$NEW/db.conf"; then
			u_warn "има бази от вид $v ($(grep " TYPE='$v'" "$NEW/db.conf" | sed -n "s/^DB='\([^']*\)'.*/\1/p" | tr '\n' ' ' | sed 's/ $//')), а Hestia на този сървър е без $v — не се пренасят"
			grep -v " TYPE='$v'" "$NEW/db.conf" > "$NEW/db.conf.tmp"
			cat "$NEW/db.conf.tmp" > "$NEW/db.conf" && rm -f "$NEW/db.conf.tmp"
		fi
		# Обратният случай: другият сървър е без този вид бази, значи оттам те няма как да дойдат.
		# Тукашните остават в списъка — иначе биха изглеждали изтрити там и биха се изтрили и тук.
		if [[ ",${L_CONF[DB_SYSTEM]}," == *",$v,"* ]] && [[ ",${R_CONF[DB_SYSTEM]:-}," != *",$v,"* ]] && [ -f "$HESTIA/data/users/$u/db.conf" ]; then
			while IFS= read -r line; do
				d=$(kv DB "$line")
				[ -n "$d" ] || continue
				grep -q "^DB='$d' " "$NEW/db.conf" && continue
				printf '%s\n' "$line" >> "$NEW/db.conf"
				u_note "базата $d ($v) се пази тук както е — другият сървър е без $v и не може да я даде"
			done < <(grep " TYPE='$v'" "$HESTIA/data/users/$u/db.conf")
		fi
	done

	# адресите на сайтовете и на DNS зоните
	map_ip_file "$NEW/web.conf"
	map_ip_file "$NEW/dns.conf"
	for ip in "${!R_IPNAT[@]}"; do
		OLD_IPS[$ip]=1
		[ -n "${R_IPNAT[$ip]}" ] && OLD_IPS[${R_IPNAT[$ip]}]=1
	done
	for f in "$NEW"/dns/*.conf; do
		[ -f "$f" ] || continue
		for ip in "${!OLD_IPS[@]}"; do
			local_ip_valid "$ip" || replace_ip_file "$f" "$ip" "$L_DEF_IP"
		done
	done

	# cron задачите на клиентите не бива да вървят и на двата сървъра: тук се пазят
	# спрени, а оригиналът остава настрана и се връща при "takeover"
	if [ "$DRY" != "yes" ]; then
		mkdir -p "$STATE_DIR/orig/$u" && cp -p "$NEW/cron.conf" "$STATE_DIR/orig/$u/cron.conf"
	fi
	sed -i "s/ SUSPENDED='no'/ SUSPENDED='yes'/" "$NEW/cron.conf"

	# шаблони, PHP версии и пакет. Редовете се четат предварително: need_tpl променя файла,
	# а съобщенията и командите вътре не бива да зависят от входа и изхода на цикъл.
	mapfile -t lines < "$NEW/web.conf"
	for line in ${lines[@]+"${lines[@]}"}; do
		d=$(kv DOMAIN "$line")
		[ -n "$d" ] || continue
		tpl=$(kv TPL "$line") proxy=$(kv PROXY "$line") backend=$(kv BACKEND "$line")
		[ -n "${L_CONF[WEB_SYSTEM]}" ] && need_tpl TPL "$tpl" "${L_CONF[WEB_SYSTEM]}/${L_CONF[WEB_BACKEND]}" tpl stpl
		[ -n "${L_CONF[PROXY_SYSTEM]}" ] && need_tpl PROXY "$proxy" "${L_CONF[PROXY_SYSTEM]}" tpl stpl
		[ -n "${L_CONF[WEB_BACKEND]}" ] && need_tpl BACKEND "$backend" "${L_CONF[WEB_BACKEND]}" tpl
	done
	if [ "${L_CONF[WEB_BACKEND]}" = "php-fpm" ]; then
		mapfile -t lines < "$NEW/web.conf"
		for line in ${lines[@]+"${lines[@]}"}; do
			d=$(kv DOMAIN "$line")
			backend=$(kv BACKEND "$line")
			if [[ "$backend" =~ ^PHP-([0-9]+)_([0-9]+)$ ]]; then
				v="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
				[ -d "$PHP_ETC/$v/fpm" ] || u_warn "сайтът $d иска PHP $v, което го няма тук — няма да работи, докато не го сложиш (v-add-web-php $v)"
			fi
		done
	fi
	pkg=$(conf_get "$NEW/user.conf" PACKAGE)
	if [ -n "$pkg" ] && [[ "$pkg" =~ $RE_TPL ]] && [ ! -e "$HESTIA/data/packages/$pkg.pkg" ] && [ "$DRY" != "yes" ]; then
		rsync -a --ignore-existing -e "$RSH_E" --include="/$pkg.pkg" --exclude='*' \
			"$SRC_USER@$SRC_HOST:$R_HESTIA/data/packages/" "$HESTIA/data/packages/" >> "$LOG_FILE" 2>&1 < /dev/null
		[ -e "$HESTIA/data/packages/$pkg.pkg" ] && u_note "взет е пакетът $pkg от работещия сървър"
	fi
	return 0
}
# Отпечатък на настройките без броячите, които се менят сами (заето място, трафик).
digest_dir() {
	(
		cd "$1" 2> /dev/null || exit 1
		find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
			printf '%s\n' "$f"
			sed -E -e "s/ U_[A-Z_]+='[^']*'//g" -e "/^(U_[A-Z_]+|SUSPENDED_[A-Z_]+|NOTIFICATIONS)=/d" "$f"
		done | sha256sum | cut -d' ' -f1
	)
}
install_conf() { # откъде накъде
	local f d
	mkdir -p "$2" || return 1
	chmod 770 "$2"
	for f in user.conf web.conf dns.conf mail.conf db.conf cron.conf backup-excludes.conf; do
		if [ -f "$1/$f" ]; then cp -p "$1/$f" "$2/$f" || return 1; fi
	done
	for d in ssl dns mail; do
		mkdir -p "$1/$d" "$2/$d"
		rsync -a --delete "$1/$d/" "$2/$d/" || return 1
	done
	return 0
}
# Пресъздава акаунта през Hestia. Връща 1 само ако системният потребител го няма след това;
# команда, върнала грешка, се записва в REBUILD_ERRS — дали настройките остават, решава
# проверката на уеб сървъра, а грешката се показва в състоянието, докато не мине чисто.
rebuild_user() {
	local u="$1"
	REBUILD_ERRS=""
	hrun v-rebuild-user "$u" no || REBUILD_ERRS+=" v-rebuild-user"
	id -u "$u" > /dev/null 2>&1 || return 1
	if [ -n "${L_CONF[WEB_SYSTEM]}" ]; then hrun v-rebuild-web-domains "$u" no || REBUILD_ERRS+=" v-rebuild-web-domains"; fi
	if [ -n "${L_CONF[DNS_SYSTEM]}" ]; then hrun v-rebuild-dns-domains "$u" no || REBUILD_ERRS+=" v-rebuild-dns-domains"; fi
	if [ -n "${L_CONF[MAIL_SYSTEM]}" ]; then hrun v-rebuild-mail-domains "$u" no || REBUILD_ERRS+=" v-rebuild-mail-domains"; fi
	if [ -n "${L_CONF[DB_SYSTEM]}" ]; then hrun v-rebuild-databases "$u" || REBUILD_ERRS+=" v-rebuild-databases"; fi
	if [ -n "${L_CONF[CRON_SYSTEM]}" ]; then hrun v-rebuild-cron-jobs "$u" no || REBUILD_ERRS+=" v-rebuild-cron-jobs"; fi
	return 0
}
# Проверка на конфигурацията на уеб сървъра, преди да се рестартира.
web_test() {
	local c rc=0
	if [ -n "$WEB_TEST_CMD" ]; then
		$WEB_TEST_CMD >> "$LOG_FILE" 2>&1
		return $?
	fi
	for c in "${L_CONF[PROXY_SYSTEM]}" "${L_CONF[WEB_SYSTEM]}"; do
		case "$c" in
			nginx) command -v nginx > /dev/null 2>&1 && { nginx -t >> "$LOG_FILE" 2>&1 || rc=1; } ;;
			apache2) command -v apache2ctl > /dev/null 2>&1 && { apache2ctl -t >> "$LOG_FILE" 2>&1 || rc=1; } ;;
			httpd) command -v httpd > /dev/null 2>&1 && { httpd -t >> "$LOG_FILE" 2>&1 || rc=1; } ;;
		esac
	done
	return "$rc"
}

# Прилага настройките на акаунта тук: трие махнатото, слага новото, пресъздава го
# през Hestia; при неуспех връща предишното състояние. Връща 0 ако акаунтът е годен.
apply_structure() {
	local u="$1" dg="$2" udir="$HESTIA/data/users/$1" prev="$STATE_DIR/prev/$1" x n=0 isnew="no" first="no"
	local -a del_web=() del_dns=() del_mail=() del_db=() add_web=() add_db=()
	[ -f "$udir/user.conf" ] || isnew="yes"
	# акаунт, който вече го има тук, но този скрипт още не е прилагал настройките му
	[ "$isnew" = "no" ] && [ ! -f "$STATE_DIR/digest/$u" ] && first="yes"
	if [ "$isnew" = "no" ]; then
		mapfile -t del_web < <(comm -23 <(objs "$udir/web.conf" DOMAIN | LC_ALL=C sort -u) <(objs "$NEW/web.conf" DOMAIN | LC_ALL=C sort -u))
		mapfile -t del_dns < <(comm -23 <(objs "$udir/dns.conf" DOMAIN | LC_ALL=C sort -u) <(objs "$NEW/dns.conf" DOMAIN | LC_ALL=C sort -u))
		mapfile -t del_mail < <(comm -23 <(objs "$udir/mail.conf" DOMAIN | LC_ALL=C sort -u) <(objs "$NEW/mail.conf" DOMAIN | LC_ALL=C sort -u))
		mapfile -t del_db < <(comm -23 <(objs "$udir/db.conf" DB | LC_ALL=C sort -u) <(objs "$NEW/db.conf" DB | LC_ALL=C sort -u))
	fi
	mapfile -t add_web < <(comm -13 <(objs "$udir/web.conf" DOMAIN | LC_ALL=C sort -u) <(objs "$NEW/web.conf" DOMAIN | LC_ALL=C sort -u))
	mapfile -t add_db < <(comm -13 <(objs "$udir/db.conf" DB | LC_ALL=C sort -u) <(objs "$NEW/db.conf" DB | LC_ALL=C sort -u))
	n=$((${#del_web[@]} + ${#del_dns[@]} + ${#del_mail[@]} + ${#del_db[@]}))

	if [ "$isnew" = "yes" ]; then
		step "$u: нов акаунт (сайтове: ${#add_web[@]}, бази: ${#add_db[@]})"
	else
		step "$u: настройките са променени"
		[ "${#add_web[@]}" -gt 0 ] && note "нови сайтове: ${add_web[*]}"
		[ "${#add_db[@]}" -gt 0 ] && note "нови бази: ${add_db[*]}"
		[ "${#del_web[@]}" -gt 0 ] && note "изтрити сайтове: ${del_web[*]}"
		[ "${#del_dns[@]}" -gt 0 ] && note "изтрити DNS зони: ${del_dns[*]}"
		[ "${#del_mail[@]}" -gt 0 ] && note "изтрити пощенски домейни: ${del_mail[*]}"
		[ "${#del_db[@]}" -gt 0 ] && note "изтрити бази: ${del_db[*]}"
	fi
	if [ "$n" -gt "$MAX_OBJ_DELETE" ] && [ "$ALLOW_DELETES" != "yes" ]; then
		u_fail "на работещия сървър липсват $n домейна/бази, които тук ги има — не ги трия без потвърждение. Ако е очаквано: $SELF sync --allow-deletes $u"
		return 1
	fi
	# При първото изравняване на вече съществуващ акаунт нищо негово не се трие мълчаливо: каквото
	# го има само тук (напр. създадено преди аварията и нестигнало до другия сървър), се показва.
	if [ "$n" -gt 0 ] && [ "$first" = "yes" ] && [ "$ALLOW_DELETES" != "yes" ]; then
		u_fail "тук има $n домейна/бази, които ги няма на работещия сървър (изброени по-горе). При първото изравняване на акаунта не ги трия без изрично съгласие: $SELF sync --allow-deletes $u"
		return 1
	fi
	[ "$DRY" = "yes" ] && return 0

	# при повторен неуспех със същите настройки не се опитва пак на всяко минаване
	if [ "$FORCE" != "yes" ] && [ -f "$STATE_DIR/failed/$u" ] && [ "$(cat "$STATE_DIR/failed/$u")" = "$dg" ]; then
		u_fail "настройките на акаунта не можаха да се приложат при предишен опит (виж $LOG_FILE). Нов опит: $SELF sync --force $u"
		return 1
	fi

	rm -rf "$prev"
	if [ "$isnew" = "no" ]; then
		if ! mkdir -p "$prev" || ! cp -a "$udir/." "$prev/"; then
			u_fail "не мога да запазя сегашните настройки в $prev — нищо не е променено"
			return 1
		fi
	fi
	for x in ${del_web[@]+"${del_web[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-web-domain "$u" "$x" no || u_warn "не можах да изтрия сайта $x"; }
	done
	for x in ${del_dns[@]+"${del_dns[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-dns-domain "$u" "$x" || u_warn "не можах да изтрия DNS зоната $x"; }
	done
	for x in ${del_mail[@]+"${del_mail[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-mail-domain "$u" "$x" || u_warn "не можах да изтрия пощенския домейн $x"; }
	done
	for x in ${del_db[@]+"${del_db[@]}"}; do
		if [[ "$x" =~ $RE_DB ]]; then
			hrun v-delete-database "$u" "$x" || u_warn "не можах да изтрия базата $x"
			rm -f "$STATE_DIR/db/$u/$x".*
		fi
	done

	if install_conf "$NEW" "$udir" && rebuild_user "$u" && web_test; then
		printf '%s\n' "$dg" > "$STATE_DIR/digest/$u"
		rm -f "$STATE_DIR/failed/$u"
		RESTART_NEEDED="yes"
		if [ -n "$REBUILD_ERRS" ]; then
			printf '%s\n' "$REBUILD_ERRS" > "$STATE_DIR/partial/$u"
			u_warn "настройките са приложени, но тези команди на Hestia върнаха грешка:$REBUILD_ERRS (виж $LOG_FILE). Нов опит: $SELF sync --force $u"
		else
			rm -f "$STATE_DIR/partial/$u"
			ok "$u: настройките са приложени"
		fi
		return 0
	fi

	printf '%s\n' "$dg" > "$STATE_DIR/failed/$u"
	if [ "$isnew" = "no" ]; then
		rsync -a --delete "$prev/" "$udir/" && rebuild_user "$u"
		if web_test; then
			u_fail "новите настройки не минаха проверката — върнати са предишните (виж $LOG_FILE)"
		else
			u_fail "новите настройки не минаха проверката и уеб сървърът още се оплаква след връщането — провери на ръка (nginx -t)"
		fi
		RESTART_NEEDED="yes"
		return 1
	fi
	grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$u" >> "$STATE_DIR/adopted"
	u_fail "новият акаунт не можа да се създаде докрай (виж $LOG_FILE). Нов опит: $SELF sync --force $u"
	return 1
}

#------------------------------- Файлове ---------------------------------------
sync_files() {
	local u="$1" home="$HOME_ROOT/$1" rhome="$R_HOME/$1" out d rc x sent del size
	local -a ro=() xs=()
	out=$(rsh "if [ -d $(q "$rhome") ]; then echo 'H ok'; ls -1A $(q "$rhome/web") 2> /dev/null | sed 's/^/W /'; ls -1A $(q "$rhome/mail") 2> /dev/null | sed 's/^/M /'; fi; echo 'E ok'" 2> /dev/null < /dev/null)
	if ! grep -q '^E ok$' <<< "$out"; then
		u_fail "връзката прекъсна, преди да стигна до файловете"
		return 1
	fi
	if ! grep -q '^H ok$' <<< "$out"; then
		u_fail "на работещия сървър няма $rhome — файловете тук не са пипани"
		return 1
	fi
	while IFS= read -r d; do
		[ -n "$d" ] || continue
		if ! grep -qxF -- "W $d" <<< "$out" && ! grep -qxF -- "W $(to_idn "$d")" <<< "$out"; then
			u_fail "на работещия сървър липсва папката на сайта $d ($rhome/web/$d) — файловете тук не са пипани"
			return 1
		fi
	done < <(objs "$NEW/web.conf" DOMAIN)
	if [ "$SYNC_MAIL" = "yes" ]; then
		while IFS= read -r d; do
			[ -n "$d" ] || continue
			# папката с пощата носи името на домейна в punycode, а в настройките то може да е с букви
			if ! grep -qxF -- "M $d" <<< "$out" && ! grep -qxF -- "M $(to_idn "$d")" <<< "$out"; then
				u_fail "на работещия сървър липсва папката с пощата на $d ($rhome/mail/$d) — файловете тук не са пипани"
				return 1
			fi
		done < <(objs "$NEW/mail.conf" DOMAIN)
	fi
	if [ ! -d "$home" ]; then
		if [ "$DRY" = "yes" ]; then
			note "файлове: ще се копират изцяло (акаунтът е нов)"
			return 0
		fi
		u_fail "тук няма $home — файловете не са копирани"
		return 1
	fi

	# копира се като root: папка, подменена тук със символна връзка, би отвела записа другаде
	for x in "$home" "$home/web" "$home/mail"; do
		if [ -L "$x" ]; then
			u_fail "$x тук е символна връзка, а трябва да е папка — файловете не са копирани"
			return 1
		fi
	done
	ro=(-aH --delete "--max-delete=$MAX_DELETE" --timeout=900 --stats
		--exclude=/conf/ --exclude=/tmp/ --exclude=/.cache/ "--exclude=/web/*/logs/")
	# папките, които Hestia сама прави в домашната, не се трият, дори да ги няма там
	for x in web mail .ssh .config .cache .local .composer .vscode-server .npm .wp-cli; do ro+=("--filter=P /$x"); done
	[ "$SYNC_MAIL" = "yes" ] || ro+=(--exclude=/mail/)
	IFS=' ' read -ra xs <<< "$EXTRA_EXCLUDES"
	for x in ${xs[@]+"${xs[@]}"}; do ro+=("--exclude=$x"); done
	[ "$BWLIMIT" -gt 0 ] && ro+=("--bwlimit=$BWLIMIT")
	[ "$DRY" = "yes" ] && ro+=(-n)
	# правата на самата домашна папка ги определя Hestia тук, не другият сървър
	if [ "$DRY" != "yes" ] && command -v getfacl > /dev/null 2>&1; then
		getfacl -p "$home" > "$TMPD/home.acl" 2> /dev/null || : > "$TMPD/home.acl"
	fi
	LC_ALL=C rsync "${ro[@]}" -e "$RSH_E" --rsync-path="nice -n 19 rsync" \
		"$SRC_USER@$SRC_HOST:$rhome/" "$home/" > "$TMPD/rsync.out" 2> "$TMPD/rsync.err" < /dev/null
	rc=$?
	if [ "$DRY" != "yes" ] && [ -s "$TMPD/home.acl" ]; then
		setfacl --restore="$TMPD/home.acl" 2> /dev/null
	fi
	[ -s "$TMPD/rsync.err" ] && sed 's/^/rsync: /' "$TMPD/rsync.err" >> "$LOG_FILE"
	sent=$(sed -n 's/^Number of regular files transferred: \([0-9,]*\).*/\1/p' "$TMPD/rsync.out" | tr -d ,)
	del=$(sed -n 's/^Number of deleted files: \([0-9,]*\).*/\1/p' "$TMPD/rsync.out" | tr -d ,)
	size=$(sed -n 's/^Total transferred file size: \([0-9,]*\).*/\1/p' "$TMPD/rsync.out" | tr -d ,)
	x="файлове: ${sent:-0} нови/променени ($(human "${size:-0}")), ${del:-0} изтрити"
	[ "$DRY" = "yes" ] && x="файлове (само проверка): ${sent:-0} за копиране ($(human "${size:-0}")), ${del:-0} за изтриване"
	case "$rc" in
		0) note "$x" ;;
		24) note "$x — някои файлове изчезнаха, докато се копираха (нормално за работещ сайт)" ;;
		25)
			note "$x"
			u_note "спрях изтриването на $MAX_DELETE файла — останалите ще се изтрият при следващите минавания"
			;;
		23)
			note "$x"
			u_warn "някои файлове не можаха да се копират (виж $LOG_FILE)"
			;;
		*)
			u_fail "копирането на файловете прекъсна (rsync код $rc; $(tail -n1 "$TMPD/rsync.err" 2> /dev/null))"
			return 1
			;;
	esac
	return 0
}

#--------------------------------- Бази ----------------------------------------
lsql() {
	# shellcheck disable=SC2086
	$L_SQL "$@"
}
db_exists_local() {
	[ "$(lsql -N -B -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$1'" 2> /dev/null)" = "1" ]
}
# Една база: бърза проверка → дъмп до файл → проверка, че е цял → внос. Базата тук се
# пипа едва след като дъмпът е изтеглен докрай.
sync_db() {
	local u="$1" db="$2" sd="$STATE_DIR/db/$1" now part fp="" rts="" up="" sha old t typ esc sql n_drop=0 tail5 files nb
	local -a qc=()
	now=$(date +%s)
	mkdir -p "$sd"
	part="$sd/$db.sql.gz.part"

	if [ "$FORCE" != "yes" ] && [ "$DB_MIN_INTERVAL" -gt 0 ] && [ -f "$sd/$db.time" ] \
		&& [ $((now - $(cat "$sd/$db.time"))) -lt $((DB_MIN_INTERVAL * 60)) ] && [ -f "$sd/$db.sha" ]; then
		return 0
	fi

	# Бърза проверка: писано ли е по базата от последния път. Гледат се две неща, защото всяко
	# поотделно може да изпусне промяна: часът на последния запис според сървъра (вижда се веднага,
	# но се губи при рестарт и когато таблицата излезе от паметта му) и файловете на таблиците
	# (не се губят, но се обновяват със закъснение). Каквото едното изпусне, другото го хваща
	# най-късно при следващото минаване. Ако таблиците не са в отделни файлове, проверката не се ползва.
	if [ "$DB_QUICK_CHECK" = "yes" ] && [ "$QC_OK" = "yes" ] && [ -n "$R_DATADIR" ]; then
		sql="${QC_PREFIX}SELECT CONCAT_WS('|', COUNT(*), COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0), COALESCE(MAX(UPDATE_TIME),'-'), COALESCE(MAX(CREATE_TIME),'-'), COALESCE(SUM(TABLE_TYPE<>'VIEW'),0)) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$db'; SHOW GLOBAL STATUS LIKE 'Uptime'; SELECT UNIX_TIMESTAMP();"
		files="find $(q "$R_DATADIR/$db") -maxdepth 1 -type f \\( -name '*.ibd' -o -name '*.MYD' -o -name '*.MAD' -o -name '*.ARZ' -o -name '*.CSV' \\) -printf '%T@ %s %f\\n' 2> /dev/null | LC_ALL=C sort"
		mapfile -t qc < <(rsh "$R_SQL -N -B -e $(q "$sql"); f=\$($files); echo \"FILES \$(printf '%s' \"\$f\" | grep -c .) \$(printf '%s' \"\$f\" | sha256sum | cut -c1-32)\"" 2> /dev/null < /dev/null)
		nb="${qc[0]:-}"
		nb="${nb##*|}"
		if [ "${#qc[@]}" -eq 4 ] && [[ "${qc[2]}" =~ ^[0-9]+$ ]] && [[ "$nb" =~ ^[0-9]+$ ]] && [[ "${qc[1]}" =~ ^Uptime[[:space:]]+([0-9]+)$ ]]; then
			up="${BASH_REMATCH[1]}" rts="${qc[2]}"
			# на всяка таблица трябва да отговаря поне един файл с данни, иначе файловете не казват нищо
			if [[ "${qc[3]}" =~ ^FILES\ ([0-9]+)\ ([a-f0-9]{32})$ ]] && [ "${BASH_REMATCH[1]}" -ge "$nb" ]; then
				fp="${qc[0]}|${BASH_REMATCH[2]}"
			fi
			if [ -n "$fp" ] && [ "$FORCE" != "yes" ] && [ -f "$sd/$db.sha" ] && [ -f "$sd/$db.fp" ] && [ -f "$sd/$db.rts" ] && [ -f "$sd/$db.full" ] \
				&& [ "$(cat "$sd/$db.fp")" = "$fp" ] \
				&& [ $((up + 2)) -ge $((rts - $(cat "$sd/$db.rts"))) ] \
				&& [ $((now - $(cat "$sd/$db.full"))) -lt $((DB_FORCE_HOURS * 3600)) ] \
				&& db_exists_local "$db"; then
				[ "$DRY" = "yes" ] || printf '%s\n' "$now" > "$sd/$db.time"
				DB_SAME=$((DB_SAME + 1))
				return 0
			fi
		fi
	fi
	if [ "$DRY" = "yes" ]; then
		note "база $db: ще се изтегли и сравни"
		return 0
	fi

	sql="set -o pipefail; nice -n 19 $R_DUMP --single-transaction --quick --routines --triggers --events --hex-blob --skip-dump-date --default-character-set=utf8mb4 $DUMP_EXTRA $(q "$db") | gzip -1"
	if ! rsh "bash -c $(q "$sql")" > "$part" 2> "$TMPD/dump.err" < /dev/null; then
		rm -f "$part"
		u_fail "база $db: дъмпът от работещия сървър не завърши ($(tr -d '\r' < "$TMPD/dump.err" | tail -n1)) — базата тук не е пипана"
		return 1
	fi
	tail5=""
	gzip -t "$part" 2> /dev/null && tail5=$(gzip -dc "$part" | tail -n 5)
	if ! grep -q '^-- Dump completed' <<< "$tail5"; then
		rm -f "$part"
		u_fail "база $db: дъмпът пристигна непълен — базата тук не е пипана"
		return 1
	fi
	sha=$(gzip -dc "$part" | sha256sum | cut -d' ' -f1)
	old=""
	[ -f "$sd/$db.sha" ] && old=$(cat "$sd/$db.sha")
	if [ "$FORCE" != "yes" ] && [ "$sha" = "$old" ] && db_exists_local "$db"; then
		DB_SAME=$((DB_SAME + 1))
	else
		if ! db_exists_local "$db"; then
			rm -f "$part"
			u_fail "база $db: тук я няма (Hestia не я създаде) — виж $LOG_FILE"
			return 1
		fi
		rm -f "$sd/$db.sha"
		if ! gzip -dc "$part" | lsql --default-character-set=utf8mb4 "$db" 2> "$TMPD/imp.err"; then
			sed 's/^/import: /' "$TMPD/imp.err" >> "$LOG_FILE"
			[ "$KEEP_DUMPS" = "yes" ] && mv -f "$part" "$sd/$db.failed.sql.gz"
			rm -f "$part"
			u_fail "база $db: вносът тук се провали ($(tail -n1 "$TMPD/imp.err")) — базата може да е наполовина обновена; ще опитам пак при следващото минаване"
			return 1
		fi
		rm -f "$sd/$db.failed.sql.gz"
		# таблици, които вече ги няма на работещия сървър
		# shellcheck disable=SC2016
		gzip -dc "$part" | sed -n -e 's/^DROP TABLE IF EXISTS `\(.*\)`;$/\1/p' -e 's/^DROP SEQUENCE IF EXISTS `\(.*\)`;$/\1/p' | LC_ALL=C sort -u > "$TMPD/dump.tables"
		lsql -N -B -e "SHOW FULL TABLES" "$db" > "$TMPD/local.tables" 2> /dev/null
		if [ -s "$TMPD/dump.tables" ]; then
			while IFS=$'\t' read -r t typ; do
				[ -n "$t" ] || continue
				[[ "$t" == *\\* ]] && continue
				esc="${t//\`/\`\`}"
				grep -qxF -- "$esc" "$TMPD/dump.tables" && continue
				# всеки вид обект се трие със своята команда; непознат вид не се пипа
				if [ "$typ" = "VIEW" ]; then
					lsql -e "DROP VIEW IF EXISTS \`$esc\`" "$db" >> "$LOG_FILE" 2>&1
				elif [ "$typ" = "SEQUENCE" ]; then
					lsql -e "DROP SEQUENCE IF EXISTS \`$esc\`" "$db" >> "$LOG_FILE" 2>&1
				elif [ "$typ" != "BASE TABLE" ]; then
					continue
				else
					lsql -e "SET FOREIGN_KEY_CHECKS=0; DROP TABLE IF EXISTS \`$esc\`" "$db" >> "$LOG_FILE" 2>&1
				fi
				n_drop=$((n_drop + 1))
			done < "$TMPD/local.tables"
		elif [ -s "$TMPD/local.tables" ]; then
			u_warn "база $db: на работещия сървър е празна, а тук има таблици — не ги трия"
		fi
		printf '%s\n' "$sha" > "$sd/$db.sha"
		DB_IMPORTED=$((DB_IMPORTED + 1))
		note "база $db: внесена ($(human "$(stat -c %s "$part")") компресирана$([ "$n_drop" -gt 0 ] && printf ', махнати %s излишни таблици' "$n_drop"))"
	fi
	if [ "$KEEP_DUMPS" = "yes" ]; then mv -f "$part" "$sd/$db.sql.gz"; else rm -f "$part" "$sd/$db.sql.gz"; fi
	printf '%s\n' "$now" > "$sd/$db.time"
	printf '%s\n' "$now" > "$sd/$db.full"
	if [ -n "$fp" ]; then
		printf '%s\n' "$fp" > "$sd/$db.fp"
		printf '%s\n' "$rts" > "$sd/$db.rts"
	else
		rm -f "$sd/$db.fp" "$sd/$db.rts"
	fi
	return 0
}
DB_SAME=0 DB_IMPORTED=0 L_SQL_OK="no"
# Забравя какво е внасяно в базите тук. Вика се при всяка смяна на ролята: докато сървърът
# е бил работещ, базите му са се променяли и старите отпечатъци вече не казват какво има в тях.
db_state_reset() {
	local f
	for f in "$STATE_DIR"/db/*/*.sha "$STATE_DIR"/db/*/*.fp "$STATE_DIR"/db/*/*.rts "$STATE_DIR"/db/*/*.full "$STATE_DIR"/db/*/*.time; do
		[ -f "$f" ] && rm -f "$f"
	done
	return 0
}

sync_dbs() {
	local u="$1" line db typ host
	DB_SAME=0 DB_IMPORTED=0
	[ -s "$NEW/db.conf" ] || return 0
	if [ -z "$R_DUMP" ] || [ -z "$L_SQL" ]; then
		u_fail "базите не са копирани: липсва mysqldump на работещия сървър или mysql клиент тук"
		return 1
	fi
	if [ "$L_SQL_OK" != "yes" ]; then
		u_fail "базите не са копирани: не мога да вляза в базата данни на този сървър като root ($L_SQL)"
		return 1
	fi
	while IFS= read -r line; do
		db=$(kv DB "$line") typ=$(kv TYPE "$line") host=$(kv HOST "$line")
		[ -n "$db" ] || continue
		if [ "$typ" != "mysql" ]; then
			u_warn "база $db е $typ — този скрипт копира само MySQL/MariaDB бази"
			continue
		fi
		if [ "$host" != "localhost" ] && [ "$host" != "127.0.0.1" ]; then
			u_note "база $db е на отделен сървър ($host) — не се копира"
			continue
		fi
		if ! [[ "$db" =~ $RE_DB ]]; then
			u_warn "база с необичайно име се пропуска: $db"
			continue
		fi
		if [ "$(kv SUSPENDED "$line")" = "yes" ]; then
			u_note "база $db е спряна (suspended) — не се копира"
			continue
		fi
		sync_db "$u" "$db" < /dev/null
	done < "$NEW/db.conf"
	[ "$DRY" = "yes" ] || note "бази: $DB_IMPORTED внесени, $DB_SAME без промяна"
	return 0
}

#------------------------------ Един акаунт ------------------------------------
sync_user() {
	local u="$1" raw="$STATE_DIR/stage/raw/$1" udir="$HESTIA/data/users/$1" dg old="" struct_ok="yes" reapply="no"
	U_NAME="$u" U_RESULT="ok" U_NOTES=() U_STALE="no"
	if [ ! -s "$raw/user.conf" ] || ! grep -q "^NAME=\|^FNAME=\|^PACKAGE=" "$raw/user.conf"; then
		u_fail "настройките на акаунта не дойдоха цели от работещия сървър — нищо не е променено"
		user_done
		return 1
	fi
	if [ "$(conf_get "$raw/user.conf" SUSPENDED)" = "yes" ]; then
		if [ ! -f "$STATE_DIR/digest/$u" ] || [ ! -f "$udir/user.conf" ]; then
			note "$u: акаунтът е спрян (suspended) на работещия сървър и го няма тук — пропуска се"
			log "$u: suspended — пропуснат"
			return 0
		fi
		# копието тук се спира също, за да не тръгне спрян акаунт при превключване
		if [ "$(conf_get "$udir/user.conf" SUSPENDED)" != "yes" ]; then
			if [ "$DRY" = "yes" ]; then
				note "$u: спрян е на работещия сървър — ще бъде спрян и тук"
			elif hrun v-suspend-user "$u" no; then
				RESTART_NEEDED="yes"
				note "$u: спрян е на работещия сървър — спрян е и тук"
			else
				u_warn "спрян е на работещия сървър, но не можах да го спра тук (виж $LOG_FILE)"
			fi
		fi
		U_NOTES+=("спрян е (suspended) на работещия сървър — данните му тук не се обновяват")
		U_STALE="yes"
		user_done
		return 0
	fi
	if [ -f "$udir/user.conf" ] && [ -f "$STATE_DIR/digest/$u" ] && [ "$(conf_get "$udir/user.conf" SUSPENDED)" = "yes" ]; then
		if [ "$DRY" = "yes" ]; then
			note "$u: вече не е спрян на работещия сървър — ще бъде пуснат и тук"
		else
			hrun v-unsuspend-user "$u" no || u_warn "не можах да пусна акаунта тук (виж $LOG_FILE)"
			# настройките се прилагат наново при всички случаи: пускането връща и cron задачите му
			reapply="yes"
			rm -f "$STATE_DIR/failed/$u"
		fi
	fi
	if [ -f "$udir/user.conf" ] && [ ! -f "$STATE_DIR/digest/$u" ] && [ "$ADOPT" != "yes" ] \
		&& ! grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null; then
		u_fail "акаунтът вече го има тук и не е правен от този скрипт — няма да го презапиша без съгласие: $SELF sync --adopt $u"
		user_done
		return 1
	fi
	info "$u"
	if ! build_new "$u"; then
		u_fail "не можах да подготвя настройките (място на диска в $STATE_DIR?)"
		user_done
		return 1
	fi
	dg=$(digest_dir "$NEW")
	[ -f "$STATE_DIR/digest/$u" ] && old=$(cat "$STATE_DIR/digest/$u")
	if [ ! -f "$udir/user.conf" ] || [ "$dg" != "$old" ] || [ "$FORCE" = "yes" ] || [ "$reapply" = "yes" ]; then
		apply_structure "$u" "$dg" || struct_ok="no"
		if [ "$DRY" != "yes" ] && [ "$struct_ok" = "yes" ] && [ "$ADOPT" = "yes" ]; then
			grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$u" >> "$STATE_DIR/adopted"
		fi
	elif [ "$DRY" != "yes" ]; then
		rm -f "$STATE_DIR/failed/$u"          # настройките пак са като приложените — няма какво да се пробва
		if [ -s "$STATE_DIR/partial/$u" ]; then
			u_warn "при последното прилагане на настройките тези команди на Hestia върнаха грешка:$(cat "$STATE_DIR/partial/$u") (виж $LOG_FILE). Нов опит: $SELF sync --force $u"
		fi
	fi
	# данните се копират и когато новите настройки не са минали — върнати са предишните
	# и старите сайтове и бази продължават да се обновяват
	if [ -f "$udir/user.conf" ] || [ "$DRY" = "yes" ]; then
		if [ "$struct_ok" = "no" ] && [ -f "$udir/db.conf" ]; then
			# работи се по това, което реално е тук
			cp -p "$udir/web.conf" "$NEW/web.conf" 2> /dev/null
			cp -p "$udir/db.conf" "$NEW/db.conf" 2> /dev/null
		fi
		[ "$DO_FILES" = "yes" ] && sync_files "$u"
		[ "$DO_DB" = "yes" ] && sync_dbs "$u"
	fi
	user_done
	[ "$U_RESULT" != "fail" ]
}
user_done() {
	local f="$STATE_DIR/status/$U_NAME" x
	case "$U_RESULT" in
		ok) N_OK=$((N_OK + 1)) ;;
		warn) N_WARN=$((N_WARN + 1)) ;;
		*) N_FAIL=$((N_FAIL + 1)) ;;
	esac
	[ "$DRY" = "yes" ] && return 0
	{
		printf '%s\n%s\n' "$(date +%s)" "$U_RESULT"
		for x in ${U_NOTES[@]+"${U_NOTES[@]}"}; do printf '%s\n' "$x"; done
	} > "$f.new" && mv -f "$f.new" "$f"
	# часът на последното годно копие не се мести, когато данните не са обновявани
	if [ "$U_RESULT" != "fail" ] && [ "$U_STALE" != "yes" ]; then date +%s > "$STATE_DIR/status/$U_NAME.ok"; fi
	return 0
}

#---------------------------- Едно минаване ------------------------------------
notify_panel() { hrun v-add-user-notification "$ROOT_USER" "Резервен сървър" "$1" > /dev/null 2>&1; }

# Връзката с работещия сървър; при неуспех съобщава само първия път.
connect_or_report() {
	local since
	if ssh_open && remote_facts; then
		if [ -f "$STATE_DIR/unreachable" ]; then
			since=$(date -d "@$(cat "$STATE_DIR/unreachable")" '+%F %H:%M' 2> /dev/null)
			rm -f "$STATE_DIR/unreachable"
			log "връзката с $SRC_HOST е възстановена (нямаше я от $since)"
			notify_panel "Връзката с работещия сървър $SRC_HOST е възстановена (нямаше я от $since)."
		fi
		return 0
	fi
	log "няма връзка с $SRC_HOST:$SRC_PORT — $CONN_ERR"
	if [ "$DRY" = "yes" ]; then
		err "Няма връзка с работещия сървър $SRC_HOST:$SRC_PORT ($CONN_ERR)."
	elif [ ! -f "$STATE_DIR/unreachable" ]; then
		date +%s > "$STATE_DIR/unreachable"
		err "Няма връзка с работещия сървър $SRC_HOST:$SRC_PORT ($CONN_ERR). Тук нищо не е променено."
		echo "  Ако той наистина е паднал и този трябва да поеме: $SELF takeover" >&2
		notify_panel "Няма връзка с работещия сървър $SRC_HOST ($CONN_ERR). Ако е паднал: $SELF takeover"
	elif [ "$QUIET" != "yes" ]; then
		err "Няма връзка с работещия сървър $SRC_HOST:$SRC_PORT ($CONN_ERR) от $(date -d "@$(cat "$STATE_DIR/unreachable")" '+%F %H:%M'). Тук нищо не е променено."
	fi
	return 1
}
users_to_sync() {
	local u
	SYNC_USERS=()
	for u in ${R_USERS[@]+"${R_USERS[@]}"}; do
		[ "$u" = "$ROOT_USER" ] && continue
		[ "$u" = "${R_CONF[ROOT_USER]:-admin}" ] && continue
		in_list "$u" "$EXCLUDE_USERS" && continue
		if [ -n "$ONLY_USERS" ] && ! in_list "$u" "$ONLY_USERS"; then continue; fi
		if [ "${#ARGS_USERS[@]}" -gt 0 ] && ! in_list "$u" "${ARGS_USERS[*]}"; then continue; fi
		SYNC_USERS+=("$u")
	done
}
declare -a SYNC_USERS=()

do_sync() {
	local u t0 rc=0 x h role
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	config_check
	state_init
	role=$(role_get)
	if [ "$role" = "active" ]; then
		log "sync: отказано — този сървър е работещият"
		[ "$QUIET" = "yes" ] && exit 0
		die "Този сървър е поел работата на $(role_since) и не е резервен — синхронизация от $SRC_HOST би изтрила новите данни тук. Ако наистина трябва пак да стане резервен: $SELF standby"
	fi
	[ "$role" = "standby" ] || die "Този сървър още не е настроен като резервен — пусни: $SELF setup"
	lock_take
	local_facts
	pick_dst_ip || fatal "В Hestia на този сървър няма нито един IP адрес (v-list-sys-ips)."
	t0=$(date +%s)
	[ "$DRY" = "yes" ] && info "Само проверка — нищо няма да се промени"
	connect_or_report || exit 2
	[ "$R_SAME" = "no" ] || fatal "Адресът $SRC_HOST води към същия този сървър — резервният и работещият трябва да са различни машини. Поправи го с: $SELF setup"
	systems_match || fatal "Двата сървъра са с различен уеб сървър, настройките на сайтовете не могат да се пренесат:$SYS_DIFF"
	[ "$R_RSYNC" = "yes" ] || fatal "На работещия сървър няма rsync (apt install rsync там)."
	if [ "$DO_DB" = "yes" ] && { [ -z "$R_DUMP" ] || [ -z "$L_SQL" ]; }; then
		warn "Базите няма да се копират: липсва mysqldump на работещия сървър или mysql клиент тук."
	fi
	L_SQL_OK="no"
	if [ -n "$L_SQL" ] && [ "$(lsql -N -B -e 'SELECT 1' 2> /dev/null)" = "1" ]; then L_SQL_OK="yes"; fi

	# настройките на всички акаунти — с едно теглене
	mkdir -p "$STATE_DIR/stage/raw" "$STATE_DIR/stage/new"
	if ! rsync -a --delete --delete-excluded -e "$RSH_E" \
		--include='/*/' --include='/*/user.conf' --include='/*/web.conf' --include='/*/dns.conf' \
		--include='/*/mail.conf' --include='/*/db.conf' --include='/*/cron.conf' --include='/*/backup-excludes.conf' \
		--include='/*/ssl/' --include='/*/ssl/**' --include='/*/dns/' --include='/*/dns/**' \
		--include='/*/mail/' --include='/*/mail/**' --exclude='*' \
		"$SRC_USER@$SRC_HOST:$R_HESTIA/data/users/" "$STATE_DIR/stage/raw/" >> "$LOG_FILE" 2>&1 < /dev/null; then
		fatal "Не можах да изтегля настройките на акаунтите от $SRC_HOST (виж $LOG_FILE). Тук нищо не е променено."
	fi
	users_to_sync
	for u in ${ARGS_USERS[@]+"${ARGS_USERS[@]}"}; do
		in_list "$u" "${SYNC_USERS[*]:-}" || warn "Акаунт '$u' го няма на работещия сървър или е изключен от копирането."
	done
	if [ "${#SYNC_USERS[@]}" -eq 0 ]; then
		warn "Няма акаунти за копиране."
	fi
	N_OK=0 N_WARN=0 N_FAIL=0 RESTART_NEEDED="no"
	for u in ${SYNC_USERS[@]+"${SYNC_USERS[@]}"}; do
		sync_user "$u" || rc=1
		# ако връзката е паднала по средата, няма смисъл да се продължава
		if [ "$U_RESULT" = "fail" ] && ! rsh true 2> /dev/null < /dev/null; then
			warn "Връзката с $SRC_HOST прекъсна — спирам дотук. Останалите акаунти не са пипани."
			rc=2
			break
		fi
	done
	if [ "$RESTART_NEEDED" = "yes" ]; then
		step "Презареждам услугите"
		for x in v-restart-web-backend v-restart-web v-restart-proxy v-restart-dns v-restart-mail v-restart-cron; do
			hrun "$x" || warn "Услугата не се презареди чисто: $x върна грешка (виж $LOG_FILE) — новите настройки може още да не са в сила."
		done
	fi
	# акаунти, които ги има тук, но вече ги няма там — не се трият, само се съобщават
	if [ "${#ARGS_USERS[@]}" -eq 0 ]; then
		for h in "$STATE_DIR"/digest/*; do
			[ -f "$h" ] || continue
			x="${h##*/}"
			in_list "$x" "${R_USERS[*]:-}" || warn "Акаунтът $x го има тук, но вече го няма на работещия сървър — не го трия. Ако не трябва: v-delete-user $x"
		done
	fi
	# "последно минаване" в състоянието е само пълно минаване, не копиране на отделни акаунти
	if [ "$DRY" != "yes" ] && [ "${#ARGS_USERS[@]}" -eq 0 ] && [ "$rc" -ne 2 ]; then
		printf 'start=%s\nend=%s\nok=%s\nwarn=%s\nfail=%s\n' "$t0" "$(date +%s)" "$N_OK" "$N_WARN" "$N_FAIL" > "$STATE_DIR/last"
	fi
	info "Готово за $(($(date +%s) - t0)) сек: $N_OK наред, $N_WARN с бележки, $N_FAIL неуспешни"
	[ "$N_WARN" -gt 0 ] && [ "$rc" -eq 0 ] && rc=1
	problems_flush
	return "$rc"
}
# При пускане по график: проблемите излизат само ако са различни от предишния път.
problems_flush() {
	local h x
	[ "$QUIET" = "yes" ] || return 0
	h=$(printf '%s\n' ${PROBLEMS[@]+"${PROBLEMS[@]}"} | sha256sum | cut -d' ' -f1)
	if [ "${#PROBLEMS[@]}" -eq 0 ]; then
		if [ -s "$STATE_DIR/problems" ]; then
			rm -f "$STATE_DIR/problems"
			echo "hestia-standby: проблемите от предишните минавания са отстранени."
		fi
		return 0
	fi
	[ -f "$STATE_DIR/problems" ] && [ "$(cat "$STATE_DIR/problems")" = "$h" ] && return 0
	printf '%s\n' "$h" > "$STATE_DIR/problems"
	echo "hestia-standby на $(hostname): проблеми при копирането от $SRC_HOST" >&2
	for x in "${PROBLEMS[@]}"; do echo "  - $x" >&2; done
	echo "Подробности: $LOG_FILE и \"$SELF status\". Същото съобщение няма да се повтаря, докато нещо не се промени." >&2
}

#------------------------------- Състояние -------------------------------------
timer_minutes() {
	[ -r "$CRON_FILE" ] || return 1
	sed -n 's/^# interval=\([0-9]*\)$/\1/p' "$CRON_FILE" | head -n1
}
do_status() {
	local role now f u t r x age line first m bad=0
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	state_init
	role=$(role_get)
	now=$(date +%s)
	printf '%sРезервен сървър — състояние%s\n' "$C_B" "$C_0"
	case "$role" in
		standby) echo "  Роля:      резервен — копие на $SRC_HOST (от $(role_since))" ;;
		active)
			echo "  Роля:      РАБОТЕЩ — този сървър е поел работата на $(role_since)"
			echo "             Синхронизацията от $SRC_HOST е спряна. Обратно: $SELF standby"
			;;
		*) echo "  Роля:      не е настроен — $SELF setup" ;;
	esac
	if m=$(timer_minutes) && [ -n "$m" ]; then
		echo "  График:    на всеки $m мин"
	else
		echo "  График:    няма (пуска се на ръка) — $SELF timer 15"
	fi
	if [ "$role" = "standby" ]; then
		if [ -f "$STATE_DIR/unreachable" ]; then
			echo "  Връзка:    ${C_R}НЯМА от $(date -d "@$(cat "$STATE_DIR/unreachable")" '+%F %H:%M')${C_0} (според последното минаване)"
			bad=1
		fi
		if [ -r "$STATE_DIR/last" ]; then
			t=$(sed -n 's/^end=//p' "$STATE_DIR/last")
			[[ "$t" =~ ^[0-9]+$ ]] || t="$now"
			echo "  Последно:  $(date -d "@$t" '+%F %H:%M') ($(ago $((now - t)))) — $(sed -n 's/^ok=//p' "$STATE_DIR/last") наред, $(sed -n 's/^warn=//p' "$STATE_DIR/last") с бележки, $(sed -n 's/^fail=//p' "$STATE_DIR/last") неуспешни"
			if [ -n "$m" ] && [ $((now - t)) -gt $((m * 60 * 3 + 600)) ]; then
				echo "             ${C_Y}По график трябваше да е минало по-скоро — провери cron и $LOG_FILE${C_0}"
				bad=1
			fi
		else
			echo "  Последно:  още не е правено копие — $SELF sync"
		fi
	fi
	echo
	printf '  %s%s%s\n' "$(pad "АКАУНТ" 24)" "$(pad "ГОДНО КОПИЕ" 18)" "СЪСТОЯНИЕ"
	first="yes"
	for f in "$STATE_DIR"/status/*; do
		[ -f "$f" ] || continue
		[[ "$f" == *.ok ]] && continue
		[[ "$f" == *.new ]] && continue
		u="${f##*/}"
		first="no"
		{
			IFS= read -r t
			IFS= read -r r
		} < "$f"
		age="няма"
		[ -r "$f.ok" ] && age=$(ago $((now - $(cat "$f.ok"))))
		case "$r" in
			ok) x="${C_G}наред${C_0}" ;;
			warn) x="${C_Y}с бележки${C_0}" ;;
			*)
				x="${C_R}НЕУСПЕШНО${C_0}"
				bad=1
				;;
		esac
		printf '  %s%s%s\n' "$(pad "$u" 24)" "$(pad "$age" 18)" "$x"
		tail -n +3 "$f" | while IFS= read -r line; do printf '      • %s\n' "$line"; done
	done
	[ "$first" = "yes" ] && echo "  (още няма копирани акаунти)"
	return "$bad"
}

#--------------------------------- График --------------------------------------
do_timer() {
	local arg="${1:-}" expr="" m
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	state_init
	if [ "$arg" = "off" ]; then
		if [ -e "$CRON_FILE" ]; then
			rm -f "$CRON_FILE" && ok "Графикът е спрян ($CRON_FILE е махнат)."
		else
			echo "  График няма."
		fi
		return 0
	fi
	if [ -z "$arg" ]; then
		if m=$(timer_minutes) && [ -n "$m" ]; then echo "  Графикът е на всеки $m мин ($CRON_FILE)."; else echo "  График няма. Пример: $SELF timer 15"; fi
		return 0
	fi
	[[ "$arg" =~ ^[0-9]{1,4}$ ]] || die "Очаквам минути или off, напр.: $SELF timer 15"
	arg=$((10#$arg))
	if [ "$arg" -ge 5 ] && [ "$arg" -lt 60 ] && [ $((60 % arg)) -eq 0 ]; then
		expr="*/$arg * * * *"
	elif [ "$arg" -eq 60 ]; then
		expr="7 * * * *"
	elif [ "$arg" -gt 60 ] && [ "$arg" -le 1440 ] && [ $((arg % 60)) -eq 0 ] && [ $((24 % (arg / 60))) -eq 0 ]; then
		if [ "$arg" -eq 1440 ]; then expr="7 3 * * *"; else expr="7 */$((arg / 60)) * * *"; fi
	else
		die "Позволени стойности: 5, 10, 15, 20, 30, 60, 120, 180, 240, 360, 480, 720, 1440 минути."
	fi
	[ "$(role_get)" = "standby" ] || die "Графикът има смисъл само на резервен сървър (сега ролята е: $(role_get))."
	case "$SELF" in
		/tmp/* | /var/tmp/* | /dev/*) die "Скриптът е във временна папка ($SELF) — премести го напр. в /usr/local/sbin и пусни пак." ;;
	esac
	[[ "$SELF" =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "В пътя до скрипта ($SELF) има интервал или особен знак и cron няма да го пусне — премести го напр. в /usr/local/sbin."
	{
		echo "# hestia-standby: копиране от $SRC_HOST. Прави го и го маха \"$SELF timer\"."
		echo "# interval=$arg"
		echo "$expr root $SELF sync --quiet"
	} > "$CRON_FILE" || die "Не мога да запиша $CRON_FILE"
	chmod 644 "$CRON_FILE"
	ok "Графикът е пуснат: на всеки $arg мин ($CRON_FILE)."
	echo "  Проблемите идват с писмо от cron до root; състоянието: $SELF status"
}

#------------------------------- Cloudflare ------------------------------------
cf_token_get() {
	local t="" src="въведен на ръка"
	[ -n "$CF_TOKEN" ] && return 0
	if [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_ENV" ]; then
		t="$CF_TOKEN_ENV"
		src="от променливата CF_API_TOKEN"
	elif [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_FILE" ]; then
		[ -r "$CF_TOKEN_FILE" ] || {
			warn "Не мога да прочета файла с токена: $CF_TOKEN_FILE"
			return 1
		}
		if [ -n "$(find "$CF_TOKEN_FILE" -maxdepth 0 -perm /077 2> /dev/null)" ]; then
			warn "Файлът $CF_TOKEN_FILE се чете и от други потребители — chmod 600 $CF_TOKEN_FILE"
		fi
		IFS= read -r t < "$CF_TOKEN_FILE" || true
		src="от файла $CF_TOKEN_FILE"
	else
		echo "  Трябва API токен от Cloudflare с права Zone → DNS → Edit и Zone → Zone → Read"
		echo "  (dash.cloudflare.com → My Profile → API Tokens → Create Token)."
		echo "  Не се вижда, докато го пишеш, и не се записва никъде."
		IFS= read -rs -p "  API токен: " t || exit 1
		echo
	fi
	t="${t//[[:space:]]/}"
	if ! [[ "$t" =~ ^[A-Za-z0-9._-]{20,}$ ]]; then
		warn "Това не прилича на API токен на Cloudflare."
		CF_ASK="yes"
		return 1
	fi
	CF_TOKEN="$t"
	log "cloudflare: токенът е $src"
	return 0
}
# cf_api МЕТОД ПЪТ [ТЯЛО] — отговорът остава в $TMPD/cf.json. Токенът отива към curl
# през стандартния му вход, не като аргумент.
cf_api() {
	local method="$1" path="$2" body="${3:-}" try
	local -a args=()
	CF_ERR=""
	tmp_dir
	args=(-sS -X "$method" -o "$TMPD/cf.json" -w '%{http_code}' --connect-timeout 15 --max-time 60 -K -)
	[ -n "$body" ] && args+=(-H "Content-Type: application/json" --data "$body")
	for try in 1 2; do
		: > "$TMPD/cf.json"
		CF_HTTP=$(printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" \
			| curl "${args[@]}" "$CF_API$path" 2> "$TMPD/cf.err")
		[ "$CF_HTTP" = "429" ] && [ "$try" -eq 1 ] || break
		sleep 20
	done
	if jq -e '.success == true' "$TMPD/cf.json" > /dev/null 2>&1; then return 0; fi
	CF_ERR=$(jq -r '[.errors[]?.message] | join("; ")' "$TMPD/cf.json" 2> /dev/null)
	[ -n "$CF_ERR" ] || CF_ERR=$(head -c 200 "$TMPD/cf.err" 2> /dev/null | tr -d '\r\n')
	[ -n "$CF_ERR" ] || CF_ERR="няма отговор"
	CF_ERR="HTTP ${CF_HTTP:-000}: $CF_ERR"
	return 1
}
cf_load_zones() {
	local page=1 id name
	CF_ZONE_ID=() CF_ZONE_NAME=()
	while [ "$page" -le 200 ]; do
		cf_api GET "/zones?per_page=50&page=$page" || return 1
		while IFS=$'\t' read -r id name; do
			[[ "$id" =~ ^[a-f0-9]{32}$ ]] && [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
			CF_ZONE_ID+=("$id")
			CF_ZONE_NAME+=("$name")
		done < <(jq -r '.result[]? | [.id, .name] | @tsv' "$TMPD/cf.json" 2> /dev/null)
		[ "$(jq -r '.result | length' "$TMPD/cf.json" 2> /dev/null)" = "50" ] || break
		page=$((page + 1))
	done
	return 0
}
cf_load_records() {
	local i page zid id type name c64 proxied
	CF_R_ZONE=() CF_R_ID=() CF_R_TYPE=() CF_R_NAME=() CF_R_C64=() CF_R_PROX=()
	for i in "${!CF_ZONE_ID[@]}"; do
		zid="${CF_ZONE_ID[$i]}"
		page=1
		while [ "$page" -le 500 ]; do
			if ! cf_api GET "/zones/$zid/dns_records?per_page=500&page=$page"; then
				warn "Зона ${CF_ZONE_NAME[$i]}: не мога да прочета записите ($CF_ERR) — прескачам я."
				break
			fi
			while IFS="$JSEP" read -r id type name c64 proxied; do
				[[ "$id" =~ ^[a-f0-9]{32}$ ]] && [[ "$name" =~ $RE_OBJ ]] && [ -n "$c64" ] || continue
				CF_R_ZONE+=("$i")
				CF_R_ID+=("$id")
				CF_R_TYPE+=("$type")
				CF_R_NAME+=("$name")
				CF_R_C64+=("$c64")
				CF_R_PROX+=("$proxied")
			done < <(jq -r '.result[]? | select(.type == "A" or .type == "TXT")
				| [.id, .type, .name, (.content | @base64), (.proxied // false | tostring)] | join("\u001f")' "$TMPD/cf.json" 2> /dev/null)
			[ "$(jq -r '.result | length' "$TMPD/cf.json" 2> /dev/null)" = "500" ] || break
			page=$((page + 1))
		done
	done
	return 0
}
# домейните на този сървър (сайтове с псевдонимите им, пощенски и DNS домейни)
cf_local_domains() {
	local f line d a ismail
	local -a names=()
	CF_LOCAL=() CF_LMAIL=()
	for f in "$HESTIA"/data/users/*/web.conf "$HESTIA"/data/users/*/mail.conf "$HESTIA"/data/users/*/dns.conf; do
		[ -f "$f" ] || continue
		ismail="no"
		[ "${f##*/}" = "mail.conf" ] && ismail="yes"
		while IFS= read -r line; do
			d=$(kv DOMAIN "$line")
			[[ "$d" =~ $RE_OBJ ]] || continue
			d=$(to_idn "$d")
			CF_LOCAL[$d]=1
			[ "$ismail" = "yes" ] && CF_LMAIL[$d]=1
			a=$(kv ALIAS "$line")
			IFS=', ' read -ra names <<< "$a"
			for a in ${names[@]+"${names[@]}"}; do
				[[ "$a" =~ $RE_OBJ ]] && CF_LOCAL[$(to_idn "$a")]=1
			done
		done < "$f"
	done
	return 0
}
# Мести ли се записът с това име: да, ако е домейн на този сървър, служебно име към
# такъв (www., ftp., *.), пощенско име към домейн с поща тук. Друг поддомейн — не.
cf_moves() {
	local n base svc
	n=$(to_idn "$1")
	[ -n "${CF_LOCAL[$n]:-}" ] && return 0
	[[ "$n" == *.* ]] || return 1
	base="${n#*.}"
	svc="${n%%.*}"
	[ -n "${CF_LOCAL[$base]:-}" ] || return 1
	[[ "$svc" =~ ^(\*|www|ftp)$ ]] && return 0
	if [[ "$svc" =~ ^(mail|webmail|smtp|imap|pop|pop3|mx|autodiscover|autoconfig)$ ]] && [ -n "${CF_LMAIL[$base]:-}" ]; then return 0; fi
	return 1
}
# TXT запис (SPF и подобни): мести се, ако е на домейн от този сървър или под такъв
cf_txt_local() {
	local p
	p=$(to_idn "$1")
	while :; do
		[ -n "${CF_LOCAL[$p]:-}" ] && return 0
		[[ "$p" == *.* ]] || return 1
		p="${p#*.}"
	done
}
cf_need_tools() {
	local c
	for c in curl jq base64; do
		command -v "$c" > /dev/null 2>&1 || {
			warn "За работа с Cloudflare трябва '$c' (apt install curl jq)."
			return 1
		}
	done
}
# Сменя в Cloudflare адреса OLD с NEW за записите на домейните от този сървър.
# Промяна тръгва само след изричен отговор "да" на въпроса по-долу.
cf_switch() {
	local old="$1" new="$2" i c content newc n=0 n_prox=0 n_dir=0 n_txt=0 n_ok=0 shown=0 zi body ufile
	local -a pick=() pnew=() left=()
	cf_need_tools || return 1
	if ! is_ipv4 "$old" || ! is_ipv4 "$new"; then
		warn "Трябват два валидни адреса (стар: '$old', нов: '$new')."
		return 1
	fi
	if [ "$old" = "$new" ]; then
		warn "Старият и новият адрес са един и същ ($old)."
		return 1
	fi
	if is_private_ip "$new"; then
		warn "Новият адрес $new е частен — Cloudflare няма да стигне до него. Подай публичния с --cf-new-ip."
		return 1
	fi
	cf_token_get || return 1
	step "Чета зоните и записите от Cloudflare"
	if ! cf_load_zones; then
		warn "Cloudflare отказа: $CF_ERR"
		CF_TOKEN=""
		CF_ASK="yes"
		return 1
	fi
	cf_load_records
	cf_local_domains
	for i in "${!CF_R_ID[@]}"; do
		content=$(printf '%s' "${CF_R_C64[$i]}" | base64 -d 2> /dev/null)
		if [ "${CF_R_TYPE[$i]}" = "A" ]; then
			[ "$content" = "$old" ] || continue
			if cf_moves "${CF_R_NAME[$i]}"; then
				pick+=("$i")
				pnew+=("$new")
			else
				left+=("${CF_R_NAME[$i]}")
			fi
		else
			newc=$(replace_ip "$content" "$old" "$new")
			[ "$newc" != "$content" ] || continue
			if cf_txt_local "${CF_R_NAME[$i]}"; then
				pick+=("$i")
				pnew+=("$newc")
			else
				left+=("${CF_R_NAME[$i]} (TXT)")
			fi
		fi
	done
	n="${#pick[@]}"
	echo
	if [ "$n" -eq 0 ]; then
		echo "  В Cloudflare няма записи към $old за домейните от този сървър — нищо не е променено."
		[ "${#left[@]}" -gt 0 ] && echo "  Към $old сочат само записи на други домейни: ${left[*]}"
		return 0
	fi
	printf '%sСмяна в Cloudflare: %s → %s%s\n' "$C_B" "$old" "$new" "$C_0"
	for i in "${!pick[@]}"; do
		c="${pick[$i]}"
		case "${CF_R_TYPE[$c]}" in
			A) if [ "${CF_R_PROX[$c]}" = "true" ]; then n_prox=$((n_prox + 1)); else n_dir=$((n_dir + 1)); fi ;;
			*) n_txt=$((n_txt + 1)) ;;
		esac
		shown=$((shown + 1))
		[ "$shown" -le 30 ] && printf '  %-4s %s\n' "${CF_R_TYPE[$c]}" "${CF_R_NAME[$c]}"
		log "cloudflare plan: ${CF_R_TYPE[$c]} ${CF_R_NAME[$c]} $old -> $new"
	done
	[ "$shown" -gt 30 ] && echo "  … и още $((shown - 30)) (пълният списък е в $LOG_FILE)"
	echo
	echo "  A записи през Cloudflare: $n_prox — сменят се веднага за всички посетители."
	echo "  A записи директно (сив облак — поща, FTP): $n_dir — важат след изтичане на TTL."
	echo "  TXT записи, в които адресът се споменава (SPF): $n_txt"
	if [ "${#left[@]}" -gt 0 ]; then
		echo "  Остават към $old (не са домейни от този сървър): ${left[*]:0:12}$([ "${#left[@]}" -gt 12 ] && echo " …")"
	fi
	if ! ask_yn "Да сменя ли тези $n записа в Cloudflare?" n; then
		echo "  Отказано — в Cloudflare нищо не е променено."
		log "cloudflare: смяната $old -> $new е отказана ($n записа)"
		return 0
	fi
	ufile="$STATE_DIR/cloudflare-$(date +%Y%m%d-%H%M%S).log"
	(
		umask 077
		: > "$ufile"
	) 2> /dev/null || {
		warn "Не мога да запиша $ufile — без него смяната няма да може да се върне. Нищо не е сменено."
		return 1
	}
	for i in "${!pick[@]}"; do
		c="${pick[$i]}"
		zi="${CF_R_ZONE[$c]}"
		body=$(jq -cn --arg c "${pnew[$i]}" '{content: $c}')
		if cf_api PATCH "/zones/${CF_ZONE_ID[$zi]}/dns_records/${CF_R_ID[$c]}" "$body"; then
			n_ok=$((n_ok + 1))
			printf '%s\n' "${CF_ZONE_ID[$zi]}$JSEP${CF_R_ID[$c]}$JSEP${CF_R_TYPE[$c]}$JSEP${CF_R_NAME[$c]}$JSEP${CF_R_C64[$c]}$JSEP$(printf '%s' "${pnew[$i]}" | base64 -w0)" >> "$ufile"
			log "cloudflare: сменен ${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}"
		else
			warn "${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then
				warn "Токенът няма право да променя DNS записи (Zone → DNS → Edit) — спирам дотук."
				CF_TOKEN=""
				CF_ASK="yes"
				break
			fi
		fi
	done
	[ -s "$ufile" ] || rm -f "$ufile"
	if [ "$n_ok" -eq "$n" ]; then
		ok "Сменени са $n_ok записа: $old → $new"
	else
		warn "Сменени са $n_ok от $n записа — виж съобщенията по-горе. Пусни пак: $SELF takeover"
	fi
	[ "$n_ok" -gt 0 ] && echo "  Връщане на тази смяна: $SELF cf-undo"
	return 0
}
# Връща последната смяна в Cloudflare. Запис, променен междувременно от друг, не се пипа.
cf_undo() {
	local f="" x zid rid type name o64 n64 old new cur n=0 n_ok=0 n_skip=0
	cf_need_tools || return 1
	for x in "$STATE_DIR"/cloudflare-*.log; do [ -f "$x" ] && f="$x"; done
	if [ -z "$f" ]; then
		echo "  Няма записана смяна в Cloudflare, която да се върне."
		return 0
	fi
	n=$(grep -c . "$f")
	echo "  Последната смяна е от файла ${f##*/}: $n записа."
	while IFS="$JSEP" read -r zid rid type name o64 n64; do
		printf '  %-4s %s\n' "$type" "$name"
	done < <(head -n 30 "$f")
	[ "$n" -gt 30 ] && echo "  … и още $((n - 30))"
	cf_token_get || return 1
	if ! ask_yn "Да върна ли тези $n записа към предишното им съдържание?" n; then
		echo "  Отказано — в Cloudflare нищо не е променено."
		return 0
	fi
	while IFS="$JSEP" read -r zid rid type name o64 n64; do
		[[ "$zid" =~ ^[a-f0-9]{32}$ ]] && [[ "$rid" =~ ^[a-f0-9]{32}$ ]] || continue
		old=$(printf '%s' "$o64" | base64 -d 2> /dev/null)
		new=$(printf '%s' "$n64" | base64 -d 2> /dev/null)
		if ! cf_api GET "/zones/$zid/dns_records/$rid" < /dev/null; then
			warn "$type $name: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then break; fi
			continue
		fi
		cur=$(jq -r '.result.content // empty' "$TMPD/cf.json")
		if [ "$cur" != "$new" ]; then
			n_skip=$((n_skip + 1))
			echo "  $type $name: променен е междувременно — не го пипам"
			continue
		fi
		if cf_api PATCH "/zones/$zid/dns_records/$rid" "$(jq -cn --arg c "$old" '{content: $c}')" < /dev/null; then
			n_ok=$((n_ok + 1))
			log "cloudflare: върнат $type $name"
		else
			warn "$type $name: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then break; fi
		fi
	done < "$f"
	if [ $((n_ok + n_skip)) -eq "$n" ]; then
		mv -f "$f" "$f.undone"
		ok "Върнати са $n_ok записа$([ "$n_skip" -gt 0 ] && printf ', %s пропуснати' "$n_skip")."
	else
		warn "Върнати са $n_ok от $n записа — файлът остава, пусни пак: $SELF cf-undo"
	fi
}

do_cf_undo() {
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	state_init
	tmp_dir
	cf_undo
}

#------------------------------ Превключване -----------------------------------
# Този сървър поема работата: спира копирането оттам, пуска cron задачите на клиентите
# и (след отделно потвърждение) насочва Cloudflare насам.
do_takeover() {
	local role f u t n=0 oldest=0 now old new x
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	config_check
	state_init
	[ -t 0 ] || die "Превключването се прави на ръка, от терминал — пита за потвърждение."
	role=$(role_get)
	[ "$role" != "none" ] || die "Този сървър не е настроен като резервен — няма какво да поема."
	lock_take
	local_facts
	pick_dst_ip || die "В Hestia на този сървър няма нито един IP адрес."
	now=$(date +%s)
	printf '%sПревключване: този сървър поема работата на %s%s\n' "$C_B" "$SRC_HOST" "$C_0"
	if [ "$role" = "active" ]; then
		echo "  Този сървър вече е работещ (от $(role_since)). Продължавам само с Cloudflare."
	else
		for f in "$STATE_DIR"/status/*.ok; do
			[ -f "$f" ] || continue
			n=$((n + 1))
			t=$(cat "$f")
			if [ "$oldest" -eq 0 ] || [ "$t" -lt "$oldest" ]; then oldest="$t"; fi
		done
		if [ "$n" -eq 0 ]; then
			warn "Тук още няма нито едно годно копие — сайтовете няма да работят на този сървър."
			ask_yn "Продължавам ли въпреки това?" n || exit 0
		else
			echo "  Копирани акаунти: $n; най-старото годно копие е $(ago $((now - oldest)))."
			for f in "$STATE_DIR"/status/*; do
				[ -f "$f" ] || continue
				[[ "$f" == *.ok || "$f" == *.new ]] && continue
				[ "$(sed -n 2p "$f")" = "fail" ] && echo "  ${C_Y}! ${f##*/}: последното копиране беше неуспешно — $(sed -n 3p "$f")${C_0}"
			done
		fi
		step "Проверявам дали $SRC_HOST отговаря"
		if ssh_open && rsh true 2> /dev/null < /dev/null; then
			echo "  $SRC_HOST отговаря. Ако го спираш планирано, първо спри сайтовете/записването там,"
			echo "  за да не се изгуби нищо, направено след последното копие."
			if ask_yn "Да направя ли едно последно копиране оттам сега?" y; then
				(do_sync) || warn "Последното копиране завърши с проблеми — виж по-горе."
			fi
		else
			echo "  $SRC_HOST не отговаря ($CONN_ERR) — продължавам с това, което вече е копирано."
		fi
		echo
		echo "  След потвърждение:"
		echo "   • копирането от $SRC_HOST спира, за да не презапише новите данни тук;"
		echo "   • cron задачите на клиентите се пускат на този сървър;"
		echo "   • после ще те питам отделно за Cloudflare."
		if ! ask_yn "Този сървър да поеме ли работата?" n; then
			echo "  Отказано — нищо не е променено."
			exit 0
		fi
		role_set active
		db_state_reset
		log "takeover: този сървър е работещ"
		if [ -e "$CRON_FILE" ]; then
			rm -f "$CRON_FILE" && ok "Графикът за копиране е спрян."
		fi
		n=0
		for f in "$STATE_DIR"/orig/*/cron.conf; do
			[ -f "$f" ] || continue
			u="${f%/cron.conf}"
			u="${u##*/}"
			[ -d "$HESTIA/data/users/$u" ] || continue
			cp -p "$f" "$HESTIA/data/users/$u/cron.conf" && hrun v-rebuild-cron-jobs "$u" && n=$((n + 1))
		done
		ok "Cron задачите на клиентите са пуснати ($n акаунта)."
		notify_panel "Този сървър пое работата на $SRC_HOST ($(date '+%F %H:%M'))."
	fi

	echo
	old="${CF_OLD_IP:-$SRC_PUBLIC_IP}"
	new="${CF_NEW_IP:-$L_DEF_IP}"
	echo "  Cloudflare: записите на домейните от този сървър, които сочат към досегашния, трябва да сочат насам."
	if ask_yn "Да прочета ли записите от Cloudflare сега? (трябва API токен; промяна ще има само след още едно потвърждение)" y; then
		while ! is_ipv4 "$old" || is_private_ip "$old"; do
			[ -n "$old" ] && echo "  '$old' не е публичен IPv4 адрес."
			ask_val "  Публичният адрес на досегашния работещ сървър" ""
			old="$REPLY"
		done
		while ! is_ipv4 "$new" || is_private_ip "$new"; do
			echo "  Адресът на този сървър според Hestia ('$new') не е публичен — Cloudflare не може да стигне до него."
			ask_val "  Публичният адрес на този сървър" ""
			new="$REPLY"
		done
		echo "  Стар адрес: $old → нов адрес: $new"
		for x in 1 2 3; do
			cf_switch "$old" "$new" && break
			[ "$CF_ASK" = "yes" ] || break
			ask_yn "Да опитам ли пак с друг токен?" y || break
		done
	else
		echo "  Пропуснато. По-късно: $SELF takeover (ще направи само частта за Cloudflare)."
	fi
	echo
	echo "  Какво следва:"
	echo "   • Провери, че сайтовете отварят и направо от този сървър, напр.:"
	echo "       curl -sk -o /dev/null -w '%{http_code}' --resolve ДОМЕЙН:443:$new https://ДОМЕЙН/"
	echo "   • Когато $SRC_HOST се върне, данните му ще са стари. НЕ връщай Cloudflare към него направо:"
	echo "     качи този скрипт там, пусни \"setup\" с адреса на този сървър и \"sync\" — така той става"
	echo "     резервен на този. Ако искаш после работата да се върне там: \"takeover\" на него."
}
# Обратно към резервен: следващото копиране ще презапише данните тук.
do_standby() {
	local f u
	config_load || die "Няма настройки ($CONF_FILE) — пусни: $SELF setup"
	state_init
	[ -t 0 ] || die "Това се прави на ръка, от терминал — пита за потвърждение."
	case "$(role_get)" in
		standby)
			echo "  Този сървър вече е резервен."
			return 0
			;;
		none) die "Този сървър не е настроен — пусни: $SELF setup" ;;
	esac
	lock_take
	echo "  Този сървър е работещ от $(role_since). Ако стане резервен, следващото копиране от"
	echo "  $SRC_HOST ще ЗАМЕНИ сайтовете, пощата и базите тук с тези оттам. Всичко, записано тук"
	echo "  след превключването и непренесено там, ще се изгуби."
	ask_yn "Сигурен ли си, че $SRC_HOST е работещият и този трябва пак да стане резервен?" n || {
		echo "  Отказано."
		return 0
	}
	role_set standby
	db_state_reset
	log "standby: този сървър пак е резервен"
	# cron задачите на клиентите спират веднага; настройките на акаунтите се прилагат
	# наново при следващото копиране, защото тук междувременно е работено
	for f in "$HESTIA"/data/users/*/cron.conf; do
		[ -f "$f" ] || continue
		u="${f%/cron.conf}"
		u="${u##*/}"
		[ -f "$STATE_DIR/digest/$u" ] || continue
		sed -i "s/ SUSPENDED='no'/ SUSPENDED='yes'/" "$f" && hrun v-rebuild-cron-jobs "$u"
	done
	rm -f "$STATE_DIR"/digest/* "$STATE_DIR"/failed/* "$STATE_DIR"/partial/*
	: > "$STATE_DIR/adopted.new"
	for f in "$STATE_DIR"/status/*.ok; do
		[ -f "$f" ] || continue
		u="${f##*/}"
		printf '%s\n' "${u%.ok}" >> "$STATE_DIR/adopted.new"
	done
	mv -f "$STATE_DIR/adopted.new" "$STATE_DIR/adopted"
	ok "Този сървър пак е резервен; cron задачите на клиентите тук са спрени."
	echo "  Следва: $SELF sync (ще приложи всичко наново), после $SELF timer 15"
}

#-------------------------------- Настройка ------------------------------------
do_setup() {
	local role fp line x n=0 both="" pub ans
	[ -t 0 ] || die "Настройката е с въпроси — пуска се от терминал."
	config_load
	state_init
	role=$(role_get)
	local_facts
	printf '%sНастройка на резервен сървър%s\n' "$C_B" "$C_0"
	echo "  ТОЗИ сървър ще стане копие на друг Hestia сървър — работещия. Акаунтите тук, които"
	echo "  ги има и там, ще бъдат презаписвани с данните оттам. На работещия нищо не се променя."
	if [ "$role" = "active" ]; then
		die "Този сървър в момента е работещ (поел е на $(role_since)). Ако наистина трябва да стане резервен, първо: $SELF standby"
	fi
	echo
	while :; do
		ask_val "  Адрес на работещия сървър (IP или име)" "$SRC_HOST"
		SRC_HOST="$REPLY"
		[[ "$SRC_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] && break
		echo "  Невалиден адрес."
	done
	while :; do
		ask_val "  SSH порт там" "$SRC_PORT"
		SRC_PORT="$REPLY"
		[[ "$SRC_PORT" =~ ^[0-9]{1,5}$ ]] && [ "$SRC_PORT" -ge 1 ] && [ "$SRC_PORT" -le 65535 ] && break
		echo "  Невалиден порт."
	done
	config_check

	# ключ само за тази цел
	if [ ! -f "$SRC_KEY" ]; then
		mkdir -p "$(dirname "$SRC_KEY")" && chmod 700 "$(dirname "$SRC_KEY")"
		ssh-keygen -q -t ed25519 -N '' -C "hestia-standby@$(hostname)" -f "$SRC_KEY" || die "Не можах да създам ключ $SRC_KEY"
		ok "Създаден е SSH ключ само за това копиране: $SRC_KEY"
	fi
	[ -f "$SRC_KEY.pub" ] || ssh-keygen -y -f "$SRC_KEY" > "$SRC_KEY.pub" || die "Не мога да прочета ключа $SRC_KEY"

	# отпечатък на другия сървър — потвърждава се веднъж
	tmp_dir
	if ! ssh-keygen -F "$([ "$SRC_PORT" = 22 ] && echo "$SRC_HOST" || echo "[$SRC_HOST]:$SRC_PORT")" -f "$STATE_DIR/known_hosts" > /dev/null 2>&1; then
		step "Взимам отпечатъка на $SRC_HOST"
		ssh-keyscan -T 10 -p "$SRC_PORT" -t ed25519,ecdsa,rsa "$SRC_HOST" > "$TMPD/scan" 2> /dev/null
		[ -s "$TMPD/scan" ] || die "Няма отговор от $SRC_HOST на порт $SRC_PORT — провери адреса, порта и защитната стена."
		ssh-keygen -lf "$TMPD/scan" | sed 's/^/    /'
		echo "  Сравни го с това, което показва на работещия сървър командата:"
		echo "    for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf \$f; done"
		ask_yn "  Това ли е сървърът?" n || die "Отказано — нищо не е записано."
		cat "$TMPD/scan" >> "$STATE_DIR/known_hosts"
		chmod 600 "$STATE_DIR/known_hosts"
	fi

	# вход с ключа
	while ! ssh_open; do
		echo
		if [[ "$CONN_ERR" == *"verification failed"* ]] || [[ "$CONN_ERR" == *"IDENTIFICATION HAS CHANGED"* ]]; then
			echo "  Отпечатъкът на $SRC_HOST вече не е този, който е запомнен в $STATE_DIR/known_hosts."
			echo "  Ако сървърът е преинсталиран, изтрий стария запис и пусни настройката пак:"
			echo "    ssh-keygen -R '$([ "$SRC_PORT" = 22 ] && echo "$SRC_HOST" || echo "[$SRC_HOST]:$SRC_PORT")' -f $STATE_DIR/known_hosts"
			die "Не продължавам с непознат сървър."
		fi
		echo "  Ключът още не е допуснат на $SRC_HOST ($CONN_ERR)."
		echo "  На работещия сървър добави този ред в /root/.ssh/authorized_keys:"
		echo
		echo "    $(cat "$SRC_KEY.pub")"
		echo
		echo "  1) Добавих го на ръка — провери пак"
		echo "  2) Добави го вместо мен (SSH ще поиска паролата на root за $SRC_HOST; пише се в неговия въпрос и не се пази)"
		echo "  3) Отказ"
		read -r -p "  Избор [1]: " ans || exit 1
		case "${ans:-1}" in
			2)
				ssh -p "$SRC_PORT" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
					-o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$STATE_DIR/known_hosts" -o GlobalKnownHostsFile=/dev/null \
					"$SRC_USER@$SRC_HOST" 'umask 077; mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys' < "$SRC_KEY.pub" \
					|| echo "  Не стана (може входът с парола за root да е забранен там) — добави реда на ръка."
				;;
			3) die "Отказано — настройките не са записани." ;;
		esac
	done
	ok "Връзката с $SRC_HOST работи."
	x=$(rsh true 2>&1 < /dev/null)
	[ -z "$x" ] || warn "При вход root на $SRC_HOST извежда текст (от .bashrc или подобен): '${x:0:60}'. Това чупи rsync и дъмповете — махни го за неинтерактивни сесии."
	remote_facts || die "Не мога да прочета Hestia на $SRC_HOST: $CONN_ERR"
	[ "$R_SAME" = "no" ] || die "Адресът $SRC_HOST води към същия този сървър. Скриптът се пуска на резервния и му се дава адресът на другия, работещия сървър."
	systems_match || die "Двата сървъра са с различен уеб сървър, настройките на сайтовете не могат да се пренесат:$SYS_DIFF"
	[ "$R_RSYNC" = "yes" ] || die "На работещия сървър няма rsync — сложи го там (apt install rsync) и пусни пак."
	[ -n "$R_DUMP" ] || warn "На работещия сървър не намирам mysqldump/mariadb-dump — базите няма да се копират."
	[ "${L_CONF[VERSION]:-}" = "${R_CONF[VERSION]:-}" ] || warn "Различни версии на Hestia: там ${R_CONF[VERSION]:-?}, тук ${L_CONF[VERSION]:-?} — по-добре да са еднакви."
	for x in MAIL_SYSTEM DNS_SYSTEM DB_SYSTEM; do
		[ "${L_CONF[$x]:-}" = "${R_CONF[$x]:-}" ] || warn "$x се различава: там '${R_CONF[$x]:-няма}', тук '${L_CONF[$x]:-няма}'."
	done
	if [ -n "$R_SEEN" ]; then
		echo "  За по-голяма сигурност ограничи ключа на работещия сървър само до този адрес —"
		echo "  сложи пред реда му в authorized_keys:  from=\"$R_SEEN\""
	fi

	# адресите
	pub=""
	for x in "${!R_IPNAT[@]}"; do
		line="${R_IPNAT[$x]:-$x}"
		if ! is_private_ip "$line"; then pub="$line"; fi
	done
	[ -n "$SRC_PUBLIC_IP" ] && pub="$SRC_PUBLIC_IP"
	is_ipv4 "$SRC_HOST" && ! is_private_ip "$SRC_HOST" && [ -z "$SRC_PUBLIC_IP" ] && pub="$SRC_HOST"
	while :; do
		ask_val "  Публичният адрес на работещия сървър (към него сочи Cloudflare)" "$pub"
		is_ipv4 "$REPLY" && break
		echo "  Очаквам IPv4 адрес."
	done
	SRC_PUBLIC_IP="$REPLY"
	pick_dst_ip || die "В Hestia на този сървър няма нито един IP адрес (v-list-sys-ips)."
	if [ "${#L_IPNAT[@]}" -gt 1 ]; then
		echo "  Адреси на този сървър: $(for x in "${!L_IPNAT[@]}"; do printf '%s ' "${L_IPNAT[$x]:-$x}"; done)"
		while :; do
			ask_val "  На кой адрес да се закачат сайтовете тук" "$L_DEF_IP"
			local_ip_valid "$REPLY" && break
			echo "  Този адрес го няма в Hestia на този сървър."
		done
		DST_IP="$REPLY"
	else
		DST_IP="$L_DEF_IP"
	fi

	# акаунтите
	ARGS_USERS=()
	users_to_sync
	for x in ${SYNC_USERS[@]+"${SYNC_USERS[@]}"}; do
		n=$((n + 1))
		[ -f "$HESTIA/data/users/$x/user.conf" ] && [ ! -f "$STATE_DIR/digest/$x" ] && both+=" $x"
	done
	echo
	echo "  Акаунти за копиране: $n (без административния ${R_CONF[ROOT_USER]:-admin})."
	if [ -n "$both" ]; then
		echo "  ${C_Y}Тези акаунти вече ги има и тук:${C_0}$both"
		echo "  При копирането сайтовете, пощата и базите им ТУК ще бъдат заменени с тези от $SRC_HOST."
		if ask_yn "  Съгласен ли си да се презаписват?" n; then
			for x in ${both# }; do grep -qxF -- "$x" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$x" >> "$STATE_DIR/adopted"; done
		else
			echo "  Добре — те ще се пропускат, докато не разрешиш: $SELF sync --adopt АКАУНТ"
		fi
	fi

	config_save || die "Не мога да запиша $CONF_FILE"
	if [ "$role" != "standby" ]; then
		role_set standby
		db_state_reset
	fi
	ok "Настройките са записани в $CONF_FILE; този сървър е резервен на $SRC_HOST."
	echo
	echo "  Следва:"
	echo "   1. $SELF sync --dry-run     — да видиш какво ще се промени"
	echo "   2. $SELF sync               — първото копиране (може да е дълго)"
	echo "   3. $SELF timer 15           — после по график"
	echo "  Преди първото копиране сложи тук същите PHP версии като на работещия сървър (v-add-web-php ВЕРСИЯ)."
	echo "  Кои липсват, показва \"sync --dry-run\"; липсващите уеб шаблони се взимат сами."
	if [[ "${L_CONF[BACKUP_SYSTEM]:-}" =~ (sftp|ftp|b2|rclone) ]]; then
		echo
		warn "Hestia тук качва нощните бекъпи извън сървъра (${L_CONF[BACKUP_SYSTEM]}). Ако хранилището е същото като на работещия сървър, архивите на двата ще се смесват и ще се изместват взаимно — дай на този сървър отделна папка или му спри бекъпите, докато е резервен."
	fi
}

#---------------------------------- Меню ---------------------------------------
do_menu() {
	local a m
	while :; do
		config_load > /dev/null 2>&1
		echo
		printf '%shestia-standby%s — роля: %s' "$C_B" "$C_0" "$(role_get | sed 's/standby/резервен/; s/active/РАБОТЕЩ/; s/none/не е настроен/')"
		[ -n "$SRC_HOST" ] && printf ', другият сървър: %s' "$SRC_HOST"
		echo
		echo "  1) Настройка"
		echo "  2) Провери какво би се променило (без промени)"
		echo "  3) Копирай сега"
		echo "  4) Състояние"
		echo "  5) График"
		echo "  6) Този сървър поема работата (превключване)"
		echo "  7) Върни последната смяна в Cloudflare"
		echo "  8) Този сървър пак става резервен"
		echo "  9) Изход"
		read -r -p "Избор: " a || exit 0
		case "$a" in
			1) sub do_setup ;;
			2) DRY="yes" sub do_sync ;;
			3) DRY="no" sub do_sync ;;
			4) sub do_status ;;
			5)
				read -r -p "  На колко минути (5, 10, 15, 20, 30, 60…) или off: " m || exit 0
				[ -n "$m" ] && sub do_timer "$m"
				;;
			6) sub do_takeover ;;
			7) sub do_cf_undo ;;
			8) sub do_standby ;;
			9 | q | Q) exit 0 ;;
		esac
	done
}

#---------------------------------- Старт --------------------------------------
main() {
	local cmd="" a
	while [ $# -gt 0 ]; do
		a="$1"
		shift
		case "$a" in
			-h | --help)
				usage
				exit 0
				;;
			-n | --dry-run) DRY="yes" ;;
			-q | --quiet) QUIET="yes" ;;
			--no-files) DO_FILES="no" ;;
			--no-db) DO_DB="no" ;;
			--force) FORCE="yes" ;;
			--allow-deletes) ALLOW_DELETES="yes" ;;
			--adopt) ADOPT="yes" ;;
			--cf-token-file)
				CF_TOKEN_FILE="${1:-}"
				shift || die "--cf-token-file иска път до файл."
				;;
			--cf-old-ip)
				CF_OLD_IP="${1:-}"
				shift || die "--cf-old-ip иска адрес."
				;;
			--cf-new-ip)
				CF_NEW_IP="${1:-}"
				shift || die "--cf-new-ip иска адрес."
				;;
			--cf-token | --cf-token=*)
				die "Токенът не се подава на командния ред — вижда се в списъка с процесите и остава в историята. Ползвай --cf-token-file ФАЙЛ, променливата CF_API_TOKEN или го въведи, когато скриптът попита."
				;;
			-*) die "Непозната опция: $a (виж $SELF --help)" ;;
			*)
				if [ -z "$cmd" ]; then
					cmd="$a"
				elif [ "$cmd" = "sync" ]; then
					[[ "$a" =~ $RE_USER ]] || die "Невалидно име на акаунт: '$a'"
					ARGS_USERS+=("$a")
				elif [ "$cmd" = "timer" ] && [ -z "${TIMER_ARG:-}" ]; then
					TIMER_ARG="$a"
				else
					die "Излишен аргумент: $a (виж $SELF --help)"
				fi
				;;
		esac
	done
	if [ -n "$CF_OLD_IP" ] && ! is_ipv4 "$CF_OLD_IP"; then die "Невалиден адрес за --cf-old-ip: '$CF_OLD_IP'"; fi
	if [ -n "$CF_NEW_IP" ] && ! is_ipv4 "$CF_NEW_IP"; then die "Невалиден адрес за --cf-new-ip: '$CF_NEW_IP'"; fi
	preflight
	case "$cmd" in
		"") do_menu ;;
		setup) do_setup ;;
		sync) do_sync ;;
		status) do_status ;;
		timer) do_timer "${TIMER_ARG:-}" ;;
		takeover) do_takeover ;;
		cf-undo) do_cf_undo ;;
		standby) do_standby ;;
		*) die "Непозната команда: $cmd (виж $SELF --help)" ;;
	esac
}
TIMER_ARG=""
main "$@"
