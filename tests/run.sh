#!/usr/bin/env bash
# Kit tests: no sudo, no network, never runs a setup for real.
# switch.sh is only invoked with inputs it must refuse during validation,
# before it touches the server (validation precedes the root check and
# every side effect in switch.sh; each refusal test also asserts the
# expected error message, so a refusal for the wrong reason fails).
set -u
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1

pass=0 fail=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
bad()  { fail=$((fail+1)); echo "FAIL - $1"; }
check() { # check NAME COMMAND...
    local name=$1; shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}

OSES="netbsd alpine debian ubuntu arch fedora proxmox rocky alma centos openbsd nixos"

echo "== syntax: bash -n switch.sh + setup scripts"
check "bash -n switch.sh" bash -n switch.sh
check "bash -n tests/run.sh" bash -n tests/run.sh
for os in $OSES; do
    check "bash -n $os/setup-server.sh" bash -n "$os/setup-server.sh"
    for w in "$os"/*-pxe-watcher.sh; do
        [ -e "$w" ] && check "bash -n $w" bash -n "$w"
    done
done

echo "== syntax: sh -n shell templates (placeholders -> dummy)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for t in */templates/*.sh.in */templates/install.site.in alpine/answers/default.answers; do
    [ -e "$t" ] || continue
    sed -E 's/__[A-Z][A-Z0-9_]*__/dummy/g' "$t" > "$tmp/t.sh"
    check "sh -n $t" sh -n "$tmp/t.sh"
done

echo "== shellcheck (warning level; skipped if not installed)"
if command -v shellcheck >/dev/null; then
    scripts=(switch.sh tests/run.sh)
    for os in $OSES; do scripts+=("$os/setup-server.sh"); done
    if shellcheck -S warning "${scripts[@]}"; then
        ok "shellcheck -S warning"
    else
        bad "shellcheck -S warning"
    fi
else
    echo "skip - shellcheck not installed (CI installs it)"
fi

echo "== switch.sh refusal tests (must refuse in validation, no side effects)"
refuse() { # refuse NAME EXPECTED_SUBSTRING COMMAND...
    local name=$1 want=$2; shift 2
    local out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -ne 0 ]; then
        case "$out" in
            *"$want"*) ok "refuse: $name" ;;
            *) bad "refuse: $name (exit $rc but message was: $out)" ;;
        esac
    else
        bad "refuse: $name (exit 0! output: $out)"
    fi
}
refuse "unknown OS" "usage:" \
    env PXE_PASSWORD=testpass ./switch.sh plan9 --user alice
refuse "missing --user" "--user NAME is required" \
    env PXE_PASSWORD=testpass ./switch.sh debian
refuse "missing password" "password required" \
    env -u PXE_PASSWORD ./switch.sh debian --user alice
refuse "bad hostname" "--hostname must be a DNS label" \
    env PXE_PASSWORD=testpass ./switch.sh debian --user alice --hostname 'Bad_Host!'
refuse "bad --ip" "--ip octet out of range" \
    env PXE_PASSWORD=testpass ./switch.sh debian --user alice --ip 999.1.1.1
refuse "bad --ip prefix" "--ip prefix must be 8-30" \
    env PXE_PASSWORD=testpass ./switch.sh debian --user alice --ip 192.0.2.50/99
refuse "--ssh-password-auth no without key" "requires --ssh-key" \
    env PXE_PASSWORD=testpass ./switch.sh debian --user alice --ssh-password-auth no
refuse "ubuntu --arch i386" "Ubuntu dropped i386" \
    env PXE_PASSWORD=testpass ./switch.sh ubuntu --user alice --arch i386
refuse "netbsd --firmware uefi" "BIOS only" \
    env PXE_PASSWORD=testpass ./switch.sh netbsd --user alice --firmware uefi
refuse "openbsd without --mac" "needs --mac" \
    env PXE_PASSWORD=testpass ./switch.sh openbsd --user alice
refuse "bad --disk path" "--disk must be a disk name" \
    env PXE_PASSWORD=x ./switch.sh debian --user alice --disk ../sda
refuse "bad --disk for netbsd" "--disk for netbsd must be a native disk name" \
    env PXE_PASSWORD=x ./switch.sh netbsd --user alice --mac aa:bb:cc:dd:ee:ff --disk sda
