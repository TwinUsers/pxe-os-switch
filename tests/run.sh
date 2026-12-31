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

OSES="netbsd alpine debian ubuntu arch fedora proxmox rocky alma centos openbsd nixos slackware opensuse"

echo "== syntax: bash -n switch.sh + setup scripts"
check "bash -n switch.sh" bash -n switch.sh
check "bash -n pxe-probe-watcher.sh" bash -n pxe-probe-watcher.sh
check "bash -n pxe-revert-probe.sh" bash -n pxe-revert-probe.sh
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
    scripts=(switch.sh pxe-probe-watcher.sh pxe-revert-probe.sh tests/run.sh)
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
    env PXE_PASSWORD=testpass bash ./switch.sh plan9 --user alice
refuse "missing --user" "--user NAME is required" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian
refuse "missing password" "password required" \
    env -u PXE_PASSWORD bash ./switch.sh debian --user alice
refuse "bad hostname" "--hostname must be a DNS label" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --user alice --hostname 'Bad_Host!'
refuse "bad --ip" "--ip octet out of range" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --user alice --ip 999.1.1.1
refuse "bad --ip prefix" "--ip prefix must be 8-30" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --user alice --ip 192.0.2.50/99
refuse "--ssh-password-auth no without key" "requires --ssh-key" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --user alice --ssh-password-auth no
refuse "ubuntu --arch i386" "Ubuntu dropped i386" \
    env PXE_PASSWORD=testpass bash ./switch.sh ubuntu --user alice --arch i386
refuse "netbsd --firmware uefi" "BIOS only" \
    env PXE_PASSWORD=testpass bash ./switch.sh netbsd --user alice --firmware uefi
refuse "openbsd without --mac" "needs --mac" \
    env PXE_PASSWORD=testpass bash ./switch.sh openbsd --user alice
    env PXE_PASSWORD=testpass bash ./switch.sh --user alice
    env PXE_PASSWORD=testpass bash ./switch.sh --user alice --mac aa:bb:cc:dd:ee:ff --arch i386
    env PXE_PASSWORD=testpass bash ./switch.sh --user alice --mac aa:bb:cc:dd:ee:ff --firmware uefi
    env PXE_PASSWORD=x bash ./switch.sh debian --user alice --disk ../sda
refuse "bad --disk for netbsd" "--disk for netbsd must be a native disk name" \
    env PXE_PASSWORD=x bash ./switch.sh netbsd --user alice --mac aa:bb:cc:dd:ee:ff --disk sda
refuse "bad --packages" "--packages must be a comma list" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --packages 'htop;rm'
refuse "bad --timezone" "--timezone" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --timezone Nowhere/Nope
refuse "bad --keymap" "--keymap must look like" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --keymap 'GB!'
refuse "bad --locale" "--locale must look like" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --locale english
refuse "bad --domain" "--domain must be a DNS domain" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --domain 'a..b'
refuse "bad --swap" "--swap must be a size" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --swap 3X
refuse "bad --filesystem" "--filesystem must be ext4, xfs or btrfs" \
    env PXE_PASSWORD='x' bash ./switch.sh debian --user alice --filesystem zfs
refuse "netbsd --filesystem xfs" "NetBSD root is FFS only" \
    env PXE_PASSWORD='x' bash ./switch.sh netbsd --user alice --mac aa:bb:cc:dd:ee:ff --filesystem xfs
refuse "openbsd --filesystem btrfs" "OpenBSD root is FFS/UFS only" \
    env PXE_PASSWORD='x' bash ./switch.sh openbsd --user alice --mac aa:bb:cc:dd:ee:ff --filesystem btrfs
    env PXE_PASSWORD='x' bash ./switch.sh --user alice --mac aa:bb:cc:dd:ee:ff --filesystem xfs
    env PXE_PASSWORD='x' bash ./switch.sh alpine --user alice --filesystem xfs
refuse "ubuntu --filesystem xfs" "Ubuntu autoinstall direct layout is ext4 only" \
    env PXE_PASSWORD='x' bash ./switch.sh ubuntu --user alice --filesystem xfs
refuse "rocky --filesystem btrfs" "no btrfs support" \
    env PXE_PASSWORD='x' bash ./switch.sh rocky --user alice --filesystem btrfs
