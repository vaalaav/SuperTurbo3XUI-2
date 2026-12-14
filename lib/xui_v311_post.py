#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import pathlib
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import xui_api  # noqa: E402 — импорт после добавления каталога lib в sys.path


def _is_truthy(val: str | None, default: bool = False) -> bool:
    if val is None or not val.strip():
        return default
    return val.strip().lower() in ("true", "y", "yes", "1")


def apply_subscription_settings(
    api: xui_api.XuiApiClient,
    env: dict[str, str],
    state_path: pathlib.Path | None = pathlib.Path("/etc/3xui-node/state.env"),
) -> str:
    """Настраивает JSON-подписку и роутинг Happ/INCY в панели 3x-ui >= 3.11.0."""
    s = api.get_settings()
    raw_jp = (s.get("subJsonPath") or "").strip("/")
    jp = f"/{raw_jp or os.urandom(8).hex()}/"
    enable_routing = _is_truthy(env.get("ENABLE_HAPP"), default=True)
    use_mirror = _is_truthy(env.get("ENABLE_GEO_MIRROR"), default=False)

    s["subEnable"] = True
    s["subJsonEnable"] = True
    s["subJsonPath"] = jp
    s["subJsonURI"] = f"https://{env['DOMAIN']}{jp}"

    # В 3x-ui >= 3.12.0 доступен встроенный rate-limit подписки (429 Retry-After, учитывает trustedProxyCIDRs).
    if "subRateLimitEnable" in s:
        s["subRateLimitEnable"] = True
        raw_rl = s.get("subRateLimit")
        if not isinstance(raw_rl, int) or isinstance(raw_rl, bool) or raw_rl <= 0:
            s["subRateLimit"] = 60

    if enable_routing:
        happ_uri = xui_api.build_happ_routing_uri(env["DOMAIN"], env.get("GEO_PATH", ""), use_mirror)
        incy_uri = xui_api.build_incy_routing_uri()
        jr = json.dumps(xui_api.build_sub_json_rules())
        for k in (
            "subHappAutoDetect",
            "happLinkEnable",
            "subEnableRouting",
            "subIncyAppAutoDetect",
            "subIncyEnableRouting",
        ):
            s[k] = True
        s.update(subJsonRules=jr, subRoutingRules=happ_uri, subIncyRoutingRules=incy_uri)
    else:
        for k in ("subEnableRouting", "subIncyEnableRouting"):
            s[k] = False
        s.update(subJsonRules="", subRoutingRules="", subIncyRoutingRules="")

    api.update_settings(s)
    sub_json_path = jp.strip("/")
    if state_path is not None and state_path.exists():
        ls = [line for line in state_path.read_text().splitlines() if not line.startswith("SUB_JSON_PATH=")]
        state_path.write_text("\n".join(ls + [f"SUB_JSON_PATH={sub_json_path}"]) + "\n")
    return sub_json_path


def main() -> None:
    e = os.environ
    # Постоянный токен проекта (ensure_xui_api_token в lib/common.sh). Вызов -getApiToken здесь
    # перевыпускал бы токен при каждом запуске и аннулировал предыдущий.
    tok = e.get("XUI_API_TOKEN", "").strip()
    if not tok:
        sys.exit("XUI_API_TOKEN не задан: модуль должен вызвать ensure_xui_api_token перед этим скриптом.")
    api = xui_api.XuiApiClient(e["PANEL_PORT"], e["PANEL_PATH"], e.get("PANEL_USER", ""), e.get("PANEL_PASS", ""))
    api.login()
    apply_subscription_settings(api, dict(e))


if __name__ == "__main__":
    main()
