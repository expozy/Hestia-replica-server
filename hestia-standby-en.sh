#!/usr/bin/env bash
#===============================================================================
# hestia-standby-en.sh - makes this server a replica (standby copy) of another Hestia server
# #replica #replica hestia panel
# Version 1.1 (2026-12-28)
#
# Run it as root on the STANDBY server. It pulls from the live server over SSH:
# the accounts and their Hestia settings, the site files, the mail and the databases.
# Nothing is changed on the live server - it is only read from.
#
# Usage:
#   ./hestia-standby-en.sh                  menu
#   ./hestia-standby-en.sh setup            setup: the other server, SSH key, checks
#   ./hestia-standby-en.sh sync [account...] one run (all accounts, or only the ones listed)
#   ./hestia-standby-en.sh status           when the last copy was made and what is wrong
#   ./hestia-standby-en.sh timer MIN|off    run on a schedule every MIN minutes (from 1) / stop the schedule
#   ./hestia-standby-en.sh takeover [account...]  this server takes over the work: all of it or only the listed accounts
#   ./hestia-standby-en.sh auto on|off|test     automatic takeover: turn on / turn off / check without changes
#   ./hestia-standby-en.sh auto pause MIN       pause automatic takeover (before a planned restart; 0 = end the pause)
#   ./hestia-standby-en.sh unfreeze         resumes copying that was stopped because a page changed
#   ./hestia-standby-en.sh attack on|off    Under Attack in Cloudflare for the zones of the live server: turn on / put back
#   ./hestia-standby-en.sh cf-undo          reverts the last change made in Cloudflare
#   ./hestia-standby-en.sh standby [account...]   back to being a copy: the whole server or only the listed accounts
#   (promote and demote are the same as takeover and standby)
#
# Options for sync:
#   -n, --dry-run          only shows what would change
#       --no-files         skip the files and the mail
#       --no-db            skip the databases
#       --force            apply the settings and import the databases even if nothing changed
#       --allow-deletes    allow many domains/databases to be deleted at once
#       --adopt            allow overwriting accounts that already exist here
#   -q, --quiet            print only the problems (for scheduled runs)
# Options for takeover / cf-undo:
#       --cf-token-file FILE   file holding the Cloudflare API token (chmod 600)
#       --cf-old-ip ADDRESS    address of the server that was live until now
#       --cf-new-ip ADDRESS    address of this server
#   -h, --help             this help
#
# The settings are kept in /etc/hestia-standby.conf (written by "setup"; it can be
# edited by hand). There are NO passwords or tokens in it.
#
# Automatic takeover is off until you run "auto on". Then this server checks the
# live one every minute and takes over BY ITSELF, without asking (it also changes the
# records in Cloudflare), if the live server answers neither on its SSH port nor on its
# web ports and Cloudflare also reports that it cannot reach its sites. For this the
# Cloudflare token has to be kept in a file on this server, readable by root only.
# Optionally it also takes over when the sites return an error or a page has been changed - but only if
# the same site works on this server. With a live but overloaded server (DDoS) it does not take over; optionally
# it then turns on Under Attack mode in Cloudflare.
#
# This is a copy made at intervals, not real-time replication: whatever was written on the live
# server after the last copy is not here when it fails. "status" shows how far behind this server is.
#
# Coming back after an outage: run the same script on the other server - "setup" there
# makes it a standby of this one, and "takeover" there moves the work back.
#===============================================================================

set -uo pipefail
# cron runs with a short PATH, while nginx, useradd and the like live in sbin
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

#------------------------------ Settings ---------------------------------------
CONF_FILE="${CONF_FILE:-/etc/hestia-standby.conf}"
STATE_DIR="${STATE_DIR:-/var/lib/hestia-standby}"
LOG_FILE="${LOG_FILE:-/var/log/hestia-standby.log}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/hestia-standby}"
WATCH_CRON="${WATCH_CRON:-/etc/cron.d/hestia-standby-watch}"

# What "setup" writes to the settings file. A value given as an environment
# variable takes precedence over the file.
CONF_KEYS="SRC_HOST SRC_PORT SRC_USER SRC_KEY SRC_PUBLIC_IP DST_IP EXCLUDE_USERS ONLY_USERS SYNC_MAIL EXTRA_EXCLUDES MAX_DELETE MAX_OBJ_DELETE BWLIMIT DB_MIN_INTERVAL DB_QUICK_CHECK DB_FORCE_HOURS KEEP_DUMPS DST_PUBLIC_IP CF_TOKEN_FILE AUTO_TAKEOVER AUTO_AFTER_MIN AUTO_MAX_AGE_MIN AUTO_PROBES AUTO_WEB_PORTS AUTO_USERS AUTO_ON_ERROR AUTO_ON_CHANGE AUTO_UAM NOTIFY_EMAIL NOTIFY_CMD"
declare -A ENVSET=()
for _k in $CONF_KEYS; do
	if [ -n "${!_k+x}" ]; then ENVSET[$_k]="${!_k}"; fi
done
unset _k
# automatic takeover is turned on only by the settings file ("auto on"), never by the environment
unset 'ENVSET[AUTO_TAKEOVER]'
SRC_HOST=""                 # address of the live server
SRC_PORT="22"               # SSH port there
SRC_USER="root"             # user there (must be root)
SRC_KEY="/root/.ssh/hestia-standby_ed25519"   # the key this server logs in there with
SRC_PUBLIC_IP=""            # public address of the live server (for Cloudflare)
DST_IP=""                   # address of this server that the sites are bound to
EXCLUDE_USERS=""            # accounts that are not copied (admin is never copied)
ONLY_USERS=""               # if not empty - only these accounts are copied
SYNC_MAIL="yes"             # whether to copy the mailboxes
EXTRA_EXCLUDES=""           # more paths relative to /home/ACCOUNT to skip (space separated)
MAX_DELETE="20000"          # most files deleted per account in one run
MAX_OBJ_DELETE="3"          # most domains/databases deleted per account without --allow-deletes
BWLIMIT="0"                 # rsync speed limit in KB/s (0 = none)
DB_MIN_INTERVAL="0"         # databases are checked at most once in this many minutes (0 = every run)
DB_QUICK_CHECK="yes"        # skip the dump of databases not written to since the last time
DB_FORCE_HOURS="24"         # full dump at least once in this many hours, even if it looks unchanged
KEEP_DUMPS="yes"            # keep the last dump of every database on this server too
DST_PUBLIC_IP=""            # public address of this server (for Cloudflare; empty = the address from Hestia)
AUTO_TAKEOVER="no"          # automatic takeover; only "auto on" turns it on
AUTO_AFTER_MIN="3"          # after how many minutes without an answer this server takes over by itself (from 2)
AUTO_USERS=""               # only these accounts are taken over automatically (empty = the whole server)
AUTO_ON_ERROR="no"          # also take over when the server is alive but the sites return an error (5xx)
AUTO_ON_CHANGE="no"         # also take over when a page has been changed (copying stops in any case)
AUTO_UAM="no"               # with a live but overloaded server (DDoS) turn on Under Attack in Cloudflare by itself
AUTO_MAX_AGE_MIN="180"      # no automatic takeover if the last full copy is older than this many minutes
AUTO_PROBES=""              # sites used to ask Cloudflare whether it reaches the live server
AUTO_WEB_PORTS="80 443"     # web ports of the live server that are checked directly
NOTIFY_EMAIL=""             # e-mail address for the automatic takeover notices
NOTIFY_CMD=""               # your own command for notices: $1 is the title, $2 the text

# For tests and non-standard installs (as environment variables only)
HESTIA="${HESTIA:-/usr/local/hestia}"
HOME_ROOT="${HOME_ROOT:-/home}"
R_HESTIA="${R_HESTIA:-/usr/local/hestia}"
R_HOME="${R_HOME:-/home}"
PHP_ETC="${PHP_ETC:-/etc/php}"
L_MYSQL="${L_MYSQL:-}"
R_MYSQL="${R_MYSQL:-}"
R_MYSQLDUMP="${R_MYSQLDUMP:-}"
WEB_TEST_CMD="${WEB_TEST_CMD:-}"
# Cloudflare: the token is asked for when needed; it can also come from the CF_API_TOKEN
# variable or from a file (--cf-token-file). NO token goes into the script or the settings file.
# Only for automatic takeover the token is kept in a separate file readable by root only;
# the settings file holds the path to it (CF_TOKEN_FILE).
CF_API="${CF_API:-https://api.cloudflare.com/client/v4}"
CF_TOKEN_FILE="${CF_TOKEN_FILE:-}"
CF_OLD_IP="${CF_OLD_IP:-}"
CF_NEW_IP="${CF_NEW_IP:-}"
CF_TOKEN_ENV="${CF_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
unset CF_API_TOKEN CLOUDFLARE_API_TOKEN      # so programs started from here do not inherit it
AUTO_PROBE_BASE="${AUTO_PROBE_BASE:-}"       # for tests only: used instead of https://SITE
AUTO_RETRY_SLEEP="${AUTO_RETRY_SLEEP:-15}"
AUTO_RECHECK_SEC="${AUTO_RECHECK_SEC:-15}"   # after waiting this many seconds the server is checked again before a takeover
AUTO_LOCAL_BASE="${AUTO_LOCAL_BASE:-}"       # for tests only: used instead of the addresses of this server
R_LOADCMD="${R_LOADCMD:-}"                   # for tests only: used instead of reading the load over SSH
# A live server counts as overloaded (and is not taken over automatically) at a load above this many times
# the number of cores, or at this many open connections to its web ports
AUTO_LOAD_FACTOR="${AUTO_LOAD_FACTOR:-3}"
AUTO_MAX_CONNS="${AUTO_MAX_CONNS:-2000}"
#-------------------------------------------------------------------------------

RE_USER='^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'
RE_DB='^[A-Za-z0-9_.-]{1,64}$'
RE_TPL='^[A-Za-z0-9._-]+$'
RE_PROBE='^[A-Za-z0-9][A-Za-z0-9.-]*(/[A-Za-z0-9._~/-]*)?$'
RE_PROBES='^[A-Za-z0-9._~/ -]*$'
RE_PORTS='^[0-9 ]*$'
RE_EMAIL='^[^[:space:]<>,;]+@[^[:space:]<>,;]+$'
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
AUTO_MODE="no" AUTO_CONFIRMED="no" CF_UFILE="" CF_N_OK=0 CF_N_ALL=0 CRONS_RESUMED=0
H_SSH="no" H_WEB="no" H_CF="" H_BAD="" H_CHG="" H_VERDICT="unknown" PRE_REASON=""
OVL_STATE="" OVL_LOAD="" OVL_CORES="" OVL_CONNS="" UAM_N=0 UAM_SKIP=0 UAM_NAMES="" UAM_ERR="" PRE_OK=0 PRE_ALL=0
declare -a UAM_Z=()
WS_FIRST=0 WS_LAST=0 WS_DOWNS=0 WS_KIND="" WS_NOTED=""
SELF=$(readlink -f "$0" 2> /dev/null || echo "$0")
declare -a PROBLEMS=() ARGS_USERS=() U_NOTES=() R_USERS=() SSH_OPTS=() SSH_BASE=()
declare -A L_CONF=() R_CONF=() L_IPNAT=() R_IPNAT=() CF_LOCAL=() CF_LMAIL=()
declare -a CF_ZONE_ID=() CF_ZONE_NAME=() CF_R_ZONE=() CF_R_ID=() CF_R_TYPE=() CF_R_NAME=() CF_R_C64=() CF_R_PROX=()
declare -a CFP_PICK=() CFP_NEW=() CFP_LEFT=() CF_USERS=() PICKED=() TAKEN_SKIPPED=()
SCOPE="all"
U_RESULT="ok"
DUMP_EXTRA="" R_SAME="no" R_DATADIR=""
L_DEF_IP="" R_DUMP="" R_SQL="" R_SQLVER="" R_RSYNC="no" R_SEEN="" L_SQL="" RSH_E="" ROOT_USER="admin" QC_OK="no" QC_PREFIX=""

if [ -t 1 ]; then
	C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_0=$'\e[0m'
else
	C_R="" C_G="" C_Y="" C_B="" C_0=""
fi

#------------------------------- Helpers ---------------------------------------
log() {
	{ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"; } 2> /dev/null
	return 0
}
info() {
	[ "$QUIET" = "yes" ] || printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"
	log "$*"
}
step() {
	[ "$QUIET" = "yes" ] || printf '  %s->%s %s\n' "$C_B" "$C_0" "$*"
	log "  $*"
}
ok() {
	[ "$QUIET" = "yes" ] || printf '  %sOK%s %s\n' "$C_G" "$C_0" "$*"
	log "OK: $*"
}
note() {
	[ "$QUIET" = "yes" ] || printf '    %s\n' "$*"
	log "    $*"
}
# On scheduled runs the problems are collected and printed at the end - and only
# if they differ from those of the previous run, so the same mail does not keep coming.
warn() {
	log "WARN: $*"
	if [ "$QUIET" = "yes" ]; then
		PROBLEMS+=("$*")
	else
		printf '%s!  %s%s\n' "$C_Y" "$*" "$C_0" >&2
	fi
}
err() {
	printf '%sERROR: %s%s\n' "$C_R" "$*" "$C_0" >&2
	log "ERROR: $*"
}
die() {
	err "$*"
	exit 1
}
# like die, but on scheduled runs it goes through the same "only if new" filter
fatal() {
	[ "$QUIET" = "yes" ] || die "$@"
	log "ERROR: $*"
	PROBLEMS+=("$*")
	problems_flush
	exit 1
}
usage() { sed -n '2,/^#====/{/^#====/d; s/^# \{0,2\}//; p}' "$0"; }

# ask_yn "question" y|n  -> 0 = yes, 1 = no
ask_yn() {
	local q="$1" def="${2:-n}" ans hint="[y/N]"
	[ "$def" = y ] && hint="[Y/n]"
	while true; do
		read -r -p "$q $hint " ans || exit 1
		case "${ans:-$def}" in
			y | Y | yes | YES) return 0 ;;
			n | N | no | NO) return 1 ;;
		esac
	done
}
ask_val() { # ask_val "question" "default" -> the answer is in REPLY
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
ago() { # seconds -> "5 min ago"
	local s="$1"
	[ "$s" -ge 0 ] || s=0
	if [ "$s" -lt 90 ]; then
		printf '%s sec ago' "$s"
	elif [ "$s" -lt 5400 ]; then
		printf '%s min ago' "$((s / 60))"
	elif [ "$s" -lt 172800 ]; then
		printf '%s h ago' "$((s / 3600))"
	else
		printf '%s days ago' "$((s / 86400))"
	fi
}
# A number from a file; 0 if the file is missing, empty or damaged (e.g. after a full disk) - otherwise
# the arithmetic on an empty value would abort the whole run.
file_num() {
	local v=""
	[ -r "$1" ] && IFS= read -r v < "$1"
	[[ "$v" =~ ^[0-9]{1,15}$ ]] || v=0
	printf '%s' "$((10#$v))"
}
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
# pads text to a given width, counting characters rather than bytes,
# whatever the locale of the environment is
pad() {
	local n
	n=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c)
	printf '%s%*s' "$1" "$(($2 > n ? $2 - n : 1))" ''
}
# A domain name in the form DNS and the mail folders keep it in (punycode), lower case.
# A name with Latin letters only comes out unchanged.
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
# the values of the first key on every line: objs web.conf DOMAIN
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
in_list() { # in_list word "space separated list"
	local x
	local -a xs=()
	IFS=' ' read -ra xs <<< "$2"
	for x in ${xs[@]+"${xs[@]}"}; do [ "$x" = "$1" ] && return 0; done
	return 1
}
tmp_dir() {
	[ -n "$TMPD" ] && [ -d "$TMPD" ] && return 0
	TMPD=$(mktemp -d /tmp/hsb.XXXXXX) || die "Cannot create a temporary directory in /tmp."
	chmod 700 "$TMPD"
}
cleanup() {
	if [ "$MASTER_UP" = "yes" ]; then
		ssh "${SSH_OPTS[@]}" -O exit "$SRC_USER@$SRC_HOST" > /dev/null 2>&1
		# if the shared connection has not exited by itself, it is stopped by its own unique path
		[ -n "$TMPD" ] && pkill -f -- "ControlPath=$TMPD/ctl " > /dev/null 2>&1
		MASTER_UP="no"
	fi
	[ -n "$TMPD" ] && [ -d "$TMPD" ] && rm -rf "$TMPD"
	return 0
}
trap cleanup EXIT
trap 'echo; err "Interrupted."; exit 130' INT TERM
# Runs a menu action in a separate shell that closes its own connection and cleans up after itself.
sub() { (
	trap cleanup EXIT
	trap 'echo; exit 130' INT TERM
	"$@"
); }

