"""Перекрёстная проверка другой моделью (Gemini) через локальный Antigravity.

Зачем: код и расчёты пишет один ИИ-агент (Claude Code), а проверяет модель другого
вендора, у которой нет нашего контекста. Так ловятся ошибки, которые автор не видит.

Как работает: Antigravity запускает на ноутбуке language server на 127.0.0.1.
Адрес и CSRF-токен берутся из ~/.gemini/antigravity/daemon/hub_<порт>.json.
Скрипт создаёт беседу (StartCascade), отправляет промпт (SendUserCascadeMessage)
и ждёт ответ (GetCascadeTrajectory). Это внутренний API Antigravity, не публичный
контракт; клиент упрощён из рабочего проекта автора.

Примеры:
    python scripts/cross_review.py --list-models
    python scripts/cross_review.py --prompt docs/reviews/prompts/01_blind_recalc.md \
        --attach "Тестовое задание.md" --out docs/reviews/01_blind_recalc.gemini.md

Только stdlib, зависимостей нет.
"""

from __future__ import annotations

import argparse
import json
import re
import socket
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

SERVICE = "exa.language_server_pb.LanguageServerService"
SOURCE = "CORTEX_TRAJECTORY_SOURCE_AGENT_API"
STEP_PLANNER = "CORTEX_STEP_TYPE_PLANNER_RESPONSE"
STEP_DONE = "CORTEX_STEP_STATUS_DONE"
DAEMON_DIR = Path.home() / ".gemini" / "antigravity" / "daemon"

NO_TOOLS = (
    "Работай как рецензент без инструментов: не читай и не создавай файлы, не запускай команды. "
    "Всё нужное есть в этом сообщении. Ответь одним сообщением в Markdown."
)


def normalize(label: str) -> str:
    """«Gemini 4 Hydrogen (High)» -> «gemini-4-hydrogen-high»."""
    return re.sub(r"[^a-z0-9.]+", "-", label.lower()).strip("-")


def port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            return True
    except OSError:
        return False


def discover() -> tuple[str, str]:
    files = sorted(DAEMON_DIR.glob("hub_*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
    for f in files:
        try:
            info = json.loads(f.read_text(encoding="utf-8"))
            port, token = int(info.get("httpPort") or 0), info.get("csrfToken")
        except (OSError, ValueError, TypeError):
            continue
        if token and port_open(port):
            return f"127.0.0.1:{port}", str(token)
    sys.exit("Antigravity не запущен: не найден работающий language server. Запусти Antigravity и повтори.")


class Antigravity:
    def __init__(self) -> None:
        self.address, self.token = discover()

    def call(self, method: str, body: dict) -> dict:
        req = urllib.request.Request(
            f"http://{self.address}/{SERVICE}/{method}",
            data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json", "x-codeium-csrf-token": self.token},
        )
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # мимо системного прокси
        try:
            with opener.open(req, timeout=60) as resp:
                return json.loads(resp.read().decode("utf-8") or "{}")
        except urllib.error.HTTPError as exc:
            sys.exit(f"Antigravity {method}: HTTP {exc.code}: {exc.read()[:300]!r}")

    def models(self) -> dict[str, str]:
        found: dict[str, str] = {}

        def walk(node: object) -> None:
            if isinstance(node, dict):
                alias = node.get("modelOrAlias")
                if "label" in node and isinstance(alias, dict) and alias.get("model"):
                    found[normalize(str(node["label"]))] = str(alias["model"])
                for v in node.values():
                    walk(v)
            elif isinstance(node, list):
                for v in node:
                    walk(v)

        walk(self.call("GetUserStatus", {}))
        return found

    def ask(self, model: str, text: str, title: str, timeout: float) -> tuple[str, dict]:
        models = self.models()
        model_id = models.get(normalize(model))
        if not model_id:
            sys.exit(f"Модель «{model}» не найдена. Доступны: {', '.join(sorted(models))}")
        cascade = self.call("StartCascade", {"source": SOURCE}).get("cascadeId")
        if not cascade:
            sys.exit("Antigravity: StartCascade не вернул cascadeId")
        self.call("SendUserCascadeMessage", {
            "cascadeId": cascade,
            "items": [{"text": text}],
            "cascadeConfig": {"plannerConfig": {"planModel": model_id}},
        })
        self.call("UpdateConversationAnnotations", {
            "cascadeId": cascade, "annotations": {"title": title[:120]}, "mergeAnnotations": True,
        })
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            time.sleep(3)
            data = self.call("GetCascadeTrajectory", {"cascadeId": cascade})
            status = str(data.get("status") or "")
            steps = (data.get("trajectory") or {}).get("steps") or []
            if any("ERROR" in str(s.get("status", "")) for s in steps):
                sys.exit(f"Antigravity: шаг завершился ошибкой (беседа {cascade})")
            done = [s for s in steps if s.get("type") == STEP_PLANNER and s.get("status") == STEP_DONE]
            if done and "RUNNING" not in status:
                last = done[-1]
                answer = (last.get("plannerResponse") or {}).get("response") or ""
                usage = (last.get("metadata") or {}).get("modelUsage") or {}
                return answer, usage
        self.call("CancelCascadeInvocation", {"cascadeId": cascade})
        sys.exit(f"Antigravity не ответил за {timeout:.0f} с")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prompt", type=Path, help="файл с заданием для рецензента")
    ap.add_argument("--attach", type=Path, nargs="*", default=[], help="файлы, которые вставить в сообщение")
    ap.add_argument("--out", type=Path, help="куда сохранить ответ (Markdown)")
    ap.add_argument("--model", default="gemini-4-hydrogen-high")
    ap.add_argument("--timeout", type=float, default=600)
    ap.add_argument("--list-models", action="store_true")
    args = ap.parse_args()
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")  # консоль Windows по умолчанию cp1251

    ag = Antigravity()
    if args.list_models:
        print("\n".join(sorted(ag.models())))
        return
    if not args.prompt or not args.out:
        ap.error("нужны --prompt и --out")

    parts = [NO_TOOLS, "", args.prompt.read_text(encoding="utf-8")]
    for f in args.attach:
        parts += ["", f"===== Файл: {f.as_posix()} =====", f.read_text(encoding="utf-8")]
    started = time.monotonic()
    answer, usage = ag.ask(args.model, "\n".join(parts), f"EXPIM review: {args.prompt.stem}", args.timeout)

    header = (
        f"<!-- cross_review: model={args.model}, prompt={args.prompt.as_posix()}, "
        f"attach={[a.as_posix() for a in args.attach]}, at={datetime.now().isoformat(timespec='seconds')}, "
        f"seconds={time.monotonic() - started:.0f}, in_tokens={usage.get('inputTokens')}, "
        f"out_tokens={usage.get('outputTokens')} -->\n\n"
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(header + answer.strip() + "\n", encoding="utf-8")
    print(f"Ответ сохранён: {args.out} ({usage.get('outputTokens')} токенов)")


if __name__ == "__main__":
    main()
