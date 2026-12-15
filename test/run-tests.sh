#!/usr/bin/env bash
# (env: on macOS, /bin/bash is 3.2, which exits early when PS4 contains a command substitution)
# run-tests.sh — Test vmtree on one OS/tool combination, in a throwaway nested VM
# Usage:
#   SERVER=myserver test/run-tests.sh                             # run all (Fedora, Incus)
#   SERVER=myserver OS=26 TECH=lxd test/run-tests.sh              # Ubuntu 26.04, LXD
#   SERVER=myserver test/run-tests.sh test_create_vm test_vm_ping # named tests
#
# SERVER is an ssh destination for a machine that runs Incus (with "sudo incus" working).
# The test VM is created on it, and reached through it (ProxyJump).
# The test VM is reused by named-test runs; never auto-deleted.

set -exuo pipefail

# Fancy logs
export PS4=$'+\t$(date -Iseconds) L$LINENO:\t '

cd "$(dirname "$0")/.."
# -- config --
SERVER="${SERVER:?requires \$SERVER, the ssh destination of the Incus machine hosting the test VM}"
OS="${OS:-fedora}"  # fedora | 24 | 26 (the last two are Ubuntu)
TECH="${TECH:-incus}"
VM="${VM:-}"  # non-empty: create VMs (1GB) instead of containers
TESTVM="${TESTVM:-vmtreetest}"  # one word: a vmtree on $SERVER itself deletes hyphenated instances nightly
MEM="${MEM:-4GiB}"  # VM=1 needs 8GiB+ (3 VMs ~2.5GB)
SSH_KEY="${SSH_KEY:-./test/id_ed25519}"
FORWARD_PORT="${FORWARD_PORT:-8080}"
# Nothing resolves this: ssh only passes it to the ProxyCommand, and curl gets --resolve
DOMAIN="vmtree.test"
case "$OS" in
  fedora) IMAGE="${IMAGE:-images:fedora/45/cloud}";       GUEST=ubuntu2604; HTTPS=no ;;
  24)     IMAGE="${IMAGE:-images:ubuntu/noble/cloud}";    GUEST=ubuntu2404 ;;
  26)     IMAGE="${IMAGE:-images:ubuntu/resolute/cloud}"; GUEST=ubuntu2604 ;;
esac
HTTPS="${HTTPS:-yes}"  # "no": install without Caddy, skip its tests
case "$TECH" in
  incus) TOOL=incus ;;
  lxd)   TOOL=lxc ;;
esac
VM_SUFFIX="${VM:+-${GUEST}-vm${VM}}"  # appended to ssh_lxd hostnames for VM mode

# -- helpers --
# The test VM's address on the server's Incus bridge (cached in $IP once known).
# Once vmtree is installed, the test VM has a bridge address of its own too: skip that.
IP=""
get_ip() {
  [[ -n "$IP" ]] && { echo "$IP"; return; }
  # shellcheck disable=SC2029
  ssh "$SERVER" "sudo incus list '^${TESTVM}\$' -c 4 -f csv" </dev/null | tr -d '"' | grep -v br0 | cut -d" " -f1
}
# curl on the test VM, since only the server can reach the test VM directly
curl_host() { ssh_host "curl --resolve '*:443:127.0.0.1' $*"; }

SSH_OPTS=(
  -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no
  -o ConnectTimeout=10 -o LogLevel=ERROR -o IdentitiesOnly=yes
  -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -i "$SSH_KEY"
  -J "$SERVER"
)

ssh_host() {
  local ip; ip=$(get_ip)
  local rc=0
  timeout 600 ssh "${SSH_OPTS[@]}" "root@$ip" "$@" || rc=$?
  if [[ $rc -eq 255 || $rc -eq 124 ]]; then
    sleep 2
    timeout 600 ssh "${SSH_OPTS[@]}" "root@$ip" "$@"
  else
    return $rc
  fi
}

