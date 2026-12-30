"""
Master Godot Asset & Mechanics Vault Indexer (100% Read-Only on source projects).

Scans your local game projects and compiles every reusable 3D asset (.glb/.obj)
and GDScript/Scene mechanic (.gd/.tscn) into a single queryable SQLite database
(`vault.sqlite`) + JSON summary (`vault_summary.json`) built for Godot 4 and
local AI assistants (Mistral, Qwen, etc.).

Never modifies or deletes any source file.
"""

from __future__ import annotations

import json
import re
import sqlite3
import time
from pathlib import Path

VAULT_DIR = Path(__file__).resolve().parent
DB_PATH = VAULT_DIR / "vault.sqlite"
SUMMARY_PATH = VAULT_DIR / "vault_summary.json"

SKIP_DIRS = {".git", ".godot", ".handoff", ".venv", "node_modules", "__pycache__", "tmp", "broken", "addons"}

PROJECTS = [
    ("paladin3", Path(r"K:\projects\Palidin 3")),
    ("voidlancer", Path(r"K:\projects\voidlancer")),
    ("gentropolis", Path(r"K:\projects\gentropolis")),
    ("haul", Path(r"K:\projects\haul")),
    ("foliageforge", Path(r"K:\projects\foliageforge")),
    ("studio2", Path(r"K:\projects\studio2")),
    ("colony-ship-sdk", Path(r"C:\Users\gamma\.gemini\antigravity\scratch\colony-ship-sdk")),
]

RE_EXTENDS = re.compile(r"^\s*extends\s+([A-Za-z0-9_\"'./]+)", re.MULTILINE)
RE_CLASS = re.compile(r"^\s*class_name\s+([A-Za-z0-9_]+)", re.MULTILINE)
RE_SIGNAL = re.compile(r"^\s*signal\s+([A-Za-z0-9_]+)", re.MULTILINE)
RE_EXPORT = re.compile(r"^\s*@export[^\n]*\s+var\s+([A-Za-z0-9_]+)", re.MULTILINE)
RE_FUNC = re.compile(r"^\s*func\s+([A-Za-z0-9_]+\s*\([^)]*\))", re.MULTILINE)

DOMAIN_KEYWORDS = {
    "missile": ("missile", "homing", "atgm", "rocket", "warhead", "seeker", "lock_on", "salvo", "guidance"),
    "tank_vehicle": ("tank", "vehicle", "chassis", "turret", "tread", "wheel", "truck", "car", "apc", "drive"),
    "weapon": ("weapon", "gun", "rifle", "pistol", "cannon", "mortar", "howitzer", "flamethrower", "recoil", "ammo", "ballistic", "projectile"),
    "mech": ("mech", "heft", "stomp", "torso", "limb", "power_armor", "actuator", "cockpit", "brace"),
    "destruction": ("destruct", "fracture", "debris", "shatter", "crater", "damage", "explosion"),
    "ai_nav": ("nav", "path", "pve", "enemy", "squad", "behavior", "patrol", "bot"),
    "ship_space": ("ship", "hull", "warp", "airlock", "cryo", "o2", "conduit", "deck", "fleet"),
    "foliage_world": ("tree", "foliage", "wind", "grass", "worldgen", "terrain", "building", "room"),
    "audio_ui": ("sfx", "audio", "sound", "hud", "ui", "reticle", "minimap", "camera"),
}


def infer_tags(text: str, domain: str, name: str) -> str:
    hay = f"{domain} {name} {text[:1500]}".lower()
    tags = {domain.lower()}
    for tag, kws in DOMAIN_KEYWORDS.items():
        if any(k in hay for k in kws):
            tags.add(tag)
    return ",".join(sorted(tags))


def parse_gdscript(path: Path, project: str, domain: str) -> tuple:
    text = path.read_text(encoding="utf-8", errors="ignore")
    lines = text.count("\n") + 1
    ext_m = RE_EXTENDS.search(text)
    cls_m = RE_CLASS.search(text)
    signals = RE_SIGNAL.findall(text)[:12]
    exports = RE_EXPORT.findall(text)[:16]
    funcs = [f.strip() for f in RE_FUNC.findall(text) if not f.startswith("_")][:16]
    # Grab leading comment docstring if present
    doc_lines = []
    for ln in text.splitlines()[:10]:
        s = ln.strip()
        if s.startswith("##") or s.startswith("#"):
            doc_lines.append(s.lstrip("#").strip())
        elif s and not s.startswith(("extends", "class_name", "@tool")):
            break
    summary = " ".join(doc_lines)[:240]
    tags = infer_tags(text, domain, path.stem)
    return (
        project, domain, path.stem, "gdscript", str(path), lines,
        ext_m.group(1) if ext_m else "",
        cls_m.group(1) if cls_m else "",
        ",".join(signals),
        ",".join(exports),
        " | ".join(funcs),
        summary,
        tags,
    )