refuse "slackware i386 --firmware uefi" "i386 is BIOS only" \
    env PXE_PASSWORD=testpass bash ./switch.sh slackware --user alice --arch i386 --firmware uefi
refuse "opensuse --arch i386" "amd64 only" \
    env PXE_PASSWORD=testpass bash ./switch.sh opensuse --user alice --arch i386
refuse "debian-kvm --arch i386" "debian-kvm is amd64 only" \
    env PXE_PASSWORD=x bash ./switch.sh debian-kvm --user alice --arch i386
refuse "ubuntu-kvm --arch i386" "Ubuntu dropped i386" \
    env PXE_PASSWORD=x bash ./switch.sh ubuntu-kvm --user alice --arch i386
refuse "ubuntu-lamp --firmware uefi" "cannot force firmware" \
    env PXE_PASSWORD=x bash ./switch.sh ubuntu-lamp --user alice --firmware uefi
refuse "opensuse --release 15.6" "must be 16.1, 16.0 or tumbleweed" \
    env PXE_PASSWORD=testpass bash ./switch.sh opensuse --user alice --release 15.6
refuse "unknown option" "unknown option" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --user alice --frobnicate
# --keep-installing must be a known option: with --user missing it refuses
# for the user, not as an unknown option (and likewise for the password).
refuse "--keep-installing known (missing --user)" "--user NAME is required" \
    env PXE_PASSWORD=testpass bash ./switch.sh debian --install --keep-installing
refuse "--keep-installing known (missing password)" "password required" \
    env -u PXE_PASSWORD bash ./switch.sh debian --user alice --install --keep-installing

echo "== template placeholder audit + README checks"
if python3 - <<'PY'
import pathlib, re, sys
root = pathlib.Path('.')
oses = "netbsd alpine debian ubuntu arch fedora proxmox rocky alma centos openbsd nixos slackware opensuse".split()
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

echo "== debian-kvm template render (packages/groups only in KVM mode)"
# Simulate debian setup render pipeline for preseed.cfg.in: placeholder
# substitution for the package placeholders + __KVM_LINE__ conditional.
kvm_render() { # $1 = KVM_TEMPLATE 0|1
    if [ "$1" = 1 ]; then
        kvm_pkgs=' qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients bridge-utils virtinst cpu-checker'
    else
        kvm_pkgs=
    fi
    sed -e "s|__KVM_PACKAGES_SPACE__|$kvm_pkgs|g" \
        -e "s|__LAMP_PACKAGES_SPACE__||g" \
        -e "s|__EXTRA_PACKAGES_SPACE__| htop|g" \
        -e "s|__ADMIN_USER__|alice|g" \
        debian/templates/preseed.cfg.in \
      | if [ "$1" = 1 ]; then sed 's| *__KVM_LINE__||g'; else sed '/__KVM_LINE__/d'; fi \
      | sed '/__LAMP_LINE__/d' \
      | sed 's/__[A-Z][A-Z0-9_]*__/dummy/g'
}
if kvm_render 1 > "$tmp/preseed-kvm.cfg" \
   && grep -q 'pkgsel/include string openssh-server sudo qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients bridge-utils virtinst cpu-checker htop' "$tmp/preseed-kvm.cfg" \
   && grep -q 'usermod -aG libvirt,kvm alice' "$tmp/preseed-kvm.cfg" \
   && grep -q 'systemctl enable libvirtd' "$tmp/preseed-kvm.cfg" \
   && grep -q 'virsh net-autostart default' "$tmp/preseed-kvm.cfg" \
   && ! grep -q '__KVM' "$tmp/preseed-kvm.cfg"; then
    ok "debian-kvm preseed: KVM packages, groups, libvirtd, net-autostart"
else
    bad "debian-kvm preseed: KVM packages, groups, libvirtd, net-autostart"
fi
if kvm_render 0 > "$tmp/preseed-plain.cfg" \
   && grep -q 'pkgsel/include string openssh-server sudo htop' "$tmp/preseed-plain.cfg" \
   && ! grep -qi 'qemu\|libvirt\|virsh\|kvm\|apache2\|mariadb' "$tmp/preseed-plain.cfg"; then
    ok "plain debian preseed unchanged (no KVM/LAMP packages/groups)"
else
    bad "plain debian preseed unchanged (no KVM/LAMP packages/groups)"