#------------------------------ Settings: file ---------------------------------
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
	# "08" is not a number to bash arithmetic - leading zeros are removed
	for k in MAX_DELETE MAX_OBJ_DELETE BWLIMIT DB_MIN_INTERVAL DB_FORCE_HOURS AUTO_AFTER_MIN AUTO_MAX_AGE_MIN; do
		if [[ "${!k}" =~ ^[0-9]{1,9}$ ]]; then printf -v "$k" '%s' "$((10#${!k}))"; fi
	done
	[ -r "$CONF_FILE" ]
}
config_check() {
	local k
	[ -n "$SRC_HOST" ] || die "The address of the live server is not set - run: $SELF setup"
	[[ "$SRC_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "Invalid address of the live server: '$SRC_HOST'"
	[[ "$SRC_PORT" =~ ^[0-9]{1,5}$ ]] && [ "$SRC_PORT" -ge 1 ] && [ "$SRC_PORT" -le 65535 ] || die "Invalid SSH port: '$SRC_PORT'"
	[[ "$SRC_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid user: '$SRC_USER'"
	[[ "$SRC_KEY" =~ ^/[^[:space:]]+$ ]] || die "The path to the SSH key must be absolute and without spaces: '$SRC_KEY'"
	[[ "$STATE_DIR" =~ ^/[^[:space:]]+$ ]] || die "STATE_DIR must be an absolute path without spaces: '$STATE_DIR'"
	for k in MAX_DELETE MAX_OBJ_DELETE BWLIMIT DB_MIN_INTERVAL DB_FORCE_HOURS AUTO_AFTER_MIN AUTO_MAX_AGE_MIN; do
		[[ "${!k}" =~ ^[0-9]{1,9}$ ]] || die "The setting $k must be a number, but it is '${!k}' ($CONF_FILE)"
	done
	for k in SYNC_MAIL DB_QUICK_CHECK KEEP_DUMPS AUTO_TAKEOVER AUTO_ON_ERROR AUTO_ON_CHANGE AUTO_UAM; do
		[[ "${!k}" =~ ^(yes|no)$ ]] || die "The setting $k must be yes or no, but it is '${!k}' ($CONF_FILE)"
	done
	if [ -n "$DST_IP" ] && ! is_ipv4 "$DST_IP"; then die "Invalid address in DST_IP: '$DST_IP'"; fi
	if [ -n "$DST_PUBLIC_IP" ] && ! is_ipv4 "$DST_PUBLIC_IP"; then die "Invalid address in DST_PUBLIC_IP: '$DST_PUBLIC_IP'"; fi
	[ "$((10#$AUTO_AFTER_MIN))" -ge 1 ] || die "The setting AUTO_AFTER_MIN must be at least 1 ($CONF_FILE)"
	[[ "$AUTO_WEB_PORTS" =~ $RE_PORTS ]] || die "The setting AUTO_WEB_PORTS must be a space-separated list of ports, but it is '$AUTO_WEB_PORTS' ($CONF_FILE)"
	[[ "$AUTO_PROBES" =~ $RE_PROBES ]] || die "The setting AUTO_PROBES contains a character that is not allowed: '$AUTO_PROBES' ($CONF_FILE)"
	if [ -n "$NOTIFY_EMAIL" ] && ! [[ "$NOTIFY_EMAIL" =~ $RE_EMAIL ]]; then die "Invalid address in NOTIFY_EMAIL: '$NOTIFY_EMAIL'"; fi
	if [ -n "$CF_TOKEN_FILE" ] && ! [[ "$CF_TOKEN_FILE" =~ ^/[^[:space:]]+$ ]]; then die "CF_TOKEN_FILE must be a full path without spaces: '$CF_TOKEN_FILE'"; fi
	for k in $AUTO_USERS; do
		[[ "$k" =~ $RE_USER ]] || die "Invalid account name in AUTO_USERS: '$k' ($CONF_FILE)"
	done
	return 0
}
config_save() {
	local tmp="$CONF_FILE.new"
	{
		echo "# Settings of hestia-standby.sh - this server is a standby copy of SRC_HOST."
		echo "# Written by \"$SELF setup\"; they can be edited by hand. Comments go on a line of their own."
		echo "# There are no passwords or tokens here, and there must not be any."
		echo
		echo "# The live server that is copied from, and the key used to log in there"
		echo "SRC_HOST=\"$SRC_HOST\""
		echo "SRC_PORT=\"$SRC_PORT\""
		echo "SRC_USER=\"$SRC_USER\""
		echo "SRC_KEY=\"$SRC_KEY\""
		echo "# Its public address - this is what \"takeover\" replaces in Cloudflare"
		echo "SRC_PUBLIC_IP=\"$SRC_PUBLIC_IP\""
		echo "# Address of this server that the sites are bound to (empty = the first one in Hestia)"
		echo "DST_IP=\"$DST_IP\""
		echo
		echo "# Accounts that are not copied (space separated). The admin account is never copied."
		echo "EXCLUDE_USERS=\"$EXCLUDE_USERS\""
		echo "# If not empty - only these accounts are copied"
		echo "ONLY_USERS=\"$ONLY_USERS\""
		echo "# Mailboxes: yes or no"
		echo "SYNC_MAIL=\"$SYNC_MAIL\""
		echo "# More folders relative to /home/ACCOUNT to skip (space separated), e.g. /web/*/public_html/cache/"
		echo "EXTRA_EXCLUDES=\"$EXTRA_EXCLUDES\""
		echo
		echo "# Safeguards: most files deleted per account in one run (the rest go on the next run)"
		echo "MAX_DELETE=\"$MAX_DELETE\""
		echo "# ...and most domains/databases deleted per account without an explicit --allow-deletes"
		echo "MAX_OBJ_DELETE=\"$MAX_OBJ_DELETE\""
		echo "# Copy speed limit in KB/s (0 = none)"
		echo "BWLIMIT=\"$BWLIMIT\""
		echo
		echo "# Databases: at most once in how many minutes (0 = on every run)"
		echo "DB_MIN_INTERVAL=\"$DB_MIN_INTERVAL\""
		echo "# Do not download a dump of a database that was not written to since the last time: yes or no"
		echo "DB_QUICK_CHECK=\"$DB_QUICK_CHECK\""
		echo "# Full dump at least once in this many hours"
		echo "DB_FORCE_HOURS=\"$DB_FORCE_HOURS\""
		echo "# Whether to keep the last dump of every database in $STATE_DIR/db: yes or no"
		echo "KEEP_DUMPS=\"$KEEP_DUMPS\""
		echo
		echo "# Public address of this server - Cloudflare points to it after a takeover (empty = the address from Hestia)"
		echo "DST_PUBLIC_IP=\"$DST_PUBLIC_IP\""
		echo "# File with the Cloudflare API token (root only, chmod 600). The token itself is NOT written here."
		echo "CF_TOKEN_FILE=\"$CF_TOKEN_FILE\""
		echo
		echo "# Automatic takeover: yes or no. Turn it on with \"$SELF auto on\" - editing it here is not enough,"
		echo "# because the confirmed addresses are required too."
		echo "AUTO_TAKEOVER=\"$AUTO_TAKEOVER\""
		echo "# After how many minutes without an answer this server takes over by itself"
		echo "AUTO_AFTER_MIN=\"$AUTO_AFTER_MIN\""
		echo "# Take over automatically only these accounts (space-separated); empty = the whole server"
		echo "AUTO_USERS=\"$AUTO_USERS\""
		echo "# Also take over when the server is alive but the sites return an error (500, 502, 503...): yes or no"
		echo "AUTO_ON_ERROR=\"$AUTO_ON_ERROR\""
		echo "# Also take over when a page has been changed: yes or no (copying stops in any case)"
		echo "AUTO_ON_CHANGE=\"$AUTO_ON_CHANGE\""
		echo "# With a live but overloaded server (DDoS) turn on Under Attack in Cloudflare by itself: yes or no"
		echo "AUTO_UAM=\"$AUTO_UAM\""
		echo "# No automatic takeover if the last full copy is older than this many minutes"
		echo "AUTO_MAX_AGE_MIN=\"$AUTO_MAX_AGE_MIN\""
		echo "# Sites (space-separated; SITE/path is allowed) used to ask Cloudflare whether it reaches the live server"
		echo "AUTO_PROBES=\"$AUTO_PROBES\""
		echo "# Web ports of the live server that are checked directly from here"
		echo "AUTO_WEB_PORTS=\"$AUTO_WEB_PORTS\""
		echo "# Notices: e-mail and/or your own command (\$1 is the title, \$2 the text), e.g. curl to Telegram or Slack"
		echo "NOTIFY_EMAIL=\"$NOTIFY_EMAIL\""
		echo "NOTIFY_CMD=\"$NOTIFY_CMD\""
	} > "$tmp" || return 1
	chmod 600 "$tmp" && mv "$tmp" "$CONF_FILE"
}

state_init() {
	mkdir -p "$STATE_DIR" "$STATE_DIR/digest" "$STATE_DIR/failed" "$STATE_DIR/status" "$STATE_DIR/orig" "$STATE_DIR/db" "$STATE_DIR/prev" "$STATE_DIR/stage" "$STATE_DIR/partial" "$STATE_DIR/taken" 2> /dev/null \
		|| die "Cannot create $STATE_DIR"
	chmod 700 "$STATE_DIR"
	if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE" 2> /dev/null || echo 0)" -gt 20000000 ]; then
		mv -f "$LOG_FILE" "$LOG_FILE.1" 2> /dev/null
	fi
	touch "$LOG_FILE" 2> /dev/null && chmod 600 "$LOG_FILE" 2> /dev/null
	return 0
}
# the role of this server: standby, active (it has taken over the work) or none (not set up)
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
	exec 9> "$STATE_DIR/lock" || die "Cannot open $STATE_DIR/lock"
	if ! flock -n 9; then
		log "another run is already in progress - exiting"
		[ "$QUIET" = "yes" ] || err "Another run of the script is already in progress (sync or takeover)."
		exit 3
	fi
	LOCKED="yes"
}

#----------------------------- This server -------------------------------------
preflight() {
	local c
	[ "$(id -u)" = "0" ] || die "The script must be run as root."
	if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
		die "bash 4.4 or newer is required."
	fi
	[ -r "$HESTIA/conf/hestia.conf" ] && [ -d "$HESTIA/bin" ] || die "Hestia was not found in $HESTIA - the script runs on a server with Hestia."
	for c in ssh rsync sha256sum flock gzip comm awk sed; do
		command -v "$c" > /dev/null 2>&1 || die "The command '$c' is missing (apt install openssh-client rsync util-linux gzip coreutils)."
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
# The address the sites get here -> L_DEF_IP (the same way the Hestia restore does it:
# the public address if the server is behind NAT)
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

#----------------------------- The other server --------------------------------
ssh_setup() {
	local o
	tmp_dir
	# ssh takes the first value of every option, so ControlMaster comes first:
	# "no" for ordinary commands, "yes" only for the shared connection (SSH_BASE is without it)
	SSH_BASE=(-o "ControlPath=$TMPD/ctl" -p "$SRC_PORT" -i "$SRC_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15
		-o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=yes
		-o "UserKnownHostsFile=$STATE_DIR/known_hosts" -o GlobalKnownHostsFile=/dev/null -o LogLevel=ERROR)
	SSH_OPTS=(-o ControlMaster=no "${SSH_BASE[@]}")
	RSH_E="ssh"
	for o in "${SSH_OPTS[@]}"; do RSH_E+=" $o"; done
}
# the command is deliberately assembled here and executed there
# shellcheck disable=SC2029
rsh() { ssh "${SSH_OPTS[@]}" "$SRC_USER@$SRC_HOST" "$@"; }
# Opens one shared connection that all later commands and rsync go through.
ssh_open() {
	[ "$MASTER_UP" = "yes" ] && return 0
	ssh_setup
	[ -r "$SRC_KEY" ] || {
		CONN_ERR="the key $SRC_KEY is missing"
		return 1
	}
	if ssh -o ControlMaster=yes -o ControlPersist=no "${SSH_BASE[@]}" -N -f "$SRC_USER@$SRC_HOST" 9>&- 2> "$TMPD/ssh.err" < /dev/null; then
		MASTER_UP="yes"
		return 0
	fi
	CONN_ERR=$(tr -d '\r' < "$TMPD/ssh.err" | tail -n1)
	[ -n "$CONN_ERR" ] || CONN_ERR="no answer"
	return 1
}
CONN_ERR=""

# What is on the live server: Hestia settings, addresses, accounts, tools.
remote_facts() {
	local a b c mark rc
	local -a sv=()
	R_CONF=() R_IPNAT=() R_USERS=()
	R_DUMP="" R_SQL="" R_SQLVER="" R_RSYNC="no" R_SEEN="" R_SAME="no"
	# a marker that tells whether the "other" server is in fact this one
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
		CONN_ERR="there is no Hestia in $R_HESTIA on $SRC_HOST"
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
	[ "${ALLOW_SAME_HOST:-no}" = "yes" ] && R_SAME="no"      # only for tests on a single machine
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
	# the quick "was the database written to" check is only reliable on MariaDB 10.2+ and MySQL 5.7+
	QC_OK="no" QC_PREFIX="" DUMP_EXTRA=""
	if [[ "$R_SQLVER" =~ ^([0-9]+)\.([0-9]+) ]]; then
		a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
		# on MySQL with GTID enabled the dump would otherwise carry a line that cannot be imported here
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
# Both servers must run the same web server - otherwise the site settings cannot be carried over.
systems_match() {
	local k bad=""
	for k in WEB_SYSTEM WEB_BACKEND PROXY_SYSTEM; do
		[ "${L_CONF[$k]:-}" = "${R_CONF[$k]:-}" ] || bad+=" $k: there '${R_CONF[$k]:-none}', here '${L_CONF[$k]:-none}';"
	done
	[ -z "$bad" ] && return 0
	SYS_DIFF="${bad%;}"
	return 1
}
SYS_DIFF=""

#--------------------------- Account settings ----------------------------------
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
		log "the command $cmd is missing"
		return 127
	fi
	log "+ $cmd $*"
	# Hestia converts domain names with idn2, which needs UTF-8; cron often runs without it
	if [ -n "$H_LC" ]; then
		LC_ALL="$H_LC" "$HESTIA/bin/$cmd" "$@" >> "$LOG_FILE" 2>&1 < /dev/null
	else
		"$HESTIA/bin/$cmd" "$@" >> "$LOG_FILE" 2>&1 < /dev/null
	fi
	rc=$?
	[ "$rc" -eq 0 ] || log "  $cmd returned code $rc"
	return "$rc"
}
# replaces an address in a text without touching longer addresses that contain it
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
# IP='...' in web.conf/dns.conf: an address that does not exist on this server becomes L_DEF_IP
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

# Fetches a missing template from the live server (only if it is not here; nothing is overwritten).
fetch_tpl() {
	local rel="$1" name="$2" dst="$HESTIA/data/templates/web/$1" there=""
	[ -d "$dst" ] && [[ "$name" =~ $RE_TPL ]] || return 1
	# stdin is closed: this is called from a loop that reads a file, and ssh would eat the rest of it
	rsync -a --ignore-existing -e "$RSH_E" --include="/$name.tpl" --include="/$name.stpl" --exclude='*' \
		"$SRC_USER@$SRC_HOST:$R_HESTIA/data/templates/web/$rel/" "$dst/" >> "$LOG_FILE" 2>&1 < /dev/null
	# The script that goes with a template (.sh) is run by Hestia as root, so it is not fetched automatically.
	if [ ! -e "$dst/$name.sh" ]; then
		there=$(rsync -n -a --out-format='%n' -e "$RSH_E" --include="/$name.sh" --exclude='*' \
			"$SRC_USER@$SRC_HOST:$R_HESTIA/data/templates/web/$rel/" "$dst/" 2> /dev/null < /dev/null)
	fi
	if grep -qxF -- "$name.sh" <<< "$there"; then
		u_warn "the template $name ($rel) also has a script $name.sh on the live server - it is not copied automatically because it runs as root. If it is needed, copy it by hand to $dst/"
	fi
	return 0
}
# Checks whether a template exists here; if not - fetches it; if it is not there either - "default".
need_tpl() { # key value folder extensions...
	local key="$1" val="$2" rel="$3" e missing="no" dir="$HESTIA/data/templates/web/$3"
	shift 3
	[ -n "$val" ] || return 0
	[ -n "${TPL_SEEN[$rel/$val]:-}" ] && return 0
	TPL_SEEN[$rel/$val]=1
	for e in "$@"; do [ -e "$dir/$val.$e" ] || missing="yes"; done
	[ "$missing" = "no" ] && return 0
	if [ "$DRY" = "yes" ]; then
		u_note "the template $val ($rel) is missing here - it will be fetched from the live server"
		return 0
	fi
	if [[ "$val" =~ $RE_TPL ]]; then
		fetch_tpl "$rel" "$val"
		missing="no"
		for e in "$@"; do [ -e "$dir/$val.$e" ] || missing="yes"; done
	fi
	if [ "$missing" = "no" ]; then
		u_note "fetched the template $val ($rel) from the live server"
		return 0
	fi
	if [[ "$val" =~ $RE_TPL ]]; then
		sed -i "s/ $key='${val//./\\.}'/ $key='default'/" "$NEW/web.conf"
		u_warn "the template $val ($rel) exists neither here nor there - the domains using it fall back to the default template"
	else
		u_warn "template with an unusual name ($val) - the domains using it may not be applied"
	fi
}
NEW=""
declare -A TPL_SEEN=()

# Turns the raw copy of the account settings into what will be applied here -> $NEW
build_new() {
	local u="$1" raw="$STATE_DIR/stage/raw/$1" line d ip f v tpl proxy backend pkg
	local -a lines=()
	NEW="$STATE_DIR/stage/new/$u"
	OLD_IPS=() TPL_SEEN=()
	rm -rf "$NEW"
	mkdir -p "$NEW" && cp -a "$raw/." "$NEW/" || return 1
	mkdir -p "$NEW/ssl" "$NEW/dns" "$NEW/mail"
	for f in web.conf dns.conf mail.conf db.conf cron.conf; do [ -f "$NEW/$f" ] || : > "$NEW/$f"; done

	# databases of a kind Hestia on this server does not have (e.g. PostgreSQL) are taken off the list:
	# otherwise rebuilding the databases of the account stops with an error
	for v in mysql pgsql; do
		if [[ ",${L_CONF[DB_SYSTEM]}," != *",$v,"* ]] && grep -q " TYPE='$v'" "$NEW/db.conf"; then
			u_warn "there are $v databases ($(grep " TYPE='$v'" "$NEW/db.conf" | sed -n "s/^DB='\([^']*\)'.*/\1/p" | tr '\n' ' ' | sed 's/ $//')), but Hestia on this server has no $v - they are not carried over"
			grep -v " TYPE='$v'" "$NEW/db.conf" > "$NEW/db.conf.tmp"
			cat "$NEW/db.conf.tmp" > "$NEW/db.conf" && rm -f "$NEW/db.conf.tmp"
		fi
		# The opposite case: the other server has no databases of this kind, so they cannot come from there.
		# The local ones stay on the list - otherwise they would look deleted there and would be deleted here too.
		if [[ ",${L_CONF[DB_SYSTEM]}," == *",$v,"* ]] && [[ ",${R_CONF[DB_SYSTEM]:-}," != *",$v,"* ]] && [ -f "$HESTIA/data/users/$u/db.conf" ]; then
			while IFS= read -r line; do
				d=$(kv DB "$line")
				[ -n "$d" ] || continue
				grep -q "^DB='$d' " "$NEW/db.conf" && continue
				printf '%s\n' "$line" >> "$NEW/db.conf"
				u_note "the database $d ($v) is kept here as it is - the other server has no $v and cannot provide it"
			done < <(grep " TYPE='$v'" "$HESTIA/data/users/$u/db.conf")
		fi
	done

	# the addresses of the sites and of the DNS zones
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

	# the customers' cron jobs must not run on both servers: here they are kept
	# suspended, while the original is put aside and restored on "takeover"
	if [ "$DRY" != "yes" ]; then
		mkdir -p "$STATE_DIR/orig/$u" && cp -p "$NEW/cron.conf" "$STATE_DIR/orig/$u/cron.conf"
	fi
	sed -i "s/ SUSPENDED='no'/ SUSPENDED='yes'/" "$NEW/cron.conf"

	# templates, PHP versions and package. The lines are read up front: need_tpl changes the file,
	# and the messages and commands inside must not depend on the input and output of a loop.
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
				[ -d "$PHP_ETC/$v/fpm" ] || u_warn "the site $d needs PHP $v, which is not installed here - it will not work until you add it (v-add-web-php $v)"
			fi
		done
	fi
	pkg=$(conf_get "$NEW/user.conf" PACKAGE)
	if [ -n "$pkg" ] && [[ "$pkg" =~ $RE_TPL ]] && [ ! -e "$HESTIA/data/packages/$pkg.pkg" ] && [ "$DRY" != "yes" ]; then
		rsync -a --ignore-existing -e "$RSH_E" --include="/$pkg.pkg" --exclude='*' \
			"$SRC_USER@$SRC_HOST:$R_HESTIA/data/packages/" "$HESTIA/data/packages/" >> "$LOG_FILE" 2>&1 < /dev/null
		[ -e "$HESTIA/data/packages/$pkg.pkg" ] && u_note "fetched the package $pkg from the live server"
	fi
	return 0
}
# Fingerprint of the settings without the counters that change by themselves (disk usage, traffic).
digest_dir() {
	(
		cd "$1" 2> /dev/null || exit 1
		find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
			printf '%s\n' "$f"
			sed -E -e "s/ U_[A-Z_]+='[^']*'//g" -e "/^(U_[A-Z_]+|SUSPENDED_[A-Z_]+|NOTIFICATIONS)=/d" "$f"
		done | sha256sum | cut -d' ' -f1
	)
}
install_conf() { # from to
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
# Rebuilds the account through Hestia. Returns 1 only if the system user is missing afterwards;
# a command that returned an error is recorded in REBUILD_ERRS - whether the settings stay is decided
# by the web server check, and the error is shown in the status until a clean run.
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
# Checks the web server configuration before it is restarted.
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

# Applies the account settings here: deletes what was removed, puts the new in place, rebuilds
# it through Hestia; on failure restores the previous state. Returns 0 if the account is usable.
apply_structure() {
	local u="$1" dg="$2" udir="$HESTIA/data/users/$1" prev="$STATE_DIR/prev/$1" x n=0 isnew="no" first="no"
	local -a del_web=() del_dns=() del_mail=() del_db=() add_web=() add_db=()
	[ -f "$udir/user.conf" ] || isnew="yes"
	# an account that already exists here but whose settings this script has not applied yet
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
		step "$u: new account (sites: ${#add_web[@]}, databases: ${#add_db[@]})"
	else
		step "$u: the settings have changed"
		[ "${#add_web[@]}" -gt 0 ] && note "new sites: ${add_web[*]}"
		[ "${#add_db[@]}" -gt 0 ] && note "new databases: ${add_db[*]}"
		[ "${#del_web[@]}" -gt 0 ] && note "deleted sites: ${del_web[*]}"
		[ "${#del_dns[@]}" -gt 0 ] && note "deleted DNS zones: ${del_dns[*]}"
		[ "${#del_mail[@]}" -gt 0 ] && note "deleted mail domains: ${del_mail[*]}"
		[ "${#del_db[@]}" -gt 0 ] && note "deleted databases: ${del_db[*]}"
	fi
	if [ "$n" -gt "$MAX_OBJ_DELETE" ] && [ "$ALLOW_DELETES" != "yes" ]; then
		u_fail "$n domains/databases that exist here are missing on the live server - not deleting them without confirmation. If this is expected: $SELF sync --allow-deletes $u"
		return 1
	fi
	# On the first sync of an account that already exists nothing of it is deleted silently: whatever
	# exists only here (e.g. created before the outage and never copied to the other server) is shown.
	if [ "$n" -gt 0 ] && [ "$first" = "yes" ] && [ "$ALLOW_DELETES" != "yes" ]; then
		u_fail "$n domains/databases exist here but not on the live server (listed above). On the first sync of the account they are not deleted without explicit consent: $SELF sync --allow-deletes $u"
		return 1
	fi
	[ "$DRY" = "yes" ] && return 0

	# after a repeated failure with the same settings it does not try again on every run
	if [ "$FORCE" != "yes" ] && [ -f "$STATE_DIR/failed/$u" ] && [ "$(cat "$STATE_DIR/failed/$u")" = "$dg" ]; then
		u_fail "the account settings could not be applied on a previous attempt (see $LOG_FILE). To try again: $SELF sync --force $u"
		return 1
	fi

	rm -rf "$prev"
	if [ "$isnew" = "no" ]; then
		if ! mkdir -p "$prev" || ! cp -a "$udir/." "$prev/"; then
			u_fail "cannot save the current settings to $prev - nothing was changed"
			return 1
		fi
	fi
	for x in ${del_web[@]+"${del_web[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-web-domain "$u" "$x" no || u_warn "could not delete the site $x"; }
	done
	for x in ${del_dns[@]+"${del_dns[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-dns-domain "$u" "$x" || u_warn "could not delete the DNS zone $x"; }
	done
	for x in ${del_mail[@]+"${del_mail[@]}"}; do
		[[ "$x" =~ $RE_OBJ ]] && { hrun v-delete-mail-domain "$u" "$x" || u_warn "could not delete the mail domain $x"; }
	done
	for x in ${del_db[@]+"${del_db[@]}"}; do
		if [[ "$x" =~ $RE_DB ]]; then
			hrun v-delete-database "$u" "$x" || u_warn "could not delete the database $x"
			rm -f "$STATE_DIR/db/$u/$x".*
		fi
	done

	if install_conf "$NEW" "$udir" && rebuild_user "$u" && web_test; then
		printf '%s\n' "$dg" > "$STATE_DIR/digest/$u"
		rm -f "$STATE_DIR/failed/$u"
		RESTART_NEEDED="yes"
		if [ -n "$REBUILD_ERRS" ]; then
			printf '%s\n' "$REBUILD_ERRS" > "$STATE_DIR/partial/$u"
			u_warn "the settings were applied, but these Hestia commands returned an error:$REBUILD_ERRS (see $LOG_FILE). To try again: $SELF sync --force $u"
		else
			rm -f "$STATE_DIR/partial/$u"
			ok "$u: the settings were applied"
		fi
		return 0
	fi

	printf '%s\n' "$dg" > "$STATE_DIR/failed/$u"
	if [ "$isnew" = "no" ]; then
		rsync -a --delete "$prev/" "$udir/" && rebuild_user "$u"
		if web_test; then
			u_fail "the new settings did not pass the check - the previous ones were restored (see $LOG_FILE)"
		else
			u_fail "the new settings did not pass the check and the web server still complains after the rollback - check by hand (nginx -t)"
		fi
		RESTART_NEEDED="yes"
		return 1
	fi
	grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$u" >> "$STATE_DIR/adopted"
	u_fail "the new account could not be created completely (see $LOG_FILE). To try again: $SELF sync --force $u"
	return 1
}

#------------------------------- Files -----------------------------------------
sync_files() {
	local u="$1" home="$HOME_ROOT/$1" rhome="$R_HOME/$1" out d rc x sent del size
	local -a ro=() xs=()
	out=$(rsh "if [ -d $(q "$rhome") ]; then echo 'H ok'; ls -1A $(q "$rhome/web") 2> /dev/null | sed 's/^/W /'; ls -1A $(q "$rhome/mail") 2> /dev/null | sed 's/^/M /'; fi; echo 'E ok'" 2> /dev/null < /dev/null)
	if ! grep -q '^E ok$' <<< "$out"; then
		u_fail "the connection dropped before the files were reached"
		return 1
	fi
	if ! grep -q '^H ok$' <<< "$out"; then
		u_fail "there is no $rhome on the live server - the files here were not touched"
		return 1
	fi
	while IFS= read -r d; do
		[ -n "$d" ] || continue
		if ! grep -qxF -- "W $d" <<< "$out" && ! grep -qxF -- "W $(to_idn "$d")" <<< "$out"; then
			u_fail "the folder of the site $d is missing on the live server ($rhome/web/$d) - the files here were not touched"
			return 1
		fi
	done < <(objs "$NEW/web.conf" DOMAIN)
	if [ "$SYNC_MAIL" = "yes" ]; then
		while IFS= read -r d; do
			[ -n "$d" ] || continue
			# the mail folder carries the domain name in punycode, while in the settings it may be in letters
			if ! grep -qxF -- "M $d" <<< "$out" && ! grep -qxF -- "M $(to_idn "$d")" <<< "$out"; then
				u_fail "the mail folder of $d is missing on the live server ($rhome/mail/$d) - the files here were not touched"
				return 1
			fi
		done < <(objs "$NEW/mail.conf" DOMAIN)
	fi
	if [ ! -d "$home" ]; then
		if [ "$DRY" = "yes" ]; then
			note "files: will be copied in full (the account is new)"
			return 0
		fi
		u_fail "there is no $home here - the files were not copied"
		return 1
	fi

	# the copy runs as root: a folder replaced here by a symlink would send the writes somewhere else
	for x in "$home" "$home/web" "$home/mail"; do
		if [ -L "$x" ]; then
			u_fail "$x is a symlink here but must be a folder - the files were not copied"
			return 1
		fi
	done
	ro=(-aH --delete "--max-delete=$MAX_DELETE" --timeout=900 --stats
		--exclude=/conf/ --exclude=/tmp/ --exclude=/.cache/ "--exclude=/web/*/logs/")
	# the folders Hestia itself creates in the home directory are not deleted even if they are missing there
	for x in web mail .ssh .config .cache .local .composer .vscode-server .npm .wp-cli; do ro+=("--filter=P /$x"); done
	[ "$SYNC_MAIL" = "yes" ] || ro+=(--exclude=/mail/)
	IFS=' ' read -ra xs <<< "$EXTRA_EXCLUDES"
	for x in ${xs[@]+"${xs[@]}"}; do ro+=("--exclude=$x"); done
	[ "$BWLIMIT" -gt 0 ] && ro+=("--bwlimit=$BWLIMIT")
	[ "$DRY" = "yes" ] && ro+=(-n)
	# the permissions of the home directory itself are set by Hestia here, not by the other server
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
	x="files: ${sent:-0} new/changed ($(human "${size:-0}")), ${del:-0} deleted"
	[ "$DRY" = "yes" ] && x="files (check only): ${sent:-0} to copy ($(human "${size:-0}")), ${del:-0} to delete"
	case "$rc" in
		0) note "$x" ;;
		24) note "$x - some files vanished while being copied (normal for a live site)" ;;
		25)
			note "$x"
			u_note "stopped deleting at $MAX_DELETE files - the rest will be deleted on the next runs"
			;;
		23)
			note "$x"
			u_warn "some files could not be copied (see $LOG_FILE)"
			;;
		*)
			u_fail "copying the files was interrupted (rsync code $rc; $(tail -n1 "$TMPD/rsync.err" 2> /dev/null))"
			return 1
			;;
	esac
	return 0
}

