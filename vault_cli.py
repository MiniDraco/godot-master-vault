"""
Master Godot Asset & Mechanics Vault CLI (built for Godot 4 + Mistral / Local LLMs).

Commands:
  python vault_cli.py stats
  python vault_cli.py search <query> [--kind chunks|assets|all] [--project paladin3] [--limit 15] [--json]
  python vault_cli.py inspect-chunk <id>
  python vault_cli.py extract-chunk <id> --dest <target_dir>
  python vault_cli.py extract-asset <id> --dest <target_dir>
  python vault_cli.py bundle-starter
"""

from __future__ import annotations

import argparse
import json
import shutil
import sqlite3
from pathlib import Path

VAULT_DIR = Path(__file__).resolve().parent
DB_PATH = VAULT_DIR / "vault.sqlite"
CHUNKS_OUT = VAULT_DIR / "chunks"


def _conn():
    if not DB_PATH.exists():
        raise FileNotFoundError(f"vault.sqlite not found at {DB_PATH}. Run build_godot_vault.py first.")
    conn = sqlite3.connect(str(DB_PATH))
    conn.row_factory = sqlite3.Row
    return conn


def cmd_stats(args):
    conn = _conn()
    c_tot = conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    a_tot = conn.execute("SELECT COUNT(*) FROM assets").fetchone()[0]
    by_proj = dict(conn.execute("SELECT project, COUNT(*) FROM chunks GROUP BY project ORDER BY COUNT(*) DESC").fetchall())
    by_cat = dict(conn.execute("SELECT category, COUNT(*) FROM assets GROUP BY category ORDER BY COUNT(*) DESC").fetchall())
    conn.close()
    data = {"total_chunks": c_tot, "total_assets": a_tot, "chunks_by_project": by_proj, "assets_by_category": by_cat}
    if args.json:
        print(json.dumps(data, indent=2))
    else:
        print(f"Master Godot Vault: {c_tot:,} GDScript/Scene chunks | {a_tot:,} 3D assets (+ 154,201 bashkit-150k parts)")
        print("  Chunks by project:", by_proj)
        print("  Assets by category:", by_cat)


def cmd_search(args):
    conn = _conn()
    q_raw = args.query.lower().strip()
    q = f"%{q_raw}%"
    out = {"chunks": [], "assets": []}

    if args.kind in ("chunks", "all"):
        sql = (
            "SELECT id, project, domain, name, kind, lines, extends, class_name, exports, functions, summary, tags, filepath "
            "FROM chunks WHERE (LOWER(name) LIKE ? OR LOWER(tags) LIKE ? OR LOWER(summary) LIKE ? OR LOWER(functions) LIKE ?)"
        )
        params = [q, q, q, q]
        if args.project:
            sql += " AND project = ?"
            params.append(args.project)
        sql += (
            " ORDER BY "
            "CASE WHEN LOWER(name) = ? THEN 0 WHEN LOWER(name) LIKE ? THEN 1 WHEN LOWER(summary) LIKE ? THEN 2 ELSE 3 END, "
            "CASE WHEN domain IN ('game', 'src', 'sdk') THEN 0 ELSE 1 END, "
            "CASE WHEN LOWER(name) LIKE '%test%' OR LOWER(name) LIKE '%smoke%' OR LOWER(name) LIKE '%probe%' OR LOWER(name) LIKE '%tour%' THEN 1 ELSE 0 END, "
            "CASE WHEN kind='gdscript' THEN 0 ELSE 1 END, lines DESC"
        )
        params.extend([q_raw, q, q])
        seen = set()
        for r in conn.execute(sql, params).fetchall():
            key = (r["project"], r["name"].lower())
            if key in seen:
                continue
            seen.add(key)
            out["chunks"].append(dict(r))
            if len(out["chunks"]) >= args.limit:
                break

    if args.kind in ("assets", "all"):
        sql = (
            "SELECT id, project, category, subcat, name, ext, size_kb, tags, filepath "
            "FROM assets WHERE (LOWER(name) LIKE ? OR LOWER(category) LIKE ? OR LOWER(subcat) LIKE ? OR LOWER(tags) LIKE ?)"
        )
        params = [q, q, q, q]
        if args.project:
            sql += " AND project = ?"
            params.append(args.project)
        sql += (
            " ORDER BY "
            "CASE WHEN LOWER(name) LIKE ? THEN 0 WHEN LOWER(category) LIKE ? THEN 1 ELSE 2 END, "
            "CASE WHEN ext='.glb' THEN 0 ELSE 1 END, size_kb DESC"
        )
        params.extend([q, q])
        seen_a = set()
        for r in conn.execute(sql, params).fetchall():
            key = (r["project"], r["name"].lower())
            if key in seen_a:
                continue
            seen_a.add(key)
            out["assets"].append(dict(r))
            if len(out["assets"]) >= args.limit:
                break

    conn.close()
    if args.json:
        print(json.dumps(out, indent=2))
        return

    if out["chunks"]:
        print(f"=== CHUNKS ({len(out['chunks'])}) ===")
        for r in out["chunks"]:
            print(f"  [C#{r['id']:4d}] {r['project']}/{r['domain']}/{r['name']} ({r['kind']}, {r['lines']}L) extends={r['extends'] or '-'}")
            if r["exports"]:
                print(f"           @export: {r['exports'][:100]}")
            if r["functions"]:
                print(f"           funcs:   {r['functions'][:110]}")
    if out["assets"]:
        print(f"=== ASSETS ({len(out['assets'])}) ===")
        for r in out["assets"]:
            print(f"  [A#{r['id']:4d}] {r['project']}/{r['category']}/{r['subcat']}/{r['name']}{r['ext']} ({r['size_kb']} KB)")


