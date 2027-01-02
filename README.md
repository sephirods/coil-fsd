<p align="center">
  <img src="docs/images/cover.png" alt="Coil FSD Cover" width="100%">
</p>

# Coil FSD

Drive across Vice City without touching the wheel. **Coil FSD** is a standalone Full Self-Driving mod for **Grand Theft Auto VI (`1.0.2.1` + VISE)** with a clean **Tesla FSD-inspired dashboard** that shows the road, traffic, turns, and lane changes live as you ride.

**Author:** `Valkans#6561` (Fluxer)

---

## Preview

<p align="center">
  <img src="docs/images/widget_closeup.png" alt="Coil FSD Live Overtaking Preview" width="88%">
</p>

<details>
<summary><b>More screenshots</b></summary>

| Overtaking in Traffic | Curved Night Ramp |
| :---: | :---: |
| ![Overtaking live](docs/images/overtaking_live.png) | ![Curved ramp night](docs/images/curved_ramp_night.png) |

| Highway Traffic Detection | Sunset Highway Cruise |
| :---: | :---: |
| ![Night highway traffic](docs/images/night_highway_traffic.png) | ![Sunset highway](docs/images/sunset_highway.jpg) |

</details>

---

## What It Does

- **Set a waypoint and go:** mark any spot on the map (or follow a mission route) and Coil FSD drives you there smoothly, brakes for turns and traffic lights, and parks when you arrive.
- **4 driving styles** (switch anytime, even on the move):
  - **Street** *(default)* — obeys the speed limit and stops at red lights.
  - **Cruise** — drives 25% above the speed limit and stops at red lights.
  - **Fast** — drives 55% above the speed limit and runs red lights when clear.
  - **Race** — no speed cap, aggressive passing, runs red lights when clear.
- **Smart overtaking:** turns active passing and stopped-car avoidance **ON** in **Fast** and **Race** (plus radar-guarded oncoming-lane passing in **Race** only). Turn it **OFF** anytime to switch both modes back to calmer follow-behind driving.
- **Live FSD mini-display:** shows your speed and distance automatically in **metric (`km/h`, `m`, `km`) or imperial (`mph`, `ft`, `mi`)** to match your game setting, road speed limit, upcoming turn arrow and distance, curved road lanes matched to the real street, nearby traffic scaled by real vehicle type (**cars, SUVs/pickups, trucks/buses, motorcycles, and boats/jet skis**), **on-foot pedestrians** (amber alert when stepping into your lane), brake lights, oncoming headlights, blind-spot alerts, and remaining trip distance.
- **Instant takeover:** press gas or brake anytime and you immediately have the wheel back.
- **Built-in settings menu (`F1`):** customize everything in-game with keyboard, controller, or mouse — in **English** or **Español**.
- **Works on land, sea, and air:** supports cars, motorcycles (gentler anti-drift), boats & jet skis (**Cruise / Hurry / Race**, automatic docking near destination, extended 220 m boat radar that hides shoreline cars; hold `X` to disengage), helicopters (smooth approach, automatic clear-spot landing search up to 300 m, auto landing gear, live cruise altitude presets `40 / 80 / 130 / 200 m`), and planes (smooth climb, cruise, and gentle descent to 100 m before destination with **Low / Mid / High** modes and a dedicated sky HUD).
- **Optional minimap dots:** show nearby cars directly on GTA's own minimap (off by default).
- **Optional always-on display:** keep the FSD screen visible inside your vehicle even when no driving mode is active (off by default).

---

## Quick Install

