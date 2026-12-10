#!/bin/sh
. /root/printpi-lib.sh

urldecode() {
    printf '%b' "$(echo "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
}

html_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

MSG=""
MSG_CLASS="ok"

if [ "$REQUEST_METHOD" = "POST" ]; then
    BODY=$(cat)
    ACTION=""
    PRINTER_MODE_IN=""
    STATUS_RECEIPT_IN="0"
    NET_MODE_IN=""
    STATIC_IP_IN=""
    GATEWAY_IN=""
    WIFI_SSID_IN=""
    WIFI_PSK_IN=""
    NEW_ROOT_PW_IN=""

    OLD_IFS="$IFS"
    IFS='&'
    for pair in $BODY; do
        k=$(urldecode "${pair%%=*}")
        v=$(urldecode "${pair#*=}")
        case "$k" in
            action) ACTION="$v" ;;
            printer_mode) PRINTER_MODE_IN="$v" ;;
            status_receipt) STATUS_RECEIPT_IN="$v" ;;
            net_mode) NET_MODE_IN="$v" ;;
            static_ip) STATIC_IP_IN="$v" ;;
            gateway) GATEWAY_IN="$v" ;;
            wifi_ssid) WIFI_SSID_IN="$v" ;;
            wifi_psk) WIFI_PSK_IN="$v" ;;
            new_root_pw) NEW_ROOT_PW_IN="$v" ;;
        esac
    done
    IFS="$OLD_IFS"

    case "$ACTION" in
        save_printer)
            load_printer_conf
            case "$PRINTER_MODE_IN" in
                AUTO|STAR|ESCPOS|ZPL|EPL) PRINTER_MODE="$PRINTER_MODE_IN" ;;
            esac
            if [ "$STATUS_RECEIPT_IN" = "1" ]; then
                STATUS_RECEIPT="1"
            else
                STATUS_RECEIPT="0"
            fi
            save_printer_conf
            commit_all_lbu
            MSG="Printer configuration saved and persisted to SD card."
            ;;
        test_print)
            load_printer_conf
            if print_test_output; then
                MSG="Test receipt / label sent to /dev/bondrucker."
            else
                MSG="Error: No USB printer found on /dev/usb/lp0."
                MSG_CLASS="err"
            fi
            ;;
        save_network)
            if [ "$NET_MODE_IN" = "AP" ]; then
                write_wifi_script "AP" "" ""
                commit_all_lbu
                MSG="Setup Access Point mode saved (192.168.4.1/24). Click 'Apply Network Now' or reboot to start hotspot."
            else
                EFF_PSK="$WIFI_PSK_IN"
                [ -z "$EFF_PSK" ] && EFF_PSK="$(get_wifi_psk)"

                if [ -z "$WIFI_SSID_IN" ]; then
                    MSG="POS Wi-Fi SSID must not be empty."
                    MSG_CLASS="err"
                elif [ ${#EFF_PSK} -lt 8 ]; then
                    MSG="Wi-Fi WPA2 password must be at least 8 characters."
                    MSG_CLASS="err"
                elif [ "$NET_MODE_IN" = "STATIC" ]; then
                    if validate_cidr "$STATIC_IP_IN" && validate_ip "$GATEWAY_IN"; then
                        write_wifi_creds "$WIFI_SSID_IN" "$EFF_PSK"
                        write_wifi_script "STATIC" "$STATIC_IP_IN" "$GATEWAY_IN"
                        commit_all_lbu
                        MSG="Wi-Fi & Static IP ($STATIC_IP_IN) saved. Click 'Apply Network Now' or reboot to activate."
                    else
                        MSG="Invalid Static IP (use CIDR, e.g. 10.0.0.135/24) or Gateway IPv4."
                        MSG_CLASS="err"
                    fi
                else
                    write_wifi_creds "$WIFI_SSID_IN" "$EFF_PSK"
                    write_wifi_script "DHCP" "" ""
                    commit_all_lbu
                    MSG="Wi-Fi & DHCP settings saved. Click 'Apply Network Now' or reboot to activate."
                fi
            fi
            ;;
        print_qr)
            if [ -x /root/print-wifi-qr.sh ]; then
                /root/print-wifi-qr.sh --force >/dev/null 2>&1 &
                MSG="Setup Wi-Fi QR receipt sent to printer."
            else
                ERR="print-wifi-qr.sh not found."
            fi
            ;;
        apply_network)
            (sleep 1; "$WIFI_SCRIPT" >/dev/null 2>&1; rc-service rawprint restart >/dev/null 2>&1 || true) &
            MSG="Reconfiguring wlan0 now. Reconnect via POS Wi-Fi or Setup AP (http://192.168.4.1/)."
            ;;
        save_password)
            if [ ${#NEW_ROOT_PW_IN} -ge 8 ]; then
                printf 'root:%s\n' "$NEW_ROOT_PW_IN" | chpasswd -c SHA512
                sync_httpd_auth
                commit_all_lbu
                MSG="Root password updated for SSH, Web UI, and lbu backup. Browser will ask to log in again."
            else
                MSG="Password too short (minimum 8 characters)."
                MSG_CLASS="err"
            fi
            ;;
    esac
fi

load_printer_conf
HOST=$(html_escape "$(hostname)")
NET_MODE=$(get_net_mode)
CUR_IP=$(html_escape "$(get_current_ip)")
CUR_GW=$(html_escape "$(get_current_gw)")
CUR_SSID=$(html_escape "$(get_wifi_ssid)")
USB_STR=$(html_escape "$(get_usb_info)")
RESOLVED_DESC=$(html_escape "$(get_resolved_desc)")

[ -z "$CUR_IP" ] && CUR_IP_INPUT="10.0.0.135/24" || CUR_IP_INPUT="$CUR_IP"
[ -z "$CUR_GW" ] && CUR_GW_INPUT="10.0.0.138" || CUR_GW_INPUT="$CUR_GW"

SEL_AUTO=""; SEL_STAR=""; SEL_ESCPOS=""; SEL_ZPL=""; SEL_EPL=""
case "$PRINTER_MODE" in
    STAR) SEL_STAR="selected" ;;
    ESCPOS) SEL_ESCPOS="selected" ;;
    ZPL) SEL_ZPL="selected" ;;
    EPL) SEL_EPL="selected" ;;
    *) SEL_AUTO="selected" ;;
