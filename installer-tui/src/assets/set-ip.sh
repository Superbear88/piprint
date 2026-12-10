#!/bin/sh
set -e
. /root/printpi-lib.sh

C_RESET='\033[0m'
C_BOLD='\033[1m'
C_CYAN='\033[36m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_RED='\033[31m'

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        printf "${C_RED}Error: This script must be run as root.${C_RESET}\n"
        exit 1
    fi
}

commit_overlay() {
    printf "\n${C_CYAN}[*] Saving configuration to SD card (lbu commit)...${C_RESET}\n"
    commit_all_lbu
    printf "${C_GREEN}[✓] Configuration persisted on %s.${C_RESET}\n" "$BOOT_DEV"
}

apply_now_prompt() {
    printf "\n${C_YELLOW}Apply network changes now & print new status receipt? [y/N]: ${C_RESET}"
    read -r APPLY
    case "$APPLY" in
        y|Y|yes|YES)
            printf "${C_CYAN}[*] Reconfiguring wlan0 (SSH/Web session may disconnect if IP changed)...${C_RESET}\n"
            "$WIFI_SCRIPT"
            if [ -x /etc/init.d/rawprint ]; then
                rc-service rawprint restart
            fi
            ;;
        *)
            printf "${C_YELLOW}[!] Changes saved. They will take effect on the next reboot.${C_RESET}\n"
            ;;
    esac
}

configure_static() {
    CUR_IP=$(get_current_ip)
    CUR_GW=$(get_current_gw)
    DEFAULT_IP="${CUR_IP:-10.0.0.135/24}"
    DEFAULT_GW="${CUR_GW:-10.0.0.138}"

    printf "\n${C_BOLD}--- Configure Static IP ---${C_RESET}\n"
    while true; do
        printf "Static IP with CIDR prefix [${C_CYAN}%s${C_RESET}]: " "$DEFAULT_IP"
        read -r INPUT_IP
        INPUT_IP="${INPUT_IP:-$DEFAULT_IP}"
        if validate_cidr "$INPUT_IP"; then
            break
        fi
        printf "${C_RED}Invalid format. Please use CIDR notation (e.g. 10.0.0.135/24).${C_RESET}\n"
    done

    while true; do
        printf "Default Gateway & DNS      [${C_CYAN}%s${C_RESET}]: " "$DEFAULT_GW"
        read -r INPUT_GW
        INPUT_GW="${INPUT_GW:-$DEFAULT_GW}"
        if validate_ip "$INPUT_GW"; then
            break
        fi
        printf "${C_RED}Invalid IPv4 address (e.g. 10.0.0.138).${C_RESET}\n"
    done

    write_wifi_script "STATIC" "$INPUT_IP" "$INPUT_GW"
    commit_overlay
    apply_now_prompt
}

configure_dhcp() {
    printf "\n${C_BOLD}--- Switch to DHCP ---${C_RESET}\n"
    printf "Configure wlan0 to obtain an IP address automatically via DHCP? [y/N]: "
    read -r CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            write_wifi_script "DHCP" "" ""
            commit_overlay
            apply_now_prompt
            ;;
        *)
            printf "${C_YELLOW}Cancelled.${C_RESET}\n"
            ;;
    esac
}

configure_ap() {
    HOST=$(hostname)
    printf "\n${C_BOLD}--- Force Setup Access Point (AP Mode) ---${C_RESET}\n"
    printf "Start standalone hotspot '${C_CYAN}%s-Setup${C_RESET}' on ${C_CYAN}192.168.4.1/24${C_RESET}? [y/N]: " "$HOST"
    read -r CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            write_wifi_script "AP" "" ""
            commit_overlay
            apply_now_prompt
            ;;
        *)
            printf "${C_YELLOW}Cancelled.${C_RESET}\n"
            ;;
    esac
}

draw_ui() {
    clear 2>/dev/null || true
    MODE=$(get_net_mode)
    CUR_IP=$(get_current_ip)
    CUR_GW=$(get_current_gw)
    HOST=$(hostname)

    printf "${C_CYAN}${C_BOLD}"
    printf "+----------------------------------------------------------+\n"
    printf "|         ALPINE PRINTSERVER - NETWORK MANAGER             |\n"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  Hostname    : ${C_BOLD}%s${C_RESET}\n" "$HOST"
    printf "  Config Mode : ${C_GREEN}${C_BOLD}%s${C_RESET}\n" "$MODE"
    printf "  Active IP   : ${C_BOLD}%s${C_RESET}\n" "${CUR_IP:-None}"
    printf "  Gateway     : ${C_BOLD}%s${C_RESET}\n" "${CUR_GW:-None}"
    printf "  Setup AP    : 192.168.4.1/24 (%s-Setup)\n" "$HOST"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  ${C_BOLD}[1]${C_RESET} Set Static IP Address (IPv4/CIDR + Gateway/DNS)\n"
    printf "  ${C_BOLD}[2]${C_RESET} Switch to DHCP (Automatic IP in POS Wi-Fi)\n"
    printf "  ${C_BOLD}[3]${C_RESET} Force Setup Access Point (192.168.4.1 Hotspot)\n"
    printf "  ${C_BOLD}[4]${C_RESET} Print Current Status Receipt / Label\n"
    printf "  ${C_BOLD}[0]${C_RESET} Exit\n"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "Select an option [0-4]: "
}

main() {
    require_root
    while true; do
        draw_ui
        read -r CHOICE
        case "$CHOICE" in
            1)
                configure_static
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            2)
                configure_dhcp
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            3)
                configure_ap
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            4)
                if [ -x /etc/init.d/rawprint ]; then
                    printf "\n${C_CYAN}[*] Restarting rawprint to trigger status output...${C_RESET}\n"
                    rc-service rawprint restart
                else
                    printf "\n${C_RED}Service /etc/init.d/rawprint not found.${C_RESET}\n"
                fi
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            0|q|Q)
                printf "Exiting.\n"
                exit 0
                ;;
            *)
                printf "${C_RED}Invalid selection.${C_RESET}\n"
                sleep 1
                ;;
        esac
    done
}

main "$@"
