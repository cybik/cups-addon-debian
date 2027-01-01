#!/usr/bin/with-contenv bashio

# Log block
log_warn() {
    local -r MESSAGE="${1}"
    bashio::log.warning "WARNING: ${MESSAGE}"
}

log_yell() {
    local -r MESSAGE="${1}"
    bashio::log.error "ERROR: ${MESSAGE}"
}

log_bomf() {
    local -r MESSAGE="${1}"
    bashio::log.fatal "FATAL: ${MESSAGE}"
}

log_info() {
    local -r MESSAGE="${1}"
    bashio::log.info "INFO: ${MESSAGE}"
}

CONFIG_DIR="/config"

# ─────────────────────────────────────────────────────────────
# CUPS cache, logs and state are runtime data and stay inside the
# container. Only the configuration lives in the Supervisor-managed
# app config folder (/config).
# ─────────────────────────────────────────────────────────────
mkdir -p "$CONFIG_DIR/ppd"
mkdir -p "$CONFIG_DIR/ssl"

# Set proper permissions
chown -R root:lp "$CONFIG_DIR"
chmod -R 775 "$CONFIG_DIR"

# ─────────────────────────────────────────────────────────────
# Configure CUPS admin authentication from the app options
# ─────────────────────────────────────────────────────────────
ADMIN_USER=${1:-$(jq -r '.admin_username // empty' /data/options.json 2>/dev/null || true)}
ADMIN_PASSWORD=${2:-$(jq -r '.admin_password // empty' /data/options.json 2>/dev/null || true)}

AUTH_LOCATION=""
AUTH_POLICY="AuthType None"

create_user() {
    useradd --comment "Home Assistant CUPS user" -m -d "/var/users/$ADMIN_USER" -s /sbin/nologin -G lpadmin "$ADMIN_USER"
}

