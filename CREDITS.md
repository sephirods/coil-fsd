# Credits & Attribution

Coil FSD v2.4.1 is licensed under the [MIT License](LICENSE).

## Primary Authors

- **Coil FSD** — Copyright (c) 2026 `sephirods` (`Valkans#6561`)

## Contributors

- **`evandroid`** ([PR #4](https://github.com/sephirods/coil-fsd/pull/4)) — Tequila Native `1.0.2.1` image compatibility and unit tests in `plugins/fsd_radar.cpp`.

## Third-Party Open-Source Credits (MIT)

- **[VantageXV/glass-car-screen](https://github.com/VantageXV/glass-car-screen)** (`car_screen.h` single-file bridge, *"Free to use, change and ship"*) — Optional dashboard touchscreen integration in `v2.1.0` (Coil FSD ships only the free `car_screen.h` header and our own original offline HTML app; Glass Car Screen itself is GPL-3.0-or-later and is **not** bundled).
- **[EraSoftware/AutoDriveUnlocked](https://github.com/EraSoftware/AutoDriveUnlocked)** (Polaris, MIT License) — Early research baselines and adapted concepts from Coil FSD `v2.0.0` (aircraft/boat navigation in `v2.3.0` was subsequently rewritten in-house):
  - Helicopter and plane mission cruise speeds and arrival radii
  - Boat open-water / `waterNear` ring snapping pattern
  - Differentiated stuck-recovery watch (`Waits` / `Tries` / `Idles`, heading turn grace, patience window)
  - Multi-reach curve-speed lookahead and wrong-way route projection penalty
  - Vehicle pool chunked reads (`0x1000`), header validation, and longer-window (`>= 0.25 s`) velocity tracking in `fsd_radar.cpp`
- **[mirrox1337/better-driving](https://github.com/mirrox1337/better-driving)** (Copyright (c) 2026 `mirrox1337`, MIT License) — Original base autopilot concept.
- **[letilav0/VISE](https://github.com/letilav0/VISE)** (MIT License) — Script host ABI and DX12 ImGui HUD overlay bridge.
- **[IkBrian/VI-CopBlips](https://github.com/IkBrian/VI-CopBlips)** (MIT License) — Minimap-only person-dot blip style (`0x811F9939`) research.
- **[garuspl/gta6-gps-hud](https://github.com/garuspl/gta6-gps-hud)** (MIT License) & **[Alexr03/x3GPS](https://github.com/Alexr03/x3GPS)** (MIT License) — GTA VI `1.0.2.1` GPS slot and turn-instruction memory layout research.

Fan-made open-source project. Not affiliated with Rockstar Games or Take-Two Interactive.