#--------------------------------- Databases -----------------------------------
lsql() {
	# shellcheck disable=SC2086
	$L_SQL "$@"
}
db_exists_local() {
	[ "$(lsql -N -B -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$1'" 2> /dev/null)" = "1" ]
}
# One database: quick check -> dump to a file -> check that it is complete -> import. The database
# here is only touched after the dump has been downloaded completely.
sync_db() {
	local u="$1" db="$2" sd="$STATE_DIR/db/$1" now part fp="" rts="" up="" sha old t typ esc sql n_drop=0 tail5 files nb
	local -a qc=()
	now=$(date +%s)
	mkdir -p "$sd"
	part="$sd/$db.sql.gz.part"

	if [ "$FORCE" != "yes" ] && [ "$DB_MIN_INTERVAL" -gt 0 ] && [ -f "$sd/$db.time" ] \
		&& [ $((now - $(file_num "$sd/$db.time"))) -lt $((DB_MIN_INTERVAL * 60)) ] && [ -f "$sd/$db.sha" ]; then
		return 0
	fi

	# Quick check: was the database written to since the last time. Two things are looked at, because
	# each one alone can miss a change: the time of the last write as the server reports it (seen at once,
	# but lost on a restart and when the table drops out of its memory) and the table files
	# (never lost, but updated with a delay). Whatever one of them misses, the other catches
	# on the next run at the latest. If the tables are not in files of their own, the check is not used.
	if [ "$DB_QUICK_CHECK" = "yes" ] && [ "$QC_OK" = "yes" ] && [ -n "$R_DATADIR" ]; then
		sql="${QC_PREFIX}SELECT CONCAT_WS('|', COUNT(*), COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0), COALESCE(MAX(UPDATE_TIME),'-'), COALESCE(MAX(CREATE_TIME),'-'), COALESCE(SUM(TABLE_TYPE<>'VIEW'),0)) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$db'; SHOW GLOBAL STATUS LIKE 'Uptime'; SELECT UNIX_TIMESTAMP();"
		files="find $(q "$R_DATADIR/$db") -maxdepth 1 -type f \\( -name '*.ibd' -o -name '*.MYD' -o -name '*.MAD' -o -name '*.ARZ' -o -name '*.CSV' \\) -printf '%T@ %s %f\\n' 2> /dev/null | LC_ALL=C sort"
		mapfile -t qc < <(rsh "$R_SQL -N -B -e $(q "$sql"); f=\$($files); echo \"FILES \$(printf '%s' \"\$f\" | grep -c .) \$(printf '%s' \"\$f\" | sha256sum | cut -c1-32)\"" 2> /dev/null < /dev/null)
		nb="${qc[0]:-}"
		nb="${nb##*|}"
		if [ "${#qc[@]}" -eq 4 ] && [[ "${qc[2]}" =~ ^[0-9]+$ ]] && [[ "$nb" =~ ^[0-9]+$ ]] && [[ "${qc[1]}" =~ ^Uptime[[:space:]]+([0-9]+)$ ]]; then
			up="${BASH_REMATCH[1]}" rts="${qc[2]}"
			# every table must have at least one data file, otherwise the files tell nothing
			if [[ "${qc[3]}" =~ ^FILES\ ([0-9]+)\ ([a-f0-9]{32})$ ]] && [ "${BASH_REMATCH[1]}" -ge "$nb" ]; then
				fp="${qc[0]}|${BASH_REMATCH[2]}"
			fi
			if [ -n "$fp" ] && [ "$FORCE" != "yes" ] && [ -f "$sd/$db.sha" ] && [ -f "$sd/$db.fp" ] && [ -f "$sd/$db.rts" ] && [ -f "$sd/$db.full" ] \
				&& [ "$(cat "$sd/$db.fp")" = "$fp" ] \
				&& [ $((up + 2)) -ge $((rts - $(file_num "$sd/$db.rts"))) ] \
				&& [ $((now - $(file_num "$sd/$db.full"))) -lt $((DB_FORCE_HOURS * 3600)) ] \
				&& db_exists_local "$db"; then
				[ "$DRY" = "yes" ] || printf '%s\n' "$now" > "$sd/$db.time"
				DB_SAME=$((DB_SAME + 1))
				return 0
			fi
		fi
	fi
	if [ "$DRY" = "yes" ]; then
		note "database $db: will be downloaded and compared"
		return 0
	fi

	sql="set -o pipefail; nice -n 19 $R_DUMP --single-transaction --quick --routines --triggers --events --hex-blob --skip-dump-date --default-character-set=utf8mb4 $DUMP_EXTRA $(q "$db") | gzip -1"
	if ! rsh "bash -c $(q "$sql")" > "$part" 2> "$TMPD/dump.err" < /dev/null; then
		rm -f "$part"
		u_fail "database $db: the dump on the live server did not finish ($(tr -d '\r' < "$TMPD/dump.err" | tail -n1)) - the database here was not touched"
		return 1
	fi
	tail5=""
	gzip -t "$part" 2> /dev/null && tail5=$(gzip -dc "$part" | tail -n 5)
	if ! grep -q '^-- Dump completed' <<< "$tail5"; then
		rm -f "$part"
		u_fail "database $db: the dump arrived incomplete - the database here was not touched"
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
			u_fail "database $db: it does not exist here (Hestia did not create it) - see $LOG_FILE"
			return 1
		fi
		rm -f "$sd/$db.sha"
		if ! gzip -dc "$part" | lsql --default-character-set=utf8mb4 "$db" 2> "$TMPD/imp.err"; then
			sed 's/^/import: /' "$TMPD/imp.err" >> "$LOG_FILE"
			[ "$KEEP_DUMPS" = "yes" ] && mv -f "$part" "$sd/$db.failed.sql.gz"
			rm -f "$part"
			u_fail "database $db: the import here failed ($(tail -n1 "$TMPD/imp.err")) - the database may be half updated; it will be retried on the next run"
			return 1
		fi
		rm -f "$sd/$db.failed.sql.gz"
		# tables that no longer exist on the live server
		# shellcheck disable=SC2016
		gzip -dc "$part" | sed -n -e 's/^DROP TABLE IF EXISTS `\(.*\)`;$/\1/p' -e 's/^DROP SEQUENCE IF EXISTS `\(.*\)`;$/\1/p' | LC_ALL=C sort -u > "$TMPD/dump.tables"
		lsql -N -B -e "SHOW FULL TABLES" "$db" > "$TMPD/local.tables" 2> /dev/null
		if [ -s "$TMPD/dump.tables" ]; then
			while IFS=$'\t' read -r t typ; do
				[ -n "$t" ] || continue
				[[ "$t" == *\\* ]] && continue
				esc="${t//\`/\`\`}"
				grep -qxF -- "$esc" "$TMPD/dump.tables" && continue
				# every kind of object is dropped with its own command; an unknown kind is left alone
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
			u_warn "database $db: it is empty on the live server but has tables here - not dropping them"
		fi
		printf '%s\n' "$sha" > "$sd/$db.sha"
		DB_IMPORTED=$((DB_IMPORTED + 1))
		note "database $db: imported ($(human "$(stat -c %s "$part")") compressed$([ "$n_drop" -gt 0 ] && printf ', removed %s stale tables' "$n_drop"))"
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
# Forgets what was imported into the databases here. Called on every role change: while the server
# was live its databases kept changing, and the old fingerprints no longer say what is in them.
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
		u_fail "the databases were not copied: mysqldump is missing on the live server or the mysql client is missing here"
		return 1
	fi
	if [ "$L_SQL_OK" != "yes" ]; then
		u_fail "the databases were not copied: cannot log in to the database server here as root ($L_SQL)"
		return 1
	fi
	while IFS= read -r line; do
		db=$(kv DB "$line") typ=$(kv TYPE "$line") host=$(kv HOST "$line")
		[ -n "$db" ] || continue
		if [ "$typ" != "mysql" ]; then
			u_warn "database $db is $typ - this script only copies MySQL/MariaDB databases"
			continue
		fi
		if [ "$host" != "localhost" ] && [ "$host" != "127.0.0.1" ]; then
			u_note "database $db is on a separate server ($host) - it is not copied"
			continue
		fi
		if ! [[ "$db" =~ $RE_DB ]]; then
			u_warn "skipping a database with an unusual name: $db"
			continue
		fi
		if [ "$(kv SUSPENDED "$line")" = "yes" ]; then
			u_note "database $db is suspended - it is not copied"
			continue
		fi
		sync_db "$u" "$db" < /dev/null
	done < "$NEW/db.conf"
	[ "$DRY" = "yes" ] || note "databases: $DB_IMPORTED imported, $DB_SAME unchanged"
	return 0
}

#------------------------------ One account ------------------------------------
sync_user() {
	local u="$1" raw="$STATE_DIR/stage/raw/$1" udir="$HESTIA/data/users/$1" dg old="" struct_ok="yes" reapply="no"
	U_NAME="$u" U_RESULT="ok" U_NOTES=() U_STALE="no"
	if [ ! -s "$raw/user.conf" ] || ! grep -q "^NAME=\|^FNAME=\|^PACKAGE=" "$raw/user.conf"; then
		u_fail "the account settings did not arrive complete from the live server - nothing was changed"
		user_done
		return 1
	fi
	if [ "$(conf_get "$raw/user.conf" SUSPENDED)" = "yes" ]; then
		if [ ! -f "$STATE_DIR/digest/$u" ] || [ ! -f "$udir/user.conf" ]; then
			note "$u: the account is suspended on the live server and does not exist here - skipped"
			log "$u: suspended - skipped"
			return 0
		fi
		# the copy here is suspended too, so a suspended account does not come alive on takeover
		if [ "$(conf_get "$udir/user.conf" SUSPENDED)" != "yes" ]; then
			if [ "$DRY" = "yes" ]; then
				note "$u: suspended on the live server - it will be suspended here too"
			elif hrun v-suspend-user "$u" no; then
				RESTART_NEEDED="yes"
				note "$u: suspended on the live server - suspended here too"
			else
				u_warn "suspended on the live server, but it could not be suspended here (see $LOG_FILE)"
			fi
		fi
		U_NOTES+=("suspended on the live server - its data here is not being updated")
		U_STALE="yes"
		user_done
		return 0
	fi
	if [ -f "$udir/user.conf" ] && [ -f "$STATE_DIR/digest/$u" ] && [ "$(conf_get "$udir/user.conf" SUSPENDED)" = "yes" ]; then
		if [ "$DRY" = "yes" ]; then
			note "$u: no longer suspended on the live server - it will be unsuspended here too"
		else
			hrun v-unsuspend-user "$u" no || u_warn "could not unsuspend the account here (see $LOG_FILE)"
			# the settings are applied again in any case: unsuspending also brings its cron jobs back
			reapply="yes"
			rm -f "$STATE_DIR/failed/$u"
		fi
	fi
	if [ -f "$udir/user.conf" ] && [ ! -f "$STATE_DIR/digest/$u" ] && [ "$ADOPT" != "yes" ] \
		&& ! grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null; then
		u_fail "the account already exists here and was not created by this script - not overwriting it without consent: $SELF sync --adopt $u"
		user_done
		return 1
	fi
	info "$u"
	if ! build_new "$u"; then
		u_fail "could not prepare the settings (disk space in $STATE_DIR?)"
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
		rm -f "$STATE_DIR/failed/$u"          # the settings are the applied ones again - nothing to retry
		if [ -s "$STATE_DIR/partial/$u" ]; then
			u_warn "the last time the settings were applied these Hestia commands returned an error:$(cat "$STATE_DIR/partial/$u") (see $LOG_FILE). To try again: $SELF sync --force $u"
		fi
	fi
	# the data is copied even when the new settings did not pass - the previous ones were restored
	# and the old sites and databases keep being updated
	if [ -f "$udir/user.conf" ] || [ "$DRY" = "yes" ]; then
		if [ "$struct_ok" = "no" ] && [ -f "$udir/db.conf" ]; then
			# work with what is really here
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
	# the time of the last good copy does not move when the data was not updated
	if [ "$U_RESULT" != "fail" ] && [ "$U_STALE" != "yes" ]; then date +%s > "$STATE_DIR/status/$U_NAME.ok"; fi
	return 0
}

#---------------------------- One run ------------------------------------------
notify_panel() { hrun v-add-user-notification "$ROOT_USER" "Standby server" "$1" > /dev/null 2>&1; }

# The connection to the live server; on failure it reports only the first time.
connect_or_report() {
	local since
	if ssh_open && remote_facts; then
		if [ -f "$STATE_DIR/unreachable" ]; then
			since=$(date -d "@$(file_num "$STATE_DIR/unreachable")" '+%F %H:%M' 2> /dev/null)
			rm -f "$STATE_DIR/unreachable"
			log "the connection to $SRC_HOST is back (it was down since $since)"
			notify_panel "The connection to the live server $SRC_HOST is back (it was down since $since)."
		fi
		return 0
	fi
	log "no connection to $SRC_HOST:$SRC_PORT - $CONN_ERR"
	if [ "$DRY" = "yes" ]; then
		err "No connection to the live server $SRC_HOST:$SRC_PORT ($CONN_ERR)."
	elif [ ! -f "$STATE_DIR/unreachable" ]; then
		date +%s > "$STATE_DIR/unreachable"
		err "No connection to the live server $SRC_HOST:$SRC_PORT ($CONN_ERR). Nothing was changed here."
		echo "  If it is really down and this one must take over: $SELF takeover" >&2
		notify_panel "No connection to the live server $SRC_HOST ($CONN_ERR). If it is down: $SELF takeover"
	elif [ "$QUIET" != "yes" ]; then
		err "No connection to the live server $SRC_HOST:$SRC_PORT ($CONN_ERR) since $(date -d "@$(file_num "$STATE_DIR/unreachable")" '+%F %H:%M'). Nothing was changed here."
	fi
	return 1
}
users_to_sync() {
	local u
	SYNC_USERS=() TAKEN_SKIPPED=()
	for u in ${R_USERS[@]+"${R_USERS[@]}"}; do
		[ "$u" = "$ROOT_USER" ] && continue
		[ "$u" = "${R_CONF[ROOT_USER]:-admin}" ] && continue
		in_list "$u" "$EXCLUDE_USERS" && continue
		if [ -n "$ONLY_USERS" ] && ! in_list "$u" "$ONLY_USERS"; then continue; fi
		if [ "${#ARGS_USERS[@]}" -gt 0 ] && ! in_list "$u" "${ARGS_USERS[*]}"; then continue; fi
		# taken over here: it works on this server - copying from there would wipe its new data
		if is_taken "$u"; then
			TAKEN_SKIPPED+=("$u")
			continue
		fi
		SYNC_USERS+=("$u")
	done
}
declare -a SYNC_USERS=()

do_sync() {
	local u t0 rc=0 x h role
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	config_check
	state_init
	role=$(role_get)
	if [ "$role" = "active" ]; then
		log "sync: refused - this server is the live one"
		[ "$QUIET" = "yes" ] && exit 0
		die "This server took over the work on $(role_since) and is not a standby - a sync from $SRC_HOST would wipe the new data here. If it really must become a standby again: $SELF standby"
	fi
	[ "$role" = "standby" ] || die "This server is not set up as a standby yet - run: $SELF setup"
	lock_take
	# a takeover may have finished just before the lock was taken
	[ "$(role_get)" = "standby" ] || fatal "The role of this server has just changed - nothing was copied."
	local_facts
	pick_dst_ip || fatal "Hestia on this server has no IP address at all (v-list-sys-ips)."
	t0=$(date +%s)
	[ "$DRY" = "yes" ] && info "Check only - nothing will be changed"
	connect_or_report || exit 2
	# a changed page on a watched site: nothing is copied, so that the clean copy stays here
	sync_guard || exit 1
	[ "$R_SAME" = "no" ] || fatal "The address $SRC_HOST leads to this very server - the standby and the live server must be different machines. Fix it with: $SELF setup"
	systems_match || fatal "The two servers run different web servers, the site settings cannot be carried over:$SYS_DIFF"
	[ "$R_RSYNC" = "yes" ] || fatal "There is no rsync on the live server (apt install rsync there)."
	if [ "$DO_DB" = "yes" ] && { [ -z "$R_DUMP" ] || [ -z "$L_SQL" ]; }; then
		warn "The databases will not be copied: mysqldump is missing on the live server or the mysql client is missing here."
	fi
	L_SQL_OK="no"
	if [ -n "$L_SQL" ] && [ "$(lsql -N -B -e 'SELECT 1' 2> /dev/null)" = "1" ]; then L_SQL_OK="yes"; fi

	# the settings of all accounts - in a single transfer
	mkdir -p "$STATE_DIR/stage/raw" "$STATE_DIR/stage/new"
	if ! rsync -a --delete --delete-excluded -e "$RSH_E" \
		--include='/*/' --include='/*/user.conf' --include='/*/web.conf' --include='/*/dns.conf' \
		--include='/*/mail.conf' --include='/*/db.conf' --include='/*/cron.conf' --include='/*/backup-excludes.conf' \
		--include='/*/ssl/' --include='/*/ssl/**' --include='/*/dns/' --include='/*/dns/**' \
		--include='/*/mail/' --include='/*/mail/**' --exclude='*' \
		"$SRC_USER@$SRC_HOST:$R_HESTIA/data/users/" "$STATE_DIR/stage/raw/" >> "$LOG_FILE" 2>&1 < /dev/null; then
		fatal "Could not download the account settings from $SRC_HOST (see $LOG_FILE). Nothing was changed here."
	fi
	users_to_sync
	for u in ${ARGS_USERS[@]+"${ARGS_USERS[@]}"}; do
		if in_list "$u" "${TAKEN_SKIPPED[*]:-}"; then
			warn "The account '$u' has been taken over here and is not copied. To make it a copy again: $SELF standby $u"
		elif ! in_list "$u" "${SYNC_USERS[*]:-}"; then
			warn "The account '$u' does not exist on the live server or is excluded from copying."
		fi
	done
	if [ "${#ARGS_USERS[@]}" -eq 0 ] && [ "${#TAKEN_SKIPPED[@]}" -gt 0 ]; then
		note "Taken over here (not copied): ${TAKEN_SKIPPED[*]}"
	fi
	if [ "${#SYNC_USERS[@]}" -eq 0 ] && [ "${#TAKEN_SKIPPED[@]}" -eq 0 ]; then
		warn "There are no accounts to copy."
	fi
	N_OK=0 N_WARN=0 N_FAIL=0 RESTART_NEEDED="no"
	for u in ${SYNC_USERS[@]+"${SYNC_USERS[@]}"}; do
		sync_user "$u" || rc=1
		# if the connection dropped half way, there is no point in going on
		if [ "$U_RESULT" = "fail" ] && ! rsh true 2> /dev/null < /dev/null; then
			warn "The connection to $SRC_HOST dropped - stopping here. The remaining accounts were not touched."
			rc=2
			break
		fi
	done
	if [ "$RESTART_NEEDED" = "yes" ]; then
		step "Reloading the services"
		for x in v-restart-web-backend v-restart-web v-restart-proxy v-restart-dns v-restart-mail v-restart-cron; do
			hrun "$x" || warn "The service did not reload cleanly: $x returned an error (see $LOG_FILE) - the new settings may not be in effect yet."
		done
	fi
	# accounts that exist here but no longer exist there - they are not deleted, only reported
	if [ "${#ARGS_USERS[@]}" -eq 0 ]; then
		for h in "$STATE_DIR"/digest/*; do
			[ -f "$h" ] || continue
			x="${h##*/}"
			is_taken "$x" && continue
			in_list "$x" "${R_USERS[*]:-}" || warn "The account $x exists here but no longer exists on the live server - not deleting it. If it should go: v-delete-user $x"
		done
	fi
	# the "last run" in the status is a full run only, not a copy of single accounts
	if [ "$DRY" != "yes" ] && [ "${#ARGS_USERS[@]}" -eq 0 ] && [ "$rc" -ne 2 ]; then
		printf 'start=%s\nend=%s\nok=%s\nwarn=%s\nfail=%s\n' "$t0" "$(date +%s)" "$N_OK" "$N_WARN" "$N_FAIL" > "$STATE_DIR/last"
	fi
	info "Done in $(($(date +%s) - t0)) sec: $N_OK ok, $N_WARN with notes, $N_FAIL failed"
	[ "$N_WARN" -gt 0 ] && [ "$rc" -eq 0 ] && rc=1
	problems_flush
	return "$rc"
}
# On scheduled runs: the problems are printed only if they differ from the previous time.
problems_flush() {
	local h x
	[ "$QUIET" = "yes" ] || return 0
	h=$(printf '%s\n' ${PROBLEMS[@]+"${PROBLEMS[@]}"} | sha256sum | cut -d' ' -f1)
	if [ "${#PROBLEMS[@]}" -eq 0 ]; then
		if [ -s "$STATE_DIR/problems" ]; then
			rm -f "$STATE_DIR/problems"
			echo "hestia-standby: the problems from the previous runs are resolved."
		fi
		return 0
	fi
	[ -f "$STATE_DIR/problems" ] && [ "$(cat "$STATE_DIR/problems")" = "$h" ] && return 0
	printf '%s\n' "$h" > "$STATE_DIR/problems"
	echo "hestia-standby on $(hostname): problems while copying from $SRC_HOST" >&2
	for x in "${PROBLEMS[@]}"; do echo "  - $x" >&2; done
	echo "Details: $LOG_FILE and \"$SELF status\". The same message will not be repeated until something changes." >&2
}

#------------------------------- Status ----------------------------------------
timer_minutes() {
	[ -r "$CRON_FILE" ] || return 1
	sed -n 's/^# interval=\([0-9]*\)$/\1/p' "$CRON_FILE" | head -n1
}
do_status() {
	local role now f u t r x age line first m s bad=0
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	role=$(role_get)
	now=$(date +%s)
	printf '%sStandby server - status%s\n' "$C_B" "$C_0"
	case "$role" in
		standby) echo "  Role:      standby (replica) - a copy of $SRC_HOST (since $(role_since))" ;;
		active)
			echo "  Role:      LIVE - this server took over the work on $(role_since)"
			echo "             The sync from $SRC_HOST is stopped. To go back: $SELF standby"
			;;
		*) echo "  Role:      not set up - $SELF setup" ;;
	esac
	if m=$(timer_minutes) && [ -n "$m" ]; then
		echo "  Schedule:  every $m min"
	else
		echo "  Schedule:  none (run by hand) - $SELF timer 15"
	fi
	if [ -f "$STATE_DIR/under-attack" ]; then
		t=$(sed -n 's/^time=//p' "$STATE_DIR/under-attack")
		[[ "$t" =~ ^[0-9]+$ ]] || t="$now"
		echo "  Attack:    ${C_Y}Under Attack was turned on from here${C_0} (in Cloudflare) at $(date -d "@$t" '+%F %H:%M') for:$(awk -F'\t' '$1 == "z" { printf " %s", $3 }' "$STATE_DIR/under-attack")"
		echo "             while it is on there is no automatic takeover; to turn it off: $SELF attack off"
	fi
	if [ -f "$STATE_DIR/freeze" ]; then
		t=$(sed -n 's/^time=//p' "$STATE_DIR/freeze")
		[[ "$t" =~ ^[0-9]+$ ]] || t="$now"
		echo "  Copying:   ${C_R}STOPPED${C_0} at $(date -d "@$t" '+%F %H:%M') - changed page on$(sed -n 's/^sites=//p' "$STATE_DIR/freeze"); to resume: $SELF unfreeze"
		bad=1
	fi
	if [ "$role" = "standby" ] && [ "$AUTO_TAKEOVER" = "yes" ]; then
		t=$(cat "$STATE_DIR/watch.last" 2> /dev/null)
		[[ "$t" =~ ^[0-9]+$ ]] || t=0
		s=$(cat "$STATE_DIR/auto-pause" 2> /dev/null)
		if [[ "$s" =~ ^[0-9]+$ ]] && [ "$now" -lt "$s" ]; then
			echo "  Takeover:  automatic, but ${C_Y}PAUSED until $(date -d "@$s" '+%H:%M')${C_0} - to end the pause: $SELF auto pause 0"
		elif [ "$t" -gt 0 ] && [ $((now - t)) -le 300 ]; then
			echo "  Takeover:  AUTOMATIC after $AUTO_AFTER_MIN min without an answer (last check $(ago $((now - t))))"
		else
			echo "  Takeover:  automatic, but ${C_R}the check is not running${C_0} - see $WATCH_CRON and cron; run: $SELF auto test"
			bad=1
		fi
		if [ -n "$AUTO_USERS" ]; then echo "             only for the accounts: $AUTO_USERS"; fi
		echo "             on: a full outage$([ "$AUTO_ON_ERROR" = "yes" ] && echo ", site errors")$([ "$AUTO_ON_CHANGE" = "yes" ] && echo ", a changed page"); watched content: $(expect_count) sites"
		if [ "$AUTO_UAM" = "yes" ]; then echo "             on an overload (DDoS): turns on Under Attack in Cloudflare"; fi
		x=$(sed -n 's/^downs=//p' "$STATE_DIR/watch" 2> /dev/null)
		if [[ "$x" =~ ^[1-9][0-9]*$ ]]; then
			case "$(sed -n 's/^kind=//p' "$STATE_DIR/watch" 2> /dev/null)" in
				changed) echo "             ${C_Y}changed page on a watched site - $x checks in a row${C_0}" ;;
				degraded) echo "             ${C_Y}the sites on $SRC_HOST do not work while it is alive - $x checks in a row${C_0}" ;;
				*) echo "             ${C_Y}$SRC_HOST does not answer - $x checks in a row${C_0}" ;;
			esac
		fi
	elif [ "$role" = "standby" ]; then
		echo "  Takeover:  by hand ($SELF takeover); automatic: $SELF auto on"
	elif [ "$role" = "active" ] && [ -f "$STATE_DIR/auto-took" ]; then
		echo "             The takeover was automatic; you will be told when $SRC_HOST answers again."
	fi
	if [ "$role" = "standby" ]; then
		if [ -f "$STATE_DIR/unreachable" ]; then
			echo "  Link:      ${C_R}DOWN since $(date -d "@$(file_num "$STATE_DIR/unreachable")" '+%F %H:%M')${C_0} (as of the last run)"
			bad=1
		fi
		if [ -r "$STATE_DIR/last" ]; then
			t=$(sed -n 's/^end=//p' "$STATE_DIR/last")
			[[ "$t" =~ ^[0-9]+$ ]] || t="$now"
			echo "  Last run:  $(date -d "@$t" '+%F %H:%M') ($(ago $((now - t)))) - $(sed -n 's/^ok=//p' "$STATE_DIR/last") ok, $(sed -n 's/^warn=//p' "$STATE_DIR/last") with notes, $(sed -n 's/^fail=//p' "$STATE_DIR/last") failed"
			s=$(sed -n 's/^start=//p' "$STATE_DIR/last")
			[[ "$s" =~ ^[0-9]+$ ]] || s="$t"
			echo "  Lag:       the data here is from $(date -d "@$s" '+%H:%M') ($(ago $((now - s))))"
			if [ -n "$m" ] && [ $((now - t)) -gt $((m * 60 * 3 + 600)) ]; then
				echo "             ${C_Y}According to the schedule it should have run more recently - check cron and $LOG_FILE${C_0}"
				bad=1
			fi
		else
			echo "  Last run:  no copy has been made yet - $SELF sync"
		fi
	fi
	echo
	printf '  %s%s%s\n' "$(pad "ACCOUNT" 24)" "$(pad "GOOD COPY" 18)" "STATE"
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
		age="none"
		t=$(file_num "$f.ok")
		[ "$t" -gt 0 ] && age=$(ago $((now - t)))
		if is_taken "$u"; then
			printf '  %s%s%s\n' "$(pad "$u" 24)" "$(pad "$age" 18)" "${C_B}TAKEN OVER HERE${C_0} at $(taken_since "$u") - works on this server, not copied"
			continue
		fi
		case "$r" in
			ok) x="${C_G}ok${C_0}" ;;
			warn) x="${C_Y}with notes${C_0}" ;;
			*)
				x="${C_R}FAILED${C_0}"
				bad=1
				;;
		esac
		printf '  %s%s%s\n' "$(pad "$u" 24)" "$(pad "$age" 18)" "$x"
		tail -n +3 "$f" | while IFS= read -r line; do printf '      - %s\n' "$line"; done
	done
	[ "$first" = "yes" ] && echo "  (no accounts have been copied yet)"
	return "$bad"
}