fi
# Wiring: switch maps debian-kvm to debian setup with KVM_TEMPLATE=1,
# revert maps it back, hostname default is debian-kvm in the setup.
if grep -q 'setup_os=debian; kvm_template=1' switch.sh \
   && grep -q 'KVM_TEMPLATE=' switch.sh \
   && grep -q 'setup_os=debian' pxe-revert-probe.sh \
   && grep -q 'HOSTNAME=debian-kvm' debian/setup-server.sh; then
    ok "debian-kvm wiring (switch/revert/setup hostname default)"
else
    bad "debian-kvm wiring (switch/revert/setup hostname default)"
fi

echo "== debian-lamp template render (packages/services only in LAMP mode)"
lamp_render() { # $1 = LAMP_TEMPLATE 0|1
    if [ "$1" = 1 ]; then
        lamp_pkgs=' apache2 mariadb-server php php-mysql libapache2-mod-php'
    else
        lamp_pkgs=
    fi
    sed -e "s|__KVM_PACKAGES_SPACE__||g" \
        -e "s|__LAMP_PACKAGES_SPACE__|$lamp_pkgs|g" \
        -e "s|__EXTRA_PACKAGES_SPACE__| htop|g" \
        -e "s|__ADMIN_USER__|alice|g" \
        debian/templates/preseed.cfg.in \
      | sed '/__KVM_LINE__/d' \
      | if [ "$1" = 1 ]; then sed 's| *__LAMP_LINE__||g'; else sed '/__LAMP_LINE__/d'; fi \
      | sed 's/__[A-Z][A-Z0-9_]*__/dummy/g'
}
if lamp_render 1 > "$tmp/preseed-lamp.cfg" \
   && grep -q 'pkgsel/include string openssh-server sudo apache2 mariadb-server php php-mysql libapache2-mod-php htop' "$tmp/preseed-lamp.cfg" \
   && grep -q 'systemctl enable apache2 mariadb' "$tmp/preseed-lamp.cfg" \
   && ! grep -qi 'qemu\|libvirt' "$tmp/preseed-lamp.cfg" \
   && ! grep -q '__LAMP' "$tmp/preseed-lamp.cfg"; then
    ok "debian-lamp preseed: LAMP packages, apache2+mariadb enabled, --packages appends"
else
    bad "debian-lamp preseed: LAMP packages, apache2+mariadb enabled, --packages appends"
fi
# Wiring: switch maps debian-lamp to debian setup with LAMP_TEMPLATE=1
# (both arches: no i386 refusal, default amd64), revert maps it back,
# hostname default is debian-lamp in the setup.
if grep -q 'setup_os=debian; lamp_template=1' switch.sh \
   && grep -q 'LAMP_TEMPLATE=' switch.sh \
   && grep -q 'debian-lamp' pxe-revert-probe.sh \
   && grep -q 'HOSTNAME=debian-lamp' debian/setup-server.sh \
   && ! grep -q 'debian-lamp is amd64 only' switch.sh; then
    ok "debian-lamp wiring (switch/revert/setup hostname default, i386 allowed)"
else
    bad "debian-lamp wiring (switch/revert/setup hostname default, i386 allowed)"
fi

