#!/bin/sh
# Render the BSFChat deployment config from .env.
#
#   ./setup.sh          render config/*.toml and nginx/bsfchat.conf
#   ./setup.sh --check  validate .env and the rendered files, change nothing
#
# Everything under config/ and nginx/ is generated. The tracked sources are
# the *.template files next to them; .env is the only thing you edit.
#
# POSIX sh on purpose — this runs on whatever minimal VPS image you landed
# on, with no bash/gettext/python assumed.

set -eu

# Everything this script creates is either a secret or config for a secret:
# .env, the rendered server.toml and turnserver.conf all carry the TURN shared
# secret, and the data directories hold the message database. Default to
# owner-only and widen deliberately below, rather than creating files at
# whatever umask the operator's shell happens to have and hoping.
#
# This also closes a narrower hole: the .env.tmp written during TURN_SECRET
# generation was created at the ambient umask and only chmod'ed after the
# rename, so the freshly generated secret was briefly world-readable.
umask 077

cd "$(dirname "$0")"

# uids the container images run as. The rendered configs are bind-mounted into
# containers that are NOT root, so a root-owned 0640 file is a file the
# container cannot read — which presents as the service exiting at startup with
# a message that reads like an application bug. Keep these in sync with
# server/Dockerfile (USER 10001:10001) and with the coturn image, which runs as
# nobody:nogroup.
SERVER_UID=10001
COTURN_UID=${COTURN_UID:-65534}

# Absolute path of this deployment, for the systemd unit. Every path in a unit
# file has to be absolute, and a unit with the wrong one fails in the quietest
# way there is: a timer that fires on schedule forever and never produces a
# backup. -P so that a deployment reached through a symlink gets the real path
# written into the unit rather than a link that may not resolve the same way
# for systemd.
DEPLOY_DIR=$(pwd -P)

CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

die() { printf '\n  ERROR: %s\n\n' "$1" >&2; exit 1; }

# systemd splits ExecStart on whitespace and there is no way to quote a path
# through the rendering done here, so a deployment directory with a space in it
# would render a unit that parses as a different command with different
# arguments. Refuse rather than write one: the failure is a nightly backup that
# never runs, which is invisible until it is needed.
case "$DEPLOY_DIR" in
    *[[:space:]]*)
        die "This deployment's directory contains whitespace:
           $DEPLOY_DIR
         systemd splits a unit's ExecStart on whitespace, so the nightly backup
         unit cannot be rendered for this path. Move the deployment somewhere
         without spaces in the path." ;;
esac

# Warn when the nginx config installed on this box is not the one this repo
# renders.
#
# This exists because of a real outage. Production ran for months with
# `proxy_read_timeout 60s` hand-edited into /etc/nginx/sites-enabled/bsfchat,
# while nginx/bsfchat.conf.template here said 330s the whole time. Nothing
# noticed: nginx does not care where its config came from, and the rendered
# file sitting in this directory is not the file nginx reads. A bot parking a
# /sync long poll at the protocol maximum was cut off every 60 seconds and
# went silent for fifteen minutes while reporting itself healthy. See
# "Long polls, proxy timeouts, and the ceiling you cannot raise" in README.md.
#
# A warning, never a failure: a deployment may legitimately have local edits
# (a second server_name, an extra location), and refusing to run over a diff
# would just teach people to skip this script. The point is that the drift is
# SAID OUT LOUD once per run instead of discovered during an incident.
check_installed_nginx() {
    installed=""
    for candidate in /etc/nginx/sites-enabled/bsfchat \
                     /etc/nginx/sites-available/bsfchat \
                     /etc/nginx/conf.d/bsfchat.conf; do
        [ -e "$candidate" ] && { installed=$candidate; break; }
    done
    [ -n "$installed" ] || return 0
    [ -r "$installed" ] || return 0          # not root; say nothing rather than guess
    cmp -s "$installed" nginx/bsfchat.conf && return 0

    note "WARNING: $installed differs from nginx/bsfchat.conf."
    note "         The installed file is what nginx actually serves; this one is"
    note "         only what the templates render. See it with:"
    note "             diff -u $installed nginx/bsfchat.conf"
    note "         If the box is right, fix nginx/bsfchat.conf.template so the"
    note "         next run does not reinstate the difference. If this file is"
    note "         right, install it and reload:"
    note "             cp nginx/bsfchat.conf $installed && nginx -t && systemctl reload nginx"
}

# Same class of problem as check_installed_nginx, same treatment: rendering a
# unit file is not installing it, and systemd reads its own copy under
# /etc/systemd/system. A stale installed unit here means the nightly backup is
# running with the previous retention period — or against the previous
# directory, in which case it has not been running at all.
check_installed_unit() {
    installed=/etc/systemd/system/bsfchat-backup.service
    [ -e "$installed" ] || return 0
    [ -r "$installed" ] || return 0          # not root; say nothing rather than guess
    cmp -s "$installed" systemd/bsfchat-backup.service && return 0

    note "WARNING: $installed differs from systemd/bsfchat-backup.service."
    note "         systemd runs the installed copy, so the nightly backup may be"
    note "         using a different retention period or directory than the one"
    note "         rendered here. See it with:"
    note "             diff -u $installed systemd/bsfchat-backup.service"
    note "         If this file is right:"
    note "             cp systemd/bsfchat-backup.service $installed"
    note "             systemctl daemon-reload"
}
note() { printf '  %s\n' "$1"; }

# ---------------------------------------------------------------------------
# Who is running this, against which Docker
# ---------------------------------------------------------------------------
# The rendered configs and data directories have to be owned by the uids the
# containers run as, and only root can chown to those. On a rootful Docker
# host — the default install — a non-root run cannot do that, and used to
# print a NOTE, say "Done" and leave containers that then failed in ways that
# read like application bugs. Refuse instead. Rootless Docker and userns-remap
# are the cases where a non-root run is right: there the container uids map
# onto the invoking user's range and the chown is not wanted.
#
# BSFCHAT_DOCKER_MODE=rootful|rootless|userns overrides the detection, for a
# host where `docker info` is not reachable from this shell.
detect_docker_mode() {
    if [ -n "${BSFCHAT_DOCKER_MODE:-}" ]; then
        printf '%s\n' "$BSFCHAT_DOCKER_MODE"; return 0
    fi
    command -v docker >/dev/null 2>&1 || { echo unknown; return 0; }
    opts=$(docker info --format '{{json .SecurityOptions}}' 2>/dev/null) ||
        { echo unknown; return 0; }
    case "$opts" in
        *rootless*) echo rootless ;;
        *userns*)   echo userns ;;
        *)          echo rootful ;;
    esac
}

