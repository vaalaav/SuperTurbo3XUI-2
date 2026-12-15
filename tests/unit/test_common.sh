#!/usr/bin/env bash
# Модульные тесты lib/common.sh и формы вызова xui_api.py в модулях.
# Запуск: bash tests/unit/test_common.sh  (root не нужен: STATE_DIR подменяется на временный каталог)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO}/lib/common.sh"
set +e   # common.sh включает -e; ниже ошибки проверяются явно

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
STATE_DIR="$TMP/state"; STATE_FILE="$STATE_DIR/state.env"; BACKUP_ROOT="$TMP/backups"; LOG_FILE="$TMP/log"

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL $1"; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
check_not() { local name="$1"; shift; if "$@"; then bad "$name"; else ok "$name"; fi; }

echo "version_ge"
check     "3.11.0 >= 3.11.0"           version_ge 3.11.0 3.11.0
check     "v3.12.1 >= 3.11.0"          version_ge v3.12.1 3.11.0
check     "3.11.10 >= 3.11.9 (не строковое сравнение)" version_ge 3.11.10 3.11.9
check_not "3.10.2 < 3.11.0"            version_ge 3.10.2 3.11.0
check_not "3.9.0 < 3.11.0 (не строковое сравнение)" version_ge 3.9.0 3.11.0
check_not "пустая версия не проходит"  version_ge "" 3.11.0

echo "validate_xui_version (вызывает log_err и выходит)"
v() { ( validate_xui_version "$1" ) >/dev/null 2>&1; }
check     "latest принимается"         v latest
check     "v3.11.0 принимается"        v v3.11.0
check     "v3.12.0 принимается"        v v3.12.0
for bad_tag in v3.10.2 3.11.0 v3.11 "v3.11.0; rm -rf /"; do
    check_not "«${bad_tag}» отклоняется" v "$bad_tag"
done

echo "xui_install_action (выбор действия модуля 05: install/upgrade/downgrade/keep)"
check "пустая CUR_XUI + latest -> install"        test "$(xui_install_action "" latest)" == "install"
check "пустая CUR_XUI + v3.12.0 -> install"       test "$(xui_install_action "" v3.12.0)" == "install"
check "3.10.2 + latest -> upgrade"                test "$(xui_install_action 3.10.2 latest)" == "upgrade"
check "3.10.2 + v3.12.0 -> upgrade"               test "$(xui_install_action 3.10.2 v3.12.0)" == "upgrade"
check "3.11.0 + latest -> keep"                   test "$(xui_install_action 3.11.0 latest)" == "keep"
check "3.12.0 + latest -> keep"                   test "$(xui_install_action 3.12.0 latest)" == "keep"
check "3.12.0 + v3.12.0 -> keep"                  test "$(xui_install_action 3.12.0 v3.12.0)" == "keep"
check "3.11.0 + v3.12.0 -> upgrade"               test "$(xui_install_action 3.11.0 v3.12.0)" == "upgrade"
check "3.12.0 + v3.11.0 -> downgrade"             test "$(xui_install_action 3.12.0 v3.11.0)" == "downgrade"

echo "resolve_latest_xui_version (определение последнего релиза 3x-ui)"
CURL_MOCK="$TMP/curl_mock"
mkdir -p "$CURL_MOCK"
cat <<'EOF' > "$CURL_MOCK/curl"
#!/usr/bin/env bash
case "$*" in
    *"github.com/MHSanaei/3x-ui/releases/latest"*)
        if [[ "${MOCK_REDIRECT_FAIL:-false}" == "true" ]]; then
            printf 'https://github.com/MHSanaei/3x-ui/releases/latest'
        else
            printf '%s' "${MOCK_REDIRECT_URL:-https://github.com/MHSanaei/3x-ui/releases/tag/v3.12.0}"
        fi
        ;;
    *"api.github.com/repos/MHSanaei/3x-ui/releases/latest"*)
        printf '%s\n' "${MOCK_API_JSON:-{\"tag_name\":\"v3.12.1\"}}"
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$CURL_MOCK/curl"
r_tag=$(env PATH="$CURL_MOCK:$PATH" bash -c 'source "$1/lib/common.sh"; resolve_latest_xui_version' _ "$REPO")
check "редирект releases/latest возвращает v3.12.0" test "$r_tag" == "v3.12.0"
r_api=$(env PATH="$CURL_MOCK:$PATH" MOCK_REDIRECT_FAIL=true bash -c 'source "$1/lib/common.sh"; resolve_latest_xui_version' _ "$REPO")
check "запасной путь через GitHub API возвращает v3.12.1" test "$r_api" == "v3.12.1"
check_not "версия ниже 3.11.0 отклоняется" \
    env PATH="$CURL_MOCK:$PATH" MOCK_REDIRECT_URL="https://github.com/MHSanaei/3x-ui/releases/tag/v3.10.2" \
    bash -c 'source "$1/lib/common.sh"; resolve_latest_xui_version >/dev/null 2>&1' _ "$REPO"
check_not "пустой ответ без тега завершается ошибкой" \
    env PATH="$CURL_MOCK:$PATH" MOCK_REDIRECT_FAIL=true MOCK_API_JSON="{}" \
    bash -c 'source "$1/lib/common.sh"; resolve_latest_xui_version >/dev/null 2>&1' _ "$REPO"

echo "save_var / load_state: значения со спецсимволами переживают запись и чтение"
pw='-Kq7!x#P2&m_Z@9w^R+e= $(touch '"$TMP"'/pwned) `id`'
save_var PANEL_PASS "$pw"
save_var XUI_API_TOKEN "tok1"
save_var XUI_API_TOKEN "tok2"
unset PANEL_PASS XUI_API_TOKEN
load_state
check     "пароль восстановлен байт в байт" test "$PANEL_PASS" == "$pw"
check_not "подстановки в пароле не исполнялись" test -e "$TMP/pwned"
check     "повторный save_var заменяет значение" test "$XUI_API_TOKEN" == "tok2"
check     "ключ записан один раз" test "$(grep -c '^XUI_API_TOKEN=' "$STATE_FILE")" -eq 1
check     "state.env с правами 600" test "$(stat -c %a "$STATE_FILE")" == 600