def cmd_inspect_chunk(args):
    conn = _conn()
    row = conn.execute("SELECT * FROM chunks WHERE id = ?", (args.id,)).fetchone()
    conn.close()
    if not row:
        raise SystemExit(f"Chunk #{args.id} not found")
    d = dict(row)
    print(json.dumps(d, indent=2))


def cmd_extract_chunk(args):
    conn = _conn()
    row = conn.execute("SELECT * FROM chunks WHERE id = ?", (args.id,)).fetchone()
    conn.close()
    if not row:
        raise SystemExit(f"Chunk #{args.id} not found")
    src = Path(row["filepath"])
    dest = Path(args.dest)
    dest.mkdir(parents=True, exist_ok=True)
    out_file = dest / src.name
    shutil.copy2(src, out_file)
    meta_file = dest / f"{src.stem}.chunk.json"
    meta_file.write_text(json.dumps(dict(row), indent=2), encoding="utf-8")
    print(f"[EXTRACT] Copied chunk #{row['id']} -> {out_file} (+ {meta_file.name})")


def cmd_extract_asset(args):
    conn = _conn()
    row = conn.execute("SELECT * FROM assets WHERE id = ?", (args.id,)).fetchone()
    conn.close()
    if not row:
        raise SystemExit(f"Asset #{args.id} not found")
    src = Path(row["filepath"])
    dest = Path(args.dest)
    dest.mkdir(parents=True, exist_ok=True)
    out_file = dest / src.name
    shutil.copy2(src, out_file)
    print(f"[EXTRACT] Copied asset #{row['id']} -> {out_file}")