if [ -n "$ADMIN_USER" ] && [ -n "$ADMIN_PASSWORD" ]; then
    case "$ADMIN_USER" in
        *:*|*[[:space:]]*|*/*)
            log_warn "Invalid admin_username '${ADMIN_USER}'; admin authentication disabled."
            ;;
        *)
            AUTH_READY=1
            if ! id "$ADMIN_USER" >/dev/null 2>&1; then
                mkdir -p /var/users
                if ! useradd \
                        --comment "Home Assistant CUPS user" \
                        --create-home \
                        --home-dir "/var/users/$ADMIN_USER" \
                        --shell /sbin/nologin \
                        --groups lpadmin \
                        "$ADMIN_USER" \
                ; then
                    log_warn "Could not create admin user '${ADMIN_USER}'; admin authentication disabled."
                    AUTH_READY=0
                fi
            else
                # Existing users must still be members of CUPS' admin group.
                usermod -aG lpadmin "$ADMIN_USER" >/dev/null 2>&1 || true
            fi

            admin_groups=$(id -nG "$ADMIN_USER" 2>/dev/null || true)
            case " ${admin_groups} " in
                *" lpadmin "*) ;;
                *)
                    if [ "$AUTH_READY" -eq 1 ]; then
                        log_warn "'${ADMIN_USER}' is not in the lpadmin group; admin authentication disabled."
                    fi
                    AUTH_READY=0
                    ;;
            esac

            if [ "$AUTH_READY" -eq 1 ]; then
                if printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD" | chpasswd; then
                    AUTH_LOCATION=$'  AuthType Basic\n  Require user @SYSTEM'
                    AUTH_POLICY=$'    AuthType Basic\n    Require user @SYSTEM'
                    log_info "Admin authentication enabled for user '${ADMIN_USER}'."
                else
                    log_warn "Could not set the password for '${ADMIN_USER}'; admin authentication disabled."
                fi
            fi
            ;;
    esac
else
    log_warn "Admin authentication disabled (admin_username/admin_password empty)."
fi

# Migrate legacy configuration to /config. Older releases kept everything
# under /share/cups; /share is no longer mapped for new installs, but the
# directory may still be visible during an in-place upgrade. /data/cups is
# the location used by releases older than 1.1.0.
if [ ! -f "$CONFIG_DIR/.migrated" ]; then
    for legacy in /share/cups/config /data/cups/config; do
        [ -d "$legacy" ] || continue
        if [ ! -f "$CONFIG_DIR/cupsd.conf" ] && [ ! -f "$CONFIG_DIR/printers.conf" ]; then
            log_info "Migrating CUPS configuration from $legacy to $CONFIG_DIR..."
            cp -a "$legacy/." "$CONFIG_DIR/" 2>/dev/null || true
        fi
    done
    touch "$CONFIG_DIR/.migrated"
else
    log_info "Nothing migrated."
fi

log_info "Generating templated configuration at target path ${TARGET_PATH}"

# Attempt to derive allow block from known rooturl
if bashio::config.has_value 'hass_instance_rooturl'; then
    log_info "Deriving root URL into configuration"
    ROOT_URL="$(bashio::config 'hass_instance_rooturl')"
fi

log_info "Adding root interface to the configuration"
ROOT_INTERFACE="$(bashio::app.ip_address)"

export ALLOW_BLOCK_BASE="  Allow localhost\n  Allow 10.0.0.0/8\n  Allow 172.16.0.0/12\n  Allow 192.168.0.0/16\n  Allow fe80::/10\n  Allow fd00::/8"
export ALLOW_BLOCK_GENERAL="${ALLOW_BLOCK_BASE}"
export ALLOW_BLOCK_LIMITED="${ALLOW_BLOCK_BASE}"

if [ -n "${ROOT_URL}" ]; then
export ALLOW_BLOCK_LIMITED="${ALLOW_BLOCK_LIMITED}\n  Allow ${ROOT_URL}"
export ALLOW_BLOCK_GENERAL="${ALLOW_BLOCK_GENERAL}\n  Allow ${ROOT_URL}"
fi

if [ -n "${ROOT_INTERFACE}" ]; then
export ALLOW_BLOCK_LIMITED="${ALLOW_BLOCK_LIMITED}\n  Allow ${ROOT_INTERFACE}"
export ALLOW_BLOCK_GENERAL="${ALLOW_BLOCK_GENERAL}\n  Allow ${ROOT_INTERFACE}"
fi

# ─────────────────────────────────────────────────────────────
# Install cupsd.conf, preserving user customisations
#
# Only the block between the managed markers is owned by the
# add-on. It is regenerated on every start so changes to the
# app options (for example the admin credentials) take effect.
# Directives added outside the markers (for example
# "ServerAlias *" from the CUPS web UI) are kept as-is.
# ─────────────────────────────────────────────────────────────
log_info "Configuration templating starts now"
CUPSD_CONF="$CONFIG_DIR/cupsd.conf"
MANAGED_BEGIN="# >>> CUPS ADD-ON MANAGED CONFIG (regenerated on start; add custom settings outside) >>>"
MANAGED_END="# <<< CUPS ADD-ON MANAGED CONFIG <<<"

render_managed_config() {
    local -r TARGET_PATH="${1}"
    log_info "Generating templated configuration at target path ${TARGET_PATH}"
    cat > ${TARGET_PATH} << EOL
${MANAGED_BEGIN}
# Listen on all interfaces (Port covers TCP+UDP for IPP/AirPrint)
Port 631
Listen /run/cups/cups.sock

WebInterface Yes
DefaultAuthType None
DefaultEncryption Never
SystemGroup lpadmin
Browsing Yes
BrowseLocalProtocols dnssd
DefaultShared Yes
JobSheets none,none
PreserveJobHistory No

# @LOCAL plus explicit v6 prefixes: Port 631 listens on IPv6 and Apple
# clients resolve *.local to AAAA first.

# Allow access from local network
<Location />
  Order allow,deny
  Allow @LOCAL
  %%ALLOW_BLOCK_GENERAL%%
</Location>

<Location /admin>
  Order allow,deny
  Allow @LOCAL
  %%ALLOW_BLOCK_LIMITED%%
${AUTH_LOCATION}
</Location>

<Location /admin/conf>
  Order allow,deny
  Allow @LOCAL
  %%ALLOW_BLOCK_LIMITED%%
${AUTH_LOCATION}
</Location>

<Location /jobs>
  Order allow,deny
  Allow localhost
  Allow @LOCAL
  %%ALLOW_BLOCK_LIMITED%%
</Location>

# Top-level <Limit> is ignored by cupsd; job ops must live in a Policy.
# Cancel-Job (the web UI "Cancel Job" button) is not Cancel-My-Jobs.
# The baked-in default policy requires @OWNER/@SYSTEM, so job cancels are
# explicitly kept anonymous while printer administration uses the configured
# admin account (when one is set).
<Policy default>
  JobPrivateAccess all
  JobPrivateValues none
  SubscriptionPrivateAccess all
  SubscriptionPrivateValues none

  <Limit Create-Job Print-Job Print-URI Validate-Job>
    Order allow,deny
    Allow @LOCAL
    %%ALLOW_BLOCK_LIMITED%%
  </Limit>

  <Limit Send-Document Send-URI Hold-Job Release-Job Restart-Job Purge-Jobs Set-Job-Attributes Create-Job-Subscription Renew-Subscription Cancel-Subscription Get-Notifications Reprocess-Job Cancel-Job Cancel-Jobs Cancel-Current-Job Cancel-My-Jobs Suspend-Current-Job Resume-Job Close-Job CUPS-Move-Job CUPS-Get-Document>
    AuthType None
    Order allow,deny
    Allow @LOCAL
    %%ALLOW_BLOCK_LIMITED%%
  </Limit>

  # Printer/class administration requires the configured admin account when
  # one is set; the job operations above stay available anonymously.
  <Limit Pause-Printer Resume-Printer Enable-Printer Disable-Printer Pause-Printer-After-Current-Job Hold-New-Jobs Release-Held-New-Jobs CUPS-Accept-Jobs CUPS-Reject-Jobs Promote-Job CUPS-Add-Modify-Printer CUPS-Delete-Printer CUPS-Add-Modify-Class CUPS-Delete-Class CUPS-Set-Default CUPS-Get-Devices>
${AUTH_POLICY}
    Order allow,deny
    Allow @LOCAL
    %%ALLOW_BLOCK_LIMITED%%
  </Limit>

  <Limit All>
    AuthType None
    Order allow,deny
    Allow @LOCAL
    %%ALLOW_BLOCK_LIMITED%%
  </Limit>
</Policy>
${MANAGED_END}
EOL
  sed -i "s|%%ALLOW_BLOCK_LIMITED%%|${ALLOW_BLOCK_LIMITED}|g" "$CUPSD_CONF.new"
  sed -i "s|%%ALLOW_BLOCK_GENERAL%%|${ALLOW_BLOCK_GENERAL}|g" "$CUPSD_CONF.new"
}

update_managed_block() {
    awk -v begin="$MANAGED_BEGIN" -v end="$MANAGED_END" -v managed="$CUPSD_CONF.new" '
        $0 == begin {
            while ((getline line < managed) > 0) print line
            close(managed)
            in_managed = 1
            next
        }
        $0 == end { in_managed = 0; next }
        !in_managed { print }
    ' "$CUPSD_CONF" > "$CUPSD_CONF.tmp"
}

render_managed_config "$CUPSD_CONF.new"

if [ ! -s "$CUPSD_CONF" ]; then
    mv "$CUPSD_CONF.new" "$CUPSD_CONF"
    log_info "Created cupsd.conf with the managed configuration block."
elif grep -qF -- "$MANAGED_BEGIN" "$CUPSD_CONF" &&
     grep -qF -- "$MANAGED_END" "$CUPSD_CONF"; then
    update_managed_block
    mv "$CUPSD_CONF.tmp" "$CUPSD_CONF"
    rm -f "$CUPSD_CONF.new"
    log_info "Updated the managed cupsd.conf block; custom settings preserved."
else
    # Older versions rewrote cupsd.conf on every start. Migrate only when the
    # file is still byte-for-byte what we generated; otherwise treat any
    # difference as a user customisation and leave the file untouched.
    awk -v begin="$MANAGED_BEGIN" -v end="$MANAGED_END" \
        '$0 != begin && $0 != end' "$CUPSD_CONF.new" > "$CUPSD_CONF.legacy"
    if cmp -s "$CUPSD_CONF" "$CUPSD_CONF.legacy"; then
        mv "$CUPSD_CONF.new" "$CUPSD_CONF"
        log_info "Migrated cupsd.conf to the managed configuration block."
    else
        rm -f "$CUPSD_CONF.new"
        log_info "Preserving existing cupsd.conf with custom changes (no managed markers)."
        log_info "To let the add-on manage it again, back it up and remove it before restarting."
    fi
    rm -f "$CUPSD_CONF.legacy"
fi

# ─────────────────────────────────────────────────────────────
# Replace /etc/cups with a directory-level symlink so that
# CUPS atomic file writes (write .N, rename .O, rename .N)
# operate inside the persistent storage instead of replacing
# individual file symlinks with ephemeral real files.
#
# Background: CUPS saves printers.conf atomically — it writes
# printers.conf.N, renames printers.conf→printers.conf.O, then
# renames printers.conf.N→printers.conf. With file-level
# symlinks the first rename() replaces the symlink itself with
# a real file in the container's ephemeral layer, so all
# subsequent writes bypass the persistent storage. After a
# container restart the real file is gone and the old
# (empty/stale) printers.conf in the persistent config folder is used again.
#
# A directory symlink avoids this because rename() only touches
# files inside the resolved target directory, leaving /etc/cups
# as a symlink intact.
# ─────────────────────────────────────────────────────────────

if [ -d /etc/cups ] && [ ! -L /etc/cups ]; then
    log_info "Replacing /etc/cups directory with symlink to $CONFIG_DIR..."

    # Copy any default config files from the package-installed
    # /etc/cups/ (e.g. cups-files.conf) that don't yet exist in
    # the persistent storage.
    for item in /etc/cups/*; do
        [ -e "$item" ] || continue
        base="$(basename "$item")"
        # Skip files/dirs we manage ourselves or that may be
        # stale from a previous file-level symlink approach.
        case "$base" in
            cupsd.conf|printers.conf|printers.conf.O|ppd|ssl)
                continue
                ;;
        esac
        if [ ! -e "$CONFIG_DIR/$base" ]; then
            cp -r "$item" "$CONFIG_DIR/$base"
            log_info "  Copied default $base to persistent storage."
        fi
    done

    # Safeguard: make sure printers.conf exists in the
    # persistent location before we switch over.
    touch "$CONFIG_DIR/printers.conf"

    rm -rf /etc/cups
    ln -sf "$CONFIG_DIR" /etc/cups
    log_info "/etc/cups → $CONFIG_DIR"
else
    # Already a symlink or does not exist — just ensure it.
    rm -rf /etc/cups
    ln -sf "$CONFIG_DIR" /etc/cups
fi

# Verify printers.conf exists in the persistent location
if [ ! -f "$CONFIG_DIR/printers.conf" ]; then
    touch "$CONFIG_DIR/printers.conf"
fi

# ─────────────────────────────────────────────────────────────
# Send the cupsd error log to stderr so it appears in the app
# log. Access and page logs keep their default location under
# /var/log/cups inside the container.
#
# ErrorLog is a cups-files.conf directive (not cupsd.conf), and
# the package default points it at a file. Replace an existing
# active directive without touching the other user settings.
# ─────────────────────────────────────────────────────────────
CUPS_FILES_CONF="$CONFIG_DIR/cups-files.conf"
if [ ! -f "$CUPS_FILES_CONF" ] ||
   ! grep -Eq '^[[:space:]]*ErrorLog[[:space:]]+stderr([[:space:]]|$)' "$CUPS_FILES_CONF"; then
    if [ -f "$CUPS_FILES_CONF" ]; then
        awk '!/^[[:space:]]*ErrorLog[[:space:]]/' "$CUPS_FILES_CONF" > "$CUPS_FILES_CONF.tmp"
    else
        : > "$CUPS_FILES_CONF.tmp"
    fi
    printf '\n# Managed by the CUPS add-on: show scheduler errors in the app log.\nErrorLog stderr\n' \
        >> "$CUPS_FILES_CONF.tmp"
    mv "$CUPS_FILES_CONF.tmp" "$CUPS_FILES_CONF"
fi

# Install user-supplied printer driver .deb (e.g. Canon UFR II for MF4412)
DRIVER_DEB=$(jq -r '.printer_driver_deb // empty' /data/options.json 2>/dev/null)
if [ -n "$DRIVER_DEB" ]; then
    DRIVER_PATH="$CONFIG_DIR/${DRIVER_DEB}"
    if [ -f "$DRIVER_PATH" ]; then
        log_info "Installing printer driver from ${DRIVER_PATH}..."
        EXTRACT_DIR=$(mktemp -d)
        dpkg -x "$DRIVER_PATH" "$EXTRACT_DIR"
        # Copy CUPS filters
        if [ -d "${EXTRACT_DIR}/usr/lib/cups/filter" ]; then
            cp -r "${EXTRACT_DIR}/usr/lib/cups/filter/." /usr/lib/cups/filter/
            chmod 755 /usr/lib/cups/filter/*
        fi
        # Copy shared libraries
        if [ -d "${EXTRACT_DIR}/usr/lib" ]; then
            find "${EXTRACT_DIR}/usr/lib" -name "*.so*" -exec cp {} /usr/lib/ \;
        fi
        # Copy PPD files
        if [ -d "${EXTRACT_DIR}/usr/share/cups/model" ]; then
            cp -r "${EXTRACT_DIR}/usr/share/cups/model/." /usr/share/cups/model/
        fi
        rm -rf "$EXTRACT_DIR"
        log_info "Printer driver installed."
    else
        log_warn "printer_driver_deb set to '${DRIVER_DEB}' but $CONFIG_DIR/${DRIVER_DEB} was not found."
    fi
fi

# Verify printer drivers are available
log_info "Available printer drivers:"
lpinfo -m 2>/dev/null | head -20 || log_warn "CUPS not yet running; drivers will be listed after start."

# D-Bus + Avahi so cupsd can advertise shared queues as AirPrint (_ipp._tcp).
# This init script blocks on cupsd -f, so daemons must start here rather than
# as sibling s6 services.
log_info "Starting D-Bus and Avahi for AirPrint..."
mkdir -p /run/dbus /run/avahi-daemon
dbus-uuidgen --ensure >/dev/null 2>&1 || true
if [ ! -S /run/dbus/system_bus_socket ]; then
    dbus-daemon --system || log_warn "Failed to start dbus-daemon"
fi
for _ in $(seq 1 25); do
    [ -S /run/dbus/system_bus_socket ] && break
    sleep 0.2
done
if [ ! -S /run/avahi-daemon/socket ]; then
    if avahi-daemon --daemonize --no-drop-root --no-rlimits; then
        log_info "Avahi started."
    else
        log_warn "Failed strting avahi-daemon; AirPrint discovery may not work."
    fi
fi
for _ in $(seq 1 25); do
    [ -S /run/avahi-daemon/socket ] && break
    sleep 0.2
done

# Start CUPS service
/usr/sbin/cupsd -f