echo "вызовы xui_api.py в модулях: только --опция=значение"
# Значение, начинающееся с «-» (ключ Reality, пароль), argparse иначе принимает за новую опцию.
# Проверяются только строки внутри вызова xui_api.py (до первой строки без «\» в конце).
offenders=$(awk '
    /lib\/xui_api\.py/ { inside = 1 }
    inside && /^[[:space:]]+--[a-z0-9-]+ "/ { print FILENAME ":" FNR ": " $0 }
    inside && !/\\$/ { inside = 0 }
' "$REPO"/modules/05_install_3xui.sh "$REPO"/modules/06_ai_routing.sh "$REPO"/cli/my3xui)
calls=$(grep -c 'lib/xui_api.py' "$REPO"/modules/05_install_3xui.sh "$REPO"/modules/06_ai_routing.sh "$REPO"/cli/my3xui | awk -F: '{s += $2} END {print s}')
check     "найдены вызовы xui_api.py (контроль, что проверка что-то смотрит)" test "$calls" -ge 4
check     "нет формы «--опция \"значение\"»" test -z "$offenders"
[[ -z "$offenders" ]] || echo "$offenders"

echo "my3xui security (CrowdSec enable/disable и выборочное удаление блокировок)"
MOCK_BIN="$TMP/bin"
MOCK_LOG="$TMP/mock.log"
MOCK_STATE="$TMP/mock_cs_active"
mkdir -p "$MOCK_BIN"
echo "active" > "$MOCK_STATE"
: > "$MOCK_LOG"

cat <<EOF > "$MOCK_BIN/systemctl"
#!/usr/bin/env bash
echo "systemctl \$*" >> "$MOCK_LOG"
case "\$1" in
    is-active)
        if [[ "\${2:-}" == "--quiet" ]]; then
            [[ "\$(cat "$MOCK_STATE")" == "active" ]]
            exit \$?
        fi
        cat "$MOCK_STATE"
        ;;
    is-enabled)
        [[ "\$(cat "$MOCK_STATE")" == "active" ]] && echo "enabled" || echo "disabled"
        ;;
    list-unit-files)
        echo "crowdsec.service enabled"
        echo "crowdsec-firewall-bouncer.service enabled"
        ;;
    enable)
        echo "active" > "$MOCK_STATE"
        ;;
    disable)
        echo "inactive" > "$MOCK_STATE"
        ;;
esac
EOF

cat <<EOF > "$MOCK_BIN/cscli"
#!/usr/bin/env bash
echo "cscli \$*" >> "$MOCK_LOG"
if [[ "\$1 \$2 \$3" == "decisions list -o" && "\$4" == "json" ]]; then
    cat <<'JSON'
[{"id":1,"scenario":"crowdsecurity/ssh-bf","decisions":[{"id":42,"value":"185.220.101.5","type":"ban","duration":"3h","scenario":"crowdsecurity/ssh-bf"},{"id":43,"value":"45.155.205.91","type":"ban","duration":"2h","scenario":"crowdsecurity/http-probing"}]},{"id":2,"scenario":"manual","decisions":[{"id":44,"value":"91.240.118.0/24","type":"ban","duration":"1h"}]}]
JSON
elif [[ "\$1 \$2" == "decisions list" ]]; then
    echo "ID 42 185.220.101.5 ban"
elif [[ "\$1 \$2" == "decisions delete" ]]; then
    echo "INFO 1 decision(s) deleted"
fi
EOF

cat <<EOF > "$MOCK_BIN/nft"
#!/usr/bin/env bash
echo "nft \$*" >> "$MOCK_LOG"
case "\$*" in
    "list table inet antiscan")
        exit 0
        ;;
    "list set inet antiscan scanners_v4")
        cat <<'NFT'
table inet antiscan {
	set scanners_v4 {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { 5.61.16.0/21, 5.143.224.100-5.143.224.107,
			     37.9.13.54, 37.9.13.84,
			     45.91.64.0/24 }
	}
}
NFT
        ;;
    "list chain inet antiscan prerouting")
        echo "		ip saddr @scanners_v4 counter packets 17 bytes 800 drop"
        ;;
esac
exit 0
EOF

cat <<'EOF' > "$MOCK_BIN/ufw"
#!/usr/bin/env bash
echo "Status: active"
EOF

cat <<'EOF' > "$MOCK_BIN/fail2ban-client"
#!/usr/bin/env bash
echo "Currently banned: 0"
EOF

