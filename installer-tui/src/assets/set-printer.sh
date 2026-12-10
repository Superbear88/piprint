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

persist_printer() {
    save_printer_conf
    printf "\n${C_CYAN}[*] Persisting printer configuration (lbu commit)...${C_RESET}\n"
    commit_all_lbu
    printf "${C_GREEN}[✓] Configuration saved on %s.${C_RESET}\n" "$BOOT_DEV"
}

draw_ui() {
    clear 2>/dev/null || true
    load_printer_conf
    USB_STR=$(get_usb_info)
    RESOLVED=$(get_resolved_desc)
    if [ "$STATUS_RECEIPT" = "1" ]; then
        RECEIPT_STR="${C_GREEN}${C_BOLD}ENABLED${C_RESET} (prints on boot/restart)"
    else
        RECEIPT_STR="${C_YELLOW}${C_BOLD}DISABLED${C_RESET} (silent start)"
    fi

    printf "${C_CYAN}${C_BOLD}"
    printf "+----------------------------------------------------------+\n"
    printf "|         ALPINE PRINTSERVER - PRINTER MODE                |\n"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  Detected USB  : ${C_BOLD}%s${C_RESET}\n" "$USB_STR"
    printf "  Config Mode   : ${C_GREEN}${C_BOLD}%s${C_RESET}\n" "$PRINTER_MODE"
    printf "  Effective Out : %s\n" "$RESOLVED"
    printf "  Status Print  : %b\n" "$RECEIPT_STR"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  ${C_BOLD}[1]${C_RESET} Auto-Detect by USB VID (0519=Star, 0a5f=ZPL, else ESC/POS)\n"
    printf "  ${C_BOLD}[2]${C_RESET} Force Star Line Mode  (Software Cut: ESC d 3)\n"
    printf "  ${C_BOLD}[3]${C_RESET} Force ESC/POS Mode    (Software Cut: GS V A 3)\n"
    printf "  ${C_BOLD}[4]${C_RESET} Force ZPL Mode        (Zebra Programming Language)\n"
    printf "  ${C_BOLD}[5]${C_RESET} Force EPL Mode        (Eltron Programming Language 2)\n"
    printf "  ${C_BOLD}[6]${C_RESET} Toggle Boot Status Receipt / Label (ON / OFF)\n"
    printf "  ${C_BOLD}[7]${C_RESET} Print Test Receipt / Label Now\n"
    printf "  ${C_BOLD}[0]${C_RESET} Exit\n"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "Select an option [0-7]: "
}

main() {
    require_root
    while true; do
        draw_ui
        read -r CHOICE
        case "$CHOICE" in
            1) load_printer_conf; PRINTER_MODE="AUTO"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            2) load_printer_conf; PRINTER_MODE="STAR"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            3) load_printer_conf; PRINTER_MODE="ESCPOS"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            4) load_printer_conf; PRINTER_MODE="ZPL"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            5) load_printer_conf; PRINTER_MODE="EPL"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            6)
                load_printer_conf
                if [ "$STATUS_RECEIPT" = "1" ]; then STATUS_RECEIPT="0"; else STATUS_RECEIPT="1"; fi
                persist_printer
                printf "\nPress Enter..."
                read -r _
                ;;
            7)
                load_printer_conf
                printf "\n${C_CYAN}[*] Sending test output...${C_RESET}\n"
                if print_test_output; then
                    printf "${C_GREEN}[✓] Test print sent.${C_RESET}\n"
                else
                    printf "${C_RED}Error: /dev/usb/lp0 not found.${C_RESET}\n"
                fi
                printf "\nPress Enter..."
                read -r _
                ;;
            0|q|Q) printf "Exiting.\n"; exit 0 ;;
            *) printf "${C_RED}Invalid selection.${C_RESET}\n"; sleep 1 ;;
        esac
    done
}

main "$@"
