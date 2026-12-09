#!/usr/bin/env bash
# Print server entrypoint: CUPS with this project's driver, configured from
# the environment at every start (see docker/README.md):
#
#   PRINTER_URI       the printer, e.g. socket://192.0.2.10:9100   (required)
#   PRINTER_MODEL     HL-3070CW or one of its nine siblings, e.g. MFC-9320CW
#                     (default HL-3070CW; the siblings are untested on hardware)
#   PRINTER_NAME      queue name                       (default the model, e.g. HL3070CW)
#   PRINTER_INFO      name the clients show            (default Brother and the model)
#   PRINTER_LOCATION  where it stands                  (default empty)
#   PRINTER_DRIVER    native or postscript (HL-3070CW only)   (default native)
#   PRINTER_OPTIONS   default options, e.g. "BRMonoColor=Mono"
#   LISTEN            address:port to listen on, e.g. 10.13.10.3:631 (default *:631)
#   ALLOW_FROM        who may print: addresses or networks, * for everyone
#                     (default @LOCAL)
#   PRINTER_UUID      the printer's UUID; default: derived from name and LISTEN,
#                     so it stays the same across restarts (AirPrint clients
#                     and an Avahi service file identify the printer by it)
#   PRINTER_COLOR     yes, or no while a colour toner is empty: clients then
#                     see a black-and-white printer, and what they choose
#                     prints in Mono; a job that names BRMonoColor itself
#                     gets what it names (default yes)
#   WEB_FROM          IP addresses or networks (CIDR) that may use the web
#                     interface and its administration, e.g. a reverse proxy
#                     that does the login; the web interface needs no CUPS
#                     login for them (default: no web interface)
#   LOG_LEVEL         warn, info or debug (default warn); debug logs each
#                     job's settings, Secure Print PIN included
#
# Brother's Linux driver package for the HL-3070CW (hl3070cwlpr, .rpm or .deb)
# is expected in /brother, for the siblings too; its files are only unpacked,
# never run.

set -Eeuo pipefail
shopt -s inherit_errexit
# the settings hold lists that are split at spaces, and ALLOW_FROM may be "*":
# never read them as file name patterns
set -f

readonly FILTER=/usr/lib/cups/filter/rastertohl3070cw
readonly WEB_GATE=/usr/local/sbin/web-gate
readonly UNPACK_DIR=/usr/share/hl3070cw-native/unpack # where the filter looks for a package (--unpacked)
readonly CUPS_TEMPLATE=/usr/share/hl3070cw-print-server-etc-cups
# the printers with the HL-3070CW's engine (README.md, Supported printers)
readonly SIBLINGS='HL-3040CN HL-3045CN HL-3075CW DCP-9010CN MFC-9010CN MFC-9120CN MFC-9125CN MFC-9320CW MFC-9325CW'
# hl3070cwlpr-1.1.2-1.i386.rpm, the package this driver is tested with
readonly BROTHER_RPM_SHA256=147208bf44976d488f73ad144187182301983de2821b0efe9a1370d3552dfb22

CUPSD_PID=''