echo "== ubuntu-kvm/ubuntu-lamp template renders (packages/services only in template mode)"
# Simulate ubuntu setup render pipeline for user-data.in: package YAML
# placeholders + __KVM_LINE__/__LAMP_LINE__/__LATE_COMMANDS_LINE__
# conditionals (no callback URL, extra package htop appended).
ubuntu_render() { # $1 = KVM_TEMPLATE 0|1, $2 = LAMP_TEMPLATE 0|1
    kvm_yaml=; lamp_yaml=
    if [ "$1" = 1 ]; then
        kvm_yaml='    - qemu-system-x86\n    - qemu-utils\n    - libvirt-daemon-system\n    - libvirt-clients\n    - bridge-utils\n    - virtinst\n    - cpu-checker'
    fi
    if [ "$2" = 1 ]; then
        lamp_yaml='    - apache2\n    - mariadb-server\n    - php\n    - php-mysql\n    - libapache2-mod-php'
    fi
    sed -e "s|__KVM_PACKAGES_YAML__|$kvm_yaml|g" \
        -e "s|__LAMP_PACKAGES_YAML__|$lamp_yaml|g" \
        -e "s|__EXTRA_PACKAGES_YAML__|    - htop|g" \
        -e "s|__ADMIN_USER__|alice|g" \
        ubuntu/templates/user-data.in \
      | sed '/__SSH_KEY_LINE__/d; /__STATIC_LINE__/d; /__DOMAIN_LINE__/d; /__DISK_LINE__/d; /__SWAP_LINE__/d; /__PXE_DONE_LINE__/d' \
      | sed 's| *__DHCP_LINE__||g; s| *__EXTRA_PACKAGES_LINE__||g' \
      | if [ "$1" = 1 ]; then sed 's| *__KVM_LINE__||g'; else sed '/__KVM_LINE__/d'; fi \
      | if [ "$2" = 1 ]; then sed 's| *__LAMP_LINE__||g'; else sed '/__LAMP_LINE__/d'; fi \
      | if [ "$1" = 1 ] || [ "$2" = 1 ]; then sed 's| *__LATE_COMMANDS_LINE__||g'; else sed '/__LATE_COMMANDS_LINE__/d'; fi \
      | sed 's/__[A-Z][A-Z0-9_]*__/dummy/g'
}
if ubuntu_render 1 0 > "$tmp/user-data-kvm.yaml" \
   && grep -q '^    - qemu-system-x86$' "$tmp/user-data-kvm.yaml" \
   && grep -q '^    - cpu-checker$' "$tmp/user-data-kvm.yaml" \
   && grep -q '^    - htop$' "$tmp/user-data-kvm.yaml" \
   && grep -q 'usermod -aG libvirt,kvm alice' "$tmp/user-data-kvm.yaml" \
   && grep -q 'systemctl enable libvirtd' "$tmp/user-data-kvm.yaml" \
   && grep -q 'virsh net-autostart default' "$tmp/user-data-kvm.yaml" \
   && ! grep -qi 'apache2\|mariadb' "$tmp/user-data-kvm.yaml" \
   && ! grep -q '__KVM\|__LATE' "$tmp/user-data-kvm.yaml"; then
    ok "ubuntu-kvm user-data: KVM packages, groups, libvirtd, net-autostart, --packages appends"
else
    bad "ubuntu-kvm user-data: KVM packages, groups, libvirtd, net-autostart, --packages appends"
fi
if ubuntu_render 0 1 > "$tmp/user-data-lamp.yaml" \
   && grep -q '^    - apache2$' "$tmp/user-data-lamp.yaml" \
   && grep -q '^    - libapache2-mod-php$' "$tmp/user-data-lamp.yaml" \
   && grep -q '^    - htop$' "$tmp/user-data-lamp.yaml" \
   && grep -q 'systemctl enable apache2 mariadb' "$tmp/user-data-lamp.yaml" \
   && ! grep -qi 'qemu\|libvirt' "$tmp/user-data-lamp.yaml" \
   && ! grep -q '__LAMP\|__LATE' "$tmp/user-data-lamp.yaml"; then
    ok "ubuntu-lamp user-data: LAMP packages, apache2+mariadb enabled, --packages appends"
else
    bad "ubuntu-lamp user-data: LAMP packages, apache2+mariadb enabled, --packages appends"
fi
if ubuntu_render 0 0 > "$tmp/user-data-plain.yaml" \
   && grep -q '^    - openssh-server$' "$tmp/user-data-plain.yaml" \
   && ! grep -q 'late-commands' "$tmp/user-data-plain.yaml" \
   && ! grep -qi 'qemu\|libvirt\|virsh\|apache2\|mariadb' "$tmp/user-data-plain.yaml"; then
    ok "plain ubuntu user-data unchanged (no KVM/LAMP packages, no late-commands)"
else
    bad "plain ubuntu user-data unchanged (no KVM/LAMP packages, no late-commands)"
fi
# Wiring: switch maps ubuntu-kvm/ubuntu-lamp to ubuntu setup with the
# template flags, revert maps them back, hostname defaults in setup.
if grep -q 'setup_os=ubuntu; kvm_template=1' switch.sh \
   && grep -q 'setup_os=ubuntu; lamp_template=1' switch.sh \
   && grep -q 'ubuntu-kvm|ubuntu-lamp) setup_os=ubuntu' pxe-revert-probe.sh \
   && grep -q 'HOSTNAME=ubuntu-kvm' ubuntu/setup-server.sh \
   && grep -q 'HOSTNAME=ubuntu-lamp' ubuntu/setup-server.sh; then
    ok "ubuntu-kvm/ubuntu-lamp wiring (switch/revert/setup hostname defaults)"
