#!/usr/bin/env python3
"""Render docs/refactor/TASKS.md + cards/ACTIVE.md into a local HTML progress board.

Usage: python3 scripts/refactor-board.py [--open]
Output: docs/refactor/board.html (local file, auto-refreshes every 30 s).
"""
import html
import pathlib
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
REF = ROOT / "docs" / "refactor"
OUT = REF / "board.html"

STATUS = {
    "✅": ("done", "已通过"),
    "🔍": ("review", "待审查"),
    "🔄": ("doing", "进行中"),
    "⛔": ("blocked", "阻塞"),
    "⬜": ("todo", "未开始"),
}


PHASE_TITLES = {
    "0": "阶段 0 · 冻结与基线",
    "1": "阶段 1 · 连接",
    "2": "阶段 2 · 终端",
    "3": "阶段 3 · Agent CLI",
    "4": "阶段 4 · Bots / 编排 / 操作页面",
    "5": "阶段 5 · 整体页面",
}


def parse_tasks():
    phases = {}
    for line in (REF / "TASKS.md").read_text().splitlines():
        if not line.startswith("| P"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 5:
            continue
        tid, owner, deps, status, desc = cells[:5]
        key = next((k for k in STATUS if k in status), "⬜")
        desc_txt = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r"\1", desc)
        links = [(n, "cards/" + h.split("cards/", 1)[1] if "cards/" in h else h)
                 for n, h in re.findall(r"\[([^\]]+)\]\(([^)]+)\)", desc)]
        ph = tid[1]
        phases.setdefault(ph, {"title": PHASE_TITLES.get(ph, "阶段 " + ph), "tasks": []})
        phases[ph]["tasks"].append(dict(id=tid, owner=owner, deps=deps, status=key, desc=desc_txt, links=links))
    return [phases[k] for k in sorted(phases)]


def running_agents():
    try:
        out = subprocess.run(["ps", "-axo", "etime=,command="], capture_output=True, text=True).stdout
    except OSError:
        return []
    rows = []
    for line in out.splitlines():
        if re.search(r"\b(agy|codex)\b.* -p |codex exec", line) and "refactor-board" not in line:
            et, cmd = line.strip().split(" ", 1)
            card = re.search(r"P\d-\d+[a-z]?", cmd)
            who = "agy" if "agy" in cmd else "codex"
            row = (who, card.group(0) if card else "?")
            if row not in [r[:2] for r in rows]:
                rows.append((*row, et))
    return rows


def render():
    phases = parse_tasks()
    all_tasks = [t for p in phases for t in p["tasks"]]
    counts = {k: sum(t["status"] == k for t in all_tasks) for k in STATUS}
    total = len(all_tasks) or 1
    pct = round(100 * counts["✅"] / total)
    active = (REF / "cards" / "ACTIVE.md").read_text() if (REF / "cards" / "ACTIVE.md").exists() else ""
    agents = running_agents()

    def card(t):
        cls, label = STATUS[t["status"]]
        links = " ".join(
            f'<a href="{html.escape(h)}">{html.escape(n)}</a>' for n, h in t["links"]
        )
        return (
            f'<div class="card {cls}"><div class="top"><b>{t["id"]}</b>'
            f'<span class="owner">{html.escape(t["owner"])}</span><span class="pill">{label}</span></div>'
            f'<div class="desc">{html.escape(t["desc"])}</div>'
            f'<div class="meta">依赖 {html.escape(t["deps"])} {links}</div></div>'
        )

    cols = ""
    for p in phases:
        done = sum(t["status"] == "✅" for t in p["tasks"])
        cols += (
            f'<section><h2>{html.escape(p["title"])} <small>{done}/{len(p["tasks"])}</small></h2>'
            + "".join(card(t) for t in p["tasks"])
            + "</section>"
        )
    agent_rows = "".join(f"<li><b>{a}</b> 正在做 {c}，已运行 {e}</li>" for a, c, e in agents) or "<li>没有执行方在运行</li>"
    active_rows = "".join(
        f"<li>{html.escape(l)}</li>" for l in active.splitlines() if l.startswith("| P") and "运行中" in l
    )
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    return f"""<!DOCTYPE html><html lang="zh"><head><meta charset="utf-8">
<meta http-equiv="refresh" content="30"><title>AirTTY 重构进度</title><style>
:root{{color-scheme:light dark;--bg:#f5f5f7;--fg:#1d1d1f;--card:#fff;--mut:#6e6e73}}
@media (prefers-color-scheme:dark){{:root{{--bg:#1c1c1e;--fg:#f5f5f7;--card:#2c2c2e;--mut:#98989d}}}}
body{{font:14px -apple-system,system-ui;background:var(--bg);color:var(--fg);margin:24px}}
header{{display:flex;gap:24px;align-items:baseline;flex-wrap:wrap}}
.bar{{height:8px;background:#8884;border-radius:4px;overflow:hidden;width:320px}}
.bar i{{display:block;height:100%;background:#34c759;width:{pct}%}}
.sum span{{margin-right:14px}} .now{{background:var(--card);border-radius:10px;padding:10px 16px;margin:16px 0}}
main{{display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:16px}}
h2{{font-size:15px}} h2 small{{color:var(--mut);font-weight:400}}
.card{{background:var(--card);border-radius:10px;padding:10px 12px;margin-bottom:8px;border-left:4px solid #8886}}
.card.done{{border-color:#34c759;opacity:.65}} .card.doing{{border-color:#0a84ff}}
.card.review{{border-color:#ff9f0a}} .card.blocked{{border-color:#ff453a}}
.top{{display:flex;gap:8px;align-items:center}} .owner{{color:var(--mut)}}
.pill{{margin-left:auto;font-size:12px;color:var(--mut)}}
.desc{{margin:4px 0}} .meta{{font-size:12px;color:var(--mut)}} a{{color:#0a84ff}}
</style></head><body>
<header><h1>AirTTY 重构进度</h1><div class="bar"><i></i></div><b>{pct}%</b>
<div class="sum"><span>✅ {counts['✅']}</span><span>🔍 {counts['🔍']}</span><span>🔄 {counts['🔄']}</span><span>⬜ {counts['⬜']}</span><span>⛔ {counts['⛔']}</span><span>共 {total}</span></div>
<small>更新于 {stamp}（每 30 秒刷新）</small></header>
<div class="now"><b>此刻</b><ul>{agent_rows}{active_rows}</ul></div>
<main>{cols}</main></body></html>"""


if __name__ == "__main__":
    OUT.write_text(render())
    print(OUT)
    if "--open" in sys.argv:
        subprocess.run(["open", str(OUT)])
