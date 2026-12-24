#!/bin/bash
# Syntax-check every script in the repository, with the interpreter its own shebang names.
#
# WHY. On 2026-10-16 openwrt/build-rootfs.sh -- the one script that produces the image the whole
# project ships -- had been unrunnable in HEAD, and had been for some time, without anyone noticing.
# The cause was a single apostrophe in a comment: the file hands a long script to docker inside one
# single-quoted string, so an apostrophe in a comment ends that string early and the rest is parsed as
# shell. It fails at line 74 with
#
#     openwrt/build-rootfs.sh: 74: Syntax error: "(" unexpected
#
# which names a line that is a *comment* and gives no hint that quoting is the problem. The file's own
# header already warned about exactly this trap, in prose -- and the warning did not prevent it,
# because nothing ever ran the file. Prose does not fail a build; this does.
#
# The check is deliberately the cheapest possible one: parse, do not execute. No test data, no device,
# no docker. That is enough for the whole class -- an unbalanced quote, a stray paren, a bash-ism in a
# POSIX script -- and it costs a second, so there is no reason not to run it before every build.
#
#   tools/check-scripts.sh          (exit 0 = every script parses)
#
# Files with no shebang are skipped: a .c file, a .py with no shebang, a fragment meant to be sourced
# -- none of them claim an interpreter, so there is nothing to check them against.
#
# Two checks in here are not parse checks, because the failures they catch parse perfectly well and
# were both found in the wild: check_embedded (the single-quoted docker script in build-rootfs.sh
# truncating silently) and check_views (LuCI view JS using dom/ui/... without the 'require' line,
# which is a runtime ReferenceError in the browser). Those catch whole classes the parse check cannot.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$here/.." && pwd)"

pass=0
fail=0
skipped=0
allowlisted=0
skipped_list=

# Interpreter for a file, from its shebang: the first word, and for `env X` the word after it. Returns
# non-zero (and prints nothing) when there is no shebang to go on.
interp() {
    head -c 2 "$1" 2>/dev/null | grep -q '#!' || return 1
    set -- $(head -n1 "$1" 2>/dev/null | sed 's/^#!//')
    case ${1:-} in */env|env)
        shift
        # env options and VAR=val assignments precede the interpreter:
        # "#!/usr/bin/env -S python3 -u", "#!/usr/bin/env FOO=bar sh".
        # Taking the next word blindly named "-S"/"FOO=bar" the
        # interpreter and failed a valid script as unknown.
        while [ $# -gt 0 ]; do
            case $1 in
                -u|-C|--unset|--chdir) [ $# -ge 2 ] || break; shift 2 ;;
                -*) shift ;;
                *=*) shift ;;
                *) break ;;
            esac
        done
        ;;
    esac
    # busybox is a multicall binary: "#!/bin/busybox sh" (boot/init) names
    # sh, not busybox -- taking the first word skipped it silently.
    case ${1:-} in */busybox|busybox) shift ;; esac
    printf '%s\n' "${1##*/}"
}