#--------------------------------- Schedule ------------------------------------
do_timer() {
	local arg="${1:-}" expr="" m
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	if [ "$arg" = "off" ]; then
		if [ -e "$CRON_FILE" ]; then
			rm -f "$CRON_FILE" && ok "The schedule is stopped ($CRON_FILE was removed)."
		else
			echo "  There is no schedule."
		fi
		return 0
	fi
	if [ -z "$arg" ]; then
		if m=$(timer_minutes) && [ -n "$m" ]; then echo "  The schedule is every $m min ($CRON_FILE)."; else echo "  There is no schedule. Example: $SELF timer 15"; fi
		return 0
	fi
	[[ "$arg" =~ ^[0-9]{1,4}$ ]] || die "Expected minutes or off, e.g.: $SELF timer 15"
	arg=$((10#$arg))
	if [ "$arg" -ge 1 ] && [ "$arg" -lt 60 ] && [ $((60 % arg)) -eq 0 ]; then
		expr="*/$arg * * * *"
	elif [ "$arg" -eq 60 ]; then
		expr="7 * * * *"
	elif [ "$arg" -gt 60 ] && [ "$arg" -le 1440 ] && [ $((arg % 60)) -eq 0 ] && [ $((24 % (arg / 60))) -eq 0 ]; then
		if [ "$arg" -eq 1440 ]; then expr="7 3 * * *"; else expr="7 */$((arg / 60)) * * *"; fi
	else
		die "Allowed values: 1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60, 120, 180, 240, 360, 480, 720, 1440 minutes."
	fi
	[ "$(role_get)" = "standby" ] || die "A schedule only makes sense on a standby server (the role now is: $(role_get))."
	case "$SELF" in
		/tmp/* | /var/tmp/* | /dev/*) die "The script is in a temporary folder ($SELF) - move it e.g. to /usr/local/sbin and run again." ;;
	esac
	[[ "$SELF" =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "The path to the script ($SELF) has a space or a special character and cron will not run it - move it e.g. to /usr/local/sbin."
	{
		echo "# hestia-standby: copying from $SRC_HOST. Created and removed by \"$SELF timer\"."
		echo "# interval=$arg"
		echo "$expr root $SELF sync --quiet"
	} > "$CRON_FILE" || die "Cannot write $CRON_FILE"
	chmod 644 "$CRON_FILE"
	ok "The schedule is on: every $arg min ($CRON_FILE)."
	if [ "$arg" -lt 5 ] && [ "$DB_MIN_INTERVAL" = "0" ]; then
		echo "  When copying this often every changed database is downloaded whole each time. If the databases are"
		echo "  large, limit them in $CONF_FILE, e.g. DB_MIN_INTERVAL=\"5\" (databases - every 5 min at most)."
	fi
	echo "  Problems arrive by mail from cron to root; the status: $SELF status"
}

#------------------------------- Cloudflare ------------------------------------
cf_token_get() {
	local t="" src="typed by hand"
	[ -n "$CF_TOKEN" ] && return 0
	if [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_ENV" ]; then
		t="$CF_TOKEN_ENV"
		src="from the CF_API_TOKEN variable"
	elif [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_FILE" ]; then
		[ -r "$CF_TOKEN_FILE" ] || {
			warn "Cannot read the token file: $CF_TOKEN_FILE"
			return 1
		}
		if [ -n "$(find "$CF_TOKEN_FILE" -maxdepth 0 -perm /077 2> /dev/null)" ]; then
			warn "The file $CF_TOKEN_FILE is readable by other users too - chmod 600 $CF_TOKEN_FILE"
		fi
		IFS= read -r t < "$CF_TOKEN_FILE" || true
		src="from the file $CF_TOKEN_FILE"
	elif [ "$AUTO_MODE" = "yes" ]; then
		warn "No Cloudflare token (the token file is not set or the token in it was rejected)."
		return 1
	else
		echo "  A Cloudflare API token is needed with the permissions Zone -> DNS -> Edit and Zone -> Zone -> Read"
		echo "  (dash.cloudflare.com -> My Profile -> API Tokens -> Create Token)."
		echo "  It is not shown while you type and is not saved anywhere."
		IFS= read -rs -p "  API token: " t || exit 1
		echo
	fi
	t="${t//[[:space:]]/}"
	if ! [[ "$t" =~ ^[A-Za-z0-9._-]{20,}$ ]]; then
		warn "This does not look like a Cloudflare API token."
		CF_ASK="yes"
		return 1
	fi
	CF_TOKEN="$t"
	log "cloudflare: the token is $src"
	return 0
}
# cf_api METHOD PATH [BODY] - the answer stays in $TMPD/cf.json. The token goes to curl
# through its standard input, not as an argument.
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
	[ -n "$CF_ERR" ] || CF_ERR="no answer"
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
				warn "Zone ${CF_ZONE_NAME[$i]}: cannot read the records ($CF_ERR) - skipping it."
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
# the domains on this server (sites with their aliases, mail and DNS domains);
# if CF_USERS is not empty - only those of these accounts
cf_local_domains() {
	local f line d a ismail u
	local -a names=() files=()
	CF_LOCAL=() CF_LMAIL=()
	if [ "${#CF_USERS[@]}" -gt 0 ]; then
		for u in "${CF_USERS[@]}"; do
			files+=("$HESTIA/data/users/$u/web.conf" "$HESTIA/data/users/$u/mail.conf" "$HESTIA/data/users/$u/dns.conf")
		done
	else
		files=("$HESTIA"/data/users/*/web.conf "$HESTIA"/data/users/*/mail.conf "$HESTIA"/data/users/*/dns.conf)
	fi
	for f in "${files[@]}"; do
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
# Does the record with this name move: yes if it is a domain of this server, a service name of
# one (www., ftp., *.), or a mail name of a domain with mail here. Any other subdomain - no.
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
# TXT record (SPF and the like): it moves if it belongs to a domain of this server or sits under one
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
			warn "Working with Cloudflare needs '$c' (apt install curl jq)."
			return 1
		}
	done
}
# Reads the records from Cloudflare and works out which would change from OLD to NEW. Changes nothing.
# Result: CFP_PICK (indexes into CF_R_*), CFP_NEW (the new content), CFP_LEFT (the names that stay).
cf_plan() {
	local old="$1" new="$2" i content newc
	CFP_PICK=() CFP_NEW=() CFP_LEFT=()
	cf_need_tools || return 1
	if ! is_ipv4 "$old" || ! is_ipv4 "$new"; then
		warn "Two valid addresses are needed (old: '$old', new: '$new')."
		return 1
	fi
	if [ "$old" = "$new" ]; then
		warn "The old and the new address are the same ($old)."
		return 1
	fi
	if is_private_ip "$new"; then
		warn "The new address $new is private - Cloudflare cannot reach it. Give the public one with --cf-new-ip."
		return 1
	fi
	cf_token_get || return 1
	step "Reading the zones and the records from Cloudflare"
	if ! cf_load_zones; then
		warn "Cloudflare refused: $CF_ERR"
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
				CFP_PICK+=("$i")
				CFP_NEW+=("$new")
			else
				CFP_LEFT+=("${CF_R_NAME[$i]}")
			fi
		else
			newc=$(replace_ip "$content" "$old" "$new")
			[ "$newc" != "$content" ] || continue
			if cf_txt_local "${CF_R_NAME[$i]}"; then
				CFP_PICK+=("$i")
				CFP_NEW+=("$newc")
			else
				CFP_LEFT+=("${CF_R_NAME[$i]} (TXT)")
			fi
		fi
	done
	return 0
}
# Replaces the address OLD with NEW in Cloudflare for the records of the domains of this server.
# A change starts only after an explicit "yes" to the question below. The only exception
# is automatic takeover (AUTO_MODE) - it is turned on explicitly with "auto on", also after a question,
# and applies only to the pair of addresses confirmed at that time.
cf_switch() {
	local old="$1" new="$2" i c n=0 n_prox=0 n_dir=0 n_txt=0 n_ok=0 shown=0 zi body ufile
	CF_N_OK=0 CF_N_ALL=0
	cf_plan "$old" "$new" || return 1
	local -a pick=("${CFP_PICK[@]}") pnew=("${CFP_NEW[@]}") left=("${CFP_LEFT[@]}")
	n="${#pick[@]}"
	CF_N_ALL="$n"
	echo
	if [ "$n" -eq 0 ]; then
		echo "  There are no records in Cloudflare pointing to $old for the domains of this server - nothing was changed."
		[ "${#left[@]}" -gt 0 ] && echo "  Only records of other domains point to $old: ${left[*]}"
		return 0
	fi
	printf '%sCloudflare change: %s -> %s%s\n' "$C_B" "$old" "$new" "$C_0"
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
	[ "$shown" -gt 30 ] && echo "  ... and $((shown - 30)) more (the full list is in $LOG_FILE)"
	echo
	echo "  A records through Cloudflare: $n_prox - they change at once for all visitors."
	echo "  A records direct (grey cloud - mail, FTP): $n_dir - they take effect when the TTL expires."
	echo "  TXT records that mention the address (SPF): $n_txt"
	if [ "${#left[@]}" -gt 0 ]; then
		echo "  Staying on $old (not domains of this server): ${left[*]:0:12}$([ "${#left[@]}" -gt 12 ] && echo " ...")"
	fi
	if [ "$AUTO_MODE" = "yes" ]; then
		# checked once; on a retry only the records that were not changed are left
		if [ "$AUTO_CONFIRMED" != "yes" ] && ! cf_probe_confirmed; then
			warn "The sites Cloudflare reported an error for are not records pointing to $old - not changing anything."
			return 1
		fi
		AUTO_CONFIRMED="yes"
		log "cloudflare: automatic change $old -> $new ($n records), turned on with \"auto on\""
	elif ! ask_yn "Change these $n records in Cloudflare?" n; then
		echo "  Declined - nothing was changed in Cloudflare."
		log "cloudflare: the change $old -> $new was declined ($n records)"
		return 0
	fi
	ufile="${CF_UFILE:-$STATE_DIR/cloudflare-$(date +%Y%m%d-%H%M%S).log}"
	(
		umask 077
		: >> "$ufile"
	) 2> /dev/null || {
		warn "Cannot write $ufile - without it the change could not be reverted. Nothing was changed."
		return 1
	}
	for i in "${!pick[@]}"; do
		c="${pick[$i]}"
		zi="${CF_R_ZONE[$c]}"
		body=$(jq -cn --arg c "${pnew[$i]}" '{content: $c}')
		if cf_api PATCH "/zones/${CF_ZONE_ID[$zi]}/dns_records/${CF_R_ID[$c]}" "$body"; then
			n_ok=$((n_ok + 1))
			printf '%s\n' "${CF_ZONE_ID[$zi]}$JSEP${CF_R_ID[$c]}$JSEP${CF_R_TYPE[$c]}$JSEP${CF_R_NAME[$c]}$JSEP${CF_R_C64[$c]}$JSEP$(printf '%s' "${pnew[$i]}" | base64 -w0)" >> "$ufile"
			log "cloudflare: changed ${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}"
		else
			warn "${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then
				warn "The token is not allowed to change DNS records (Zone -> DNS -> Edit) - stopping here."
				CF_TOKEN=""
				CF_ASK="yes"
				break
			fi
		fi
	done
	[ -s "$ufile" ] || rm -f "$ufile"
	CF_N_OK="$n_ok"
	if [ "$n_ok" -eq "$n" ]; then
		ok "Changed $n_ok records: $old -> $new"
	else
		warn "Changed $n_ok of $n records - see the messages above. Run again: $SELF takeover"
	fi
	[ "$n_ok" -gt 0 ] && echo "  To revert this change: $SELF cf-undo"
	return 0
}
# Reverts the last change in Cloudflare. A record changed by someone else in the meantime is left alone.
cf_undo() {
	local f="" x zid rid type name o64 n64 old new cur n=0 n_ok=0 n_skip=0
	cf_need_tools || return 1
	for x in "$STATE_DIR"/cloudflare-*.log; do [ -f "$x" ] && f="$x"; done
	if [ -z "$f" ]; then
		echo "  There is no recorded Cloudflare change to revert."
		return 0
	fi
	n=$(grep -c . "$f")
	echo "  The last change is in the file ${f##*/}: $n records."
	while IFS="$JSEP" read -r zid rid type name o64 n64; do
		printf '  %-4s %s\n' "$type" "$name"
	done < <(head -n 30 "$f")
	[ "$n" -gt 30 ] && echo "  ... and $((n - 30)) more"
	cf_token_get || return 1
	if ! ask_yn "Revert these $n records to their previous content?" n; then
		echo "  Declined - nothing was changed in Cloudflare."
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
			echo "  $type $name: it was changed in the meantime - leaving it alone"
			continue
		fi
		if cf_api PATCH "/zones/$zid/dns_records/$rid" "$(jq -cn --arg c "$old" '{content: $c}')" < /dev/null; then
			n_ok=$((n_ok + 1))
			log "cloudflare: reverted $type $name"
		else
			warn "$type $name: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then break; fi
		fi
	done < "$f"
	if [ $((n_ok + n_skip)) -eq "$n" ]; then
		mv -f "$f" "$f.undone"
		ok "Reverted $n_ok records$([ "$n_skip" -gt 0 ] && printf ', %s skipped' "$n_skip")."
	else
		warn "Reverted $n_ok of $n records - the file stays, run again: $SELF cf-undo"
	fi
}

do_cf_undo() {
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	tmp_dir
	cf_undo
}

#----------------------- Accounts and the picker menu ---------------------------
# An account taken over here separately works on this server and is not copied from the other one. The rest are copies.
is_taken() { [ -f "$STATE_DIR/taken/$1" ]; }
taken_users() {
	local f
	for f in "$STATE_DIR"/taken/*; do
		[ -f "$f" ] && printf '%s\n' "${f##*/}"
	done
	return 0
}
taken_since() {
	local t
	t=$(cat "$STATE_DIR/taken/$1" 2> /dev/null)
	if [[ "$t" =~ ^[0-9]+$ ]]; then date -d "@$t" '+%F %H:%M'; else printf '?'; fi
}
# the accounts that have a good copy here
copied_users() {
	local f u
	for f in "$STATE_DIR"/status/*.ok; do
		[ -f "$f" ] || continue
		u="${f##*/}"
		u="${u%.ok}"
		[ -d "$HESTIA/data/users/$u" ] && printf '%s\n' "$u"
	done
	return 0
}
user_label() {
	local u="$1" t
	if is_taken "$u"; then
		printf '%s  (taken over here at %s)' "$u" "$(taken_since "$u")"
	elif [ -r "$STATE_DIR/status/$u.ok" ]; then
		t=$(cat "$STATE_DIR/status/$u.ok")
		[[ "$t" =~ ^[0-9]+$ ]] || t=0
		printf '%s  (copy from %s)' "$u" "$(ago $(($(date +%s) - t)))"
	else
		printf '%s' "$u"
	fi
}
# Picker menu for accounts: pick_users "title" account... -> the chosen ones are in PICKED.
# Returns 1 on cancel (empty answer).
pick_users() {
	local title="$1" ans tok="" i a b good
	shift
	local -a all=("$@") toks=()
	local -A seen=()
	PICKED=()
	[ "${#all[@]}" -gt 0 ] || return 1
	echo "  $title"
	for i in "${!all[@]}"; do
		printf '   %2d) %s\n' "$((i + 1))" "$(user_label "${all[$i]}")"
	done
	while :; do
		read -r -p "  Choice - numbers or names separated by spaces, 2-5 for a range, a = all, empty = cancel: " ans || exit 1
		ans="${ans//,/ }"
		[ -n "${ans// /}" ] || return 1
		PICKED=() seen=() good="yes"
		read -ra toks <<< "$ans"
		for tok in "${toks[@]}"; do
			# an exact account name wins - there may be an account called "all" or one made of digits only
			a=0 b=0
			for i in "${!all[@]}"; do
				if [ "${all[$i]}" = "$tok" ]; then a=$((i + 1)) b=$((i + 1)); fi
			done
			if [ "$a" -gt 0 ]; then
				:
			elif [[ "$tok" =~ ^(a|all)$ ]]; then
				a=1 b="${#all[@]}"
			elif [[ "$tok" =~ ^([0-9]{1,4})-([0-9]{1,4})$ ]]; then
				a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]}))
			elif [[ "$tok" =~ ^[0-9]{1,4}$ ]]; then
				a=$((10#$tok)) b=$((10#$tok))
			fi
			if [ "$a" -lt 1 ] || [ "$b" -gt "${#all[@]}" ] || [ "$a" -gt "$b" ]; then
				good="no"
				break
			fi
			for ((i = a; i <= b; i++)); do
				[ -n "${seen[${all[$((i - 1))]}]:-}" ] && continue
				seen[${all[$((i - 1))]}]=1
				PICKED+=("${all[$((i - 1))]}")
			done
		done
		[ "$good" = "yes" ] && [ "${#PICKED[@]}" -gt 0 ] && return 0
		echo "  Did not understand '$tok' - the numbers go from 1 to ${#all[@]}."
	done
}
# Asks for the scope: the whole server or chosen accounts. The result is in SCOPE (all or users)
# and PICKED. Returns 1 on cancel.
ask_scope() {
	local q="$1" ans
	shift
	SCOPE="all" PICKED=()
	echo "  $q"
	echo "   1) The whole server (all accounts)"
	echo "   2) Only chosen accounts"
	echo "   0) Cancel"
	while :; do
		read -r -p "  Choice [1]: " ans || exit 1
		case "${ans:-1}" in
			1) return 0 ;;
			2)
				pick_users "Accounts:" "$@" || return 1
				SCOPE="users"
				return 0
				;;
			0) return 1 ;;
		esac
	done
}
# The account becomes a copy again: its cron jobs here stop, and its settings and databases are
# applied afresh on the next copy.
user_to_standby() {
	local u="$1" f="$HESTIA/data/users/$1/cron.conf" x
	rm -f "$STATE_DIR/taken/$u"
	if [ -f "$f" ]; then
		sed -i "s/ SUSPENDED='no'/ SUSPENDED='yes'/" "$f" && hrun v-rebuild-cron-jobs "$u"
	fi
	rm -f "$STATE_DIR/digest/$u" "$STATE_DIR/failed/$u" "$STATE_DIR/partial/$u"
	for x in "$STATE_DIR/db/$u"/*.sha "$STATE_DIR/db/$u"/*.fp "$STATE_DIR/db/$u"/*.rts "$STATE_DIR/db/$u"/*.full "$STATE_DIR/db/$u"/*.time; do
		[ -f "$x" ] && rm -f "$x"
	done
	grep -qxF -- "$u" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$u" >> "$STATE_DIR/adopted"
	return 0
}

#--------------------------- Automatic takeover --------------------------------
# It is off until you turn it on with "auto on". Then cron runs "watch" every minute.
# The live server counts as down only if it does not answer from three sides at once:
# its SSH port, its web ports and Cloudflare (errors 521/522/523 for its sites).
# This way a broken link between the two servers alone does not lead to a takeover.

tcp_open() { timeout 8 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2> /dev/null; }

# Fetches the page of SITE[/path]: the headers go to $3, the body to $4. Mode ($1):
#   cf     through Cloudflare, the way visitors see it
#   local  straight from this server - the same name, but to its own addresses
# Returns curl's exit code.
probe_fetch() {
	local mode="$1" spec="$2" hdr="$3" body="$4" host path rc=7 ip
	local -a args=()
	host="${spec%%/*}"
	path="/"
	[[ "$spec" == */* ]] && path="/${spec#*/}"
	path+="?hsb=$RANDOM$RANDOM"
	: > "$hdr"
	: > "$body"
	args=(-s -o "$body" -D "$hdr" --compressed --max-filesize 3000000 --connect-timeout 10 -A "Mozilla/5.0 (compatible; hestia-standby)")
	if [ "$mode" = "local" ]; then
		args+=(--max-time 30)
		if [ -n "$AUTO_LOCAL_BASE" ]; then
			curl "${args[@]}" -H "Host: $host" "$AUTO_LOCAL_BASE$path" 2> /dev/null
			return $?
		fi
		# straight to this server: through a proxy set in the environment (https_proxy) the request would go elsewhere
		args+=(--noproxy "$host")
		for ip in "${!L_IPNAT[@]}"; do
			curl "${args[@]}" -k --resolve "$host:443:$ip" "https://$host$path" 2> /dev/null
			rc=$?
			# once there is an answer it counts - even if the body was cut off or is larger than allowed
			if [ "$rc" -eq 0 ] || grep -q '^HTTP/' "$hdr"; then return "$rc"; fi
			# no HTTPS on this address - HTTP is tried too
			curl "${args[@]}" --resolve "$host:80:$ip" "http://$host$path" 2> /dev/null
			rc=$?
			if [ "$rc" -eq 0 ] || grep -q '^HTTP/' "$hdr"; then return "$rc"; fi
		done
		return "$rc"
	fi
	# a 522 arrives only after about 20 seconds, and a 524 (the server is silent) after about 100
	args+=(--max-time 110)
	if [ -n "$AUTO_PROBE_BASE" ]; then
		curl "${args[@]}" -H "Host: $host" "$AUTO_PROBE_BASE$path" 2> /dev/null
		return $?
	fi
	curl "${args[@]}" "https://$host$path" 2> /dev/null
	rc=$?
	# if the local DNS does not lead to Cloudflare (e.g. bind on this server), the address is asked from Cloudflare itself
	if [ "$rc" -ne 28 ] && ! grep -qi '^cf-ray:' "$hdr"; then
		: > "$hdr"
		: > "$body"
		curl "${args[@]}" --doh-url https://1.1.1.1/dns-query "https://$host$path" 2> /dev/null
		rc=$?
	fi
	return "$rc"
}
# Judges the answer and prints "verdict code":
#   up       the page came from the server itself (and the expected text is in it)
#   changed  it came, but the expected text is missing - the page has been changed
#   down     Cloudflare reports that it cannot reach the server (521, 522, 523)
#   error    the server answers with an error (5xx) or Cloudflare gets no usable answer from it (520, 524-526)
#   unknown  cannot tell: no answer, the answer did not come through Cloudflare, Cloudflare itself
#            answered (bot check, cache, redirect, an error of its own) or the code is a different one
probe_class() {
	local mode="$1" hdr="$2" body="$3" expect="$4" h code cache
	h=$(tr -d '\r' < "$hdr" 2> /dev/null)
	# the last status line - a proxy answer or "100 Continue" may come before it
	code=$(sed -n 's/^HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' <<< "$h" | tail -n1)
	if [ -z "$code" ]; then
		echo "unknown 000"
		return 0
	fi
	if [ "$mode" = "cf" ]; then
		if ! grep -qi '^cf-ray:' <<< "$h"; then
			echo "unknown $code"
			return 0
		fi
		case "$code" in
			521 | 522 | 523)
				echo "down $code"
				return 0
				;;
			520 | 524 | 525 | 526)
				echo "error $code"
				return 0
				;;
			527 | 528 | 529 | 530)
				echo "unknown $code"
				return 0
				;;
		esac
		if [[ "$code" =~ ^5[0-9][0-9]$ ]]; then
			# an error page written by Cloudflare itself: 502 and 504 still mean that the server does not answer
			# properly; the others are its own errors and say nothing about the server
			if grep -qi '^cf-error-type:' <<< "$h"; then
				case "$code" in
					502 | 504) echo "error $code" ;;
					*) echo "unknown $code" ;;
				esac
				return 0
			fi
			if [[ "$code" =~ ^(500|503)$ ]] && grep -qiE 'cloudflare-nginx|cf-error-details|Cloudflare Ray ID' "$body" 2> /dev/null; then
				echo "unknown $code"
				return 0
			fi
			echo "error $code"
			return 0
		fi
		cache=$(sed -n 's/^[Cc][Ff]-[Cc]ache-[Ss]tatus: *//p' <<< "$h" | tail -n1)
		if grep -qi '^cf-mitigated:' <<< "$h" || [[ "${cache^^}" =~ ^(HIT|STALE|UPDATING)$ ]]; then
			echo "unknown $code"
			return 0
		fi
	elif [[ "$code" =~ ^5[0-9][0-9]$ ]]; then
		echo "error $code"
		return 0
	fi
	if ! [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
		echo "unknown $code"
		return 0
	fi
	if [ -n "$expect" ] && ! LC_ALL=C grep -qF -- "$expect" "$body" 2> /dev/null; then
		echo "changed $code"
		return 0
	fi
	echo "up $code"
}
# If the page did not arrive whole (cut off or over the allowed size), a missing text does not mean it was changed.
probe_cut() {
	local res code
	read -r res code
	if [ "$res" = "changed" ] && [ "$1" -ne 0 ]; then res="unknown"; fi
	echo "$res $code"
}
# cf_probe SITE [expected text] - the way visitors see it; local_probe - from this server
cf_probe() {
	local f="$TMPD/pf.$BASHPID" rc
	probe_fetch cf "$1" "$f.h" "$f.b" > /dev/null
	rc=$?
	probe_class cf "$f.h" "$f.b" "${2:-}" | probe_cut "$rc"
	rm -f "$f.h" "$f.b"
}
local_probe() {
	local f="$TMPD/pl.$BASHPID" rc
	probe_fetch local "$1" "$f.h" "$f.b" > /dev/null
	rc=$?
	probe_class local "$f.h" "$f.b" "${2:-}" | probe_cut "$rc"
	rm -f "$f.h" "$f.b"
}
# the page title - a handy text to watch: it usually disappears when a page is replaced
page_title() {
	local t
	t=$(LC_ALL=C tr '\r\n\t' '   ' < "$1" 2> /dev/null \
		| LC_ALL=C sed -n '/<title/I{ s/<\/title>.*//I; s/.*<title[^>]*>//I; s/^ *//; s/ *$//; p }' | head -c 600)
	# at most 80 characters (not bytes - so that a letter is not cut in half)
	t=$(
		LC_ALL=C.UTF-8
		printf '%s' "${t:0:80}"
	)
	# if the title spans several lines it cannot be searched for in the page like this - then no suggestion
	if [ -n "$t" ] && LC_ALL=C grep -qF -- "$t" "$1" 2> /dev/null; then printf '%s' "$t"; fi
	return 0
}
# on how many sites the content is watched
expect_count() {
	local n=0
	[ -s "$STATE_DIR/auto-expect" ] && n=$(grep -c . "$STATE_DIR/auto-expect")
	printf '%s' "$n"
}
# the text that must be present on the page of this site (empty = not watched)
expect_for() {
	local x
	[ -r "$STATE_DIR/auto-expect" ] || return 0
	x=$(awk -F'\t' -v s="$1" '$1 == s { print $2; exit }' "$STATE_DIR/auto-expect")
	[ -n "$x" ] && printf '%s' "$x" | base64 -d 2> /dev/null
	return 0
}

