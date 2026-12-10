#!/bin/sh
# Druckt Wi-Fi-QR-Code als monochrome 1-Bit ESC/POS Rastergrafik (GS v 0)
[ -r /etc/wpa_supplicant/ap.conf ] || exit 0
w=0
while [ ! -c /dev/usb/lp0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done
[ -c /dev/usb/lp0 ] || exit 0
if [ "${1:-}" != "--force" ] && [ -f /tmp/ap-qr-printed ]; then
    exit 0
fi

WAS_RUNNING=0
if pgrep -x socat >/dev/null 2>&1 || rc-service rawprint status >/dev/null 2>&1; then
    WAS_RUNNING=1
    rc-service rawprint stop >/dev/null 2>&1 || true
    rc-service rawprint zap >/dev/null 2>&1 || true
    killall socat >/dev/null 2>&1 || true
    sleep 1
fi

HEX_STREAM=$(awk -F'"' '
function bxor(a, b,   r, p) {
    r = 0; p = 1
    while (a > 0 || b > 0) {
        if ((a % 2) != (b % 2)) r += p
        a = int(a / 2); b = int(b / 2); p *= 2
    }
    return r
}
function gf_mul(a, b,   r) {
    r = 0
    while (b > 0) {
        if (b % 2 == 1) r = bxor(r, a)
        a *= 2
        if (a >= 256) a = bxor(a, 285)
        b = int(b / 2)
    }
    return r
}
function set_mod(r, c, v) {
    if (r >= 0 && r < sz && c >= 0 && c < sz) {
        mod[r, c] = v ? 1 : 0
        func_m[r, c] = 1
    }
}
function finder(tr, tc,   dr, dc, v) {
    for (dr = -1; dr <= 7; dr++)
        for (dc = -1; dc <= 7; dc++) {
            v = (dr >= 0 && dr <= 6 && (dc == 0 || dc == 6)) ||
                (dc >= 0 && dc <= 6 && (dr == 0 || dr == 6)) ||
                (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4)
            set_mod(tr + dr, tc + dc, v)
        }
}
function align(cr, cc,   dr, dc, v) {
    for (dr = -2; dr <= 2; dr++)
        for (dc = -2; dc <= 2; dc++) {
            v = (dr == -2 || dr == 2 || dc == -2 || dc == 2 || (dr == 0 && dc == 0))
            set_mod(cr + dr, cc + dc, v)
        }
}
function emit_byte(b) {
    printf "\\x%02x", b
}
function emit_str(str,   k, c) {
    for (k = 1; k <= length(str); k++) {
        emit_byte(ord[substr(str, k, 1)])
    }
}
BEGIN {
    pow2[0] = 1
    for (i = 1; i <= 8; i++) pow2[i] = pow2[i - 1] * 2
    for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i
}
/ssid=/ { ssid = $2 }
/psk=/  { psk  = $2 }
END {
    if (ssid == "") exit
    es = ssid; gsub(/[\\;:" ]/, "\\&", es)
    ep = psk;  gsub(/[\\;:" ]/, "\\&", ep)
    pay = "WIFI:T:WPA;S:" es ";P:" ep ";;"
    n = length(pay)
    if (n > 53) { pay = substr(pay, 1, 53); n = 53 }
    sz = 29

    bits = "0100"
    for (b = 7; b >= 0; b--) bits = bits (int(n / pow2[b]) % 2)
    for (i = 1; i <= n; i++) {
        v = ord[substr(pay, i, 1)]
        for (b = 7; b >= 0; b--) bits = bits (int(v / pow2[b]) % 2)
    }
    bits = bits "0000"
    while (length(bits) % 8 != 0) bits = bits "0"
    pad_idx = 0
    while (length(bits) < 55 * 8) {
        bits = bits (pad_idx % 2 == 0 ? "11101100" : "00010001")
        pad_idx++
    }
    for (i = 0; i < 55; i++) {
        v = 0
        for (b = 0; b < 8; b++) v = v * 2 + substr(bits, i * 8 + b + 1, 1)
        dcw[i] = v
    }

    gen[0] = 1; gdeg = 0; alpha = 1
    for (i = 0; i < 15; i++) {
        for (j = gdeg; j >= 0; j--) {
            gen[j + 1] = bxor(gen[j + 1], gen[j])
            gen[j] = gf_mul(gen[j], alpha)
        }
        gdeg++
        alpha = gf_mul(alpha, 2)
    }
    for (i = 0; i < 15; i++) rem[i] = 0
    for (i = 0; i < 55; i++) {
        f = bxor(dcw[i], rem[0])
        for (j = 0; j < 14; j++) rem[j] = rem[j + 1]
        rem[14] = 0
        for (j = 0; j < 15; j++) rem[j] = bxor(rem[j], gf_mul(gen[14 - j], f))
    }
    for (i = 0; i < 55; i++) cw[i] = dcw[i]
    for (i = 0; i < 15; i++) cw[55 + i] = rem[i]

    finder(0, 0); finder(0, sz - 7); finder(sz - 7, 0)
    align(22, 22)
    for (i = 8; i < sz - 8; i++) {
        set_mod(6, i, i % 2 == 0)
        set_mod(i, 6, i % 2 == 0)
    }
    set_mod(sz - 8, 8, 1)
    for (i = 0; i <= 8; i++) {
        if (i != 6) { func_m[8, i] = 1; func_m[i, 8] = 1 }
    }
    for (i = 0; i < 8; i++) func_m[8, sz - 1 - i] = 1
    for (i = 0; i < 7; i++) func_m[sz - 1 - i, 8] = 1

    all_bits = ""
    for (i = 0; i < 70; i++)
        for (b = 7; b >= 0; b--) all_bits = all_bits (int(cw[i] / pow2[b]) % 2)
    bi = 1; dir = -1; col = sz - 1
    while (col > 0) {
        if (col == 6) col--
        row = (dir == -1) ? sz - 1 : 0
        while (row >= 0 && row < sz) {
            for (dx = 0; dx <= 1; dx++) {
                c = col - dx
                if (!func_m[row, c]) {
                    bit = (bi <= length(all_bits)) ? substr(all_bits, bi, 1) + 0 : 0
                    bi++
                    if ((row + c) % 2 == 0) bit = 1 - bit
                    mod[row, c] = bit
                }
            }
            row += dir
        }
        dir = -dir; col -= 2
    }

    fmt = "111011111000100"
    for (i = 0; i < 6; i++)  { b = substr(fmt, i + 1, 1) + 0; mod[8, i] = b; mod[sz - 1 - i, 8] = b }
    mod[8, 7] = substr(fmt, 7, 1) + 0;  mod[sz - 7, 8] = mod[8, 7]
    mod[8, 8] = substr(fmt, 8, 1) + 0;  mod[8, sz - 8] = mod[8, 8]
    mod[7, 8] = substr(fmt, 9, 1) + 0;  mod[8, sz - 7] = mod[7, 8]
    for (i = 0; i < 6; i++)  { b = substr(fmt, 10 + i, 1) + 0; mod[5 - i, 8] = b; mod[8, sz - 6 + i] = b }

    # 8 Pixel pro Modul -> 33 Module = 264 px = exakt 33 Bytes Breite, 264 px Hoehe
    scale = 8; qz = 2
    tot_mod = sz + 2 * qz
    w_bytes = tot_mod
    h_px = tot_mod * scale

    # ESC @ | ESC a 1 | Titel
    emit_byte(27); emit_byte(64)
    emit_byte(27); emit_byte(97); emit_byte(1)
    emit_str("piprint Setup-AP")
    emit_byte(13); emit_byte(10); emit_byte(13); emit_byte(10)

    # GS v 0 0 xL xH yL yH (1-Bit-Monochrom-Raster)
    emit_byte(29); emit_byte(118); emit_byte(48); emit_byte(0)
    emit_byte(w_bytes % 256); emit_byte(int(w_bytes / 256))
    emit_byte(h_px % 256);    emit_byte(int(h_px / 256))

    for (mr = -qz; mr < sz + qz; mr++) {
        # Da scale=8 exakt 1 Byte pro Modul ist: dunkles Modul = 0xFF (8 schwarze Pixel), helles Modul = 0x00 (8 weisse Pixel)
        for (mc = -qz; mc < sz + qz; mc++) {
            dark = (mr >= 0 && mr < sz && mc >= 0 && mc < sz && mod[mr, mc] == 1)
            row_vals[mc + qz] = dark ? 255 : 0
        }
        for (s = 0; s < scale; s++) {
            for (bi2 = 0; bi2 < w_bytes; bi2++) emit_byte(row_vals[bi2])
        }
    }

    # ESC a 0 | Zugangsdaten | GS V 2 0 (Schnitt)
    emit_byte(13); emit_byte(10)
    emit_byte(27); emit_byte(97); emit_byte(0)
    emit_str("WLAN: " ssid)
    emit_byte(13); emit_byte(10)
    emit_str("Pass: " psk)
    emit_byte(13); emit_byte(10)
    emit_str("Web:  http://192.168.4.1")
    emit_byte(13); emit_byte(10); emit_byte(13); emit_byte(10); emit_byte(13); emit_byte(10); emit_byte(13); emit_byte(10)
    emit_byte(29); emit_byte(86); emit_byte(66); emit_byte(3)
}
' /etc/wpa_supplicant/ap.conf)

if [ -n "$HEX_STREAM" ]; then
    printf '%b' "$HEX_STREAM" > /tmp/qr.bin
    if [ -s /tmp/qr.bin ] && cat /tmp/qr.bin > /dev/usb/lp0 2>/dev/null; then
        touch /tmp/ap-qr-printed
    fi
    rm -f /tmp/qr.bin
fi

if [ "$WAS_RUNNING" -eq 1 ]; then
    rc-service rawprint start >/dev/null 2>&1 || true
fi