esac

CHK_RECEIPT=""
[ "$STATUS_RECEIPT" = "1" ] && CHK_RECEIPT="checked"

SEL_DHCP=""; SEL_STATIC=""; SEL_AP=""
case "$NET_MODE" in
    STATIC) SEL_STATIC="selected" ;;
    AP)     SEL_AP="selected" ;;
    *)      SEL_DHCP="selected" ;;
esac

printf "Content-Type: text/html; charset=utf-8\r\n\r\n"
cat << HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${HOST} - Printserver Config</title>
<style>
  body { font-family: system-ui, -apple-system, sans-serif; background: #0f172a; color: #e2e8f0; margin: 0; padding: 16px; }
  .wrap { max-width: 680px; margin: 0 auto; }
  h1 { font-size: 1.35rem; margin: 0 0 12px; color: #38bdf8; }
  .card { background: #1e293b; border: 1px solid #334155; border-radius: 8px; padding: 16px; margin-bottom: 16px; }
  h2 { font-size: 1.05rem; margin: 0 0 12px; color: #f8fafc; border-bottom: 1px solid #334155; padding-bottom: 6px; }
  .kv { display: grid; grid-template-columns: 145px 1fr; gap: 6px; font-size: 0.9rem; }
  .kv span:first-child { color: #94a3b8; }
  label { display: block; font-size: 0.85rem; color: #cbd5e1; margin: 10px 0 4px; }
  input[type=text], input[type=password], select {
    width: 100%; box-sizing: border-box; padding: 8px 10px; border-radius: 6px;
    border: 1px solid #475569; background: #0f172a; color: #f8fafc; font-size: 0.95rem;
  }
  .hint { font-size: 0.8rem; color: #94a3b8; margin-top: 4px; }
  .info-box {
    margin-top: 12px; padding: 10px 12px; border-radius: 6px;
    background: #0f172a; border: 1px solid #334155; font-size: 0.85rem; color: #cbd5e1;
  }
  .chk { display: flex; align-items: center; gap: 8px; margin-top: 12px; font-size: 0.9rem; }
  .row { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 14px; }
  button {
    background: #0284c7; color: #fff; border: none; border-radius: 6px; padding: 9px 14px;
    font-size: 0.9rem; font-weight: 600; cursor: pointer;
  }
  button.sec { background: #334155; }
  button.warn { background: #d97706; }
  .msg { padding: 10px 14px; border-radius: 6px; margin-bottom: 14px; font-size: 0.9rem; }
  .ok { background: #064e3b; border: 1px solid #10b981; color: #d1fae5; }
  .err { background: #7f1d1d; border: 1px solid #ef4444; color: #fee2e2; }
</style>
</head>
<body>
<div class="wrap">
  <h1>Alpine Raw Printserver &mdash; ${HOST}</h1>
HTMLEOF

if [ -n "$MSG" ]; then
    printf '<div class="msg %s">%s</div>\n' "$MSG_CLASS" "$(html_escape "$MSG")"
fi

cat << HTMLEOF
  <div class="card">
    <h2>System &amp; Printer Status</h2>
    <div class="kv">
      <span>Raw TCP Port:</span><span><strong>9100</strong> (JetDirect / Socket)</span>
      <span>Active IP:</span><span><strong>${CUR_IP:-None}</strong> (${NET_MODE})</span>
      <span>POS Wi-Fi SSID:</span><span>${CUR_SSID:-Not configured}</span>
      <span>Setup AP SSID:</span><span>${HOST}-Setup (192.168.4.1/24)</span>
      <span>Detected USB:</span><span>${USB_STR}</span>
      <span>Effective Output:</span><span>${RESOLVED_DESC}</span>
    </div>
  </div>

  <div class="card">
    <h2>Printer Protocol &amp; Cutter Mode</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="printer_mode">Command / Cutter Mode (Software-only, no EEPROM writes)</label>
      <select id="printer_mode" name="printer_mode">
        <option value="AUTO" ${SEL_AUTO}>AUTO (0519=Star, 0a5f=ZPL, else ESC/POS)</option>
        <option value="ESCPOS" ${SEL_ESCPOS}>Force ESC/POS (Cut: GS V A 3)</option>
        <option value="STAR" ${SEL_STAR}>Force Star Line Mode (Cut: ESC d 3)</option>
        <option value="ZPL" ${SEL_ZPL}>Force Zebra ZPL (^XA ... ^XZ)</option>
        <option value="EPL" ${SEL_EPL}>Force Zebra EPL2 (N / A / P1)</option>
      </select>
      <label class="chk">
        <input type="checkbox" name="status_receipt" value="1" ${CHK_RECEIPT}>
        Print status receipt / label on boot &amp; USB hotplug
      </label>
      <div class="row">
        <button type="submit" name="action" value="save_printer">Save Printer Config</button>
        <button type="submit" name="action" value="test_print" class="sec">Print Test Receipt / Label</button>
      </div>
    </form>
  </div>

  <div class="card">
    <h2>Wi-Fi &amp; Network Configuration (wlan0)</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="net_mode">Operating Mode</label>
      <select id="net_mode" name="net_mode" onchange="updateNetFields()">
        <option value="DHCP" ${SEL_DHCP}>DHCP Client (Automatic IP in POS Wi-Fi + AP Fallback)</option>
        <option value="STATIC" ${SEL_STATIC}>Static IPv4 Client (Fixed IP in POS Wi-Fi + AP Fallback)</option>
        <option value="AP" ${SEL_AP}>Force Setup Access Point (${HOST}-Setup @ 192.168.4.1/24)</option>
      </select>

      <div id="client_fields">
        <label for="wifi_ssid">POS Wi-Fi SSID</label>
        <input type="text" id="wifi_ssid" name="wifi_ssid" value="${CUR_SSID}">

        <label for="wifi_psk">POS Wi-Fi WPA2 Password</label>
        <input type="password" id="wifi_psk" name="wifi_psk" placeholder="Leave blank to keep current Wi-Fi password">
        <div class="hint">Leave blank when only switching between DHCP and Static IP.</div>
      </div>

      <div id="static_fields">
        <label for="static_ip">Static IP (CIDR notation, e.g. 10.0.0.135/24)</label>
        <input type="text" id="static_ip" name="static_ip" value="${CUR_IP_INPUT}">

        <label for="gateway">Default Gateway &amp; DNS (e.g. 10.0.0.138)</label>
        <input type="text" id="gateway" name="gateway" value="${CUR_GW_INPUT}">
      </div>

      <div id="ap_info" class="info-box" style="display:none;">
        Standalone Hotspot: <strong>${HOST}-Setup</strong> &bull; IP: <strong>192.168.4.1/24</strong> (DHCP .10&ndash;.50)<br>
        WPA2 Password matches the current <strong>root</strong> password.
      </div>

      <div class="row">
        <button type="submit" name="action" value="save_network">Save Wi-Fi &amp; Network</button>
        <button type="submit" name="action" value="apply_network" class="warn">Apply Network Now</button>
        <button type="submit" name="action" value="print_qr" class="sec">Print Setup Wi-Fi QR</button>
      </div>
    </form>
  </div>

  <div class="card">
    <h2>Admin / Root Password (SSH &amp; Web UI)</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="new_root_pw">New Root Password (min. 8 characters)</label>
      <input type="password" id="new_root_pw" name="new_root_pw" placeholder="Enter new root password">
      <div class="row">
        <button type="submit" name="action" value="save_password">Change Root Password</button>
      </div>
    </form>
  </div>
</div>
<script>
function updateNetFields() {
  var m = document.getElementById('net_mode').value;
  document.getElementById('client_fields').style.display = (m === 'AP') ? 'none' : 'block';
  document.getElementById('static_fields').style.display = (m === 'STATIC') ? 'block' : 'none';
  document.getElementById('ap_info').style.display = (m === 'AP') ? 'block' : 'none';
}
updateNetFields();
</script>
</body>
</html>
HTMLEOF
