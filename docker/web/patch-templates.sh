#!/bin/sh
# Run in the image build: the print server's look for CUPS's web interface.
#
# - cups.css replaces CUPS's stylesheet (all languages share it);
# - in every language's header: the print server's mark instead of the link
#   to OpenPrinting, also in the page title (German: Druckserver, the other
#   languages: Print server; the image serves any of the driver's printers);
# - in every language's footer: credit to OpenPrinting CUPS (with its version)
#   and this driver, instead of the copyright line;
# - a printer's status says whether the printer itself is shared: CUPS's
#   server-wide sharing (Browsing) is off here, because the host's Avahi
#   announces the printer, and would make it read "Not Shared";
# - a printer's defaults leave out job-sheets when it has none: the image has
#   no banner pages (lock-down-cups.sh), and CUPS would show the bare variable
#   name, {job_sheets_default};
# - "2-sided printing" only for a printer that can (CUPS's German printer page
#   and one other template say it for every printer);
# - a start page of its own in English and German; the other languages keep
#   CUPS's, with the same header and footer.
#
# The build stops if CUPS's markup is not what this script expects, so a newer
# CUPS cannot quietly end up half styled.

set -eu

web=$(dirname "$0")
cups=/usr/share/cups
version=$(dpkg-query -W -f '${Version}' cups-daemon | sed 's/-.*//')
footer="<div class=\"cups-footer\"><a href=\"https://openprinting.github.io/cups/\">OpenPrinting CUPS $version</a><a href=\"https://github.com/rolandzeiner/brother-hl3070cw-driver\">brother-hl3070cw-driver</a></div>"

fail() {
    echo "patch-templates: $*" >&2
    exit 1
}

header() {
    brand='Print server'
    case $1 in */de/*) brand=Druckserver ;; esac
    grep -q '<li><a href="https://openprinting.github.io/cups/" target="_blank">OpenPrinting CUPS</a></li>' "$1" ||
        fail "unexpected header markup in $1"
    sed -i \
        -e 's|<li><a href="https://openprinting.github.io/cups/" target="_blank">OpenPrinting CUPS</a></li>|<li class="brand"><a href="/">'"$brand"'</a></li>|' \
        -e 's|<title>\(.*\) - CUPS [0-9.]*</title>|<title>\1 – '"$brand"'</title>|' "$1"
}

footer() {
    grep -q '<div class="cups-footer">.*</div>' "$1" || fail "unexpected footer markup in $1"
    sed -i "s|<div class=\"cups-footer\">.*</div>|$footer|" "$1"
}

for f in "$cups"/templates/header.tmpl "$cups"/templates/*/header.tmpl; do
    header "$f"
done
for f in "$cups"/templates/trailer.tmpl "$cups"/templates/*/trailer.tmpl; do
    footer "$f"
done
for f in "$cups"/doc-root/*/index.html; do
    header "$f"
    footer "$f"
done

for f in "$cups"/templates/printer.tmpl "$cups"/templates/class.tmpl \
    "$cups"/templates/*/printer.tmpl "$cups"/templates/*/class.tmpl; do
    sed -i 's/{server_is_sharing_printers=0?\([^:]*\):\({printer_is_shared=0?\1:[^}]*}\)}/\2/' "$f"
done
grep -rq server_is_sharing_printers "$cups/templates" && fail "a sharing status was left unpatched"

n=0
for f in "$cups"/templates/printer.tmpl "$cups"/templates/class.tmpl \
    "$cups"/templates/*/printer.tmpl "$cups"/templates/*/class.tmpl; do
    # the label before the = is translated in some languages (es, ja)
    grep -q '<TD>[^<{]*={job_sheets_default}' "$f" || continue
    sed -i 's/<TD>\([^<{]*\)={job_sheets_default}/<TD>{job_sheets_default?\1={job_sheets_default}:}/' "$f"
    n=$((n + 1))
done
[ "$n" -ge 2 ] || fail "no printer defaults with job-sheets found"
grep -rq '<TD>[^<{]*={job_sheets_default}' "$cups/templates" && fail "a job-sheets default was left unpatched"

for f in "$cups"/templates/*.tmpl "$cups"/templates/*/*.tmpl; do
    grep -q '{sides_supported?' "$f" || continue
    sed -i 's/{sides_supported?\([^:}]*\):}/{sides_supported=one-sided?:\1}/' "$f"
done
grep -rq '{sides_supported?' "$cups/templates" && fail "a 2-sided note was left unpatched"

install -m 644 "$web/cups.css" "$cups/doc-root/cups.css"
sed "s|@CUPS_VERSION@|$version|" "$web/index.html" > "$cups/doc-root/index.html"
sed "s|@CUPS_VERSION@|$version|" "$web/index.de.html" > "$cups/doc-root/de/index.html"
chmod 644 "$cups/doc-root/index.html" "$cups/doc-root/de/index.html"

grep -rq 'OpenPrinting CUPS</a></li>' "$cups/templates" "$cups/doc-root" --include='*.tmpl' --include='index.html' &&
    fail "a header was left unpatched"
echo "patch-templates: CUPS $version web interface styled"
