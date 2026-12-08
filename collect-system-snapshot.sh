#!/usr/bin/env bash
#
# collect-system-snapshot.sh - capture installed packages, services, processes,
#                              and system state for reference during recovery.
#
# This complements the filesystem backup with a point-in-time snapshot of:
# - Installed packages (rpm, flatpak, snap)
# - Enabled services and timers
# - Running processes and resource usage
# - Network configuration
# - User/group database
# - SELinux and security status
# - Container images and running containers
# - Kernel and OS information
#
# Output is stored in a user-specified directory, structured by category.
# Some commands require sudo; you will be prompted as needed.

set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

OUTPUT_DIR=''
INCLUDE_LOGS=0
INCLUDE_CONFIGS=0
ASSUME_YES=0
USER_ID=''
USER_NAME=''

usage() {
    cat <<'EOF'
Usage: collect-system-snapshot.sh --output <dir> [options]

Capture a snapshot of installed packages, services, processes, and system
configuration for reference during disaster recovery.

Required:
  --output DIR         directory to write snapshot files

Options:
  --include-logs       include last 50 journalctl entries (requires sudo)
  --include-configs    include /etc/fstab, /etc/crypttab (requires sudo)
  --yes                assume yes to all confirmations
  -h, --help           this help

Example:
  ./collect-system-snapshot.sh --output /tmp/snapshot-2024-01-01
  sudo ./collect-system-snapshot.sh --output /tmp/snapshot-2024-01-01 --include-logs

Output structure:
  <dir>/
  ├── SNAPSHOT.meta              metadata and timestamp
  ├── packages/
  │   ├── rpm-installed.tsv      all installed RPM packages
  │   ├── flatpak-apps.tsv       flatpak applications (requires flatpak)
  │   ├── snap-list.txt          snap packages (if present)
  │   └── repositories.txt       dnf/yum repository list
  ├── system/
  │   ├── os-release             /etc/os-release
  │   ├── uname.txt              kernel info
  │   ├── lsblk.txt              disk and partition layout
  │   ├── mount-points.txt       currently mounted filesystems
  │   ├── fstab                  /etc/fstab (with --include-configs)
  │   └── crypttab               /etc/crypttab (with --include-configs)
  ├── services/
  │   ├── systemd-units.tsv      enabled/disabled services and targets
  │   └── timers.tsv             systemd timers (scheduled tasks)
  ├── running/
  │   ├── processes.txt          ps aux output (all running processes)
  │   └── systemd-status.txt     systemctl status summary
  ├── security/
  │   ├── selinux-status.txt     selinux mode and boolean values
  │   └── sudo-config.txt        sudoers entries (hash of /etc/sudoers)
  ├── network/
  │   ├── nmcli-devices.txt      network device configuration
  │   ├── ip-config.txt          ip addr and ip route output
  │   └── hostname               system hostname
  ├── users/
  │   ├── passwd                 /etc/passwd (user accounts)
  │   ├── group                  /etc/group (groups)
  │   └── uid-gid-map.tsv        uid/gid to name mapping
  ├── containers/
  │   ├── podman-ps.txt          running podman containers
  │   ├── podman-images.txt      podman images
  │   ├── podman-info.txt        podman system info
  │   ├── docker-ps.txt          running docker containers (if docker present)
  │   └── docker-images.txt      docker images (if docker present)
  ├── hardware/
  │   ├── lscpu.txt              CPU information
  │   ├── lsmem.txt              memory information
  │   ├── lspci.txt              PCI devices
  │   └── lsusb.txt              USB devices (if lsusb present)
  ├── kernel/
  │   ├── cmdline.txt            kernel command line
  │   ├── loaded-modules.txt     currently loaded kernel modules
  │   └── sysctl.txt             kernel parameters (/proc/sys)
  ├── ai/
  │   ├── ollama-models.txt      ollama models list (if ollama installed)
  │   ├── ollama-modelfile       ollama modelfile (if present)
  │   ├── claude-cli-config.txt  claude cli configuration
  │   ├── claude-settings.json   claude settings (if present)
  │   ├── lmstudio-models.txt    lm studio models (if installed)
  │   └── comfyui-models.txt     comfyui model files (if installed)
  ├── cron/
  │   ├── system-cron-d.txt      /etc/cron.d/* system cron jobs
  │   ├── cron-directories.txt   /etc/cron.{hourly,daily,weekly,monthly}/ scripts
  │   └── user-crontabs.txt      all user crontabs
  ├── vpn/
  │   ├── netbird-status.txt     netbird vpn status (if installed)
  │   ├── netbird-config.txt     netbird configuration (if present)
  │   ├── openvpn-config.txt     openvpn configuration
  │   ├── wireguard-config.txt   wireguard interfaces and config
  │   └── networkmanager-vpn.txt networkmanager vpn connections
  ├── dmi/
  │   ├── dmi-full.txt           full dmidecode output (if available)
  │   ├── dmi-summary.txt        key hardware info (manufacturer, model, serial)
  │   ├── dmi-sysfs.txt          dmi info from /sys/class/dmi/id/ (no sudo needed)
  │   ├── firmware-info.txt      bios and firmware details
  │   ├── acpi-tables.txt        acpi tables available on this system
  │   ├── pci-devices-drivers.txt pci devices with driver information
  │   ├── usb-devices.txt        connected usb devices and details
  │   ├── cpu-flags.txt          cpu instruction set flags and capabilities
  │   └── uefi-variables.txt     uefi/nvram variables (if accessible)
  ├── filesystems/
  │   ├── df-usage.txt           disk usage, mounted filesystems, top directories
  │   ├── btrfs-info.txt         btrfs filesystems and device stats (if present)
  │   ├── xfs-info.txt           xfs filesystems information (if present)
  │   ├── lvm-info.txt           lvm logical/physical volumes (if present)
  │   ├── partition-details.txt  disk partitioning via fdisk
  │   ├── raid-info.txt          raid devices and mdadm status (if present)
  │   └── swap-info.txt          swap configuration and usage
  ├── memory/
  │   ├── memory-summary.txt     free -h, /proc/meminfo, ram/swap info
  │   ├── cpu-details.txt        cpu topology, cores, threads, cache
  │   └── numa-info.txt          numa node topology (if present)
  ├── environment/
  │   ├── global-env.txt         environment variables (first 50)
  │   ├── shell-config-files.txt user/system shell config file locations
  │   ├── system-env-files.txt   /etc/environment, /etc/profile.d scripts
  │   └── locale-tz.txt          locale, language, timezone settings
  └── logs/
      └── journalctl-recent.txt  last 50 systemd log entries (with --include-logs)

Notes:
- Snapshot is read-only reference material, not a backup.
- Use alongside a filesystem backup for complete disaster recovery.
- Some commands (dnf, systemctl, journalctl) require sudo.
- Output is timestamped and can be compared with future snapshots to detect changes.
EOF
}

# ------------------------------------------------------------ arguments ---

while (($#)); do
    case $1 in
        --output)         OUTPUT_DIR=${2-};  shift 2 ;;
        --include-logs)   INCLUDE_LOGS=1;    shift ;;
        --include-configs) INCLUDE_CONFIGS=1; shift ;;
        --yes|-y)         ASSUME_YES=1;      shift ;;
        -h|--help)        usage; exit "$EX_OK" ;;
        *)                usage >&2; die_usage "unknown argument: $1" ;;
    esac
done

[[ -n $OUTPUT_DIR ]] || { usage >&2; die_usage "--output is required"; }

need_cmd rpm find awk grep cut stat

# ------------------------------------------------------------- preflight --

if [[ -e $OUTPUT_DIR ]]; then
    if [[ ! -d $OUTPUT_DIR ]]; then
        die_usage "output path exists but is not a directory: $OUTPUT_DIR"
    fi
    if [[ -n $(find "$OUTPUT_DIR" -mindepth 1 -print -quit) ]]; then
        confirm "output directory is not empty: $OUTPUT_DIR. Overwrite?" \
            || die_usage "aborted by user"
        find "$OUTPUT_DIR" -mindepth 1 -delete
    fi
else
    mkdir -p -- "$OUTPUT_DIR"
fi

[[ -w $OUTPUT_DIR ]] || die_usage "output directory is not writable: $OUTPUT_DIR"

HOST=$(uname -n)
HOST=${HOST%%.*}
TIMESTAMP=$(date -Is)
USER_NAME=$(id -un)
USER_ID=$(id -u)

printf '\n'
printf 'System snapshot collection\n'
printf 'Hostname .............. %s\n' "$HOST"
printf 'Output directory ...... %s\n' "$OUTPUT_DIR"
printf 'Timestamp ............. %s\n' "$TIMESTAMP"
printf 'Running as ............ %s (uid %s)\n' "$USER_NAME" "$USER_ID"
printf 'Include journalctl .... %s\n' "$([ $INCLUDE_LOGS -eq 1 ] && echo yes || echo no)"
printf 'Include configs ....... %s\n' "$([ $INCLUDE_CONFIGS -eq 1 ] && echo yes || echo no)"
printf '\n'
printf 'Note: Some commands require sudo and will prompt for password.\n'
printf '\n'

confirm "Start snapshot collection?" || die_usage "aborted by user"

mkdir -p -- "$OUTPUT_DIR"/{packages,system,services,running,security,network,users,containers,hardware,kernel,logs}

# ---------------------------------------------------------- snapshot meta --

{
    printf 'timestamp=%s\n' "$TIMESTAMP"
    printf 'hostname=%s\n' "$HOST"
    printf 'user=%s\n' "$USER_NAME"
    printf 'uid=%s\n' "$USER_ID"
    printf 'kernel=%s\n' "$(uname -r)"
    printf 'kernel_all=%s\n' "$(uname -a)"
} >"$OUTPUT_DIR/SNAPSHOT.meta"
log "metadata: $TIMESTAMP on $HOST"

# ------------------------------------------------------------- packages ---

log "collecting package information"

# RPM packages
if command -v rpm >/dev/null 2>&1; then
    rpm -qa --qf '[%{NAME}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\t%{SIZE}\t%{INSTALLTIME:date}\n]' \
        | sort >"$OUTPUT_DIR/packages/rpm-installed.tsv" || true
    n=$(grep -c . "$OUTPUT_DIR/packages/rpm-installed.tsv" || true)
    log "packages: rpm installed: $n packages"
fi

# Flatpak apps
if command -v flatpak >/dev/null 2>&1; then
    {
        printf '# name\tversion\tarch\tbranch\torigin\tinstall-size\n'
        flatpak list --app --columns=application,version,arch,branch,origin,size 2>/dev/null | \
            tail -n +1 | awk 'NF' || true
    } >"$OUTPUT_DIR/packages/flatpak-apps.tsv"
    n=$(grep -c . "$OUTPUT_DIR/packages/flatpak-apps.tsv" || true)
    log "packages: flatpak apps: $((n - 1)) apps"
fi

# Snap packages
if command -v snap >/dev/null 2>&1; then
    snap list >"$OUTPUT_DIR/packages/snap-list.txt" 2>/dev/null || true
    log "packages: snap list captured"
fi

# DNF/YUM repositories
if command -v dnf >/dev/null 2>&1; then
    {
        printf '# DNF repository configuration\n'
        printf '# Captured from /etc/yum.repos.d/\n'
        for f in /etc/yum.repos.d/*.repo; do
            [[ -f $f ]] && { printf '\n# File: %s\n' "$(basename -- "$f")"; cat "$f"; }
        done
    } >"$OUTPUT_DIR/packages/repositories.txt" 2>/dev/null || true
    log "packages: dnf repositories captured"
fi

# ------------------------------------------------------ system information --

log "collecting system information"

# OS release
[[ -f /etc/os-release ]] && cp /etc/os-release "$OUTPUT_DIR/system/os-release" || true

# Kernel
uname -a >"$OUTPUT_DIR/system/uname.txt"

# Disk layout
lsblk -a >"$OUTPUT_DIR/system/lsblk.txt" 2>/dev/null || true

# Mount points
mount >"$OUTPUT_DIR/system/mount-points.txt" 2>/dev/null || \
    findmnt -l >"$OUTPUT_DIR/system/mount-points.txt" 2>/dev/null || true

# Optional: fstab and crypttab
if ((INCLUDE_CONFIGS)); then
    [[ -f /etc/fstab ]] && cp /etc/fstab "$OUTPUT_DIR/system/fstab" || true
    [[ -f /etc/crypttab ]] && cp /etc/crypttab "$OUTPUT_DIR/system/crypttab" || true
    log "system: fstab and crypttab captured (--include-configs)"
else
    log "system: (fstab and crypttab skipped; pass --include-configs to include)"
fi

log "system: kernel, disks, mounts captured"

# ----------------------------------------------------- services and timers --

log "collecting service and timer information"

if command -v systemctl >/dev/null 2>&1; then
    # Units (services, targets, etc.)
    {
        printf '# unit\tload\tactive\tsub\ttype\tdescription\n'
        systemctl list-units --all --no-pager -q --output=json 2>/dev/null | \
            jq -r '.[] | [.unit, .load, .active, .sub, .type, .description] | @tsv' 2>/dev/null || \
            systemctl list-units --all --no-pager 2>/dev/null | tail -n +2 || true
    } >"$OUTPUT_DIR/services/systemd-units.tsv"

    # Timers (scheduled tasks)
    {
        printf '# unit\tactive\ttriggers\tnext\tleft\tlast\n'
        systemctl list-timers --all --no-pager 2>/dev/null | tail -n +2 || true
    } >"$OUTPUT_DIR/services/timers.tsv"

    log "services: systemd units and timers captured"
fi

# ------------------------------------------------------ running processes --

log "collecting running processes"

ps aux >"$OUTPUT_DIR/running/processes.txt"

if command -v systemctl >/dev/null 2>&1; then
    systemctl status >"$OUTPUT_DIR/running/systemd-status.txt" 2>&1 || true
fi

log "running: processes and systemd status captured"

# -------------------------------------------------------------- security ---

log "collecting security information"

# SELinux
{
    printf '# SELinux status\n'
    getenforce 2>/dev/null || printf 'unavailable\n'
    printf '\n# SELinux booleans\n'
    getsebool -a 2>/dev/null || printf 'unavailable\n'
} >"$OUTPUT_DIR/security/selinux-status.txt"

# Sudoers (hash only, for reference)
{
    printf '# /etc/sudoers entries (names only, for reference during recovery)\n'
    grep -v '^#' /etc/sudoers 2>/dev/null | grep -v '^$' | awk '{print $1}' | sort -u || true
    printf '# Stored as file hash for verification:\n'
    [[ -f /etc/sudoers ]] && sha256sum /etc/sudoers || true
} >"$OUTPUT_DIR/security/sudo-config.txt" 2>/dev/null || true

log "security: SELinux and sudo config captured"

# --------------------------------------------------------------- network ---

log "collecting network configuration"

{
    printf '# System hostname\n'
    hostname 2>/dev/null || uname -n
} >"$OUTPUT_DIR/network/hostname.txt"

# NetworkManager devices
if command -v nmcli >/dev/null 2>&1; then
    nmcli device show >"$OUTPUT_DIR/network/nmcli-devices.txt" 2>/dev/null || true
fi

# IP configuration
{
    printf '# IP addresses and interfaces\n'
    ip addr 2>/dev/null || true
    printf '\n# Routing table\n'
    ip route 2>/dev/null || true
} >"$OUTPUT_DIR/network/ip-config.txt"

log "network: hostname, nmcli, ip config captured"

# -------------------------------------------------------------- users/groups --

log "collecting user and group database"

cp /etc/passwd "$OUTPUT_DIR/users/passwd"
cp /etc/group "$OUTPUT_DIR/users/group"

# UID/GID mapping. getent consults every configured NSS source (files,
# sssd, ldap, ...), not just the local /etc/passwd|group files - though a
# directory service with enumeration disabled (a common sssd default) still
# won't appear here; point lookups (getent passwd <name>) work regardless.
{
    printf '# User ID to name mapping\n'
    getent passwd | while IFS=: read -r name _ uid _; do
        printf '%s\t%s\t%s\n' "$uid" "$name" "user"
    done | sort -n
    printf '\n# Group ID to name mapping\n'
    getent group | while IFS=: read -r name _ gid _; do
        printf '%s\t%s\t%s\n' "$gid" "$name" "group"
    done | sort -n
} >"$OUTPUT_DIR/users/uid-gid-map.tsv"

log "users: passwd, group, and uid/gid mapping captured"

# ------------------------------------------------ containers and images --

log "collecting container and image information"

if command -v podman >/dev/null 2>&1; then
    podman ps -a >"$OUTPUT_DIR/containers/podman-ps.txt" 2>/dev/null || true
    podman images >"$OUTPUT_DIR/containers/podman-images.txt" 2>/dev/null || true
    podman info >"$OUTPUT_DIR/containers/podman-info.txt" 2>/dev/null || true
    log "containers: podman captured"
fi

if command -v docker >/dev/null 2>&1; then
    docker ps -a >"$OUTPUT_DIR/containers/docker-ps.txt" 2>/dev/null || true
    docker images >"$OUTPUT_DIR/containers/docker-images.txt" 2>/dev/null || true
    log "containers: docker captured"
fi

# ------------------------------------------------------------ hardware ---

log "collecting hardware information"

lscpu >"$OUTPUT_DIR/hardware/lscpu.txt" 2>/dev/null || true
lsmem >"$OUTPUT_DIR/hardware/lsmem.txt" 2>/dev/null || lsmem -s >"$OUTPUT_DIR/hardware/lsmem.txt" 2>/dev/null || true
lspci >"$OUTPUT_DIR/hardware/lspci.txt" 2>/dev/null || true

if command -v lsusb >/dev/null 2>&1; then
    lsusb >"$OUTPUT_DIR/hardware/lsusb.txt" 2>/dev/null || true
fi

log "hardware: CPU, memory, PCI, USB captured"

# ------------------------------------------------------------ kernel ---

log "collecting kernel information"

{
    printf '# Kernel command line\n'
    cat /proc/cmdline 2>/dev/null || true
} >"$OUTPUT_DIR/kernel/cmdline.txt"

{
    printf '# Loaded kernel modules\n'
    lsmod 2>/dev/null || true
} >"$OUTPUT_DIR/kernel/loaded-modules.txt"

{
    printf '# Kernel parameters (sysctl)\n'
    sysctl -a 2>/dev/null || true
} >"$OUTPUT_DIR/kernel/sysctl.txt"

log "kernel: cmdline, modules, sysctl captured"

# -------------------------------------------------------- ai tools ---

log "collecting AI tool configuration"

mkdir -p -- "$OUTPUT_DIR/ai"

# Ollama
if command -v ollama >/dev/null 2>&1; then
    {
        printf '# Ollama status\n'
        ollama list 2>/dev/null || true
        printf '\n# Ollama models directory\n'
        [[ -d ~/.ollama/models ]] && find ~/.ollama/models -type f -name "manifest.json" 2>/dev/null | while read -r mf; do
            dir=$(dirname "$mf")
            model=$(basename "$dir")
            printf 'Model: %s\n' "$model"
        done || true
    } >"$OUTPUT_DIR/ai/ollama-models.txt"

    # Ollama config (if present)
    [[ -f ~/.ollama/modelfile ]] && cp ~/.ollama/modelfile "$OUTPUT_DIR/ai/ollama-modelfile" 2>/dev/null || true

    log "ai: ollama models captured"
fi

# Claude CLI / Claude.app
if [[ -d ~/.claude ]]; then
    {
        printf '# Claude CLI configuration\n'
        find ~/.claude -maxdepth 1 -printf '%M %10s %TY-%Tm-%Td %TH:%TM %p\n' 2>/dev/null | sort -k4 || true
    } >"$OUTPUT_DIR/ai/claude-cli-config.txt"

    # Settings (not including secrets)
    if [[ -f ~/.claude/settings.json ]]; then
        cp ~/.claude/settings.json "$OUTPUT_DIR/ai/claude-settings.json" 2>/dev/null || true
    fi

    log "ai: claude cli config captured"
fi

# LM Studio
if [[ -d ~/.lmstudio ]]; then
    {
        printf '# LM Studio models\n'
        find ~/.lmstudio -name "*.gguf" -o -name "*.bin" 2>/dev/null | while read -r model; do
            printf '  %s (%s)\n' "$(basename "$model")" "$(du -h "$model" 2>/dev/null | cut -f1)"
        done
    } >"$OUTPUT_DIR/ai/lmstudio-models.txt"

    log "ai: lm studio config captured"
fi

# ComfyUI
if [[ -d ~/ComfyUI ]]; then
    {
        printf '# ComfyUI models\n'
        [[ -d ~/ComfyUI/models/checkpoints ]] && ls -1 ~/ComfyUI/models/checkpoints 2>/dev/null
        printf '\n# ComfyUI LoRAs\n'
        [[ -d ~/ComfyUI/models/loras ]] && ls -1 ~/ComfyUI/models/loras 2>/dev/null
    } >"$OUTPUT_DIR/ai/comfyui-models.txt"

    log "ai: comfyui models captured"
fi

# --------------------------------------------------------- cron jobs ---

log "collecting cron configuration"

mkdir -p -- "$OUTPUT_DIR/cron"

# System cron jobs
{
    printf '# System cron.d jobs\n'
    for f in /etc/cron.d/*; do
        [[ -f $f ]] && { printf '\n# File: %s\n' "$(basename -- "$f")"; cat "$f"; }
    done
} >"$OUTPUT_DIR/cron/system-cron-d.txt" 2>/dev/null || true

# Cron directories (hourly, daily, weekly, monthly)
{
    printf '# Cron scripts in /etc/cron.{hourly,daily,weekly,monthly}/\n'
    for dir in hourly daily weekly monthly; do
        [[ -d /etc/cron.$dir ]] && {
            printf '\n## /etc/cron.%s/\n' "$dir"
            ls -1 /etc/cron.$dir 2>/dev/null
        }
    done
} >"$OUTPUT_DIR/cron/cron-directories.txt" 2>/dev/null || true

# User crontabs (safely, don't fail if permission denied). Scans real home
# directories rather than /etc/passwd - see the comment above the shell
# configuration files block for why.
{
    printf '# User crontabs\n'
    for home in /root /home/*; do
        [[ -d $home ]] || continue
        user=$(stat -c '%U' -- "$home" 2>/dev/null) || user=$(basename -- "$home")
        cron_data=$(crontab -u "$user" -l 2>/dev/null | grep -v '^#' | grep -v '^$')
        if [[ -n $cron_data ]]; then
            printf '\n## User: %s (%s)\n' "$user" "$home"
            printf '%s\n' "$cron_data"
        fi
    done
} >"$OUTPUT_DIR/cron/user-crontabs.txt" 2>/dev/null || true

log "cron: system and user cron jobs captured"

# --------------------------------------------- systemd timers (detailed) ---

log "collecting detailed systemd timer information"

{
    printf '# Systemd timers (detailed)\n'
    systemctl list-timers --all 2>/dev/null || true
    printf '\n# Timer status and next runs\n'
    for timer in $(systemctl list-unit-files --type=timer --state=enabled --no-pager -q 2>/dev/null | cut -d' ' -f1); do
        printf '\n## %s\n' "$timer"
        systemctl status "$timer" --no-pager 2>/dev/null | head -20 || true
    done
} >"$OUTPUT_DIR/services/timers-detailed.txt" 2>/dev/null || true

log "services: detailed timer information captured"

# --------------------------------------------------- vpn configuration ---

log "collecting VPN configuration"

mkdir -p -- "$OUTPUT_DIR/vpn"

# Netbird
if command -v netbird >/dev/null 2>&1; then
    {
        printf '# Netbird status\n'
        netbird status 2>/dev/null || printf 'netbird status unavailable\n'
        printf '\n# Netbird version\n'
        netbird version 2>/dev/null || true
    } >"$OUTPUT_DIR/vpn/netbird-status.txt" 2>/dev/null || true

    # Netbird config (if readable)
    if [[ -d ~/.netbird ]]; then
        {
            printf '# Netbird configuration\n'
            find ~/.netbird -maxdepth 1 -printf '%M %10s %TY-%Tm-%Td %TH:%TM %p\n' 2>/dev/null | sort -k4
            printf '\n# Netbird config files (names only, for security)\n'
            find ~/.netbird -type f -printf '%P\n' 2>/dev/null
        } >"$OUTPUT_DIR/vpn/netbird-config.txt"
    fi

    log "vpn: netbird captured"
fi

# OpenVPN
if command -v openvpn >/dev/null 2>&1; then
    {
        printf '# OpenVPN version\n'
        openvpn --version 2>/dev/null | head -1
        printf '\n# OpenVPN config files in /etc/openvpn/\n'
        find /etc/openvpn -type f -name "*.conf" -o -name "*.ovpn" 2>/dev/null | while read -r f; do
            printf '  %s\n' "$f"
        done
    } >"$OUTPUT_DIR/vpn/openvpn-config.txt" 2>/dev/null || true
fi

# WireGuard
if command -v wg >/dev/null 2>&1; then
    {
        printf '# WireGuard interfaces\n'
        wg show 2>/dev/null || true
        printf '\n# WireGuard config files\n'
        ls -1 /etc/wireguard/*.conf 2>/dev/null || printf 'no config files\n'
    } >"$OUTPUT_DIR/vpn/wireguard-config.txt" 2>/dev/null || true

    log "vpn: wireguard captured"
fi

# NetworkManager VPN connections (names only)
if command -v nmcli >/dev/null 2>&1; then
    {
        printf '# NetworkManager VPN connections\n'
        nmcli connection show --active | grep vpn || printf 'no active vpn\n'
        printf '\n# All VPN connections (names)\n'
        nmcli connection show | grep vpn | cut -d' ' -f1 || printf 'no vpn connections\n'
    } >"$OUTPUT_DIR/vpn/networkmanager-vpn.txt" 2>/dev/null || true
fi

log "vpn: openvpn, wireguard, networkmanager vpn captured"

# ------------------------------------------------------------ dmi ---

log "collecting DMI (hardware) metadata"

mkdir -p -- "$OUTPUT_DIR/dmi"

if command -v dmidecode >/dev/null 2>&1; then
    # Full DMI dump (requires root; try unprivileged first)
    {
        printf '# DMI System Information\n'
        dmidecode 2>/dev/null || printf 'dmidecode requires root\n'
    } >"$OUTPUT_DIR/dmi/dmi-full.txt" 2>/dev/null || true

    # Extract key hardware info
    {
        printf '# DMI Summary (key hardware info)\n'
        dmidecode 2>/dev/null | grep -E '^\s*(System|Product|Manufacturer|Serial Number|Version|Base Board|Processor|Memory|Chassis)' || true
    } >"$OUTPUT_DIR/dmi/dmi-summary.txt" 2>/dev/null || true

    log "dmi: dmidecode captured"
else
    # Fallback: use /sys/class/dmi/id/ (doesn't require root)
    {
        printf '# DMI Information (from /sys/class/dmi/id/)\n'
        for f in /sys/class/dmi/id/*; do
            [[ -f $f ]] && printf '%s = %s\n' "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
        done | sort
    } >"$OUTPUT_DIR/dmi/dmi-sysfs.txt" 2>/dev/null || true

    log "dmi: sysfs DMI info captured (dmidecode not available)"
fi

# BIOS information
{
    printf '# BIOS and Firmware Information\n'
    [[ -d /sys/firmware ]] && find /sys/firmware -maxdepth 2 -type f -readable 2>/dev/null | while read -r f; do
        printf '%s\n' "$(basename "$f")"
    done | sort -u
} >"$OUTPUT_DIR/dmi/firmware-info.txt" 2>/dev/null || true

# ACPI tables (if readable)
{
    printf '# ACPI Tables Available\n'
    [[ -d /sys/firmware/acpi/tables ]] && ls -1 /sys/firmware/acpi/tables 2>/dev/null || printf 'ACPI tables not available\n'
} >"$OUTPUT_DIR/dmi/acpi-tables.txt" 2>/dev/null || true

# PCI IDs and driver info
{
    printf '# PCI Devices with Driver Information\n'
    lspci -k 2>/dev/null | head -50 || printf 'lspci not available\n'
} >"$OUTPUT_DIR/dmi/pci-devices-drivers.txt" 2>/dev/null || true

# USB devices
if command -v lsusb >/dev/null 2>&1; then
    {
        printf '# USB Devices\n'
        lsusb 2>/dev/null
        printf '\n# USB Device Details\n'
        lsusb -v 2>/dev/null | head -100 || true
    } >"$OUTPUT_DIR/dmi/usb-devices.txt" 2>/dev/null || true
fi

# CPU flags and capabilities
{
    printf '# CPU Flags and Capabilities\n'
    [[ -f /proc/cpuinfo ]] && grep -E '^flags' /proc/cpuinfo | head -1
} >"$OUTPUT_DIR/dmi/cpu-flags.txt" 2>/dev/null || true

# NVRAM/UEFI variables (if readable)
{
    printf '# UEFI Variables\n'
    [[ -d /sys/firmware/efi/efivars ]] && find /sys/firmware/efi/efivars -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | head -20 || printf 'UEFI variables not accessible\n'
} >"$OUTPUT_DIR/dmi/uefi-variables.txt" 2>/dev/null || true

log "dmi: firmware, ACPI, PCI, USB, CPU flags captured"

# ----------------------------------------------------- filesystems ---

log "collecting filesystem and storage information"

mkdir -p -- "$OUTPUT_DIR/filesystems"

# Detailed filesystem information
{
    printf '# Mounted Filesystems with Details\n'
    df -Ph 2>/dev/null | head -1
    df -Ph 2>/dev/null | tail -n +2
    printf '\n# Filesystem Usage Summary\n'
    du -sh /* 2>/dev/null | sort -rh | head -20 || true
} >"$OUTPUT_DIR/filesystems/df-usage.txt" 2>/dev/null || true

# BTRFS filesystem info (if present)
if command -v btrfs >/dev/null 2>&1; then
    {
        printf '# BTRFS Filesystems\n'
        btrfs filesystem show 2>/dev/null || printf 'No btrfs filesystems\n'
        printf '\n# BTRFS Device Statistics\n'
        btrfs device stats / 2>/dev/null || printf 'btrfs stats not available\n'
    } >"$OUTPUT_DIR/filesystems/btrfs-info.txt" 2>/dev/null || true
    log "filesystems: btrfs info captured"
fi

# XFS filesystem info (if present)
if command -v xfs_info >/dev/null 2>&1; then
    {
        printf '# XFS Filesystems\n'
        findmnt -t xfs -o TARGET,SOURCE,FSTYPE 2>/dev/null | head -20 || printf 'No xfs filesystems\n'
        printf '\n# XFS Device Info\n'
        for mnt in $(findmnt -t xfs -o TARGET -nr 2>/dev/null); do
            xfs_info "$mnt" 2>/dev/null || true
        done
    } >"$OUTPUT_DIR/filesystems/xfs-info.txt" 2>/dev/null || true
    log "filesystems: xfs info captured"
fi

# LVM info (if present)
if command -v lvdisplay >/dev/null 2>&1; then
    {
        printf '# LVM Logical Volumes\n'
        lvdisplay 2>/dev/null || printf 'No LVM volumes\n'
        printf '\n# LVM Physical Volumes\n'
        pvdisplay 2>/dev/null || printf 'No PV info\n'
        printf '\n# LVM Volume Groups\n'
        vgdisplay 2>/dev/null || printf 'No VG info\n'
    } >"$OUTPUT_DIR/filesystems/lvm-info.txt" 2>/dev/null || true
    log "filesystems: LVM info captured"
fi

# Disk and partition info
{
    printf '# Disk Partition Details\n'
    for disk in /dev/sd* /dev/nvme* /dev/vd*; do
        [[ -b $disk ]] && {
            printf '\n## %s\n' "$disk"
            fdisk -l "$disk" 2>/dev/null | head -20 || true
        }
    done
} >"$OUTPUT_DIR/filesystems/partition-details.txt" 2>/dev/null || true

# RAID info (if present)
if [[ -d /proc/mdstat ]]; then
    {
        printf '# RAID Devices\n'
        cat /proc/mdstat 2>/dev/null
        printf '\n# RAID Details\n'
        mdadm --detail /dev/md* 2>/dev/null || printf 'No RAID details\n'
    } >"$OUTPUT_DIR/filesystems/raid-info.txt" 2>/dev/null || true
    log "filesystems: RAID info captured"
fi

# Swap configuration
{
    printf '# Swap Information\n'
    swapon -s 2>/dev/null || printf 'swapon info not available\n'
    printf '\n# Swap Devices in /proc\n'
    cat /proc/swaps 2>/dev/null || true
} >"$OUTPUT_DIR/filesystems/swap-info.txt" 2>/dev/null || true

log "filesystems: df, btrfs, xfs, LVM, raid, swap captured"

# --------------------------------------------------- memory and cpu ---

log "collecting detailed memory and CPU information"

mkdir -p -- "$OUTPUT_DIR/memory"

# RAM and swap summary
{
    printf '# Memory Summary\n'
    free -h 2>/dev/null
    printf '\n# Memory Details (/proc/meminfo)\n'
    head -20 /proc/meminfo 2>/dev/null
} >"$OUTPUT_DIR/memory/memory-summary.txt" 2>/dev/null || true

# CPU details and topology
{
    printf '# CPU Topology and Details\n'
    lscpu 2>/dev/null | grep -E "^(CPU|Thread|Core|Socket|NUMA)" || true
    printf '\n# CPU Information from /proc/cpuinfo\n'
    head -40 /proc/cpuinfo 2>/dev/null
} >"$OUTPUT_DIR/memory/cpu-details.txt" 2>/dev/null || true

# NUMA topology (if present)
if [[ -d /sys/devices/virtual/node ]]; then
    {
        printf '# NUMA Node Information\n'
        numactl --show 2>/dev/null || printf 'numactl not available\n'
        printf '\n# NUMA Nodes\n'
        find /sys/devices/virtual/node -name "node*" -type d | while read -r node; do
            printf '%s\n' "$(basename "$node")"
        done | sort
    } >"$OUTPUT_DIR/memory/numa-info.txt" 2>/dev/null || true
    log "memory: NUMA topology captured"
fi

log "memory: memory, CPU, NUMA details captured"

# ---------------------------------------------------- environment ---

log "collecting environment configuration"

mkdir -p -- "$OUTPUT_DIR/environment"

# Global environment
{
    printf '# Global Environment Variables\n'
    env | sort | head -50
    printf '\n# (Truncated; showing first 50)\n'
} >"$OUTPUT_DIR/environment/global-env.txt" 2>/dev/null || true

# Shell configuration files (names only, no content to avoid secrets).
# Scans real home directories on disk rather than enumerating /etc/passwd or
# getent passwd: a directory-service account (sssd/ldap) with enumeration
# disabled - a common default - resolves fine by name but never appears in a
# full passwd listing, so it would otherwise be silently skipped.
{
    printf '# User Shell Configuration Files\n'
    for home in /root /home/*; do
        [[ -d $home ]] || continue
        user=$(stat -c '%U' -- "$home" 2>/dev/null) || user=$(basename -- "$home")
        printf '\n## User: %s (%s)\n' "$user" "$home"
        find "$home" -maxdepth 1 \( -name ".*rc" -o -name ".*profile" -o -name ".*env" \) -print 2>/dev/null | while read -r f; do
            lc=$(wc -l <"$f" 2>/dev/null || printf '?')
            printf '  %s (%s lines)\n' "$(basename -- "$f")" "$lc"
        done
    done
} >"$OUTPUT_DIR/environment/shell-config-files.txt" 2>/dev/null || true

# System environment (/etc/environment, /etc/profile.d/)
{
    printf '# System Environment Files\n'
    [[ -f /etc/environment ]] && { printf '\n## /etc/environment\n'; cat /etc/environment; }
    printf '\n# /etc/profile.d/ Scripts\n'
    find /etc/profile.d -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | head -20
} >"$OUTPUT_DIR/environment/system-env-files.txt" 2>/dev/null || true

# Locale and language settings
{
    printf '# Locale and Language Settings\n'
    locale 2>/dev/null
    printf '\n# Timezone\n'
    timedatectl 2>/dev/null || cat /etc/timezone 2>/dev/null || true
} >"$OUTPUT_DIR/environment/locale-tz.txt" 2>/dev/null || true

log "environment: global env, shell configs, locale captured"

# ------------------------------------------------------------ logs ---

if ((INCLUDE_LOGS)); then
    log "collecting recent journal entries (--include-logs)"
    journalctl -n 50 --no-pager >"$OUTPUT_DIR/logs/journalctl-recent.txt" 2>/dev/null || true
else
    log "logs: (journalctl skipped; pass --include-logs to include)"
fi

# ---------------------------------------------------------------- done ---

printf '\n'
log "snapshot collection complete: $OUTPUT_DIR"
printf 'Snapshot files:\n'
find "$OUTPUT_DIR" -type f | wc -l | sed 's/^/  /'
printf 'Total size:\n'
du -sh "$OUTPUT_DIR" | sed 's/^/  /'
printf '\n'
printf 'Next steps:\n'
printf '  1. Review the snapshot: ls -la %s\n' "$OUTPUT_DIR"
printf '  2. Store alongside your filesystem backup for disaster recovery reference\n'
printf '  3. Use to plan or verify restoration (e.g., which packages were installed)\n'
printf '  4. Compare snapshots over time to track changes\n'
printf '\n'

exit "$EX_OK"
