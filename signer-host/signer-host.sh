#!/usr/bin/env bash
# Signer host with several independent signer instances.
#
# An instance is one signing setup: its own YubiHSM, its own system user, its own GitHub runner
# bound to one repository, and its own root certificate. Instances share only the host:
#
#   instance "aptitude-trust-lists"                instance "siros-trust-lists"
#     user    sg-aptitude-trust-lists                user    sg-siros-trust-lists
#     HSM     serial 0034332292                      HSM     serial <other>
#     runner  APTITUDE-Consortium/aptitude-trust-…   runner  sirosfoundation/trust-lists
#
# The user of an instance is the only account in the group that owns the USB device of that HSM
# (a udev rule per serial number), so one instance cannot open the HSM of another. The runner runs
# as that user and never as root. The PKCS#11 module talks to the HSM directly over USB.
#
# Usage:
#   signer-host.sh list-hsm
#   sudo signer-host.sh packages
#   sudo signer-host.sh add <name> --hsm-serial <serial> --repo <owner/repo> [--labels a,b] [--runner-token <token>]
#   signer-host.sh status [<name>]
#   sudo signer-host.sh remove <name> [--purge]
#   signer-host.sh assignments
#   sudo signer-host.sh unassign <serial> --confirm-hsm-wiped
#
# HSM assignments: every HSM belongs to exactly one instance, recorded in assignments.conf next to this
# script (committed, reviewed) and in /etc/signers/assignments.conf on the host. A conflicting
# assignment is an error; nothing here reassigns an HSM on its own. A reassignment is a change of
# assignments.conf in a pull request, after the HSM was wiped (see README.md).
#
# --dry-run (anywhere on the line) prints the steps and changes nothing.
set -euo pipefail

STATE_DIR=/etc/signers
HOME_DIR=/srv/signers
UDEV_DIR=/etc/udev/rules.d
VENDOR=1050; PRODUCT=0030          # YubiHSM 2
DRY=0
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ASSIGN_REPO="$SCRIPT_DIR/assignments.conf"     # committed with the script: serial|instance|repository|date|note
ASSIGN_HOST="$STATE_DIR/assignments.conf"      # the same on the host, written by add

die() { echo "error: $*" >&2; exit 1; }
say() { echo "== $*"; }
run() { if [[ $DRY -eq 1 ]]; then echo "   [dry-run] $*"; else "$@"; fi; }
need_root() { [[ $DRY -eq 1 || $EUID -eq 0 ]] || die "run as root (sudo)"; }
# assignment_of <serial>: the instance that owns the HSM according to either file ("" when unassigned)
assignment_of() {
  local f owner=""
  for f in "$ASSIGN_REPO" "$ASSIGN_HOST"; do
    [[ -f $f ]] || continue
    owner=$(awk -F'|' -v s="$1" '$0 !~ /^#/ && $1==s {print $2; exit}' "$f")
    [[ -z $owner ]] || { echo "$owner"; return 0; }
  done
}
# serial_of <instance>: the HSM that the manifests assign to the instance ("" when none)
serial_of() {
  local f serial=""
  for f in "$ASSIGN_REPO" "$ASSIGN_HOST"; do
    [[ -f $f ]] || continue
    serial=$(awk -F'|' -v n="$1" '$0 !~ /^#/ && $2==n {print $1; exit}' "$f")
    [[ -z $serial ]] || { echo "$serial"; return 0; }
  done
}