# Does the live server answer. The checks run at the same time. The verdict is in H_VERDICT:
#   up        it answers - at least one of the watched sites comes through Cloudflare as it should
#   down      neither the SSH port nor the web ports answer, and Cloudflare cannot reach it either
#   degraded  the server is alive but its sites do not work (Cloudflare cannot reach them or they return an error)
#   changed   the page of a watched site has been changed - the expected text is missing
#   unknown   not visible from here and Cloudflare says nothing - this server may be the one without network
health_check() {
	local d p i=0 j res code n_up=0 n_down=0 n_err=0 n_chg=0
	local -a ports=() probes=() names=()
	H_SSH="no" H_WEB="no" H_CF="" H_BAD="" H_CHG="" H_VERDICT="unknown"
	tmp_dir
	rm -f "$TMPD"/hc.*
	IFS=' ' read -ra ports <<< "$AUTO_WEB_PORTS"
	IFS=' ' read -ra probes <<< "$AUTO_PROBES"
	(tcp_open "$SRC_HOST" "$SRC_PORT" && : > "$TMPD/hc.ssh") &
	for p in ${ports[@]+"${ports[@]}"}; do
		[[ "$p" =~ ^[0-9]{1,5}$ ]] || continue
		(tcp_open "${SRC_PUBLIC_IP:-$SRC_HOST}" "$p" && : > "$TMPD/hc.web") &
	done
	for d in ${probes[@]+"${probes[@]}"}; do
		[[ "$d" =~ $RE_PROBE ]] || continue
		names+=("$d")
		(cf_probe "$d" "$(expect_for "$d")" > "$TMPD/hc.p$i") &
		i=$((i + 1))
	done
	wait
	[ -e "$TMPD/hc.ssh" ] && H_SSH="yes"
	[ -e "$TMPD/hc.web" ] && H_WEB="yes"
	for j in "${!names[@]}"; do
		res="unknown" code="000"
		[ -s "$TMPD/hc.p$j" ] && read -r res code < "$TMPD/hc.p$j"
		case "$res" in
			up) n_up=$((n_up + 1)) ;;
			down)
				n_down=$((n_down + 1))
				H_BAD+=" ${names[$j]}"
				;;
			error)
				n_err=$((n_err + 1))
				H_BAD+=" ${names[$j]}"
				;;
			changed)
				n_chg=$((n_chg + 1))
				H_BAD+=" ${names[$j]}"
				H_CHG+=" ${names[$j]}"
				code="changed"
				;;
		esac
		H_CF+=" ${names[$j]}=$code"
	done
	if [ "$n_chg" -gt 0 ]; then
		H_VERDICT="changed"
	elif [ "$n_up" -gt 0 ]; then
		H_VERDICT="up"
	elif [ "$n_down" -gt 0 ] && [ "$n_err" -eq 0 ] && [ "$H_SSH" = "no" ] && [ "$H_WEB" = "no" ]; then
		H_VERDICT="down"
	elif [ "$n_down" -gt 0 ] || [ "$n_err" -gt 0 ]; then
		H_VERDICT="degraded"
	elif [ "$H_SSH" = "yes" ] || [ "$H_WEB" = "yes" ]; then
		H_VERDICT="up"
	fi
	return 0
}

# For automatic takeover: at least one of the sites the check found a problem with
# must really be a record pointing to the old address - otherwise the problem is not on this server.
cf_probe_confirmed() {
	local d h i c
	for d in $H_BAD; do
		h=$(to_idn "${d%%/*}")
		for i in "${!CFP_PICK[@]}"; do
			c="${CFP_PICK[$i]}"
			[ "${CF_R_TYPE[$c]}" = "A" ] && [ "${CF_R_PROX[$c]}" = "true" ] && [ "$(to_idn "${CF_R_NAME[$c]}")" = "$h" ] && return 0
		done
	done
	return 1
}

# The load of the live server when it is alive: "load cores connections-to-the-web-ports".
# Empty if it cannot be read. The connection is opened beforehand (not from here - this function is
# called in a subshell and a connection opened in it would be left hanging).
remote_load() {
	if [ -n "$R_LOADCMD" ]; then
		bash -c "$R_LOADCMD" 2> /dev/null
		return 0
	fi
	[ "$MASTER_UP" = "yes" ] || return 0
	# shellcheck disable=SC2016
	timeout 25 ssh "${SSH_OPTS[@]}" "$SRC_USER@$SRC_HOST" \
		'echo "$(cut -d" " -f1 /proc/loadavg) $(nproc) $(ss -Hnt state established "( sport = :80 or sport = :443 )" 2> /dev/null | wc -l)"' 2> /dev/null < /dev/null | tail -n1
	return 0
}
# Is the live server overloaded: a load of at least AUTO_LOAD_FACTOR times the cores (and at least 8) or at least
# AUTO_MAX_CONNS open connections to its web ports. The numbers stay in OVL_*; within one check
# it is read only once.
overload_now() {
	local load cores conns
	if [ -n "$OVL_STATE" ]; then
		[ "$OVL_STATE" = "yes" ]
		return
	fi
	OVL_STATE="no"
	[ -n "$R_LOADCMD" ] || ssh_open
	read -r load cores conns <<< "$(remote_load)"
	load="${load%%.*}"
	if ! [[ "$load" =~ ^[0-9]+$ ]] || ! [[ "$cores" =~ ^[0-9]+$ ]] || ! [[ "$conns" =~ ^[0-9]+$ ]]; then return 1; fi
	OVL_LOAD="$load" OVL_CORES="$cores" OVL_CONNS="$conns"
	log "watch: load on $SRC_HOST: $load with $cores cores, $conns connections to the web ports"
	if { [ "$load" -ge $((cores * AUTO_LOAD_FACTOR)) ] && [ "$load" -ge 8 ]; } || [ "$conns" -ge "$AUTO_MAX_CONNS" ]; then
		OVL_STATE="yes"
		return 0
	fi
	return 1
}
# Before taking over by itself: does it make sense. On refusal the reason is left in PRE_REASON.
auto_precheck() {
	local cls="$1" d res code n_ok=0 bad=""
	local -a probes=()
	PRE_REASON="" PRE_OK=0 PRE_ALL=0
	IFS=' ' read -ra probes <<< "$AUTO_PROBES"
	# 1) the watched sites must work on this server - otherwise the takeover does not help
	for d in ${probes[@]+"${probes[@]}"}; do
		[[ "$d" =~ $RE_PROBE ]] || continue
		read -r res code < <(local_probe "$d" "$(expect_for "$d")")
		PRE_ALL=$((PRE_ALL + 1))
		if [ "$res" = "up" ]; then
			n_ok=$((n_ok + 1))
		else
			bad+=" $d=$res/$code"
		fi
	done
	PRE_OK="$n_ok"
	log "watch: $n_ok of the watched sites work on this server; not working:${bad:- -}"
	if [ "$cls" = "down" ]; then
		if [ "$n_ok" -eq 0 ]; then
			PRE_REASON="the watched sites do not work on this server either ($bad ) - a takeover will not help"
			return 1
		fi
	else
		for d in $H_BAD; do
			if [[ "$bad" == *" $d="* ]]; then
				if [ "$cls" = "changed" ]; then
					PRE_REASON="the page is not what it should be in the copy here either ($bad ) - the change has already been copied, a restore from backup is needed"
				else
					PRE_REASON="the same sites do not work on this server either ($bad ) - the error is in the copy here too, a takeover will not help"
				fi
				return 1
			fi
		done
	fi
	# 2) a live but overloaded server (e.g. a DDoS through Cloudflare): a takeover would move the load here
	if [ "$cls" = "degraded" ] && [ "$H_SSH" = "yes" ] && overload_now; then
		PRE_REASON="the server is alive but overloaded (load $OVL_LOAD with $OVL_CORES cores, $OVL_CONNS connections to the web ports) - this looks like an overload or a DDoS, and a takeover would move the same traffic here. If it is an attack through Cloudflare, turn on Under Attack mode there: $SELF attack on"
		return 1
	fi
	return 0
}

#--------------------------- Under Attack in Cloudflare -------------------------
# "I'm Under Attack" mode stops an attack that comes through Cloudflare right there: every visitor
# passes a check in the browser. It is turned on for the zones that have a record through Cloudflare to the live
# server; the previous setting is remembered so that "attack off" can put it back.

# was this confirmed too when turning it on ("auto on"): armed_has error | change | attack
armed_has() { [[ " $(sed -n 's/^on=//p' "$STATE_DIR/auto-armed" 2> /dev/null) " == *" $1 "* ]]; }
# The zones it applies to: their indexes (into CF_ZONE_*) stay in UAM_Z. Returns 1 on failure.
uam_zones() {
	local i content
	local -A seen=()
	UAM_Z=()
	cf_need_tools || return 1
	if ! is_ipv4 "$SRC_PUBLIC_IP"; then
		warn "The public address of the live server is not set - run: $SELF setup"
		return 1
	fi
	cf_token_get || return 1
	step "Reading the zones and the records from Cloudflare"
	if ! cf_load_zones; then
		warn "Cloudflare refused: $CF_ERR"
		CF_TOKEN=""
		CF_ASK="yes"
		return 1
	fi
	cf_load_records
	CF_USERS=()
	cf_local_domains
	for i in "${!CF_R_ID[@]}"; do
		[ "${CF_R_TYPE[$i]}" = "A" ] && [ "${CF_R_PROX[$i]}" = "true" ] || continue
		content=$(printf '%s' "${CF_R_C64[$i]}" | base64 -d 2> /dev/null)
		[ "$content" = "$SRC_PUBLIC_IP" ] || continue
		cf_moves "${CF_R_NAME[$i]}" || continue
		[ -n "${seen[${CF_R_ZONE[$i]}]:-}" ] && continue
		seen[${CF_R_ZONE[$i]}]=1
		UAM_Z+=("${CF_R_ZONE[$i]}")
	done
	return 0
}
# Turns on Under Attack for the zones in UAM_Z and remembers their previous setting. UAM_N holds for how many
# zones it was turned on now, UAM_NAMES their names. Returns 1 if it was not turned on for any and was not
# on anywhere; the reason is in UAM_ERR.
uam_on() {
	local zi prev have=0 t id rest f="$STATE_DIR/under-attack"
	UAM_N=0 UAM_NAMES="" UAM_ERR=""
	if [ "${#UAM_Z[@]}" -eq 0 ]; then
		UAM_ERR="there are no zones with records through Cloudflare to $SRC_PUBLIC_IP"
		return 1
	fi
	: > "$TMPD/uam.new"
	for zi in "${UAM_Z[@]}"; do
		if ! cf_api GET "/zones/${CF_ZONE_ID[$zi]}/settings/security_level"; then
			UAM_ERR="${CF_ZONE_NAME[$zi]}: $CF_ERR"
			log "under-attack: cannot read the setting of ${CF_ZONE_NAME[$zi]}: $CF_ERR"
			continue
		fi
		prev=$(jq -r '.result.value // empty' "$TMPD/cf.json" 2> /dev/null)
		if [ "$prev" = "under_attack" ]; then
			have=$((have + 1))
			continue
		fi
		if ! [[ "$prev" =~ ^[a-z_]{1,40}$ ]]; then
			UAM_ERR="${CF_ZONE_NAME[$zi]}: unexpected answer"
			continue
		fi
		if cf_api PATCH "/zones/${CF_ZONE_ID[$zi]}/settings/security_level" '{"value":"under_attack"}'; then
			printf 'z\t%s\t%s\t%s\n' "${CF_ZONE_ID[$zi]}" "${CF_ZONE_NAME[$zi]}" "$prev" >> "$TMPD/uam.new"
			UAM_N=$((UAM_N + 1))
			UAM_NAMES+=" ${CF_ZONE_NAME[$zi]}"
			log "under-attack: turned on for ${CF_ZONE_NAME[$zi]} (was $prev)"
		else
			UAM_ERR="${CF_ZONE_NAME[$zi]}: $CF_ERR"
			log "under-attack: could not turn it on for ${CF_ZONE_NAME[$zi]}: $CF_ERR"
		fi
	done
	if [ "$UAM_N" -eq 0 ]; then
		if [ "$have" -gt 0 ] && [ -z "$UAM_ERR" ]; then return 0; fi
		[ -n "$UAM_ERR" ] || UAM_ERR="there is no zone to turn it on for"
		return 1
	fi
	# if it was already turned on from here, the time and what was remembered stay, and the new zones are added
	if [ ! -f "$f" ]; then
		t=$(date +%s)
		(
			umask 077
			printf 'time=%s\nremind=%s\ncheck=%s\n' "$t" "$t" "$t" > "$f"
		)
	fi
	# a zone that was already remembered is written anew, not a second time: what counts is the setting from before
	# this turn-on (in the meantime it may have been changed by hand in Cloudflare)
	while IFS=$'\t' read -r _ id rest; do
		awk -F'\t' -v id="$id" '!($1 == "z" && $2 == id)' "$f" > "$TMPD/uam.old"
		cat "$TMPD/uam.old" > "$f"
		printf 'z\t%s\t%s\n' "$id" "$rest" >> "$f"
	done < "$TMPD/uam.new"
	return 0
}
# Puts back the previous setting of the zones for which Under Attack was turned on from here. UAM_N - for how many,
# UAM_SKIP - how many had already been changed in Cloudflare and were left alone. Returns 1 if it did not
# work for some zone; that one stays remembered.
uam_off() {
	local id name prev cur bad=0 f="$STATE_DIR/under-attack"
	UAM_N=0 UAM_SKIP=0 UAM_ERR=""
	awk -F'\t' '$1 != "z"' "$f" > "$TMPD/uam.keep"
	while IFS=$'\t' read -r _ id name prev; do
		if ! [[ "$id" =~ ^[a-f0-9]{32}$ ]] || ! [[ "$prev" =~ ^[a-z_]{1,40}$ ]]; then continue; fi
		# if it was changed by hand in Cloudflare in the meantime, that setting is not overwritten
		cur=""
		if cf_api GET "/zones/$id/settings/security_level"; then
			cur=$(jq -r '.result.value // empty' "$TMPD/cf.json" 2> /dev/null)
		fi
		if [[ "$cur" =~ ^[a-z_]{1,40}$ ]] && [ "$cur" != "under_attack" ]; then
			UAM_SKIP=$((UAM_SKIP + 1))
			log "under-attack: for $name it was already changed in Cloudflare (now: $cur) - leaving it alone"
			continue
		fi
		if cf_api PATCH "/zones/$id/settings/security_level" "{\"value\":\"$prev\"}"; then
			UAM_N=$((UAM_N + 1))
			log "under-attack: turned off for $name (put back: $prev)"
		else
			bad=$((bad + 1))
			UAM_ERR="$name: $CF_ERR"
			printf 'z\t%s\t%s\t%s\n' "$id" "$name" "$prev" >> "$TMPD/uam.keep"
			log "under-attack: could not turn it off for $name: $CF_ERR"
		fi
	done < <(awk -F'\t' '$1 == "z"' "$f")
	if [ "$bad" -eq 0 ]; then
		rm -f "$f"
		return 0
	fi
	cat "$TMPD/uam.keep" > "$f"
	return 1
}
# Is it still on: a zone for which Under Attack was already turned off in Cloudflare itself is forgotten.
# Returns 0 if none is left - then the marker is removed too. Changes nothing in Cloudflare.
uam_check() {
	local id name prev cur still=0 f="$STATE_DIR/under-attack"
	if [ -z "$CF_TOKEN_FILE" ] || [ ! -r "$CF_TOKEN_FILE" ]; then return 1; fi
	cf_need_tools > /dev/null 2>&1 || return 1
	tmp_dir
	AUTO_MODE="yes" CF_ASK="no" CF_TOKEN="" CF_TOKEN_ENV=""
	if ! cf_token_get > /dev/null 2>&1; then
		AUTO_MODE="no"
		return 1
	fi
	awk -F'\t' '$1 != "z"' "$f" > "$TMPD/uam.keep"
	while IFS=$'\t' read -r _ id name prev; do
		[[ "$id" =~ ^[a-f0-9]{32}$ ]] || continue
		cur=""
		if cf_api GET "/zones/$id/settings/security_level"; then
			cur=$(jq -r '.result.value // empty' "$TMPD/cf.json" 2> /dev/null)
		fi
		if [[ "$cur" =~ ^[a-z_]{1,40}$ ]] && [ "$cur" != "under_attack" ]; then
			log "under-attack: for $name it is already off in Cloudflare (now: $cur) - forgetting it"
			continue
		fi
		still=$((still + 1))
		printf 'z\t%s\t%s\t%s\n' "$id" "$name" "$prev" >> "$TMPD/uam.keep"
	done < <(awk -F'\t' '$1 == "z"' "$f")
	AUTO_MODE="no" CF_TOKEN=""
	if [ "$still" -eq 0 ]; then
		rm -f "$f"
		return 0
	fi
	cat "$TMPD/uam.keep" > "$f"
	return 1
}
# Automatic, from the check: the live server is overloaded and this looks like a DDoS through Cloudflare.
auto_uam() {
	local first="$1" mins rc=0 part=""
	mins=$((($(date +%s) - first) / 60))
	if [ -z "$CF_TOKEN_FILE" ] || [ ! -r "$CF_TOKEN_FILE" ]; then
		watch_note "uam-fail" "WARNING" "Overload on $SRC_HOST, but I could NOT turn on Under Attack" \
			"The Cloudflare token file is missing (${CF_TOKEN_FILE:--}). Turn it on by hand in Cloudflare: Security -> Under Attack Mode."
		return 0
	fi
	AUTO_MODE="yes" CF_ASK="no" CF_TOKEN="" CF_TOKEN_ENV=""
	: > "$TMPD/uam.out"
	uam_zones >> "$TMPD/uam.out" 2>&1 || rc=1
	if [ "$rc" -eq 0 ]; then
		uam_on >> "$TMPD/uam.out" 2>&1 || rc=1
	else
		UAM_ERR=$(grep -v '^ *$' "$TMPD/uam.out" | tail -n1 | sed 's/^[ !]*//')
	fi
	AUTO_MODE="no" CF_TOKEN=""
	sed 's/^/under-attack: /' "$TMPD/uam.out" >> "$LOG_FILE"
	if [ "$rc" -ne 0 ]; then
		watch_note "uam-fail" "WARNING" "Overload on $SRC_HOST, but I could NOT turn on Under Attack" \
			"$SRC_HOST is alive, but its sites have not worked for $mins min at a load of $OVL_LOAD with $OVL_CORES cores and $OVL_CONNS connections to the web ports. Under Attack was not turned on: $UAM_ERR. Turn it on by hand in Cloudflare: Security -> Under Attack Mode. Retrying every minute."
		return 0
	fi
	if [ "$UAM_N" -eq 0 ]; then
		watch_note "uam-have" "WARNING" "Overload on $SRC_HOST; Under Attack is already on" \
			"$SRC_HOST is alive, but its sites have not worked for $mins min at a load of $OVL_LOAD with $OVL_CORES cores and $OVL_CONNS connections to the web ports. Under Attack is already on for its zones, so I am not changing anything."
		return 0
	fi
	rm -f "$STATE_DIR/watch"
	if [ -n "$UAM_ERR" ]; then part=" For another zone it did not work ($UAM_ERR) - run: $SELF attack on"; fi
	notify_all "ATTACK" "Overload on $SRC_HOST - I turned on Under Attack in Cloudflare" \
		"$SRC_HOST is alive, but its sites have not worked for $mins min, and the load is $OVL_LOAD with $OVL_CORES cores and $OVL_CONNS connections to the web ports - this looks like a DDoS. I turned on Under Attack for $UAM_N zones:$UAM_NAMES.$part Visitors pass a check in the browser; automated requests to the sites (API, payments, external cron) will not get through. While it is on I cannot see the sites through Cloudflare and there is no automatic takeover. When the attack stops: $SELF attack off (puts back the previous setting)."
	return 0
}
# So that it does not collide with the check run by cron. Taken only after the question to the person, so that
# the check is not held up while waiting for an answer.
watch_lock() {
	exec 8> "$STATE_DIR/watch.lock" || die "Cannot open $STATE_DIR/watch.lock"
	flock -w 150 8 || die "The check run by cron is still going - try again in a minute."
}
# By hand: attack on | off, and without an argument - what the state is.
do_attack() {
	local what="${1:-}" zi t n f
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	config_check
	state_init
	f="$STATE_DIR/under-attack"
	case "$what" in
		"")
			if [ -f "$f" ]; then
				t=$(sed -n 's/^time=//p' "$f")
				[[ "$t" =~ ^[0-9]+$ ]] || t=0
				echo "  Under Attack was turned on from here at $(date -d "@$t" '+%F %H:%M') for:$(awk -F'\t' '$1 == "z" { printf " %s", $3 }' "$f")"
			else
				echo "  Under Attack has not been turned on from here."
			fi
			echo "  Commands: $SELF attack on | off"
			return 0
			;;
		on | off) ;;
		*) die "Expected: $SELF attack on | off" ;;
	esac
	[ -t 0 ] || die "This is done by hand, from a terminal - it asks for confirmation."
	cf_need_tools || exit 1
	local_facts
	tmp_dir
	if [ "$what" = "off" ]; then
		if [ ! -f "$f" ]; then
			echo "  Under Attack has not been turned on from here - there is nothing to put back. If it was turned on by hand, turn it off in Cloudflare."
			return 0
		fi
		n=$(awk -F'\t' '$1 == "z"' "$f" | wc -l)
		echo "  Under Attack was turned on from here for $n zones:$(awk -F'\t' '$1 == "z" { printf " %s", $3 }' "$f")"
		echo "  I will put back the previous setting of each. If the attack is still going on, the sites will be overloaded again."
		ask_yn "Turn off Under Attack for these $n zones?" n || {
			echo "  Declined - nothing was changed."
			return 0
		}
		watch_lock
		if [ ! -f "$f" ]; then
			echo "  In the meantime it was already marked as off - there is nothing to put back."
			return 0
		fi
		cf_token_get || exit 1
		if uam_off; then
			ok "Under Attack is turned off for $UAM_N zones; automatic takeover can see the sites again."
			if [ "$UAM_SKIP" -gt 0 ]; then echo "  For $UAM_SKIP zones the setting had already been changed in Cloudflare - I left it alone."; fi
		else
			err "It is turned off for $UAM_N zones, but not for all ($UAM_ERR). Run again: $SELF attack off"
			return 1
		fi
		return 0
	fi
	[ "$(role_get)" = "standby" ] || die "This works from the standby server, while the records in Cloudflare point to the other one. Here, turn it on directly in Cloudflare."
	uam_zones || exit 1
	n="${#UAM_Z[@]}"
	[ "$n" -gt 0 ] || die "There are no zones in Cloudflare with records through it to $SRC_PUBLIC_IP for the domains on this server."
	echo "  Under Attack will be turned on for $n zones:"
	for zi in "${UAM_Z[@]}"; do
		echo "    ${CF_ZONE_NAME[$zi]}"
	done
	echo "  Every visitor will pass a check in the browser; automated requests to the sites (API, payments,"
	echo "  external cron) will not get through. While it is on, automatic takeover cannot see the sites and is suspended."
	ask_yn "Turn on Under Attack for these $n zones?" n || {
		echo "  Declined - nothing was changed."
		return 0
	}
	watch_lock
	if uam_on; then
		if [ "$UAM_N" -gt 0 ]; then
			ok "Under Attack is turned on for $UAM_N zones. To turn it off: $SELF attack off"
			if [ -n "$UAM_ERR" ]; then warn "For another zone it did not work: $UAM_ERR - run again: $SELF attack on"; fi
		else
			echo "  Under Attack was already on for these zones - nothing was changed."
		fi
	else
		err "Under Attack was not turned on: $UAM_ERR. A token with the permission Zone -> Zone Settings -> Edit is needed."
		return 1
	fi
	return 0
}