chmod +x "$MOCK_BIN"/*

TEST_CLI="$TMP/my3xui"
sed -e 's|^\[\[ \$EUID -eq 0 \]\].*|true|' \
    -e "s|^STATE_FILE=.*|STATE_FILE=\"${STATE_FILE}\"|" \
    -e "s|^INSTALL_DIR=.*|INSTALL_DIR=\"${REPO}\"|" \
    "${REPO}/cli/my3xui" > "$TEST_CLI"
chmod +x "$TEST_CLI"

save_var ENABLE_CROWDSEC "true"

run_test_cli() {
    env PATH="$MOCK_BIN:$PATH" STATE_DIR="$STATE_DIR" STATE_FILE="$STATE_FILE" \
        BACKUP_ROOT="$BACKUP_ROOT" LOG_FILE="$LOG_FILE" "$TEST_CLI" "$@"
}

sec_on=$(run_test_cli security)
check "security показывает ВКЛЮЧЁН при активном CrowdSec" grep -q "ВКЛЮЧЁН" <<<"$sec_on"
check "security точно считает элементы scanners_v4 (CIDR, IP и диапазоны)" \
    grep -q "5 сетей | отброшено: packets 17" <<<"$sec_on"

run_test_cli security crowdsec disable >/dev/null
unset ENABLE_CROWDSEC; load_state
check "disable останавливает crowdsec и обновляет state.env" test "$ENABLE_CROWDSEC" == "false"
check "disable останавливает bouncer" grep -q "systemctl disable --now crowdsec-firewall-bouncer" "$MOCK_LOG"
check "disable чистит таблицу nft ip crowdsec" grep -q "nft delete table ip crowdsec" "$MOCK_LOG"

sec_off=$(run_test_cli security)
check "security показывает ОТКЛЮЧЁН после disable" grep -q "ОТКЛЮЧЁН" <<<"$sec_off"
check_not "unban при выключенном CrowdSec завершается ошибкой" run_test_cli security crowdsec unban >/dev/null 2>&1

run_test_cli security crowdsec enable >/dev/null
unset ENABLE_CROWDSEC; load_state
check "enable включает crowdsec и обновляет state.env" test "$ENABLE_CROWDSEC" == "true"

: > "$MOCK_LOG"
run_test_cli security crowdsec unban <<<"1,3" >/dev/null
check "интерактивный unban 1,3 удаляет ID 42" grep -q "cscli decisions delete --id 42" "$MOCK_LOG"
check "интерактивный unban 1,3 удаляет ID 44" grep -q "cscli decisions delete --id 44" "$MOCK_LOG"
check_not "интерактивный unban 1,3 не удаляет ID 43" grep -q "cscli decisions delete --id 43" "$MOCK_LOG"

: > "$MOCK_LOG"
run_test_cli security crowdsec unban 43 1.2.3.4 10.0.0.0/24 >/dev/null
check "CLI unban по ID" grep -q "cscli decisions delete --id 43" "$MOCK_LOG"
check "CLI unban по IP" grep -q "cscli decisions delete --ip 1.2.3.4" "$MOCK_LOG"
check "CLI unban по CIDR" grep -q "cscli decisions delete --range 10.0.0.0/24" "$MOCK_LOG"

echo "wait_port_ready (ожидание открытия локального TCP-порта)"
SS_CALLS="$TMP/ss_calls"
: > "$SS_CALLS"
cat <<EOF > "$MOCK_BIN/ss"
#!/usr/bin/env bash
echo x >> "$SS_CALLS"
n=\$(wc -l < "$SS_CALLS")
if (( n >= 2 )); then
    echo "LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*"
fi
EOF
chmod +x "$MOCK_BIN/ss"
check "wait_port_ready дожидается открытия порта 443" \
    env PATH="$MOCK_BIN:$PATH" bash -c 'source "$1/lib/common.sh"; wait_port_ready 443 3 "Xray"' _ "$REPO"
: > "$SS_CALLS"
cat <<'EOF' > "$MOCK_BIN/ss"
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_BIN/ss"
check_not "wait_port_ready падает по таймауту, если порт не открылся" \
    bash -c 'PATH="'"$MOCK_BIN"':$PATH"; source "$1/lib/common.sh"; wait_port_ready 443 1 "Xray" 2>/dev/null' _ "$REPO"

echo "my3xui ssh change-port (Fail2Ban jail.local и sshd_config.d)"
SSH_TMP="$TMP/ssh_test"
mkdir -p "$SSH_TMP/etc_ssh/sshd_config.d" "$SSH_TMP/bak_root"
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$SSH_TMP/etc_ssh/sshd_config"
printf 'Port 22\n' > "$SSH_TMP/etc_ssh/sshd_config.d/50-cloud-init.conf"
printf 'Port 22\n' > "$SSH_TMP/etc_ssh/sshd_config.d/00-custom-ssh.conf"
cat <<'EOF' > "$SSH_TMP/jail.local"
[DEFAULT]
banaction = nftables-multiport

[sshd]
enabled = true
port = 22

[nginx-botsearch]
enabled = true
port = http,https
EOF
cat <<'EOF' > "$MOCK_BIN/sshd"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "$MOCK_BIN/systemd-run"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "$MOCK_BIN/ss"
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_BIN/sshd" "$MOCK_BIN/systemd-run" "$MOCK_BIN/ss"
SSH_CLI="$TMP/my3xui_ssh"
sed -e "s|/etc/ssh/sshd_config\.d/|${SSH_TMP}/etc_ssh/sshd_config.d/|g" \
    -e "s|/etc/ssh/sshd_config|${SSH_TMP}/etc_ssh/sshd_config|g" \
    -e "s|/etc/ssh|${SSH_TMP}/etc_ssh|g" \
    -e "s|/root/ssh-bak-|${SSH_TMP}/bak_root/ssh-bak-|g" \
    -e "s|/etc/fail2ban/jail\.local|${SSH_TMP}/jail.local|g" \
    -e "s|/usr/local/sbin/update-antiscan.py|true|g" \
    "$TEST_CLI" > "$SSH_CLI"
chmod +x "$SSH_CLI"
save_var SSH_PORT "22"
printf '22222\ny\n' | env PATH="$MOCK_BIN:$PATH" STATE_DIR="$STATE_DIR" STATE_FILE="$STATE_FILE" \
    BACKUP_ROOT="$BACKUP_ROOT" LOG_FILE="$LOG_FILE" "$SSH_CLI" ssh change-port >/dev/null
check "change-port комментирует Port в 50-cloud-init.conf" grep -q '^#Port 22' "$SSH_TMP/etc_ssh/sshd_config.d/50-cloud-init.conf"
check "change-port обновляет Port в 00-custom-ssh.conf" grep -qx 'Port 22222' "$SSH_TMP/etc_ssh/sshd_config.d/00-custom-ssh.conf"
check "change-port обновляет port в [sshd]" \
    awk '/^\[sshd\]/{f=1} /^\[/&&!/^\[sshd\]/{f=0} f&&/^port = 22222$/{ok=1} END{exit !ok}' "$SSH_TMP/jail.local"
check "change-port сохраняет port = http,https в [nginx-botsearch]" \
    awk '/^\[nginx-botsearch\]/{f=1} /^\[/&&!/^\[nginx-botsearch\]/{f=0} f&&/^port = http,https$/{ok=1} END{exit !ok}' "$SSH_TMP/jail.local"

echo "backup_path ротация и my3xui backup"
ROT_SRC="$TMP/rot_src"
mkdir -p "$ROT_SRC"
echo "data" > "$ROT_SRC/file.txt"
for i in 1 2 3 4 5 6 7; do
    mkdir -p "${BACKUP_ROOT}/rot-20260101-00000${i}"
done
backup_path "$ROT_SRC" "rot" 5 >/dev/null
rot_count=$(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'rot-*' | wc -l)
check "backup_path оставляет ровно 5 последних копий по тегу" test "$rot_count" -eq 5

BK_TMP="$TMP/bk_test"
mkdir -p "$BK_TMP/etc_xui" "$BK_TMP/bak"
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE t(x INT)"); c.commit(); c.close()' "$BK_TMP/etc_xui/x-ui.db"
echo "ssh-ed25519 AAAA test@host" > "$BK_TMP/auth_keys"
BK_CLI="$TMP/my3xui_bk"
sed -e "s|/etc/x-ui|${BK_TMP}/etc_xui|g" \
    -e "s|/root/.ssh/authorized_keys|${BK_TMP}/auth_keys|g" \
    -e "s|/etc/ssh/sshd_config\.d|${BK_TMP}/none_sshd|g" \
    -e "s|/etc/3xui-antiscan-allow\.txt|${BK_TMP}/none_allow|g" \
    -e "s|/etc/letsencrypt|${BK_TMP}/none_le|g" \
    -e "s|/root/vps-credentials\.txt|${BK_TMP}/none_creds|g" \
    "$TEST_CLI" > "$BK_CLI"
chmod +x "$BK_CLI"
BK_OUT="$BK_TMP/bak/node.tar.gz"
env PATH="$MOCK_BIN:$PATH" STATE_DIR="$STATE_DIR" STATE_FILE="$STATE_FILE" \
    BACKUP_ROOT="$BACKUP_ROOT" LOG_FILE="$LOG_FILE" "$BK_CLI" backup "$BK_OUT" >/dev/null
check "my3xui backup создаёт архив" test -s "$BK_OUT"
check "архив backup имеет права 600" test "$(stat -c %a "$BK_OUT")" == 600
check "архив содержит state.env и x-ui.db" \
    bash -c 'tar -tzf "$1" | grep -q "state\.env" && tar -tzf "$1" | grep -q "x-ui\.db"' _ "$BK_OUT"

echo "apt_get (ожидание блокировки dpkg)"
cat <<EOF > "$MOCK_BIN/apt-get"
#!/usr/bin/env bash
printf '%s|%s\n' "\${DEBIAN_FRONTEND:-}" "\$*" >> "$MOCK_LOG"
EOF
chmod +x "$MOCK_BIN/apt-get"
: > "$MOCK_LOG"
env PATH="$MOCK_BIN:$PATH" bash -c 'source "$1/lib/common.sh"; apt_get install -y -qq curl' _ "$REPO"
check "apt_get задаёт DEBIAN_FRONTEND=noninteractive" grep -q '^noninteractive|' "$MOCK_LOG"
check "apt_get передаёт -o DPkg::Lock::Timeout=120" grep -q -- '-o DPkg::Lock::Timeout=120 install -y -qq curl' "$MOCK_LOG"

echo "install.sh: определение незавершённой установки (продолжение / перезапуск)"
INST_TMP="$TMP/inst_test"
mkdir -p "$INST_TMP/lib" "$INST_TMP/modules" "$INST_TMP/state" "$INST_TMP/backups"
cp "${REPO}/lib/common.sh" "$INST_TMP/lib/common.sh"
sed 's/^require_root$/true/' "${REPO}/install.sh" > "$INST_TMP/install.sh"
chmod +x "$INST_TMP/install.sh"
INST_TRACE="$INST_TMP/trace.log"
for m in 01_preflight 02_system_tuning 03_security_stack 04_ssl_and_mask 05_install_3xui 06_ai_routing 07_nginx_config 08_cli_and_audit; do
    cat <<EOF > "$INST_TMP/modules/${m}.sh"
#!/usr/bin/env bash
echo "$m" >> "\${INST_TRACE}"
EOF
    chmod +x "$INST_TMP/modules/${m}.sh"
done

INST_STATE_DIR="$INST_TMP/state"
INST_STATE_FILE="$INST_STATE_DIR/state.env"
INST_PROGRESS_FILE="$INST_STATE_DIR/last_module"
INST_CURRENT_FILE="$INST_STATE_DIR/current_module"
INST_LOCK_FILE="$INST_STATE_DIR/install.lock"
cat <<'EOF' > "$INST_STATE_FILE"
DOMAIN=test.example.com
SERVER_IP=203.0.113.10
SSH_PORT=37971
EOF
chmod 600 "$INST_STATE_FILE"

echo "02_system_tuning" > "$INST_PROGRESS_FILE"
echo "03_security_stack" > "$INST_CURRENT_FILE"
: > "$INST_TRACE"
printf '1\n' | env PATH="$MOCK_BIN:$PATH" STATE_DIR="$INST_STATE_DIR" STATE_FILE="$INST_STATE_FILE" \
    PROGRESS_FILE="$INST_PROGRESS_FILE" CURRENT_MODULE_FILE="$INST_CURRENT_FILE" INSTALL_LOCK_FILE="$INST_LOCK_FILE" \
    BACKUP_ROOT="$INST_TMP/backups" LOG_FILE="$INST_TMP/log" INST_TRACE="$INST_TRACE" \
    INSTALL_INTERACTIVE_TEST="true" bash "$INST_TMP/install.sh" >/dev/null
check "выбор [1] продолжает с 03_security_stack" test "$(head -n 1 "$INST_TRACE")" == "03_security_stack"
check_not "выбор [1] не запускает 01_preflight повторно" grep -qx "01_preflight" "$INST_TRACE"
check "после завершения last_module = 08_cli_and_audit" test "$(cat "$INST_PROGRESS_FILE")" == "08_cli_and_audit"
check_not "после завершения current_module удалён" test -e "$INST_CURRENT_FILE"

echo "02_system_tuning" > "$INST_PROGRESS_FILE"
echo "03_security_stack" > "$INST_CURRENT_FILE"
: > "$INST_TRACE"
printf '2\n' | env PATH="$MOCK_BIN:$PATH" STATE_DIR="$INST_STATE_DIR" STATE_FILE="$INST_STATE_FILE" \
    PROGRESS_FILE="$INST_PROGRESS_FILE" CURRENT_MODULE_FILE="$INST_CURRENT_FILE" INSTALL_LOCK_FILE="$INST_LOCK_FILE" \
    BACKUP_ROOT="$INST_TMP/backups" LOG_FILE="$INST_TMP/log" INST_TRACE="$INST_TRACE" \
    INSTALL_INTERACTIVE_TEST="true" bash "$INST_TMP/install.sh" >/dev/null
check "выбор [2] перезапускает с 01_preflight" test "$(head -n 1 "$INST_TRACE")" == "01_preflight"
check "перезапуск доходит до 08_cli_and_audit" test "$(tail -n 1 "$INST_TRACE")" == "08_cli_and_audit"

: > "$INST_TRACE"
env PATH="$MOCK_BIN:$PATH" STATE_DIR="$INST_STATE_DIR" STATE_FILE="$INST_STATE_FILE" \
    PROGRESS_FILE="$INST_PROGRESS_FILE" CURRENT_MODULE_FILE="$INST_CURRENT_FILE" INSTALL_LOCK_FILE="$INST_LOCK_FILE" \
    BACKUP_ROOT="$INST_TMP/backups" LOG_FILE="$INST_TMP/log" INST_TRACE="$INST_TRACE" \
    bash "$INST_TMP/install.sh" --only 02_system_tuning >/dev/null
check "--only не сбрасывает last_module завершённой установки" test "$(cat "$INST_PROGRESS_FILE")" == "08_cli_and_audit"

echo "my3xui inbounds (статус, пересоздание и откат базы при ошибке)"
INB_TMP="$TMP/inb_test"
mkdir -p "$INB_TMP/install/lib" "$INB_TMP/etc_xui" "$INB_TMP/state" "$INB_TMP/backups" "$INB_TMP/bin"
cp "${REPO}/lib/common.sh" "$INB_TMP/install/lib/common.sh"
INB_LOG="$INB_TMP/xui_api.log"
: > "$INB_LOG"

cat <<'EOF' > "$INB_TMP/install/lib/xui_api.py"
#!/usr/bin/env python3
import json
import os
import sys

with open(os.environ["INB_LOG"], "a", encoding="utf-8") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")

cmd = sys.argv[1]
if cmd == "inbounds-status":
    if os.environ.get("MOCK_INB_MISSING") == "xhttp":
        print(json.dumps({
            "status": "ok",
            "reality": {"present": True, "inbounds": [{"id": 1, "tag": "inbound-reality-selfsteal", "port": 443, "enable": True, "remark": "NL - Reality"}]},
            "xhttp": {"present": False, "inbounds": []},
            "other_inbounds": [],
            "clients": {"total": 1, "detached": 0, "audit_system": {"exists": True, "on_reality": True, "on_xhttp": False}},
        }))
    else:
        print(json.dumps({
            "status": "ok",
            "reality": {"present": False, "inbounds": []},
            "xhttp": {"present": True, "inbounds": [{"id": 2, "tag": "inbound-xhttp-packetup", "port": 11443, "enable": True, "remark": "NL - XHTTP"}]},
            "other_inbounds": [],
            "clients": {"total": 2, "detached": 1, "audit_system": {"exists": True, "on_reality": False, "on_xhttp": True}},
        }))
elif cmd == "recreate-inbounds":
    if os.environ.get("MOCK_INB_NOOP") == "true":
        print(json.dumps({
            "status": "noop",
            "recreated": [],
            "attached_clients": [],
            "audit_created": False,
        }))
        sys.exit(0)
    if os.environ.get("MOCK_INB_FAIL") == "true":
        with open(os.environ["XUI_DB_DIR"] + "/x-ui.db", "w", encoding="utf-8") as f:
            f.write("CORRUPTED")
        print("Xray не запустился после применения конфигурации", file=sys.stderr)
        sys.exit(1)
    print(json.dumps({
        "status": "ok",
        "recreated": ["reality"],
        "location": "NL",
        "attached_clients": ["audit_system", "alice"],
        "audit_created": False,
        "attach_errors": [],
    }))
elif cmd == "client-links":
    print("vless://11111111-2222-4333-8444-555555555555@node.example.com:443?type=tcp&security=reality#r")
    print("vless://11111111-2222-4333-8444-555555555555@node.example.com:443?type=xhttp&security=tls#x")
EOF
chmod +x "$INB_TMP/install/lib/xui_api.py"

cat <<'EOF' > "$INB_TMP/bin/curl"
#!/usr/bin/env bash
printf '200'
EOF
cat <<'EOF' > "$INB_TMP/bin/systemctl"
#!/usr/bin/env bash
if [[ "${1:-}" == "is-active" ]]; then
    if [[ "${2:-}" == "ssh.socket" ]]; then
        echo "inactive"
        exit 3
    fi
    echo "active"
    exit 0
fi
exit 0
EOF
chmod +x "$INB_TMP/bin/curl" "$INB_TMP/bin/systemctl"

INB_STATE="$INB_TMP/state/state.env"
cat <<'EOF' > "$INB_STATE"
DOMAIN=node.example.com
SERVER_IP=203.0.113.10
PANEL_PORT=41234
PANEL_PATH=panelpath
PANEL_USER=admin
PANEL_PASS=-Pass123
XUI_API_TOKEN=tok-valid
REALITY_PRIV=-PrivKey
REALITY_PUB=PubKey123
SHORT_ID_1=11111111
SHORT_ID_2=2222222222222222
UTLS_FP=firefox
XHTTP_PATH=api/v2/xh
CLIENT_UUID=11111111-2222-4333-8444-555555555555
SUB_ID=sub1234567890abc
ENABLE_IP_LIMIT=true
CLIENT_IP_LIMIT=3
EOF

INB_INFO="$INB_TMP/vps-credentials.txt"
cat <<'EOF' > "$INB_INFO"
=== 3x-ui Node Credentials ===
Reality PBK: OldPub
Reality SID: 00000000

=== VLESS Links (audit_system) ===
[Reality]
(нет — возьмите из подписки)

[XHTTP]
old-xhttp
EOF

printf 'ORIGINAL-DB' > "$INB_TMP/etc_xui/x-ui.db"

INB_CLI="$INB_TMP/my3xui"
sed -e 's|^\[\[ \$EUID -eq 0 \]\].*|true|' \
    -e "s|^STATE_FILE=.*|STATE_FILE=\"${INB_STATE}\"|" \
    -e "s|^INSTALL_DIR=.*|INSTALL_DIR=\"${INB_TMP}/install\"|" \
    "${REPO}/cli/my3xui" > "$INB_CLI"
chmod +x "$INB_CLI"

run_inb_cli() {
    env PATH="$INB_TMP/bin:$PATH" STATE_DIR="$INB_TMP/state" STATE_FILE="$INB_STATE" \
        BACKUP_ROOT="$INB_TMP/backups" LOG_FILE="$INB_TMP/log" \
        XUI_DB_DIR="$INB_TMP/etc_xui" INFO_FILE="$INB_INFO" INB_LOG="$INB_LOG" \
        "$INB_CLI" "$@"
}

inb_st=$(run_inb_cli inbounds status)
check "inbounds status показывает отсутствующий Reality" grep -q "Reality (443): ОТСУТСТВУЕТ" <<<"$inb_st"
check "inbounds status показывает работающий XHTTP" grep -q "NL - XHTTP" <<<"$inb_st"
check "inbounds status показывает отвязанных клиентов" grep -q "без инбаундов: 1" <<<"$inb_st"

inb_st_x=$(MOCK_INB_MISSING=xhttp run_inb_cli inbounds status)
check "inbounds status форматирует отсутствующий XHTTP без лишнего двоеточия" grep -q "XHTTP (11443): ОТСУТСТВУЕТ" <<<"$inb_st_x"

rm -rf "$INB_TMP/backups/x-ui-inbounds-"*
inb_noop=$(MOCK_INB_NOOP=true run_inb_cli inbounds recreate missing -y)
check "inbounds recreate missing noop сообщает что пересоздание не требуется" grep -q "пересоздание не требуется" <<<"$inb_noop"
check "inbounds recreate missing noop не оставляет лишний снимок БД" test -z "$(find "$INB_TMP/backups" -maxdepth 1 -type d -name 'x-ui-inbounds-*')"

: > "$INB_LOG"
printf 'n\n' | run_inb_cli inbounds recreate all >/dev/null
check_not "отмена подтверждения не вызывает recreate-inbounds" grep -q "recreate-inbounds" "$INB_LOG"

: > "$INB_LOG"
inb_rec=$(run_inb_cli inbounds recreate missing -y)
check "inbounds recreate missing вызывает recreate-inbounds с --target=missing" \
    grep -q -- "recreate-inbounds.*--target=missing" "$INB_LOG"
check "inbounds recreate передаёт --reality-priv=-PrivKey в форме с =" \
    grep -q -- "--reality-priv=-PrivKey" "$INB_LOG"
check "inbounds recreate сообщает о пересоздании и привязке клиентов" \
    grep -q "Привязано существующих клиентов: 2" <<<"$inb_rec"
check "inbounds recreate обновляет ссылку Reality в vps-credentials.txt" \
    grep -q "type=tcp&security=reality" "$INB_INFO"

check_not "inbounds recreate возвращает ошибку при сбое API" \
    env MOCK_INB_FAIL=true PATH="$INB_TMP/bin:$PATH" STATE_DIR="$INB_TMP/state" STATE_FILE="$INB_STATE" \
        BACKUP_ROOT="$INB_TMP/backups" LOG_FILE="$INB_TMP/log" \
        XUI_DB_DIR="$INB_TMP/etc_xui" INFO_FILE="$INB_INFO" INB_LOG="$INB_LOG" \
        "$INB_CLI" inbounds recreate all -y >/dev/null 2>&1
check "при сбое recreate-inbounds база x-ui.db откатывается из снимка" \
    test "$(cat "$INB_TMP/etc_xui/x-ui.db")" == "ORIGINAL-DB"

ssh_st_out=$(run_inb_cli ssh status)
check "ssh status выводит socket: inactive в одну строку без дубля" \
    grep -q "Служба:    active (socket: inactive)" <<<"$ssh_st_out"
check_not "ssh status не дублирует строку inactive" grep -qx "inactive)" <<<"$ssh_st_out"

echo "my3xui psiphon (статус, тест, смена страны, установка, удаление)"
PSI_TMP="$TMP/psi_test"
mkdir -p "$PSI_TMP/install/lib" "$PSI_TMP/install/modules" "$PSI_TMP/state" "$PSI_TMP/backups" "$PSI_TMP/bin" "$PSI_TMP/bin_empty"
cp "${REPO}/lib/common.sh" "$PSI_TMP/install/lib/common.sh"
: > "$PSI_TMP/install/modules/06_ai_routing.sh"
PSI_LOG="$PSI_TMP/actions.log"
: > "$PSI_LOG"
PSI_ENV="$PSI_TMP/vps-psiphon.env"
PSI_INST_LOG="$PSI_TMP/psiphon-install.log"
PSI_STATE="$PSI_TMP/state/state.env"

cat <<'EOF' > "$PSI_TMP/install/install.sh"
#!/usr/bin/env bash
set -eu
echo "install.sh $*" >> "$PSI_LOG"
source "$STATE_FILE"
echo "install_state AI_MODE=${AI_MODE:-} PSIPHON_REGION=${PSIPHON_REGION:-} PSIPHON_PORT=${PSIPHON_PORT:-} PSIPHON_IP_DETECT=${PSIPHON_IP_DETECT:-}" >> "$PSI_LOG"
if [[ "${MOCK_INSTALL_ERR:-false}" == "true" ]]; then
    exit 1
fi
source "${PSI_INSTALL_DIR}/lib/common.sh"
if [[ "${AI_MODE:-none}" == "none" ]]; then
    save_var PSIPHON_STATUS "off"
elif [[ "${MOCK_PSIPHON_STATUS:-ok}" == "failed" ]]; then
    save_var PSIPHON_STATUS "failed"
else
    save_var PSIPHON_STATUS "ok"
fi
EOF
chmod +x "$PSI_TMP/install/install.sh"

cat <<'EOF' > "$PSI_TMP/bin/vps-psiphon"
#!/usr/bin/env bash
echo "vps-psiphon $*" >> "$PSI_LOG"
if [[ "${1:-}" == "region" ]]; then
    r="${2:-}"
    [[ "$r" == "auto" ]] && r=""
    if [[ -f "$PSIPHON_ENV_FILE" ]]; then
        sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=${r}/" "$PSIPHON_ENV_FILE"
    fi
fi
exit 0
EOF

cat <<'EOF' > "$PSI_TMP/bin/systemctl"
#!/usr/bin/env bash
echo "systemctl $*" >> "$PSI_LOG"
if [[ "${1:-}" == "is-active" ]]; then
    echo "${MOCK_PSI_SVC:-active}"
    [[ "${MOCK_PSI_SVC:-active}" == "active" ]]
    exit $?
fi
exit 0
EOF

cat <<'EOF' > "$PSI_TMP/bin/docker"
#!/usr/bin/env bash
echo "docker $*" >> "$PSI_LOG"
case "${1:-}" in
    ps)   echo "Up 2 hours" ;;
    logs) echo '{"data":{"serverRegion":"'"${MOCK_PSI_SR:-DE}"'"},"noticeType":"ServerRegion"}' ;;
esac
exit 0
EOF

cat <<'EOF' > "$PSI_TMP/bin/curl"
#!/usr/bin/env bash
case "$*" in
    *"api.ipify.org"*)
        if [[ "${MOCK_PSI_SOCKS_DOWN:-false}" == "true" ]]; then
            exit 7
        fi
        printf '%s' "${MOCK_PSI_EXIT_IP:-198.51.100.77}"
        ;;
    *"generate_204"*)
        printf '204 0.120'
        ;;
    *"youtube.com"*)
        printf '{"GL":"%s"}' "${MOCK_PSI_GL:-DE}"
        ;;
    *"gemini.google.com"*)
        printf '200'
        ;;
esac
EOF

PSI_GEM="$PSI_TMP/vps-psiphon-gemini-check"
cat <<'EOF' > "$PSI_GEM"
#!/usr/bin/env bash
echo "gemini-check" >> "$PSI_LOG"
case "${MOCK_GEM_RC:-0}" in
    0) echo "ok — Gemini replies, and places this exit in Germany"; exit 0 ;;
    1) echo "REFUSED — Gemini declines this exit (error 1060, no reply)"; exit 1 ;;
    3) echo "CAPTCHA — Google sends a browser on this exit to /sorry"; exit 3 ;;
    *) echo "inconclusive"; exit 2 ;;
esac
EOF
chmod +x "$PSI_TMP/bin"/* "$PSI_GEM"

PSI_CLI="$PSI_TMP/my3xui"
sed -e 's|^\[\[ \$EUID -eq 0 \]\].*|true|' \
    -e "s|^STATE_FILE=.*|STATE_FILE=\"${PSI_STATE}\"|" \
    -e "s|^INSTALL_DIR=.*|INSTALL_DIR=\"${PSI_TMP}/install\"|" \
    "${REPO}/cli/my3xui" > "$PSI_CLI"
chmod +x "$PSI_CLI"

cat <<'EOF' > "$PSI_STATE"
DOMAIN=node.example.com
SERVER_IP=203.0.113.10
PANEL_PORT=41234
PANEL_PATH=panelpath
PANEL_USER=admin
PANEL_PASS=Pass123
AI_MODE=none
PSIPHON_REGION=DE
PSIPHON_PORT=1080
PSIPHON_IP_DETECT=false
PSIPHON_STATUS=off
EOF

run_psi_cli() {
    local bin_dir="$1"
    shift
    env PATH="${bin_dir}:${PATH}" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" "$@"
}

# 1. Статус и ошибки, когда Psiphon не установлен
psi_off=$(run_psi_cli "$PSI_TMP/bin_empty" psiphon status)
check "psiphon status без установки показывает не установлен" grep -q "не установлен" <<<"$psi_off"
check_not "psiphon test без установки возвращает ошибку" \
    run_psi_cli "$PSI_TMP/bin_empty" psiphon test >/dev/null 2>&1
check_not "psiphon region без установки возвращает ошибку" \
    run_psi_cli "$PSI_TMP/bin_empty" psiphon region NL >/dev/null 2>&1
check "psiphon uninstall без установки завершается успешно" \
    run_psi_cli "$PSI_TMP/bin_empty" psiphon uninstall -y >/dev/null

# 2. Установка: отмена и неинтерактивная установка
: > "$PSI_LOG"
printf 'NL\nn\nn\n' | run_psi_cli "$PSI_TMP/bin_empty" psiphon install >/dev/null
check_not "отмена psiphon install не вызывает install.sh" grep -q "install.sh" "$PSI_LOG"

: > "$PSI_LOG"
check_not "сбой install.sh при первой установке возвращает ошибку" \
    env MOCK_INSTALL_ERR=true PATH="$PSI_TMP/bin_empty:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon install NL -y >/dev/null 2>&1
check "при сбое первой установки AI_MODE откатывается к none" \
    grep -q '^AI_MODE=none$' "$PSI_STATE"

: > "$PSI_LOG"
check "psiphon install nl -y --ip-detect завершается успешно" \
    run_psi_cli "$PSI_TMP/bin" psiphon install nl -y --ip-detect >/dev/null
check "psiphon install вызывает install.sh --only 06_ai_routing" \
    grep -q 'install.sh --only 06_ai_routing' "$PSI_LOG"
check "psiphon install сохраняет AI_MODE=psiphon, PSIPHON_REGION=NL, PSIPHON_IP_DETECT=true" \
    grep -q 'install_state AI_MODE=psiphon PSIPHON_REGION=NL PSIPHON_PORT=1080 PSIPHON_IP_DETECT=true' "$PSI_LOG"

: > "$PSI_LOG"
check "psiphon install auto -y очищает PSIPHON_REGION" \
    run_psi_cli "$PSI_TMP/bin" psiphon install auto -y >/dev/null
check "psiphon install auto сохраняет пустой PSIPHON_REGION" \
    grep -q 'install_state AI_MODE=psiphon PSIPHON_REGION= PSIPHON_PORT=1080' "$PSI_LOG"

check_not "psiphon install возвращает ошибку при PSIPHON_STATUS=failed" \
    env MOCK_PSIPHON_STATUS=failed PATH="$PSI_TMP/bin:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon install DE -y >/dev/null 2>&1

# Восстанавливаем рабочее состояние для тестов status / test / region / uninstall
cat <<'EOF' > "$PSI_ENV"
BIND=127.0.0.1
SOCKS_PORT=1080
EGRESS_REGION=DE
DENY_REGIONS='RU BY IR SY CU KP CN VE'
EOF
cat <<'EOF' > "$PSI_STATE"
DOMAIN=node.example.com
SERVER_IP=203.0.113.10
PANEL_PORT=41234
PANEL_PATH=panelpath
PANEL_USER=admin
PANEL_PASS=Pass123
AI_MODE=psiphon
PSIPHON_REGION=DE
PSIPHON_PORT=1080
PSIPHON_IP_DETECT=false
PSIPHON_STATUS=ok
EOF
echo "log" > "$PSI_INST_LOG"

# 3. Статус и тестирование подключения
psi_st=$(run_psi_cli "$PSI_TMP/bin" psiphon status)
check "psiphon status показывает ВКЛЮЧЁН и активную службу" \
    bash -c 'grep -q "ВКЛЮЧЁН" <<<"$1" && grep -q "127.0.0.1:1080" <<<"$1" && grep -q "применены в Xray" <<<"$1"' _ "$psi_st"

: > "$PSI_LOG"
psi_ok=$(run_psi_cli "$PSI_TMP/bin" psiphon test)
check "psiphon test успешен при рабочем туннеле и Gemini ok" \
    bash -c 'grep -q "выходной IP 198.51.100.77" <<<"$1" && grep -q "Страна выхода: DE" <<<"$1" && grep -q "Gemini: ok" <<<"$1"' _ "$psi_ok"
check "psiphon test вызывает gemini-check" grep -q "gemini-check" "$PSI_LOG"

: > "$PSI_LOG"
check "psiphon test --quick успешен и пропускает gemini-check" \
    run_psi_cli "$PSI_TMP/bin" psiphon test --quick >/dev/null
check_not "psiphon test --quick не вызывает gemini-check" grep -q "gemini-check" "$PSI_LOG"

check_not "psiphon test падает, если выходной IP совпал с SERVER_IP" \
    env MOCK_PSI_EXIT_IP=203.0.113.10 PATH="$PSI_TMP/bin:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon test >/dev/null 2>&1

check_not "psiphon test падает, если SOCKS5 не отвечает" \
    env MOCK_PSI_SOCKS_DOWN=true PATH="$PSI_TMP/bin:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon test >/dev/null 2>&1

check_not "psiphon test падает, если Gemini вернул REFUSED (1060)" \
    env MOCK_GEM_RC=1 PATH="$PSI_TMP/bin:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon test >/dev/null 2>&1

check_not "psiphon test падает, если Google видит запрещённую страну (RU)" \
    env MOCK_PSI_GL=RU PATH="$PSI_TMP/bin:$PATH" STATE_DIR="$PSI_TMP/state" STATE_FILE="$PSI_STATE" \
        BACKUP_ROOT="$PSI_TMP/backups" LOG_FILE="$PSI_TMP/log" \
        PSIPHON_ENV_FILE="$PSI_ENV" PSIPHON_GEMINI_CHECK="$PSI_GEM" \
        PSIPHON_INSTALL_LOG="$PSI_INST_LOG" PSI_LOG="$PSI_LOG" \
        PSI_INSTALL_DIR="$PSI_TMP/install" "$PSI_CLI" psiphon test --quick >/dev/null 2>&1

# 4. Изменение страны
: > "$PSI_LOG"
check "psiphon region nl нормализует код в NL и вызывает vps-psiphon region NL" \
    run_psi_cli "$PSI_TMP/bin" psiphon region nl >/dev/null
check "vps-psiphon region получил NL" grep -q '^vps-psiphon region NL$' "$PSI_LOG"
check "state.env обновил PSIPHON_REGION=NL" grep -q '^PSIPHON_REGION=NL$' "$PSI_STATE"

: > "$PSI_LOG"
check "psiphon region auto вызывает vps-psiphon region auto" \
    run_psi_cli "$PSI_TMP/bin" psiphon region auto >/dev/null
check "vps-psiphon region получил auto" grep -q '^vps-psiphon region auto$' "$PSI_LOG"
check "state.env очистил PSIPHON_REGION для auto" grep -q "^PSIPHON_REGION=''$" "$PSI_STATE"

: > "$PSI_LOG"
check_not "psiphon region отклоняет некорректный код USA" \
    run_psi_cli "$PSI_TMP/bin" psiphon region USA >/dev/null 2>&1
check_not "psiphon region отклоняет запрещённую страну RU" \
    run_psi_cli "$PSI_TMP/bin" psiphon region RU >/dev/null 2>&1
check_not "при ошибке валидации vps-psiphon не вызывается" grep -q 'vps-psiphon' "$PSI_LOG"

# 5. Удаление
: > "$PSI_LOG"
printf 'n\n' | run_psi_cli "$PSI_TMP/bin" psiphon uninstall >/dev/null
check_not "отмена psiphon uninstall не удаляет Psiphon" grep -q 'vps-psiphon uninstall' "$PSI_LOG"

: > "$PSI_LOG"
check "psiphon uninstall -y завершается успешно" \
    run_psi_cli "$PSI_TMP/bin" psiphon uninstall -y >/dev/null
check "psiphon uninstall снимает маршруты через install.sh --only 06_ai_routing" \
    grep -q 'install.sh --only 06_ai_routing' "$PSI_LOG"
check "psiphon uninstall вызывает vps-psiphon uninstall" \
    grep -q '^vps-psiphon uninstall$' "$PSI_LOG"
check "psiphon uninstall переводит AI_MODE=none и PSIPHON_STATUS=off" \
    bash -c 'grep -q "^AI_MODE=none$" "$1" && grep -q "^PSIPHON_STATUS=off$" "$1"' _ "$PSI_STATE"
check_not "psiphon uninstall удаляет лог установки" test -e "$PSI_INST_LOG"

echo "итого: ${pass} ok, ${fail} FAIL"
[[ $fail -eq 0 ]]
