#!/usr/bin/env bash

set -euo pipefail

log_warning() {
    gum style --foreground 214 "⚠ $1"
}

choice_to_function() {
    local choice="$1"
    local func_name=$(echo "$choice" | tr '[:upper:]' '[:lower:]' | tr ' ' '_')
    echo "handle_${func_name}"
}

check_installed() {
    local cmd="$1"
    if command -v "$cmd" &> /dev/null; then
        log_warning "$cmd is already installed. Skipping."
        return 0
    fi
    return 1
}

handle_anki() {
    check_installed "anki" && return 0
    cd /tmp
    curl -sL https://github.com/ankitects/anki/releases/download/25.02.5/anki-25.02.5-linux-qt6.tar.zst -o anki-25.02.5-linux-qt6.tar.zst
    tar xaf anki-25.02.5-linux-qt6.tar.zst
    cd anki-25.02.5-linux-qt6
    sudo ./install.sh
    cd /tmp && rm -rf anki-25.02.5-linux-qt6*
}

handle_brave() {
    check_installed "brave" && return 0
    yay -Sy --noconfirm brave-bin
}

handle_dbeaver() {
    check_installed "dbeaver" && return 0
    sudo pacman -Sy --noconfirm dbeaver
}

handle_mysql_client_tools() {
    check_installed "mysqldump" && return 0
    sudo pacman -Sy --noconfirm mariadb-clients
}

# Moves /var/lib/docker to its own btrfs subvolume (@docker), mounted through
# fstab in the same way as @log and @pkg. Btrfs snapshots are not recursive, so
# from here on the snapper root snapshots stop carrying Docker images/layers.
handle_docker_snapshot_exclusion() {
    local target="/var/lib/docker"
    local subvol="@docker"
    local stamp uuid opts topdir backup size_kb free_kb running mnt

    if [[ "$(findmnt -no FSTYPE /)" != "btrfs" ]]; then
        log_warning "/ is not btrfs. Skipping."
        return 0
    fi

    if findmnt -no SOURCE "$target" 2>/dev/null | grep -q "\[/${subvol}\]"; then
        log_warning "${target} is already on subvolume ${subvol}. Skipping."
        return 0
    fi

    uuid=$(findmnt -no UUID /)
    if [[ -z "$uuid" ]]; then
        gum style --foreground 196 "Could not determine the UUID of /. Aborting."
        return 1
    fi

    # Reuse the mount options of / and only swap the subvolume.
    opts=$(findmnt -no OPTIONS / | sed -E "s#subvolid=[0-9]+,?##; s#subvol=[^,]*#subvol=/${subvol}#")

    stamp=$(date +%Y%m%d-%H%M%S)
    backup="${target}.pre-subvol-${stamp}"

    size_kb=$(sudo du -sx --block-size=1K "$target" | awk '{print $1}')
    free_kb=$(df --output=avail -k / | tail -n1)
    if (( free_kb < size_kb + 5242880 )); then
        gum style --foreground 196 \
            "Not enough space: ${target} uses $((size_kb / 1024)) MiB and only $((free_kb / 1024)) MiB are free." \
            "The copy keeps the old directory as a backup until you delete it. Aborting."
        return 1
    fi

    gum style --foreground 214 \
        "Docker uses $((size_kb / 1024)) MiB in ${target}. This step will:" \
        "  1. stop docker.service, docker.socket and containerd.service" \
        "  2. create the top-level subvolume ${subvol}" \
        "  3. copy ${target} into it with rsync -aHAX" \
        "  4. move the old directory to ${backup}" \
        "  5. mount ${subvol} on ${target} through /etc/fstab" \
        "  6. bring Docker back up"

    gum confirm "Continue?" || { log_warning "Cancelled."; return 0; }

    # Stop the containers before the daemon. Omarchy sets DefaultTimeoutStopSec=5s
    # system-wide, so a container that ignores SIGTERM gets dockerd SIGKILLed
    # halfway through its shutdown, which orphans containerd shims and leaves
    # their overlay mounts pinned under $target. "docker stop" uses its own
    # timeout, so draining first keeps the daemon shutdown well inside the 5s.
    if systemctl is-active --quiet docker.service; then
        running=$(docker ps -q 2>/dev/null || true)
        if [[ -n "$running" ]]; then
            docker stop --time 30 $running || true
        fi
    fi

    sudo systemctl stop docker.socket || true
    sudo systemctl stop docker.service || true
    if systemctl cat containerd.service &>/dev/null; then
        sudo systemctl stop containerd.service || true
    fi

    # Reap shims that outlived the daemon anyway, then drop what they left behind.
    if pgrep -f 'containerd-shim.*-namespace moby' >/dev/null; then
        log_warning "Reaping orphaned containerd shims..."
        sudo pkill -TERM -f 'containerd-shim.*-namespace moby' || true
        for _ in {1..10}; do
            pgrep -f 'containerd-shim.*-namespace moby' >/dev/null || break
            sleep 1
        done
        sudo pkill -KILL -f 'containerd-shim.*-namespace moby' || true
    fi

    # Deepest first, so nested overlays unmount before their parents.
    while read -r mnt; do
        [[ -n "$mnt" ]] || continue
        sudo umount "$mnt" || true
    done < <(findmnt -rno TARGET | grep "^${target}/" | tac)

    # Anything still mounted here would be silently dropped by the move.
    if findmnt -rno TARGET | grep -q "^${target}/"; then
        gum style --foreground 196 "There are still mounts under ${target}:"
        findmnt -rno TARGET | grep "^${target}/"
        gum style --foreground 196 "Unmount them and run again. Nothing was changed."
        return 1
    fi

    # The subvolume has to be created at the filesystem root (subvolid=5), not inside @.
    topdir=$(mktemp -d)
    sudo mount -o subvolid=5 "UUID=${uuid}" "$topdir"

    if sudo test -d "${topdir}/${subvol}"; then
        log_warning "Subvolume ${subvol} already existed. Reusing it."
    else
        sudo btrfs subvolume create "${topdir}/${subvol}"
    fi

    sudo rsync -aHAX --info=progress2 "${target}/" "${topdir}/${subvol}/"
    sudo umount "$topdir"
    rmdir "$topdir"

    sudo mv "$target" "$backup"
    sudo mkdir -p "$target"

    sudo cp /etc/fstab "/etc/fstab.bak-${stamp}"
    if ! grep -q "subvol=/${subvol}\b" /etc/fstab; then
        printf '\n# %s - own subvolume, stays out of the root snapshots\nUUID=%s\t%s\tbtrfs\t%s\t0 0\n' \
            "$target" "$uuid" "$target" "$opts" | sudo tee -a /etc/fstab >/dev/null
    fi

    sudo systemctl daemon-reload
    sudo mount "$target"

    if ! findmnt -no SOURCE "$target" | grep -q "\[/${subvol}\]"; then
        gum style --foreground 196 \
            "Failed to mount ${subvol} on ${target}." \
            "The data is still intact in ${backup} and the previous fstab in /etc/fstab.bak-${stamp}."
        return 1
    fi

    # Without this, a boot where the mount fails would let Docker start on the
    # empty directory inside @ and go back to polluting the root snapshots.
    sudo mkdir -p /etc/systemd/system/docker.service.d
    sudo tee /etc/systemd/system/docker.service.d/10-require-mount.conf >/dev/null <<EOF
[Unit]
RequiresMountsFor=${target}
EOF

    sudo systemctl daemon-reload
    sudo systemctl start docker.service

    gum style --foreground 82 \
        "${target} is now the subvolume ${subvol} and is out of the root snapshots." \
        "Check the containers with 'docker ps -a'. Once everything looks right, delete the backup:" \
        "  sudo rm -rf ${backup}" \
        "The existing snapshots still hold the old Docker data;" \
        "to reclaim that space use 'sudo snapper -c root list' and delete the old ones."
}