# Stops copying: the page of a watched site has been changed and the next copy would overwrite
# the clean copy here. It is resumed only by hand, with "unfreeze".
freeze_set() {
	local sites="$1" t=0 when="?"
	[ -f "$STATE_DIR/freeze" ] && return 0
	printf 'time=%s\nsites=%s\n' "$(date +%s)" "$sites" > "$STATE_DIR/freeze"
	[ -r "$STATE_DIR/last" ] && t=$(sed -n 's/^start=//p' "$STATE_DIR/last")
	[[ "$t" =~ ^[0-9]+$ ]] || t=0
	[ "$t" -gt 0 ] && when=$(date -d "@$t" '+%F %H:%M')
	log "freeze: changed page on$sites - copying is stopped"
	notify_all "WARNING" "Changed page on$sites - copying from $SRC_HOST is stopped" \
		"The text I watch for is no longer on$sites - this may be a hack. Copying from there is stopped so that the copy here is not overwritten (it is from $when). If it is a hack: the copy here can take over - $SELF takeover. If the change is yours: $SELF unfreeze"
}
# Protects the clean copy: nothing is copied while copying is stopped or a watched page has been changed.
sync_guard() {
	local d x res code chg="" p
	[ "$DRY" = "yes" ] && return 0
	if [ ! -f "$STATE_DIR/freeze" ] && [ -s "$STATE_DIR/auto-expect" ]; then
		p=$(cat "$STATE_DIR/auto-pause" 2> /dev/null)
		if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$(date +%s)" -ge "$p" ]; then
			tmp_dir
			while IFS=$'\t' read -r d x; do
				[[ "$d" =~ $RE_PROBE ]] || continue
				read -r res code < <(cf_probe "$d" "$(printf '%s' "$x" | base64 -d 2> /dev/null)")
				[ "$res" = "changed" ] && chg+=" $d"
			done < "$STATE_DIR/auto-expect"
			[ -n "$chg" ] && freeze_set "$chg"
		fi
	fi
	[ -f "$STATE_DIR/freeze" ] || return 0
	log "sync: refused - copying is stopped because of a changed page"
	[ "$QUIET" = "yes" ] && return 1
	err "Copying is stopped: the page on$(sed -n 's/^sites=//p' "$STATE_DIR/freeze") has been changed. The copy here is kept as it was. After you have checked what happened: $SELF unfreeze"
	return 1
}
# Resumes copying that was stopped because of a changed page.
do_unfreeze() {
	local d x res code drop="" t
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	if [ ! -f "$STATE_DIR/freeze" ]; then
		echo "  Copying is not stopped."
		return 0
	fi
	[ -t 0 ] || die "This is done by hand, from a terminal - it asks for confirmation."
	lock_take
	local_facts
	tmp_dir
	t=$(sed -n 's/^time=//p' "$STATE_DIR/freeze")
	[[ "$t" =~ ^[0-9]+$ ]] || t=0
	echo "  Copying was stopped at $(date -d "@$t" '+%F %H:%M') because of a changed page on:$(sed -n 's/^sites=//p' "$STATE_DIR/freeze")"
	echo "  If you resume it, the next copy will REPLACE the copy here with the current content from $SRC_HOST."
	echo "  If that server is hacked, clean it first - otherwise the copy here becomes hacked too."
	ask_yn "Are you sure the content on $SRC_HOST is all right?" n || {
		echo "  Declined - copying stays stopped."
		return 0
	}
	# a site whose page is still different is no longer watched - otherwise copying would stop again at once
	if [ -s "$STATE_DIR/auto-expect" ]; then
		: > "$TMPD/expect.keep"
		while IFS=$'\t' read -r d x; do
			[[ "$d" =~ $RE_PROBE ]] || continue
			read -r res code < <(cf_probe "$d" "$(printf '%s' "$x" | base64 -d 2> /dev/null)")
			if [ "$res" = "changed" ]; then
				drop+=" $d"
			else
				printf '%s\t%s\n' "$d" "$x" >> "$TMPD/expect.keep"
			fi
		done < "$STATE_DIR/auto-expect"
		cat "$TMPD/expect.keep" > "$STATE_DIR/auto-expect"
	fi
	rm -f "$STATE_DIR/freeze" "$STATE_DIR/watch"
	log "unfreeze: copying is resumed; no longer watched:${drop:- -}"
	ok "Copying is resumed."
	if [ -n "$drop" ]; then
		echo "  The page on$drop is still without the old text, so it is no longer watched."
		echo "  Set the new text with: $SELF auto on"
	fi
	return 0
}

# How far the counting of failed checks has got
ws_load() {
	local f="$STATE_DIR/watch" v
	WS_FIRST=0 WS_LAST=0 WS_DOWNS=0 WS_KIND="" WS_NOTED=""
	[ -r "$f" ] || return 0
	v=$(sed -n 's/^first=//p' "$f")
	[[ "$v" =~ ^[0-9]+$ ]] && WS_FIRST="$v"
	v=$(sed -n 's/^last=//p' "$f")
	[[ "$v" =~ ^[0-9]+$ ]] && WS_LAST="$v"
	v=$(sed -n 's/^downs=//p' "$f")
	[[ "$v" =~ ^[0-9]+$ ]] && WS_DOWNS="$v"
	v=$(sed -n 's/^kind=//p' "$f")
	[[ "$v" =~ ^(down|degraded|changed)$ ]] && WS_KIND="$v"
	v=$(sed -n 's/^noted=//p' "$f")
	[[ "$v" =~ ^[a-z-]+$ ]] && WS_NOTED="$v"
	return 0
}
ws_save() {
	printf 'first=%s\nlast=%s\ndowns=%s\nkind=%s\nnoted=%s\n' "$WS_FIRST" "$WS_LAST" "$WS_DOWNS" "$WS_KIND" "$WS_NOTED" > "$STATE_DIR/watch"
}

# A notice everywhere possible: in the Hestia panel, by e-mail (NOTIFY_EMAIL), through your own
# command (NOTIFY_CMD) and on the output - when run by cron that is the mail to root.
# notify_all KIND "title" "text"; KIND is plain ASCII and goes into the subject of the mail.
notify_all() {
	local kind="$1" subj="$2" body="$3"
	log "notice ($kind): $subj - $body"
	notify_panel "$subj. $body"
	if [ -n "$NOTIFY_EMAIL" ] && command -v sendmail > /dev/null 2>&1; then
		printf 'To: %s\nSubject: [hestia-standby] %s on %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n%s\n\n%s\n' \
			"$NOTIFY_EMAIL" "$kind" "$(hostname 2> /dev/null)" "$subj" "$body" | sendmail -t > /dev/null 2>&1 8>&- 9>&-
	fi
	if [ -n "$NOTIFY_CMD" ]; then
		# without the open locks - if the command leaves something running, it must not hold them
		timeout 60 bash -c "$NOTIFY_CMD" hestia-standby "$subj" "$body" >> "$LOG_FILE" 2>&1 < /dev/null 8>&- 9>&-
	fi
	printf '%s\n%s\n' "$subj" "$body"
}
# the same, but only once per reason while the outage lasts
watch_note() {
	[ "$WS_NOTED" = "$1" ] && return 0
	WS_NOTED="$1"
	ws_save
	notify_all "$2" "$3" "$4"
}

# Starts the customers' cron jobs here (puts back the saved original from the live server):
# only for the listed accounts, and without arguments - for all that have not been taken over separately.
crons_resume() {
	local f u n=0
	for f in "$STATE_DIR"/orig/*/cron.conf; do
		[ -f "$f" ] || continue
		u="${f%/cron.conf}"
		u="${u##*/}"
		if [ $# -gt 0 ]; then
			in_list "$u" "$*" || continue
		elif is_taken "$u"; then
			continue
		fi
		[ -d "$HESTIA/data/users/$u" ] || continue
		# a suspended account stays suspended: Hestia does not look at that when it writes the crontab
		if [ "$(conf_get "$HESTIA/data/users/$u/user.conf" SUSPENDED)" = "yes" ]; then
			log "cron: the account $u is suspended - its jobs are not started"
			continue
		fi
		cp -p "$f" "$HESTIA/data/users/$u/cron.conf" && hrun v-rebuild-cron-jobs "$u" && n=$((n + 1))
	done
	CRONS_RESUMED="$n"
}

cron_self_ok() {
	case "$SELF" in
		/tmp/* | /var/tmp/* | /dev/*) die "The script is in a temporary folder ($SELF) - move it e.g. to /usr/local/sbin and run again." ;;
	esac
	[[ "$SELF" =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "The path to the script ($SELF) has a space or a special character and cron will not run it - move it e.g. to /usr/local/sbin."
}

# Turns automatic takeover off and removes everything that belongs to it (except the token file).
auto_disarm() {
	rm -f "$WATCH_CRON" "$STATE_DIR/watch" "$STATE_DIR/watch.last" "$STATE_DIR/auto-armed" "$STATE_DIR/auto-took" "$STATE_DIR/auto-pause" "$STATE_DIR/auto-expect"
	[ "$AUTO_TAKEOVER" = "yes" ] || return 0
	AUTO_TAKEOVER="no"
	config_save
}

# The takeover itself, without questions. Called by "watch" once the threshold has passed.
auto_takeover() {
	local first="$1" cls="${2:-down}" t=0 old new reason="" mins rc try n_ok=0 n_all=0 a_old a_new a_users a_on on="down" u what tail why
	local -a users=() fresh=()
	local w
	mins=$((($(date +%s) - first) / 60))
	pick_dst_ip
	old="$SRC_PUBLIC_IP"
	new="${DST_PUBLIC_IP:-$L_DEF_IP}"
	a_old=$(sed -n 's/^old=//p' "$STATE_DIR/auto-armed" 2> /dev/null)
	a_new=$(sed -n 's/^new=//p' "$STATE_DIR/auto-armed" 2> /dev/null)
	a_users=$(sed -n 's/^users=//p' "$STATE_DIR/auto-armed" 2> /dev/null)
	a_on=$(sed -n 's/^on=//p' "$STATE_DIR/auto-armed" 2> /dev/null)
	[ "$AUTO_ON_ERROR" = "yes" ] && on+=" error"
	[ "$AUTO_ON_CHANGE" = "yes" ] && on+=" change"
	[ "$AUTO_UAM" = "yes" ] && on+=" attack"
	IFS=' ' read -ra users <<< "$AUTO_USERS"
	[ -r "$STATE_DIR/last" ] && t=$(sed -n 's/^end=//p' "$STATE_DIR/last")
	[[ "$t" =~ ^[0-9]+$ ]] || t=0
	if ! is_ipv4 "$old" || ! is_ipv4 "$new" || is_private_ip "$new" || [ "$old" != "$a_old" ] || [ "$new" != "$a_new" ] || [ "$AUTO_USERS" != "$a_users" ] || [ "$on" != "${a_on:-down}" ]; then
		reason="the settings are not the ones you confirmed when turning it on (addresses, accounts or takeover cases) - run again: $SELF auto on"
	elif [ "$t" -eq 0 ]; then
		reason="there is no full copy here yet"
	elif [ $((first - t)) -gt $((AUTO_MAX_AGE_MIN * 60)) ]; then
		reason="the copy here is too old - the last full run was at $(date -d "@$t" '+%F %H:%M') and the limit is $AUTO_MAX_AGE_MIN min"
	elif [ -z "$CF_TOKEN_FILE" ] || [ ! -r "$CF_TOKEN_FILE" ]; then
		reason="the Cloudflare token file is missing (${CF_TOKEN_FILE:--})"
	elif ! auto_precheck "$cls"; then
		reason="$PRE_REASON"
	fi
	case "$cls" in
		degraded) why="The sites on $SRC_HOST have not worked for $mins min (${H_CF# }), while the server itself is alive" ;;
		changed) why="The page on$H_CHG has been changed for $mins min (the expected text is missing)" ;;
		*) why="$SRC_HOST has not answered for $mins min - neither SSH, nor web, nor through Cloudflare (${H_CF# })" ;;
	esac
	if [ -n "$reason" ]; then
		watch_note "blocked" "WARNING" "A problem with $SRC_HOST, but I am NOT taking over automatically" \
			"$why. No automatic takeover: $reason. If needed, by hand: $SELF takeover"
		return 0
	fi
	exec 9> "$STATE_DIR/lock" || return 0
	w=$(date +%s)
	if ! flock -w 180 9; then
		log "watch: the takeover is waiting for another run of the script"
		return 0
	fi
	LOCKED="yes"
	[ "$(role_get)" = "standby" ] || return 0
	# while it was waiting it may have been turned off or paused, and the server may have come back
	if [ ! -f "$STATE_DIR/auto-armed" ] || [ "$(file_num "$STATE_DIR/auto-pause")" -gt "$(date +%s)" ]; then
		log "watch: turned off or paused in the meantime - no takeover"
		return 0
	fi
	if [ $(($(date +%s) - w)) -ge "$AUTO_RECHECK_SEC" ]; then
		health_check
		if [ "$H_VERDICT" != "$cls" ]; then
			log "watch: after the wait the state is different ($H_VERDICT) - no takeover"
			return 0
		fi
	fi
	AUTO_MODE="yes" AUTO_CONFIRMED="no" CF_TOKEN_ENV=""
	CF_USERS=(${users[@]+"${users[@]}"})
	CF_UFILE="$STATE_DIR/cloudflare-$(date +%Y%m%d-%H%M%S).log"
	for try in 1 2 3; do
		CF_ASK="no" CF_TOKEN=""
		cf_switch "$old" "$new" > "$TMPD/cf.out" 2>&1
		rc=$?
		sed 's/^/cloudflare: /' "$TMPD/cf.out" >> "$LOG_FILE"
		n_ok=$((n_ok + CF_N_OK))
		[ "$try" -eq 1 ] && n_all="$CF_N_ALL"
		# retried only for the remaining records; if nothing could be read - not until the next check
		if [ "$rc" -ne 0 ] || [ "$CF_N_ALL" -eq 0 ] || [ "$CF_N_OK" -eq "$CF_N_ALL" ]; then break; fi
		[ "$try" -lt 3 ] && sleep "$AUTO_RETRY_SLEEP"
	done
	AUTO_MODE="no" CF_UFILE="" CF_TOKEN=""
	CF_USERS=()
	if [ "$n_ok" -eq 0 ]; then
		if [ "$rc" -eq 0 ] && [ "$n_all" -eq 0 ]; then
			reason="there are no records in Cloudflare pointing to $old for the domains on this server"
		else
			reason="could not change the records in Cloudflare ($(grep -v '^ *$' "$TMPD/cf.out" | tail -n1 | sed 's/^[ !]*//')); retrying every minute"
		fi
		watch_note "cf-fail" "WARNING" "A problem with $SRC_HOST, but I could NOT take over" \
			"$why. The takeover did not happen: $reason. If needed, by hand: $SELF takeover"
		return 0
	fi
	if [ "${#users[@]}" -gt 0 ]; then
		# only the chosen accounts: they stop being copied, the rest stay copies
		# cron jobs are started only for the newly taken ones: for an account taken earlier they are already managed here
		for u in "${users[@]}"; do
			if [ -d "$HESTIA/data/users/$u" ] && ! is_taken "$u"; then
				date +%s > "$STATE_DIR/taken/$u"
				fresh+=("$u")
			fi
		done
		CRONS_RESUMED=0
		[ "${#fresh[@]}" -gt 0 ] && crons_resume "${fresh[@]}"
		what="the accounts ${users[*]} from $SRC_HOST"
		tail="The cron jobs of these accounts are running here ($CRONS_RESUMED accounts); they are no longer copied from there, and the other accounts stay copies."
	else
		role_set active
		db_state_reset
		rm -f "$CRON_FILE"
		crons_resume
		what="the work of $SRC_HOST"
		tail="The customers' cron jobs are running here ($CRONS_RESUMED accounts), copying from there is stopped."
	fi
	rm -f "$STATE_DIR/watch" "$STATE_DIR/auto-armed" "$STATE_DIR/auto-pause"
	date +%s > "$STATE_DIR/auto-took"
	AUTO_TAKEOVER="no"
	config_save
	log "takeover: this server automatically took over $what ($n_ok of $n_all records in Cloudflare)"
	reason=""
	[ "$n_ok" -lt "$n_all" ] && reason=" WARNING: the remaining $((n_all - n_ok)) records were not changed - finish with: $SELF takeover."
	notify_all "TAKEOVER" "The standby server took over $what automatically" \
		"$why; on this server $PRE_OK of $PRE_ALL watched sites work. In Cloudflare $n_ok of $n_all records were changed: $old -> $new.$reason $tail The last full copy was from $(date -d "@$t" '+%F %H:%M') - whatever was done there after that is not here. To revert the Cloudflare change: $SELF cf-undo. When $SRC_HOST comes back its data for what was taken over will be old: do not point Cloudflare at it (see: $SELF status)."
	return 0
}

# After an automatic takeover: says once when the old server answers again, then stops checking.
watch_back() {
	tcp_open "$SRC_HOST" "$SRC_PORT" || return 0
	local_facts
	rm -f "$STATE_DIR/auto-took" "$WATCH_CRON"
	if [ "$(role_get)" = "active" ]; then
		notify_all "WARNING" "The old server $SRC_HOST answers again" \
			"This server took over its work automatically and stays the live one. The data on $SRC_HOST is old, and the customers' cron jobs there may be running again. Do not point Cloudflare at it: run \"setup\" there with the address of this server, so that it becomes the standby."
	else
		notify_all "WARNING" "The old server $SRC_HOST answers again" \
			"This server automatically took over the accounts: $(taken_users | tr '\n' ' ')- they keep working here and are not copied. On $SRC_HOST their data is old, and their cron jobs there may be running again: suspend them there (v-suspend-user ACCOUNT) and do not point Cloudflare back at it. The other accounts are copied from there again."
	fi
}

# One check; run by cron every minute while automatic takeover is on.
do_watch() {
	local now role p
	config_load || exit 0
	(config_check) > /dev/null 2>&1 || exit 0
	state_init
	role=$(role_get)
	exec 8> "$STATE_DIR/watch.lock" || exit 0
	flock -n 8 || exit 0
	if [ -f "$STATE_DIR/auto-took" ]; then
		watch_back
		return 0
	fi
	if [ "$role" != "standby" ] || [ "$AUTO_TAKEOVER" != "yes" ]; then
		# nothing to watch - the cron file is not needed
		rm -f "$WATCH_CRON"
		return 0
	fi
	now=$(date +%s)
	# pause (for a planned restart of the live server): no checking and no counting
	p=$(cat "$STATE_DIR/auto-pause" 2> /dev/null)
	if [[ "$p" =~ ^[0-9]+$ ]] && [ "$now" -lt "$p" ]; then
		rm -f "$STATE_DIR/watch"
		date +%s > "$STATE_DIR/watch.last"
		return 0
	fi
	rm -f "$STATE_DIR/auto-pause"
	# Under Attack turned on from here: through Cloudflare only its own check is visible now, not the sites -
	# so there is no checking and no takeover; once a day a reminder says it is still on
	if [ -f "$STATE_DIR/under-attack" ]; then
		rm -f "$STATE_DIR/watch"
		date +%s > "$STATE_DIR/watch.last"
		# every 5 minutes: is it still on in Cloudflare - it may have been turned off by hand there
		p=$(sed -n 's/^check=//p' "$STATE_DIR/under-attack")
		[[ "$p" =~ ^[0-9]+$ ]] || p=0
		if [ $((now - p)) -ge 300 ]; then
			if [ "$p" -gt 0 ]; then
				sed -i "s/^check=.*/check=$now/" "$STATE_DIR/under-attack"
			else
				printf 'check=%s\n' "$now" >> "$STATE_DIR/under-attack"
			fi
			if uam_check; then
				local_facts
				notify_all "OK" "Under Attack is no longer on in Cloudflare" \
					"It was turned off in Cloudflare itself, not from here. The checks of the sites on $SRC_HOST are running again and automatic takeover works again."
				return 0
			fi
		fi
		p=$(sed -n 's/^remind=//p' "$STATE_DIR/under-attack")
		[[ "$p" =~ ^[0-9]+$ ]] || p=0
		if [ $((now - p)) -ge 86400 ]; then
			sed -i "s/^remind=.*/remind=$now/" "$STATE_DIR/under-attack"
			local_facts
			notify_all "ATTACK" "Under Attack in Cloudflare is still on" \
				"It was turned on from here for the sites on $SRC_HOST. While it is on, visitors pass a check in the browser and there is no automatic takeover. When the attack stops: $SELF attack off"
		fi
		return 0
	fi
	ws_load
	# missed checks (cron stopped, this server restarted): the counting starts over
	if [ "$WS_LAST" -gt 0 ] && [ $((now - WS_LAST)) -gt 300 ]; then
		WS_FIRST=0 WS_DOWNS=0 WS_KIND="" WS_NOTED=""
	fi
	health_check
	date +%s > "$STATE_DIR/watch.last"
	case "$H_VERDICT" in
		up)
			if [ "$WS_DOWNS" -gt 0 ]; then
				log "watch: $SRC_HOST answers again (after $WS_DOWNS failed checks)"
				if [ -n "$WS_NOTED" ]; then
					local_facts
					notify_all "OK" "The live server $SRC_HOST answers again" "The checks pass again; no takeover was done."
				fi
			fi
			rm -f "$STATE_DIR/watch"
			return 0
			;;
		unknown)
			# counted neither for nor against: this server may be the one that lost its network
			log "watch: cannot tell (ssh=$H_SSH web=$H_WEB cloudflare:${H_CF:- -})"
			# minutes that say nothing do not count towards the time without an answer
			[ "$WS_DOWNS" -gt 0 ] && [ "$WS_LAST" -gt 0 ] && WS_FIRST=$((WS_FIRST + now - WS_LAST))
			WS_LAST="$now"
			ws_save
			return 0
			;;
	esac
	# a changed page: copying stops at once, without waiting for the threshold
	if [ "$H_VERDICT" = "changed" ] && [ ! -f "$STATE_DIR/freeze" ]; then
		local_facts
		freeze_set "$H_CHG"
	fi
	if [ "$WS_KIND" != "$H_VERDICT" ]; then
		WS_FIRST="$now" WS_DOWNS=0 WS_NOTED="" WS_KIND="$H_VERDICT"
	fi
	WS_DOWNS=$((WS_DOWNS + 1))
	WS_LAST="$now"
	ws_save
	log "watch: $H_VERDICT, check $WS_DOWNS in a row (ssh=$H_SSH web=$H_WEB cloudflare:$H_CF)"
	# cron does not start exactly on the second, hence 20 seconds of tolerance; and at least three checks in a row
	if [ $((now - WS_FIRST)) -lt $((AUTO_AFTER_MIN * 60 - 20)) ] || [ "$WS_DOWNS" -lt 3 ]; then return 0; fi
	local_facts
	case "$H_VERDICT" in
		degraded)
			# a live but overloaded server looks like a DDoS through Cloudflare: Under Attack instead of a takeover
			if [ "$AUTO_UAM" = "yes" ] && [ "$H_SSH" = "yes" ] && armed_has attack && overload_now; then
				auto_uam "$WS_FIRST"
				return 0
			fi
			if [ "$AUTO_ON_ERROR" != "yes" ]; then
				watch_note "degraded" "WARNING" "The sites on $SRC_HOST do not answer, but the server is alive" \
					"For $(((now - WS_FIRST) / 60)) min the sites on $SRC_HOST have not worked through Cloudflare (${H_CF# }), while the server itself is alive (SSH port: $H_SSH, web port: $H_WEB). Takeover with a live server is not turned on - check its web server. By hand: $SELF takeover; to take over automatically in such a case too: $SELF auto on"
				return 0
			fi
			;;
		changed)
			# without explicit opt-in - only the stopped copying and the notice about it
			[ "$AUTO_ON_CHANGE" = "yes" ] || return 0
			;;
	esac
	auto_takeover "$WS_FIRST" "$H_VERDICT"
}