ssh_lxd() {
  local sc=(ssh
    -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no
    -o ConnectTimeout=300 -o LogLevel=ERROR
    -o ServerAliveInterval=5 -o ServerAliveCountMax=2
    -o "ProxyCommand=ssh ${SSH_OPTS[*]} vmtree@$(get_ip) %h"
    -i "$SSH_KEY")
  # NORETRY=1: single attempt (the probe+real double-run breaks "ssh -f" tunnels)
  [[ -n "${NORETRY:-}" ]] && { timeout 300 "${sc[@]}" "$@"; return $?; }
  local a=0 rc
  while (( a < 4 )); do
    # Quiet probe; retry only on ssh errors (255) and timeouts (124).
    # (rc must be captured via "||": $? after a failed "if" without else is 0.)
    rc=0
    timeout 300 "${sc[@]}" "$@" >/dev/null 2>&1 || rc=$?
    (( rc == 0 )) && { timeout 360 "${sc[@]}" "$@"; return $?; }
    [[ $rc -ne 255 && $rc -ne 124 ]] && return $rc
    ((++a))  # not a++: that evaluates to 0 on the first pass and trips set -e
    sleep $((2 ** a))
  done
  timeout 360 "${sc[@]}" "$@"
}

# Poll until "$@" succeeds, failing after $1 seconds. Used for the every-minute
# cron jobs: running them by hand races with the real cron.
wait_for() {
  local t=$1 i; shift
  for ((i = 0; i < t; i += 5)); do
    "$@" && return 0
    sleep 5
  done
  return 1
}

# -- setup --
setup() {
  # (re)create the test VM, for a clean slate
  echo "Launching $TESTVM ($IMAGE) on $SERVER ..."
  # shellcheck disable=SC2029
  ssh "$SERVER" "sudo incus delete -f $TESTVM 2>/dev/null; sudo incus launch $IMAGE $TESTVM --vm -c limits.cpu=2 -c limits.memory=$MEM -d root,size=30GiB" <<EOF
config:
  cloud-init.user-data: |
    #cloud-config
    disable_root: false
    packages:
      - openssh-server
      - rsync
    users:
      - name: root
        ssh_authorized_keys:
          - $(<"${SSH_KEY}.pub")
    runcmd:
      - systemctl enable --now sshd || systemctl enable --now ssh
EOF

  # wait for an address, then for SSH
  echo -n "Waiting for $TESTVM"
  local w=0
  until IP=$(get_ip) && [[ -n "$IP" ]] && ssh "${SSH_OPTS[@]}" "root@$IP" uptime >/dev/null 2>&1; do
    echo -n .; sleep 5; w=$((w+5))
    (( w > 300 )) && { echo " TIMEOUT"; return 1; }
  done
  echo " ready at $IP (${w}s)"
  ssh_host "cloud-init status --wait" || true

  # The Incus images are minimal; a real Fedora Server runs firewalld, and install.sh must cope with it
  if [[ "$OS" == "fedora" ]]; then
    ssh_host "dnf install -y firewalld && systemctl enable --now firewalld"
  fi

  # install container tool (on Fedora, install.sh does it)
  case "$OS-$TECH" in
    fedora-*) ;;
    # install.sh installs LXD as a snap, but the Incus Ubuntu images come without snapd
    *-lxd) ssh_host "until apt-get update -qq; do sleep 1; done; until apt-get install -y snapd; do sleep 1; done" ;;
    *-incus) echo "Installing Incus..."
           ssh_host "until apt-get update -qq; do sleep 1; done; until apt-get install -y incus; do sleep 1; done" ;;
  #  lxd)   echo "Removing incus (if present) so install.sh uses LXD..."
  #         ssh_host "apt-get remove -y incus 2>/dev/null || true" ;;
  esac

  # copy test key for install.sh (must happen before rsync)
  cp "${SSH_KEY}.pub" keys/my

  # rsync code to droplet
  echo "Rsyncing vmtree..."
  rsync -a -e "ssh ${SSH_OPTS[*]}" \
    --exclude '.git' --exclude '.env' --exclude 'disks' --exclude 'log' --exclude 'id_*' \
    ./ "root@${IP}:/vmtree/"

  # .env (on Ubuntu, with ZFS on a loop device)
  echo "Setting up .env..."
  if [[ "$OS" == "fedora" ]]; then
    ssh_host "printf 'DOMAIN=%s\nHTTPS=no\n' '$DOMAIN' >/vmtree/.env"
  else
    ssh_host "DOMAIN=$DOMAIN HTTPS=$HTTPS FORWARD_PORT=$FORWARD_PORT bash -s" <<'SETENV'