check() {
    local f=$1 rel=${1#"$ROOT"/} i out st
    # Symlinked scripts are listed too (find below): a dangling link
    # or a link to a directory has no script to parse, and skipping
    # it silently is how a broken script shipped unchecked. A link
    # to a regular file is parsed through the link.
    if [ -L "$f" ] && [ ! -f "$f" ]; then fail=$((fail + 1)); echo "FAIL symlink to non-file: $rel"; return 0; fi
    if [ ! -r "$f" ]; then fail=$((fail + 1)); echo "FAIL unreadable: $rel"; return 0; fi
    if ! i=$(interp "$f"); then
        # No shebang is not unchecked: a .sh file claims sh by name
        # (boot/storage.sh et al. shipped syntax errors green), and
        # www JS is served as-is, so node --check it.
        case $f in
            *.sh) i=sh ;;
            */www/*.js) i=node ;;
            *) return 0 ;;
        esac
    fi
    # Judge the exit code, not just the output: a checker that fails
    # silently (or is missing) used to count as a pass. Python is checked
    # with compile() rather than py_compile, which drops __pycache__ in
    # the tree being checked (and refuses cfile=/dev/null since 3.12).
    case $i in
        sh|dash)      out=$(sh -n "$f" 2>&1); st=$? ;;
        ash)
            # ash is not host sh: busybox ash accepts/rejects a
            # different dialect, so sh -n credited scripts the device
            # shell cannot parse (and vice versa). No ash on the host
            # means skipped, never passed.
            if command -v ash >/dev/null 2>&1; then
                out=$(ash -n "$f" 2>&1); st=$?
            else
                skipped=$((skipped + 1)); skipped_list="$skipped_list $rel(no ash)"; return 0
            fi ;;
        bash)         out=$(bash -n "$f" 2>&1); st=$? ;;
        python3|python3.[0-9]*|python) out=$(python3 -W error::SyntaxWarning -c 'import sys; compile(open(sys.argv[1], "rb").read(), sys.argv[1], "exec")' "$f" 2>&1); st=$? ;;
        node)
            # Parsed for real when node exists; counted skipped, never
            # passed, when it does not (same rule as ucode below).
            if command -v node >/dev/null 2>&1; then
                out=$(node --check "$f" 2>&1); st=$?
            else
                skipped=$((skipped + 1)); skipped_list="$skipped_list $rel(no node)"; return 0
            fi ;;
        # rc.common scripts are sh fragments behind a wrapper
        *rc.common) out=$(sh -n "$f" 2>&1); st=$? ;;
        # Allowlisted, not parsed: no host parser for nft/ucode on the
        # runner. Counted separately from skipped, never as passed:
        # crediting them hid that boot/e5-gpt is checked by nothing.
        # Anything else unknown FAILS -- silently skipping it is how
        # boot/init (busybox sh) went unchecked.
        ucode|nft) allowlisted=$((allowlisted + 1)); return 0 ;;
        *) fail=$((fail + 1)); echo "FAIL $rel"; echo "       unknown interpreter: $i"; return 0 ;;
    esac
    if [ "$st" -eq 0 ] && [ -z "$out" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        echo "FAIL $rel"
        [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/       /'
        [ "$st" -ne 0 ] && echo "       checker exited $st"
    fi
}

# build-rootfs.sh hands a long script to docker inside ONE single-quoted string. Any further single
# quote inside that region -- in code, in a comment, anywhere -- ends the string early. The result is
# NOT a syntax error: the file still parses and the sh -n check above passes it. Instead the docker
# command silently receives a different, shorter script, and the build stops partway while still
# exiting 0. That happened twice. Once in a comment, which made the file unrunnable outright. Once in
# a printf format string, which printed everything up to that line, wrote no tarball, and reported
# EXIT=0 -- a build that looked successful and produced nothing. Parsing cannot see either, so the
# region is checked directly here. Use double quotes inside it.
check_embedded() {
    local f=$ROOT/openwrt/build-rootfs.sh open close bad st out
    [ -f "$f" ] || return 0
    # Exact delimiters, exactly once each: the old substring search
    # took the first/last lookalike anywhere (a comment naming the
    # construct, an ls line elsewhere) and checked the wrong region.
    open=$(grep -nE "/bin/sh -eu -c '\$" "$f" | cut -d: -f1)
    close=$(grep -nE "^ls -la /out/\\\$OUT'\$" "$f" | cut -d: -f1)
    if [ "$(printf '%s\n' "$open" | grep -c .)" -ne 1 ] ||
       [ "$(printf '%s\n' "$close" | grep -c .)" -ne 1 ] ||
       [ "$close" -le "$open" ]; then
        fail=$((fail + 1)); echo "FAIL openwrt/build-rootfs.sh"
        echo "       cannot locate the embedded docker script delimiters"
        return
    fi
    # Region to a temp file, rc checked at each step: piped into
    # grep -c, a failed awk reported count 0 and passed as clean.
    local region
    region=$(mktemp) || { fail=$((fail + 1)); echo "FAIL openwrt/build-rootfs.sh"; echo "       mktemp failed"; return; }
    if ! awk -v a="$open" -v b="$close" 'NR>a && NR<b' "$f" > "$region"; then
        fail=$((fail + 1)); echo "FAIL openwrt/build-rootfs.sh"
        echo "       cannot extract the embedded docker script"
        rm -f "$region"; return
    fi
    bad=$(grep -c "'" "$region"); st=$?
    if [ "$st" -gt 1 ]; then
        fail=$((fail + 1)); echo "FAIL openwrt/build-rootfs.sh"
        echo "       grep failed scanning the embedded docker script"
        rm -f "$region"; return
    fi
    # Parse the region too, not just count quotes: a syntax error with
    # balanced quotes passed the count and failed only in the container,
    # hours into the build. The container shell is ash; ash -n when the
    # host has it, else sh -n (the quote count above is the ash-specific
    # trap; the parse itself is dialect-close enough to catch breakage).
    local shell=sh
    command -v ash >/dev/null 2>&1 && shell=ash
    out=$($shell -n "$region" 2>&1); st=$?
    rm -f "$region"
    if [ "$st" -ne 0 ] || [ -n "$out" ]; then
        fail=$((fail + 1)); echo "FAIL openwrt/build-rootfs.sh"
        echo "       embedded docker script does not parse ($shell -n, lines $open-$close):"
        printf '%s\n' "$out" | sed 's/^/       /'
        return
    fi
    if [ "$bad" -eq 0 ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        echo "FAIL openwrt/build-rootfs.sh"
        echo "       $bad single quote(s) inside the single-quoted docker script (lines $open-$close)."
        echo "       Each ends that string early. The file still parses, so this is invisible to the"
        echo "       parse check, but the build truncates there. Use double quotes:"
        awk -v a="$open" -v b="$close" 'NR>a && NR<b && /\047/ {printf "       %d: %s\n", NR, $0}' "$f"
    fi
}

# LuCI view JS: every module-level global must be declared with a 'require' line.
#
# WHY. On 2026-10-16 all three shipped panels -- sms.js, voice.js and fwd.js -- called dom.content(...)
# without ever writing 'require dom'. In LuCI client-side JS none of these names is a global: dom, ui,
# view, rpc, poll, request, fs, uci, network, baseclass are separate modules, and the 'require' line is
# the only thing that puts the name into the scope of that file. The page rendered, then threw
#
#     ReferenceError: dom is not defined
#
# the moment the offending line ran -- which is why the user saw a half-drawn page rather than a broken
# one. Nothing caught it: the files are served straight off disk by uhttpd, so no build step reads them,
# and this script used to prune openwrt/overlay/www outright. The classes it hides a bug in are exactly
# the ones that matter here (E and L are real globals from luci.js; the rest are not).
#
# The check is the same cheap shape as the rest: read the require header, look for `name.` at a token
# boundary, and require a match for every name used. Comment lines are skipped, so prose that happens
# to say "the request." does not trip it.
check_views() {
    local dir=$ROOT/openwrt/overlay/www/luci-static/resources/view f rel req miss g list hits
    [ -d "$dir" ] || return 0
    # find/sort to a temp file, rc checked: in a process substitution
    # both failures were lost and zero views read as all-pass.
    list=$(mktemp) || { fail=$((fail + 1)); echo "FAIL views (mktemp)"; return; }
    if ! find "$dir" -name '*.js' -print0 > "$list.raw"; then
        fail=$((fail + 1)); echo "FAIL views (find could not walk $dir)"
        rm -f "$list" "$list.raw"; return
    fi
    if ! LC_ALL=C sort -z "$list.raw" > "$list"; then
        fail=$((fail + 1)); echo "FAIL views (sort failed)"
        rm -f "$list" "$list.raw"; return
    fi
    rm -f "$list.raw"
    # E and L are deliberately absent: luci.js defines them as genuine globals.
    local mods="dom ui view rpc baseclass poll request fs uci network session tools firewall"
    # -print0/sort -z/read -d '': a newline in a view filename split
    # one file into two bogus paths and the count credited both.
    local nviews=0
    while IFS= read -r -d '' f; do
        nviews=$((nviews + 1))
        rel=${f#"$ROOT"/}
        # tr, not just sed: the case match below tests for the name surrounded by spaces, so the
        # newlines grep emits as separators have to become the same delimiter. Leaving them as
        # newlines makes every name look absent -- the guard reported all four as missing in files
        # that declared all four, which is the failure mode of a guard that cries wolf.
        req=$(grep -o "'require [a-z]*'" "$f" | sed "s/'require //;s/'//" | tr '\n' ' ')
        miss=
        for g in $mods; do
            # Capture, do not pipe into grep -q: under pipefail the
            # first grep dies of SIGPIPE when -q exits on an early
            # match, and the pipeline reports failure despite the hit.
            hits=$(grep -E "(^|[^A-Za-z0-9_.\$])$g\." "$f" | grep -vE '^[[:space:]]*(//|/\*|\*)' || true)
            [ -n "$hits" ] || continue
            case " $req " in *" $g "*) ;; *) miss="$miss$g " ;; esac
        done
        if [ -z "$miss" ]; then
            pass=$((pass + 1))
        else
            fail=$((fail + 1))
            echo "FAIL $rel"
            echo "       missing require for: $miss"
            echo "       header declares:     $req"
            echo "       These are separate LuCI modules, not globals. Without the require line the page"
            echo "       throws ReferenceError as soon as that line runs. Add the missing lines, e.g."
            for g in $miss; do echo "           'require $g';"; done
            for g in $miss; do
                echo "       $g:"
                grep -nE "(^|[^A-Za-z0-9_.\$])$g\." "$f" \
                    | grep -vE '^[0-9]+:[[:space:]]*(//|/\*|\*)' | head -3 | sed "s/^/         /"
            done
        fi
    done < "$list"
    rm -f "$list"
    # Zero views is valid: the changxing60 LuCI panels were deleted
    # (ufi console only), and mu300's overlay/www tree may exist
    # with no view JS in it. Run #74 failed on exactly that.
    [ "$nviews" -gt 0 ] || echo "::warning::no LuCI view JS under $dir (panels deleted; if views should exist, they vanished)"
}

# The same pages, actually executed. The check above only knows the module names on its list; this runs
# the file the way luci.js does (required modules become function parameters) under a stand-in for each,
# and calls every method it exposes. A name that does not exist throws in Node for the same reason it
# throws in the browser, so a typo, or a global from a module nobody listed, is caught too. It found a
# bare `muteBtn` in voice.js -- assigned as this.muteBtn and used as muteBtn six lines later -- that the
# static check could not see, because muteBtn is not the name of any LuCI module.
#
# Skipped, loudly, when node is absent: a check that quietly does not run reads exactly like one that
# passed, which is the failure this whole file exists to stop.
check_views_runtime() {
    local dir=$ROOT/openwrt/overlay/www/luci-static/resources/view out nfiles nfail st f
    # CI sets CHANGXING60_REQUIRE_NODE=1: there, a missing node is a
    # failed check, not a note -- the runner image dropping node must
    # not quietly turn this gate off.
    if [ "${CHANGXING60_REQUIRE_NODE:-0}" = 1 ] && ! command -v node >/dev/null 2>&1; then
        fail=$((fail + 1))
        echo "FAIL node (CHANGXING60_REQUIRE_NODE=1 but node not found)"
        return
    fi
    [ -d "$dir" ] || return 0
    if ! command -v node >/dev/null 2>&1; then
        echo "note: node not found -- view JS was not executed (static require check only)"
        return 0
    fi
    # One list, counted and run: the old count walked the whole tree
    # while the node glob reached only view/*/*.js, so a view at the
    # top level (or deeper) was credited as passed without running.
    local files=() list
    list=$(mktemp) || { fail=$((fail + 1)); echo "FAIL views runtime (mktemp)"; return; }
    if ! find "$dir" -name '*.js' -print0 > "$list.raw"; then
        fail=$((fail + 1)); echo "FAIL views runtime (find could not walk $dir)"
        rm -f "$list" "$list.raw"; return
    fi
    if ! LC_ALL=C sort -z "$list.raw" > "$list"; then
        fail=$((fail + 1)); echo "FAIL views runtime (sort failed)"
        rm -f "$list" "$list.raw"; return
    fi
    rm -f "$list.raw"
    while IFS= read -r -d '' f; do files+=("${f#"$ROOT"/}"); done < "$list"
    rm -f "$list"
    nfiles=${#files[@]}
    [ "$nfiles" -gt 0 ] || return 0
    out=$(cd "$ROOT" && node tools/luci-view-check.js "${files[@]}" 2>&1)
    st=$?
    nfail=$(printf '%s\n' "$out" | grep -c '^FAIL ' || true)
    # The harness exits 0 (no FAIL lines) or 1 (one FAIL line per bad
    # file). Anything else -- a crash after some FAIL lines, more FAIL
    # lines than files, FAIL lines with exit 0 -- is a harness failure,
    # and no view is credited as passed on its word.
    if { [ "$st" -eq 0 ] && [ "$nfail" -eq 0 ]; } ||
       { [ "$st" -eq 1 ] && [ "$nfail" -ge 1 ] && [ "$nfail" -le "$nfiles" ]; }; then
        pass=$((pass + nfiles - nfail))
        fail=$((fail + nfail))
        [ "$nfail" -eq 0 ] || echo "$out"
    else
        fail=$((fail + 1))
        echo "FAIL tools/luci-view-check.js (node exited $st, $nfail FAIL lines for $nfiles files)"
        printf '%s\n' "$out" | sed 's/^/       /'
    fi
}

# The CI workflow's inline run: blocks are scripts too, and nothing else
# parse-checks them: a quoting slip there fails a job hours in (or, in a
# cleanup step, never visibly). Extract every step's run: value with a
# real YAML parser, neutralise ${{ }} expressions, and bash -n each --
# the runner's default shell. The old line-regex extractor missed
# quoted one-liners (the quotes hid the syntax error), folded (>) and
# indent-indicator (|2) block scalars, and re-extracted a "run:" line
# inside another block scalar as a second, bogus script. Located
# relative to ROOT in both layouts (mu300 tree in CI, overlay source in
# this repo), or named outright by CHANGXING60_WORKFLOW, in which case a
# missing file is a failure. Needs PyYAML; absent, this fails loudly
# rather than passing unchecked (CI installs python3-yaml first).
# Settings manifest regression: extract the stage script block and run
# it on a fake root. Covers the three official sources, no-trailing-
# newline glue, image-owned excludes, space/symlink dedup.
check_settings() {
    local stage= cand tmp out
    for cand in "$ROOT/../installer-bundle/device-stage-part-update.sh" \
                "$ROOT/../changxing60/installer-bundle/device-stage-part-update.sh"; do
        [ -f "$cand" ] && { stage=$cand; break; }
    done
    [ -n "$stage" ] || { fail=$((fail + 1)); echo "FAIL settings (stage script missing)"; return; }
    tmp=$(mktemp -d) || { fail=$((fail + 1)); echo "FAIL settings (mktemp)"; return; }
    mkdir -p "$tmp/root/etc/config" "$tmp/root/etc/changxing60" "$tmp/root/etc/passwall" \
        "$tmp/root/etc/smartdns" "$tmp/root/etc/nixio" "$tmp/root/lib/upgrade/keep.d" \
        "$tmp/root/lib/apk/packages" "$tmp/root/opt/changxing60" "$tmp/root/etc/foo bar" \
        "$tmp/root/realdir"
    echo wifi > "$tmp/root/etc/config/wireless"
    echo sms > "$tmp/root/etc/changxing60/sms.txt"
    echo stamp > "$tmp/root/etc/changxing60/overlay-marker"
    echo node > "$tmp/root/etc/passwall/nodes"
    echo changed > "$tmp/root/etc/smartdns/custom.conf"
    echo same > "$tmp/root/etc/smartdns/other.conf"
    echo cert > "$tmp/root/etc/nixio/cert.pem"
    echo 800 > "$tmp/root/opt/changxing60/charge-cap"
    echo x > "$tmp/root/etc/foo bar/baz"
    echo y > "$tmp/root/realdir/inner"
    ln -s ../realdir "$tmp/root/etc/linkdir"
    printf '/etc/changxing60/\n/etc/foo bar/' > "$tmp/root/etc/sysupgrade.conf"
    printf '/etc/config/\n/etc/passwall/\n/etc/linkdir\n/etc/linkdir/inner' > "$tmp/root/lib/upgrade/keep.d/base"
    printf '/etc/smartdns/custom.conf %s\n/etc/smartdns/other.conf %s\n' \
        0000000000000000000000000000000000000000000000000000000000000000 \
        "$(sha256sum "$tmp/root/etc/smartdns/other.conf" | cut -d' ' -f1)" \
        > "$tmp/root/lib/apk/packages/smartdns.conffiles_static"
    sed -n '/# BEGIN image-owned-settings-filter/,/# END image-owned-settings-filter/p' "$stage" \
        | sed "s#/.e5-update/settings.tar#$tmp/settings.tar#g" > "$tmp/block.sh"
    out=$(cd "$tmp/root" && view="$tmp" E5_NV_POLICY=preserve sh -eu "$tmp/block.sh" 2>&1) || {
        fail=$((fail + 1)); echo "FAIL settings manifest run: $out"; rm -rf "$tmp"; return; }
    local members; members=$(tar -tf "$tmp/settings.tar")
    local want
    for want in etc/config/wireless etc/changxing60/sms.txt etc/passwall/nodes \
            etc/smartdns/custom.conf etc/nixio/cert.pem opt/changxing60/charge-cap \
            "etc/foo bar/baz" etc/linkdir/inner; do
        case "
$members
" in *"
$want
"*) pass=$((pass + 1)) ;;
            *) fail=$((fail + 1)); echo "FAIL settings manifest missing: $want" ;;
        esac
    done
    for want in etc/changxing60/overlay-marker etc/smartdns/other.conf; do
        case "
$members
" in *"
$want
"*) fail=$((fail + 1)); echo "FAIL settings manifest should exclude: $want" ;;
            *) pass=$((pass + 1)) ;;
        esac
    done
    rm -rf "$tmp"
}

