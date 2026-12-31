#!/usr/bin/env bash
# Temp Mail Discord Bot - installer and management panel

# GitHub repository that holds bot.py and install.sh
REPO_RAW="https://raw.githubusercontent.com/skphdgamer1/alooz-email-deploy-bot/main"

APP_DIR="/opt/tempmailbot"
ENV_FILE="$APP_DIR/.env"
SERVICE="tempmailbot"
UNIT="/etc/systemd/system/$SERVICE.service"
RUN_USER="tempmail"
COMMAND="/usr/local/bin/tempmail"

# The bot runs as its own user, so installed files must be readable by it
umask 022

G='\033[0;32m'; R='\033[0;31m'; Y='\033[1;33m'; C='\033[0;36m'; N='\033[0m'
ok()   { echo -e "${G}[OK]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[ERROR]${N} $*"; }
info() { echo -e "${C}[*]${N} $*"; }

# Read from the terminal even when the script is piped into bash
ask() { local __var=$1; shift; read -r -p "$*" "$__var" </dev/tty || exit 1; }
ask_secret() { local __var=$1; shift; read -r -s -p "$*" "$__var" </dev/tty || exit 1; echo; }

ART_ALOOZ=(
    " █████╗ ██╗      ██████╗  ██████╗ ███████╗"
    "██╔══██╗██║     ██╔═══██╗██╔═══██╗╚══███╔╝"
    "███████║██║     ██║   ██║██║   ██║  ███╔╝ "
    "██╔══██║██║     ██║   ██║██║   ██║ ███╔╝  "
    "██║  ██║███████╗╚██████╔╝╚██████╔╝███████╗"
    "╚═╝  ╚═╝╚══════╝ ╚═════╝  ╚═════╝ ╚══════╝"
)
ART_HOSTING=(
    "██╗  ██╗ ██████╗ ███████╗████████╗██╗███╗   ██╗ ██████╗ "
    "██║  ██║██╔═══██╗██╔════╝╚══██╔══╝██║████╗  ██║██╔════╝ "
    "███████║██║   ██║███████╗   ██║   ██║██╔██╗ ██║██║  ███╗"
    "██╔══██║██║   ██║╚════██║   ██║   ██║██║╚██╗██║██║   ██║"
    "██║  ██║╚██████╔╝███████║   ██║   ██║██║ ╚████║╚██████╔╝"
    "╚═╝  ╚═╝ ╚═════╝ ╚══════╝   ╚═╝   ╚═╝╚═╝  ╚═══╝ ╚═════╝ "
)

# Print the ALOOZ HOSTING logo. Pass a delay in seconds to animate it.
banner() {
    local delay=${1:-0} line i=0 cols
    local colors=(196 202 226 46 51 27)
    cols=$(tput cols 2>/dev/null || echo 80)
    echo
    if (( cols < 60 )); then
        echo -e "${C}   ===  ALOOZ HOSTING  ===${N}"
        return
    fi
    for line in "${ART_ALOOZ[@]}" "${ART_HOSTING[@]}"; do
        printf '\033[1;38;5;%sm%s\033[0m\n' "${colors[i % 6]}" "$line"
        i=$((i + 1))
        sleep "$delay"
    done
    echo
}