valid_name() { [[ "$1" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "instance name must match ^[a-z][a-z0-9-]{1,30}\$ (got '$1')"; }

# ── attached YubiHSMs: "serial bus/dev" per line (needs no privileges) ────────────────────────────
attached_hsms() {
  local d
  for d in /sys/bus/usb/devices/*; do
    [[ -f $d/idVendor && -f $d/idProduct ]] || continue
    [[ "$(<"$d/idVendor"):$(<"$d/idProduct")" == "$VENDOR:$PRODUCT" ]] || continue
    printf '%s %s/%s\n' "$(cat "$d/serial" 2>/dev/null || echo unknown)" "$(<"$d/busnum")" "$(<"$d/devnum")"
  done
}

hsm_attached() { # hsm_attached <serial>; reads the list into a variable first so grep -q cannot raise SIGPIPE
  local list; list=$(attached_hsms)
  grep -q "^$1 " <<<"$list"
}

cmd_list_hsm() {
  local n=0 serial loc owner
  while read -r serial loc; do
    n=$((n+1))
    owner=""
    if [[ -d $STATE_DIR ]]; then
      owner=$(grep -l "^SERIAL=${serial}\$" "$STATE_DIR"/*/instance.env 2>/dev/null | head -1 | xargs -r dirname | xargs -r basename || true)
    fi
    printf 'YubiHSM serial %s (usb %s)  instance: %s\n' "$serial" "$loc" "${owner:-none}"
  done < <(attached_hsms)
  [[ $n -gt 0 ]] || echo "no YubiHSM attached"
}

cmd_packages() {
  need_root
  say "packages"
  export DEBIAN_FRONTEND=noninteractive
  run apt-get update -q
  # yubihsm-pkcs11 talks to the device directly over USB (connector URL yhusb://), so the
  # yubihsm-connector daemon is not needed; libyubihsm-usb2 is the USB backend, a separate package
  # that yubihsm-shell does not pull in. opensc provides pkcs11-tool for the workflows.
  run apt-get install -y -q yubihsm-shell yubihsm-pkcs11 libyubihsm-usb2 libyubihsm-http2 opensc openssl curl jq git file ca-certificates util-linux
  local mod
  mod=$(ls /usr/lib/*/pkcs11/yubihsm_pkcs11.so 2>/dev/null | head -1 || true)
  echo "   PKCS#11 module: ${mod:-NOT FOUND}"
}

instance_get() { # instance_get <name> <KEY>
  sed -n "s/^$2=//p" "$STATE_DIR/$1/instance.env" 2>/dev/null | head -1
}

cmd_add() {
  need_root
  local name="${1:-}"; shift || true
  valid_name "$name"
  local serial="" repo="" labels="" token=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --hsm-serial) serial="$2"; shift 2 ;;
      --repo) repo="$2"; shift 2 ;;
      --labels) labels="$2"; shift 2 ;;
      --runner-token) token="$2"; shift 2 ;;
      *) die "unknown argument $1" ;;
    esac
  done
  [[ -n $serial ]] || die "--hsm-serial is required (see: signer-host.sh list-hsm)"
  [[ "$serial" =~ ^[0-9]{10}$ ]] || die "serial must be the 10 digits that list-hsm prints"
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo must be owner/repo"

  # an HSM belongs to one instance, as recorded in assignments.conf; nothing here overrides it
  local owner assigned
  owner=$(assignment_of "$serial")
  if [[ -n $owner && $owner != "$name" ]]; then
    die "HSM $serial is assigned to instance '$owner' (assignments.conf); it is not given to '$name'. A reassignment is a reviewed change of assignments.conf after the HSM was wiped."
  fi
  assigned=$(serial_of "$name")
  if [[ -n $assigned && $assigned != "$serial" ]]; then
    die "instance '$name' is assigned HSM $assigned (assignments.conf), not $serial"
  fi
  local other
  for other in "$STATE_DIR"/*/instance.env; do
    [[ -f $other ]] || continue
    if [[ "$(basename "$(dirname "$other")")" != "$name" ]] && grep -q "^SERIAL=${serial}\$" "$other"; then
      die "HSM $serial already belongs to instance $(basename "$(dirname "$other")")"
    fi
  done
  hsm_attached "$serial" || echo "warning: HSM $serial is not attached now; the instance is prepared and works once it is"

  local user="sg-${name}" group="hsm-${name}" ihome="${HOME_DIR}/${name}" etc="${STATE_DIR}/${name}"
  local rdir="${ihome}/runner" url="https://github.com/${repo}"
  local all_labels="signer,${name}${labels:+,$labels}"

  say "user and group"
  getent group "$group" >/dev/null || run groupadd --system "$group"
  id "$user" >/dev/null 2>&1 || run useradd --system --home-dir "$ihome" --create-home --shell /usr/sbin/nologin --gid "$group" "$user"
  run chmod 0750 "$ihome"

  say "instance state in $etc"
  run install -d -m 0755 "$etc"
  if [[ $DRY -eq 0 ]]; then
    printf 'NAME=%s\nSERIAL=%s\nREPO=%s\nUSER=%s\nGROUP=%s\n' "$name" "$serial" "$repo" "$user" "$group" > "$etc/instance.env"
    printf 'connector = yhusb://serial=%s\n' "$serial" > "$etc/yubihsm_pkcs11.conf"
    chmod 0644 "$etc/instance.env" "$etc/yubihsm_pkcs11.conf"
  else
    echo "   [dry-run] write $etc/instance.env and $etc/yubihsm_pkcs11.conf (connector = yhusb://serial=$serial)"
  fi

  say "udev rule: the USB device of HSM $serial belongs to group $group"
  if [[ $DRY -eq 0 ]]; then
    cat > "$UDEV_DIR/99-signer-${name}.rules" <<RULE
# Signer instance ${name}: only members of ${group} may open YubiHSM ${serial}.
SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="${VENDOR}", ATTR{idProduct}=="${PRODUCT}", ATTR{serial}=="${serial}", GROUP="${group}", MODE="0660"
RULE
    udevadm control --reload
    udevadm trigger --subsystem-match=usb --attr-match=idVendor=${VENDOR} --action=add
  else
    echo "   [dry-run] write $UDEV_DIR/99-signer-${name}.rules and reload udev"
  fi
  run usermod -aG "$group" "$user"

  say "actions runner for $repo"
  if [[ ! -x "$rdir/run.sh" ]]; then
    local arch rarch ver tgz sum
    arch=$(uname -m); case "$arch" in x86_64) rarch=x64 ;; aarch64) rarch=arm64 ;; *) die "unsupported architecture $arch" ;; esac
    ver=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')
    tgz="actions-runner-linux-${rarch}-${ver}.tar.gz"
    run runuser -u "$user" -- mkdir -p "$rdir"
    run runuser -u "$user" -- curl -fsSL -o "$rdir/$tgz" "https://github.com/actions/runner/releases/download/v${ver}/${tgz}"
    if [[ $DRY -eq 0 ]]; then
      sum=$(curl -fsSL "https://github.com/actions/runner/releases/download/v${ver}/${tgz}.sha256" 2>/dev/null || true)
      [[ -z $sum ]] || echo "${sum%% *}  $rdir/$tgz" | sha256sum -c -
    fi
    run runuser -u "$user" -- tar -xzf "$rdir/$tgz" -C "$rdir"
    run rm -f "$rdir/$tgz"
    run "$rdir/bin/installdependencies.sh"
  fi
  local module
  module=$(ls /usr/lib/*/pkcs11/yubihsm_pkcs11.so 2>/dev/null | head -1 || true)
  if [[ $DRY -eq 0 ]]; then
    # every job of this instance sees its own HSM and nobody else's
    # the HSM runs with force-audit; jobs append the entries they read from its log here
    install -d -m 0750 -o "$user" -g "$group" "$ihome/audit"
    printf 'YUBIHSM_PKCS11_CONF=%s/yubihsm_pkcs11.conf\nSIGNER_INSTANCE=%s\nYUBIHSM_AUDIT_DIR=%s/audit\n' "$etc" "$name" "$ihome" > "$rdir/.env"
    chown "$user:$group" "$rdir/.env"
  fi
  if [[ ! -f "$rdir/.runner" ]]; then
    if [[ -z $token ]]; then
      echo "   no --runner-token: the instance is prepared and not registered."
      echo "   one-hour token: gh api -X POST repos/${repo}/actions/runners/registration-token --jq .token"
    else
      run runuser -u "$user" -- "$rdir/config.sh" --unattended --replace --url "$url" --token "$token" \
        --labels "$all_labels" --name "$(hostname -s)-${name}" --work _work
      ( cd "$rdir" && run ./svc.sh install "$user" && run ./svc.sh start )
      # Hardening drop-in for the runner service.
      local unit
      unit=$(ls /etc/systemd/system/actions.runner.*."$(hostname -s)-${name}".service 2>/dev/null | head -1 || true)
      if [[ -n $unit && $DRY -eq 0 ]]; then
        install -d "$unit.d"
        cat > "$unit.d/10-hardening.conf" <<DROP
[Service]
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=full
ReadWritePaths=${ihome}
SupplementaryGroups=${group}
DROP
        systemctl daemon-reload && systemctl restart "$(basename "$unit")"
      fi
    fi
  else
    echo "   already registered as $(jq -r .agentName "$rdir/.runner")"
  fi

  say "HSM assignment"
  if [[ $DRY -eq 0 ]]; then
    install -d -m 0755 "$STATE_DIR"
    if ! grep -q "^${serial}|${name}|" "$ASSIGN_HOST" 2>/dev/null; then
      printf '%s|%s|%s|%s|%s\n' "$serial" "$name" "$repo" "$(date -u +%F)" "recorded by signer-host.sh add" >> "$ASSIGN_HOST"
    fi
    chmod 0644 "$ASSIGN_HOST"
  fi
  echo "   HSM $serial belongs to instance $name"
  [[ -n $owner ]] || echo "   note: add the line '$serial|$name|$repo|$(date -u +%F)|<note>' to assignments.conf in the repository"

  say "summary for instance $name"
  echo "   runner user : $user (not root), group $group"
  echo "   HSM         : $serial via yhusb://serial=$serial"
  echo "   PKCS#11     : ${module:-NOT FOUND} with YUBIHSM_PKCS11_CONF=$etc/yubihsm_pkcs11.conf"
  echo "   labels      : $all_labels"
  echo "   next        : key ceremony on this HSM (signer-host.md), then the repository secrets, then the workflow"
}

cmd_status() {
  local names=() name n
  if [[ -n "${1:-}" ]]; then names=("$1"); else
    for n in "$STATE_DIR"/*/instance.env; do [[ -f $n ]] && names+=("$(basename "$(dirname "$n")")"); done
  fi
  [[ ${#names[@]} -gt 0 ]] || { echo "no instances"; return 0; }
  for name in "${names[@]}"; do
    local serial repo user
    serial=$(instance_get "$name" SERIAL); repo=$(instance_get "$name" REPO); user=$(instance_get "$name" USER)
    printf '%s\n  repo    : %s\n  user    : %s\n  HSM     : %s (%s)\n' "$name" "$repo" "$user" "$serial" \
      "$(hsm_attached "$serial" && echo attached || echo NOT attached)"
    if [[ -f ${HOME_DIR}/${name}/runner/.runner ]]; then
      printf '  runner  : %s, service %s\n' "$(jq -r .agentName "${HOME_DIR}/${name}/runner/.runner")" \
        "$(systemctl is-active "actions.runner.*.$(hostname -s)-${name}.service" 2>/dev/null | head -1 || echo unknown)"
    else
      echo "  runner  : not registered"
    fi
    printf '  USB node: %s\n' "$(for l in $(attached_hsms | awk -v s="$serial" '$1==s{print $2}'); do ls -l "/dev/bus/usb/$(printf %03d "${l%/*}")/$(printf %03d "${l#*/}")" 2>/dev/null | awk '{print $1,$3,$4}'; done)"
  done
}

cmd_assignments() {
  local f
  for f in "$ASSIGN_REPO" "$ASSIGN_HOST"; do
    [[ -f $f ]] || continue
    echo "# $f"
    grep -v '^$' "$f"
  done
  [[ -f $ASSIGN_REPO || -f $ASSIGN_HOST ]] || echo "no assignments"
}

cmd_unassign() {
  need_root
  local serial="${1:-}"; shift || true
  [[ "$serial" =~ ^[0-9]{10}$ ]] || die "usage: unassign <serial> --confirm-hsm-wiped"
  [[ "${1:-}" == "--confirm-hsm-wiped" ]] || die "an assignment ends only after the keys and the root certificate on the HSM were destroyed; pass --confirm-hsm-wiped to confirm that, and change assignments.conf in a pull request"
  local owner; owner=$(assignment_of "$serial")
  [[ -n $owner ]] || die "HSM $serial has no assignment"
  [[ ! -f "$STATE_DIR/$owner/instance.env" ]] || die "instance $owner still exists; remove it first (remove $owner)"
  run sed -i "/^${serial}|/d" "$ASSIGN_HOST"
  echo "removed from $ASSIGN_HOST; remove the line from $ASSIGN_REPO in a pull request"
}

cmd_remove() {
  need_root
  local name="${1:-}"; shift || true; valid_name "$name"
  local purge=0; [[ "${1:-}" == "--purge" ]] && purge=1
  local user group
  user=$(instance_get "$name" USER); group=$(instance_get "$name" GROUP)
  [[ -n $user ]] || die "no instance $name"
  say "remove instance $name"
  local rdir="${HOME_DIR}/${name}/runner"
  if [[ -f "$rdir/.runner" ]]; then
    ( cd "$rdir" && run ./svc.sh stop || true; run ./svc.sh uninstall || true )
    echo "   unregister the runner in GitHub (Settings, Actions, Runners) or with: config.sh remove --token <remove-token>"
  fi
  run rm -f "$UDEV_DIR/99-signer-${name}.rules"
  [[ $DRY -eq 1 ]] || { udevadm control --reload; udevadm trigger --subsystem-match=usb --action=add; }
  run rm -rf "${STATE_DIR:?}/${name}"
  if [[ $purge -eq 1 ]]; then
    run userdel "$user" || true
    run groupdel "$group" || true
    run rm -rf "${HOME_DIR:?}/${name}"
  else
    echo "   user $user and ${HOME_DIR}/${name} are kept; use --purge to delete them"
  fi
}

args=(); for a in "$@"; do [[ "$a" == "--dry-run" ]] && DRY=1 || args+=("$a"); done
set -- "${args[@]}"
case "${1:-help}" in
  list-hsm) cmd_list_hsm ;;
  packages) cmd_packages ;;
  add) shift; cmd_add "$@" ;;
  status) shift; cmd_status "$@" ;;
  remove) shift; cmd_remove "$@" ;;
  assignments) cmd_assignments ;;
  unassign) shift; cmd_unassign "$@" ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed 's/^# \{0,1\}//' | head -48; exit 2 ;;
esac