# part_grow_ext4 must run resize2fs through the extracted ext4-tools
# loader: the update ramdisk has no /usr/sbin/resize2fs (nor its musl
# loader), so the bare path failed every menu-6 update at 3/5 and the
# root filesystem stayed at the 2 GiB image size inside a 4 GiB
# partition. Run the function against a stub loader and a fake
# superblock, and assert the exact loader invocation; also assert the
# caller passes the tools dir.
check_grow() {
    local prog=$ROOT/boot/part-progress.sh upd=$ROOT/boot/part-update.sh tmp out
    if [ ! -f "$prog" ] || [ ! -f "$upd" ]; then
        fail=$((fail + 1)); echo "FAIL grow (boot/part-progress.sh or boot/part-update.sh missing)"; return
    fi
    # Any bare /usr/sbin/* call in a boot script hits a path the ramdisk
    # does not have (tools run via $ram/tools + loader). Comments and
    # $tools-prefixed paths are fine; a call after ; or | counts too.
    if grep -nE '(^|[;&|[:space:]])/usr/sbin/' "$ROOT"/boot/*.sh "$ROOT"/boot/init |
            grep -qvE ':[[:space:]]*#'; then
        fail=$((fail + 1)); echo "FAIL grow (bare /usr/sbin/ call in boot script; ramdisk has none)"
    else
        pass=$((pass + 1))
    fi
    if grep -qE 'part_grow_ext4 .*"\$ram/tools"' "$upd"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL grow (part-update.sh does not pass \$ram/tools to part_grow_ext4)"
    fi
    tmp=$(mktemp -d) || { fail=$((fail + 1)); echo "FAIL grow (mktemp)"; return; }
    mkdir -p "$tmp/tools/lib" "$tmp/tools/usr/lib" "$tmp/tools/usr/sbin" "$tmp/run"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s/loader-args"\n' "$tmp" > "$tmp/tools/lib/ld-musl-aarch64.so.1"
    chmod +x "$tmp/tools/lib/ld-musl-aarch64.so.1"
    # Fake device: only the superblock fields part_grow_ext4 reads back
    # (blocks_lo @1028, log_block_size @1048, blocks_hi @1360), for a
    # 4 GiB root: 8388608 sectors, 1048576 4-KiB blocks.
    python3 - "$tmp/dev" <<'PYEOF'
import struct, sys
buf = bytearray(2048)
struct.pack_into('<I', buf, 1028, 1048576)
struct.pack_into('<I', buf, 1048, 2)
struct.pack_into('<I', buf, 1360, 0)
open(sys.argv[1], 'wb').write(buf)
PYEOF
    # /run is not writable in every check environment; the log path is
    # the only /run reference in the function, point it at the tmp dir.
    sed "s#/run/part-growfs.log#$tmp/run/part-growfs.log#" "$prog" > "$tmp/part-progress.sh"
    out=$(sh -c '. "$1"; part_grow_ext4 "$2" 8388608 "$3"' _ "$tmp/part-progress.sh" "$tmp/dev" "$tmp/tools" 2>&1)
    if [ $? -eq 0 ] && [ "$(cat "$tmp/loader-args" 2>/dev/null)" = \
            "--library-path $tmp/tools/lib:$tmp/tools/usr/lib $tmp/tools/usr/sbin/resize2fs -f $tmp/dev 1048576" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL grow (loader invocation: $(cat "$tmp/loader-args" 2>/dev/null) $out)"
    fi
    rm -rf "$tmp"
}

# Menu-6 update must not lose default-boot: init restores slot A
# (next cold boot = Android) unless a default-boot file says linux,
# and settings.tar only carries it if the old root had one. Extract
# the ensure block from part-update.sh and run it on fake roots:
# missing -> linux in both locations, explicit android preserved,
# existing linux preserved.
check_default_boot() {
    local upd=$ROOT/boot/part-update.sh tmp out
    if [ ! -f "$upd" ]; then
        fail=$((fail + 1)); echo "FAIL default-boot (boot/part-update.sh missing)"; return
    fi
    tmp=$(mktemp -d) || { fail=$((fail + 1)); echo "FAIL default-boot (mktemp)"; return; }
    sed -n '/# BEGIN default-boot-ensure/,/# END default-boot-ensure/p' "$upd" > "$tmp/block.sh"
    if [ ! -s "$tmp/block.sh" ]; then
        fail=$((fail + 1)); echo "FAIL default-boot (ensure block missing in part-update.sh)"
        rm -rf "$tmp"; return
    fi
    # log() is init's; stub it for the extracted block.
    printf 'log() { :; }\n' > "$tmp/run.sh"
    cat "$tmp/block.sh" >> "$tmp/run.sh"
    # Cases: missing/garbage -> linux both; explicit android (either
    # location) -> android both; conflict -> changxing60 wins, both synced.
    # Init ORs the two files, so any disagreement is a bug.
    for spec in "c1|||linux" "c2|android||android" "c3||linux|linux" \
                "c4|garbage||linux" "c5|android|linux|android" "c6||android|android" \
                "c7|linux |android|android"; do
        c=${spec%%|*}; rest=${spec#*|}; a=${rest%%|*}; rest=${rest#*|}; b=${rest%%|*}; want=${rest#*|}
        mkdir -p "$tmp/$c/etc/changxing60" "$tmp/$c/etc/e5linux"
        [ -n "$a" ] && printf '%s\n' "$a" > "$tmp/$c/etc/changxing60/default-boot"
        [ -n "$b" ] && printf '%s\n' "$b" > "$tmp/$c/etc/e5linux/default-boot"
        out=$(new="$tmp/$c" sh -eu "$tmp/run.sh" 2>&1)
        if [ "$(cat "$tmp/$c/etc/changxing60/default-boot" 2>/dev/null)" = "$want" ] &&
           [ "$(cat "$tmp/$c/etc/e5linux/default-boot" 2>/dev/null)" = "$want" ]; then
            pass=$((pass + 1))
        else
            fail=$((fail + 1)); echo "FAIL default-boot ($spec: $out)"
        fi
    done
    rm -rf "$tmp"
}

# Menu-6 Updating page must survive the connector-probe race and leave
# evidence: the painter retries drm_setup for 30 s (no procd respawn
# in the ramdisk), and part-update copies its log into the new root
# (persist is overwritten by the next boot). Both were missing when
# the 2026-12-23 update ran blind with no log to diagnose.
check_part_screen() {
    local c=$ROOT/boot/part-screen.c upd=$ROOT/boot/part-update.sh
    if grep -q 'DRM not ready, retrying up to 30s' "$c" 2>/dev/null &&
       grep -q 'setup_deadline = mono_ms() + 30000' "$c"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL part-screen (painter 30s DRM retry missing)"
    fi
    if grep -qF 'cp /run/part-screen.log "$new/root/part-screen.log"' "$upd" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL part-screen (log copy into new root missing)"
    fi
}

# UFI Wi-Fi page (2026-12-23 hardware test): status bands must use the
# frontend Android codes or the band select falls back to auto and a
# submit rewrites the channel; SAE/OWE/6G must be rejected in the
# backend, not written to UCI (sae-mixed took vendor hostapd down);
# the frontend must not force 80 MHz on a channel pick. And wifi-mac
# must run before openwrt-wifi-config or the default SSID suffix is a
# random pre-factory MAC.
check_ufi_wifi() {
    local b=$ROOT/openwrt/build-rootfs.sh hw=$ROOT/openwrt/overlay/etc/init.d/changxing60-hw
    if grep -q 'ufi hotspot band code patch' "$b" 2>/dev/null &&
       grep -q 'ufi hotspot default band patch' "$b" &&
       grep -q 'ufi hotspot sae reject patch' "$b" &&
       grep -q 'ufi hotspot wpa3 reject patch' "$b" &&
       grep -q 'ufi hotspot owe reject patch' "$b" &&
       grep -q 'ufi hotspot 6g reject patch' "$b" &&
       grep -q 'ufi hotspot bandwidth reject patch' "$b" &&
       grep -q 'ufi hotspot band reject patch' "$b" &&
       grep -q 'ufi hotspot channel check patch' "$b" &&
       grep -q 'ufi bandwidth keep patch' "$b"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL ufi-wifi (hotspot patches missing in build-rootfs.sh)"
    fi
    local mac cfg
    mac=$(grep -n 'bin/wifi-mac' "$hw" 2>/dev/null | head -1 | cut -d: -f1)
    cfg=$(grep -n 'bin/openwrt-wifi-config' "$hw" 2>/dev/null | head -1 | cut -d: -f1)
    if [ -n "$mac" ] && [ -n "$cfg" ] && [ "$mac" -lt "$cfg" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL ufi-wifi (wifi-mac must run before openwrt-wifi-config)"
    fi
    # Default network mode is 4G (user 2026-12-23): the lock-state seed
    # replays at boot; a retained user choice overwrites it on upgrade.
    if [ "$(cat "$ROOT/openwrt/overlay/etc/unisoc-modem/lock-state.d/mode" 2>/dev/null)" = 4g ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL ufi-wifi (default network mode seed must be 4g)"
    fi
    # lock applies/replays must bypass the netswitch SFUN intercept or
    # switching mode/band/cell leaves sipa_eth0 down (2026-12-23).
    if grep -q '^export CX60_AT_INTERNAL=1$' "$ROOT/openwrt/overlay/usr/libexec/unisoc-modem/lock" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL ufi-wifi (lock wrapper must export CX60_AT_INTERNAL=1)"
    fi
    # Panel idle default 60s (user 2026-12-23): the seed must live in
    # openwrt/overlay, the only etc/ tree build-rootfs copies in. It was
    # first seeded under rootfs/overlay/etc, which is inert (only
    # rootfs/overlay/opt/changxing60 ships), so no package ever carried
    # it and the screen never auto-darkened by default.
    if [ "$(cat "$ROOT/openwrt/overlay/etc/changxing60/panel-idle" 2>/dev/null)" = 60 ] &&
       [ ! -e "$ROOT/rootfs/overlay/etc/changxing60/panel-idle" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL panel-idle (seed must be 60 in openwrt/overlay, not rootfs/overlay)"
    fi
    # bootdiag steady-state retirement: past 900s + LAN handed to netifd,
    # the 20s loop must stop evidence/heartbeat/sync (ext4 write + sync
    # every 20s for the whole boot) and bootdiag must exit early on cron.
    if grep -q 'steady=1' "$ROOT/openwrt/overlay/opt/changxing60/bin/bootdiag-loop" 2>/dev/null &&
       grep -q 'MAXUPTIME.*vendor-bisect' "$ROOT/openwrt/overlay/opt/changxing60/bin/bootdiag" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL bootdiag-steady (loop/bootdiag must retire past 900s)"
    fi
    # hotspot-watch healthy tick (30 s, whole boot): ubus + sleep are the
    # only execs; sed/cat/rm forks there were pure steady-state waste.
    if grep -q 'Builtin case parsing' "$ROOT/rootfs/overlay/opt/changxing60/bin/hotspot-watch" 2>/dev/null &&
       ! grep -q 'sed -n.*status' "$ROOT/rootfs/overlay/opt/changxing60/bin/hotspot-watch" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL hotspot-watch-fork (healthy tick must parse ubus with builtins)"
    fi
    # smsd signature (5 s, whole boot): the +CMTI grep must stay behind
    # the mtime gate, not run every round on an unchanged URC log.
    if grep -q 'urc_written' "$ROOT/rootfs/overlay/opt/changxing60/bin/changxing60-smsd" 2>/dev/null &&
       grep -q -- '"$URC_MARK" -nt "$f"' "$ROOT/rootfs/overlay/opt/changxing60/bin/changxing60-smsd" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL smsd-signature (grep must be mtime-gated)"
    fi
    # smsd full sync: AT+CMGL/CNMI must stay behind the evidence gate
    # (URC written / parked parts / backstop), not run every interval.
    if grep -q 'SYNC_BACKSTOP' "$ROOT/rootfs/overlay/opt/changxing60/bin/changxing60-smsd" 2>/dev/null &&
       grep -q 'urc_seen' "$ROOT/rootfs/overlay/opt/changxing60/bin/changxing60-smsd" 2>/dev/null; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL smsd-sync-gate (full sync must be evidence-gated)"
    fi
}

# Kernel logspam patches live in two layouts: CI runs this from the
# patched mu300 tree (ROOT/kernel/build-all.sh + ROOT/kernel/patches/,
# the inner patches), a local run from the overlay (ROOT/../patches/,
# the patch-of-patch files, no kernel/ tree). Check what each layout
# can see; finding neither is a failure, not a pass. A wrong inner
# hunk count (sipa-wcn +114,8 for a 7-line body, 2026-12-23) applies
# cleanly as an outer patch and only breaks the kernel build, so hunk
# headers are counted against their bodies wherever reachable -- in
# CI that covers the inner patches themselves.
check_kernel_patches() {
    local ba=$ROOT/kernel/build-all.sh kp=$ROOT/kernel/patches pp=$ROOT/../patches
    local sipa= log= out st
    if [ -f "$ba" ]; then
        # Word-bounded: sipa-wcn-logspam-quiet alone must not satisfy
        # the plain logspam-quiet requirement by substring.
        if grep -Eq '^KPATCHES=.*(^|[ "])logspam-quiet([ "]|$)' "$ba" &&
           grep -Eq '^KPATCHES=.*(^|[ "])sipa-wcn-logspam-quiet([ "]|$)' "$ba"; then
            pass=$((pass + 1))
        else
            fail=$((fail + 1)); echo "FAIL kernel-patches (KPATCHES must list logspam-quiet and sipa-wcn-logspam-quiet)"
        fi
    fi
    [ -f "$kp/sipa-wcn-logspam-quiet.patch" ] && sipa=$kp/sipa-wcn-logspam-quiet.patch
    [ -z "$sipa" ] && [ -f "$pp/kernel-patches-sipa-wcn-logspam-quiet.patch.patch" ] && sipa=$pp/kernel-patches-sipa-wcn-logspam-quiet.patch.patch
    [ -f "$kp/logspam-quiet.patch" ] && log=$kp/logspam-quiet.patch
    [ -z "$log" ] && [ -f "$pp/kernel-patches-logspam-quiet.patch.patch" ] && log=$pp/kernel-patches-logspam-quiet.patch.patch
    if [ -n "$sipa" ] && grep -q 'WCN_DBG.*__wcn_get_sw_ver' "$sipa" &&
       [ -n "$log" ] && grep -q 'charger-manager-sqc-v8' "$log" &&
       grep -q 'dev_dbg.*capacity orig' "$log"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL kernel-patches (WCN_DBG sw_ver / sqc dev_dbg lines missing)"
    fi
    out=$(python3 - "$kp" "$pp" <<'PYEOF' 2>&1
import glob, os, re, sys
files = sorted(glob.glob(os.path.join(sys.argv[1], '*.patch'))) + \
        sorted(glob.glob(os.path.join(sys.argv[2], '*.patch.patch')))
if not files:
    sys.exit('no kernel patches reachable under %s or %s' % tuple(sys.argv[1:]))
bad = []
for fn in files:
    lines = open(fn, errors='replace').read().splitlines()
    i = 0
    while i < len(lines):
        m = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', lines[i])
        if not m:
            i += 1
            continue
        want = (int(m.group(2) or 1), int(m.group(4) or 1))
        got = [0, 0]
        i += 1
        while i < len(lines) and (got[0] < want[0] or got[1] < want[1]):
            line = lines[i]
            # A short body must not swallow the next file header to
            # make its counts: ---/+++/diff/@@ at column 0 ends the
            # hunk, and the mismatch below reports it.
            if line.startswith(('--- ', '+++ ', 'diff --git ', '@@ ')):
                break
            if line.startswith('\\'):
                i += 1
                continue
            c = line[:1]
            if c == ' ' or line == '':
                got[0] += 1; got[1] += 1
            elif c == '-':
                got[0] += 1
            elif c == '+':
                got[1] += 1
            else:
                break
            i += 1
        if tuple(got) != want:
            bad.append('%s: hunk header wants %d/%d, body is %d/%d (near line %d)'
                       % (fn, want[0], want[1], got[0], got[1], i))
        elif i < len(lines) and lines[i][:1] in (' ', '+', '-') \
                and not lines[i].startswith(('--- ', '+++ ')):
            # Body longer than the header: the surplus line is not a
            # file header, so the counts above only matched by luck.
            bad.append('%s: hunk body longer than header %d/%d (near line %d)'
                       % (fn, want[0], want[1], i))
if bad:
    sys.exit('\n'.join(bad))
PYEOF
); st=$?
    if [ "$st" -eq 0 ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); echo "FAIL kernel-patches (hunk header/body count mismatch)"
        printf '%s\n' "$out" | sed 's/^/       /'
    fi
}

check_workflow() {
    local wf=${CHANGXING60_WORKFLOW:-} cand tmp n f out st base
    if [ -z "$wf" ]; then
        for cand in "$ROOT/../.github/workflows/build-changxing60-immortalwrt.yml" \
                    "$ROOT/../../.github/workflows/build-changxing60-immortalwrt.yml"; do
            [ -f "$cand" ] && { wf=$cand; break; }
        done
        [ -n "$wf" ] || return 0
    fi
    if [ ! -f "$wf" ]; then
        fail=$((fail + 1)); echo "FAIL workflow (not found: $wf)"; return
    fi
    tmp=$(mktemp -d) || { fail=$((fail + 1)); echo "FAIL workflow (mktemp)"; return; }
    n=$(python3 - "$wf" "$tmp" <<'PYEOF' 2>&1
import re, sys
from pathlib import Path
try:
    import yaml
except ImportError:
    sys.exit('PyYAML not available (install python3-yaml); workflow run: blocks unchecked')
try:
    # safe_load, not compose: anchors/aliases/merge keys must resolve
    # to the steps the runner will execute; compose left an aliased
    # step invisible to this check.
    doc = yaml.safe_load(Path(sys.argv[1]).read_text())
except yaml.YAMLError as e:
    sys.exit('workflow YAML does not parse: %s' % e)
out, n = Path(sys.argv[2]), 0

def default_shell(node):
    if isinstance(node, dict):
        run = (node.get('defaults') or {}).get('run') or {}
        if isinstance(run, dict) and isinstance(run.get('shell'), str):
            return run['shell']
    return None

wf_shell = default_shell(doc)
jobs = doc.get('jobs') if isinstance(doc, dict) else None
if isinstance(jobs, dict):
    for job in jobs.values():
        if not isinstance(job, dict):
            continue
        steps = job.get('steps')
        if not isinstance(steps, list):
            continue
        job_shell = default_shell(job) or wf_shell
        for idx, step in enumerate(steps):
            if not isinstance(step, dict) or not isinstance(step.get('run'), str):
                continue
            raw = step.get('shell') if isinstance(step.get('shell'), str) else job_shell
            interp = (raw or 'bash').split()[0].rsplit('/', 1)[-1]
            ext = interp if interp in ('bash', 'sh', 'python') else 'unknown'
            script = re.sub(r'\$\{\{.*?\}\}', '__GHA_EXPR__', step['run'], flags=re.S)
            (out / ('%d_step%d.%s' % (n, idx, ext))).write_text(script + '\n')
            n += 1
print(n)
PYEOF
)
    case $n in ''|*[!0-9]*)
        fail=$((fail + 1)); echo "FAIL workflow (extraction failed for $wf)"
        printf '%s\n' "$n" | sed 's/^/       /'
        rm -rf "$tmp"; return ;;
    esac
    if [ "$n" -eq 0 ]; then
        fail=$((fail + 1)); echo "FAIL workflow (no run: blocks extracted from $wf)"
        rm -rf "$tmp"; return
    fi
    for f in "$tmp"/*; do
        # Checked with the interpreter the step names: bash -n on an
        # sh: step passes bashisms the runner's sh then rejects.
        case $f in
            *.bash) out=$(bash -n "$f" 2>&1); st=$? ;;
            *.sh)   out=$(sh -n "$f" 2>&1); st=$? ;;
            *.python) out=$(python3 -W error::SyntaxWarning -c 'import sys; compile(open(sys.argv[1], "rb").read(), sys.argv[1], "exec")' "$f" 2>&1); st=$? ;;
            *)      out="unsupported shell: step (no checker for its interpreter)"; st=1 ;;
        esac
        if [ "$st" -eq 0 ] && [ -z "$out" ]; then
            pass=$((pass + 1))
        else
            base=$(basename "$f"); base=${base%.*}
            fail=$((fail + 1))
            echo "FAIL workflow run: block ${base##*_} of $wf"
            [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/       /'
        fi
    done
    rm -rf "$tmp"
}

# Everything that could plausibly be a script. git ls-files would miss the working-tree rename that is
# in flight (the whole point is to check what is on disk, not what is committed), so this walks the
# tree -- minus the heavy or foreign parts.
list_tmp=$(mktemp) || { echo "FAIL: mktemp failed"; exit 1; }
trap 'rm -f "$list_tmp" "$list_tmp.raw"' EXIT
if ! find "$ROOT" \
    -path "$ROOT/.git" -prune -o \
    -path "$ROOT/out" -prune -o \
    -path "$ROOT/work" -prune -o \
    -path "$ROOT/dumps" -prune -o \
    -path "$ROOT/upstream" -prune -o \
    -path '*/__pycache__' -prune -o \
    -path '*/node_modules' -prune -o \
    \( -type f -o -type l \) -print0 > "$list_tmp.raw"; then
    echo "FAIL: find could not walk $ROOT"; exit 1
fi
LC_ALL=C sort -z "$list_tmp.raw" > "$list_tmp" || { echo "FAIL: sort failed"; exit 1; }
rm -f "$list_tmp.raw"
while IFS= read -r -d '' f; do
    check "$f"
done < "$list_tmp"
rm -f "$list_tmp"

check_embedded
check_views
check_views_runtime
check_workflow
check_settings
check_grow
check_default_boot
check_part_screen
check_ufi_wifi
check_kernel_patches

echo
echo "$pass passed, $fail failed, $skipped skipped (no host parser available), $allowlisted allowlisted (ucode/nft, no host parser)"
# Skipped is a hard gate, not a note: a missing ash/node parser used
# to exit 0, so CI stayed green with scripts checked by nothing.
# ucode/nft are the named allowlist above; anything else skipped fails.
if [ "$skipped" -gt 0 ]; then
    echo "FAIL: $skipped script(s) skipped for lack of a host parser:$skipped_list"
    exit 1
fi
# Zero checked is not a pass: it means ROOT is not the tree this script
# thinks it is, which is exactly the false green CI must not ship on.
[ "$pass" -gt 0 ] || { echo "FAIL: no scripts were checked (ROOT=$ROOT)"; exit 1; }
[ "$fail" -eq 0 ] || exit 1
