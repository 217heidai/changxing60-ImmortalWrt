#!/bin/bash
# Build the changxing60 Linux kernel: stock F50 config + changxing60-linux.fragment, ThinLTO
set -euo pipefail
cd /src/zte-u30air
OUT=/src/out-linux
mkdir -p $OUT
# 7552n-port: CROSS_COMPILE=aarch64-linux-gnu- enables the x86_64 cross build
# (route A of docs/changxing60/port-design.md); unset keeps the original arm64-native call.
M="make O=$OUT ARCH=arm64 LLVM=1 LLVM_IAS=1 CC=clang LD=ld.lld ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE} -j${JOBS:-10}"
# UMS9620: 4xCortex-A76@2.21G + 4xCortex-A55@2.0G, ISA armv8.2-a+dotprod
# (verified /proc/cpuinfo Features). march = common subset so A55 never
# sees illegal insns; mtune=A76 for the big cores that run the heavy work.
export KCFLAGS="-O3 -march=armv8.2-a+dotprod -mtune=cortex-a76"
cp /work/device.config $OUT/.config
./scripts/config --file $OUT/.config --enable THINLTO
KCONFIG_CONFIG=$OUT/.config ./scripts/kconfig/merge_config.sh -m -O $OUT $OUT/.config /work/changxing60-linux.fragment > /work/merge.log 2>&1
$M olddefconfig
# report fragment options that Kconfig refused (dependency not met / symbol missing)
python3 - <<'P'
import re, sys
def parse(path, strict=False):
    d, bad = {}, []
    for i, raw in enumerate(open(path), 1):
        l = raw.rstrip('\n')
        if strict and (l != l.rstrip() or '\r' in l):
            bad.append(f'{path}:{i}: trailing whitespace/CR: {l!r}'); continue
        m = re.fullmatch(r'(CONFIG_[A-Z0-9_]+)=(y|m|n|[0-9]+|0x[0-9a-fA-F]+|"(?:[^"\\]|\\.)*")', l) or \
            re.fullmatch(r'# (CONFIG_[A-Z0-9_]+) is not set', l)
        if m:
            if strict and m.group(1) in d:
                bad.append(f'{path}:{i}: duplicate {m.group(1)}')
            d[m.group(1)] = m.group(2) if m.lastindex == 2 else 'n'
        elif strict and l and not l.startswith('#'):
            # A malformed line (spaces around =, lowercase symbol, bad
            # value) was silently ignored by merge_config and by this
            # gate alike: the option simply never took effect.
            bad.append(f'{path}:{i}: malformed fragment line: {l!r}')
    if bad:
        print('\n'.join(bad)); sys.exit(1)
    return d
want = parse('/work/changxing60-linux.fragment', strict=True)
device = parse('/work/device.config')
want['CONFIG_THINLTO']='y'  # enabled via scripts/config above, not the fragment; gate it too
got = parse('/src/out-linux/.config')
bad=[f'{k}: want {v} got {got.get(k,"absent")}' for k,v in want.items() if got.get(k,'n' if v=='n' else 'absent')!=v]
open('/work/fragment-rejected.txt','w').write('\n'.join(bad)+'\n'); print('fragment rejected:',len(bad))
for b in bad: print('  '+b)
# device.config diff gate: every baseline symbol the fragment (and
# THINLTO) does not name must survive olddefconfig unchanged, or be
# reported. Compiler-version symbols and symbols Kconfig drops as
# absent are recorded, not fatal; a baseline value silently flipped
# to another value is fatal -- that is a different kernel than the
# device baseline, with nothing naming the change. Select-forced
# flips (a fragment enable selecting a baseline-off symbol) must be
# named in the fragment instead, so the intent is on record.
compiler = {'CONFIG_CC_VERSION_TEXT', 'CONFIG_CLANG_VERSION', 'CONFIG_LLD_VERSION',
            'CONFIG_GCC_VERSION', 'CONFIG_CC_IS_CLANG', 'CONFIG_LD_IS_LLD'}
diff, fatal = [], []
for k, v in device.items():
    if k in want or k == 'CONFIG_THINLTO':
        continue
    g = got.get(k, 'n' if v == 'n' else 'absent')
    if g == v:
        continue
    diff.append(f'{k}: device {v} -> final {g}')
    if k not in compiler and g != 'absent':
        fatal.append(diff[-1])
open('/work/device-config-diff.txt','w').write('\n'.join(diff)+'\n')
print('device.config diff:', len(diff), '(see /work/device-config-diff.txt)')
for d in diff: print('  '+d)
if fatal:
    print('device.config values flipped without a fragment entry:')
    for d in fatal: print('  '+d)
raise SystemExit(1 if bad or fatal else 0)
P
cp $OUT/.config /work/linux.config
# no module of an earlier build may linger (run #55: stale .ko in the cached
# volume masked modules the config no longer builds, until a cold build)
find $OUT -name '*.ko' -delete
start=$(date +%s)
# pipefail above makes a failed make fail the script; the grep is masked
# locally because "no line matched" (exit 1) is not a build failure. The full
# log is tee'd to /work/build-linux.log: the grep below is only a summary, and
# build-all.sh preserves /work/*.log when MU300_KBUILD_LOGS is set.
$M Image modules 2>&1 | tee /work/build-linux.log | { grep -iE "error|undefined|warning:|LTO|^make" || true; } | tail -80
echo "BUILD_SECONDS $(( $(date +%s) - start ))"
ls -la $OUT/arch/arm64/boot/Image
[ -s $OUT/arch/arm64/boot/Image ] || { echo "build-linux: empty kernel Image" >&2; exit 1; }
nko=$(find $OUT -name "*.ko" | wc -l)
echo "$nko modules"
# Zero modules is a broken config, not a kernel: the boot set and the
# rootfs module gate both assume the vendor modules exist.
[ "$nko" -gt 0 ] || { echo "build-linux: no modules built" >&2; exit 1; }
[ -s $OUT/modules.builtin ] || { echo "build-linux: modules.builtin missing/empty" >&2; exit 1; }
