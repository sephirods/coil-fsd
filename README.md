# Coil FSD

Standalone Full Self-Driving mod for **Grand Theft Auto VI (build `1.0.2.1`)** running on **VISE** (tested on **LARP**).  
Zero D3D12/DXGI hooks — renders cleanly over Frame Generation (DLSS / XeSS / FSR 2x+) via VISE's built-in DX12 ImGui HUD.

## Features

- **GPS Autodrive (4 modes, circular wrap):** `Street` (default, 100% road limit, obeys lights), `Cruise` (+25%), `Fast` (+55%), `Race` (no limit). Resumes last used mode on start.
- **Smart Overtaking:** radar-checked lane passes with blind-spot dynamic rear margin, oncoming traffic safety guard, 350 ms side-lane debounce, minimum speed-delta filtering, and clean GPS re-entry.
- **Direct 10 Hz GPS Reader (`fsd_radar.cpp`):** reads real Slot 0 (waypoint) & Slot 1 (mission) route geometry, local sharp bends, and native turn-by-turn instructions straight from memory (ignores RydeMe Slot 2 and race through-points).
- **Hook-free 10 Hz Vehicle Radar:** scans the full vehicle pool with pitch-compensated bridge/underpass filtering, real vehicle dimensions, NPC blinker detection, and the 16 closest vehicles (lead car guaranteed).
- **Coil FSD Live Mini-Widget:**
  - Curved asphalt corridor following true GPS arc-length and perpendicular normals.
  - Real lane count & conditional oncoming lane (adapts to road width and neighbor traffic, keeps your lane & blue GPS ribbon centered).
  - Separate dashed amber S-curve overtake preview (keeps the main blue GPS line intact).
  - Next-Turn HUD strip with vector icons (turn, keep, U-turn, arrive + distance).
  - Lead-car lock bracket, following gap bar, ego crimson brake-light bloom, oncoming warm-white headlights, and blind-spot flank bars.
  - Optional **Always show widget** toggle (OFF by default).
- **Native Minimap Car Dots (optional, OFF by default):** uses the game's person-dot blip style (`0x811F9939`) so vehicles appear **only on the minimap** with zero 3D world dots.
- **In-Game Settings Panel (`F1`):** full keyboard, controller (`LB/RB`, `D-Pad`, `A`, `B`), and mouse navigation; blocks game controls while open without stopping FSD; English (default) & Español; all keys/buttons rebindable.
- **Clean Architecture:** split into `scripts/fsd.luau` + `scripts/lib/fsd_ui.luau` (well under VISE's 256 KB limit and Luau's 200-local register limit).
- **Supports:** cars, motorcycles (half anti-drift), and boats/jetskis. Blocks aircraft, bicycles, and trains. FSD-only anti-drift steadying turns off automatically when disengaged.

## Installation

1. Download `CoilFSD-v1.0.0.zip` from [Releases](https://github.com/sephirods/coil-fsd/releases/latest).
2. Extract directly into your VISE/LARP `bin` folder so these files land in place:
   - `plugins/fsd-radar.asi`
   - `scripts/fsd.luau`
   - `scripts/lib/fsd_ui.luau`
3. Start the game with a waypoint set (or mission GPS route).

## Default Controls

| Action | Controller | Keyboard |
| --- | --- | --- |
| Start / Cycle mode | `LB + D-Pad Left / Right` | `Numpad 1` |
| Take over / Disengage | `LT` / `RT` | `S` / `W` |
| Open Coil FSD panel | — | `F1` |

*`LB + D-Pad Up/Down` and `Numpad 2 / -` are intentionally left free.*

## Default Display Settings

- Language: `English` (`Español` selectable in `F1 → Display`)
- Default mode: `Street`
- Notifications: `ON`
- Opacity: `80%`
- Widget position: `Auto` (bottom-right)
- Real GPS curves: `ON`
- Always show widget: `OFF`
- Minimap car dots: `OFF`
- Debug log: `OFF`

## Building from Source

Requires MinGW-w64 (`g++-mingw-w64-x86-64`):

```bash
x86_64-w64-mingw32-g++ -std=c++20 -O2 -Wall -Wextra -shared \
  -static -static-libgcc -static-libstdc++ \
  -Iplugins plugins/fsd_radar.cpp -luser32 -o fsd-radar.asi
```

## Credits & Attribution

- [mirrox1337/better-driving](https://github.com/mirrox1337/better-driving) (MIT) — original base autopilot concept.
- [letilav0/VISE](https://github.com/letilav0/VISE) (MIT) — script host ABI and DX12 ImGui HUD bridge.
- [IkBrian/VI-CopBlips](https://github.com/IkBrian/VI-CopBlips) (MIT) — minimap-only person-dot blip research (`0x811F9939`).
- [garuspl/gta6-gps-hud](https://github.com/garuspl/gta6-gps-hud) (MIT) & [Alexr03/x3GPS](https://github.com/Alexr03/x3GPS) (MIT) — GTA VI `1.0.2.1` GPS slot & turn instruction memory layout research.

Fan-made open-source project. Not affiliated with Rockstar Games or Take-Two Interactive.
