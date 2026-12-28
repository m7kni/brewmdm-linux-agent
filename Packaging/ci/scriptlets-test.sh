#!/usr/bin/env bash
# Exercise both managers' script bodies without changing the running system.
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -r "$d"' EXIT
cat >"$d/tool" <<'EOF'
#!/bin/sh
if [ "${0##*/}:$1" = "$FAIL" ]; then exit 7; fi
EOF
chmod 755 "$d/tool"
for tool in systemctl systemd-sysusers systemd-tmpfiles brewmdm-refresh-timer; do
    ln -s tool "$d/$tool"
done
sed -n '/^%post$/,/^%preun$/ { /^%/!p; }' brewmdm.spec > "$d/post"
sed -n '/^%preun$/,/^%files$/ { /^%/!p; }' brewmdm.spec > "$d/preun"
failures=0
check() {
    local script=$1 action=$2 fail=$3 result=$4 code=0
    sed -e "s|/run/systemd/system|$d|g" -e "s|/run/brewmdm-report|$d/report|g" \
        -e "s|/usr/lib/brewmdm/brewmdm-refresh-timer|$d/brewmdm-refresh-timer|g" "$script" > "$d/script"
    FAIL=$fail PATH="$d:$PATH" /bin/sh "$d/script" "$action" 2>"$d/error" || code=$?
    if [[ $result == fatal ]]; then
        if [[ $code == 7 ]]; then return; fi
    elif [[ $code == 0 ]] && grep -Fq -- "$result" "$d/error"; then
        return
    fi
    echo "${script##*/} failed to report $fail (exit $code)" >&2
    failures=$((failures+1))
}
for format in deb rpm; do
    post=deb-postinst pre=deb-prerm install=configure remove=remove
    if [[ $format == rpm ]]; then post=$d/post pre=$d/preun install=1 remove=0; fi
    check "$post" "$install" systemd-sysusers:brewmdm.conf fatal
    check "$post" "$install" systemd-tmpfiles:--create fatal
    check "$post" "$install" systemctl:daemon-reload daemon-reload
    check "$post" "$install" systemctl:try-restart brewmdm-signer.service
    check "$post" "$install" systemctl:start brewmdm-report.timer
    if [[ $format == deb ]] && grep -Fq brewmdm-ubuntu-updater.socket "$post"; then
        check "$post" "$install" systemctl:start brewmdm-ubuntu-updater.socket
    fi
    check "$post" "$install" brewmdm-refresh-timer:enable fatal
    check "$pre" "$remove" brewmdm-refresh-timer:disable fatal
    check "$pre" "$remove" systemctl:stop fatal
done
# An absent prefix is normal. An unreadable owner on an existing prefix needs attention.
ln -s tool "$d/stat"
sed "s|^prefix=.*|prefix=$d|" brewmdm-refresh-timer > "$d/timer"
if FAIL=stat:-c PATH="$d:$PATH" /bin/sh "$d/timer" enable; then
    echo "The refresh timer ignored a failed owner lookup" >&2
    failures=$((failures+1))
fi

# Never delete a live generation when the link to it cannot be read.
mkdir -p "$d/prefix/bin" "$d/cache/homebrew/api-old"
touch "$d/lock"
ln -s api-old "$d/cache/homebrew/api"
cat >"$d/readlink" <<'EOF'
#!/bin/sh
touch "$CACHE_DIRECTORY/readlink-attempt"
exit 7
EOF
chmod 755 "$d/readlink"
# This fixture runs as an ordinary package builder. Use its real account for the owner check.
rm "$d/stat"
cat >"$d/prefix/bin/brew" <<'EOF'
#!/bin/sh
set -eu
mkdir -p "$HOMEBREW_CACHE/api/internal"
echo fixture > "$HOMEBREW_CACHE/api/internal/packages.test.jws.json"
EOF
chmod 755 "$d/prefix/bin/brew"
sed -e "s|^prefix=.*|prefix=$d/prefix|" -e "s|/run/brewmdm-prefix.lock|$d/lock|" brewmdm-refresh-cache > "$d/refresh"
if PATH="$d:$PATH" CACHE_DIRECTORY="$d/cache" /bin/sh "$d/refresh"; then
    echo 'The refresh ignored an unreadable cache link' >&2
    failures=$((failures+1))
fi
test -f "$d/cache/readlink-attempt"
test -d "$d/cache/homebrew/api-old"
test "$failures" = 0