IS_ROOT=0
[ "$(id -u)" = 0 ] && IS_ROOT=1

if [ "$CHECK_ONLY" = 0 ] && [ "$IS_ROOT" = 0 ]; then
    DOCKER_MODE=$(detect_docker_mode)
    case "$DOCKER_MODE" in
        rootless|userns) ;;
        rootful)
            die "setup.sh needs root on this host: Docker here is rootful, and the
         rendered configs and data/ must be chowned to the container uids
         ($SERVER_UID, $COTURN_UID), which only root can do. Run:
             sudo ./setup.sh" ;;
        unknown)
            die "Could not ask Docker whether it runs rootless (docker is not
         installed, or this user cannot reach its socket). On a standard
         rootful install, run:
             sudo ./setup.sh
         If this host really runs rootless Docker or userns-remap, say so:
             BSFCHAT_DOCKER_MODE=rootless ./setup.sh" ;;
        *)
            die "BSFCHAT_DOCKER_MODE must be rootful, rootless or userns, got: $DOCKER_MODE" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Load .env — parsed, not sourced
# ---------------------------------------------------------------------------
if [ ! -f .env ]; then
    [ "$CHECK_ONLY" = 1 ] && die ".env does not exist. Run: cp .env.example .env"
    note "No .env found — creating one from .env.example."
    cp .env.example .env
    chmod 600 .env
    die ".env created. Edit it (at minimum CHAT_HOST, ID_HOST, TURN_HOST and
         TURN_EXTERNAL_IP), then run ./setup.sh again."
fi

# .env used to be `. ./.env`: executed as shell, so a stray $(...) or backtick
# in a value ran, and whatever came out was then pasted into sed and into
# config files unchecked. Now it is read as data, the way docker compose reads
# it — KEY=value, optionally "quoted" or 'quoted', an unquoted value ending at
# ` #` — and only the keys this script knows are taken. Every value is then
# validated below before it goes anywhere near a template.
ENV_KEYS="CHAT_HOST ID_HOST TURN_HOST TURN_REALM TURN_PORT TURN_MIN_PORT
          TURN_MAX_PORT TURN_SECRET TURN_EXTERNAL_IP TURN_DENIED_PEER_IPS
          MAX_UPLOAD_MB REGISTRATION_ENABLED ALLOW_PEER_TO_PEER BSFCHAT_TAG
          BSFCHAT_SERVER_TAG BSFCHAT_IDENTITY_TAG PUSH_ENABLED SUPPORT_CONTACT
          COTURN_TAG BACKUP_RETENTION_DAYS BACKUP_KEEP_MIN
          TLS_MODE TLS_CERT TLS_KEY"
# .env is the only input: a value exported in the calling shell must not
# stand in for one missing from the file.
for key in $ENV_KEYS; do unset "$key"; done
# shellcheck disable=SC2086  # deliberate: flatten the list to one line
ENV_KEYS_FLAT=" $(echo $ENV_KEYS) "