refuse "bad --packages" "--packages must be a comma list" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --packages 'htop;rm'
refuse "bad --timezone" "--timezone" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --timezone Nowhere/Nope
refuse "bad --keymap" "--keymap must look like" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --keymap 'GB!'
refuse "bad --locale" "--locale must look like" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --locale english
refuse "bad --domain" "--domain must be a DNS domain" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --domain 'a..b'
refuse "bad --swap" "--swap must be a size" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --swap 3X
refuse "bad --filesystem" "--filesystem must be ext4, xfs or btrfs" \
    env PXE_PASSWORD='x' ./switch.sh debian --user alice --filesystem zfs
refuse "netbsd --filesystem xfs" "NetBSD root is FFS only" \
    env PXE_PASSWORD='x' ./switch.sh netbsd --user alice --mac aa:bb:cc:dd:ee:ff --filesystem xfs
refuse "openbsd --filesystem btrfs" "OpenBSD root is FFS/UFS only" \
    env PXE_PASSWORD='x' ./switch.sh openbsd --user alice --mac aa:bb:cc:dd:ee:ff --filesystem btrfs
refuse "alpine --filesystem xfs" "Alpine setup-disk sys install is ext4 only" \
    env PXE_PASSWORD='x' ./switch.sh alpine --user alice --filesystem xfs
refuse "ubuntu --filesystem xfs" "Ubuntu autoinstall direct layout is ext4 only" \
    env PXE_PASSWORD='x' ./switch.sh ubuntu --user alice --filesystem xfs
refuse "rocky --filesystem btrfs" "no btrfs support" \
    env PXE_PASSWORD='x' ./switch.sh rocky --user alice --filesystem btrfs
refuse "unknown option" "unknown option" \
    env PXE_PASSWORD=testpass ./switch.sh debian --user alice --frobnicate

echo "== template placeholder audit + README checks"
if python3 - <<'PY'
import pathlib, re, sys
root = pathlib.Path('.')
oses = "netbsd alpine debian ubuntu arch fedora proxmox rocky alma centos openbsd nixos".split()
errors = []

# Every __PLACEHOLDER__ in an OS's templates must be substituted by its
# setup-server.sh (mentioned there). '____' is two placeholders back to back.
for os in oses:
    setup = (root / os / 'setup-server.sh').read_text()
    # Some placeholders are filled at install time by the served install
    # script itself (e.g. NixOS __GRUB_CONFIG__/__SWAP_MIB__ in
    # configuration.nix), so those scripts count as substituters too.
    for f in (root / os / 'templates').glob('*.sh.in'):
        setup += f.read_text(errors='ignore')
    placeholders = set()
    for f in (root / os / 'templates').rglob('*'):
        if f.is_file():
            text = f.read_text(errors='ignore').replace('____', '__ __')
            placeholders |= set(re.findall(r'__[A-Z][A-Z0-9_]*__', text))
    for ph in sorted(placeholders):
        if ph not in setup:
            errors.append(f"{os}: template placeholder {ph} never substituted in setup-server.sh")

readme = (root / 'README.md').read_text()
switch = (root / 'switch.sh').read_text()

# README examples must name real OSes.
for os in re.findall(r'\./switch\.sh\s+([a-z0-9]+)', readme):
    if os not in oses:
        errors.append(f"README example uses unknown OS: {os}")

# Every --option in the README variables table must be parsed by switch.sh.
in_table = False
for line in readme.splitlines():
    if line.startswith('## Setup variables'):
        in_table = True
    elif in_table and line.startswith('## '):
        break
    elif in_table and line.startswith('| `--'):
        opt = re.match(r'\| `(--[a-z-]+)', line).group(1)
        if opt not in switch:
            errors.append(f"README variables table lists {opt}, not parsed by switch.sh")

for e in errors:
    print("FAIL -", e)
sys.exit(1 if errors else 0)
PY
then
    ok "placeholder audit + README examples/options"
else
    bad "placeholder audit + README examples/options"
fi

echo "== no baked secrets / personal / machine values"
# tests/ and .github/ are excluded: this file names the forbidden strings.
baked=$(grep -rInE --exclude-dir=tests --exclude-dir=.github --exclude-dir=.git \
    'craig|GX150|Dell|OptiPlex|192\.168\.1\.200|enp1s0' . || true)
if [ -z "$baked" ]; then
    ok "no baked personal/machine values"
else
    bad "no baked personal/machine values"; echo "$baked"
fi
macs=$(grep -rInoE --exclude-dir=tests --exclude-dir=.github --exclude-dir=.git \
    '([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' . \
    | grep -viE 'aa:bb:cc:dd:ee:ff|ff:ff:ff:ff:ff:ff' || true)
if [ -z "$macs" ]; then
    ok "no baked MAC addresses (doc example aa:bb:cc:dd:ee:ff allowed)"
else
    bad "no baked MAC addresses"; echo "$macs"
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