auto_on() {
	local f t="" i c n=0 d h res code m=0 x plist="" bad body tm made="no" ausers="" u on_err="no" on_chg="no" on_uam="no" nexp=0 on="down"
	local -A okh=()
	local -a all=()
	[ -t 0 ] || die "Turning it on asks questions - run it from a terminal."
	[ "$(role_get)" = "standby" ] || die "Automatic takeover is turned on on the standby server (the role now is: $(role_get))."
	cf_need_tools || exit 1
	if ! is_ipv4 "$SRC_PUBLIC_IP" || is_private_ip "$SRC_PUBLIC_IP"; then
		die "The public address of the live server is not set - run: $SELF setup"
	fi
	cron_self_ok
	local_facts
	pick_dst_ip || die "Hestia on this server has no IP address at all."
	tmp_dir
	printf '%sAutomatic takeover%s\n' "$C_B" "$C_0"
	echo "  When it is on, this server checks $SRC_HOST every minute and takes over the work BY ITSELF,"
	echo "  without asking - including changing the records in Cloudflare - if at the same time:"
	echo "   - the SSH port of $SRC_HOST does not answer,"
	echo "   - its web ports do not answer,"
	echo "   - Cloudflare reports that it cannot reach its sites (error 521, 522 or 523),"
	echo "  and this lasts without a break for the set time. It does NOT switch back to the old server by itself."
	echo
	while IFS= read -r u; do
		is_taken "$u" || all+=("$u")
	done < <(copied_users)
	SCOPE="all" PICKED=() CF_USERS=()
	if [ "${#all[@]}" -gt 1 ]; then
		ask_scope "What should this server take over automatically?" "${all[@]}" || {
			echo "  Declined - nothing was changed."
			return 0
		}
	fi
	if [ "$SCOPE" = "users" ]; then
		ausers="${PICKED[*]}"
		CF_USERS=("${PICKED[@]}")
	fi
	x="${DST_PUBLIC_IP:-$L_DEF_IP}"
	while :; do
		ask_val "  Public address of this server (Cloudflare will point to it)" "$x"
		x="$REPLY"
		if is_ipv4 "$x" && ! is_private_ip "$x" && [ "$x" != "$SRC_PUBLIC_IP" ]; then break; fi
		echo "  A public IPv4 address is needed, different from that of the live server."
		x=""
	done
	DST_PUBLIC_IP="$x"

	f="${CF_TOKEN_FILE:-/root/.hestia-standby-cf-token}"
	ask_val "  File with the Cloudflare API token" "$f"
	f="$REPLY"
	[[ "$f" =~ ^/[^[:space:]]+$ ]] || die "A full path without spaces is needed."
	if [ ! -e "$f" ]; then
		echo "  The file does not exist - creating it now, readable by root only."
		echo "  The token needs the permissions Zone -> DNS -> Edit and Zone -> Zone -> Read; best limited to the zones needed."
		IFS= read -rs -p "  API token (not shown while you type): " t || exit 1
		echo
		t="${t//[[:space:]]/}"
		[[ "$t" =~ ^[A-Za-z0-9._-]{20,}$ ]] || die "This does not look like a Cloudflare API token - nothing was written."
		(
			umask 077
			printf '%s\n' "$t" > "$f"
		) || die "Cannot write $f"
		t=""
		made="yes"
		ok "The token was written to $f (readable by root only)."
	fi
	[ -f "$f" ] && [ -r "$f" ] || die "Cannot read $f"
	if [ -n "$(find "$f" -maxdepth 0 \( -perm /077 -o ! -user root \) 2> /dev/null)" ]; then
		die "The file $f is readable by others or is not owned by root - fix it: chown root:root $f && chmod 600 $f"
	fi
	CF_TOKEN_FILE="$f" CF_TOKEN="" CF_ASK="no" CF_TOKEN_ENV=""

	if ! cf_plan "$SRC_PUBLIC_IP" "$DST_PUBLIC_IP"; then
		# a token typed just now that does not work is not kept - otherwise it would not ask next time
		[ "$made" = "yes" ] && rm -f "$f" && echo "  The file $f was deleted - run again and enter the right token."
		die "Could not read the records from Cloudflare - automatic takeover is NOT turned on."
	fi
	n="${#CFP_PICK[@]}"
	[ "$n" -gt 0 ] || die "There are no records in Cloudflare pointing to $SRC_PUBLIC_IP for the domains on this server - there is nothing to switch. Check the address ($SELF setup) and whether any accounts have been copied yet."
	echo "  On a takeover $n records will be changed ($SRC_PUBLIC_IP -> $DST_PUBLIC_IP), for example:"
	for i in "${!CFP_PICK[@]}"; do
		c="${CFP_PICK[$i]}"
		[ "$i" -lt 8 ] && printf '    %-4s %s\n' "${CF_R_TYPE[$c]}" "${CF_R_NAME[$c]}"
		if [ "${CF_R_TYPE[$c]}" = "A" ] && [ "${CF_R_PROX[$c]}" = "true" ]; then okh[$(to_idn "${CF_R_NAME[$c]}")]=1; fi
	done
	[ "${#CFP_LEFT[@]}" -gt 0 ] && echo "  Will not be touched (not domains on this server): ${CFP_LEFT[*]:0:8}"
	[ "${#okh[@]}" -gt 0 ] || die "None of these records goes through Cloudflare (orange cloud) - without that there is no way to check from outside whether the server is down."
	if ask_yn "  Check that the token can also make changes? (one record is written with the same content - nothing changes)" y; then
		c="${CFP_PICK[0]}"
		body=$(jq -cn --arg c "$(printf '%s' "${CF_R_C64[$c]}" | base64 -d)" '{content: $c}')
		if cf_api PATCH "/zones/${CF_ZONE_ID[${CF_R_ZONE[$c]}]}/dns_records/${CF_R_ID[$c]}" "$body"; then
			ok "The token can change records."
		elif [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then
			[ "$made" = "yes" ] && rm -f "$f" && echo "  The file $f was deleted - run again with a token that is allowed to make changes."
			die "The token cannot change records ($CF_ERR) - the permission Zone -> DNS -> Edit is needed. Automatic takeover is NOT turned on."
		else
			warn "Could not verify the permission to make changes ($CF_ERR) - continuing, but check it."
		fi
	fi

	step "Choosing sites to ask Cloudflare through whether the server answers"
	i=0
	for h in "${!okh[@]}"; do
		[[ "$h" =~ $RE_PROBE ]] || continue
		i=$((i + 1))
		[ "$i" -le 12 ] || break
		read -r res code < <(cf_probe "$h")
		[ "$res" = "up" ] || continue
		read -r res code < <(local_probe "$h")
		[ "$res" = "up" ] || continue
		plist+=" $h"
		m=$((m + 1))
		[ "$m" -ge 3 ] && break
	done
	plist="${plist# }"
	if [ -z "$plist" ]; then
		echo "  Found no site whose home page answers straight through Cloudflare with code 200."
		echo "  Name at least one - a path is allowed, e.g. example.com/robots.txt"
	fi
	while :; do
		ask_val "  Sites to check through Cloudflare (space-separated; SITE/path is allowed)" "$plist"
		plist="$REPLY"
		bad=""
		[ -n "$plist" ] || bad="yes"
		for d in $plist; do
			if ! [[ "$d" =~ $RE_PROBE ]]; then
				echo "  '$d' is not a site name."
				bad="yes"
				continue
			fi
			if [ -z "${okh[$(to_idn "${d%%/*}")]:-}" ]; then
				echo "  ${d%%/*}: is not among the records pointing to $SRC_PUBLIC_IP that go through Cloudflare."
				bad="yes"
				continue
			fi
			read -r res code < <(cf_probe "$d")
			if [ "$res" != "up" ]; then
				echo "  $d: does not answer straight through Cloudflare right now (code $code; a 200 from the server itself is needed) - not usable as a check."
				bad="yes"
				continue
			fi
			read -r res code < <(local_probe "$d")
			if [ "$res" != "up" ]; then
				echo "  $d: does not work from this server (code $code) - before relying on it, fix it here or choose another site."
				bad="yes"
			fi
		done
		[ -z "$bad" ] && break
		echo "  At least one usable site is needed."
		plist=""
	done
	AUTO_PROBES="$plist"

	echo
	echo "  Content watching: if a text that is always on the page disappears (a replaced page after a"
	echo "  hack), copying stops at once so that the clean copy stays here, and you get a notice."
	: > "$TMPD/expect.new"
	for d in $plist; do
		probe_fetch cf "$d" "$TMPD/e.h" "$TMPD/e.b" > /dev/null
		x=$(page_title "$TMPD/e.b")
		while :; do
			ask_val "  $d - a text that is always on the page (a dash = do not watch)" "$x"
			x="$REPLY"
			if [ -z "$x" ] || [ "$x" = "-" ]; then
				x=""
				break
			fi
			if [ "${#x}" -lt 4 ]; then
				echo "  At least 4 characters are needed."
				x=""
				continue
			fi
			if ! LC_ALL=C grep -qF -- "$x" "$TMPD/e.b"; then
				echo "  This text is not on the page right now."
				x=""
				continue
			fi
			read -r res code < <(local_probe "$d" "$x")
			[ "$res" = "up" ] && break
			echo "  On this server the page does not have this text - the copy here is different; choose another text."
			x=""
		done
		if [ -n "$x" ]; then
			printf '%s\t%s\n' "$d" "$(printf '%s' "$x" | base64 -w0)" >> "$TMPD/expect.new"
			nexp=$((nexp + 1))
		fi
	done

	while :; do
		ask_val "  Take over after how many minutes without an answer (2-120)" "$AUTO_AFTER_MIN"
		[[ "$REPLY" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$REPLY))" -ge 2 ] && [ "$((10#$REPLY))" -le 120 ] && break
		echo "  A number from 2 to 120."
	done
	if [ "$((10#$REPLY))" -lt 5 ]; then
		echo "  Warning: an ordinary restart of $SRC_HOST often takes longer than $((10#$REPLY)) min and will trigger a takeover."
		echo "  Before a planned restart run: $SELF auto pause 15"
	fi
	AUTO_AFTER_MIN="$((10#$REPLY))"
	tm=$(timer_minutes) || tm=""
	x="$AUTO_MAX_AGE_MIN"
	if [ -n "$tm" ] && [ "$x" -lt $((tm * 2 + 30)) ]; then x=$((tm * 2 + 30)); fi
	while :; do
		ask_val "  Do not take over if the last full copy is older than (minutes)" "$x"
		[[ "$REPLY" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$REPLY))" -ge 10 ] && break
		echo "  A number, at least 10."
	done
	AUTO_MAX_AGE_MIN="$((10#$REPLY))"
	echo "  I always take over by myself on a full outage. Optionally in two more cases, but only if the same site works here:"
	if ask_yn "  Also take over when the server is alive but the sites return an error (500, 502, 503...)?" n; then
		on_err="yes"
		on+=" error"
	fi
	if [ "$nexp" -gt 0 ] && ask_yn "  Also take over on a changed page - with the copy from here? (otherwise I only stop copying and notify)" n; then
		on_chg="yes"
		on+=" change"
	fi
	echo "  With a live but overloaded server (looks like a DDoS) I do not take over - the traffic would come here. Instead I can"
	echo "  turn on Under Attack mode in Cloudflare for its zones: every visitor passes a check in the browser, and"
	echo "  automated requests to the sites (API, payments) stop getting through. It is turned off by hand: $SELF attack off"
	echo "  If you answer yes, I check the token's permission: I write to one zone the setting it already has - nothing changes."
	if ask_yn "  Turn on Under Attack by myself on an overload?" n; then
		# the Zone Settings permission is needed too: it is checked by reading and by writing the same value
		x=""
		if uam_zones > /dev/null 2>&1 && [ "${#UAM_Z[@]}" -gt 0 ] && cf_api GET "/zones/${CF_ZONE_ID[${UAM_Z[0]}]}/settings/security_level"; then
			x=$(jq -r '.result.value // empty' "$TMPD/cf.json" 2> /dev/null)
		fi
		if ! [[ "$x" =~ ^[a-z_]{1,40}$ ]]; then
			warn "The token cannot read this setting (${CF_ERR:--}) - the permission Zone -> Zone Settings -> Edit is needed too. Under Attack will not be turned on automatically."
		elif cf_api PATCH "/zones/${CF_ZONE_ID[${UAM_Z[0]}]}/settings/security_level" "{\"value\":\"$x\"}"; then
			on_uam="yes"
			on+=" attack"
			ok "The token can change this setting (${#UAM_Z[@]} zones)."
		elif [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then
			warn "The token cannot change this setting ($CF_ERR) - the permission Zone -> Zone Settings -> Edit is needed too. Under Attack will not be turned on automatically."
		else
			on_uam="yes"
			on+=" attack"
			warn "Could not verify the permission for this setting ($CF_ERR) - turning it on, but check it with: $SELF attack on"
		fi
	fi
	while :; do
		ask_val "  E-mail for notices (a dash = none; the panel notice and the cron mail to root are always sent)" "$NOTIFY_EMAIL"
		[ "$REPLY" = "-" ] && REPLY=""
		[ -z "$REPLY" ] && break
		[[ "$REPLY" =~ $RE_EMAIL ]] && break
		echo "  This does not look like an address."
	done
	NOTIFY_EMAIL="$REPLY"

	echo
	[ -n "$tm" ] || warn "Copying is not on a schedule ($SELF timer 15) - without it the copy here gets old and the takeover will be refused."
	[ -r "$STATE_DIR/last" ] || warn "There is no full copy yet ($SELF sync) - until then there will be no automatic takeover."
	[ -f "$STATE_DIR/under-attack" ] && warn "Under Attack was turned on from here - until you turn it off ($SELF attack off) the checks cannot see the sites and there is no takeover."
	if [ -n "$ausers" ]; then echo "  Scope: only the accounts $ausers"; else echo "  Scope: the whole server"; fi
	echo "  Taking over automatically on: a full outage$([ "$on_err" = "yes" ] && echo ", site errors")$([ "$on_chg" = "yes" ] && echo ", a changed page"); watching the content of $nexp sites."
	[ "$on_uam" = "yes" ] && echo "  On an overload (DDoS) I turn on Under Attack in Cloudflare by myself."
	echo "  Turning on: a check every minute; takeover after $AUTO_AFTER_MIN min without an answer from all three sides;"
	echo "  sites to check: $AUTO_PROBES; in Cloudflare $SRC_PUBLIC_IP -> $DST_PUBLIC_IP for $n records."
	echo "  From then on the change in Cloudflare will happen WITHOUT asking you."
	if ! ask_yn "Turn automatic takeover on?" n; then
		echo "  Declined - automatic takeover is not turned on. The token file stays: $CF_TOKEN_FILE"
		return 0
	fi
	AUTO_TAKEOVER="yes"
	AUTO_USERS="$ausers"
	AUTO_ON_ERROR="$on_err"
	AUTO_ON_CHANGE="$on_chg"
	AUTO_UAM="$on_uam"
	config_save || die "Cannot write $CONF_FILE"
	cat "$TMPD/expect.new" > "$STATE_DIR/auto-expect"
	rm -f "$STATE_DIR/watch" "$STATE_DIR/auto-took" "$STATE_DIR/auto-pause"
	date +%s > "$STATE_DIR/watch.last"
	printf 'old=%s\nnew=%s\nusers=%s\non=%s\ntime=%s\n' "$SRC_PUBLIC_IP" "$DST_PUBLIC_IP" "$AUTO_USERS" "$on" "$(date +%s)" > "$STATE_DIR/auto-armed"
	{
		echo "# hestia-standby: watches $SRC_HOST and takes over automatically. Created and removed by \"$SELF auto\"."
		echo "* * * * * root $SELF watch"
	} > "$WATCH_CRON" || die "Cannot write $WATCH_CRON"
	chmod 644 "$WATCH_CRON"
	log "auto: turned on (after $AUTO_AFTER_MIN min; sites: $AUTO_PROBES; $SRC_PUBLIC_IP -> $DST_PUBLIC_IP; accounts: ${AUTO_USERS:-all})"
	ok "Automatic takeover is on."
	echo "  What the check sees right now, without changes: $SELF auto test"
	echo "  To turn it off: $SELF auto off; pause for a planned restart: $SELF auto pause 15"
}

# Pause: while it lasts there is no checking and no takeover. For a planned restart of the live server.
auto_pause() {
	local m="${1:-}" till
	[ "$AUTO_TAKEOVER" = "yes" ] || die "Automatic takeover is not on - there is nothing to pause."
	if ! [[ "$m" =~ ^[0-9]{1,4}$ ]] || [ "$((10#$m))" -gt 1440 ]; then
		die "Expected minutes from 0 to 1440, e.g.: $SELF auto pause 15 (0 = end the pause)"
	fi
	m=$((10#$m))
	if [ "$m" -eq 0 ]; then
		rm -f "$STATE_DIR/auto-pause"
		log "auto: the pause is removed"
		ok "The pause is removed - automatic takeover is watching again."
		return 0
	fi
	till=$(($(date +%s) + m * 60))
	echo "$till" > "$STATE_DIR/auto-pause" || die "Cannot write to $STATE_DIR"
	rm -f "$STATE_DIR/watch"
	log "auto: paused for $m min"
	ok "Automatic takeover is paused for $m min (until $(date -d "@$till" '+%H:%M')). To end it sooner: $SELF auto pause 0"
}

auto_off() {
	local was="$AUTO_TAKEOVER"
	auto_disarm || die "Cannot write $CONF_FILE"
	log "auto: turned off"
	if [ "$was" = "yes" ]; then ok "Automatic takeover is off."; else echo "  Automatic takeover was not on."; fi
	if [ -n "$CF_TOKEN_FILE" ] && [ -e "$CF_TOKEN_FILE" ]; then echo "  The token file stays: $CF_TOKEN_FILE - delete it if you do not need it."; fi
	if [ -f "$STATE_DIR/under-attack" ]; then echo "  ${C_Y}Under Attack in Cloudflare is still on from here${C_0} and nothing will remind you about it any more. To turn it off: $SELF attack off"; fi
	return 0
}

# Shows what the check sees right now and what would be changed. Changes nothing.
auto_test() {
	local n d x res code
	local_facts
	pick_dst_ip
	tmp_dir
	printf '%sAutomatic takeover - check without changes%s\n' "$C_B" "$C_0"
	[ "$AUTO_TAKEOVER" = "yes" ] || echo "  (it is off at the moment - $SELF auto on)"
	[ -n "$AUTO_PROBES" ] || echo "  (no sites are chosen for the check through Cloudflare - without them it will never take over)"
	health_check
	echo "  SSH port $SRC_HOST:$SRC_PORT - $([ "$H_SSH" = "yes" ] && echo "answers" || echo "does NOT answer")"
	echo "  Web ports of ${SRC_PUBLIC_IP:-$SRC_HOST} ($AUTO_WEB_PORTS) - $([ "$H_WEB" = "yes" ] && echo "answer" || echo "do NOT answer")"
	echo "  Through Cloudflare (site=code):${H_CF:- -}"
	for d in $AUTO_PROBES; do
		[[ "$d" =~ $RE_PROBE ]] || continue
		x=$(expect_for "$d")
		read -r res code < <(local_probe "$d" "$x")
		echo "  $d from this server: $res $code$([ -n "$x" ] && echo "; watching for the text: $x")"
	done
	[ -f "$STATE_DIR/freeze" ] && echo "  ${C_R}Copying is stopped${C_0} because of a changed page - $SELF unfreeze"
	[ -f "$STATE_DIR/under-attack" ] && echo "  ${C_Y}Under Attack was turned on from here${C_0} - through Cloudflare only its own check is visible now; until you turn it off ($SELF attack off) there is no takeover."
	case "$H_VERDICT" in
		up) echo "  Verdict: the live server answers." ;;
		down) echo "  Verdict: ${C_R}it does NOT answer from any side${C_0} - if this lasts $AUTO_AFTER_MIN min and automatic takeover is on, this server takes over." ;;
		degraded) echo "  Verdict: the server is alive, but its sites do not work through Cloudflare - $([ "$AUTO_ON_ERROR" = "yes" ] && echo "takes over if they work here and the server there is not overloaded" || echo "a notice only, no takeover")." ;;
		changed) echo "  Verdict: ${C_R}the page on$H_CHG has been changed${C_0} - copying stops; $([ "$AUTO_ON_CHANGE" = "yes" ] && echo "takes over if the copy here is clean" || echo "no takeover")." ;;
		*) echo "  Verdict: cannot tell (not visible from here and Cloudflare does not confirm it) - not counted, no takeover." ;;
	esac
	if [ "$H_VERDICT" = "degraded" ] && [ "$AUTO_UAM" = "yes" ]; then echo "  If the server there is overloaded, it turns on Under Attack in Cloudflare instead of taking over."; fi
	ws_load
	[ "$WS_DOWNS" -gt 0 ] && echo "  So far: $WS_DOWNS failed checks in a row since $(date -d "@$WS_FIRST" '+%H:%M')."
	if [ -n "$CF_TOKEN_FILE" ] && [ -r "$CF_TOKEN_FILE" ] && is_ipv4 "$SRC_PUBLIC_IP"; then
		CF_ASK="no" CF_TOKEN="" CF_TOKEN_ENV=""
		IFS=' ' read -ra CF_USERS <<< "$AUTO_USERS"
		if cf_plan "$SRC_PUBLIC_IP" "${DST_PUBLIC_IP:-$L_DEF_IP}"; then
			n="${#CFP_PICK[@]}"
			echo "  On a takeover $n records would be changed in Cloudflare: $SRC_PUBLIC_IP -> ${DST_PUBLIC_IP:-$L_DEF_IP}."
		fi
	else
		echo "  The Cloudflare token file is not set or cannot be read - without it there will be no takeover."
	fi
	echo "  Nothing was changed."
}

do_auto() {
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	config_check
	state_init
	case "${1:-}" in
		on) auto_on ;;
		off) auto_off ;;
		test) auto_test ;;
		pause) auto_pause "${2:-}" ;;
		"")
			if [ "$AUTO_TAKEOVER" = "yes" ]; then
				echo "  Automatic takeover is on: after $AUTO_AFTER_MIN min without an answer; sites to check: $AUTO_PROBES."
				if [ -n "$AUTO_USERS" ]; then echo "  Scope: only the accounts $AUTO_USERS"; else echo "  Scope: the whole server"; fi
				if [ "$AUTO_UAM" = "yes" ]; then echo "  On an overload (DDoS): turns on Under Attack in Cloudflare."; fi
			else
				echo "  Automatic takeover is off."
			fi
			echo "  Commands: $SELF auto on | off | pause MIN | test"
			;;
		*) die "Expected: $SELF auto on | off | pause MIN | test" ;;
	esac
}

#------------------------------ Takeover ---------------------------------------
# Takeover of chosen accounts only (ARGS_USERS): they start working here and stop being
# copied, the rest stay copies. Returns 1 on cancel.
takeover_users() {
	local u t now
	local -a fresh=()
	now=$(date +%s)
	[ "$(role_get)" = "standby" ] || die "This server has already taken over everything - there is nothing to take over per account."
	for u in "${ARGS_USERS[@]}"; do
		if [ ! -r "$STATE_DIR/status/$u.ok" ] || [ ! -d "$HESTIA/data/users/$u" ]; then
			die "There is no good copy of the account '$u' here - cannot take it over. Copied accounts: $(copied_users | tr '\n' ' ')"
		fi
	done
	printf '%sTakeover: this server takes over the accounts: %s%s\n' "$C_B" "${ARGS_USERS[*]}" "$C_0"
	for u in "${ARGS_USERS[@]}"; do
		if is_taken "$u"; then
			echo "  $u: already taken over here - only Cloudflare is left for it."
			continue
		fi
		fresh+=("$u")
		t=$(cat "$STATE_DIR/status/$u.ok")
		[[ "$t" =~ ^[0-9]+$ ]] || t="$now"
		echo "  $u: the good copy is from $(ago $((now - t)))"
		if [ "$(sed -n 2p "$STATE_DIR/status/$u" 2> /dev/null)" = "fail" ]; then
			echo "  ${C_Y}! $u: the last copy failed - $(sed -n 3p "$STATE_DIR/status/$u")${C_0}"
		fi
	done
	[ "${#fresh[@]}" -gt 0 ] || return 0
	step "Checking whether $SRC_HOST answers"
	if ssh_open && rsh true 2> /dev/null < /dev/null; then
		echo "  $SRC_HOST answers. So that nothing is lost, first stop writing to these accounts there"
		echo "  (e.g. maintenance mode on the sites) and then make the last copy."
		if ask_yn "Make one last copy of these accounts now?" y; then
			(
				ARGS_USERS=("${fresh[@]}")
				do_sync
			) || warn "The last copy finished with problems - see above."
		fi
	else
		echo "  $SRC_HOST does not answer ($CONN_ERR) - continuing with what has already been copied."
	fi
	echo
	echo "  After you confirm:"
	echo "   - these accounts stop being copied from $SRC_HOST, so that their new data here is not overwritten;"
	echo "   - their cron jobs are started on this server;"
	echo "   - the other accounts stay copies and keep being updated;"
	echo "   - then you will be asked separately about Cloudflare."
	if ! ask_yn "Should these accounts be taken over here?" n; then
		echo "  Declined - nothing was changed."
		return 1
	fi
	for u in "${fresh[@]}"; do
		date +%s > "$STATE_DIR/taken/$u"
	done
	crons_resume "${fresh[@]}"
	log "takeover: taken over the accounts ${fresh[*]}"
	ok "Taken over here: ${fresh[*]} (cron jobs started: $CRONS_RESUMED accounts)."
	notify_panel "This server took over the accounts ${fresh[*]} from $SRC_HOST ($(date '+%F %H:%M'))."
	return 0
}
# This server takes over the work: stops the copying from there, starts the customers' cron jobs
# and (after a separate confirmation) points Cloudflare here.
do_takeover() {
	local role f t n=0 oldest=0 now old new x u
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	config_check
	state_init
	[ -t 0 ] || die "The takeover is done by hand, from a terminal - it asks for confirmation."
	role=$(role_get)
	[ "$role" != "none" ] || die "This server is not set up as a standby - there is nothing to take over."
	lock_take
	role=$(role_get)      # the automatic takeover may have finished in the meantime
	local_facts
	pick_dst_ip || die "Hestia on this server has no IP address at all."
	now=$(date +%s)
	CF_USERS=()
	if [ "${#ARGS_USERS[@]}" -gt 0 ]; then
		takeover_users || exit 0
		CF_USERS=("${ARGS_USERS[@]}")
	else
		printf '%sTakeover: this server takes over the work of %s%s\n' "$C_B" "$SRC_HOST" "$C_0"
		echo "  (for chosen accounts only: $SELF takeover ACCOUNT... or from the menu)"
	fi
	if [ "${#CF_USERS[@]}" -gt 0 ]; then
		:
	elif [ "$role" = "active" ]; then
		echo "  This server is already live (since $(role_since)). Continuing with Cloudflare only."
	else
		for f in "$STATE_DIR"/status/*.ok; do
			[ -f "$f" ] || continue
			u="${f##*/}"
			is_taken "${u%.ok}" && continue
			n=$((n + 1))
			t=$(file_num "$f")
			if [ "$oldest" -eq 0 ] || [ "$t" -lt "$oldest" ]; then oldest="$t"; fi
		done
		if [ "$n" -eq 0 ]; then
			warn "There is not a single good copy here yet - the sites will not work on this server."
			ask_yn "Continue anyway?" n || exit 0
		else
			echo "  Copied accounts: $n; the oldest good copy is from $(ago $((now - oldest)))."
			for f in "$STATE_DIR"/status/*; do
				[ -f "$f" ] || continue
				[[ "$f" == *.ok || "$f" == *.new ]] && continue
				[ "$(sed -n 2p "$f")" = "fail" ] && echo "  ${C_Y}! ${f##*/}: the last copy failed - $(sed -n 3p "$f")${C_0}"
			done
		fi
		step "Checking whether $SRC_HOST answers"
		if ssh_open && rsh true 2> /dev/null < /dev/null; then
			echo "  $SRC_HOST answers. If you are shutting it down on purpose, first stop the sites/writes there,"
			echo "  so that nothing done after the last copy is lost."
			if ask_yn "Make one last copy from there now?" y; then
				(do_sync) || warn "The last copy finished with problems - see above."
			fi
		else
			echo "  $SRC_HOST does not answer ($CONN_ERR) - continuing with what has already been copied."
		fi
		echo
		echo "  After you confirm:"
		echo "   - the copying from $SRC_HOST stops, so it cannot overwrite the new data here;"
		echo "   - the customers' cron jobs are started on this server;"
		echo "   - then you will be asked separately about Cloudflare."
		if ! ask_yn "Should this server take over the work?" n; then
			echo "  Declined - nothing was changed."
			exit 0
		fi
		role_set active
		db_state_reset
		log "takeover: this server is live"
		if [ -e "$CRON_FILE" ]; then
			rm -f "$CRON_FILE" && ok "The copy schedule is stopped."
		fi
		auto_disarm
		crons_resume
		ok "The customers' cron jobs are running ($CRONS_RESUMED accounts)."
		notify_panel "This server took over the work of $SRC_HOST ($(date '+%F %H:%M'))."
	fi

	echo
	old="${CF_OLD_IP:-$SRC_PUBLIC_IP}"
	new="${CF_NEW_IP:-${DST_PUBLIC_IP:-$L_DEF_IP}}"
	echo "  Cloudflare: the records of the domains of this server that point to the previous server must point here."
	if ask_yn "Read the records from Cloudflare now? (an API token is needed; nothing changes without one more confirmation)" y; then
		while ! is_ipv4 "$old" || is_private_ip "$old"; do
			[ -n "$old" ] && echo "  '$old' is not a public IPv4 address."
			ask_val "  Public address of the server that was live until now" ""
			old="$REPLY"
		done
		while ! is_ipv4 "$new" || is_private_ip "$new"; do
			echo "  The address of this server according to Hestia ('$new') is not public - Cloudflare cannot reach it."
			ask_val "  Public address of this server" ""
			new="$REPLY"
		done
		echo "  Old address: $old -> new address: $new"
		for x in 1 2 3; do
			cf_switch "$old" "$new" && break
			[ "$CF_ASK" = "yes" ] || break
			ask_yn "Try again with another token?" y || break
		done
	else
		echo "  Skipped. Later: $SELF takeover (it will only do the Cloudflare part)."
	fi
	echo
	if [ -f "$STATE_DIR/under-attack" ]; then
		echo "  ${C_Y}Under Attack in Cloudflare is still on from here${C_0} - visitors pass a check in the browser. To turn it off: $SELF attack off"
	fi
	if [ "${#CF_USERS[@]}" -gt 0 ]; then
		echo "  What comes next:"
		echo "   - Check that the sites of these accounts open from this server."
		echo "   - On $SRC_HOST the accounts are still active. So that they do not work in two places (cron, mail), suspend them there:"
		echo "       v-suspend-user ACCOUNT"
		echo "   - To make an account a copy again: $SELF standby ACCOUNT (its data here will be replaced with the data from there)."
		return 0
	fi
	echo "  What comes next:"
	echo "   - Check that the sites also open straight from this server, e.g.:"
	echo "       curl -sk -o /dev/null -w '%{http_code}' --resolve DOMAIN:443:$new https://DOMAIN/"
	echo "   - When $SRC_HOST comes back, its data will be stale. Do NOT point Cloudflare straight back to it:"
	echo "     upload this script there, run \"setup\" with the address of this server and \"sync\" - that makes it"
	echo "     a standby of this one. If you later want the work to go back there: \"takeover\" on it."
}
# Back to being a copy: the next copy will overwrite the data here. For the whole server
# or only for chosen accounts (ARGS_USERS or the picker menu).
do_standby() {
	local f u role
	local -a users=() tk=() all=()
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	[ -t 0 ] || die "This is done by hand, from a terminal - it asks for confirmation."
	role=$(role_get)
	[ "$role" != "none" ] || die "This server is not set up - run: $SELF setup"
	mapfile -t tk < <(taken_users)
	if [ "$role" = "standby" ] && [ "${#tk[@]}" -eq 0 ]; then
		echo "  This server is already a standby."
		return 0
	fi
	if [ "${#ARGS_USERS[@]}" -gt 0 ]; then
		users=("${ARGS_USERS[@]}")
	elif [ "$role" = "standby" ]; then
		pick_users "Which of the taken-over accounts should become a copy of $SRC_HOST again?" "${tk[@]}" || {
			echo "  Declined."
			return 0
		}
		users=("${PICKED[@]}")
	fi
	lock_take
	if [ "${#users[@]}" -gt 0 ]; then
		for u in "${users[@]}"; do
			if [ "$role" = "standby" ]; then
				is_taken "$u" || die "The account '$u' has not been taken over here - it is a copy already."
			elif [ ! -r "$STATE_DIR/status/$u.ok" ] || [ ! -d "$HESTIA/data/users/$u" ]; then
				die "The account '$u' was not copied from $SRC_HOST - it cannot become a copy again."
			fi
		done
		echo "  Accounts: ${users[*]}"
		echo "  If they become copies again, the next copy from $SRC_HOST will REPLACE their sites, mail and"
		echo "  databases here with the ones from there. Anything written here after the takeover and not carried over there will be lost."
		if [ "$role" = "active" ]; then
			echo "  The other accounts keep working here; for the listed ones this server becomes a standby again."
		fi
		ask_yn "Are you sure these accounts work on $SRC_HOST and must be copies here again?" n || {
			echo "  Declined."
			return 0
		}
		if [ "$role" = "active" ]; then
			# the whole server had been taken over: everything copied stays here as taken over, except the listed ones
			mapfile -t all < <(copied_users)
			for u in ${all[@]+"${all[@]}"}; do
				in_list "$u" "${users[*]}" || is_taken "$u" || date +%s > "$STATE_DIR/taken/$u"
			done
			role_set standby
			rm -f "$STATE_DIR/auto-took" "$WATCH_CRON"
		fi
		for u in "${users[@]}"; do
			user_to_standby "$u"
		done
		log "standby: copies again: the accounts ${users[*]}"
		ok "Copies of $SRC_HOST again: ${users[*]}; their cron jobs here are stopped."
		echo "  Next: $SELF sync ${users[*]}"
		[ -e "$CRON_FILE" ] || echo "  Copying is not on a schedule - start it: $SELF timer 5"
		return 0
	fi
	echo "  This server has been live since $(role_since). If it becomes a standby, the next copy from"
	echo "  $SRC_HOST will REPLACE the sites, the mail and the databases here with the ones from there. Anything written here"
	echo "  after the takeover and not carried over there will be lost."
	echo "  (for chosen accounts only: $SELF standby ACCOUNT...)"
	ask_yn "Are you sure that $SRC_HOST is the live server and this one must become a standby again?" n || {
		echo "  Declined."
		return 0
	}
	role_set standby
	db_state_reset
	auto_disarm
	log "standby: this server is a standby again"
	# the customers' cron jobs stop at once; the account settings are applied
	# again on the next copy, because work has been done here in the meantime
	for f in "$HESTIA"/data/users/*/cron.conf; do
		[ -f "$f" ] || continue
		u="${f%/cron.conf}"
		u="${u##*/}"
		[ -f "$STATE_DIR/digest/$u" ] || [ -f "$STATE_DIR/orig/$u/cron.conf" ] || continue
		sed -i "s/ SUSPENDED='no'/ SUSPENDED='yes'/" "$f" && hrun v-rebuild-cron-jobs "$u"
	done
	rm -f "$STATE_DIR"/digest/* "$STATE_DIR"/failed/* "$STATE_DIR"/partial/* "$STATE_DIR"/taken/* "$STATE_DIR/freeze"
	: > "$STATE_DIR/adopted.new"
	for f in "$STATE_DIR"/status/*.ok; do
		[ -f "$f" ] || continue
		u="${f##*/}"
		printf '%s\n' "${u%.ok}" >> "$STATE_DIR/adopted.new"
	done
	mv -f "$STATE_DIR/adopted.new" "$STATE_DIR/adopted"
	ok "This server is a standby again; the customers' cron jobs here are stopped."
	echo "  Next: $SELF sync (it will apply everything again), then $SELF timer 15"
}

