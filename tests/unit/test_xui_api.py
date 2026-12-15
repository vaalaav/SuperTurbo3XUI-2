"""Модульные тесты lib/xui_api.py: чистая логика и протокол входа в API 3x-ui 3.11.

Запуск: python3 -m unittest discover -s tests/unit -v
Только стандартная библиотека — тестам не нужны сторонние зависимости.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import copy
import http.client
import io
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import ClassVar
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))
import xui_api  # noqa: E402
import xui_v311_post  # noqa: E402

DOMAIN = "node.example.com"
# Встроенный шаблон Xray панели 3x-ui v3.11.0 (internal/web/service/config.json).
DEFAULT_TPL = json.loads((Path(__file__).parent / "fixtures" / "xray_default_3.11.0.json").read_text(encoding="utf-8"))
UUID = "11111111-2222-4333-8444-555555555555"


def link(uuid: str = UUID, host: str = DOMAIN, port: int = 443, **query: str) -> str:
    q = "&".join(f"{k}={v}" for k, v in query.items())
    return f"vless://{uuid}@{host}:{port}?{q}#x"


GOOD_REALITY = link(type="tcp", security="reality", flow="xtls-rprx-vision", sni=DOMAIN)
GOOD_XHTTP = link(type="xhttp", security="tls", sni=DOMAIN, path="%2Fxh%2F")


class VerifyClientLinksTest(unittest.TestCase):
    """Проверка ссылок, которые панель реально отдаёт клиенту."""

    def test_accepts_reality_and_xhttp_on_domain_443(self) -> None:
        xui_api.verify_client_links([GOOD_REALITY, GOOD_XHTTP], UUID, DOMAIN)

    def test_rejects_xhttp_advertised_as_loopback_port_without_tls(self) -> None:
        # Ошибка этапа 1: без хостов панель рекламировала XHTTP как :11443 с security=none.
        broken = link(port=11443, type="xhttp", security="none")
        with self.assertRaisesRegex(RuntimeError, "xhttp: адрес"):
            xui_api.verify_client_links([GOOD_REALITY, broken], UUID, DOMAIN)

    def test_rejects_uuid_generated_by_panel(self) -> None:
        # Ошибка этапа 1: поле uuid отбрасывалось, и панель выдавала свой UUID.
        other = link(
            uuid="807b92ce-9b9d-4ed3-9ffc-586266365b8c", type="tcp", security="reality", flow="xtls-rprx-vision"
        )
        with self.assertRaisesRegex(RuntimeError, "tcp: UUID 807b92ce"):
            xui_api.verify_client_links([other, GOOD_XHTTP], UUID, DOMAIN)

    def test_rejects_flow_on_xhttp(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "xhttp: в ссылке есть flow"):
            xui_api.verify_client_links(
                [GOOD_REALITY, link(type="xhttp", security="tls", flow="xtls-rprx-vision")], UUID, DOMAIN
            )

    def test_rejects_reality_without_vision_flow(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "reality: нет flow"):
            xui_api.verify_client_links([link(type="tcp", security="reality"), GOOD_XHTTP], UUID, DOMAIN)

    def test_rejects_missing_transport(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "нет ссылки type=xhttp"):
            xui_api.verify_client_links([GOOD_REALITY], UUID, DOMAIN)


class MergeCustomIntoBaseTest(unittest.TestCase):
    """Перенос пользовательских маршрутов (AI-модуль) в свежий базовый шаблон."""

    PSIPHON = {"tag": "psiphon-out", "protocol": "socks", "settings": {"address": "127.0.0.1", "port": 1080}}
    PSIPHON_RULE = {
        "type": "field",
        "network": "tcp",
        "outboundTag": "psiphon-out",
        "domain": ["geosite:google-deepmind"],
    }
    GEMINI_UDP_BLOCK = {
        "type": "field",
        "network": "udp",
        "domain": ["geosite:google-deepmind"],
        "outboundTag": "blocked",
    }

    def base(self) -> dict:
        return xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)

    def current_with_ai(self) -> dict:
        cur = self.base()
        cur["outbounds"].append(self.PSIPHON)
        cur["routing"]["rules"][1:1] = [self.GEMINI_UDP_BLOCK, self.PSIPHON_RULE]
        return cur

    def test_keeps_ai_outbound_and_rules_right_after_api_rule(self) -> None:
        merged = xui_api.merge_custom_into_base(self.base(), self.current_with_ai())
        self.assertIn("psiphon-out", [o["tag"] for o in merged["outbounds"]])
        rules = merged["routing"]["rules"]
        self.assertEqual(rules[0]["outboundTag"], "api")
        self.assertEqual(rules[1:3], [self.GEMINI_UDP_BLOCK, self.PSIPHON_RULE])

    def test_repeated_merge_is_idempotent(self) -> None:
        # Повторный запуск модуля 05 не должен дублировать ни базовые, ни пользовательские правила.
        once = xui_api.merge_custom_into_base(self.base(), self.current_with_ai())
        twice = xui_api.merge_custom_into_base(self.base(), copy.deepcopy(once))
        self.assertEqual(once, twice)

    def test_drops_stale_base_rules_from_current_template(self) -> None:
        cur = self.base()
        cur["routing"]["rules"].append({"type": "field", "outboundTag": "blocked", "ip": ["1.2.3.4"]})
        merged = xui_api.merge_custom_into_base(self.base(), cur)
        self.assertEqual(merged, self.base())


class BuildBaseTemplateTest(unittest.TestCase):
    """Базовый шаблон проекта строится поверх встроенного шаблона установленной панели."""

    def test_keeps_builtin_parts_of_installed_panel(self) -> None:
        tpl = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        # Раньше шаблон собирался с нуля: терялись RoutingService, metrics, inbound tunnel.
        self.assertIn("RoutingService", tpl["api"]["services"])
        self.assertEqual(tpl["metrics"], DEFAULT_TPL["metrics"])
        self.assertEqual(tpl["inbounds"], DEFAULT_TPL["inbounds"])
        self.assertEqual(tpl["policy"], DEFAULT_TPL["policy"])

    def test_direct_prefers_ipv4_via_sockopt_not_deprecated_freedom_key(self) -> None:
        tpl = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        direct = next(o for o in tpl["outbounds"] if o["tag"] == "direct")
        self.assertNotIn("domainStrategy", direct["settings"])
        self.assertEqual(direct["streamSettings"]["sockopt"]["domainStrategy"], "UseIPv4")
        self.assertEqual(direct["settings"]["finalRules"], DEFAULT_TPL["outbounds"][0]["settings"]["finalRules"])

    def test_appends_ru_block_rules_after_builtin_rules(self) -> None:
        tpl = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        rules = tpl["routing"]["rules"]
        self.assertEqual(rules[: len(DEFAULT_TPL["routing"]["rules"])], DEFAULT_TPL["routing"]["rules"])
        self.assertIn("ext:geosite_RU.dat:ru-available-only-inside", rules[-2]["domain"])
        self.assertEqual(rules[-1]["ip"], ["geoip:ru", "ext:geoip_RU.dat:ru"])
        self.assertEqual(tpl["routing"]["domainStrategy"], "IPIfNonMatch")

    def test_without_ru_geofiles_uses_only_builtin_categories(self) -> None:
        tpl = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=False)
        domains, ips = xui_api.template_geodata_tokens(tpl)
        self.assertFalse([t for t in domains + ips if t.startswith("ext:")])

    def test_does_not_modify_default_template(self) -> None:
        before = copy.deepcopy(DEFAULT_TPL)
        xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        self.assertEqual(DEFAULT_TPL, before)

    def test_geodata_tokens_skip_rules_without_geo_files(self) -> None:
        tpl = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        domains, ips = xui_api.template_geodata_tokens(tpl)
        self.assertEqual(domains, ["ext:geosite_RU.dat:ru-available-only-inside", "geosite:category-ru"])
        self.assertEqual(ips, ["ext:geoip_RU.dat:ru", "geoip:private", "geoip:ru"])


class FakeXrayPanel(BaseHTTPRequestHandler):
    """Панель для configure-ai: хранит шаблон Xray, проверяет geo-правила по списку известных
    категорий (как /panel/api/xray/geodata/validate), отвечает состоянием Xray."""

    template: ClassVar[dict] = {}
    known: ClassVar[set[str]] = set()
    links: ClassVar[list[str]] = []

    def log_message(self, *args: object) -> None:
        pass

    def _send(self, obj: dict) -> None:
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/p/panel/api/server/status":
            return self._send({"success": True, "obj": {"xray": {"state": "running"}}})
        if self.path == "/p/panel/api/clients/links/audit_system":
            return self._send({"success": True, "obj": self.links})
        self._send({"success": False, "msg": "404"})

    def do_POST(self) -> None:
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        form = dict(urllib.parse.parse_qsl(raw))
        if self.path == "/p/panel/api/setting/all":
            return self._send({"success": True, "obj": {}})
        if self.path == "/p/panel/api/xray/":
            return self._send({"success": True, "obj": json.dumps({"xraySetting": self.template})})
        if self.path == "/p/panel/api/xray/update":
            type(self).template = json.loads(form["xraySetting"])
            return self._send({"success": True})
        if self.path == "/p/panel/api/xray/geodata/validate":
            issues = [
                {"token": t, "reason": "categoryMissing"} for t in form["tokens"].split(",") if t not in self.known
            ]
            return self._send({"success": True, "obj": issues})
        if self.path == "/p/panel/api/server/restartXrayService":
            return self._send({"success": True})
        self._send({"success": False, "msg": "404"})


class ConfigureAiPsiphonTest(unittest.TestCase):
    """configure-ai для Psiphon: форма аутбаунда, маршруты Gemini, отказ при неизвестных категориях."""

    server: ClassVar[HTTPServer]

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = HTTPServer(("127.0.0.1", 0), FakeXrayPanel)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()

    def setUp(self) -> None:
        FakeXrayPanel.template = xui_api.build_base_xray_template(DEFAULT_TPL, geo_ru_available=True)
        domains, ips = xui_api.template_geodata_tokens(FakeXrayPanel.template)
        FakeXrayPanel.known = set(domains + ips) | {"geosite:google-deepmind", "geosite:category-ip-geo-detect"}
        self._env = os.environ.get("XUI_API_TOKEN")
        os.environ["XUI_API_TOKEN"] = "t"
        self._sleep = xui_api.time.sleep
        xui_api.time.sleep = lambda _s: None  # wait_xray_running без реальных пауз

    def tearDown(self) -> None:
        xui_api.time.sleep = self._sleep
        if self._env is None:
            os.environ.pop("XUI_API_TOKEN", None)
        else:
            os.environ["XUI_API_TOKEN"] = self._env

    def run_configure(self, mode: str, ip_detect: str = "false") -> dict:
        args = argparse.Namespace(
            panel_port=str(self.server.server_port),
            panel_path="p",
            panel_user="",
            panel_pass="",
            ai_mode=mode,
            psiphon_port="1080",
            psiphon_ip_detect=ip_detect,
        )
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            xui_api.cmd_configure_ai(args)
        return json.loads(out.getvalue())

    def test_psiphon_outbound_uses_current_socks_form_on_loopback(self) -> None:
        res = self.run_configure("psiphon")
        self.assertEqual(res["applied"], ["psiphon-out"])
        out = next(o for o in FakeXrayPanel.template["outbounds"] if o["tag"] == "psiphon-out")
        # 3x-ui 3.11 проверяет TCP-доступность исходящего только по settings.servers[].
        self.assertEqual(out["settings"], {"servers": [{"address": "127.0.0.1", "port": 1080}]})

    def test_gemini_tcp_goes_to_psiphon_and_udp_is_blocked_right_after_api(self) -> None:
        self.run_configure("psiphon", ip_detect="true")
        rules = FakeXrayPanel.template["routing"]["rules"]
        self.assertEqual(rules[0]["outboundTag"], "api")
        self.assertEqual(
            rules[1],
            {"type": "field", "network": "udp", "domain": ["geosite:google-deepmind"], "outboundTag": "blocked"},
        )
        self.assertEqual(rules[2]["outboundTag"], "psiphon-out")
        self.assertEqual(rules[2]["network"], "tcp")
        self.assertEqual(rules[2]["domain"], ["geosite:google-deepmind", "geosite:category-ip-geo-detect"])

    def test_mode_none_removes_previous_psiphon_routes(self) -> None:
        # Так модуль 06 снимает маршруты, если туннель перестал подниматься.
        self.run_configure("psiphon")
        res = self.run_configure("none")
        self.assertEqual(res["applied"], [])
        self.assertFalse([o for o in FakeXrayPanel.template["outbounds"] if o["tag"] == "psiphon-out"])
        self.assertFalse(
            [
                r
                for r in FakeXrayPanel.template["routing"]["rules"]
                if "geosite:google-deepmind" in (r.get("domain") or [])
            ]
        )

    def test_leftover_warp_routes_from_older_installs_are_removed(self) -> None:
        # WARP удалён из проекта; на нодах, установленных раньше, его аутбаунд и правило остались в шаблоне.
        FakeXrayPanel.template["outbounds"].append({"tag": "warp", "protocol": "wireguard", "settings": {}})
        FakeXrayPanel.template["routing"]["rules"].insert(
            1, {"type": "field", "outboundTag": "warp", "domain": ["geosite:openai"]}
        )
        for mode in ("none", "psiphon"):
            with self.subTest(mode=mode):
                self.run_configure(mode)
                tpl = FakeXrayPanel.template
                self.assertFalse([o for o in tpl["outbounds"] if o["tag"] == "warp"])
                self.assertFalse([r for r in tpl["routing"]["rules"] if r.get("outboundTag") == "warp"])

    def test_removed_modes_are_rejected(self) -> None:
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            orig = sys.argv
            try:
                sys.argv = ["xui_api.py", "configure-ai", "--ai-mode=warp"]
                xui_api.main()
            finally:
                sys.argv = orig

    def test_unknown_geodata_category_is_rejected_before_saving(self) -> None:
        FakeXrayPanel.known.discard("geosite:google-deepmind")
        before = copy.deepcopy(FakeXrayPanel.template)
        with self.assertRaisesRegex(RuntimeError, "geosite:google-deepmind"):
            self.run_configure("psiphon")
        self.assertEqual(FakeXrayPanel.template, before)


class ClientLinksTest(unittest.TestCase):
    """client-links: ссылки для файла учётных данных и `my3xui audit` берутся у панели как есть."""

    server: ClassVar[HTTPServer]

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = HTTPServer(("127.0.0.1", 0), FakeXrayPanel)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()

    def run_links(self) -> str:
        args = argparse.Namespace(
            panel_port=str(self.server.server_port), panel_path="p", panel_user="", panel_pass="", email="audit_system"
        )
        out = io.StringIO()
        with mock.patch.dict(os.environ, {"XUI_API_TOKEN": "t"}), contextlib.redirect_stdout(out):
            xui_api.cmd_client_links(args)
        return out.getvalue()

    def test_prints_panel_links_one_per_line(self) -> None:
        FakeXrayPanel.links = [GOOD_REALITY, GOOD_XHTTP]
        self.assertEqual(self.run_links().splitlines(), [GOOD_REALITY, GOOD_XHTTP])

    def test_no_links_is_an_error(self) -> None:
        FakeXrayPanel.links = []
        with self.assertRaisesRegex(RuntimeError, "не вернула ссылок"):
            self.run_links()


class FakePanel(BaseHTTPRequestHandler):
    """Минимальная панель с поведением 3x-ui 3.11, наблюдённым на реальной v3.11.0:
    неверный Bearer → 401; /panel/api/setting/all только POST (GET → 404);
    изменяющие запросы с cookie-сессией без X-CSRF-Token → 403, включая /login."""

    TOKEN = "good-token"
    CSRF = "csrf-123"
    seen: ClassVar[list[str]] = []

    def log_message(self, *args: object) -> None:  # тише в выводе тестов
        pass

    def _send(self, code: int, obj: dict | None = None, cookie: str | None = None) -> None:
        body = json.dumps(obj or {}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _session(self) -> bool:
        return "sess=1" in (self.headers.get("Cookie") or "")

    def do_GET(self) -> None:
        self.seen.append(f"GET {self.path}")
        if self.path == "/p/csrf-token":
            return self._send(200, {"success": True, "obj": self.CSRF}, cookie="sess=1; Path=/")
        return self._send(404)

    def do_POST(self) -> None:
        self.seen.append(f"POST {self.path}")
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        auth = self.headers.get("Authorization") or ""
        if self.path == "/p/login":
            if self.headers.get("X-CSRF-Token") != self.CSRF:
                return self._send(403)
            ok = json.loads(body or b"{}").get("password") == "-pw"
            return self._send(
                200,
                {"success": ok, "msg": "" if ok else "Invalid username or password"},
                cookie="sess=1; Path=/" if ok else None,
            )
        if self.path == "/p/panel/api/setting/all":
            if auth:
                if auth != f"Bearer {self.TOKEN}":
                    return self._send(401)
            elif not (self._session() and self.headers.get("X-CSRF-Token") == self.CSRF):
                return self._send(403)
            return self._send(200, {"success": True, "obj": {"subPort": 1}})
        if self.path == "/p/panel/api/rejected":
            return self._send(200, {"success": False, "msg": "отклонено"})
        return self._send(404)


class LoginProtocolTest(unittest.TestCase):
    """Вход в API: постоянный токен, переход на пароль при 401, проверка success:false."""

    server: ClassVar[HTTPServer]

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = HTTPServer(("127.0.0.1", 0), FakePanel)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()

    def setUp(self) -> None:
        FakePanel.seen.clear()
        self._env = os.environ.pop("XUI_API_TOKEN", None)

    def tearDown(self) -> None:
        os.environ.pop("XUI_API_TOKEN", None)
        if self._env is not None:
            os.environ["XUI_API_TOKEN"] = self._env

    def client(self, password: str = "-pw") -> xui_api.XuiApiClient:
        return xui_api.XuiApiClient(str(self.server.server_port), "p", "admin", password)

    def test_valid_token_is_used_without_csrf_or_password(self) -> None:
        os.environ["XUI_API_TOKEN"] = FakePanel.TOKEN
        api = self.client(password="")
        api.login()
        self.assertEqual(FakePanel.seen, ["POST /p/panel/api/setting/all"])

    def test_rejected_token_falls_back_to_password_login(self) -> None:
        # Регрессия этапа 2: на 401 get_settings повторял запрос GET-ом, получал 404,
        # и переход на вход по паролю не срабатывал.
        os.environ["XUI_API_TOKEN"] = "stale-token"
        api = self.client()
        api.login()
        self.assertIsNone(api.token)
        self.assertEqual(api.get_settings(), {"subPort": 1})
        self.assertNotIn("GET /p/panel/api/setting/all", FakePanel.seen)

    def test_rejected_token_without_password_fails_clearly(self) -> None:
        os.environ["XUI_API_TOKEN"] = "stale-token"
        with self.assertRaisesRegex(RuntimeError, "Нет рабочего API-токена"):
            self.client(password="").login()

    def test_wrong_password_is_reported(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "Invalid username or password"):
            self.client(password="wrong").login()

    def test_success_false_with_http_200_raises(self) -> None:
        os.environ["XUI_API_TOKEN"] = FakePanel.TOKEN
        api = self.client()
        api.login()
        with self.assertRaisesRegex(RuntimeError, "отклонил POST /panel/api/rejected: отклонено"):
            api._req("POST", "/panel/api/rejected", {})


class ArgumentFormTest(unittest.TestCase):
    """Значения, начинающиеся с «-» (ключ Reality, пароль), должны доходить до команды как есть."""

    def test_values_starting_with_dash_are_parsed_in_equals_form(self) -> None:
        got: dict[str, str] = {}
        orig_setup, orig_argv = xui_api.cmd_setup_node, sys.argv
        xui_api.cmd_setup_node = lambda a: got.update(priv=a.reality_priv, pw=a.panel_pass, limit=a.limit_ip)
        try:
            sys.argv = ["xui_api.py", "setup-node", "--reality-priv=-KgC_4cm", "--panel-pass=-Kq7!x#", "--limit-ip=3"]
            xui_api.main()
        finally:
            xui_api.cmd_setup_node, sys.argv = orig_setup, orig_argv
        self.assertEqual(got, {"priv": "-KgC_4cm", "pw": "-Kq7!x#", "limit": "3"})


class SetupNodeLimitIpTest(unittest.TestCase):
    """setup-node передаёт limitIp клиента audit_system в add_client."""

    def _run_setup_capturing_client(self, limit_ip_arg: str) -> dict:
        captured: dict = {}

        class DummyApi:
            def __init__(self, *_a: object) -> None:
                pass

            def login(self) -> None:
                pass

            def get_settings(self) -> dict:
                return {}

            def get_default_xray_template(self) -> dict:
                return copy.deepcopy(DEFAULT_TPL)

            def get_xray_template(self) -> dict:
                return copy.deepcopy(DEFAULT_TPL)

            def update_settings(self, _s: dict) -> None:
                pass

            def validate_geodata(self, _tokens: list[str], _kind: str) -> list:
                return []

            def update_xray_template(self, _tpl: dict) -> None:
                pass

            def list_clients(self) -> list:
                return []

            def list_inbounds(self) -> list:
                return [
                    {"id": 1, "tag": "inbound-reality-selfsteal", "port": 443},
                    {"id": 2, "tag": "inbound-xhttp-packetup", "port": 11443},
                ]

            def add_inbound(self, _payload: dict) -> None:
                pass

            def delete_inbound(self, _inbound_id: int) -> None:
                pass

            def add_host_group(self, _payload: dict) -> None:
                pass

            def add_client(self, client: dict, _inbounds: list) -> None:
                captured.update(client)

            def restart_xray(self) -> None:
                pass

            def wait_xray_running(self) -> None:
                pass

            def client_links(self, _email: str) -> list[str]:
                return [GOOD_REALITY, GOOD_XHTTP]

        args = argparse.Namespace(
            panel_port="41234",
            panel_path="p",
            panel_user="u",
            panel_pass="pw",
            sub_port="48123",
            sub_path="sub",
            domain=DOMAIN,
            server_ip="203.0.113.10",
            reality_priv="priv",
            reality_pub="pub",
            utls_fp="chrome",
            xhttp_path="api/v2/x",
            client_uuid=UUID,
            sub_id="subid",
            short_id_1="11111111",
            short_id_2="2222222222222222",
            enable_happ="false",
            enable_geo_mirror="false",
            geo_path="",
            limit_ip=limit_ip_arg,
        )
        with (
            mock.patch.object(xui_api, "XuiApiClient", DummyApi),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            xui_api.cmd_setup_node(args)
        return captured

    def test_passes_explicit_limit_ip(self) -> None:
        self.assertEqual(self._run_setup_capturing_client("3")["limitIp"], 3)

    def test_defaults_limit_ip_to_zero(self) -> None:
        self.assertEqual(self._run_setup_capturing_client("")["limitIp"], 0)

    def test_xhttp_inbound_configures_trusted_x_forwarded_for(self) -> None:
        payload = xui_api.build_xhttp_inbound_payload("🌐 Node", DOMAIN, "api/v2/xh")
        stream = json.loads(payload["streamSettings"])
        self.assertEqual(stream["sockopt"]["trustedXForwardedFor"], ["X-Forwarded-For"])

    def test_preserves_existing_clients_including_user1_and_reattaches_with_vision_flow(self) -> None:
        state = {
            "inbounds": [
                {"id": 1, "tag": "in-443-tcp", "port": 443, "enable": True},
                {"id": 2, "tag": "in-11443-tcp", "port": 11443, "enable": True},
                {"id": 99, "tag": "custom-wg", "port": 51820, "enable": True},
            ],
            "clients": [
                {"email": "audit_system", "uuid": "old-uuid", "inboundIds": [1, 2]},
                {"email": "user1", "uuid": "22222222-2222-4222-8222-222222222222", "inboundIds": [1, 2]},
                {"email": "alice", "uuid": "33333333-3333-4333-8333-333333333333", "inboundIds": [1, 2]},
                {"email": "wg_only", "uuid": "", "inboundIds": [99]},
            ],
            "next_id": 100,
            "deleted_clients": [],
            "deleted_inbounds": [],
            "bulk_attached": [],
            "bulk_flow": [],
        }

        class DummyApi:
            def __init__(self, *_a: object) -> None:
                pass

            def login(self) -> None:
                pass

            def get_settings(self) -> dict:
                return {}

            def get_default_xray_template(self) -> dict:
                return copy.deepcopy(DEFAULT_TPL)

            def get_xray_template(self) -> dict:
                return copy.deepcopy(DEFAULT_TPL)

            def update_settings(self, _s: dict) -> None:
                pass

            def validate_geodata(self, _tokens: list[str], _kind: str) -> list:
                return []

            def update_xray_template(self, _tpl: dict) -> None:
                pass

            def list_clients(self) -> list:
                return copy.deepcopy(state["clients"])

            def delete_client(self, email: str) -> None:
                state["deleted_clients"].append(email)

            def list_inbounds(self) -> list:
                return copy.deepcopy(state["inbounds"])

            def delete_inbound(self, inbound_id: int) -> None:
                state["deleted_inbounds"].append(inbound_id)
                state["inbounds"] = [ib for ib in state["inbounds"] if ib["id"] != inbound_id]

            def add_inbound(self, payload: dict) -> None:
                ib = copy.deepcopy(payload)
                ib["id"] = state["next_id"]
                state["next_id"] += 1
                state["inbounds"].append(ib)

            def add_host_group(self, _payload: dict) -> None:
                pass

            def add_client(self, _client: dict, _inbounds: list) -> None:
                pass

            def bulk_attach_clients(self, emails: list[str], inbound_ids: list[int]) -> dict:
                state["bulk_attached"].append((list(emails), list(inbound_ids)))
                return {"success": True, "obj": {"attached": len(emails), "errors": []}}

            def bulk_adjust_flow(self, emails: list[str], flow: str) -> dict:
                state["bulk_flow"].append((list(emails), flow))
                return {"success": True, "obj": {"adjusted": len(emails)}}

            def restart_xray(self) -> None:
                pass

            def wait_xray_running(self) -> None:
                pass

            def client_links(self, _email: str) -> list[str]:
                return [GOOD_REALITY, GOOD_XHTTP]

        args = argparse.Namespace(
            panel_port="41234",
            panel_path="p",
            panel_user="u",
            panel_pass="pw",
            sub_port="48123",
            sub_path="sub",
            domain=DOMAIN,
            server_ip="203.0.113.10",
            reality_priv="priv",
            reality_pub="pub",
            utls_fp="chrome",
            xhttp_path="api/v2/x",
            client_uuid=UUID,
            sub_id="subid",
            short_id_1="11111111",
            short_id_2="2222222222222222",
            enable_happ="false",
            enable_geo_mirror="false",
            geo_path="",
            limit_ip="0",
        )
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", DummyApi),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_setup_node(args)

        res = json.loads(out.getvalue())
        self.assertEqual(res["preserved_clients"], 2)
        self.assertEqual(state["deleted_clients"], ["audit_system"])
        self.assertEqual(state["deleted_inbounds"], [1, 2])
        self.assertEqual(state["bulk_attached"], [(["user1", "alice"], [100, 101])])
        self.assertEqual(state["bulk_flow"], [(["user1", "alice"], "xtls-rprx-vision")])


class DetectCountryLabelTest(unittest.TestCase):
    """Определение страны сервера по IP с резервными GeoIP-источниками."""

    @staticmethod
    def _fake_urlopen(mapping: dict[str, dict | Exception]):
        class _Resp:
            def __init__(self, payload: dict) -> None:
                self._raw = json.dumps(payload).encode("utf-8")

            def read(self) -> bytes:
                return self._raw

            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return False

        def _open(req, timeout=6):
            _ = timeout
            url = req.full_url if hasattr(req, "full_url") else str(req)
            for prefix, outcome in mapping.items():
                if url.startswith(prefix):
                    if isinstance(outcome, Exception):
                        raise outcome
                    return _Resp(outcome)
            raise RuntimeError(f"Unexpected URL: {url}")

        return _open

    def test_prefers_ipinfo_nl_over_stale_ip_api(self) -> None:
        fake = self._fake_urlopen(
            {
                "https://ipinfo.io/": {"country": "NL"},
                "http://ip-api.com/": {"status": "success", "country": "Germany", "countryCode": "DE"},
            }
        )
        with mock.patch.object(xui_api.urllib.request, "urlopen", side_effect=fake):
            self.assertEqual(xui_api.detect_country_label("177.202.70.160"), "🇳🇱 Нидерланды")

    def test_falls_back_to_ipwho_and_ip_api(self) -> None:
        fake = self._fake_urlopen(
            {
                "https://ipinfo.io/": RuntimeError("timeout"),
                "https://ipwho.is/": {"success": True, "country": "Finland", "country_code": "FI"},
            }
        )
        with mock.patch.object(xui_api.urllib.request, "urlopen", side_effect=fake):
            self.assertEqual(xui_api.detect_country_label("203.0.113.10"), "🇫🇮 Финляндия")

    def test_returns_node_when_all_providers_fail(self) -> None:
        with mock.patch.object(xui_api.urllib.request, "urlopen", side_effect=RuntimeError("offline")):
            self.assertEqual(xui_api.detect_country_label("203.0.113.10"), "🌐 Node")


class SubscriptionSettingsTest(unittest.TestCase):
    """Настройки JSON-подписки и профилей Happ/INCY."""

    def test_routing_uris_use_client_specific_schemes(self) -> None:
        happ = xui_api.build_happ_routing_uri(DOMAIN, "assets/geo/123", use_mirror=True)
        incy = xui_api.build_incy_routing_uri()
        self.assertTrue(happ.startswith("happ://routing/onadd/"))
        self.assertTrue(incy.startswith("incy://routing/onadd/"))
        happ_payload = json.loads(base64.b64decode(happ.removeprefix("happ://routing/onadd/")).decode("utf-8"))
        self.assertEqual(happ_payload["Geositeurl"], f"https://{DOMAIN}/assets/geo/123/geosite.dat")

        incy_b64 = incy.removeprefix("incy://routing/onadd/")
        self.assertEqual(len(incy_b64), 1572)
        self.assertTrue(incy_b64.endswith("In0K"))
        incy_raw = base64.b64decode(incy_b64).decode("utf-8")
        self.assertTrue(incy_raw.endswith("\n"))
        incy_payload = json.loads(incy_raw)
        self.assertEqual(incy_payload["Name"], "RoscomVPN")
        self.assertEqual(incy_payload["RemoteDns"], "8.8.8.8")
        self.assertEqual(incy_payload["DomesticDns"], "77.88.8.8")
        self.assertEqual(incy_payload["RemoteDNSType"], "DoH")
        self.assertEqual(incy_payload["RemoteDNSDomain"], "https://8.8.8.8/dns-query")
        self.assertEqual(incy_payload["DomesticDNSType"], "DoH")
        self.assertEqual(incy_payload["DomesticDNSDomain"], "https://77.88.8.8/dns-query")
        self.assertEqual(
            incy_payload["Geoipurl"],
            "https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/geoip.dat",
        )
        self.assertEqual(
            incy_payload["Geositeurl"],
            "https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/geosite.dat",
        )
        self.assertEqual(incy_payload["LastUpdated"], "1797183064")
        self.assertEqual(
            incy_payload["DnsHosts"],
            {"lkfl2.nalog.ru": "213.24.64.175", "lknpd.nalog.ru": "213.24.64.181"},
        )
        self.assertIn("geosite:whitelist", incy_payload["DirectSites"])
        self.assertEqual(incy_payload["DirectIp"], ["geoip:private", "geoip:direct"])
        self.assertIn("geosite:google-play", incy_payload["ProxySites"])
        self.assertEqual(incy_payload["BlockSites"], ["geosite:win-spy", "geosite:torrent", "geosite:category-ads"])
        self.assertEqual(incy_payload["DomainStrategy"], "IPIfNonMatch")
        self.assertEqual(incy_payload["FakeDNS"], "false")

    def test_sub_json_rules_avoid_nonstandard_ru_available_only_inside(self) -> None:
        rules = xui_api.build_sub_json_rules()
        serialized = json.dumps(rules)
        self.assertNotIn("ru-available-only-inside", serialized)
        self.assertNotIn("ext:", serialized)
        self.assertIn("geosite:category-ru", serialized)
        self.assertIn("geoip:ru", serialized)

    def test_apply_subscription_settings_configures_incy_and_json_rules(self) -> None:
        class DummyApi:
            def __init__(self, current: dict) -> None:
                self.current = current
                self.updated: dict | None = None

            def get_settings(self) -> dict:
                return dict(self.current)

            def update_settings(self, settings_obj: dict) -> None:
                self.updated = dict(settings_obj)

        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.env"
            state.write_text("DOMAIN=node.example.com\nSUB_JSON_PATH=old\n", encoding="utf-8")
            api = DummyApi({"subJsonPath": "/"})
            sub_json_path = xui_v311_post.apply_subscription_settings(
                api,
                {"DOMAIN": DOMAIN, "GEO_PATH": "assets/geo/abc", "ENABLE_GEO_MIRROR": "true", "ENABLE_HAPP": "true"},
                state_path=state,
            )
            self.assertTrue(sub_json_path)
            self.assertIsNotNone(api.updated)
            assert api.updated is not None
            self.assertTrue(api.updated["subEnable"])
            self.assertTrue(api.updated["subJsonEnable"])
            self.assertEqual(api.updated["subJsonPath"], f"/{sub_json_path}/")
            self.assertEqual(api.updated["subJsonURI"], f"https://{DOMAIN}/{sub_json_path}/")
            self.assertTrue(api.updated["subRoutingRules"].startswith("happ://routing/onadd/"))
            self.assertEqual(api.updated["subIncyRoutingRules"], xui_api.build_incy_routing_uri())
            self.assertNotIn("ru-available-only-inside", api.updated["subJsonRules"])
            self.assertIn(f"SUB_JSON_PATH={sub_json_path}", state.read_text(encoding="utf-8").splitlines())

            expected_per_app = (
                "org.telegram.messenger, com.whatsapp, com.instagram.android, "
                "com.google.android.youtube, com.twitter.android, com.facebook.katana, "
                "com.google.android.apps.youtube.music, com.spotify.music, com.netflix.mediaclient"
            )
            expected_client_settings = {
                "subHappAutoDetect": True,
                "happLinkEnable": True,
                "subEnableRouting": True,
                "subHappNoLimit": False,
                "subHideSettings": True,
                "subHappSubInfoColor": "blue",
                "subHappSubExpire": True,
                "subHappNotificationExpire": True,
                "subHappTunMode": "",
                "subHappTunType": "",
                "subHappExcludeApns": True,
                "subHappPingType": "proxy",
                "subHappLocalProxyAuth": "auto",
                "subHappAutoConnect": False,
                "subHappAutoConnectType": "lowestdelay",
                "subHappPerAppMode": "on",
                "subHappPerAppList": expected_per_app,
                "subIncyAppAutoDetect": True,
                "subIncySortOrder": "ping",
                "subIncyHideUrl": "1",
                "subIncyHideCheck": "",
                "subIncyNoLimitEnabled": "1",
                "subIncyPerAppEnable": "1",
                "subIncyPerAppMode": "proxy",
                "subIncyPerAppList": expected_per_app,
                "subIncyEnableRouting": True,
            }
            for key, val in expected_client_settings.items():
                self.assertEqual(api.updated[key], val, msg=f"unexpected value for {key}")

    def test_apply_subscription_settings_respects_disabled_routing(self) -> None:
        class DummyApi:
            def __init__(self) -> None:
                self.updated: dict | None = None

            def get_settings(self) -> dict:
                return {"subJsonPath": "/subjson/"}

            def update_settings(self, settings_obj: dict) -> None:
                self.updated = dict(settings_obj)

        api = DummyApi()
        sub_json_path = xui_v311_post.apply_subscription_settings(
            api,
            {"DOMAIN": DOMAIN, "ENABLE_HAPP": "false"},
            state_path=None,
        )
        self.assertEqual(sub_json_path, "subjson")
        assert api.updated is not None
        self.assertTrue(api.updated["subJsonEnable"])
        self.assertFalse(api.updated["subEnableRouting"])
        self.assertFalse(api.updated["subIncyEnableRouting"])
        self.assertEqual(api.updated["subJsonRules"], "")
        self.assertEqual(api.updated["subRoutingRules"], "")
        self.assertEqual(api.updated["subIncyRoutingRules"], "")
        self.assertNotIn("subRateLimitEnable", api.updated)

    def test_apply_subscription_settings_enables_sub_rate_limit_on_312_plus(self) -> None:
        class DummyApi:
            def __init__(self, current: dict) -> None:
                self.current = current
                self.updated: dict | None = None

            def get_settings(self) -> dict:
                return dict(self.current)

            def update_settings(self, settings_obj: dict) -> None:
                self.updated = dict(settings_obj)

        api_default = DummyApi({"subJsonPath": "/subjson/", "subRateLimitEnable": False, "subRateLimit": 0})
        xui_v311_post.apply_subscription_settings(
            api_default,
            {"DOMAIN": DOMAIN, "ENABLE_HAPP": "false"},
            state_path=None,
        )
        assert api_default.updated is not None
        self.assertTrue(api_default.updated["subRateLimitEnable"])
        self.assertEqual(api_default.updated["subRateLimit"], 60)

        api_custom = DummyApi({"subJsonPath": "/subjson/", "subRateLimitEnable": False, "subRateLimit": 120})
        xui_v311_post.apply_subscription_settings(
            api_custom,
            {"DOMAIN": DOMAIN, "ENABLE_HAPP": "false"},
            state_path=None,
        )
        assert api_custom.updated is not None
        self.assertTrue(api_custom.updated["subRateLimitEnable"])
        self.assertEqual(api_custom.updated["subRateLimit"], 120)


class WaitXrayRunningTest(unittest.TestCase):
    """Ожидание устойчивого запуска Xray по /panel/api/server/status."""

    @staticmethod
    def _client_with_status(xray_status: dict) -> xui_api.XuiApiClient:
        client = xui_api.XuiApiClient("41234", "p", "u", "pw")
        client._req = mock.MagicMock(return_value={"success": True, "obj": {"xray": xray_status}})
        return client

    def test_succeeds_when_running_without_error_msg(self) -> None:
        client = self._client_with_status({"state": "running", "errorMsg": ""})
        with mock.patch.object(xui_api.time, "sleep"):
            client.wait_xray_running(timeout=5.0, settle=0.0, stable_polls=2)

    def test_raises_when_running_with_held_back_error_msg(self) -> None:
        client = self._client_with_status({"state": "running", "errorMsg": "config refused: tcp :443 already in use"})
        with mock.patch.object(xui_api.time, "sleep"), self.assertRaises(RuntimeError) as ctx:
            client.wait_xray_running(timeout=5.0, settle=0.0, stable_polls=2)
        self.assertIn("Xray не запустился после применения конфигурации", str(ctx.exception))
        self.assertIn("config refused", str(ctx.exception))

    def test_raises_when_state_is_error(self) -> None:
        client = self._client_with_status({"state": "error", "errorMsg": "bind failed"})
        with mock.patch.object(xui_api.time, "sleep"), self.assertRaises(RuntimeError) as ctx:
            client.wait_xray_running(timeout=5.0, settle=0.0, stable_polls=2)
        self.assertIn("bind failed", str(ctx.exception))


class RecreateInboundsTest(unittest.TestCase):
    """Пересоздание стандартных инбаундов (inbounds-status и recreate-inbounds) без потери клиентов."""

    def _make_dummy_api(self, inbounds: list[dict], clients: list[dict], links_fn=None):
        state = {
            "inbounds": copy.deepcopy(inbounds),
            "clients": copy.deepcopy(clients),
            "next_id": max((ib["id"] for ib in inbounds), default=0) + 1,
            "deleted_inbounds": [],
            "added_inbounds": [],
            "added_hosts": [],
            "added_clients": [],
            "bulk_attached": [],
            "bulk_flow": [],
            "restarted": 0,
            "waited": 0,
        }

        class DummyApi:
            def __init__(self, *_a: object) -> None:
                pass

            def login(self) -> None:
                pass

            def list_inbounds(self) -> list[dict]:
                return copy.deepcopy(state["inbounds"])

            def list_clients(self) -> list[dict]:
                return copy.deepcopy(state["clients"])

            def delete_inbound(self, inbound_id: int) -> None:
                state["deleted_inbounds"].append(inbound_id)
                state["inbounds"] = [ib for ib in state["inbounds"] if ib["id"] != inbound_id]

            def add_inbound(self, payload: dict) -> dict:
                ib = copy.deepcopy(payload)
                ib["id"] = state["next_id"]
                state["next_id"] += 1
                state["inbounds"].append(ib)
                state["added_inbounds"].append(ib)
                return ib

            def add_host_group(self, payload: dict) -> None:
                state["added_hosts"].append(copy.deepcopy(payload))

            def add_client(self, client: dict, inbound_ids: list[int]) -> None:
                state["added_clients"].append((copy.deepcopy(client), list(inbound_ids)))

            def bulk_attach_clients(self, emails: list[str], inbound_ids: list[int]) -> dict:
                state["bulk_attached"].append((list(emails), list(inbound_ids)))
                return {"success": True, "obj": {"attached": len(emails), "errors": []}}

            def bulk_adjust_flow(self, emails: list[str], flow: str) -> dict:
                state["bulk_flow"].append((list(emails), flow))
                return {"success": True, "obj": {"adjusted": len(emails)}}

            def restart_xray(self) -> None:
                state["restarted"] += 1

            def wait_xray_running(self) -> None:
                state["waited"] += 1

            def client_links(self, _email: str) -> list[str]:
                if links_fn is not None:
                    return links_fn(state["inbounds"])
                tags = {ib.get("tag") for ib in state["inbounds"]}
                out = []
                if xui_api.REALITY_TAG in tags:
                    out.append(GOOD_REALITY)
                if xui_api.XHTTP_TAG in tags:
                    out.append(GOOD_XHTTP)
                return out

        return DummyApi, state

    def _recreate_args(self, target: str = "all", attach: str = "true", restore_audit: str = "true"):
        return argparse.Namespace(
            panel_port="41234",
            panel_path="p",
            panel_user="u",
            panel_pass="pw",
            domain=DOMAIN,
            server_ip="203.0.113.10",
            reality_priv="priv-key",
            reality_pub="pub-key",
            utls_fp="firefox",
            xhttp_path="api/v2/xh",
            client_uuid=UUID,
            sub_id="subid",
            short_id_1="11111111",
            short_id_2="2222222222222222",
            limit_ip="3",
            target=target,
            attach_clients=attach,
            restore_audit_client=restore_audit,
        )

    def test_recreate_both_after_accidental_deletion_restores_inbounds_and_reattaches_vless_clients(self) -> None:
        custom_ib = {
            "id": 99,
            "tag": "custom-wg",
            "port": 51820,
            "enable": True,
            "remark": "WG",
            "protocol": "wireguard",
        }
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": []},
            {"email": "alice", "uuid": "22222222-2222-4222-8222-222222222222", "inboundIds": []},
            {"email": "wg_only", "uuid": "", "inboundIds": [99]},
        ]
        dummy_cls, state = self._make_dummy_api([custom_ib], clients)
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🇳🇱 Нидерланды"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("all"))

        res = json.loads(out.getvalue())
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["recreated"], ["reality", "xhttp"])
        self.assertEqual(res["attached_clients"], ["audit_system", "alice"])
        self.assertFalse(res["audit_created"])
        self.assertEqual(state["deleted_inbounds"], [])
        self.assertIn(99, [ib["id"] for ib in state["inbounds"]])
        added_tags = [ib["tag"] for ib in state["added_inbounds"]]
        self.assertEqual(added_tags, [xui_api.REALITY_TAG, xui_api.XHTTP_TAG])
        self.assertEqual(len(state["added_hosts"]), 2)
        self.assertEqual(state["bulk_attached"], [(["audit_system", "alice"], [100, 101])])
        self.assertEqual(state["bulk_flow"], [(["audit_system", "alice"], "xtls-rprx-vision")])
        self.assertEqual(state["restarted"], 1)
        self.assertEqual(state["waited"], 1)

    def test_recreate_missing_only_recreates_deleted_inbound_and_preserves_existing(self) -> None:
        existing_xhttp = {
            "id": 2,
            "tag": xui_api.XHTTP_TAG,
            "port": xui_api.XHTTP_PORT,
            "enable": True,
            "remark": "🇳🇱 Нидерланды - XHTTP",
            "protocol": "vless",
        }
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": [2]},
            {"email": "bob", "uuid": "33333333-3333-4333-8333-333333333333", "inboundIds": [2]},
        ]
        dummy_cls, state = self._make_dummy_api([existing_xhttp], clients)
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🇳🇱 Нидерланды"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("missing"))

        res = json.loads(out.getvalue())
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["recreated"], ["reality"])
        self.assertEqual(state["deleted_inbounds"], [])
        self.assertEqual([ib["tag"] for ib in state["added_inbounds"]], [xui_api.REALITY_TAG])
        self.assertEqual(state["bulk_attached"][0], (["audit_system", "bob"], [3]))
        self.assertEqual(state["bulk_flow"], [(["audit_system", "bob"], "xtls-rprx-vision")])

    def test_recreate_missing_is_noop_when_both_exist(self) -> None:
        inbounds = [
            {"id": 1, "tag": xui_api.REALITY_TAG, "port": 443, "enable": True},
            {"id": 2, "tag": xui_api.XHTTP_TAG, "port": 11443, "enable": True},
        ]
        dummy_cls, state = self._make_dummy_api(inbounds, [])
        out = io.StringIO()
        with mock.patch.object(xui_api, "XuiApiClient", dummy_cls), contextlib.redirect_stdout(out):
            xui_api.cmd_recreate_inbounds(self._recreate_args("missing"))

        res = json.loads(out.getvalue())
        self.assertEqual(res["status"], "noop")
        self.assertEqual(res["recreated"], [])
        self.assertEqual(state["deleted_inbounds"], [])
        self.assertEqual(state["added_inbounds"], [])
        self.assertEqual(state["restarted"], 0)

    def test_recreate_creates_audit_system_when_missing(self) -> None:
        dummy_cls, state = self._make_dummy_api([], [])
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("all"))

        res = json.loads(out.getvalue())
        self.assertTrue(res["audit_created"])
        self.assertEqual(len(state["added_clients"]), 1)
        client, ib_ids = state["added_clients"][0]
        self.assertEqual(client["email"], "audit_system")
        self.assertEqual(client["id"], UUID)
        self.assertEqual(client["limitIp"], 3)
        self.assertEqual(ib_ids, [1, 2])

    def test_recreate_respects_no_attach_clients(self) -> None:
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": []},
            {"email": "alice", "uuid": "22222222-2222-4222-8222-222222222222", "inboundIds": []},
        ]
        dummy_cls, state = self._make_dummy_api([], clients)
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("all", attach="false"))

        res = json.loads(out.getvalue())
        self.assertEqual(res["attached_clients"], ["audit_system"])
        self.assertEqual(state["bulk_attached"], [(["audit_system"], [1, 2])])

    def test_recreate_xhttp_only_does_not_touch_reality(self) -> None:
        inbounds = [
            {"id": 1, "tag": xui_api.REALITY_TAG, "port": 443, "enable": True},
            {"id": 2, "tag": xui_api.XHTTP_TAG, "port": 11443, "enable": True},
        ]
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": [1, 2]},
            {"email": "alice", "uuid": "22222222-2222-4222-8222-222222222222", "inboundIds": [1, 2]},
        ]
        dummy_cls, state = self._make_dummy_api(inbounds, clients)
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("xhttp"))

        self.assertEqual(state["deleted_inbounds"], [2])
        self.assertEqual([ib["tag"] for ib in state["added_inbounds"]], [xui_api.XHTTP_TAG])
        self.assertEqual(state["bulk_attached"][0], (["audit_system", "alice"], [3]))

    def test_inbounds_status_reports_present_missing_and_detached_clients(self) -> None:
        inbounds = [
            {
                "id": 2,
                "tag": xui_api.XHTTP_TAG,
                "port": 11443,
                "enable": True,
                "remark": "NL - XHTTP",
                "protocol": "vless",
            },
            {"id": 9, "tag": "extra", "port": 20000, "enable": True, "remark": "Extra", "protocol": "trojan"},
        ]
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": [2]},
            {"email": "detached_user", "uuid": "44444444-4444-4444-8444-444444444444", "inboundIds": []},
        ]
        dummy_cls, _state = self._make_dummy_api(inbounds, clients)
        args = argparse.Namespace(panel_port="41234", panel_path="p", panel_user="u", panel_pass="pw")
        out = io.StringIO()
        with mock.patch.object(xui_api, "XuiApiClient", dummy_cls), contextlib.redirect_stdout(out):
            xui_api.cmd_inbounds_status(args)

        res = json.loads(out.getvalue())
        self.assertFalse(res["reality"]["present"])
        self.assertTrue(res["xhttp"]["present"])
        self.assertEqual(len(res["other_inbounds"]), 1)
        self.assertEqual(res["clients"]["total"], 2)
        self.assertEqual(res["clients"]["detached"], 1)
        self.assertTrue(res["clients"]["audit_system"]["exists"])
        self.assertFalse(res["clients"]["audit_system"]["on_reality"])
        self.assertTrue(res["clients"]["audit_system"]["on_xhttp"])

    def test_recreate_xhttp_recognizes_surviving_reality_by_port_with_legacy_tag(self) -> None:
        inbounds = [
            {"id": 1, "tag": "in-443-tcp", "port": 443, "enable": True},
        ]
        clients = [
            {"email": "alice", "uuid": "22222222-2222-4222-8222-222222222222", "inboundIds": [1]},
        ]
        dummy_cls, state = self._make_dummy_api(
            inbounds,
            clients,
            links_fn=lambda _ibs: [GOOD_REALITY, GOOD_XHTTP],
        )
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("xhttp"))

        res = json.loads(out.getvalue())
        self.assertTrue(res["audit_created"])
        client, ib_ids = state["added_clients"][0]
        self.assertEqual(client["email"], "audit_system")
        self.assertEqual(ib_ids, [1, 2])
        self.assertEqual(state["bulk_attached"], [(["alice"], [2])])

    def test_recreate_xhttp_adjusts_audit_flow_on_surviving_legacy_reality_tag(self) -> None:
        inbounds = [
            {"id": 1, "tag": "in-443-tcp", "port": 443, "enable": True},
            {"id": 2, "tag": "in-11443-tcp", "port": 11443, "enable": True},
        ]
        clients = [
            {"email": "audit_system", "uuid": UUID, "inboundIds": [1, 2]},
        ]
        dummy_cls, state = self._make_dummy_api(
            inbounds,
            clients,
            links_fn=lambda _ibs: [GOOD_REALITY, GOOD_XHTTP],
        )
        out = io.StringIO()
        with (
            mock.patch.object(xui_api, "XuiApiClient", dummy_cls),
            mock.patch.object(xui_api, "detect_country_label", return_value="🌐 Node"),
            contextlib.redirect_stdout(out),
        ):
            xui_api.cmd_recreate_inbounds(self._recreate_args("xhttp"))

        self.assertEqual(state["bulk_attached"], [(["audit_system"], [3]), (["audit_system"], [1])])
        self.assertEqual(state["bulk_flow"], [(["audit_system"], "xtls-rprx-vision")])

    def test_verify_client_links_supports_single_transport(self) -> None:
        xui_api.verify_client_links([GOOD_REALITY], UUID, DOMAIN, transports=("tcp",))
        xui_api.verify_client_links([GOOD_XHTTP], UUID, DOMAIN, transports=("xhttp",))


class UpdateGeofilesTest(unittest.TestCase):
    """Поштучное обновление geo-файлов (обход WriteTimeout=30s в 3x-ui 3.12+)."""

    def test_updates_each_geofile_individually(self) -> None:
        client = xui_api.XuiApiClient("41234", "p", "u", "pw")
        calls: list[str] = []

        def fake_req(method: str, endpoint: str, _data=None, **_kw):
            self.assertEqual(method, "POST")
            calls.append(endpoint)
            return {"success": True, "msg": "ok"}

        client._req = fake_req
        res = client.update_geofiles()
        self.assertTrue(res["success"])
        self.assertEqual(calls, [f"/panel/api/server/updateGeofile/{name}" for name in xui_api.GEOFILE_NAMES])

    def test_retries_single_file_after_remote_disconnected(self) -> None:
        client = xui_api.XuiApiClient("41234", "p", "u", "pw")
        attempts: dict[str, int] = {}

        def fake_req(_method: str, endpoint: str, _data=None, **_kw):
            attempts[endpoint] = attempts.get(endpoint, 0) + 1
            if endpoint.endswith("/geosite_RU.dat") and attempts[endpoint] == 1:
                raise http.client.RemoteDisconnected("Remote end closed connection without response")
            return {"success": True, "msg": "ok"}

        client._req = fake_req
        with mock.patch.object(xui_api.time, "sleep"):
            client.update_geofiles()
        self.assertEqual(attempts["/panel/api/server/updateGeofile/geosite_RU.dat"], 2)

    def test_raises_after_exhausting_retries_on_remote_disconnected(self) -> None:
        client = xui_api.XuiApiClient("41234", "p", "u", "pw")
        client._req = mock.MagicMock(side_effect=http.client.RemoteDisconnected("closed"))
        with mock.patch.object(xui_api.time, "sleep"), self.assertRaises(http.client.RemoteDisconnected):
            client.update_geofiles()
        self.assertEqual(client._req.call_count, 3)


if __name__ == "__main__":
    unittest.main()