def cmd_bundle_starter(args):
    """Field-strip canonical Paladin 3 + VoidLancer GDScript mechanics & starter 3D assets into clean, Mistral-ready bundles."""
    conn = _conn()
    if CHUNKS_OUT.exists():
        shutil.rmtree(CHUNKS_OUT)
    CHUNKS_OUT.mkdir(parents=True, exist_ok=True)

    curated_chunks = {
        "missiles_weapons": [
            ("paladin3", "game", "infantry_projectile"),
            ("paladin3", "game", "infantry_weapon"),
            ("paladin3", "game", "pilot_arms"),
            ("paladin3", "game", "ammo"),
            ("paladin3", "game", "player_ammo"),
            ("paladin3", "game", "damage_types"),
            ("paladin3", "game", "hull"),
            ("paladin3", "game", "render_fx"),
            ("voidlancer", "src", "weapons"),
            ("voidlancer", "src", "turret"),
            ("colony-ship-sdk", "sdk", "ShipSentryTurret"),
        ],
        "tanks_vehicles": [
            ("paladin3", "game", "pve_vehicle_body"),
            ("paladin3", "game", "vehicle_motion"),
            ("paladin3", "game", "truck"),
            ("paladin3", "game", "pve_unit"),
            ("paladin3", "game", "pve_squad"),
            ("paladin3", "game", "steer"),
            ("paladin3", "game", "crew"),
            ("paladin3", "game", "dismount"),
            ("paladin3", "game", "nav_sensors"),
        ],
        "mechs_walkers": [
            ("paladin3", "game", "mech"),
            ("paladin3", "game", "walker"),
            ("paladin3", "game", "suit"),
            ("paladin3", "game", "rig"),
            ("paladin3", "game", "weight"),
            ("paladin3", "game", "brace"),
            ("paladin3", "game", "cockpit_view"),
            ("paladin3", "game", "mech_parts_anim"),
        ],
        "destruction": [
            ("paladin3", "game", "building"),
            ("paladin3", "game", "mesh_cut"),
            ("paladin3", "game", "town"),
            ("paladin3", "game", "rubble"),
            ("paladin3", "game", "machine_damage"),
            ("paladin3", "game", "machine_parts"),
            ("paladin3", "game", "destruction_world"),
            ("paladin3", "game", "wreck_site"),
        ],
        "audio_sfx": [
            ("paladin3", "game", "sfx_bank"),
            ("paladin3", "game", "sfx_combat"),
            ("paladin3", "game", "sfx_machines"),
            ("paladin3", "game", "sfx_ambience"),
            ("paladin3", "game", "sfx_ui"),
            ("paladin3", "game", "footfall_audio"),
        ],
    }

    curated_assets = {
        "tanks_vehicles": ["regime_mbt", "meridian_atgm_4x4", "regime_atgm_4x4", "res_rocket_truck"],
    }

    summary = {}
    for bname, specs in curated_chunks.items():
        bdir = CHUNKS_OUT / bname
        bdir.mkdir(parents=True, exist_ok=True)
        manifest = []
        for proj, dom, cname in specs:
            row = conn.execute(
                "SELECT * FROM chunks WHERE project = ? AND domain = ? AND name = ? AND kind = 'gdscript' ORDER BY lines DESC LIMIT 1",
                (proj, dom, cname),
            ).fetchone()
            if not row:
                continue
            src = Path(row["filepath"])
            if not src.exists():
                continue
            out_name = f"{proj}_{src.name}" if proj != "paladin3" else src.name
            shutil.copy2(src, bdir / out_name)
            manifest.append({
                "id": row["id"],
                "project": proj,
                "file": out_name,
                "domain": row["domain"],
                "lines": row["lines"],
                "extends": row["extends"],
                "class_name": row["class_name"],
                "exports": [x for x in row["exports"].split(",") if x],
                "signals": [x for x in row["signals"].split(",") if x],
                "functions": [x.strip() for x in row["functions"].split("|") if x.strip()],
                "summary": row["summary"],
            })

        asset_list = []
        if bname in curated_assets:
            adir = bdir / "assets"
            adir.mkdir(parents=True, exist_ok=True)
            for aname in curated_assets[bname]:
                arow = conn.execute(
                    "SELECT * FROM assets WHERE name = ? AND ext = '.glb' ORDER BY size_kb DESC LIMIT 1",
                    (aname,),
                ).fetchone()
                if arow and Path(arow["filepath"]).exists():
                    src = Path(arow["filepath"])
                    shutil.copy2(src, adir / src.name)
                    asset_list.append({"id": arow["id"], "file": f"assets/{src.name}", "size_kb": arow["size_kb"]})

        bundle_meta = {"bundle": bname, "chunks": manifest, "assets": asset_list}
        (bdir / "manifest.json").write_text(json.dumps(bundle_meta, indent=2), encoding="utf-8")
        summary[bname] = (len(manifest), len(asset_list))

    conn.close()
    print("[BUNDLE] Field-stripped canonical Godot starter bundles ->", CHUNKS_OUT)
    for k, (nc, na) in summary.items():
        extra = f" + {na} .glb assets" if na else ""
        print(f"  {k:18s}: {nc:2d} scripts{extra} + manifest.json")


def main():
    ap = argparse.ArgumentParser(description="Master Godot Asset & Mechanics Vault CLI")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_st = sub.add_parser("stats")
    p_st.add_argument("--json", action="store_true")
    p_st.set_defaults(func=cmd_stats)

    p_se = sub.add_parser("search")
    p_se.add_argument("query")
    p_se.add_argument("--kind", choices=["chunks", "assets", "all"], default="all")
    p_se.add_argument("--project", default="")
    p_se.add_argument("--limit", type=int, default=12)
    p_se.add_argument("--json", action="store_true")
    p_se.set_defaults(func=cmd_search)

    p_in = sub.add_parser("inspect-chunk")
    p_in.add_argument("id", type=int)
    p_in.set_defaults(func=cmd_inspect_chunk)

    p_ec = sub.add_parser("extract-chunk")
    p_ec.add_argument("id", type=int)
    p_ec.add_argument("--dest", required=True)
    p_ec.set_defaults(func=cmd_extract_chunk)

    p_ea = sub.add_parser("extract-asset")
    p_ea.add_argument("id", type=int)
    p_ea.add_argument("--dest", required=True)
    p_ea.set_defaults(func=cmd_extract_asset)

    p_bs = sub.add_parser("bundle-starter")
    p_bs.set_defaults(func=cmd_bundle_starter)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