CR=$(printf '\r')
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
    lineno=$(( lineno + 1 ))
    line=${line%"$CR"}
    # Leading whitespace, then skip blanks and comments.
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in 'export '*) line=${line#export }; line=${line#"${line%%[![:space:]]*}"} ;; esac
    case "$line" in
        *=*) ;;
        *) die ".env line $lineno is not KEY=value:
           $line" ;;
    esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
        ''|[0-9]*|*[!A-Za-z0-9_]*) die ".env line $lineno: '$key' is not a valid variable name." ;;
    esac
    case "$value" in
        \"*)
            value=${value#\"}
            case "$value" in *\"*) ;; *) die ".env line $lineno ($key): unterminated \" quote." ;; esac
            rest=${value#*\"}; value=${value%%\"*}
            rest=${rest%%[[:space:]]#*}
            case "$rest" in *[![:space:]]*) die ".env line $lineno ($key): text after the closing quote." ;; esac ;;
        \'*)
            value=${value#\'}
            case "$value" in *\'*) ;; *) die ".env line $lineno ($key): unterminated ' quote." ;; esac
            rest=${value#*\'}; value=${value%%\'*}
            rest=${rest%%[[:space:]]#*}
            case "$rest" in *[![:space:]]*) die ".env line $lineno ($key): text after the closing quote." ;; esac ;;
        *)
            # Unquoted: an inline comment starts at whitespace + '#'.
            case "$value" in *[[:space:]]#*) value=${value%%[[:space:]]#*} ;; esac
            value=${value%"${value##*[![:space:]]}"} ;;
    esac
    case "$ENV_KEYS_FLAT" in
        *" $key "*) eval "$key=\$value" ;;
    esac
done < .env

# ---------------------------------------------------------------------------
# Validate
# ---------------------------------------------------------------------------
# Every value below ends up inside a TOML string, an nginx directive, a
# coturn option or a systemd unit, and is spliced in by sed. Each is checked
# against what it actually is — a hostname, a port, an address — rather than
# against a list of dangerous characters, so a |, &, quote, backslash, space
# or ; cannot reach a template at all.
for var in CHAT_HOST ID_HOST TURN_HOST TURN_REALM TURN_PORT \
           TURN_MIN_PORT TURN_MAX_PORT MAX_UPLOAD_MB \
           REGISTRATION_ENABLED ALLOW_PEER_TO_PEER BSFCHAT_TAG COTURN_TAG; do
    eval "val=\${$var:-}"
    [ -n "$val" ] || die "$var is empty in .env"
done

# RFC 1123 hostname: dot-separated labels of letters, digits and hyphens, each
# 1-63 long and not starting or ending with a hyphen, 253 characters at most.
is_hostname() {
    h="$1"
    [ -n "$h" ] && [ "${#h}" -le 253 ] || return 1
    case "$h" in *[!A-Za-z0-9.-]*|.*|*.|*..*) return 1 ;; esac
    old_ifs=$IFS; IFS=.
    # shellcheck disable=SC2086
    set -- $h
    IFS=$old_ifs
    for label in "$@"; do
        [ "${#label}" -le 63 ] || return 1
        case "$label" in -*|*-) return 1 ;; esac
    done
    return 0
}
is_uint() {
    case "$1" in ''|*[!0-9]*) return 1 ;; 0) return 0 ;; 0*) return 1 ;; esac
    [ "${#1}" -le 9 ]
}
is_port() { is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_ipv4() {
    case "$1" in *[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    old_ifs=$IFS; IFS=.
    # shellcheck disable=SC2086
    set -- $1
    IFS=$old_ifs
    [ "$#" = 4 ] || return 1
    for octet in "$@"; do
        is_uint "$octet" && [ "$octet" -le 255 ] || return 1
    done
}
# Shape only — hex groups and colons, at least two colons, an optional
# trailing dotted quad. coturn does the real parse; this keeps anything that
# is not an address out of the file.
is_ipv6() {
    case "$1" in *[!0-9A-Fa-f:.]*|*:::*) return 1 ;; *:*:*) ;; *) return 1 ;; esac
    [ "${#1}" -le 45 ]
}
is_ip() { is_ipv4 "$1" || is_ipv6 "$1"; }
is_bool() { case "$1" in true|false) return 0 ;; *) return 1 ;; esac; }
# A Docker tag: [A-Za-z0-9_.-], not starting with . or -, at most 128.
is_tag() {
    case "$1" in ''|.*|-*|*[!A-Za-z0-9_.-]*) return 1 ;; esac
    [ "${#1}" -le 128 ]
}
# An absolute path made only of characters that mean nothing to nginx, sed,
# TOML or systemd: no whitespace, quotes, ;, $, %, backslash, | or &.
is_safe_path() {
    case "$1" in /*) ;; *) return 1 ;; esac
    case "$1" in *[!A-Za-z0-9._/@+:,~=-]*) return 1 ;; esac
}

for var in CHAT_HOST ID_HOST TURN_HOST TURN_REALM; do
    eval "val=\$$var"
    is_hostname "$val" || die "$var is not a valid hostname: $val
         Use a plain DNS name (letters, digits, hyphens and dots), no scheme,
         port, path, quotes or spaces."
done
for var in TURN_PORT TURN_MIN_PORT TURN_MAX_PORT; do
    eval "val=\$$var"
    is_port "$val" || die "$var must be a port number from 1 to 65535, got: $val"
done
is_uint "$MAX_UPLOAD_MB" && [ "$MAX_UPLOAD_MB" -ge 1 ] ||
    die "MAX_UPLOAD_MB must be a whole number of megabytes, got: $MAX_UPLOAD_MB"
# Defaulted rather than required, so an .env from before this setting existed
# still renders: on, allowing only BSFChat's gateway (see server.toml).
PUSH_ENABLED=${PUSH_ENABLED:-true}
for var in REGISTRATION_ENABLED ALLOW_PEER_TO_PEER PUSH_ENABLED; do
    eval "val=\$$var"
    is_bool "$val" || die "$var must be true or false, got: $val"
done
for var in BSFCHAT_TAG COTURN_TAG BSFCHAT_SERVER_TAG BSFCHAT_IDENTITY_TAG; do
    eval "val=\${$var:-}"
    # The two per-image pins are optional: empty means "follow BSFCHAT_TAG".
    [ -n "$val" ] || continue
    is_tag "$val" || die "$var is not a valid image tag: $val"
    # BSFChat image tags carry no "v": git tag v0.0.53-rc.2 is published as
    # :0.0.53-rc.2, so a "v" pin names an image that does not exist and
    # `docker compose pull` fails with "manifest unknown".
    case "$var:$val" in
        COTURN_TAG:*) ;;
        *:v[0-9]*)
            die "$var=$val — BSFChat image tags have no leading v.
         The git tag $val is published as the image tag ${val#v}:
             $var=${val#v}" ;;
    esac
done
is_safe_path "$DEPLOY_DIR" || die "This deployment's directory contains characters that cannot be
         written safely into the systemd unit:
           $DEPLOY_DIR
         Move it to a plain path such as /opt/bsfchat."

case "$CHAT_HOST" in
    *example.com|*yourdomain.com|localhost)
        die "CHAT_HOST is still the placeholder ($CHAT_HOST). Set your real domain in .env." ;;
esac
case "$ID_HOST" in
    *example.com|*yourdomain.com)
        die "ID_HOST is still the placeholder ($ID_HOST). Set your real domain in .env." ;;
esac
case "$TURN_HOST" in
    *example.com|*yourdomain.com)
        die "TURN_HOST is still the placeholder ($TURN_HOST). Set your real domain in .env." ;;
esac
# TURN_REALM was not checked here, so a .env that left it at the placeholder
# rendered "successfully" and only failed later in --check, which most people
# never run. Same class of mistake as the three above; same treatment.
case "$TURN_REALM" in
    *example.com|*yourdomain.com)
        die "TURN_REALM is still the placeholder ($TURN_REALM). It must match the
         realm the chat server uses, which is CHAT_HOST. Set it in .env." ;;
esac

# TURN_EXTERNAL_IP: the single most commonly skipped setting, and skipping it
# breaks every relayed call with no error anywhere. Refuse to render without it.
if [ -z "${TURN_EXTERNAL_IP:-}" ]; then
    die "TURN_EXTERNAL_IP is not set in .env.

         coturn advertises the address it sees on its own interface. On a NATed
         VPS that is a private address, so relayed calls fail silently — the
         allocation succeeds and the media goes nowhere.

         Find your public address:   curl -4 https://ifconfig.me
         then set TURN_EXTERNAL_IP in .env and re-run ./setup.sh."
fi
# PUBLIC or PUBLIC/PRIVATE, coturn's own syntax. Both halves are denied as
# relay peers in turnserver.conf, so the relay cannot be pointed at this host.
TURN_PUBLIC_IP=${TURN_EXTERNAL_IP%%/*}
TURN_PRIVATE_IP=${TURN_EXTERNAL_IP#*/}
case "$TURN_PRIVATE_IP" in */*) die "TURN_EXTERNAL_IP has more than one '/': $TURN_EXTERNAL_IP" ;; esac
is_ip "$TURN_PUBLIC_IP" && is_ip "$TURN_PRIVATE_IP" ||
    die "TURN_EXTERNAL_IP must be an IP address, or PUBLIC/PRIVATE, got: $TURN_EXTERNAL_IP"
case "$TURN_PUBLIC_IP" in
    10.*|127.*|192.168.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
        note "WARNING: TURN_EXTERNAL_IP=$TURN_EXTERNAL_IP is a private address."
        note "         Unless this is a LAN-only deployment, relayed calls will"
        note "         not work from the internet. Use your public IP." ;;
esac
# Further addresses of this host to keep the relay away from (its IPv6
# address, a floating IP): space- or comma-separated, each an address or an
# A-B range in coturn's syntax.
TURN_DENIED_PEER_IPS=$(printf '%s' "${TURN_DENIED_PEER_IPS:-}" | tr ',' ' ')
for entry in $TURN_DENIED_PEER_IPS; do
    lo=${entry%%-*}; hi=${entry#*-}
    is_ip "$lo" && is_ip "$hi" ||
        die "TURN_DENIED_PEER_IPS: '$entry' is not an IP address or an A-B range."
done

# Who users contact when they cannot sign in: shown by the identity service
# on its forgot-password page. Optional (empty shows generic advice). An email
# address or an https:// URL, from characters that are inert in a TOML string
# and in sed — the identity service itself takes printable ASCII up to 256.
SUPPORT_CONTACT=${SUPPORT_CONTACT:-}
if [ -n "$SUPPORT_CONTACT" ]; then
    case "$SUPPORT_CONTACT" in
        *[!A-Za-z0-9._%+@:/?=~#-]*)
            die "SUPPORT_CONTACT may contain only letters, digits and . _ % + @ : / ? = ~ # -
         (an email address or an https:// URL), got: $SUPPORT_CONTACT" ;;
        https://?*|[!@]*@?*.?*) ;;
        *)  die "SUPPORT_CONTACT must be an email address or an https:// URL, got: $SUPPORT_CONTACT" ;;
    esac
    [ "${#SUPPORT_CONTACT}" -le 256 ] || die "SUPPORT_CONTACT is longer than 256 characters."
fi

# The chat server's link-preview fetcher must not be pointed back at this
# host through its own public address, which no built-in rule can know. The
# same addresses the relay is kept away from: TURN_EXTERNAL_IP (both halves)
# and the single addresses in TURN_DENIED_PEER_IPS (an A-B range has no CIDR
# form here; list such hosts individually if they matter). Rendered as the
# body of a TOML array.
URL_PREVIEW_IP_DENYLIST="\"$TURN_PUBLIC_IP\""
[ "$TURN_PRIVATE_IP" = "$TURN_PUBLIC_IP" ] ||
    URL_PREVIEW_IP_DENYLIST="$URL_PREVIEW_IP_DENYLIST, \"$TURN_PRIVATE_IP\""
for entry in $TURN_DENIED_PEER_IPS; do
    case "$entry" in *-*) continue ;; esac
    URL_PREVIEW_IP_DENYLIST="$URL_PREVIEW_IP_DENYLIST, \"$entry\""
done

# TURN secret: generate rather than ship a placeholder that "works" locally
# (matching CHANGE_ME on both sides) and fails only across real NAT.
if [ -z "${TURN_SECRET:-}" ] || [ "$TURN_SECRET" = "CHANGE_ME_TURN_SECRET" ]; then
    [ "$CHECK_ONLY" = 1 ] && die "TURN_SECRET is unset in .env. Run ./setup.sh to generate one."
    command -v openssl >/dev/null 2>&1 || die "TURN_SECRET is unset and openssl is not installed.
         Set TURN_SECRET in .env to 64 random hex characters."
    TURN_SECRET="$(openssl rand -hex 32)"
    # Keep .env's owner. Under sudo the rewrite would otherwise hand the file
    # to root, and a later `docker compose` as the operator could not read it.
    # shellcheck disable=SC2012  # one file we name ourselves
    env_owner=$(ls -nd .env | awk '{print $3":"$4}')
    # Replace in place, whether the key is present-but-empty or absent.
    if grep -q '^TURN_SECRET=' .env; then
        sed "s|^TURN_SECRET=.*|TURN_SECRET=$TURN_SECRET|" .env > .env.tmp && mv .env.tmp .env
    else
        printf 'TURN_SECRET=%s\n' "$TURN_SECRET" >> .env
    fi
    chmod 600 .env
    chown "$env_owner" .env 2>/dev/null || true
    note "Generated a new TURN_SECRET and wrote it to .env."
fi
# Lands inside a TOML string and a coturn option: no quotes, backslashes,
# whitespace or sed metacharacters. `openssl rand -hex 32` is the expected
# shape; base64 is tolerated.
case "$TURN_SECRET" in
    *[!A-Za-z0-9+/=_.-]*) die "TURN_SECRET may contain only letters, digits and + / = _ . -
         Generate one with: openssl rand -hex 32" ;;
esac
[ "${#TURN_SECRET}" -ge 16 ] || die "TURN_SECRET is too short (${#TURN_SECRET} characters). Use: openssl rand -hex 32"

if [ "$TURN_MIN_PORT" -ge "$TURN_MAX_PORT" ]; then
    die "TURN_MIN_PORT ($TURN_MIN_PORT) must be below TURN_MAX_PORT ($TURN_MAX_PORT)"
fi
RELAY_PORTS=$(( TURN_MAX_PORT - TURN_MIN_PORT + 1 ))
# coturn's server-wide allocation cap, from the range: three quarters of it,
# so one flood of allocations hits the quota (a clean 486 to the client)
# before it exhausts every port. 1500 for the default 2001-port range.
TURN_TOTAL_QUOTA=$(( RELAY_PORTS * 3 / 4 ))
if [ "$RELAY_PORTS" -lt 500 ]; then
    note "WARNING: only $RELAY_PORTS relay ports configured."
    note "         A call of N people needs N*(N-1)*2 of them; a 5-way call"
    note "         alone burns 40. Widen TURN_MIN_PORT/TURN_MAX_PORT."
fi

# nginx gets a little headroom over the server's own limit so that an
# oversized upload is rejected by the server (proper JSON error) rather than
# by nginx (bare HTML 413 the client cannot interpret).
NGINX_MAX_BODY_MB=$(( MAX_UPLOAD_MB + 8 ))

# How long the nightly backup keeps its archives. Defaulted rather than
# required, so an existing .env from before this setting existed still renders
# — but defaulted to the thirty days bsfchat.com/privacy names as its
# intention (it currently says backups have no automatic expiry), not to
# something permissive, because the unit rendered from it is what makes that
# intention true.
BACKUP_RETENTION_DAYS=${BACKUP_RETENTION_DAYS:-30}
case "$BACKUP_RETENTION_DAYS" in
    ''|*[!0-9]*) die "BACKUP_RETENTION_DAYS must be a whole number of days, got:
         $BACKUP_RETENTION_DAYS" ;;
esac
[ "$BACKUP_RETENTION_DAYS" -ge 1 ] ||
    die "BACKUP_RETENTION_DAYS is $BACKUP_RETENTION_DAYS. A retention period of
         zero days would delete each night's backup as soon as it was taken.
         To stop taking backups, disable bsfchat-backup.timer instead."
# Strict (0) unless the operator opts in; see .env.example for the trade.
BACKUP_KEEP_MIN=${BACKUP_KEEP_MIN:-0}
case "$BACKUP_KEEP_MIN" in
    ''|*[!0-9]*) die "BACKUP_KEEP_MIN must be a whole number of archives, got:
         $BACKUP_KEEP_MIN" ;;
esac
if [ "$BACKUP_KEEP_MIN" -gt 0 ]; then
    note "NOTE: BACKUP_KEEP_MIN=$BACKUP_KEEP_MIN — the newest $BACKUP_KEEP_MIN backup(s) are never"
    note "      deleted for age, so failing backups can hold data past the"
    note "      $BACKUP_RETENTION_DAYS-day period. Say so in your privacy policy if you rely on it."
fi
if [ "$BACKUP_RETENTION_DAYS" -gt 30 ]; then
    note "WARNING: BACKUP_RETENTION_DAYS=$BACKUP_RETENTION_DAYS, but bsfchat.com/privacy"
    note "         names thirty days as its intended period. Every archive is a complete plaintext copy"
    note "         of every message on this server, the OIDC signing key and the"
    note "         TURN secret. If you run your own BSFChat this is your call —"
    note "         but say the real number in whatever you have told your users."
fi

# ---------------------------------------------------------------------------
# Origin TLS
# ---------------------------------------------------------------------------
# TLS_MODE decides which server blocks nginx/bsfchat.conf gets, so turning
# TLS on is a line in .env and a re-run — never an edit to the rendered file,
# which the next ./setup.sh would silently overwrite with an HTTP-only one.
#
#   off          port 80 only, proxying. For getting a certificate, or for a
#                box that is genuinely never on the internet.
#   letsencrypt  443 for both hosts from ONE certificate covering both names,
#                at /etc/letsencrypt/live/CHAT_HOST/ — which is where a single
#                `certbot certonly -d CHAT_HOST -d ID_HOST` puts it. Port 80
#                keeps the ACME path and redirects everything else.
#   custom       as letsencrypt, but from TLS_CERT / TLS_KEY (for example a
#                Cloudflare Origin CA certificate). One certificate for both
#                hosts here too, so it must name both (or a wildcard).
TLS_MODE=${TLS_MODE:-off}
case "$TLS_MODE" in
    off)
        TLS_CERT=""; TLS_KEY="" ;;
    letsencrypt)
        # Overridable for a certbot lineage that is not named after CHAT_HOST
        # (chat.example.com-0001, or a --cert-name you chose).
        TLS_CERT=${TLS_CERT:-/etc/letsencrypt/live/$CHAT_HOST/fullchain.pem}
        TLS_KEY=${TLS_KEY:-/etc/letsencrypt/live/$CHAT_HOST/privkey.pem} ;;
    custom)
        [ -n "${TLS_CERT:-}" ] && [ -n "${TLS_KEY:-}" ] ||
            die "TLS_MODE=custom needs TLS_CERT and TLS_KEY in .env (absolute paths
         to the certificate chain and private key)." ;;
    *)
        die "TLS_MODE must be off, letsencrypt or custom, got: $TLS_MODE" ;;
esac
if [ "$TLS_MODE" != off ]; then
    for var in TLS_CERT TLS_KEY; do
        eval "val=\$$var"
        is_safe_path "$val" || die "$var must be an absolute path without spaces, quotes or ;, got: $val"
    done
    TLS_ON=1
else
    TLS_ON=0
fi

# Does the certificate nginx is about to be pointed at exist, and is it the
# one for this key and these names? nginx refuses to start without the files,
# and a reload with a broken config leaves the old one serving and says so
# only in the journal — so find out here, where it is a sentence.
#
# Fatal under --check. Under a render it is a warning: rendering before the
# certificate exists is a legitimate order of operations, installing is not.
check_tls_files() {
    [ "$TLS_ON" = 1 ] || return 0
    report=die
    [ "$CHECK_ONLY" = 1 ] || report=tls_warn
    for f in "$TLS_CERT" "$TLS_KEY"; do
        if [ -f "$f" ]; then
            [ -r "$f" ] && continue
            # Exists but unreadable: the key is normally root-only (0600), and
            # without this openssl's failure below would read as "not a PEM
            # key", which sends people looking for a broken file.
            if [ "$IS_ROOT" = 0 ]; then
                $report "$f exists but this user cannot read it (it is
         normally root-only), so it could not be checked. Run:
             sudo ./setup.sh --check"
            else
                $report "$f exists but cannot be read, even as root. Check its
         permissions and any mandatory access control (SELinux, AppArmor)."
            fi
            return 0
        fi
        if [ "$IS_ROOT" = 0 ] && ! { [ -d "${f%/*}" ] && [ -x "${f%/*}" ]; }; then
            # /etc/letsencrypt/live is root-only, so a non-root check cannot tell
            # "missing" from "not allowed to look". Under --check that is a
            # failure, not a pass: a check that cannot see the certificate has
            # not checked it.
            $report "cannot see $f as a non-root user (its directory is not
         readable), so the certificate was NOT checked. Run:
             sudo ./setup.sh --check"
            return 0
        fi
        $report "TLS_MODE=$TLS_MODE, but $f does not exist.
         nginx will refuse to load nginx/bsfchat.conf until it does.
         For letsencrypt, issue the certificate first with TLS_MODE=off (see
         \"Reverse Proxy\" in README.md); for custom, check TLS_CERT/TLS_KEY."
        return 0
    done
    command -v openssl >/dev/null 2>&1 || return 0
    cert_pub=$(openssl x509 -noout -pubkey -in "$TLS_CERT" 2>/dev/null) || {
        $report "$TLS_CERT is not a PEM certificate openssl can read."; return 0; }
    key_pub=$(openssl pkey -pubout -in "$TLS_KEY" 2>/dev/null) || {
        $report "$TLS_KEY is not a PEM private key openssl can read."; return 0; }
    [ "$cert_pub" = "$key_pub" ] || {
        $report "$TLS_KEY is not the private key for $TLS_CERT."; return 0; }
    # Names. Best effort: -ext needs OpenSSL 1.1.1. A wildcard covers exactly
    # one label.
    sans=$(openssl x509 -noout -ext subjectAltName -in "$TLS_CERT" 2>/dev/null |
           tr ',' '\n' | sed -n 's/^[[:space:]]*DNS://p') || sans=""
    [ -n "$sans" ] || return 0
    for h in "$CHAT_HOST" "$ID_HOST"; do
        covered=0
        for san in $sans; do
            [ "$san" = "$h" ] && covered=1
            [ "$san" = "*.${h#*.}" ] && covered=1
        done
        [ "$covered" = 1 ] || note "WARNING: $TLS_CERT does not name $h; browsers and clients will reject it."
    done
    openssl x509 -noout -checkend 0 -in "$TLS_CERT" >/dev/null 2>&1 ||
        $report "$TLS_CERT has expired."
    return 0
}
tls_warn() { note "WARNING: $1"; }

# ---------------------------------------------------------------------------
# Render
# ---------------------------------------------------------------------------
# Only ${NAME} is substituted. nginx's own $host / $remote_addr variables have
# no braces and are left untouched.
#
# Every value was validated above against what it is (hostname, port,
# address, tag, safe path), so none can contain a newline or sed's |, & or \.
# They are escaped anyway: validation is the reason this is safe, escaping is
# what keeps it safe when somebody adds a variable and forgets to validate it.
#
# Templates may also carry `#@if TLS_ON` / `#@if TLS_OFF` ... `#@endif`
# sections (not nested). The one TLS_MODE does not select is dropped whole and
# the marker lines are removed, so the output has no trace of the other mode.
esc() { printf '%s\n' "$1" | sed -e 's/[\\|&]/\\&/g'; }
if [ "$TLS_ON" = 1 ]; then TLS_DROP=TLS_OFF; TLS_KEEP=TLS_ON
else                       TLS_DROP=TLS_ON;  TLS_KEEP=TLS_OFF; fi
render() {
    src="$1"; dst="$2"
    set --
    for var in CHAT_HOST ID_HOST TURN_HOST TURN_REALM TURN_PORT \
               TURN_MIN_PORT TURN_MAX_PORT TURN_SECRET TURN_PUBLIC_IP \
               TURN_PRIVATE_IP MAX_UPLOAD_MB NGINX_MAX_BODY_MB \
               REGISTRATION_ENABLED ALLOW_PEER_TO_PEER PUSH_ENABLED \
               URL_PREVIEW_IP_DENYLIST TURN_TOTAL_QUOTA SUPPORT_CONTACT \
               DEPLOY_DIR \
               BACKUP_RETENTION_DAYS BACKUP_KEEP_MIN TLS_CERT TLS_KEY; do
        eval "val=\$$var"
        set -- "$@" -e "s|\${$var}|$(esc "$val")|g"
    done
    sed -e "/^#@if $TLS_DROP\$/,/^#@endif\$/d" \
        -e "/^#@if $TLS_KEEP\$/d" -e '/^#@endif$/d' \
        "$@" "$src" > "$dst"
    [ "$CHECK_ONLY" = 1 ] || note "wrote $dst"
}

# Everything setup.sh generates, under the directory given (the deployment
# itself, or a scratch copy for --check).
render_all() {
    out="${1:+$1/}"
    render config/server.toml.template     "${out}config/server.toml"
    render config/identity.toml.template   "${out}config/identity.toml"
    render config/turnserver.conf.template "${out}config/turnserver.conf"
    if [ -n "$TURN_DENIED_PEER_IPS" ]; then
        {
            printf '\n# From TURN_DENIED_PEER_IPS in .env: further addresses of this host.\n'
            for entry in $TURN_DENIED_PEER_IPS; do
                printf 'denied-peer-ip=%s\n' "$entry"
            done
        } >> "${out}config/turnserver.conf"
    fi
    render nginx/bsfchat.conf.template     "${out}nginx/bsfchat.conf"
    render systemd/bsfchat-backup.service.template "${out}systemd/bsfchat-backup.service"
}

if [ "$CHECK_ONLY" = 1 ]; then
    for f in config/server.toml config/identity.toml \
             config/turnserver.conf nginx/bsfchat.conf \
             systemd/bsfchat-backup.service; do
        [ -f "$f" ] || die "$f has not been generated. Run ./setup.sh."
        if grep -q 'CHANGE_ME\|yourdomain\.com\|example\.com\|\${' "$f"; then
            die "$f still contains placeholder values. Run ./setup.sh."
        fi
    done

    # Every rendered file must be exactly what ./setup.sh would write from
    # .env now. Checking a few values (the TURN secret, the TLS paths) let any
    # other change to .env, a hostname, a port, the upload limit, pass as
    # "OK" while the services still ran on the old values. Rendered into a
    # scratch directory and compared; the files are not printed, since two of
    # them hold the TURN secret.
    fresh=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$fresh'" EXIT INT TERM
    mkdir -p "$fresh/config" "$fresh/nginx" "$fresh/systemd"
    render_all "$fresh"
    stale=""
    for f in config/server.toml config/identity.toml config/turnserver.conf \
             nginx/bsfchat.conf systemd/bsfchat-backup.service; do
        cmp -s "$f" "$fresh/$f" || stale="$stale $f"
    done
    rm -rf "$fresh"
    trap - EXIT INT TERM
    [ -z "$stale" ] || die "these do not match what .env renders to now:$stale
         .env (or a template) changed since ./setup.sh last ran. Run
         ./setup.sh, then: docker compose up -d --force-recreate"

    # The TURN secret is no longer on coturn's command line, so docker-compose
    # is no longer the thing that notices it is missing. Check it here instead:
    # an empty static-auth-secret starts a relay that rejects every credential
    # the chat server issues, and relayed calls then fail with nothing in any
    # log that points at the cause.
    grep -q '^static-auth-secret=.\+' config/turnserver.conf ||
        die "config/turnserver.conf has no static-auth-secret. Re-run ./setup.sh."
    if ! grep -qF "static-auth-secret=$TURN_SECRET" config/turnserver.conf; then
        die "config/turnserver.conf's static-auth-secret does not match TURN_SECRET in .env.
         coturn would reject every credential the chat server issues and all
         relayed calls would fail. Run ./setup.sh."
    fi

    # Anything world-readable here is a secret handed to every local user:
    # .env, server.toml and turnserver.conf all carry the TURN shared secret.
    # Only the "other" triplet is checked — group read is deliberate on the two
    # files a non-root container has to read.
    for f in .env config/server.toml config/turnserver.conf; do
        mode=$(ls -l "$f" | cut -c1-10)
        case "$mode" in
            *---) ;;
            *) note "WARNING: $f is $mode — every local user can read the TURN"
               note "         shared secret. Anyone holding it can mint valid TURN"
               note "         credentials and relay traffic through this machine."
               note "         Fix with: chmod o= $f  (or re-run ./setup.sh)" ;;
        esac
    done

    # The backup destination. Every file in it is a complete plaintext copy of
    # this server — every message, the OIDC signing key, the TURN secret — so
    # a group or other bit here hands all of it to every local user. The
    # nightly unit passes --require-private-dest and will refuse to run rather
    # than keep writing into a directory like that, so this warning is also
    # the explanation for a timer that has started failing.
    if [ -d backups ]; then
        mode=$(ls -ld backups | cut -c1-10)
        case "$mode" in
            ????------) ;;
            *) note "WARNING: backups/ is $mode. Every archive in it is a complete"
               note "         plaintext copy of this server, readable by more than"
               note "         its owner. bsfchat-backup.service refuses to run in"
               note "         this state. Fix with: chmod 0700 backups"
               note "         Then treat anything already in there as exposed." ;;
        esac
    fi

    # The rendered nginx config must match TLS_MODE: a TLS_MODE=letsencrypt
    # .env with an HTTP-only nginx/bsfchat.conf means .env was changed and
    # ./setup.sh was not re-run.
    if [ "$TLS_ON" = 1 ]; then
        grep -qF "ssl_certificate     $TLS_CERT;" nginx/bsfchat.conf ||
            die "nginx/bsfchat.conf was not rendered for TLS_MODE=$TLS_MODE with these
         certificate paths. Run ./setup.sh."
    else
        ! grep -q 'listen 443' nginx/bsfchat.conf ||
            die "nginx/bsfchat.conf has TLS blocks but TLS_MODE=off. Run ./setup.sh."
    fi
    check_tls_files

    check_installed_nginx
    check_installed_unit

    note "OK: .env is complete and all config files are rendered."
    exit 0
fi

render_all
check_tls_files

# Rendering the file is not installing it. Say so if the two have parted.
check_installed_nginx
check_installed_unit

# ---------------------------------------------------------------------------
# Modes and ownership on the rendered config
# ---------------------------------------------------------------------------
# config/server.toml and config/turnserver.conf both carry the TURN shared
# secret in cleartext. Anyone holding it can mint unlimited valid TURN
# credentials and relay their own traffic through this machine's IP address.
#
# 0640 rather than 0600 because these are bind-mounted into containers that do
# not run as root, so the container's uid needs to be able to read them. Own
# them by that uid and keep the group read bit; "other" gets nothing.
#
# Fatal when running as root: root that cannot chown (root_squash NFS, a
# read-only mount) leaves containers that cannot read their config. Non-fatal
# otherwise — the root check at the top has already established that a
# non-root run means rootless docker or userns-remap, where the mapping is
# different and chown correctly refuses.
harden_config() {
    file="$1"; owner="$2"
    if chown "$owner" "$file" 2>/dev/null; then
        chmod 640 "$file"
    elif [ "$IS_ROOT" = 1 ]; then
        die "could not chown $file to uid $owner, even as root.
         The container could not read it. Is this directory on a filesystem
         that refuses chown (NFS with root_squash, a read-only mount)?"
    else
        # Fail CLOSED. The alternative — widening to 0644 so the container can
        # read it whatever uid it runs as — hands the TURN secret to every
        # local user to avoid a startup error, which is the wrong way round: a
        # container that will not start is loud and fixable, a quietly
        # world-readable secret is neither.
        #
        # This branch is normal under rootless docker, where the container's
        # root maps to the invoking user and 0600 is already correct.
        chmod 600 "$file"
        note "NOTE: could not chown $file to uid $owner; left it 0600 (owner only)."
        note "      Correct for rootless docker / userns-remap."
    fi
}

harden_config config/server.toml     "$SERVER_UID"
harden_config config/turnserver.conf "$COTURN_UID"

# These two carry no secret — identity.toml names the deployment's hosts and a
# key *path*, the nginx config names routes — so they stay 0644 and skip the
# chown dance above. umask 077 would otherwise have made them 0600, which the
# identity container (uid 10001) and nginx cannot read.
chmod 644 config/identity.toml nginx/bsfchat.conf

# The unit file carries no secret — a directory path and a number of days — and
# systemd unit files are conventionally 0644. umask 077 would have made this
# 0600, which works (systemd reads it as root) but differs from every other
# unit on the box for no reason.
chmod 644 systemd/bsfchat-backup.service

for f in config/server.toml config/identity.toml config/turnserver.conf \
         nginx/bsfchat.conf systemd/bsfchat-backup.service; do
    if grep -q '\${' "$f"; then
        die "$f still has unsubstituted \${...} placeholders — a template gained a
         variable that setup.sh does not know about. Add it to render()."
    fi
done

mkdir -p data/server data/identity

# The nightly backup's destination, created here so it exists and is private
# from the start rather than being created by whatever ran backup.sh first.
# umask 077 above makes this 0700 on creation; the chmod is for a directory
# that already exists at a wider mode, which is the case that matters — the
# unit passes --require-private-dest and refuses to run otherwise. Every file
# in here is a complete plaintext copy of the server.
mkdir -p backups
chmod 700 backups 2>/dev/null || note "WARNING: could not chmod backups/ to 0700."

# The server and identity images run as uid/gid 10001, not root. A bind
# mount keeps the HOST directory's ownership — it does not inherit the
# ownership baked into the image — so without this the containers cannot
# write their database, media or signing keys and fail at startup with a
# permission error that reads like a bug in the application.
#
# Fatal as root, for the reason given at harden_config; expected to fail on a
# rootless-docker or userns-remap host, where the mapping is different.
if chown -R "$SERVER_UID:$SERVER_UID" data/server data/identity 2>/dev/null; then
    note "data/server and data/identity are owned by uid $SERVER_UID (the container user)."
elif [ "$IS_ROOT" = 1 ]; then
    die "could not chown data/server and data/identity to $SERVER_UID:$SERVER_UID, even
         as root. The containers could not write their databases."
else
    note "WARNING: could not chown data/server and data/identity to $SERVER_UID:$SERVER_UID."
    note "         The containers run as uid $SERVER_UID and need to write there."
    note "         Run:  sudo chown -R $SERVER_UID:$SERVER_UID data/server data/identity"
    note "         (Ignore this if you run rootless docker or userns-remap.)"
fi

# These directories hold, in cleartext: every message ever sent, a second copy
# of every message body in the search index, queued push payloads, the audit
# log, uploaded media, and the identity service's OIDC RSA signing key. None of
# it is encrypted at rest.
#
# Nothing used to set a mode on any of it. mkdir left the directories at the
# ambient umask (0755) and the server created bsfchat.db at 0644, so on a host
# where the deployment does not happen to sit under a 0700 /root, every local
# user could read every conversation on the server. Close that here rather than
# relying on where the operator chose to untar this directory.
#
# 0750, not 0700: the directories are owned by the container uid, so root can
# still get in for backups but nothing else can.
chmod 750 data data/server data/identity 2>/dev/null || true
# The OIDC key directory gets nothing at all for group or other.
[ -d data/identity/keys ] && chmod 700 data/identity/keys 2>/dev/null || true

# Current server images chmod their own database (and its -wal/-shm siblings)
# to owner-only at every start. Do it here too, for the case that matters most:
# an existing deployment that ran an older image for months and whose files are
# already 0644 on disk. find, not a glob, because -wal and -shm come and go.
find data/server -name 'bsfchat.db*' -type f -exec chmod 600 {} + 2>/dev/null || true
find data/identity -name '*.db*' -type f -exec chmod 600 {} + 2>/dev/null || true
# The OIDC signing key. Losing it logs everyone out; leaking it lets the holder
# mint tokens for any account on this server.
find data/identity -name '*.pem' -type f -exec chmod 600 {} + 2>/dev/null || true

# ---------------------------------------------------------------------------
# Release channel
# ---------------------------------------------------------------------------
# Say plainly which channel this deployment is on. BSFCHAT_TAG is a single
# line in .env that decides whether you run reviewed releases or tip of
# branch, and it is the setting most likely to be wrong without anyone
# noticing until something breaks.
# What a tag means, for the summary below. Image tags have no "v" (see the
# validation above): X.Y.Z[-pre] is one release, X.Y the highest stable patch
# on that line, sha-<commit> one build.
describe_tag() {
    case "$1" in
        latest)       echo "stable — the highest released version" ;;
        latest-beta)  echo "beta — stable plus release candidates" ;;
        main)         echo "DEVELOPMENT — tip of branch, unreviewed and untagged" ;;
        [0-9]*.[0-9]*.[0-9]*) echo "pinned to this exact release; it will never move" ;;
        [0-9]*.[0-9]*) echo "highest stable patch release on this line" ;;
        sha-*)        echo "pinned to one build; it will never move" ;;
        *)            echo "unrecognised. Expected latest, latest-beta, main or X.Y.Z" ;;
    esac
}
SERVER_TAG=${BSFCHAT_SERVER_TAG:-$BSFCHAT_TAG}
IDENTITY_TAG=${BSFCHAT_IDENTITY_TAG:-$BSFCHAT_TAG}
CHANNEL_NOTE="server   :${SERVER_TAG} — $(describe_tag "$SERVER_TAG")
    identity :${IDENTITY_TAG} — $(describe_tag "$IDENTITY_TAG")"

if [ "$TLS_ON" = 1 ]; then
    TLS_HINT=", certificate $TLS_CERT"
else
    TLS_HINT=": plaintext HTTP only. Get a certificate and set TLS_MODE —
       see \"Reverse Proxy\" in README.md. Do not go live like this"
fi

cat <<EOF

  Done.

  Images (BSFCHAT_TAG=${BSFCHAT_TAG}):
    ${CHANNEL_NOTE}
    Change them with BSFCHAT_TAG, or pin with BSFCHAT_SERVER_TAG /
    BSFCHAT_IDENTITY_TAG, in .env, then:
      sudo ./setup.sh && docker compose pull && docker compose up -d

  Next:
    1. Firewall — open ${TURN_PORT}/tcp, ${TURN_PORT}/udp and
       ${TURN_MIN_PORT}-${TURN_MAX_PORT}/udp (${RELAY_PORTS} relay ports).
    2. DNS — point ${CHAT_HOST}, ${ID_HOST} and ${TURN_HOST}
       at this machine (${TURN_PUBLIC_IP}).
    3. Reverse proxy — install nginx/bsfchat.conf (rendered with
       TLS_MODE=${TLS_MODE}${TLS_HINT}).
       Install it; do not hand-edit the copy under /etc/nginx. A 60s
       proxy_read_timeout edited in on the box, and never reflected here,
       is what silently blinded an integration bot on /sync. Verify with:
           sudo nginx -t && sudo systemctl reload nginx
           sudo nginx -T | grep -E 'proxy_(read|send)_timeout'
       If you put Cloudflare in front, read "Long polls, proxy timeouts,
       and the ceiling you cannot raise" in README.md first: its ~100s
       origin-pull limit caps /sync below the protocol's 300s maximum and
       no nginx setting raises it.
    4. docker compose up -d
       Already running? Use  docker compose up -d --force-recreate
       The rendered files are bind-mounted and read at startup, and a plain
       up -d does not notice they changed: it keeps the old settings.
    5. Retention — nothing is scheduled until you install the two units and
       the logrotate config by hand. Until then this deployment keeps nginx
       logs on whatever schedule the nginx package set, and takes no backups
       at all. The runbook is "Retention and rotation" in README.md:
           logrotate/nginx                   -> /etc/logrotate.d/nginx
           systemd/bsfchat-backup.service    -> /etc/systemd/system/
           systemd/bsfchat-backup.timer      -> /etc/systemd/system/
       Backups are kept ${BACKUP_RETENTION_DAYS} days, nginx logs 14. bsfchat.com/privacy
       names 30 and 14 as intended periods and says neither is enforced yet;
       these units are what enforce them. If you change them, change what you
       have told your users.

EOF
