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