set -e; cd /vmtree
dd if=/dev/zero of=/vmtree/zfs-disk.img bs=1M count=0 seek=20480
LOOP=$(losetup -f)
losetup $LOOP /vmtree/zfs-disk.img
cat > .env <<EOF
DOMAIN=${DOMAIN}
HTTPS=${HTTPS}
ACME_DNS=selfsigned
AUTHUSER=testuser
AUTHPASS=testpass
ZFS_DISK=${LOOP}
SNAPSHOT_EXPIRY=7d
FORWARD_PORT=${FORWARD_PORT}
EOF
SETENV
  fi

  # run install.sh
  echo "Running install.sh..."
  ssh_host "cd /vmtree && /vmtree/install.sh"

  # wait for caddy
  [[ "$HTTPS" == "no" ]] && return 0
  echo -n "Waiting for Caddy on https://placeholder-httpnoauth.${DOMAIN}"
  w=0
  until curl_host -sk -o /dev/null "https://placeholder-httpnoauth.${DOMAIN}" 2>/dev/null; do
    echo -n .; sleep 2; w=$((w+2))
    (( w > 60 )) && { echo " TIMEOUT"; return 1; }
  done
  echo " ready (${w}s)"
}

# -- tests --
test_caddy_active()      { ssh_host "systemctl is-active caddy"; }
test_vmtree_user()       { ssh_host "id vmtree"; }
test_storage_pool()      { ssh_host "$TOOL storage show default"; }

# The requested VM name is client input: anything but "word(-word)*" must be rejected.
# (No '-x' case: ssh would parse it as its own option.)
test_invalid_vm_names() {
  local ip name out rc
  ip=$(get_ip)
  for name in 'a b' '*' 'a;b' '$(id)' 'a--b'; do
    rc=0
    out=$(timeout 30 ssh "${SSH_OPTS[@]}" "vmtree@$ip" "$name" 2>&1 </dev/null) || rc=$?
    [[ $rc -ne 0 && "$out" == *"invalid VM name"* ]] || { echo "NOT REJECTED: '$name' rc=$rc out=$out"; return 1; }
  done
}