else
    bad "ubuntu-kvm/ubuntu-lamp wiring (switch/revert/setup hostname defaults)"
fi

echo "== install-complete callback: watcher + revert simulation"
# Contract: watcher reads PXE_DONE_LOG / PXE_STATUS_LOGS, PXE_TOKEN_FILE
# and runs PXE_REVERT_SCRIPT on a /pxe-done/<token> log line; the revert
# reads PXE_STATE_FILE (saved switch parameters), re-runs the OS setup
# under KIT_DIR in probe mode, removes token/state, and disarms the
# watcher via PXE_SYSTEMCTL. Everything is faked under $sim: no sudo, no
# network, no real systemctl, no real setup.
if [ -f pxe-probe-watcher.sh ] && [ -f pxe-revert-probe.sh ]; then
    sim=$(mktemp -d)
    mkdir -p "$sim/etc-pxe-os-switch" "$sim/kit/debian"
    sim_token=0123456789abcdef0123456789abcdef
    sim_wrong=ffffffffffffffffffffffffffffffff
    sim_state="$sim/etc-pxe-os-switch/state"
    sim_token_file="$sim/etc-pxe-os-switch/token"
    sim_log="$sim/pxe-done.log"
    : > "$sim_log"
    : > "$sim/systemctl.log"
    # Saved parameters as switch.sh would write them: the setup env, plus
    # the OS; ALLOW_INSTALL=1 because the install was armed.
    write_sim_state() {
        cat > "$sim_state" <<'EOF'
OS=debian
PXE_OS=debian
TARGET_OS=debian
OS_NAME=debian
ARCH=amd64
ALLOW_INSTALL=1
KEEP_INSTALLING=0
RELEASE=13
TARGET_MAC=aa:bb:cc:dd:ee:ff
HOSTNAME=probehost
PXE_IP=192.0.2.1
PXE_INTERFACE=eth0
GATEWAY_IP=192.0.2.254
DNS_IP=192.0.2.254
PXE_PREFIXLEN=24
PXE_NETMASK=255.255.255.0
PXE_SUBNET=192.0.2.0/24
TARGET_DISK=
ADMIN_USER=alice
PASSWORD_HASH_SHA512='$6$rounds=5000$fakesalt$fakehashvalue'
PASSWORD_HASH_BCRYPT='$2b$12$fakebcryptvalue'
FIRMWARE=auto
SSH_PUBKEY=
SSH_PASSWORD_AUTH=yes
TARGET_IP_STATIC=
TARGET_PREFIXLEN=
TARGET_NETMASK=
EXTRA_PACKAGES=
TIMEZONE=Europe/London
KEYMAP=gb
LOCALE=en_GB.UTF-8
DOMAIN=lan
SWAP_SIZE=
FILESYSTEM=ext4
EOF
        printf 'KIT_DIR=%s\n' "$sim/kit" >> "$sim_state"
        chmod 600 "$sim_state"
        printf '%s\n' "$sim_token" > "$sim_token_file"
        chmod 600 "$sim_token_file"
    }
    write_sim_state
    printf '#!/usr/bin/env bash\ntouch %s\n' "'$sim/reverted'" \
        > "$sim/revert-stub.sh"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %s\n' \
        "'$sim/systemctl.log'" > "$sim/systemctl-stub.sh"
    chmod +x "$sim/revert-stub.sh" "$sim/systemctl-stub.sh"

    # Watcher: wrong token is ignored (still running, no revert), the
    # correct token triggers the revert stub. Both log files point at
    # the same fake log, and lines are nginx-access-log shaped.
    PXE_DONE_LOG="$sim_log" PXE_STATUS_LOGS="$sim_log" \
    PXE_TOKEN_FILE="$sim_token_file" PXE_STATE_FILE="$sim_state" \
    PXE_REVERT_SCRIPT="$sim/revert-stub.sh" \
    PXE_SYSTEMCTL="$sim/systemctl-stub.sh" \
    KIT_DIR="$sim/kit" PXE_KIT_DIR="$sim/kit" \
        setsid timeout 15 bash ./pxe-probe-watcher.sh \
        > "$sim/watcher.log" 2>&1 &
    watcher_pid=$!
    sleep 1 # let the watcher attach to the log before appending
    printf '192.0.2.10 - - [30/Dec/2026:22:00:00 +0000] "GET /pxe-done/%s HTTP/1.1" 200 0 "-" "curl"\n' \
        "$sim_wrong" >> "$sim_log"
    printf '/pxe-done/%s\n' "$sim_wrong" >> "$sim_log"
    sleep 1
    if [ ! -e "$sim/reverted" ] && kill -0 "$watcher_pid" 2>/dev/null; then
        ok "watcher ignores wrong token (still running, no revert)"
    else
        bad "watcher ignores wrong token (still running, no revert)"
        cat "$sim/watcher.log"
    fi
    # Re-append while polling: covers a watcher that attached late.
    n=0
    while [ ! -e "$sim/reverted" ] && [ "$n" -lt 50 ]; do
        printf '192.0.2.10 - - [30/Dec/2026:22:00:01 +0000] "GET /pxe-done/%s HTTP/1.1" 200 0 "-" "curl"\n' \
            "$sim_token" >> "$sim_log"
        printf '/pxe-done/%s\n' "$sim_token" >> "$sim_log"
        sleep 0.2
        n=$((n+1))
    done
    if [ -e "$sim/reverted" ]; then
        ok "watcher triggers revert on correct token"
    else
        bad "watcher triggers revert on correct token"
        cat "$sim/watcher.log"
    fi
    kill -- -"$watcher_pid" 2>/dev/null || kill "$watcher_pid" 2>/dev/null || true
    wait "$watcher_pid" 2>/dev/null || true

    # Revert: stub setup under KIT_DIR records the env it was run with.
    cat > "$sim/kit/debian/setup-server.sh" <<EOF