1. Download **`CoilFSD-v2.4.1.zip`** from the [latest release](https://github.com/sephirods/coil-fsd/releases/latest).
2. Extract the zip **directly into your VISE `bin` folder** (do **not** extract it into a `CoilFSD-v2.4.1/` subfolder). Your files must sit here:

```text
<your GTA VI / VISE folder>/
  plugins/
    fsd-radar.asi
  scripts/
    fsd.luau
    lib/
      fsd_ui.luau
      fsd_boat.luau
      fsd_air.luau
```

*(If your loader uses a `bin` folder, put `plugins/` and `scripts/` inside `bin/`.)*

3. Launch the game, get in a vehicle, set a waypoint on the map, and press **`LB + D-Pad Right`** (or **`Numpad 1`**).

> **Tip:** Press **`F1`** anytime to open the Coil FSD settings panel. While the panel is open, game controls are paused so you won't accidentally honk, shoot, or turn the car.

> **Troubleshooting (if `F1` does not appear):**
> - Double-check all **5 files** are in the exact folders above (no extra subfolder from unzipping).
> - Make sure you are on a **VISE build with working mod/plugin support** (`0.8.1+` or compatible loader such as Tequila/Vodka) and that no older autopilot mod (like `betterdriving`) is active at the same time.
> - Open **`vise.log`** and confirm you see `fsd-radar: ready` and `Coil FSD v2.4.1 loaded`. If you report an issue, please attach **`vise.log`**.

> **Optional — Glass Car Screen dashboard app:**
> If you also use [Glass Car Screen](https://github.com/VantageXV/glass-car-screen), download **`CoilFSD-GlassCarScreen-v2.4.1.zip`** from the release and extract it into your `car-screen/apps/` folder (creates `car-screen/apps/coil-fsd/`). If you don't use Glass Car Screen, skip it — Coil FSD works identically without it.
>
> *Supported Glass Car Screen vehicles (engine running):* **Benefactor Dubsta**, **Obey Animus**, **Benefactor Schafter S**, and **Enus Paragon**.

| Cockpit View (Unzoomed) | Dashboard View (Zoomed — `F2` / `LB + RB`) |
| :---: | :---: |
| ![Glass Car Screen cockpit wide](docs/images/glass_dashboard_wide.jpg) | ![Glass Car Screen zoomed live overtaking](docs/images/glass_dashboard_zoom.jpg) |

---

## Controls

Every key and controller button can be remapped inside **`F1 → Controls`**.

| Action | Controller | Keyboard |
| --- | --- | --- |
| Start / Switch mode | `LB + D-Pad Left / Right` | `Numpad 1` |
| Heli cruise altitude | `LB + D-Pad Up / Down` | `F1 → Heli Mode` |
| Boat disengage | Hold `X` | — |
| Take over / Stop | `LT` or `RT` | `S` or `W` |
| Open settings panel | — | `F1` |
| Navigate panel | `LB / RB`, `D-Pad`, `A`, `B` | `Q / E`, `Arrows`, `Enter`, `Esc` |

*`Numpad 2 / -` are left free for other mods.*

---

## Default Settings

- **Language:** English *(switch to Español in `F1 → Display`)*
- **Starting mode:** Street
- **Notifications:** On
- **Widget opacity:** 80%
- **Widget position:** Auto (bottom-right corner)
- **Curved road preview:** On
- **Always show widget:** Off
- **Minimap car dots:** Off
- **Debug log:** Off

---

## Technical Details & Credits

<details>
<summary><b>Click to expand (architecture, build instructions, and attribution)</b></summary>

### Architecture

- **`plugins/fsd_radar.cpp` (`fsd-radar.asi`)** — Read-only C++20 VISE plugin (`KERNEL32.dll`, `USER32.dll`, `WS2_32.dll`, UCRT only). **Zero D3D12 / DXGI / MinHook hooks** and zero game memory writes, so it is safe alongside DLSS, XeSS, FSR, and Frame Generation `2x+`.
  - `fsd:radar` (10 Hz): full vehicle-pool & on-foot ped-pool (`0x0ABB6918`) scan, pitch-compensated bridge/underpass vertical filter, real bounding-box width & length, dynamic rear blind-spot margin, NPC turn-signal state, up to 16 closest vehicles (lead car guaranteed), and up to 14 closest on-foot pedestrians (filtering seated occupants). In boats/jet skis, switches automatically to extended watercraft mode (220 m ahead, 25 m behind, ±55 m lateral, ±8 m vertical, up to 32 vessels, filtering out shoreline cars).
  - `fsd:gps` (10 Hz): direct read-only GPS manager reader (`Slot 0` waypoint / `Slot 1` mission, skips `RydeMe` Slot 2 and race through-points), ordered local curve ahead, local sharp-bend detector, remaining arc-length, and native turn-by-turn instructions.
  - `fsd:roads` (10 Hz, queried ~4 Hz): current road lane count (`PATH::GET_NTH_CLOSEST_VEHICLE_NODE_ID_WITH_HEADING`) stabilized over 6 consecutive readings.
  - `fsd:mouse` (~30 Hz while panel open): Win32 cursor & click bridge restricted to the foreground game window.
  - `fsd:hud` / `fsd:cmd`: optional read-only dashboard bridge for [Glass Car Screen](https://github.com/VantageXV/glass-car-screen), forwarding live state and validated touchscreen commands.
- **`scripts/fsd.luau`** — Driving state machine built on `TASK::_TASK_VEHICLE_AUTOPILOT_TO_COORD` + `K_GPS_ROUTE`, radar-guarded `0x200` oncoming-lane toggle in Race mode, automatic visual overtake detection, traffic-light/rear reverse guards, parking, FSD-only anti-drift, per-vehicle learning (`car_profiles`), and automatic blinkers.
- **`scripts/lib/fsd_ui.luau`** — Separate UI module rendered through VISE's DX12 ImGui overlay (`vise.ui.on_hud`), keeping scripts well under VISE's 256 KB watcher limit and Luau's 200-local register limit. Optional minimap-only dots use GTA VI's native person-dot blip style (`0x811F9939`) with 8-byte `REMOVE_BLIP` cleanup.
- **`scripts/lib/fsd_boat.luau`** — Dedicated boat & jet ski navigation module with GPS cruise, automatic docking within 80 m, and 3 speed modes (**Cruise**, **Hurry**, **Race**).
- **`scripts/lib/fsd_air.luau`** — Dedicated helicopter & plane autopilot module: smooth heli deceleration approach, clear-spot landing search (up to 300 m with road/occupancy/3D-volume checks and safe hover handoff), and 3-phase plane flight (**climb → cruise → gentle descent to 100 m**).

### Build from Source

Requires MinGW-w64 (`g++-mingw-w64-x86-64`):

```bash
x86_64-w64-mingw32-g++ -std=c++20 -O2 -Wall -Wextra -shared \
  -static -static-libgcc -static-libstdc++ \
  -Iplugins plugins/fsd_radar.cpp -luser32 -lws2_32 -o fsd-radar.asi
```

Releases are built and packaged automatically by GitHub Actions (`.github/workflows/release.yml`) when pushing a `v*` tag.

### Credits & License

Licensed under the [MIT License](LICENSE). Built with gratitude on community research:

- [VantageXV/glass-car-screen](https://github.com/VantageXV/glass-car-screen) (`car_screen.h`, *"Free to use, change and ship"*) — optional dashboard touchscreen bridge & app API (Glass Car Screen itself is GPL-3.0-or-later and not bundled).
- [EraSoftware/AutoDriveUnlocked](https://github.com/EraSoftware/AutoDriveUnlocked) (Polaris, MIT) — early aircraft/boat research baselines, stuck-watch, curve-lookahead, and chunked radar/velocity-tracking design.
- [mirrox1337/better-driving](https://github.com/mirrox1337/better-driving) (MIT) — original base autopilot concept.
- [letilav0/VISE](https://github.com/letilav0/VISE) (MIT) — script host ABI and DX12 ImGui HUD bridge.
- [IkBrian/VI-CopBlips](https://github.com/IkBrian/VI-CopBlips) (MIT) — minimap-only person-dot blip research (`0x811F9939`).
- [garuspl/gta6-gps-hud](https://github.com/garuspl/gta6-gps-hud) (MIT) & [Alexr03/x3GPS](https://github.com/Alexr03/x3GPS) (MIT) — GTA VI `1.0.2.1` GPS slot and turn-instruction layout research.
- **`evandroid`** ([PR #4](https://github.com/sephirods/coil-fsd/pull/4)) — Tequila Native `1.0.2.1` image compatibility and unit tests in `fsd_radar.cpp`.

Fan-made open-source project. Not affiliated with Rockstar Games or Take-Two Interactive.

</details>