def classify_asset(project: str, rel_parts: tuple[str, ...], stem: str) -> tuple[str, str]:
    top = rel_parts[0].lower() if rel_parts else "misc"
    sub = rel_parts[1].lower() if len(rel_parts) > 2 else top
    low = f"{top}/{sub}/{stem}".lower()
    if any(k in low for k in ("tank", "vehicle", "truck", "van", "car", "apc", "civ_", "mil_")):
        return "vehicles", sub
    if any(k in low for k in ("missile", "atgm", "rocket", "weapon", "pistol", "rifle", "mortar", "howitzer", "cannon", "handheld", "blade", "shield")):
        return "weapons", sub
    if any(k in low for k in ("mech", "power-armor", "torso", "calf", "thigh", "actuator", "parts")):
        return "mechs", sub
    if any(k in low for k in ("fleet", "battleship", "carrier", "fighter", "skiff", "ship", "prefab", "hero_", "door_", "wall_")):
        return "ships_props", sub
    if any(k in low for k in ("foliage", "tree", "oak", "spruce", "birch", "grass", "plant")):
        return "foliage", sub
    return top, sub


def main() -> None:
    t0 = time.perf_counter()
    if DB_PATH.exists():
        DB_PATH.unlink()

    conn = sqlite3.connect(str(DB_PATH))
    cur = conn.cursor()
    cur.execute("PRAGMA journal_mode=OFF")
    cur.execute("PRAGMA synchronous=OFF")

    cur.execute(
        """
        CREATE TABLE chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            project TEXT NOT NULL,
            domain TEXT NOT NULL,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            filepath TEXT NOT NULL,
            lines INTEGER NOT NULL,
            extends TEXT,
            class_name TEXT,
            signals TEXT,
            exports TEXT,
            functions TEXT,
            summary TEXT,
            tags TEXT NOT NULL
        )
        """
    )
    cur.execute(
        """
        CREATE TABLE assets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            project TEXT NOT NULL,
            category TEXT NOT NULL,
            subcat TEXT NOT NULL,
            name TEXT NOT NULL,
            ext TEXT NOT NULL,
            filepath TEXT NOT NULL,
            size_kb REAL NOT NULL,
            tags TEXT NOT NULL
        )
        """
    )

    chunk_rows = []
    asset_rows = []
    seen_assets: set[tuple[str, str, str]] = set()

    for proj_name, root in PROJECTS:
        if not root.exists():
            continue
        # 1. Index GDScripts & Scenes
        for ext in (".gd", ".tscn"):
            for p in root.rglob(f"*{ext}"):
                if any(part in SKIP_DIRS for part in p.parts):
                    continue
                rel = p.relative_to(root)
                domain = rel.parts[0].lower() if len(rel.parts) > 1 else "root"
                if ext == ".gd":
                    chunk_rows.append(parse_gdscript(p, proj_name, domain))
                else:
                    lines = p.read_text(encoding="utf-8", errors="ignore").count("\n") + 1
                    tags = infer_tags("", domain, p.stem)
                    chunk_rows.append((proj_name, domain, p.stem, "scene", str(p), lines, "", "", "", "", "", "", tags))

        # 2. Index 3D Assets (.glb preferred over .obj when same stem)
        for ext in (".glb", ".obj"):
            for p in root.rglob(f"*{ext}"):
                if any(part in SKIP_DIRS for part in p.parts):
                    continue
                sz = p.stat().st_size
                if sz < 512:
                    continue
                rel = p.relative_to(root)
                cat, sub = classify_asset(proj_name, rel.parts, p.stem)
                skey = (proj_name, cat, p.stem.lower())
                if skey in seen_assets:
                    continue
                seen_assets.add(skey)
                tags = infer_tags("", f"{cat} {sub}", p.stem)
                asset_rows.append((proj_name, cat, sub, p.stem, ext, str(p), round(sz / 1024.0, 1), tags))

    cur.executemany(
        "INSERT INTO chunks (project,domain,name,kind,filepath,lines,extends,class_name,signals,exports,functions,summary,tags) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
        chunk_rows,
    )
    cur.executemany(
        "INSERT INTO assets (project,category,subcat,name,ext,filepath,size_kb,tags) VALUES (?,?,?,?,?,?,?,?)",
        asset_rows,
    )
    cur.execute("CREATE INDEX idx_chunks_tags ON chunks(project, domain, tags)")
    cur.execute("CREATE INDEX idx_chunks_name ON chunks(name)")
    cur.execute("CREATE INDEX idx_assets_cat ON assets(project, category, subcat)")
    cur.execute("CREATE INDEX idx_assets_name ON assets(name)")
    conn.commit()

    summary = {
        "total_chunks": len(chunk_rows),
        "total_assets": len(asset_rows),
        "chunks_by_project": dict(cur.execute("SELECT project, COUNT(*) FROM chunks GROUP BY project").fetchall()),
        "assets_by_category": dict(cur.execute("SELECT category, COUNT(*) FROM assets GROUP BY category ORDER BY COUNT(*) DESC").fetchall()),
        "bashkit_150k_sqlite": r"C:\Users\gamma\.gemini\antigravity\scratch\blender-machine-kitbash\bashkit150k.sqlite",
    }
    conn.close()
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2), encoding="utf-8")

    print(f"[VAULT] Indexed {len(chunk_rows):,} Godot chunks + {len(asset_rows):,} 3D assets -> {DB_PATH.name} in {time.perf_counter() - t0:.2f}s")
    print("  Chunks by project:", summary["chunks_by_project"])
    print("  Assets by category:", summary["assets_by_category"])


if __name__ == "__main__":
    main()