#!/usr/bin/env bash
env > "$sim/setup-env"
printf '%s\n' "\$@" > "$sim/setup-args"
EOF
    chmod +x "$sim/kit/debian/setup-server.sh"
    write_sim_state # fresh token/state, whatever the watcher consumed
    : > "$sim/systemctl.log"
    if PXE_STATE_FILE="$sim_state" PXE_TOKEN_FILE="$sim_token_file" \
       PXE_SYSTEMCTL="$sim/systemctl-stub.sh" \
       PXE_DONE_LOG="$sim_log" PXE_STATUS_LOGS="$sim_log" \
       PXE_REVERT_SCRIPT="$sim/revert-stub.sh" \
       KIT_DIR="$sim/kit" PXE_KIT_DIR="$sim/kit" \
           timeout 15 bash ./pxe-revert-probe.sh \
           > "$sim/revert.log" 2>&1; then
        ok "revert script exits 0"
    else
        bad "revert script exits 0"; cat "$sim/revert.log"
    fi
    if [ -f "$sim/setup-env" ] && grep -qx 'ALLOW_INSTALL=0' "$sim/setup-env"; then
        ok "revert re-runs setup in probe mode (ALLOW_INSTALL=0)"
    else
        bad "revert re-runs setup in probe mode (ALLOW_INSTALL=0)"
        cat "$sim/revert.log"
    fi
    if [ -f "$sim/setup-env" ] \
       && grep -qx 'ADMIN_USER=alice' "$sim/setup-env" \
       && grep -qx 'ARCH=amd64' "$sim/setup-env" \
       && grep -q '^PASSWORD_HASH_SHA512=.*fakehashvalue' "$sim/setup-env"; then
        ok "revert passes saved parameters (user/arch/hash) to setup"
    else
        bad "revert passes saved parameters (user/arch/hash) to setup"
    fi
    if [ ! -e "$sim_token_file" ] && [ ! -e "$sim_state" ]; then
        ok "revert removes token and state files"
    else
        bad "revert removes token and state files"
    fi
    if grep -q 'pxe-probe-watcher' "$sim/systemctl.log"; then
        ok "revert disarms watcher via systemctl"
    else
        bad "revert disarms watcher via systemctl"
    fi
    rm -rf "$sim"
else
    bad "pxe-probe-watcher.sh and pxe-revert-probe.sh present"
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]

