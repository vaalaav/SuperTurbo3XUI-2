#!/usr/bin/env bash
# Сквозные сценарии модуля 05 на одноразовой машине с systemd (CI-раннер или тестовая VM).
# РАЗРУШИТЕЛЬНО: переустанавливает 3x-ui. Запуск: sudo E2E_DISPOSABLE=1 bash tests/e2e/module05.sh <сценарий>
#   fresh       — чистая установка, повторный запуск, восстановление удалённого API-токена
#   upgrade     — на сервере 3x-ui 3.10.2 с данными; модуль обновляет её с бэкапом и сохраняет данные
#   no-ip-limit — IP Limit и зеркало geo выключены, пароль панели начинается с «-»
#   traffic     — модули 02 (DoH), 05, 07, 08 и реальный трафик через Reality и XHTTP по ссылкам подписки
#   rollback    — сбой модуля 05 посреди настройки: база панели возвращается, ссылки прежние
#   psiphon     — модуль 06 (с переводом устаревшего режима combo): настоящий туннель, маршруты Gemini в Xray
set -euo pipefail

[[ "${E2E_DISPOSABLE:-}" == "1" ]] || { echo "Только для одноразовой машины: задайте E2E_DISPOSABLE=1." >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "Нужен root." >&2; exit 2; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
E2E="${REPO}/tests/e2e"
LOG_DIR="${E2E_LOG_DIR:-/tmp/e2e-logs}"
mkdir -p "$LOG_DIR"
OLD_XUI_TAG="v3.10.2"

step() { echo; echo "=== $(date -u +%H:%M:%S) $*"; }
die()  { echo "ОШИБКА: $*" >&2; exit 1; }

run_module() {
    local mod="$1"
    echo "  ..   $(date -u +%H:%M:%S) модуль ${mod}"
    if ! bash "${REPO}/install.sh" --only "$mod" >"${LOG_DIR}/${mod}.log" 2>&1; then
        tail -n 40 "${LOG_DIR}/${mod}.log" >&2
        die "модуль ${mod} завершился с ошибкой"
    fi
    sed 's/\x1b\[[0-9;]*m//g' "${LOG_DIR}/${mod}.log" | grep -aE '\[(OK|WARN)\]' | cut -c1-160 || true
}

run_module05() {
    local name="$1"
    echo "  ..   $(date -u +%H:%M:%S) модуль 05 (${name})"
    if ! bash "${REPO}/install.sh" --only 05_install_3xui >"${LOG_DIR}/${name}.log" 2>&1; then
        tail -n 40 "${LOG_DIR}/${name}.log" >&2
        [[ -f /var/log/3xui-node-xui-install.log ]] && tail -n 20 /var/log/3xui-node-xui-install.log >&2
        die "модуль 05 завершился с ошибкой (${name})"
    fi
    echo "  ..   $(date -u +%H:%M:%S) модуль 05 (${name}) завершён"
    sed 's/\x1b\[[0-9;]*m//g' "${LOG_DIR}/${name}.log" | grep -aE '\[(OK|WARN|INFO)\]' | cut -c1-160 || true
}

state_get() { grep "^$1=" /etc/3xui-node/state.env | cut -d= -f2-; }

panel_api() {  # $1 — токен, $2 — путь, дальше — аргументы curl
    local tok="$1" path="$2"; shift 2
    # shellcheck source=/dev/null
    source /etc/3xui-node/state.env
    curl -s --max-time 10 -H "Authorization: Bearer ${tok}" "http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}${path}" "$@"
}

scenario_fresh() {
    step "чистая установка"
    bash "${E2E}/fixture.sh" true
    run_module05 fresh
    bash "${E2E}/check.sh"

    step "ручной запуск обновления geo-файлов (как по таймеру)"
    systemctl start 3xui-node-geo-update.service || die "запуск 3xui-node-geo-update завершился ошибкой"
    systemctl is-failed --quiet 3xui-node-geo-update.service && die "юнит 3xui-node-geo-update в состоянии failed"
    echo "  ok   обновление geo-файлов по таймеру отработало"

    step "повторный запуск: установщик не запускается, токен, ключи Reality и ссылки прежние"
    local tok1 mtime1 pub1 links1
    tok1=$(state_get XUI_API_TOKEN)
    pub1=$(state_get REALITY_PUB)
    links1=$(client_links "$tok1")
    mtime1=$(stat -c %Y /var/log/3xui-node-xui-install.log)
    run_module05 rerun
    [[ "$(state_get REALITY_PUB)" == "$pub1" ]] || die "ключи Reality сменились при повторном запуске"
    [[ "$(client_links "$tok1")" == "$links1" ]] || die "ссылки клиента изменились при повторном запуске"
    grep -q "уже установлена" "${LOG_DIR}/rerun.log" || die "при повторном запуске модуль не распознал установленную 3x-ui"
    [[ "$(stat -c %Y /var/log/3xui-node-xui-install.log)" == "$mtime1" ]] || die "установщик запускался повторно"
    [[ "$(state_get XUI_API_TOKEN)" == "$tok1" ]] || die "токен перевыпущен без причины"
    echo "  ok   установщик не запускался; токен, ключи Reality и ссылки прежние"
    bash "${E2E}/check.sh"

    step "токен 3xui-node удалён в панели: модуль выпускает новый с тем же именем"
    local admin_tok id
    # Отдельный токен теста: установочный «install» модуль 05 уже отозвал.
    admin_tok=$(/usr/local/x-ui/x-ui setting -getApiToken -tokenName e2e-admin | awk '/^apiToken:/ {print $2; exit}')
    [[ -n "$admin_tok" ]] || die "не удалось выпустить тестовый токен"
    id=$(panel_api "$admin_tok" /panel/api/setting/apiTokens | jq -r '.obj[] | select(.name == "3xui-node") | .id')
    panel_api "$admin_tok" "/panel/api/setting/apiTokens/delete/${id}" -X POST \
        -H 'Content-Type: application/json' -d '{"expectedScope":"admin"}' | jq -e '.success' >/dev/null \
        || die "не удалось удалить токен через API"
    [[ "$(panel_api "$tok1" /panel/api/server/status -o /dev/null -w '%{http_code}')" == 401 ]] \
        || die "удалённый токен всё ещё принимается (контроль)"
    run_module05 token
    grep -q "отклонён панелью" "${LOG_DIR}/token.log" || die "модуль не заметил отозванный токен"
    [[ "$(state_get XUI_API_TOKEN)" != "$tok1" ]] || die "в state.env остался отозванный токен"
    echo "  ok   выпущен и сохранён новый токен"
    bash "${E2E}/check.sh"
}

# Ссылки клиента для сравнения: без названия профиля; sid панель при каждой выдаче выбирает
# случайно из shortIds инбаунда (3x-ui internal/sub/service.go), поэтому он заменяется на «*».
client_links() {
    panel_api "$1" /panel/api/clients/links/audit_system | jq -r '.obj[]?' | sed -E 's/#.*//; s/([?&])sid=[^&]*/\1sid=*/' | sort
}
inbound_ids() { panel_api "$1" /panel/api/inbounds/list | jq -c '[.obj[] | {id, tag, port}] | sort_by(.id)'; }

scenario_rollback() {
    step "исходная установка"
    bash "${E2E}/fixture.sh" true
    run_module05 rollback-base
    local tok links0 ids0 new_uuid=99999999-2222-4333-8444-555555555555
    tok=$(state_get XUI_API_TOKEN)
    links0=$(client_links "$tok")
    ids0=$(inbound_ids "$tok")
    grep -q "$(state_get CLIENT_UUID)" <<<"$links0" || die "в исходных ссылках нет UUID из state.env"

    step "сбой посреди настройки: в state.env новый UUID, порт 443 занят — Xray не запускается"
    sed -i "s/^CLIENT_UUID=.*/CLIENT_UUID=${new_uuid}/" /etc/3xui-node/state.env
    systemctl stop x-ui
    python3 -c 'import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 443)); s.listen(); time.sleep(900)' &
    local squat=$!
    trap 'kill "$squat" 2>/dev/null || true' EXIT
    for _ in $(seq 1 20); do ss -tln | grep -q ':443 ' && break; sleep 0.25; done
    ss -tln | grep -q ':443 ' || die "не удалось занять порт 443"
    if bash "${REPO}/install.sh" --only 05_install_3xui >"${LOG_DIR}/rollback-fail.log" 2>&1; then
        die "модуль 05 завершился успешно, хотя Xray не мог занять 443"
    fi
    sed 's/\x1b\[[0-9;]*m//g' "${LOG_DIR}/rollback-fail.log" | grep -aE '\[(OK|WARN|ERR)\]|Error|Ошибка' | cut -c1-200 || true
    grep -aq "Xray не запустился после применения конфигурации" "${LOG_DIR}/rollback-fail.log" \
        || die "модуль упал не на запуске Xray — сценарий проверяет не то"
    grep -aq "возвращаю базу панели" "${LOG_DIR}/rollback-fail.log" || die "отката базы не было"
    echo "  ok   модуль 05 упал на запуске Xray и откатил базу"

    step "после отката: панель работает, ссылки и инбаунды прежние"
    [[ "$(panel_api "$tok" /panel/api/server/status -o /dev/null -w '%{http_code}')" == 200 ]] \
        || die "панель не отвечает после отката"
    [[ "$(client_links "$tok")" == "$links0" ]] || die "ссылки изменились несмотря на откат: $(client_links "$tok")"
    [[ "$(inbound_ids "$tok")" == "$ids0" ]] || die "инбаунды пересозданы несмотря на откат: $(inbound_ids "$tok")"
    grep -q "$new_uuid" <<<"$(client_links "$tok")" && die "в ссылках новый UUID — откат не сработал"
    echo "  ok   панель отвечает; ссылки (старый UUID) и инбаунды не изменились"

    step "контроль: порт свободен — тот же запуск проходит и применяет новый UUID"
    kill "$squat"; wait "$squat" 2>/dev/null || true
    trap - EXIT
    run_module05 rollback-retry
    grep -q "$new_uuid" <<<"$(client_links "$(state_get XUI_API_TOKEN)")" || die "новый UUID не применён после освобождения порта"
    echo "  ok   повторный запуск применил новый UUID"
    bash "${E2E}/check.sh"
}

scenario_upgrade() {
    step "на сервере 3x-ui ${OLD_XUI_TAG} с пользовательским инбаундом"
    bash "${E2E}/fixture.sh" true
    local inst old_tok port path
    inst=$(mktemp)
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/MHSanaei/3x-ui/${OLD_XUI_TAG}/install.sh" -o "$inst"
    XUI_NONINTERACTIVE=1 XUI_ENABLE_FAIL2BAN=false bash "$inst" "$OLD_XUI_TAG" </dev/null >"${LOG_DIR}/old-install.log" 2>&1 \
        || { tail -n 30 "${LOG_DIR}/old-install.log" >&2; die "не удалось поставить ${OLD_XUI_TAG}"; }
    rm -f "$inst"
    [[ "$(/usr/local/x-ui/x-ui -v)" == "${OLD_XUI_TAG#v}" ]] || die "ожидалась версия ${OLD_XUI_TAG#v}"
    old_tok=$(/usr/local/x-ui/x-ui setting -getApiToken -tokenName e2e-old | awk '/^apiToken:/ {print $2}')
    port=$(/usr/local/x-ui/x-ui setting -show true | awk '/^port:/ {print $2}')
    path=$(/usr/local/x-ui/x-ui setting -show true | awk '/^webBasePath:/ {print $2}')
    # Установщик последним шагом перезапускает панель, а порт она открывает примерно через секунду.
    local code="000"
    for _ in $(seq 1 60); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}${path}" || true)
        [[ "$code" != "000" ]] && break
        sleep 0.5
    done
    [[ "$code" != "000" ]] || die "старая панель не ответила после установки"
    curl -s --max-time 10 -X POST -H "Authorization: Bearer ${old_tok}" -H 'Content-Type: application/json' \
        "http://127.0.0.1:${port}${path}panel/api/inbounds/add" -d '{"up":0,"down":0,"total":0,"remark":"keep-me",
        "enable":true,"expiryTime":0,"listen":"127.0.0.1","port":30999,"protocol":"vless","tag":"keep-me",
        "settings":"{\"clients\":[],\"decryption\":\"none\",\"fallbacks\":[]}",
        "streamSettings":"{\"network\":\"tcp\",\"security\":\"none\",\"tcpSettings\":{\"header\":{\"type\":\"none\"}}}",
        "sniffing":"{\"enabled\":false}"}' | jq -e '.success' >/dev/null || die "не удалось создать метку keep-me"

    step "модуль 05 обновляет панель"
    run_module05 upgrade
    grep -q "обновляю до" "${LOG_DIR}/upgrade.log" || die "модуль не распознал устаревшую версию"
    local backup
    backup=$(find /root/3xui-node-backups -maxdepth 1 -name 'x-ui-db-*' | sort | tail -n 1)
    [[ -n "$backup" ]] || die "бэкап базы не создан"
    python3 -I -c "import sqlite3, sys; c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True); \
        sys.exit(0 if ('keep-me',) in c.execute('select tag from inbounds').fetchall() else 1)" "${backup}/x-ui/x-ui.db" \
        || die "в бэкапе нет данных старой панели"
    echo "  ok   бэкап ${backup} содержит данные старой панели"
    panel_api "$(state_get XUI_API_TOKEN)" /panel/api/inbounds/list | jq -e '[.obj[].tag] | index("keep-me")' >/dev/null \
        || die "инбаунд keep-me потерян при обновлении"
    echo "  ok   данные старой панели сохранились"
    bash "${E2E}/check.sh"
}