main() {
    : "${PRINTER_URI:?set PRINTER_URI to the printer, e.g. socket://192.0.2.10:9100}"
    local model=${PRINTER_MODEL:-HL-3070CW} slug
    model=${model^^}
    slug=$(model_slug "$model") ||
        die "PRINTER_MODEL '$model' is not a printer of this driver: HL-3070CW, ${SIBLINGS// /, }"
    local name=${PRINTER_NAME:-${model//-/}} info=${PRINTER_INFO:-Brother $model}
    local location=${PRINTER_LOCATION:-} driver=${PRINTER_DRIVER:-native}
    local listen=${LISTEN:-*:631} allow=${ALLOW_FROM:-@LOCAL} options=${PRINTER_OPTIONS:-}
    local colour=${PRINTER_COLOR:-yes} web=${WEB_FROM:-} loglevel=${LOG_LEVEL:-warn}

    # Values that end up in cupsd.conf or on lpadmin's command line: plain
    # characters only, so no setting can add a directive of its own.
    safe "PRINTER_NAME" "$name" '^[A-Za-z0-9_-]{1,64}$'
    safe "PRINTER_URI" "$PRINTER_URI" '^(socket|ipp|lpd)://[A-Za-z0-9.:_/-]+$'
    safe "PRINTER_DRIVER" "$driver" '^(native|postscript)$'
    [[ $driver == native || $slug == hl3070cw ]] ||
        die "PRINTER_DRIVER=postscript is for the HL-3070CW only; the $model needs the native driver"
    safe "LISTEN" "$listen" '^[]A-Za-z0-9.:*[]+$'  # ] first: inside brackets it is literal there
    safe "ALLOW_FROM" "$allow" '^[A-Za-z0-9.:/@ *-]+$'
    safe "PRINTER_OPTIONS" "$options" '^[A-Za-z0-9=_. -]*$'
    safe "PRINTER_INFO" "$info" '^[^"\\[:cntrl:]]{0,127}$'
    safe "PRINTER_LOCATION" "$location" '^[^"\\[:cntrl:]]{0,127}$'
    safe "PRINTER_COLOR" "$colour" '^(yes|no)$'
    safe "WEB_FROM" "$web" '^[A-Za-z0-9.:/ -]*$'
    safe "LOG_LEVEL" "$loglevel" '^(warn|info|debug)$'
    # "*" alone means everyone, which CUPS calls "all": to CUPS a * starts the
    # end of a host name, and an empty one matches nobody
    local entry every=''
    for entry in $allow; do
        [[ $entry != '*' ]] || entry=all
        every+="${every:+ }$entry"
    done
    allow=$every
    local uuid=${PRINTER_UUID:-$(stable_uuid "hl3070cw-print-server/$name/$listen")}
    safe "PRINTER_UUID" "$uuid" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

    local entries
    read -ra entries <<<"$web"
    if ((${#entries[@]})); then
        "$WEB_GATE" --check "${entries[@]}" || die "WEB_FROM takes IP addresses and networks like 192.0.2.0/24, no names"
    fi
    configure_cups "$listen" "$allow" "$web" "$loglevel"
    if [[ $driver == native ]]; then
        copy_brother_data
    fi

    log "Starting CUPS $(dpkg-query -W -f '${Version}' cups-daemon 2>/dev/null || true), filter $("$FILTER" --version)"
    start_cupsd
    setup_printer "$name" "$info" "$location" "$slug-$driver" "$options" "$colour"
    # CUPS gives a new printer a random UUID; set the stable one while CUPS is stopped
    stop_cupsd
    sed -i "s|^UUID .*|UUID urn:uuid:$uuid|" /etc/cups/printers.conf
    start_cupsd
    log "Printer $name ready ($model, UUID $uuid, colour: $colour): $PRINTER_URI, shared on $listen with ${allow}"
    if [[ $slug != hl3070cw ]]; then
        log "The $model is untested with this driver: it gets the HL-3070CW's printer data, as from Brother's driver. Whether it prints: https://github.com/rolandzeiner/brother-hl3070cw-driver/issues"
    fi
    if [[ -n $web ]]; then
        log "Web interface and administration for: $web"
    fi
    # wait returns early when a trapped signal (HUP) arrives: keep waiting
    # until CUPS itself has ended
    local status=0
    while kill -0 "$CUPSD_PID" 2>/dev/null; do
        wait "$CUPSD_PID" || status=$?
    done
    exit "$status"
}

start_cupsd() {
    cupsd -f &
    CUPSD_PID=$!
    local i
    for ((i = 0; i < 60; i++)); do
        # lpstat -r exits 0 whether or not CUPS answers: go by what it says
        [[ $(LC_ALL=C lpstat -r 2>/dev/null) == 'scheduler is running' ]] && return 0
        kill -0 "$CUPSD_PID" 2>/dev/null || die "CUPS ended while starting"
        sleep 0.5
    done
    die "CUPS did not start"
}

stop_cupsd() {
    kill -TERM "$CUPSD_PID"
    wait "$CUPSD_PID" || true
    CUPSD_PID=''
}

# The printer's PPD for a model name (upper case), as tools/genppd.py names it:
# hl3070cw, mfc9320cw, ...
model_slug() {
    local m
    for m in HL-3070CW $SIBLINGS; do
        if [[ $1 == "$m" ]]; then
            m=${m//-/}
            printf '%s\n' "${m,,}"
            return 0
        fi
    done
    return 1
}

# A name-based UUID (version 5 layout from a SHA-1) for a seed string.
stable_uuid() {
    local h v
    h=$(printf '%s' "$1" | sha1sum | cut -c1-32)
    v=$(printf '%x' $((0x${h:16:1} & 0x3 | 0x8)))
    printf '%s-%s-5%s-%s%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "$v" "${h:17:3}" "${h:20:12}"
}

safe() {
    [[ $2 =~ $3 ]] || die "$1 contains characters that are not allowed: '$2'"
}

configure_cups() {
    local listen=$1 allow=$2 web=$3 loglevel=$4 a
    # /etc/cups is an empty tmpfs: start from the image's copy of CUPS's
    # configuration, as lock-down-cups.sh left it
    cp -a "$CUPS_TEMPLATE/." /etc/cups/
    printf '%s\n' "$web" >/etc/cups/web-from # read by the web gate
    chmod 644 /etc/cups/web-from
    {
        printf '%s\n' \
            '# Written by the print server at every start; changes here do not last.' \
            "LogLevel $loglevel" \
            '# no dump of a failed job'"'"'s settings into the log: they hold its Secure Print PIN' \
            'LogDebugHistory 0' \
            'MaxLogSize 0' \
            'AccessLogLevel config' \
            'ErrorPolicy retry-job' \
            '# a finished job stays listed for a day: an iPhone asks for its job after' \
            '# printing and, when the job is gone, sends it again, over and over. Its' \
            '# document is deleted; its record keeps a Secure Print PIN, on the tmpfs' \
            '# only, readable by root and never returned to clients' \
            'PreserveJobHistory 86400' \
            'PreserveJobFiles No' \
            '# a job held indefinitely waits a day at most: the spool is in memory' \
            'MaxHoldTime 86400' \
            '# AirPrint is announced by the host'"'"'s Avahi (docker/README.md), not by CUPS' \
            'Browsing No' \
            'BrowseLocalProtocols none' \
            'DefaultShared Yes' \
            'ServerAlias *' \
            'DefaultAuthType Basic' \
            'Listen /run/cups/cups.sock'
        if [[ $listen == '*:631' ]]; then
            printf 'Port 631\n' # every address, localhost included
        else
            printf 'Listen 127.0.0.1:631\nListen %s\n' "$listen"
        fi
        if [[ -z $web ]]; then
            printf 'WebInterface No\n<Location />\n  Order allow,deny\n  Allow from 127.0.0.1\n'
            for a in $allow; do
                printf '  Allow from %s\n' "$a"
            done
            printf '</Location>\n'
            # administration only from inside the container
            printf '<Location /admin>\n  Order allow,deny\n  Allow from 127.0.0.1\n</Location>\n'
        else
            # Printing and the read-only status pages for the clients and
            # WEB_FROM; administration for WEB_FROM only
            printf 'WebInterface Yes\n<Location />\n  Order allow,deny\n  Allow from 127.0.0.1\n'
            for a in $allow $web; do
                printf '  Allow from %s\n' "$a"
            done
            printf '</Location>\n'
            printf '<Location /admin>\n  Order allow,deny\n  Allow from 127.0.0.1\n'
            for a in $web; do
                printf '  Allow from %s\n' "$a"
            done
            printf '</Location>\n'
        fi
        printf '<Location /admin/conf>\n  AuthType Default\n  Require user @SYSTEM\n  Order allow,deny\n  Allow from 127.0.0.1\n</Location>\n'
        # Three things to know about CUPS before changing this:
        # - without an AuthType, "Require user" believes the user name a client sends;
        # - localhost always passes "Satisfy any", and every web form reaches CUPS
        #   as localhost, as does any process on the host with network_mode host;
        # - so "Satisfy any" is only for what everybody who may print may do.
        # tests/print-server/access.py tests the result.
        local operators='@SYSTEM'
        # Administration from the web interface: its programs prove to be "lp" with
        # the socket's peer credentials, which web-gate lets them do for WEB_FROM
        # alone. Nothing outside the container can reach that socket. The filters
        # run as lp too: with WEB_FROM set, a filter that is taken over can
        # administer as well (docker/README.md, Who may do what).
        [[ -z $web ]] || operators='@SYSTEM lp'
        printf '%s\n' \
            '<Policy default>' \
            '  JobPrivateAccess default' \
            '  # the file name a client sends along, which CUPS'"'"'s list leaves out' \
            '  JobPrivateValues default document-name-supplied' \
            '  SubscriptionPrivateAccess default' \
            '  SubscriptionPrivateValues default' \
            '  <Limit Create-Job Print-Job Print-URI Validate-Job>' \
            '    Order deny,allow' \
            '  </Limit>' \
            '  # by the user name the client sends, which any client can claim: what AirPrint' \
            '  # needs; nothing that shows a document or changes a job'"'"'s settings or PIN' \
            '  <Limit Send-Document Send-URI Hold-Job Release-Job Create-Job-Subscription Renew-Subscription Cancel-Subscription Get-Notifications Cancel-Current-Job Suspend-Current-Job Resume-Job Cancel-My-Jobs Close-Job>' \
            '    Require user @OWNER @SYSTEM' \
            '    Order deny,allow' \
            '  </Limit>' \
            '  # with a login (there are no accounts): a job with its document and PIN' \
            '  <Limit CUPS-Get-Document Set-Job-Attributes CUPS-Move-Job Restart-Job Reprocess-Job Purge-Jobs CUPS-Authenticate-Job>' \
            '    AuthType Default' \
            '    Require user @OWNER @SYSTEM' \
            '    Order deny,allow' \
            '  </Limit>' \
            '  <Limit Cancel-Job>' \
            '    AuthType Default' \
            '    Require user @OWNER @SYSTEM'
        # whoever may print may cancel any job, as with the printer's Cancel
        # button: the web interface asks CUPS under a name that is not the
        # job owner's, so an owner-only rule makes its Cancel fail
        printf '    Satisfy any\n    Order deny,allow\n    Deny from all\n    Allow from 127.0.0.1\n'
        for a in $allow $web; do
            printf '    Allow from %s\n' "$a"
        done
        printf '%s\n' \
            '  </Limit>' \
            '  <Limit CUPS-Add-Modify-Printer CUPS-Create-Local-Printer Set-Printer-Attributes CUPS-Delete-Printer CUPS-Add-Modify-Class CUPS-Delete-Class CUPS-Set-Default CUPS-Get-Devices Pause-Printer Resume-Printer Enable-Printer Disable-Printer Pause-Printer-After-Current-Job Hold-New-Jobs Release-Held-New-Jobs Deactivate-Printer Activate-Printer Restart-Printer Shutdown-Printer Startup-Printer Promote-Job Schedule-Job-After Cancel-Jobs CUPS-Accept-Jobs CUPS-Reject-Jobs>' \
            '    AuthType Default' \
            "    Require user $operators" \
            '    Order deny,allow' \
            '  </Limit>' \
            '  <Limit All>' \
            '    Order deny,allow' \
            '  </Limit>' \
            '</Policy>'
    } >/etc/cups/cupsd.conf
    # logs to the container's output; no access log beyond configuration changes
    sed -i -e 's|^#\{0,1\}ErrorLog .*|ErrorLog stderr|' -e 's|^#\{0,1\}AccessLog .*|AccessLog stderr|' \
        -e 's|^#\{0,1\}PageLog .*|PageLog stderr|' /etc/cups/cups-files.conf
    grep -q '^ErrorLog stderr' /etc/cups/cups-files.conf || printf 'ErrorLog stderr\nAccessLog stderr\nPageLog stderr\n' >>/etc/cups/cups-files.conf
}

copy_brother_data() {
    local pkg sum dest=$UNPACK_DIR/package
    pkg=$(find /brother -maxdepth 1 -type f \( -name 'hl3070cwlpr*.rpm' -o -name 'hl3070cwlpr*.deb' \) 2>/dev/null | head -n 1)
    [[ -n $pkg ]] || die "Brother's Linux driver package (hl3070cwlpr .rpm or .deb) is not in /brother; mount the folder that holds it at /brother, or set PRINTER_DRIVER=postscript"
    if [[ $pkg == *.rpm ]]; then
        sum=$(sha256sum -- "$pkg")
        if [[ ${sum%% *} != "$BROTHER_RPM_SHA256" ]]; then
            log "WARNING: ${pkg##*/} is not the package this driver was tested with (hl3070cwlpr-1.1.2-1.i386.rpm, SHA-256 $BROTHER_RPM_SHA256)"
        fi
    fi
    # as in install-linux.sh: inside a folder only root can enter, and
    # without the package's owners and modes
    rm -rf -- "${UNPACK_DIR:?}"
    install -d -m 755 -- "${UNPACK_DIR%/*}" # a tmpfs in docker/README.md's setup, absent without
    mkdir -m 700 -- "$UNPACK_DIR"
    mkdir -m 755 -- "$dest"
    case "$pkg" in
    *.rpm) (umask 022 && bsdtar --no-same-owner --no-same-permissions -xf "$pkg" -C "$dest") ;;
    *.deb) (umask 022 && dpkg-deb --fsys-tarfile "$pkg" | tar --no-same-owner --no-same-permissions -xf - -C "$dest") ;;
    esac
    if ! "$FILTER" --extract-brother-data --unpacked >/dev/null; then
        rm -rf -- "${UNPACK_DIR:?}"
        die "copying Brother's data from ${pkg##*/} failed"
    fi
    rm -rf -- "${UNPACK_DIR:?}"
    log "Brother's data taken from ${pkg##*/}"
}

setup_printer() {
    local name=$1 info=$2 location=$3 ppdname=$4 options=$5 colour=$6 ppd opt
    # The PPD is handed over as a file (the printer is new at every start, so
    # there are no saved settings to keep), adapted first where needed.
    ppd=/tmp/print-server.ppd
    cp "/usr/share/ppd/hl3070cw/$ppdname.ppd" "$ppd"
    if [[ $colour == no ]]; then
        # a black-and-white printer for the clients, Mono by default and in every
        # preset (a job that names BRMonoColor itself still gets what it names)
        sed -i -e 's/^\*ColorDevice: .*/*ColorDevice: False/' -e 's/^\*DefaultBRMonoColor: .*/*DefaultBRMonoColor: Mono/' \
            -e '/^\*APPrinterPreset /s/\*BRMonoColor [A-Za-z]*/*BRMonoColor Mono/' "$ppd"
    fi
    lpadmin -p "$name" -v "$PRINTER_URI" -P "$ppd" -D "$info" -L "$location" -E \
        -o printer-is-shared=true -o printer-error-policy=retry-job 2>&1 | grep -v 'deprecated' || true
    lpstat -p "$name" >/dev/null 2>&1 || die "lpadmin could not create printer $name"
    for opt in $options; do
        lpadmin -p "$name" -o "$opt" 2>&1 | grep -v 'deprecated' || true
    done
    lpadmin -d "$name"
}

log() { printf '[print-server] %s\n' "$*"; }
die() {
    printf '[print-server] ERROR: %s\n' "$*" >&2
    exit 1
}

# shellcheck disable=SC2317,SC2329  # called by the HUP trap
reload() {
    if [[ -n $CUPSD_PID ]]; then
        kill -HUP "$CUPSD_PID" 2>/dev/null || true
    fi
}

# shellcheck disable=SC2317,SC2329  # called by the TERM trap
stop() {
    if [[ -n $CUPSD_PID ]]; then
        kill -TERM "$CUPSD_PID" 2>/dev/null || true
        wait "$CUPSD_PID" 2>/dev/null || true
    fi
    exit 0
}
trap stop TERM INT
trap reload HUP # docker kill -s HUP print-server: CUPS rereads its configuration

main "$@"