#-------------------------------- Setup ----------------------------------------
do_setup() {
	local role fp line x n=0 both="" pub ans was_host was_pub was_auto
	[ -t 0 ] || die "The setup asks questions - run it from a terminal."
	config_load
	state_init
	was_host="$SRC_HOST" was_pub="$SRC_PUBLIC_IP" was_auto="$AUTO_TAKEOVER"
	role=$(role_get)
	local_facts
	printf '%sStandby server setup%s\n' "$C_B" "$C_0"
	echo "  THIS server will become a copy of another Hestia server - the live one. The accounts here that"
	echo "  also exist there will be overwritten with the data from there. Nothing is changed on the live server."
	if [ "$role" = "active" ]; then
		die "This server is live right now (it took over on $(role_since)). If it really must become a standby, first: $SELF standby"
	fi
	echo
	while :; do
		ask_val "  Address of the live server (IP or name)" "$SRC_HOST"
		SRC_HOST="$REPLY"
		[[ "$SRC_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] && break
		echo "  Invalid address."
	done
	while :; do
		ask_val "  SSH port there" "$SRC_PORT"
		SRC_PORT="$REPLY"
		[[ "$SRC_PORT" =~ ^[0-9]{1,5}$ ]] && [ "$SRC_PORT" -ge 1 ] && [ "$SRC_PORT" -le 65535 ] && break
		echo "  Invalid port."
	done
	config_check

	# a key for this purpose only
	if [ ! -f "$SRC_KEY" ]; then
		mkdir -p "$(dirname "$SRC_KEY")" && chmod 700 "$(dirname "$SRC_KEY")"
		ssh-keygen -q -t ed25519 -N '' -C "hestia-standby@$(hostname)" -f "$SRC_KEY" || die "Could not create the key $SRC_KEY"
		ok "Created an SSH key for this copying only: $SRC_KEY"
	fi
	[ -f "$SRC_KEY.pub" ] || ssh-keygen -y -f "$SRC_KEY" > "$SRC_KEY.pub" || die "Cannot read the key $SRC_KEY"

	# fingerprint of the other server - confirmed once
	tmp_dir
	if ! ssh-keygen -F "$([ "$SRC_PORT" = 22 ] && echo "$SRC_HOST" || echo "[$SRC_HOST]:$SRC_PORT")" -f "$STATE_DIR/known_hosts" > /dev/null 2>&1; then
		step "Fetching the fingerprint of $SRC_HOST"
		ssh-keyscan -T 10 -p "$SRC_PORT" -t ed25519,ecdsa,rsa "$SRC_HOST" > "$TMPD/scan" 2> /dev/null
		[ -s "$TMPD/scan" ] || die "No answer from $SRC_HOST on port $SRC_PORT - check the address, the port and the firewall."
		ssh-keygen -lf "$TMPD/scan" | sed 's/^/    /'
		echo "  Compare it with what this command shows on the live server:"
		echo "    for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf \$f; done"
		ask_yn "  Is this the server?" n || die "Declined - nothing was saved."
		cat "$TMPD/scan" >> "$STATE_DIR/known_hosts"
		chmod 600 "$STATE_DIR/known_hosts"
	fi

	# login with the key
	while ! ssh_open; do
		echo
		if [[ "$CONN_ERR" == *"verification failed"* ]] || [[ "$CONN_ERR" == *"IDENTIFICATION HAS CHANGED"* ]]; then
			echo "  The fingerprint of $SRC_HOST is no longer the one remembered in $STATE_DIR/known_hosts."
			echo "  If the server was reinstalled, delete the old entry and run the setup again:"
			echo "    ssh-keygen -R '$([ "$SRC_PORT" = 22 ] && echo "$SRC_HOST" || echo "[$SRC_HOST]:$SRC_PORT")' -f $STATE_DIR/known_hosts"
			die "Not continuing with an unknown server."
		fi
		echo "  The key is not accepted on $SRC_HOST yet ($CONN_ERR)."
		echo "  On the live server add this line to /root/.ssh/authorized_keys:"
		echo
		echo "    $(cat "$SRC_KEY.pub")"
		echo
		echo "  1) I added it by hand - check again"
		echo "  2) Add it for me (SSH will ask for the root password of $SRC_HOST; it is typed at its own prompt and is not kept)"
		echo "  3) Cancel"
		read -r -p "  Choice [1]: " ans || exit 1
		case "${ans:-1}" in
			2)
				ssh -p "$SRC_PORT" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
					-o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$STATE_DIR/known_hosts" -o GlobalKnownHostsFile=/dev/null \
					"$SRC_USER@$SRC_HOST" 'umask 077; mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys' < "$SRC_KEY.pub" \
					|| echo "  It did not work (root login with a password may be disabled there) - add the line by hand."
				;;
			3) die "Cancelled - the settings were not saved." ;;
		esac
	done
	ok "The connection to $SRC_HOST works."
	x=$(rsh true 2>&1 < /dev/null)
	[ -z "$x" ] || warn "On login, root on $SRC_HOST prints text (from .bashrc or the like): '${x:0:60}'. This breaks rsync and the dumps - remove it for non-interactive sessions."
	remote_facts || die "Cannot read Hestia on $SRC_HOST: $CONN_ERR"
	[ "$R_SAME" = "no" ] || die "The address $SRC_HOST leads to this very server. The script is run on the standby and is given the address of the other, live server."
	systems_match || die "The two servers run different web servers, the site settings cannot be carried over:$SYS_DIFF"
	[ "$R_RSYNC" = "yes" ] || die "There is no rsync on the live server - install it there (apt install rsync) and run again."
	[ -n "$R_DUMP" ] || warn "mysqldump/mariadb-dump was not found on the live server - the databases will not be copied."
	[ "${L_CONF[VERSION]:-}" = "${R_CONF[VERSION]:-}" ] || warn "Different Hestia versions: there ${R_CONF[VERSION]:-?}, here ${L_CONF[VERSION]:-?} - they had better be the same."
	for x in MAIL_SYSTEM DNS_SYSTEM DB_SYSTEM; do
		[ "${L_CONF[$x]:-}" = "${R_CONF[$x]:-}" ] || warn "$x differs: there '${R_CONF[$x]:-none}', here '${L_CONF[$x]:-none}'."
	done
	if [ -n "$R_SEEN" ]; then
		echo "  For better security, restrict the key on the live server to this address only -"
		echo "  put this in front of its line in authorized_keys:  from=\"$R_SEEN\""
	fi

	# the addresses
	pub=""
	for x in "${!R_IPNAT[@]}"; do
		line="${R_IPNAT[$x]:-$x}"
		if ! is_private_ip "$line"; then pub="$line"; fi
	done
	[ -n "$SRC_PUBLIC_IP" ] && pub="$SRC_PUBLIC_IP"
	is_ipv4 "$SRC_HOST" && ! is_private_ip "$SRC_HOST" && [ -z "$SRC_PUBLIC_IP" ] && pub="$SRC_HOST"
	while :; do
		ask_val "  Public address of the live server (the one Cloudflare points to)" "$pub"
		is_ipv4 "$REPLY" && break
		echo "  An IPv4 address is expected."
	done
	SRC_PUBLIC_IP="$REPLY"
	pick_dst_ip || die "Hestia on this server has no IP address at all (v-list-sys-ips)."
	if [ "${#L_IPNAT[@]}" -gt 1 ]; then
		echo "  Addresses of this server: $(for x in "${!L_IPNAT[@]}"; do printf '%s ' "${L_IPNAT[$x]:-$x}"; done)"
		while :; do
			ask_val "  Which address should the sites be bound to here" "$L_DEF_IP"
			local_ip_valid "$REPLY" && break
			echo "  Hestia on this server does not have this address."
		done
		DST_IP="$REPLY"
	else
		DST_IP="$L_DEF_IP"
	fi

	# the accounts
	ARGS_USERS=()
	users_to_sync
	for x in ${SYNC_USERS[@]+"${SYNC_USERS[@]}"}; do
		n=$((n + 1))
		[ -f "$HESTIA/data/users/$x/user.conf" ] && [ ! -f "$STATE_DIR/digest/$x" ] && both+=" $x"
	done
	echo
	echo "  Accounts to copy: $n (without the admin account ${R_CONF[ROOT_USER]:-admin})."
	if [ -n "$both" ]; then
		echo "  ${C_Y}These accounts already exist here too:${C_0}$both"
		echo "  When copying, their sites, mail and databases HERE will be replaced with the ones from $SRC_HOST."
		if ask_yn "  Do you agree to have them overwritten?" n; then
			for x in ${both# }; do grep -qxF -- "$x" "$STATE_DIR/adopted" 2> /dev/null || printf '%s\n' "$x" >> "$STATE_DIR/adopted"; done
		else
			echo "  All right - they will be skipped until you allow it: $SELF sync --adopt ACCOUNT"
		fi
	fi

	if [ "$role" != "standby" ] || [ "$was_host" != "$SRC_HOST" ] || [ "$was_pub" != "$SRC_PUBLIC_IP" ]; then
		auto_disarm
		rm -f "$STATE_DIR/freeze"
		[ "$was_auto" = "yes" ] && warn "Automatic takeover was turned off because the server or the addresses changed - turn it on again: $SELF auto on"
	fi
	# a copy from the previous server does not count as a copy from the new one
	if [ -n "$was_host" ] && [ "$was_host" != "$SRC_HOST" ]; then rm -f "$STATE_DIR/last" "$STATE_DIR/unreachable"; fi
	config_save || die "Cannot write $CONF_FILE"
	if [ "$role" != "standby" ]; then
		role_set standby
		db_state_reset
	fi
	ok "The settings were saved to $CONF_FILE; this server is a standby of $SRC_HOST."
	echo
	echo "  Next:"
	echo "   1. $SELF sync --dry-run     - to see what will change"
	echo "   2. $SELF sync               - the first copy (it may take long)"
	echo "   3. $SELF timer 15           - then on a schedule"
	echo "   4. $SELF auto on            - if you want this server to take over by itself when the live one fails (optional)"
	echo "  Before the first copy, install the same PHP versions here as on the live server (v-add-web-php VERSION)."
	echo "  \"sync --dry-run\" shows which ones are missing; missing web templates are fetched automatically."
	if [[ "${L_CONF[BACKUP_SYSTEM]:-}" =~ (sftp|ftp|b2|rclone) ]]; then
		echo
		warn "Hestia here uploads the nightly backups off the server (${L_CONF[BACKUP_SYSTEM]}). If the storage is the same as the live server's, the archives of the two will mix and push each other out - give this server a separate folder or stop its backups while it is a standby."
	fi
}

#---------------------------------- Menu ---------------------------------------
# From the menu: asks for the scope and starts the takeover.
menu_takeover() {
	local u
	local -a list=()
	config_load || die "No settings ($CONF_FILE) - run: $SELF setup"
	state_init
	ARGS_USERS=()
	if [ "$(role_get)" = "standby" ]; then
		while IFS= read -r u; do
			is_taken "$u" || list+=("$u")
		done < <(copied_users)
		if [ "${#list[@]}" -gt 0 ]; then
			ask_scope "What should this server take over?" "${list[@]}" || {
				echo "  Declined."
				return 0
			}
			[ "$SCOPE" = "users" ] && ARGS_USERS=("${PICKED[@]}")
		fi
	fi
	do_takeover
}
menu_auto() {
	local a m
	echo "  Automatic takeover:"
	echo "   1) Turn on or change its settings"
	echo "   2) Turn off"
	echo "   3) Pause - before a planned restart of the live server"
	echo "   4) Check what it sees right now (no changes)"
	echo "   5) Resume copying that was stopped because of a changed page"
	echo "   6) Under Attack in Cloudflare - turn on or put back by hand"
	echo "   0) Back"
	read -r -p "  Choice: " a || exit 0
	case "$a" in
		1) sub do_auto on ;;
		2) sub do_auto off ;;
		3)
			read -r -p "  For how many minutes (0 = end the pause): " m || exit 0
			[ -n "$m" ] && sub do_auto pause "$m"
			;;
		4) sub do_auto test ;;
		5) sub do_unfreeze ;;
		6)
			read -r -p "  on = turn on, off = put back the previous setting: " m || exit 0
			case "$m" in on | off) sub do_attack "$m" ;; esac
			;;
	esac
}
do_menu() {
	local a m
	while :; do
		config_load > /dev/null 2>&1
		echo
		printf '%shestia-standby%s - role: %s' "$C_B" "$C_0" "$(role_get | sed 's/standby/standby (replica)/; s/active/LIVE/; s/none/not set up/')"
		[ -n "$SRC_HOST" ] && printf ', the other server: %s' "$SRC_HOST"
		echo
		echo "  1) Setup"
		echo "  2) Check what would change (no changes made)"
		echo "  3) Copy now"
		echo "  4) Status"
		echo "  5) Copy schedule"
		echo "  6) Take over by hand - the whole server or chosen accounts"
		echo "  7) Automatic takeover - turn on, turn off, pause, check"
		echo "  8) Revert the last change in Cloudflare"
		echo "  9) Back to being a copy - the whole server or chosen accounts"
		echo "  0) Exit"
		read -r -p "Choice: " a || exit 0
		case "$a" in
			1) sub do_setup ;;
			2) DRY="yes" sub do_sync ;;
			3) DRY="no" sub do_sync ;;
			4) sub do_status ;;
			5)
				read -r -p "  Every how many minutes (1, 2, 5, 10, 15, 30, 60...) or off: " m || exit 0
				[ -n "$m" ] && sub do_timer "$m"
				;;
			6) sub menu_takeover ;;
			7) menu_auto ;;
			8) sub do_cf_undo ;;
			9) sub do_standby ;;
			0 | q | Q) exit 0 ;;
		esac
	done
}

#---------------------------------- Start --------------------------------------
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
				shift || die "--cf-token-file needs a path to a file."
				ENVSET[CF_TOKEN_FILE]="$CF_TOKEN_FILE"
				;;
			--cf-old-ip)
				CF_OLD_IP="${1:-}"
				shift || die "--cf-old-ip needs an address."
				;;
			--cf-new-ip)
				CF_NEW_IP="${1:-}"
				shift || die "--cf-new-ip needs an address."
				;;
			--cf-token | --cf-token=*)
				die "The token is not given on the command line - it shows in the process list and stays in the shell history. Use --cf-token-file FILE, the CF_API_TOKEN variable, or type it when the script asks."
				;;
			-*) die "Unknown option: $a (see $SELF --help)" ;;
			*)
				if [ -z "$cmd" ]; then
					cmd="$a"
				elif [[ "$cmd" =~ ^(sync|takeover|promote|standby|demote)$ ]]; then
					[[ "$a" =~ $RE_USER ]] || die "Invalid account name: '$a'"
					in_list "$a" "${ARGS_USERS[*]:-}" || ARGS_USERS+=("$a")
				elif [ "$cmd" = "timer" ] && [ -z "${TIMER_ARG:-}" ]; then
					TIMER_ARG="$a"
				elif [ "$cmd" = "attack" ] && [ -z "${AUTO_ARG:-}" ]; then
					AUTO_ARG="$a"
				elif [ "$cmd" = "auto" ] && [ -z "${AUTO_ARG:-}" ]; then
					AUTO_ARG="$a"
				elif [ "$cmd" = "auto" ] && [ "$AUTO_ARG" = "pause" ] && [ -z "$AUTO_ARG2" ]; then
					AUTO_ARG2="$a"
				else
					die "Unneeded argument: $a (see $SELF --help)"
				fi
				;;
		esac
	done
	if [ -n "$CF_OLD_IP" ] && ! is_ipv4 "$CF_OLD_IP"; then die "Invalid address for --cf-old-ip: '$CF_OLD_IP'"; fi
	if [ -n "$CF_NEW_IP" ] && ! is_ipv4 "$CF_NEW_IP"; then die "Invalid address for --cf-new-ip: '$CF_NEW_IP'"; fi
	preflight
	case "$cmd" in
		"") do_menu ;;
		setup) do_setup ;;
		sync) do_sync ;;
		status) do_status ;;
		timer) do_timer "${TIMER_ARG:-}" ;;
		takeover | promote) do_takeover ;;
		auto) do_auto "${AUTO_ARG:-}" "$AUTO_ARG2" ;;
		watch) do_watch ;;
		cf-undo) do_cf_undo ;;
		unfreeze) do_unfreeze ;;
		attack) do_attack "${AUTO_ARG:-}" ;;
		standby | demote) do_standby ;;
		*) die "Unknown command: $cmd (see $SELF --help)" ;;
	esac
}
TIMER_ARG=""
AUTO_ARG=""
AUTO_ARG2=""
main "$@"