scenario_no_ip_limit() {
    step "IP Limit выключен, пароль начинается с «-»"
    bash "${E2E}/fixture.sh" false '-Kq7!x#P2&m_Z@9w^R+e=' false
    run_module05 no-ip-limit
    bash "${E2E}/check.sh"
}

scenario_psiphon() {
    step "модуль 05, затем модуль 06 в режиме psiphon"
    bash "${E2E}/fixture.sh" true
    run_module05 psiphon-05
    # shellcheck source=lib/common.sh
    source "${REPO}/lib/common.sh"
    # Нода, установленная до удаления WARP, с режимом combo: модуль 06 должен перевести её на psiphon.
    save_var AI_MODE combo
    save_var PSIPHON_REGION ""
    save_var PSIPHON_PORT 1080
    save_var PSIPHON_IP_DETECT false
    echo "  ..   $(date -u +%H:%M:%S) модуль 06 (psiphon)"
    if ! bash "${REPO}/install.sh" --only 06_ai_routing >"${LOG_DIR}/psiphon-06.log" 2>&1; then
        tail -n 40 "${LOG_DIR}/psiphon-06.log" >&2
        die "модуль 06 завершился с ошибкой"
    fi
    echo "  ..   $(date -u +%H:%M:%S) модуль 06 завершён"
    sed 's/\x1b\[[0-9;]*m//g' "${LOG_DIR}/psiphon-06.log" | grep -aE '\[(OK|WARN|INFO)\]' | cut -c1-160 || true

    local pinned running
    pinned=$(sed -n 's/^PSIPHON_IMAGE="\(.*\)"$/\1/p' "${REPO}/modules/06_ai_routing.sh")
    running=$(docker inspect --format '{{.Config.Image}}' vps-psiphon 2>/dev/null || true)
    [[ -n "$pinned" && "$running" == "$pinned" ]] || die "контейнер запущен из «${running}», а закреплён «${pinned}»"
    echo "  ok   контейнер запущен из закреплённого образа ${pinned}"
    grep -qx 'BULK_TEST_MB=0' /etc/default/vps-psiphon \
        || die "замер скорости Psiphon не отключён: $(grep '^BULK_TEST_MB=' /etc/default/vps-psiphon || echo 'BULK_TEST_MB не задан')"
    echo "  ok   замер скорости докачкой отключён (BULK_TEST_MB=0)"
    [[ "$(state_get AI_MODE)" == psiphon ]] || die "устаревший режим combo не переведён в psiphon (AI_MODE=$(state_get AI_MODE))"
    echo "  ok   устаревший режим combo переведён в psiphon"
    [[ "$(state_get PSIPHON_STATUS)" == ok ]] || die "PSIPHON_STATUS=$(state_get PSIPHON_STATUS), ожидался ok"
    systemctl is-active --quiet vps-psiphon || die "служба vps-psiphon не активна"
    local direct_ip tunnel_ip
    direct_ip=$(curl -4 -fsS --max-time 15 https://api.ipify.org || true)
    tunnel_ip=$(curl -4 -fsS --max-time 20 --socks5-hostname 127.0.0.1:1080 https://api.ipify.org || true)
    [[ -n "$tunnel_ip" && "$tunnel_ip" != "$direct_ip" ]] || die "туннель не выводит трафик (напрямую ${direct_ip:-?}, через Psiphon ${tunnel_ip:-нет})"
    echo "  ok   туннель Psiphon работает: напрямую ${direct_ip}, через Psiphon ${tunnel_ip}"
    ss -tln | grep -qE '(0\.0\.0\.0|\*|\[::\]):1080\b' && die "SOCKS5 Psiphon опубликован не только на loopback"
    echo "  ok   SOCKS5 Psiphon только на 127.0.0.1"

    local tpl
    tpl=$(panel_api "$(state_get XUI_API_TOKEN)" /panel/api/xray/ -X POST | jq -r '.obj | (fromjson? // .) | .xraySetting | (fromjson? // .)')
    jq -e '.outbounds[] | select(.tag == "psiphon-out") | .settings == {"servers": [{"address": "127.0.0.1", "port": 1080}]}' <<<"$tpl" >/dev/null \
        || die "в шаблоне нет корректного аутбаунда psiphon-out"
    jq -e '[.routing.rules[] | select(.outboundTag == "psiphon-out" and .network == "tcp")] | length == 1' <<<"$tpl" >/dev/null \
        || die "нет правила Gemini → psiphon-out"
    echo "  ok   аутбаунд psiphon-out и маршрут Gemini в шаблоне Xray"
    bash "${E2E}/check.sh"

    step "режим AI none: модуль 06 снимает маршруты Psiphon"
    save_var AI_MODE none
    bash "${REPO}/install.sh" --only 06_ai_routing >"${LOG_DIR}/psiphon-none.log" 2>&1 \
        || { tail -n 30 "${LOG_DIR}/psiphon-none.log" >&2; die "модуль 06 (none) завершился с ошибкой"; }
    tpl=$(panel_api "$(state_get XUI_API_TOKEN)" /panel/api/xray/ -X POST | jq -r '.obj | (fromjson? // .) | .xraySetting | (fromjson? // .)')
    jq -e '([.outbounds[] | select(.tag == "psiphon-out")] | length == 0)
           and ([.routing.rules[] | select((.domain // []) | index("geosite:google-deepmind"))] | length == 0)' <<<"$tpl" >/dev/null \
        || die "после режима none в шаблоне остались маршруты Psiphon"
    echo "  ok   маршруты Psiphon сняты"
    bash "${E2E}/check.sh"
}

# Результат модуля 04 без Let's Encrypt: самоподписанный сертификат домена и сайт-заглушка.
emulate_module04() {
    mkdir -p "/etc/nginx/ssl/${DOMAIN}" /var/www/html /var/www/masksite /var/cache/nginx/html_cache /etc/nginx/conf.d/node-ext
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=${DOMAIN}" \
        -addext "subjectAltName=DNS:${DOMAIN}" \
        -keyout "/etc/nginx/ssl/${DOMAIN}/privkey.pem" -out "/etc/nginx/ssl/${DOMAIN}/fullchain.pem" 2>/dev/null
    echo '<!doctype html><title>mask</title><h1>mask-site</h1>' > /var/www/masksite/index.html
    echo '<!doctype html><title>404</title>' > /var/www/html/404.html
    chown -R www-data:www-data /var/www /var/cache/nginx
}

xray_bin() { find /usr/local/x-ui/bin -maxdepth 1 -name 'xray-linux-*' -type f | head -n 1; }

# Запрос через временный клиент Xray по ссылке; $1 — ссылка, $2 — URL, $3 — ожидание ok|fail,
# $4 — подпись для вывода. Вызывается напрямую, не в $(…): die должен завершать весь сценарий.
probe_link() {
    local link="$1" url="$2" expect="$3" label="${4:-}" res pin
    pin=$(openssl x509 -in "/etc/nginx/ssl/${DOMAIN}/fullchain.pem" -outform der | sha256sum | cut -d' ' -f1)
    res=$(python3 "${REPO}/lib/xray_client.py" probe --xray "$(xray_bin)" --link "$link" --url "$url" \
          --pin-sha256 "$pin" --resolve "${DOMAIN}:127.0.0.1" || true)
    if [[ "$(jq -r .ok <<<"$res")" == "true" ]]; then
        [[ "$expect" == ok ]] || die "запрос ${url} прошёл, хотя должен был быть заблокирован: ${res}"
    else
        [[ "$expect" == fail ]] || die "запрос ${url} через ${link%%\?*} не прошёл: ${res}"
    fi
    [[ -z "$label" ]] || echo "  ..   ${label}: ${res}"
}

# Две ссылки vless:// совпадают без учёта порядка параметров и названия профиля после «#».
# sid панель выбирает случайно из shortIds инбаунда: он должен быть одним из SHORT_ID_1/SHORT_ID_2.
same_link() {
    SIDS="$(state_get SHORT_ID_1) $(state_get SHORT_ID_2)" python3 - "$1" "$2" <<'PY'
import os, sys, urllib.parse as up
a, b = (up.urlsplit(x.strip()) for x in sys.argv[1:3])
sids = set(os.environ["SIDS"].split())
def key(u):
    q = dict(up.parse_qsl(u.query))
    sid = q.pop("sid", None)
    return (u.scheme, u.netloc, u.path, sorted(q.items()), sid is None or sid in sids)
if key(a) != key(b) or not key(a)[-1]:
    print(f"  ..   подписка: {sys.argv[1]}\n  ..   файл:     {sys.argv[2]}", file=sys.stderr)
    sys.exit(1)
PY
}

scenario_traffic() {
    step "модули 02 (DoH через dnscrypt-proxy), 04 (эмуляция: самоподписанный сертификат), 05, 07"
    bash "${E2E}/fixture.sh" true
    # shellcheck source=lib/common.sh
    source "${REPO}/lib/common.sh"
    load_state
    # Системный DoH: дальше весь сценарий (geo-файлы, трафик) резолвит через него.
    save_var SYSTEM_DNS_MODE doh
    save_var MASK_TEMPLATE cloud-storage
    save_var REVERSE_PROXY_URL ""
    # Служба прежних версий проекта (cloudflared proxy-dns) должна быть убрана модулем 02.
    printf '[Service]\nExecStart=/usr/local/bin/cloudflared proxy-dns\n' > /etc/systemd/system/cloudflared-doh.service
    install -m 755 /bin/true /usr/local/bin/cloudflared
    run_module 02_system_tuning
    [[ ! -e /etc/systemd/system/cloudflared-doh.service && ! -e /usr/local/bin/cloudflared ]] \
        || die "прежняя служба cloudflared-doh не удалена"
    echo "  ok   прежняя служба cloudflared-doh удалена"
    grep -aq "Системный DoH (dnscrypt-proxy) активен" "${LOG_DIR}/02_system_tuning.log" \
        || die "DoH не включился — модуль 02 откатился на DoT"
    systemctl is-active --quiet 3xui-node-doh.service || die "служба 3xui-node-doh не активна"
    dig +short +time=3 @127.0.0.1 -p 5053 www.gstatic.com | grep -q . || die "DoH-прокси не отвечает на 127.0.0.1:5053"
    # В одном из четырёх прогонов CI проверка сразу после модуля 02 не увидела 127.0.0.1:5053
    # (причина не установлена, диагностики тогда не было). Ждём до 10 с и сообщаем, если ждали.
    local w
    for w in $(seq 0 10); do resolvectl dns 2>/dev/null | grep -q '127.0.0.1:5053' && break; sleep 1; done
    (( w == 0 )) || echo "  ..   systemd-resolved показал 127.0.0.1:5053 через ${w} с" >&2
    if ! resolvectl dns 2>/dev/null | grep -q '127.0.0.1:5053'; then
        resolvectl status 2>&1 | head -30 >&2; ls -la /etc/systemd/resolved.conf.d/ >&2; cat /etc/systemd/resolved.conf.d/*.conf >&2
        die "systemd-resolved не использует 127.0.0.1:5053"
    fi
    if ss -tulpn | grep -q '127.0.2.1:53'; then die "пакетный сокет dnscrypt-proxy (127.0.2.1:53) не отключён"; fi
    echo "  ok   DoH: dnscrypt-proxy отвечает на 127.0.0.1:5053, systemd-resolved идёт через него"
    emulate_module04
    run_module05 traffic-05
    run_module 07_nginx_config
    grep -q "^127.0.0.1 ${DOMAIN}\$" /etc/hosts || echo "127.0.0.1 ${DOMAIN}" >> /etc/hosts

    step "подписка, как её получает клиент: 443 → Reality → nginx → сервер подписки"
    load_state
    local sub sub_json links reality xhttp
    sub=$(curl -fsS --max-time 15 --cacert "/etc/nginx/ssl/${DOMAIN}/fullchain.pem" \
          --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/${SUB_PATH}/${SUB_ID}") || die "подписка недоступна через 443"
    # Подписка 3x-ui по умолчанию в base64; если шифрование подписки выключено — открытым текстом.
    links=$(base64 -d <<<"$sub" 2>/dev/null) || links="$sub"
    reality=$(grep -m1 'type=tcp' <<<"$links" || true)
    xhttp=$(grep -m1 'type=xhttp' <<<"$links" || true)
    [[ -n "$reality" && -n "$xhttp" ]] || die "в подписке нет обеих ссылок: ${links}"
    echo "  ok   подписка отдаёт ссылки Reality и XHTTP"

    [[ -n "${SUB_JSON_PATH:-}" ]] || die "SUB_JSON_PATH не задан в state.env"
    sub_json=$(curl -fsS --max-time 15 --cacert "/etc/nginx/ssl/${DOMAIN}/fullchain.pem" \
          --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/${SUB_JSON_PATH}/${SUB_ID}") || die "JSON-подписка недоступна через 443"
    jq -e 'type == "array" and length >= 2' <<<"$sub_json" >/dev/null || die "JSON-подписка не содержит оба профиля: ${sub_json}"
    if grep -q 'ru-available-only-inside' <<<"$sub_json"; then
        die "JSON-подписка содержит нестандартный тег ru-available-only-inside"
    fi
    echo "  ok   JSON-подписка отдаёт валидные профили без нестандартных geo-категорий"

    step "трафик через оба транспорта"
    probe_link "$reality" https://www.gstatic.com/generate_204 ok "Reality"
    echo "  ok   Reality (443 → Xray) пропускает трафик"
    probe_link "$xhttp" https://www.gstatic.com/generate_204 ok "XHTTP"
    echo "  ok   XHTTP (443 → Reality → nginx HTTP/2 → Xray 11443) пропускает трафик"

    step "контроли"
    curl -fsS -o /dev/null --max-time 15 https://ya.ru || die "контроль: ya.ru недоступен напрямую с машины — проверка блокировки невозможна"
    probe_link "$reality" https://ya.ru fail "РФ через Reality"
    echo "  ok   трафик в РФ блокируется (напрямую ya.ru доступен)"
    local bad_uuid="${reality/${CLIENT_UUID}/99999999-2222-4333-8444-555555555555}"
    [[ "$bad_uuid" != "$reality" ]] || die "в ссылке Reality нет UUID ${CLIENT_UUID}"
    probe_link "$bad_uuid" https://www.gstatic.com/generate_204 fail "чужой UUID"
    echo "  ok   чужой UUID не пропускается"

    step "модуль 08: ссылки в файле учётных данных и сквозная проверка my3xui audit"
    run_module 08_cli_and_audit
    local f=/root/vps-credentials.txt
    # Сравнение без названия профиля после «#»: оно может отличаться у подписки и панели.
    # Ссылки сравниваются по смыслу: sid панель выбирает случайно при каждой выдаче.
    same_link "$reality" "$(grep -a -A1 '^\[Reality\]' "$f" | tail -n 1)" || die "в ${f} не та ссылка Reality, что в подписке"
    same_link "$xhttp" "$(grep -a -A1 '^\[XHTTP\]' "$f" | tail -n 1)" || die "в ${f} не та ссылка XHTTP, что в подписке"
    [[ "$(stat -c %a "$f")" == 600 ]] || die "${f} не с правами 600"
    echo "  ok   ${f}: ссылки совпадают с подпиской, права 600"
    local audit
    audit=$(my3xui audit 2>&1 | sed 's/\x1b\[[0-9;]*m//g')
    grep -a 'VPN ' <<<"$audit" | sed 's/^/  ..   /'
    grep -aq 'VPN Reality: трафик проходит' <<<"$audit" || die "my3xui audit: Reality не прошёл"
    grep -aq 'VPN XHTTP.*: трафик проходит' <<<"$audit" || die "my3xui audit: XHTTP не прошёл"
    if grep -aq 'трафик не проходит' <<<"$audit"; then die "my3xui audit сообщил об отказе VPN"; fi
    echo "  ok   my3xui audit проверяет оба профиля по ссылкам панели"

    step "счётчики трафика панели"
    # Панель опрашивает статистику Xray каждые 5 с, и первый опрос после рестарта Xray только
    # запоминает базовые значения (3x-ui internal/xray/api.go, GetTraffic): трафик, прошедший до него,
    # не учитывается. Поэтому трафик генерируется заново на каждой попытке.
    local counters i
    for i in $(seq 1 6); do
        probe_link "$reality" https://www.gstatic.com/generate_204 ok >/dev/null
        probe_link "$xhttp" https://www.gstatic.com/generate_204 ok >/dev/null
        sleep 7
        counters=$(panel_api "$(state_get XUI_API_TOKEN)" /panel/api/inbounds/list | jq -c '[.obj[] | {tag, up, down}]')
        jq -e 'length == 2 and all(.up > 0 and .down > 0)' <<<"$counters" >/dev/null && break
    done
    echo "  ..   ${counters}"
    jq -e 'length == 2 and all(.up > 0 and .down > 0)' <<<"$counters" >/dev/null \
        || die "панель не учла трафик на обоих инбаундах (${i} попыток)"
    echo "  ok   панель учла трафик на обоих инбаундах"
}

case "${1:-}" in
    fresh)       scenario_fresh ;;
    upgrade)     scenario_upgrade ;;
    no-ip-limit) scenario_no_ip_limit ;;
    psiphon)     scenario_psiphon ;;
    traffic)     scenario_traffic ;;
    rollback)    scenario_rollback ;;
    *) echo "Сценарий: fresh | upgrade | no-ip-limit | psiphon | traffic | rollback" >&2; exit 2 ;;
esac
echo; echo "=== сценарий ${1} пройден"