intro() {
    [[ -t 1 ]] || return 0
    local text="Welcome to ALOOZ HOSTING - Temp Mail Bot" i pct bar
    clear 2>/dev/null
    banner 0.12
    for ((i = 0; i < ${#text}; i++)); do
        printf '%s' "${text:i:1}"
        sleep 0.03
    done
    echo
    for ((pct = 0; pct <= 100; pct += 5)); do
        printf -v bar '%*s' $((pct / 5)) ''
        printf '\r[%-20s] %3d%%' "${bar// /#}" "$pct"
        sleep 0.05
    done
    echo -e "\n"
}

preflight() {
    [[ $EUID -eq 0 ]] || { err "Run as root (use: sudo -i)"; exit 1; }
    command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] \
        || { err "This VPS does not use systemd, so it is not supported."; exit 1; }
}

find_python() {
    local p
    # System interpreters only: one under /root cannot be run by the bot user
    for p in /usr/bin/python3{.13,.12,.11,.10,.9,}; do
        if command -v "$p" >/dev/null && "$p" -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
            echo "$p"; return 0
        fi
    done
    return 1
}

install_packages() {
    info "Installing system packages..."
    if command -v apt-get >/dev/null; then
        apt-get update -y && apt-get install -y python3 python3-venv python3-pip curl ca-certificates
    elif command -v dnf >/dev/null; then
        dnf install -y python3 python3-pip curl ca-certificates
        find_python >/dev/null || dnf install -y python3.11 python3.11-pip
    elif command -v yum >/dev/null; then
        yum install -y python3 python3-pip curl ca-certificates
    elif command -v pacman >/dev/null; then
        pacman -Sy --noconfirm --needed python python-pip curl ca-certificates
    else
        err "Unsupported Linux distribution."; return 1
    fi || { err "Package installation failed."; return 1; }
    find_python >/dev/null || { err "Python 3.9 or newer is required."; return 1; }
}

# Call the Discord API without putting the token in the process list
discord_get() {
    local token=$1 path=$2
    curl -sS --max-time 20 -w '\n%{http_code}' \
        -K <(printf 'header = "Authorization: Bot %s"\n' "$token") \
        -A "DiscordBot (https://github.com, 1.0)" \
        "https://discord.com/api/v10$path"
}

json_field() {
    "$(find_python)" -I -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"
}

configure() {
    local token owner response code body answer
    while true; do
        ask_secret token "Enter Discord BOT TOKEN (hidden): "
        token=${token//[[:space:]]/}
        [[ $token =~ ^[A-Za-z0-9._-]+$ ]] || { err "That does not look like a token."; continue; }
        response=$(discord_get "$token" /users/@me)
        code=${response##*$'\n'}; body=${response%$'\n'*}
        [[ $code == 200 ]] && break
        err "Token verification failed (HTTP $code). Try again."
    done
    BOT_NAME=$(json_field username <<<"$body")
    BOT_ID=$(json_field id <<<"$body")
    ok "Token verified. Bot: $BOT_NAME"

    while true; do
        ask owner "Enter your Discord OWNER ID: "
        [[ $owner =~ ^[0-9]{17,20}$ ]] || { err "Owner ID must be 17-20 digits."; continue; }
        response=$(discord_get "$token" "/users/$owner")
        code=${response##*$'\n'}; body=${response%$'\n'*}
        [[ $code == 200 ]] || { err "User not found (HTTP $code)."; continue; }
        [[ $(json_field bot <<<"$body") != True ]] || { err "That ID belongs to a bot."; continue; }
        ask answer "Owner is '$(json_field username <<<"$body")'. Correct? (y/n): "
        [[ $answer =~ ^[Yy]$ ]] && break
    done

    mkdir -p "$APP_DIR"
    ( umask 077; printf 'DISCORD_TOKEN=%s\nOWNER_ID=%s\nDATA_FILE=%s\n' \
        "$token" "$owner" "$APP_DIR/data/data.json" >"$ENV_FILE" )
    chmod 600 "$ENV_FILE"
    ok "Configuration saved."
}

# Download to a temp file and check syntax before replacing the old one
download() {
    local name=$1 tmp
    tmp=$(mktemp)
    if ! curl -fsSL --max-time 60 "$REPO_RAW/$name" -o "$tmp"; then
        err "Could not download $name. Is the repository public?"; rm -f "$tmp"; return 1
    fi
    case $name in
        *.sh) bash -n "$tmp" ;;
        *.py) "$(find_python)" -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$tmp" ;;
    esac || { err "$name has a syntax error."; rm -f "$tmp"; return 1; }
    install -m 644 "$tmp" "$APP_DIR/$name"
    rm -f "$tmp"
}

setup_app() {
    mkdir -p "$APP_DIR/data"
    download bot.py && download install.sh || return 1
    chmod 755 "$APP_DIR" "$APP_DIR/install.sh"

    id "$RUN_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$RUN_USER" || return 1

    info "Installing Python libraries..."
    # Rebuild an environment that the bot user cannot run
    runuser -u "$RUN_USER" -- "$APP_DIR/venv/bin/python" -c '' 2>/dev/null || rm -rf "$APP_DIR/venv"
    [[ -x $APP_DIR/venv/bin/python ]] || "$(find_python)" -m venv "$APP_DIR/venv" || return 1
    "$APP_DIR/venv/bin/pip" install -q --upgrade pip "discord.py>=2.4,<3" \
        || { err "Library installation failed."; return 1; }
    chmod -R a+rX "$APP_DIR/venv"
    runuser -u "$RUN_USER" -- "$APP_DIR/venv/bin/python" -c 'import discord' \
        || { err "The bot user cannot run Python. Check: namei -l $APP_DIR/venv/bin/python"; return 1; }

    chown -R "$RUN_USER" "$APP_DIR/data"
    chmod 700 "$APP_DIR/data"

    cat >"$UNIT" <<EOF
[Unit]
Description=Temp Mail Discord Bot
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$APP_DIR/venv/bin/python -u $APP_DIR/bot.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
    ln -sf "$APP_DIR/install.sh" "$COMMAND"
    systemctl daemon-reload
    systemctl enable "$SERVICE" >/dev/null 2>&1
}

start_bot() {
    local since i
    since=$(date '+%Y-%m-%d %H:%M:%S')
    systemctl restart "$SERVICE" || { err "Could not start the service."; return 1; }
    info "Waiting for the bot to come online..."
    for i in {1..30}; do
        if journalctl -u "$SERVICE" --since "$since" --no-pager 2>/dev/null | grep -q "ONLINE as"; then
            ok "Bot is ONLINE."; return 0
        fi
        sleep 2
    done
    warn "Bot has not reported online yet. Recent log:"
    journalctl -u "$SERVICE" -n 20 --no-pager
    return 1
}

show_invite() {
    local token response
    token=$(grep '^DISCORD_TOKEN=' "$ENV_FILE" | cut -d= -f2-)
    response=$(discord_get "$token" /users/@me)
    echo -e "\n${C}Invite link:${N} https://discord.com/oauth2/authorize?client_id=$(json_field id <<<"${response%$'\n'*}")&scope=bot+applications.commands\n"
}

full_install() {
    install_packages && configure && setup_app && start_bot || return 1
    show_invite
    ok "Installation complete. Type 'tempmail' any time to open this panel."
}

reset_config() {
    configure && start_bot && show_invite
}

bot_status() {
    if systemctl is-active --quiet "$SERVICE"; then ok "Bot is RUNNING"; else err "Bot is STOPPED"; fi
    systemctl status "$SERVICE" --no-pager | head -n 8
    echo "--- Recent log ---"
    journalctl -u "$SERVICE" -n 15 --no-pager
}

update_system() {
    local answer
    ask answer "Also upgrade all VPS system packages? (y/n): "
    if [[ $answer =~ ^[Yy]$ ]]; then
        if command -v apt-get >/dev/null; then apt-get update -y && apt-get upgrade -y
        elif command -v dnf >/dev/null; then dnf upgrade -y
        elif command -v yum >/dev/null; then yum update -y
        elif command -v pacman >/dev/null; then pacman -Syu --noconfirm
        fi || warn "System upgrade reported a problem."
    fi
    setup_app && start_bot && ok "Update complete."
}

reinstall_system() {
    local answer
    ask answer "Reinstall the bot? Token and saved emails are kept. (y/n): "
    [[ $answer =~ ^[Yy]$ ]] || return 0
    systemctl stop "$SERVICE" 2>/dev/null
    rm -rf "$APP_DIR/venv"
    install_packages && setup_app && start_bot && ok "Reinstall complete."
}

resources() {
    echo -e "${C}OS:${N}     $(. /etc/os-release && echo "$PRETTY_NAME")"
    echo -e "${C}Kernel:${N} $(uname -r)"
    echo -e "${C}Uptime:${N} $(uptime -p 2>/dev/null || uptime)"
    echo -e "${C}CPU:${N}    $(nproc) cores, load $(cut -d' ' -f1-3 /proc/loadavg)"
    echo; free -h; echo; df -h /
    local pid
    pid=$(systemctl show -p MainPID --value "$SERVICE")
    if [[ $pid -gt 0 ]]; then
        echo -e "\n${C}Bot memory:${N} $(awk '/VmRSS/ {printf "%.1f MB", $2/1024}' "/proc/$pid/status")"
    fi
}

uninstall_system() {
    local answer
    ask answer "This deletes the bot, token and saved emails. Type YES to confirm: "
    [[ $answer == YES ]] || { info "Cancelled."; return 0; }
    systemctl disable --now "$SERVICE" 2>/dev/null
    rm -f "$UNIT" "$COMMAND"
    rm -rf "$APP_DIR"
    userdel "$RUN_USER" 2>/dev/null
    systemctl daemon-reload
    ok "Uninstalled."
    exit 0
}

menu() {
    local choice
    while true; do
        clear 2>/dev/null
        banner
        echo -e "${C}=================================="
        echo -e "   TEMP MAIL BOT - MANAGEMENT"
        echo -e "==================================${N}"
        if systemctl is-active --quiet "$SERVICE"; then echo -e " Bot: ${G}ONLINE${N}"; else echo -e " Bot: ${R}OFFLINE${N}"; fi
        echo
        echo " 1. Reset Owner & Bot token"
        echo " 2. Bot status"
        echo " 3. Update full system"
        echo " 4. Reinstall full system"
        echo " 5. VPS resources"
        echo " 6. Uninstall full system"
        echo " 7. Exit"
        echo
        ask choice "Select [1-7]: "
        case $choice in
            1) reset_config ;;
            2) bot_status ;;
            3) update_system ;;
            4) reinstall_system ;;
            5) resources ;;
            6) uninstall_system ;;
            7) exit 0 ;;
            *) warn "Invalid choice." ;;
        esac
        ask choice "Press Enter to continue..."
    done
}

# Wrapped in main so that updating this file while it runs is safe
main() {
    intro
    preflight
    if [[ ! -f $ENV_FILE || ! -f $UNIT ]]; then
        full_install || { err "Installation failed. Fix the error above and run the command again."; exit 1; }
        ask _ "Press Enter to open the management panel..."
    fi
    menu
}

main "$@"; exit