handle_docker_tools() {
    docker run -d --restart unless-stopped --name openai_edge_tts -p 8880:5050 -e PORT=5050 travisvn/openai-edge-tts:latest
}

handle_dotfiles() {
    handle_github
    export PATH="$HOME/.local/bin:$PATH"

    if ! check_installed chezmoi; then
        sh -c "$(curl -fsLS get.chezmoi.io)" -- -b $HOME/.local/bin
    fi

    if [ ! -d ~/.local/share/chezmoi ]; then
        chezmoi init --apply git@github.com:cristianorsolin/dotfiles.git
    else
        chezmoi update
    fi
}

handle_python_tools() {
    sudo pacman -Sy --noconfirm python-openpyxl python-pyqt6
}

handle_github() {
    if ! check_installed gh; then
        sudo pacman -Sy --noconfirm github-cli
    fi

    if ! gh auth status >/dev/null 2>&1; then
        gh auth login --web --clipboard -p ssh
    fi
}

if ! command -v gum &>/dev/null; then
    echo "Installing gum..."
    sudo pacman -Sy --noconfirm gum
fi

clear

gum style \
    --border rounded \
    --border-foreground 99 \
    --padding "1 4" \
    --bold \
    "Omarchy Setup"

CHOICES=$(gum choose --no-limit \
    --header "Select what to set up:" \
    --cursor-prefix "[ ] " \
    --selected-prefix "[✓] " \
    --unselected-prefix "[ ] " \
    "Anki" \
    "Brave" \
    "DBeaver" \
    "MySQL client tools" \
    "Docker snapshot exclusion" \
    "Docker tools" \
    "Dotfiles" \
    "Python tools" \
    "GitHub" \
)

if [[ -z "$CHOICES" ]]; then
    echo "Nothing selected. Exiting."
    exit 0
fi

while IFS= read -r choice; do
    func_name=$(choice_to_function "$choice")
    if declare -f "$func_name" > /dev/null; then
        gum style --foreground 99 "→ Setting up ${choice}..."
        $func_name
        gum style --foreground 82 "✓ ${choice} done"
    else
        gum style --foreground 196 "✗ Function not found: ${func_name}"
    fi
done <<< "$CHOICES"

echo ""
gum style --foreground 82 --bold "All done."