# The forced command must win over: a real command that is also a valid VM name,
# an interactive login, and the sftp subsystem (modern scp uses sftp too).
test_force_command() {
  local ip out rc
  ip=$(get_ip)
  rc=0; out=$(timeout 30 ssh "${SSH_OPTS[@]}" "vmtree@$ip" id 2>&1 </dev/null) || rc=$?
  [[ $rc -ne 0 && "$out" != *"uid="* ]] || { echo "'id' RAN: rc=$rc out=$out"; return 1; }
  # -T, not -tt: with -tt the CLIENT aborts on restrict's PTY refusal, never reaching the server side
  rc=0; out=$(timeout 30 ssh -T "${SSH_OPTS[@]}" "vmtree@$ip" 2>&1 </dev/null) || rc=$?
  [[ $rc -ne 0 && "$out" == *"invalid VM name"* ]] || { echo "LOGIN NOT BLOCKED: rc=$rc out=$out"; return 1; }
  rc=0; out=$(echo ls | timeout 30 sftp -b - "${SSH_OPTS[@]}" "vmtree@$ip" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { echo "SFTP WORKS: out=$out"; return 1; }
}

# The outer vmtree@host session must NOT allow port forwarding to the host
# (e.g. Caddy admin API on 127.0.0.1:2019). The host's own sshd is the target,
# because it is there with or without Caddy, and its banner is easy to recognise.
test_no_host_forwarding() {
  local ip sock out rc=0
  ip=$(get_ip)
  sock=$(mktemp -u /tmp/vmtree-nofwd.XXXXXX)
  # Positive control: the target must be reachable from the host itself
  ssh_host "timeout 5 head -c 4 </dev/tcp/127.0.0.1/22 | grep -q SSH-"
  # -N: no command, so the forced command never runs and the tunnel stays up
  ssh -f -N "${SSH_OPTS[@]}" -o ExitOnForwardFailure=yes -o ControlMaster=yes -o ControlPath="$sock" \
    -L 127.0.0.1:12022:127.0.0.1:22 "vmtree@$ip"
  # Connecting must work (otherwise the tunnel never existed, and the test proves nothing),
  # but the refused forward must not let the banner through.
  out=$(timeout 10 bash -c 'exec 3<>/dev/tcp/127.0.0.1/12022 || exit 1; head -c 4 <&3; true') || rc=$?
  ssh -o ControlPath="$sock" -O exit "vmtree@$ip" 2>/dev/null || true
  [[ $rc -eq 0 ]] || { echo "no tunnel, rc=$rc"; return 1; }
  [[ "$out" != "SSH-" ]] || { echo "host forwarding NOT blocked"; return 1; }
}

# Port forwarding INSIDE the VM (through the ProxyCommand) must keep working.
test_vm_forwarding() {
  local sock target rc=1 i
  sock=$(mktemp -u /tmp/vmtree-fwd.XXXXXX)
  target="user@my-test1${VM_SUFFIX}.${DOMAIN}"
  ssh_host "$TOOL exec my-test1 -- bash -c 'echo fwd-ok >/tmp/fwd.txt; cd /tmp; setsid nohup python3 -m http.server 8080 >/dev/null 2>&1 </dev/null &'"
  NORETRY=1 ssh_lxd -f -N -o ExitOnForwardFailure=yes -o ControlMaster=yes -o ControlPath="$sock" \
    -L 127.0.0.1:18080:127.0.0.1:8080 "$target"
  for i in {1..15}; do
    curl -sf -m 2 http://127.0.0.1:18080/fwd.txt | grep -q fwd-ok && { rc=0; break; }
    sleep 1
  done
  ssh -o ControlPath="$sock" -O exit "$target" 2>/dev/null || true
  ssh_host "$TOOL exec my-test1 -- pkill -f 'http.server 8080'" || true
  return $rc
}

test_create_vm() {
  local out
  ssh_host "$TOOL delete -f my-test1" 2>/dev/null || true
  out=$(ssh_lxd "user@my-test1${VM_SUFFIX}.${DOMAIN}" 'echo HELLO-FROM-$(hostname)')
  [[ "$out" == *"HELLO-FROM-my-test1"* ]]
  # Later tests use packages that cloud-init installs (ping, python3), and images
  # that ship sshd let us in before it is done.
  ssh_host "$TOOL exec my-test1 -- cloud-init status --wait" || true
  if [[ -n "$VM" ]]; then
    ssh_host "$TOOL list --format csv -c nt | grep -q 'my-test1.*VIRTUAL-MACHINE'"
  fi
}

test_vm_running() {
  ssh_host "$TOOL list --format csv -c ns | grep -q 'my-test1.*RUNNING'"
}

test_vm_ping() {
  # host -> internet
  ssh_host "ping -c1 -W3 8.8.8.8"
  # container -> internet
  ssh_host "$TOOL exec my-test1 -- ping -c1 -W3 8.8.8.8"
  # host -> container by name
  ssh_host "ping -c1 -W3 my-test1.${TECH}"
  # container -> other container by name
  ssh_host "$TOOL delete -f my-ping2" 2>/dev/null || true
  ssh_lxd "user@my-ping2${VM_SUFFIX}.${DOMAIN}" true
  sleep 2
  ssh_host "$TOOL exec my-test1 -- ping -c1 -W3 my-ping2.${TECH}"
  ssh_host "$TOOL delete -f my-ping2" 2>/dev/null || true
}

test_caddy_proxy() {
  ssh_host "$TOOL delete -f my-web1" 2>/dev/null || true
  ssh_lxd "user@my-web1${VM_SUFFIX}.${DOMAIN}" true
  # http.server is left running on purpose: the next two caddy tests use it
  ssh_host "$TOOL exec my-web1 -- bash -c \"echo hello-vmtree > /tmp/test.txt && cd /tmp && setsid nohup python3 -m http.server ${FORWARD_PORT} >/dev/null 2>&1 </dev/null &\""
  local i
  for i in {1..30}; do
    curl_host -sk -u "testuser:testpass" "https://my-web1.${DOMAIN}/test.txt" | grep -q hello-vmtree && return 0
    sleep 1
  done
  return 1
}

test_caddy_auth_required() {
  curl_host -sk -o /dev/null -w '%{http_code}' "https://my-web1.${DOMAIN}/test.txt" | grep -q 401
}

test_caddy_nopassword() {
  ssh_host "$TOOL exec my-web1 -- sudo touch /nopassword"
  wait_for 90 ssh_host "curl -sk --resolve '*:443:127.0.0.1' -o /dev/null -w '%{http_code}' 'https://my-web1.${DOMAIN}/test.txt' | grep -q 200"
}

test_persist_survives() {
  ssh_host "$TOOL delete -f my-tmp1" 2>/dev/null || true
  ssh_host "rm -f /vmtree/disks/my/test-marker"
  ssh_lxd "user@my-tmp1${VM_SUFFIX}.${DOMAIN}" "echo persisted > /persist/test-marker"
  ssh_host "grep -q persisted /vmtree/disks/my/test-marker"
  ssh_host "$TOOL delete -f my-tmp1"
  if ssh_host "$TOOL info my-tmp1 >/dev/null 2>&1"; then
    echo "VM still exists after delete!" >&2; return 1
  fi
  sleep 2
  ssh_lxd "user@my-tmp1${VM_SUFFIX}.${DOMAIN}" true
  sleep 3
  ssh_host "$TOOL exec my-tmp1 -- cat /persist/test-marker | grep -q persisted"
  ssh_host "grep -q persisted /vmtree/disks/my/test-marker"
}

test_killme() {
  ssh_host "$TOOL delete -f my-kill1" 2>/dev/null || true
  ssh_lxd "user@my-kill1${VM_SUFFIX}.${DOMAIN}" true
  sleep 3
  ssh_host "$TOOL exec my-kill1 -- sudo touch /killme"
  # Negate REMOTELY: a local "!" would turn an ssh failure (255) into a pass
  wait_for 90 ssh_host "! $TOOL info my-kill1 >/dev/null 2>&1"
}

# Re-running install.sh must not disrupt existing VMs.
# We capture boot_id before/after to prove the container wasn't rebooted.
test_idempotent() {
  local boot_id
  boot_id=$(ssh_host "$TOOL exec my-test1 -- cat /proc/sys/kernel/random/boot_id")
  ssh_host 'cd /vmtree && /vmtree/install.sh'
  ssh_host "$TOOL exec my-test1 -- cat /proc/sys/kernel/random/boot_id | grep -q '$boot_id'"
}
# Touch /snapshotme inside a container, run cron-snapshotme.sh, verify snapshot
# XXX: cron-snapshotme.sh sporadically hangs on Ubuntu 26.04 (auto-named
# snapshots trigger a daemon bug where the ZFS snapshot + DB entry are
# created but the client never gets a response). The crontab's "timeout 600"
# frees the lock; the marker then stays, so the next run snapshots again.
test_snapshotme() {
  ssh_host "$TOOL delete -f my-snap1" 2>/dev/null || true
  ssh_lxd "user@my-snap1${VM_SUFFIX}.${DOMAIN}" true
  sleep 2
  ssh_host "$TOOL exec my-snap1 -- sudo touch /snapshotme"
  # Snapshot exists AND marker consumed (the script deletes it after snapshotting)
  wait_for 150 ssh_host "$TOOL info my-snap1 | awk '/^Snapshots:/{getline; print; exit}' | grep -q . && ! $TOOL file pull my-snap1/snapshotme - >/dev/null 2>&1"
  ssh_host "$TOOL delete -f my-snap1" 2>/dev/null || true
}

# Launch a VM (not container) via the -vm suffix, verify it boots.
# XXX: Works but eats ~1GB RAM; only runs when VM= (container mode).
# XXX Fails on OS=24 TECH=incus: Ubuntu 24.04's incus pkg doesn't pull in QEMU (needs: qemu-system-x86 ovmf)
test_vm_machine() {
  local vm_suf="-${GUEST}-vm1" out
  ssh_host "$TOOL delete -f my-vm1" 2>/dev/null || true
  out=$(ssh_lxd "user@my-vm1${vm_suf}.${DOMAIN}" 'echo VM-OK')
  [[ "$out" == *"VM-OK"* ]]
  ssh_host "$TOOL list --format csv -c nt | grep -q 'my-vm1.*VIRTUAL-MACHINE'"
  ssh_host "$TOOL delete -f my-vm1"
}

# /nokill prevents deletion by nightly cron-stop.sh (but VM is still stopped).
# Runs LAST: cron-stop.sh processes ALL my-* VMs.
test_nokill() {
  ssh_host "$TOOL delete -f my-safe1" 2>/dev/null || true
  ssh_host "$TOOL delete -f my-gone1" 2>/dev/null || true
  ssh_lxd "user@my-safe1${VM_SUFFIX}.${DOMAIN}" true
  ssh_lxd "user@my-gone1${VM_SUFFIX}.${DOMAIN}" true
  sleep 2
  ssh_host "$TOOL exec my-safe1 -- sudo touch /nokill"
  ssh_host 'cd /vmtree && bash cron-stop.sh'
  # safe1 stopped but exists
  ssh_host "$TOOL list --format csv -c ns | grep -q '^my-safe1,STOPPED$'"
  # gone1 deleted (negated remotely: a local "!" is ignored by set -e when not last)
  ssh_host "! $TOOL info my-gone1 >/dev/null 2>&1"
  ssh_host "$TOOL delete -f my-safe1" 2>/dev/null || true
}

# All active cron jobs from install.sh (cron-renew is commented out for selfsigned)
test_cron() {
  local c
  for c in stop killme snapshotme; do
    ssh_host "crontab -l | grep -q '^[^#].*/vmtree/cron-$c\.sh'"
  done
  if [[ "$HTTPS" == "no" ]]; then
    ssh_host "! crontab -l | grep -q '^[^#].*/vmtree/cron-nopassword\.sh'"
  else
    ssh_host "crontab -l | grep -q '^[^#].*/vmtree/cron-nopassword\.sh'"
  fi
}

# -- run --
if [[ $# -gt 0 ]]; then
  IP=$(get_ip)
  for f; do "$f"; done
else
  setup
  [[ "$HTTPS" == "no" ]] || test_caddy_active
  test_vmtree_user
  test_storage_pool
  test_invalid_vm_names
  test_force_command
  test_create_vm
  test_vm_running
  test_no_host_forwarding
  test_vm_forwarding
  test_vm_ping
  if [[ "$HTTPS" != "no" ]]; then
    test_caddy_proxy
    test_caddy_auth_required
    test_caddy_nopassword
  fi
  test_persist_survives
  test_killme
  test_snapshotme
  test_idempotent
  test_cron
  test_nokill
  [[ -z "$VM" ]] && test_vm_machine  # redundant when VM=1, all tests already exercise VMs
  echo "✅ all passed"
fi
