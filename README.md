<div align="center">

# Master Godot Asset & Mechanics Vault

**Self-contained SQLite database + JSON CLI of 1,000 reusable Godot 4 GDScript mechanics and 11,298 3D game assets — built for indie devs and autonomous AI coding agents (Mistral, Claude, Qwen, Codex).**

[![Godot 4](https://img.shields.io/badge/Godot-4.x-478CBF?logo=godotengine&logoColor=white)](https://godotengine.org/)
[![SQLite Vault](https://img.shields.io/badge/SQLite-1%2C000%20Chunks%20%7C%2011.3k%20Assets-003B57?logo=sqlite&logoColor=white)](#vault-inventory)
[![Agent Ready](https://img.shields.io/badge/AI%20Agents-llms.txt%20%2B%20JSON%20CLI-22c55e)](llms.txt)

![Master Godot Vault — Mechs, Power Armor, Tanks, Weapons, Missile Pods & Town Buildings](docs/hero_showcase.png)

</div>

---

## Why This Exists

Stop making your team — or your local LLM — rewrite tank physics, swept-ray missile guidance, destructible buildings, or SFX banks from scratch for every new Godot 4 game. **Master Godot Vault** field-strips proven GDScript modules and 3D assets into a single **2.96 MB `vault.sqlite`** with a `--json` CLI and `llms.txt` manifest so both humans and AI agents can search, inspect, and extract working chunks in one command.

> **100% Read-Only Guarantee:** Source repositories are never modified, moved, or deleted.

---

## Vault Inventory (`vault.sqlite`)

| Category | Count | Highlights |
| :--- | :---: | :--- |
| **GDScript & Scene Chunks** | **1,000** | `paladin3` (601), `voidlancer` (307), `colony-ship-sdk` (51), `haul` (30), `studio2` (10), `foliageforge` (1) |
| **3D Game Assets (`.glb`/`.obj`)** | **11,298** | Mechs (3,643), Cockpits (1,921), Weapons & Missiles (1,019), Tanks & Vehicles (404), Starship Hulls (354), Gentropolis Town & Big-Box Buildings (108), Foliage (31) |
| **Pre-Stripped Starter Bundles** | **5 Bundles** | 42 canonical GDScript modules + 4 tank/ATGM `.glb` models + `manifest.json` API specs |

---

## Pre-Stripped Starter Bundles (`chunks/`)

Ready to drop straight into a Godot 4 project or feed to Mistral/Claude/Qwen:
- **`chunks/missiles_weapons/`** — Swept-ray rockets & grenades (`infantry_projectile.gd`), infantry & mech weapons, ammo/magazines, damage types, hull soak, muzzle/flare FX, VoidLancer weapons & turrets, sentry turret.
- **`chunks/tanks_vehicles/`** — `RigidBody3D` tank physics (`pve_vehicle_body.gd`), wheel/track/turret animation (`vehicle_motion.gd`), `VehicleBody3D` truck, squad AI, obstacle steering, crew bail-out, plus `regime_mbt.glb`, `meridian_atgm_4x4.glb`, `regime_atgm_4x4.glb`, and `res_rocket_truck.glb`.
- **`chunks/mechs_walkers/`** — Split legs/torso MechWarrior controller, `Walker` base, power-armor suit, runtime GLB rig loader, weight/brace physics, first-person cockpit.
- **`chunks/destruction/`** — Pre-fractured buildings with support graphs, runtime mesh cutting (`mesh_cut.gd`), destructible towns, persistent rubble, per-part machine damage, salvageable wrecks.
- **`chunks/audio_sfx/`** — Manifest-driven SFX bank, combat gunfire, vehicle/mech engines & servos, ambience, UI clicks, synthesized footfalls.

![City Junction Output — Godot-Ready Roads, Parking Lots, Signs & Buildings](docs/city_junction_showcase.png)

---

## Quick Start (Humans & Autonomous AI Agents)

See [`llms.txt`](llms.txt) and [`agent_manifest.json`](agent_manifest.json) for machine-readable agent discovery.

```powershell
# Vault totals (JSON for Mistral / Claude / Qwen)
python vault_cli.py stats --json

# Search reusable scripts & 3D assets
python vault_cli.py search "vehicle" --limit 8 --json
python vault_cli.py search "mbt" --kind assets --json

# Inspect extends, signals, @export vars, and function signatures
python vault_cli.py inspect-chunk 214

# Extract any chunk or 3D asset straight into your Godot 4 project
python vault_cli.py extract-chunk 214 --dest C:\path\to\my_godot_game\scripts
python vault_cli.py extract-asset 191 --dest C:\path\to\my_godot_game\assets\tanks
```

---

### Part of the MiniDraco Open Indie Dev Stack
- **[humanoit-gnm](https://github.com/MiniDraco/humanoit-gnm)** — Commercial-safe 3D character & clothing creator (Humanoit MIT + Google GNM Apache 2.0)
- **[voxelbash-studio](https://github.com/MiniDraco/voxelbash-studio)** — Non-modeler Blender 4.5 studio: Infinite Voxels + 159k Kitbash + Game Asset Generators + ForgeKit Parametric CAD
- **[godot-master-vault](https://github.com/MiniDraco/godot-master-vault)** — Self-contained SQLite vault of 1,000+ modular Godot 4 GDScript mechanics & 11k 3D assets (LLM/Mistral-ready)
