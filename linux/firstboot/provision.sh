#!/usr/bin/env bash
# Zero-touch first boot: everything the installer could not do offline.
#
# Reads /etc/zerotouch/firstboot.env (written by scripts/render.py and copied
# off the install media by the answer file), installs the standard package set,
# applies the baseline, optionally joins the directory, and records a hardware
# snapshot before and after.
#
# Runs once from zerotouch-firstboot.service; safe to run again by hand.
set -euo pipefail

ENV_FILE=${ENV_FILE:-/etc/zerotouch/firstboot.env}
STATE_DIR=${STATE_DIR:-/var/lib/zerotouch}
LOG_FILE=${LOG_FILE:-/var/log/zerotouch-provision.log}
INVENTORY_SCRIPT=${INVENTORY_SCRIPT:-/usr/local/sbin/collect-hwinfo.sh}
JOIN_SECRET=${JOIN_SECRET:-/etc/zerotouch/join.secret}

mkdir -p "$STATE_DIR"
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

log() { printf '%s %s\n' "$(date -Is)" "$*"; }
die() { log "FAILED: $*"; exit 1; }

[ -r "$ENV_FILE" ] || die "no profile at $ENV_FILE"
# shellcheck disable=SC1090
set -a; . "$ENV_FILE"; set +a

: "${PROFILE:?}" "${OS_FAMILY:?}" "${HOSTNAME:?}" "${TIMEZONE:?}" "${ADMIN_USER:?}"
APPS=${APPS:-}
JOIN=${JOIN:-none}
DNS_SERVERS=${DNS_SERVERS:-}

log "profile=$PROFILE family=$OS_FAMILY hostname=$HOSTNAME"

# --- identity -------------------------------------------------------------
current=$(hostnamectl --static 2>/dev/null || hostname)
if [ "$current" != "$HOSTNAME" ]; then
    hostnamectl set-hostname "$HOSTNAME" 2>/dev/null || echo "$HOSTNAME" > /etc/hostname
    log "hostname set to $HOSTNAME"
fi
if [ -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    log "time zone set to $TIMEZONE"
else
    log "WARNING: unknown time zone $TIMEZONE, left unchanged"
fi

# --- hardware snapshot, before -------------------------------------------
if [ -x "$INVENTORY_SCRIPT" ]; then
    "$INVENTORY_SCRIPT" --output "$STATE_DIR/hardware-before.json" \
        || log "WARNING: pre-provision hardware snapshot failed"
else
    log "WARNING: $INVENTORY_SCRIPT not found, skipping hardware snapshot"
fi

# --- standard software set -----------------------------------------------
if [ -n "$APPS" ]; then
    log "installing: $APPS"
    case "$OS_FAMILY" in
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            # Word splitting on $APPS is intentional: it is a space separated list.
            # shellcheck disable=SC2086
            apt-get install -y --no-install-recommends $APPS
            ;;
        rhel)
            # shellcheck disable=SC2086
            dnf -y install $APPS
            ;;
        *) die "unknown OS_FAMILY $OS_FAMILY" ;;
    esac
else
    log "no packages listed for this profile"
fi

# --- DNS -----------------------------------------------------------------
if [ -n "$DNS_SERVERS" ]; then
    mkdir -p /etc/systemd/resolved.conf.d
    cat > /etc/systemd/resolved.conf.d/90-zerotouch.conf <<CONF
# Managed by zerotouch-provisioning
[Resolve]
DNS=$DNS_SERVERS
CONF
    systemctl restart systemd-resolved 2>/dev/null || log "WARNING: systemd-resolved not running"
    log "DNS servers set to $DNS_SERVERS"
fi

# --- baseline ------------------------------------------------------------
if [ -f /etc/ssh/sshd_config ]; then
    printf '%s\n' \
        'PermitRootLogin no' \
        'PasswordAuthentication no' \
        > /etc/ssh/sshd_config.d/90-zerotouch.conf
    log "ssh baseline applied (no root login, keys only)"
fi

if [ -z "$(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}' | grep -v '^L$')" ]; then
    log "NOTE: $ADMIN_USER is still locked; set a password with 'passwd $ADMIN_USER'"
fi

# --- optional directory join --------------------------------------------
case "$JOIN" in
    none)
        log "directory join: not requested"
        ;;
    sssd|realm)
        if [ -z "${DOMAIN:-}" ]; then
            log "WARNING: JOIN=$JOIN but no DOMAIN, skipping join"
        elif [ ! -r "$JOIN_SECRET" ]; then
            # Join credentials are never stored in this repository. An operator
            # drops them on the machine before first boot, or joins by hand.
            log "WARNING: $JOIN_SECRET missing, skipping join of $DOMAIN"
        else
            log "joining $DOMAIN"
            case "$OS_FAMILY" in
                debian)
                    apt-get install -y sssd realmd adcli samba-common-bin oddjob oddjob-mkhomedir
                    ;;
                rhel)
                    dnf -y install sssd realmd adcli oddjob oddjob-mkhomedir
                    ;;
            esac
            realm join --user="$(cut -d: -f1 "$JOIN_SECRET")" \
                       --unattended "$DOMAIN" < <(cut -d: -f2- "$JOIN_SECRET")
            log "joined $DOMAIN"
        fi
        ;;
    *)
        log "WARNING: unknown JOIN mode $JOIN, skipping"
        ;;
esac

# --- hardware snapshot, after -------------------------------------------
if [ -x "$INVENTORY_SCRIPT" ]; then
    "$INVENTORY_SCRIPT" --output "$STATE_DIR/hardware-after.json" \
        || log "WARNING: post-provision hardware snapshot failed"
fi

date -Is > "$STATE_DIR/provisioned"
log "provisioning complete; report in $STATE_DIR"
