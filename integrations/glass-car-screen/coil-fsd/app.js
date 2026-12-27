/* Coil FSD — Offline dashboard app for Glass Car Screen (MIT-compatible original code) */
(function () {
  "use strict";

  const HELI_ALTS = [40, 80, 130, 200];
  const LANE_W = 3.45;
  const STALE_MS = 2500;

  const I18N = {
    en: {
      waiting: "Waiting for Coil FSD",
      standby: "Standby",
      connected: "Connected",
      onFoot: "On foot",
      off: "Off",
      cruise: "Cruise",
      overtake: "Overtaking",
      hold: "Holding lane",
      light: "Waiting for light",
      oncoming: "Oncoming traffic",
      parking: "Parking",
      air_cruise: "Flying to waypoint",
      landing: "Landing",
      start: "Start FSD",
      stop: "Stop FSD",
      street: "Street",
      modeCruise: "Cruise",
      fast: "Fast",
      race: "Race",
      overtakeLbl: "Smart overtaking",
      antidriftLbl: "Anti-drift",
      blinkersLbl: "Blinkers",
      limit: "LIMIT",
      car: "Car",
      bike: "Bike",
      boat: "Boat",
      heli: "Helicopter",
      plane: "Plane",
      boatNote: "Open-water routing active",
      planeNote: "Cruise flight mode",
      heliNote: "Cruise altitude",
      alt: "Alt",
      gap: "Gap",
      pedAlert: "Pedestrian",
      navContinue: "Continue",
      navArrive: "Arrive",
      navUturn: "U-turn",
      navKeepLeft: "Keep left",
      navKeepRight: "Keep right",
      navTurnLeft: "Turn left",
      navTurnRight: "Turn right",
    },
    es: {
      waiting: "Esperando a Coil FSD",
      standby: "En espera",
      connected: "Conectado",
      onFoot: "A pie",
      off: "Apagado",
      cruise: "Crucero",
      overtake: "Adelantando",
      hold: "Carril libre",
      light: "En semáforo",
      oncoming: "Tráfico de frente",
      parking: "Aparcando",
      air_cruise: "Volando al destino",
      landing: "Aterrizando",
      start: "Iniciar FSD",
      stop: "Detener FSD",
      street: "Calle",
      modeCruise: "Crucero",
      fast: "Rápido",
      race: "Carrera",
      overtakeLbl: "Adelant. intel.",
      antidriftLbl: "Antideriva",
      blinkersLbl: "Direccionales",
      limit: "LÍMITE",
      car: "Auto",
      bike: "Moto",
      boat: "Lancha",
      heli: "Helicóptero",
      plane: "Avión",
      boatNote: "Navegación en agua activa",
      planeNote: "Modo crucero aéreo",
      heliNote: "Altura de crucero",
      alt: "Alt",
      gap: "Dist.",
      pedAlert: "Peatón",
      navContinue: "Sigue recto",
      navArrive: "Llegada",
      navUturn: "Cambio sentido",
      navKeepLeft: "Mantén izq.",
      navKeepRight: "Mantén der.",
      navTurnLeft: "Gira izq.",
      navTurnRight: "Gira der.",
    },
  };

  // DOM references
  const dom = {
    app: document.getElementById("app"),
    canvas: document.getElementById("fsd-canvas"),
    navCard: document.getElementById("nav-card"),
    navIcon: document.getElementById("nav-icon"),
    navDist: document.getElementById("nav-dist"),
    navLabel: document.getElementById("nav-label"),
    spdVal: document.getElementById("spd-val"),
    spdUnit: document.getElementById("spd-unit"),
    limitSign: document.getElementById("limit-sign"),
    limitCap: document.getElementById("limit-cap"),
    limitVal: document.getElementById("limit-val"),
    remPill: document.getElementById("rem-pill"),
    remVal: document.getElementById("rem-val"),
    statusText: document.getElementById("status-text"),
    metaChip: document.getElementById("meta-chip"),
    connLabel: document.getElementById("conn-label"),
    vehicleChip: document.getElementById("vehicle-chip"),
    btnToggle: document.getElementById("btn-toggle"),
    toggleLabel: document.getElementById("toggle-label"),
    modeGroup: document.getElementById("mode-group"),
    modePills: Array.from(document.querySelectorAll(".mode-pill")),
    craftBar: document.getElementById("craft-bar"),
    craftTitle: document.getElementById("craft-title"),
    craftSub: document.getElementById("craft-sub"),
    btnHeliAlt: document.getElementById("btn-heli-alt"),
    heliAltLabel: document.getElementById("heli-alt-label"),
    heliAltVal: document.getElementById("heli-alt-val"),
    togOvertake: document.getElementById("tog-overtake"),
    togAntidrift: document.getElementById("tog-antidrift"),
    togBlinkers: document.getElementById("tog-blinkers"),
    lblOvertake: document.getElementById("lbl-overtake"),
    lblAntidrift: document.getElementById("lbl-antidrift"),
    lblBlinkers: document.getElementById("lbl-blinkers"),
  };

  const ctx = dom.canvas.getContext("2d");
  const carApi = typeof window.car === "object" && window.car !== null ? window.car : null;
  const reducedMotion =
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const state = {
    modHere: false,
    shown: true,
    lastRxMs: 0,
    lastNavCode: null,
    lastNavSide: null,
    lang: "en",
    inVeh: false,
    lanes: 2,
    egoLat: 0,
    latOk: false,
    hud: null,
    radar: null,
    gps: null,
    cw: 0,
    ch: 0,
    dpr: 1,
    prevSpdKmh: 0,
    brakingSmoothed: 0,
    rafId: 0,
    lastFrameMs: 0,
    lastUiSyncMs: 0,
  };

  function tr() {
    return state.lang === "es" ? I18N.es : I18N.en;
  }

  function isLive() {
    return state.modHere && state.lastRxMs > 0 && performance.now() - state.lastRxMs < STALE_MS;
  }

  function isMetric() {
    if (!carApi || typeof carApi.speedUnit !== "function") return true;
    const u = String(carApi.speedUnit() || "km/h").toLowerCase();
    return u.indexOf("mi") === -1 && u.indexOf("mph") === -1;
  }

  function formatSpeed(kmh) {
    const val = Number.isFinite(kmh) ? Math.max(0, kmh) : 0;
    if (isMetric()) return { num: Math.round(val), unit: "km/h" };
    return { num: Math.round(val * 0.621371), unit: "mph" };
  }

  function formatDist(meters) {
    const m = Number.isFinite(meters) ? Math.max(0, meters) : 0;
    if (carApi && typeof carApi.distance === "function") {
      try {
        const s = carApi.distance(m);
        if (s) return String(s);
      } catch (_err) {
        // fall through to local formatting
      }
    }
    if (isMetric()) {
      if (m >= 1000) return (m / 1000).toFixed(1) + " km";
      return Math.round(m) + " m";
    }
    const ft = m * 3.28084;
    if (ft >= 528) return (m / 1609.344).toFixed(1) + " mi";
    return Math.round(ft / 10) * 10 + " ft";
  }

  function clamp(v, lo, hi) {
    return v < lo ? lo : v > hi ? hi : v;
  }

  function send(payload) {
    if (!carApi || typeof carApi.tell !== "function" || !state.modHere) return;
    try {
      carApi.tell(payload);
    } catch (_err) {
      // ignore send failures when link drops mid-frame
    }
  }

  function setDisabled(el, disabled) {
    el.setAttribute("aria-disabled", disabled ? "true" : "false");
  }

  function buildTurnSvg(code, side) {
    // Clean geometric turn icons (original inline SVG, zero external assets)
    if (code === 7) {
      return (
        '<svg viewBox="0 0 28 28" fill="none">' +
        '<circle cx="14" cy="14" r="10" stroke="#22c55e" stroke-width="2.4"/>' +
        '<path d="M9.5 14.5l3 3 6-6.5" stroke="#22c55e" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }
    if (code === 6) {
      return (
        '<svg viewBox="0 0 28 28" fill="none">' +
        '<path d="M19 22V10.5a5 5 0 0 0-10 0V19" stroke="currentColor" stroke-width="2.6" stroke-linecap="round"/>' +
        '<path d="M5.5 15.5L9 19.5l3.5-4" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }
    const flip = side === 2 ? ' transform="translate(28 0) scale(-1 1)"' : "";
    if (code === 3) {
      return (
        '<svg viewBox="0 0 28 28" fill="none"><g' +
        flip +
        ">" +
        '<path d="M11 23V14.5c0-2.5 1.8-4.5 5-6.5l3-1.8" stroke="currentColor" stroke-width="2.6" stroke-linecap="round"/>' +
        '<path d="M14.5 5.2L19.6 5.8 18.2 10.8" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>' +
        '<path d="M11 13V6" stroke="currentColor" stroke-width="2" opacity="0.32" stroke-linecap="round"/>' +
        "</g></svg>"
      );
    }
    if (code === 2 || code === 4 || code === 5) {
      const sharp = code === 4 || code === 5;
      const d = sharp ? "M10 23V10h11" : "M10 23V13.5a3.5 3.5 0 0 1 3.5-3.5H21";
      return (
        '<svg viewBox="0 0 28 28" fill="none"><g' +
        flip +
        ">" +
        '<path d="' +
        d +
        '" stroke="currentColor" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"/>' +
        '<path d="M16.8 5.6L21.5 10l-4.7 4.4" stroke="currentColor" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</g></svg>"
      );
    }
    return (
      '<svg viewBox="0 0 28 28" fill="none">' +
      '<path d="M14 23V6" stroke="currentColor" stroke-width="2.8" stroke-linecap="round"/>' +
      '<path d="M9.2 10.6L14 5.5l4.8 5.1" stroke="currentColor" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"/>' +
      "</svg>"
    );
  }

  function updateDom() {
    const live = isLive();
    const hud = live ? state.hud : null;
    const radar = live ? state.radar : null;
    const gps = live ? state.gps : null;
    const inVeh = live && (state.inVeh || (hud && hud.in_veh));
    const kind = inVeh && hud && Number.isFinite(hud.kind) ? Math.floor(hud.kind) : inVeh ? 1 : 0;
    const t = tr();

    // Determine status ID for badge & color theme
    let sid = "waiting";
    let statusTxt = t.waiting;
    if (live) {
      if (!inVeh) {
        sid = "off";
        statusTxt = t.onFoot;
      } else if (hud && typeof hud.state_id === "string" && hud.state_id.length > 0) {
        sid = hud.state_id;
        statusTxt = t[sid] || t.cruise;
      } else if (hud && hud.engaged) {
        sid = "cruise";
        statusTxt = t.cruise;
      } else {
        sid = "off";
        statusTxt = t.off;
      }
    }

    dom.app.className = "app state-" + sid;
    dom.app.dataset.kind = String(kind);
    dom.statusText.textContent = statusTxt;
    dom.connLabel.textContent = live ? t.connected : t.standby;

    // Vehicle type pill
    const kindMap = { 1: t.car, 2: t.bike, 3: t.boat, 4: t.heli, 5: t.plane };
    if (live && inVeh && kindMap[kind]) {
      dom.vehicleChip.textContent = kindMap[kind];
      dom.vehicleChip.classList.remove("hidden");
    } else {
      dom.vehicleChip.classList.add("hidden");
    }

    // Speed & limit sign
    let spdKmh = 0;
    if (hud && Number.isFinite(hud.spd)) spdKmh = hud.spd;
    else if (radar && Number.isFinite(radar.spd)) spdKmh = radar.spd * 3.6;

    const spdFmt = formatSpeed(inVeh ? spdKmh : 0);
    dom.spdVal.textContent = String(spdFmt.num);
    dom.spdUnit.textContent = spdFmt.unit;

    const limKmh = hud && Number.isFinite(hud.lim) ? hud.lim : 0;
    if (inVeh && kind !== 3 && kind !== 4 && kind !== 5 && limKmh >= 15) {
      const limFmt = formatSpeed(limKmh);
      dom.limitCap.textContent = t.limit;
      dom.limitVal.textContent = String(limFmt.num);
      dom.limitSign.classList.toggle("over", spdKmh > limKmh + 8);
      dom.limitSign.classList.remove("hidden");
    } else {
      dom.limitSign.classList.add("hidden");
    }

    // Remaining distance
    const remM =
      gps && gps.active && Number.isFinite(gps.rem_m) && gps.rem_m > 1
        ? gps.rem_m
        : hud && hud.wp_active && Number.isFinite(hud.dest_left) && hud.dest_left > 1
          ? hud.dest_left
          : 0;
    if (inVeh && remM > 1) {
      dom.remVal.textContent = formatDist(remM);
      dom.remPill.classList.remove("hidden");
    } else {
      dom.remPill.classList.add("hidden");
    }

    // Turn instruction card
    const turn = gps && gps.active && gps.turn ? gps.turn : null;
    if (inVeh && turn && kind !== 3 && kind !== 4 && kind !== 5) {
      const code = Number(turn.code) || 0;
      const side = Number(turn.side) || 0;
      let label = t.navContinue;
      if (code === 7) label = t.navArrive;
      else if (code === 6) label = t.navUturn;
      else if (code === 3) label = side === 2 ? t.navKeepLeft : t.navKeepRight;
      else if (code === 2 || code === 4 || code === 5)
        label = side === 2 ? t.navTurnLeft : t.navTurnRight;

      dom.navDist.textContent = formatDist(Number(turn.dist_m) || 0);
      dom.navLabel.textContent = label;
      if (state.lastNavCode !== code || state.lastNavSide !== side) {
        state.lastNavCode = code;
        state.lastNavSide = side;
        dom.navIcon.innerHTML = buildTurnSvg(code, side);
      }
      dom.navCard.classList.remove("hidden");
    } else {
      dom.navCard.classList.add("hidden");
    }

    // Bottom-right contextual telemetry chip
    let metaText = "";
    let metaAlert = false;
    if (live && inVeh) {
      const peds = radar && Array.isArray(radar.peds) ? radar.peds : [];
      const pedHazard = peds.some(
        (p) => Array.isArray(p) && p.length >= 2 && p[0] > -0.5 && p[0] < 28 && Math.abs(p[1]) < 2.6
      );
      if (pedHazard && kind !== 3 && kind !== 4 && kind !== 5) {
        metaText = t.pedAlert;
        metaAlert = true;
      } else if (kind === 4 || kind === 5) {
        const alt = hud && Number.isFinite(hud.alt_m) ? Math.round(hud.alt_m) : 0;
        const hdg = hud && Number.isFinite(hud.hdg_deg) ? Math.round((hud.hdg_deg + 360) % 360) : 0;
        metaText = t.alt + " " + formatDist(alt) + "  " + String(hdg).padStart(3, "0") + "°";
      } else if (kind === 3) {
        const hdg = hud && Number.isFinite(hud.hdg_deg) ? Math.round((hud.hdg_deg + 360) % 360) : 0;
        metaText = String(hdg).padStart(3, "0") + "°";
      } else {
        const ag = radar && Number.isFinite(radar.ag) && radar.ag < 200 ? radar.ag : null;
        const gap = ag !== null ? ag : hud && Number.isFinite(hud.gap) && hud.gap < 200 ? hud.gap : null;
        if (gap !== null) {
          metaText = t.gap + " " + formatDist(gap);
        }
      }
    }
    if (metaText) {
      dom.metaChip.textContent = metaText;
      dom.metaChip.classList.toggle("alert", metaAlert);
      dom.metaChip.classList.remove("hidden");
    } else {
      dom.metaChip.classList.add("hidden");
    }

    // Controls labels & state
    const canControl = live && inVeh;
    const engaged = Boolean(hud && hud.engaged);
    dom.toggleLabel.textContent = engaged ? t.stop : t.start;
    dom.btnToggle.classList.toggle("engaged", engaged);
    dom.btnToggle.setAttribute("aria-pressed", engaged ? "true" : "false");
    setDisabled(dom.btnToggle, !canControl);

    const isCraft = inVeh && (kind === 3 || kind === 4 || kind === 5);
    dom.modeGroup.classList.toggle("hidden", isCraft);
    dom.craftBar.classList.toggle("hidden", !isCraft);

    const activeMode = hud && Number.isFinite(hud.mode) ? Math.floor(hud.mode) : 2;
    const modeNames = [t.street, t.modeCruise, t.fast, t.race];
    dom.modePills.forEach((btn, idx) => {
      const m = idx + 1;
      btn.textContent = modeNames[idx];
      btn.setAttribute("aria-pressed", m === activeMode ? "true" : "false");
      setDisabled(btn, !canControl);
    });

    if (isCraft) {
      dom.craftTitle.textContent = kindMap[kind] || t.car;
      if (kind === 4) {
        const hAlt = hud && Number.isFinite(hud.cfg_heli_alt) ? Math.round(hud.cfg_heli_alt) : 80;
        dom.craftSub.textContent = t.heliNote;
        dom.heliAltLabel.textContent = t.alt;
        dom.heliAltVal.textContent = hAlt + " m";
        dom.btnHeliAlt.classList.remove("hidden");
        setDisabled(dom.btnHeliAlt, !canControl);
      } else {
        dom.craftSub.textContent = kind === 3 ? t.boatNote : t.planeNote;
        dom.btnHeliAlt.classList.add("hidden");
      }
    }

    const overtakeOn = hud ? hud.cfg_overtake !== false : true;
    const antidriftOn = hud ? hud.cfg_antidrift !== false : true;
    const blinkersOn = hud ? hud.cfg_blinkers !== false : true;

    dom.lblOvertake.textContent = t.overtakeLbl;
    dom.lblAntidrift.textContent = t.antidriftLbl;
    dom.lblBlinkers.textContent = t.blinkersLbl;

    dom.togOvertake.setAttribute("aria-pressed", overtakeOn ? "true" : "false");
    dom.togAntidrift.setAttribute("aria-pressed", antidriftOn ? "true" : "false");
    dom.togBlinkers.setAttribute("aria-pressed", blinkersOn ? "true" : "false");

    setDisabled(dom.togOvertake, !live);
    setDisabled(dom.togAntidrift, !live);
    setDisabled(dom.togBlinkers, !live);
  }

  // ---- Canvas Geometry & Projection ----
  function resizeCanvas() {
    const rect = dom.canvas.parentElement.getBoundingClientRect();
    const w = Math.max(120, Math.floor(rect.width));
    const h = Math.max(100, Math.floor(rect.height));
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    if (w !== state.cw || h !== state.ch || dpr !== state.dpr) {
      state.cw = w;
      state.ch = h;
      state.dpr = dpr;
      dom.canvas.width = Math.floor(w * dpr);
      dom.canvas.height = Math.floor(h * dpr);
    }
  }

  function makeProjector(w, h) {
    // Ground-plane perspective tuned for both wide (1280x480) and tall (960x1044) screens
    const egoY = h * 0.80;
    const horizonY = h * 0.16;
    const spanY = egoY - horizonY;
    const basePxPerM = clamp(w * 0.036, 13, 28);
    const farDist = 66;
    const depthK = 0.044;

    return {
      egoY,
      horizonY,
      farDist,
      proj(fwd, lat) {
        const f = clamp(fwd, -12, 74);
        const z = 1 / Math.max(0.28, 1 + f * depthK);
        const norm = (1 - z) / (1 - 1 / (1 + farDist * depthK));
        const sy = egoY - norm * spanY;
        const sx = w * 0.5 + lat * basePxPerM * z;
        return { x: sx, y: sy, s: z, px: basePxPerM * z };
      },
    };
  }

  function buildRoadCenter(gps, egoLat, latOk, timeSec, live) {
    // Returns ordered array of {fwd, lat} samples from -10m to 70m
    const out = [];
    if (live && gps && gps.active && Array.isArray(gps.pts) && gps.pts.length >= 2) {
      const raw = [];
      for (let i = 0; i < gps.pts.length; i++) {
        const p = gps.pts[i];
        if (!Array.isArray(p) || p.length < 2) continue;
        const pf = Number(p[0]);
        const pl = Number(p[1]);
        if (Number.isFinite(pf) && Number.isFinite(pl)) {
          raw.push({ fwd: clamp(pf, -18, 76), lat: clamp(pl, -55, 55) });
        }
      }
      if (raw.length >= 2) {
        // Anchor gently behind ego along first tangent
        const dx0 = raw[1].fwd - raw[0].fwd;
        const dy0 = raw[1].lat - raw[0].lat;
        const d0 = Math.hypot(dx0, dy0) || 1;
        out.push({ fwd: raw[0].fwd - (dx0 / d0) * 10, lat: raw[0].lat - (dy0 / d0) * 10 });
        for (let i = 0; i < raw.length; i++) out.push(raw[i]);
        // Extend slightly past last point for horizon continuity
        const n = raw.length;
        const dx1 = raw[n - 1].fwd - raw[n - 2].fwd;
        const dy1 = raw[n - 1].lat - raw[n - 2].lat;
        const d1 = Math.hypot(dx1, dy1) || 1;
        if (raw[n - 1].fwd < 66) {
          const ext = 68 - raw[n - 1].fwd;
          out.push({
            fwd: raw[n - 1].fwd + (dx1 / d1) * ext,
            lat: clamp(raw[n - 1].lat + (dy1 / d1) * ext, -60, 60),
          });
        }
        return smoothCurve(out);
      }
    }

    // Fallback road: subtle highway curve in standby, gently centered with ego_lat when live
    const shift = live && latOk ? clamp(-egoLat, -4.5, 4.5) : 0;
    const curveAmp = live ? 0 : reducedMotion ? 2.2 : 2.2 + Math.sin(timeSec * 0.28) * 1.1;
    for (let f = -10; f <= 70; f += 5) {
      const k = Math.max(0, f) / 60;
      const lat = shift + curveAmp * k * k;
      out.push({ fwd: f, lat });
    }
    return out;
  }

  function smoothCurve(pts) {
    if (pts.length < 3) return pts;
    const res = [pts[0]];
    for (let i = 1; i < pts.length - 1; i++) {
      const a = pts[i - 1];
      const b = pts[i];
      const c = pts[i + 1];
      res.push({ fwd: a.fwd * 0.25 + b.fwd * 0.75, lat: a.lat * 0.25 + b.lat * 0.75 });
      res.push({ fwd: b.fwd * 0.75 + c.fwd * 0.25, lat: b.lat * 0.75 + c.lat * 0.25 });
    }
    res.push(pts[pts.length - 1]);
    return res;
  }

  function sampleRoadLat(center, fwd) {
    if (!center.length) return 0;
    if (fwd <= center[0].fwd) return center[0].lat;
    for (let i = 0; i < center.length - 1; i++) {
      const a = center[i];
      const b = center[i + 1];
      if ((fwd >= a.fwd && fwd <= b.fwd) || (fwd >= b.fwd && fwd <= a.fwd)) {
        const span = b.fwd - a.fwd;
        if (Math.abs(span) < 0.01) return a.lat;
        const t = (fwd - a.fwd) / span;
        return a.lat + (b.lat - a.lat) * t;
      }
    }
    return center[center.length - 1].lat;
  }

  function drawRoundedRect(c, x, y, w, h, r) {
    const rad = Math.min(r, w * 0.5, h * 0.5);
    c.beginPath();
    c.moveTo(x + rad, y);
    c.lineTo(x + w - rad, y);
    c.quadraticCurveTo(x + w, y, x + w, y + rad);
    c.lineTo(x + w, y + h - rad);
    c.quadraticCurveTo(x + w, y + h, x + w - rad, y + h);
    c.lineTo(x + rad, y + h);
    c.quadraticCurveTo(x, y + h, x, y + h - rad);
    c.lineTo(x, y + rad);
    c.quadraticCurveTo(x, y, x + rad, y);
    c.closePath();
  }

  function drawRoadSurface(c, w, h, P, center, lanes, live, speedMps, timeSec, sid) {
    const halfRight = lanes * LANE_W * 0.5 + 1.4;
    const halfLeft = lanes * LANE_W * 0.5 + 1.4;

    // Background sky-to-ground gradient
    const bg = c.createLinearGradient(0, 0, 0, h);
    bg.addColorStop(0, "#080c12");
    bg.addColorStop(0.24, "#0d131c");
    bg.addColorStop(1, "#0b1017");
    c.fillStyle = bg;
    c.fillRect(0, 0, w, h);

    // Subtle horizon glow line
    const horGlow = c.createRadialGradient(w * 0.5, P.horizonY, 0, w * 0.5, P.horizonY, w * 0.55);
    const glowColor =
      sid === "overtake" || sid === "light"
        ? "rgba(245, 158, 11, 0.10)"
        : sid === "parking"
          ? "rgba(34, 197, 94, 0.11)"
          : sid === "oncoming"
            ? "rgba(239, 68, 68, 0.11)"
            : live
              ? "rgba(59, 130, 246, 0.12)"
              : "rgba(148, 163, 184, 0.08)";
    horGlow.addColorStop(0, glowColor);
    horGlow.addColorStop(1, "rgba(0,0,0,0)");
    c.fillStyle = horGlow;
    c.fillRect(0, 0, w, h);

    // Build asphalt polygon
    const leftEdge = [];
    const rightEdge = [];
    for (let i = 0; i < center.length; i++) {
      const pt = center[i];
      leftEdge.push(P.proj(pt.fwd, pt.lat - halfLeft));
      rightEdge.push(P.proj(pt.fwd, pt.lat + halfRight));
    }

    const roadGrad = c.createLinearGradient(0, P.horizonY, 0, h);
    roadGrad.addColorStop(0, "rgba(23, 30, 42, 0.18)");
    roadGrad.addColorStop(0.35, "rgba(27, 35, 48, 0.88)");
    roadGrad.addColorStop(1, "#18202c");

    c.beginPath();
    c.moveTo(leftEdge[0].x, leftEdge[0].y);
    for (let i = 1; i < leftEdge.length; i++) c.lineTo(leftEdge[i].x, leftEdge[i].y);
    for (let i = rightEdge.length - 1; i >= 0; i--) c.lineTo(rightEdge[i].x, rightEdge[i].y);
    c.closePath();
    c.fillStyle = roadGrad;
    c.fill();

    // Solid outer shoulders
    const strokeEdge = (pts, color, width) => {
      c.beginPath();
      c.moveTo(pts[0].x, pts[0].y);
      for (let i = 1; i < pts.length; i++) c.lineTo(pts[i].x, pts[i].y);
      c.strokeStyle = color;
      c.lineWidth = width;
      c.stroke();
    };
    strokeEdge(leftEdge, "rgba(245, 158, 11, 0.36)", 1.6);
    strokeEdge(rightEdge, "rgba(255, 255, 255, 0.24)", 1.5);

    // Inner dashed lane dividers aligned to real lane count
    const scrollPhase = reducedMotion ? 0 : (timeSec * Math.max(speedMps, live ? 0 : 8)) % 9;
    const laneStep = (halfLeft + halfRight - 1.2) / Math.max(1, lanes);
    for (let l = 1; l < lanes; l++) {
      const offset = -halfLeft + 0.6 + laneStep * l;
      c.save();
      c.strokeStyle = "rgba(226, 232, 240, 0.28)";
      c.lineWidth = 1.4;
      c.setLineDash([12, 14]);
      c.lineDashOffset = scrollPhase * 3.1;
      c.beginPath();
      for (let i = 0; i < center.length; i++) {
        const p = P.proj(center[i].fwd, center[i].lat + offset);
        if (i === 0) c.moveTo(p.x, p.y);
        else c.lineTo(p.x, p.y);
      }
      c.stroke();
      c.restore();
    }

    // Center double-yellow divider hint on left shoulder when >= 2 lanes
    if (lanes >= 2) {
      for (const dOff of [-0.14, 0.14]) {
        c.beginPath();
        for (let i = 0; i < center.length; i++) {
          const p = P.proj(center[i].fwd, center[i].lat - halfLeft + 0.55 + dOff);
          if (i === 0) c.moveTo(p.x, p.y);
          else c.lineTo(p.x, p.y);
        }
        c.strokeStyle = "rgba(245, 158, 11, 0.22)";
        c.lineWidth = 1.1;
        c.stroke();
      }
    }

    // Active FSD driving ribbon along GPS path
    if (live && sid !== "off") {
      const ribbonColor =
        sid === "overtake" || sid === "light"
          ? "rgba(245, 158, 11, 0.34)"
          : sid === "parking"
            ? "rgba(34, 197, 94, 0.38)"
            : sid === "oncoming"
              ? "rgba(239, 68, 68, 0.32)"
              : "rgba(59, 130, 246, 0.38)";
      const maxF = sid === "light" ? 15 : sid === "parking" ? 26 : 58;
      const ribL = [];
      const ribR = [];
      for (let f = 1.5; f <= maxF; f += 3.5) {
        const rl = sampleRoadLat(center, f);
        ribL.push(P.proj(f, rl - 0.92));
        ribR.push(P.proj(f, rl + 0.92));
      }
      if (ribL.length >= 2) {
        const rg = c.createLinearGradient(0, P.horizonY, 0, P.egoY);
        rg.addColorStop(0, "rgba(0,0,0,0)");
        rg.addColorStop(1, ribbonColor);
        c.beginPath();
        c.moveTo(ribL[0].x, ribL[0].y);
        for (let i = 1; i < ribL.length; i++) c.lineTo(ribL[i].x, ribL[i].y);
        for (let i = ribR.length - 1; i >= 0; i--) c.lineTo(ribR[i].x, ribR[i].y);
        c.closePath();
        c.fillStyle = rg;
        c.fill();
      }
    }

    // Traffic light stop bar ahead
    if (live && sid === "light") {
      const stopF = 15;
      const sl = sampleRoadLat(center, stopF);
      const a = P.proj(stopF, sl - halfLeft + 0.6);
      const b = P.proj(stopF, sl + halfRight - 0.6);
      c.strokeStyle = "rgba(245, 158, 11, 0.85)";
      c.lineWidth = 3.5;
      c.beginPath();
      c.moveTo(a.x, a.y);
      c.lineTo(b.x, b.y);
      c.stroke();
    }

    // Parking target spot box
    if (live && sid === "parking") {
      const pf = 22;
      const pl = sampleRoadLat(center, pf) + 1.5;
      const c1 = P.proj(pf - 3.2, pl - 1.35);
      const c2 = P.proj(pf + 3.2, pl + 1.35);
      c.save();
      c.strokeStyle = "rgba(34, 197, 94, 0.9)";
      c.fillStyle = "rgba(34, 197, 94, 0.16)";
      c.lineWidth = 2;
      drawRoundedRect(c, c1.x, c2.y, Math.max(10, c2.x - c1.x), Math.max(10, c1.y - c2.y), 6);
      c.fill();
      c.stroke();
      c.restore();
    }

    // Overtake directional arc ahead of ego car
    if (live && sid === "overtake" && state.hud) {
      const dir = Number(state.hud.overtake_dir) >= 0 ? -1 : 1;
      const p0 = P.proj(4, 0);
      const p1 = P.proj(13, dir * 1.9);
      const p2 = P.proj(24, dir * 3.1);
      c.save();
      c.strokeStyle = "#f59e0b";
      c.lineWidth = 3.2;
      c.setLineDash([8, 6]);
      c.lineDashOffset = reducedMotion ? 0 : -(timeSec * 18) % 14;
      c.beginPath();
      c.moveTo(p0.x, p0.y);
      c.quadraticCurveTo(p1.x, p1.y, p2.x, p2.y);
      c.stroke();
      c.setLineDash([]);
      c.fillStyle = "#f59e0b";
      c.beginPath();
      c.arc(p2.x, p2.y, 4.5, 0, Math.PI * 2);
      c.fill();
      c.restore();
    }
  }

  function drawVehicle(c, P, opts) {
    const { fwd, lat, hw, hl, dir, isLead, blk, isEgo, egoKind, braking, timeSec } = opts;
    const pr = P.proj(fwd, lat);
    const wid = Math.max(isEgo ? 22 : 9, hw * 2 * pr.px * 1.06);
    const len = Math.max(isEgo ? 42 : 16, hl * 2 * pr.px * 0.96);
    const cx = pr.x;
    const cy = pr.y;

    const isBike = (isEgo && egoKind === 2) || (!isEgo && hw < 0.65);
    const isTruck = !isEgo && hl > 3.1;
    const isSuv = !isEgo && !isTruck && hl > 2.55;
    const isOncoming = !isEgo && dir === -1;

    c.save();

    // Soft ground shadow
    c.fillStyle = "rgba(0, 0, 0, 0.42)";
    drawRoundedRect(c, cx - wid * 0.56, cy - len * 0.42, wid * 1.12, len * 0.96, wid * 0.3);
    c.fill();

    // Oncoming headlight beams facing ego
    if (isOncoming) {
      const coneLen = Math.max(18, 12 * pr.px);
      const grad = c.createLinearGradient(cx, cy + len * 0.4, cx, cy + len * 0.4 + coneLen);
      grad.addColorStop(0, "rgba(255, 240, 210, 0.42)");
      grad.addColorStop(1, "rgba(255, 240, 210, 0)");
      c.fillStyle = grad;
      c.beginPath();
      c.moveTo(cx - wid * 0.38, cy + len * 0.4);
      c.lineTo(cx + wid * 0.38, cy + len * 0.4);
      c.lineTo(cx + wid * 1.05, cy + len * 0.4 + coneLen);
      c.lineTo(cx - wid * 1.05, cy + len * 0.4 + coneLen);
      c.closePath();
      c.fill();
    }

    // Lead highlight arc in front of vehicle rear bumper
    if (isLead && !isEgo) {
      c.strokeStyle = braking ? "#ef4444" : "#60a5fa";
      c.lineWidth = 2.4;
      c.beginPath();
      c.moveTo(cx - wid * 0.62, cy + len * 0.56);
      c.lineTo(cx + wid * 0.62, cy + len * 0.56);
      c.stroke();
    }

    // Vehicle body
    let bodyFill = "#4b5563";
    let roofFill = "#334155";
    let stroke = "rgba(255,255,255,0.2)";
    if (isEgo) {
      bodyFill = "#e2e8f0";
      roofFill = "#94a3b8";
      stroke = "#ffffff";
    } else if (isOncoming) {
      bodyFill = "#472c30";
      roofFill = "#2b1c1f";
      stroke = "rgba(239, 68, 68, 0.85)";
    } else if (isLead) {
      bodyFill = "#64748b";
      roofFill = "#334155";
      stroke = "rgba(96, 165, 250, 0.9)";
    } else if (isTruck) {
      bodyFill = "#526071";
      roofFill = "#3e4b5b";
    } else if (isSuv) {
      bodyFill = "#525e6d";
      roofFill = "#374151";
    }

    const r = isBike ? wid * 0.48 : isTruck ? 4 : wid * 0.24;
    const drawW = isBike ? Math.max(7, wid * 0.72) : wid;
    drawRoundedRect(c, cx - drawW * 0.5, cy - len * 0.5, drawW, len, r);
    c.fillStyle = bodyFill;
    c.fill();
    c.strokeStyle = stroke;
    c.lineWidth = isEgo ? 1.6 : 1.1;
    c.stroke();

    if (isBike) {
      // Rider helmet
      c.fillStyle = isEgo ? "#1e293b" : "#94a3b8";
      c.beginPath();
      c.arc(cx, cy, Math.max(3, drawW * 0.34), 0, Math.PI * 2);
      c.fill();
    } else if (isTruck) {
      // Trailer/box roof line
      drawRoundedRect(c, cx - drawW * 0.42, cy - len * 0.34, drawW * 0.84, len * 0.76, 3);
      c.fillStyle = roofFill;
      c.fill();
    } else {
      // Cabin / glass canopy
      drawRoundedRect(c, cx - drawW * 0.36, cy - len * 0.22, drawW * 0.72, len * 0.46, r * 0.65);
      c.fillStyle = isEgo ? "#1e293b" : "#1f2937";
      c.fill();
      c.fillStyle = roofFill;
      drawRoundedRect(c, cx - drawW * 0.3, cy - len * 0.1, drawW * 0.6, len * 0.22, r * 0.5);
      c.fill();
    }

    // Rear brake lightbar (ego & same-direction vehicles)
    if (!isOncoming) {
      const barAlpha = braking ? 0.96 : isEgo ? 0.45 : 0.22;
      c.fillStyle = "rgba(239, 68, 68, " + barAlpha + ")";
      c.fillRect(cx - drawW * 0.4, cy + len * 0.43, drawW * 0.8, Math.max(2, len * 0.07));
      if (braking && isEgo) {
        c.fillStyle = "rgba(239, 68, 68, 0.22)";
        drawRoundedRect(c, cx - drawW * 0.56, cy + len * 0.42, drawW * 1.12, len * 0.2, 4);
        c.fill();
      }
    } else {
      // Twin oncoming headlights
      c.fillStyle = "#fef3c7";
      const hwDot = Math.max(2, drawW * 0.14);
      c.fillRect(cx - drawW * 0.36, cy + len * 0.42, hwDot, 3);
      c.fillRect(cx + drawW * 0.36 - hwDot, cy + len * 0.42, hwDot, 3);
    }

    // Active turn signal blinkers (blk: 1 = left, -1 = right)
    const blinkOn = Math.floor(timeSec * 3.2) % 2 === 0;
    if (blk !== 0 && blinkOn) {
      c.fillStyle = "#f59e0b";
      const bx = blk === 1 ? cx - drawW * 0.48 : cx + drawW * 0.32;
      c.fillRect(bx, cy + len * 0.35, Math.max(3, drawW * 0.16), Math.max(3, len * 0.12));
      if (isEgo) {
        c.fillRect(bx, cy - len * 0.44, Math.max(3, drawW * 0.16), Math.max(3, len * 0.1));
      }
    }

    c.restore();
  }

  function drawPedestrian(c, P, fwd, lat, timeSec) {
    const pr = P.proj(fwd, lat);
    const hazard = fwd > -0.5 && fwd < 28 && Math.abs(lat) < 2.6;
    const r = Math.max(3.2, 0.36 * pr.px);

    c.save();
    if (hazard) {
      const pulse = reducedMotion ? 1 : 0.72 + Math.sin(timeSec * 8) * 0.28;
      c.strokeStyle = "rgba(245, 158, 11, " + pulse.toFixed(2) + ")";
      c.fillStyle = "rgba(245, 158, 11, 0.22)";
      c.lineWidth = 1.8;
      c.beginPath();
      c.arc(pr.x, pr.y, r * 2.5, 0, Math.PI * 2);
      c.fill();
      c.stroke();
    }
    // Shoulders
    c.fillStyle = hazard ? "#fbbf24" : "#94a3b8";
    c.beginPath();
    c.ellipse(pr.x, pr.y, r * 1.15, r * 0.65, 0, 0, Math.PI * 2);
    c.fill();
    // Head
    c.fillStyle = hazard ? "#fef3c7" : "#e2e8f0";
    c.beginPath();
    c.arc(pr.x, pr.y - r * 0.7, r * 0.58, 0, Math.PI * 2);
    c.fill();
    c.restore();
  }

  function drawWaterScene(c, w, h, P, radar, hud, timeSec) {
    const bg = c.createLinearGradient(0, 0, 0, h);
    bg.addColorStop(0, "#06131f");
    bg.addColorStop(1, "#0b2234");
    c.fillStyle = bg;
    c.fillRect(0, 0, w, h);

    // Subtle sonar range arcs
    c.strokeStyle = "rgba(56, 189, 248, 0.14)";
    c.lineWidth = 1;
    for (const d of [18, 36, 54]) {
      const p = P.proj(d, 0);
      c.beginPath();
      c.arc(w * 0.5, P.egoY, Math.max(20, P.egoY - p.y), Math.PI * 1.12, Math.PI * 1.88);
      c.stroke();
    }

    // Wake ribbon when moving
    if (hud && hud.engaged) {
      const pr0 = P.proj(1.5, 0);
      const pr1 = P.proj(48, 0);
      const wg = c.createLinearGradient(0, pr1.y, 0, pr0.y);
      wg.addColorStop(0, "rgba(56, 189, 248, 0)");
      wg.addColorStop(1, "rgba(56, 189, 248, 0.34)");
      c.fillStyle = wg;
      c.beginPath();
      c.moveTo(pr0.x - 14, pr0.y);
      c.lineTo(pr0.x + 14, pr0.y);
      c.lineTo(pr1.x + 6, pr1.y);
      c.lineTo(pr1.x - 6, pr1.y);
      c.closePath();
      c.fill();
    }

    // Nearby vessels
    if (radar && Array.isArray(radar.cars)) {
      radar.cars.forEach((v) => {
        if (!Array.isArray(v) || v.length < 4) return;
        const pr = P.proj(Number(v[0]) || 0, Number(v[1]) || 0);
        c.fillStyle = v[3] === -1 ? "rgba(239,68,68,0.8)" : "rgba(148,163,184,0.75)";
        c.beginPath();
        c.arc(pr.x, pr.y, Math.max(4, (Number(v[2]) || 1.2) * pr.px * 0.8), 0, Math.PI * 2);
        c.fill();
      });
    }

    // Ego boat hull
    const pr = P.proj(0, 0);
    const wave = reducedMotion ? 0 : Math.sin(timeSec * 3) * 1.4;
    c.save();
    c.translate(pr.x, pr.y + wave);
    c.fillStyle = "#e2e8f0";
    c.beginPath();
    c.moveTo(0, -28);
    c.quadraticCurveTo(15, -8, 12, 22);
    c.lineTo(-12, 22);
    c.quadraticCurveTo(-15, -8, 0, -28);
    c.closePath();
    c.fill();
    c.fillStyle = "#0ea5e9";
    c.fillRect(-6, -4, 12, 12);
    c.restore();
  }

  function drawAirScene(c, w, h, kind, hud, timeSec) {
    const bg = c.createLinearGradient(0, 0, 0, h);
    bg.addColorStop(0, "#08101c");
    bg.addColorStop(1, "#0e1928");
    c.fillStyle = bg;
    c.fillRect(0, 0, w, h);

    const cx = w * 0.5;
    const cy = h * 0.56;
    const r = Math.min(w, h) * 0.34;
    const alt = hud && Number.isFinite(hud.alt_m) ? Math.max(0, hud.alt_m) : 0;

    // Radar compass ring
    c.strokeStyle = "rgba(96, 165, 250, 0.24)";
    c.lineWidth = 1.4;
    c.beginPath();
    c.arc(cx, cy, r, 0, Math.PI * 2);
    c.stroke();
    c.strokeStyle = "rgba(255, 255, 255, 0.08)";
    c.beginPath();
    c.arc(cx, cy, r * 0.56, 0, Math.PI * 2);
    c.stroke();

    // Forward flight corridor ribbon
    if (hud && hud.engaged) {
      const fg = c.createLinearGradient(0, cy - r * 1.15, 0, cy);
      fg.addColorStop(0, "rgba(59, 130, 246, 0)");
      fg.addColorStop(1, "rgba(59, 130, 246, 0.35)");
      c.fillStyle = fg;
      c.beginPath();
      c.moveTo(cx - 12, cy);
      c.lineTo(cx + 12, cy);
      c.lineTo(cx + 4, cy - r * 1.15);
      c.lineTo(cx - 4, cy - r * 1.15);
      c.closePath();
      c.fill();
    }

    // Ground shadow offset by altitude
    const shOff = clamp(alt * 0.08, 4, 22);
    c.fillStyle = "rgba(0, 0, 0, 0.32)";
    c.beginPath();
    c.ellipse(cx + shOff * 0.7, cy + shOff, 14, 7, 0, 0, Math.PI * 2);
    c.fill();

    // Aircraft silhouette
    c.save();
    c.translate(cx, cy);
    if (kind === 4) {
      // Helicopter fuselage + tail + spinning rotor blur
      c.fillStyle = "#e2e8f0";
      drawRoundedRect(c, -8, -16, 16, 26, 8);
      c.fill();
      c.fillRect(-2.5, 8, 5, 18);
      c.fillRect(-8, 22, 16, 3);
      const ang = reducedMotion ? 0.6 : timeSec * 14;
      c.strokeStyle = "rgba(226, 232, 240, 0.7)";
      c.lineWidth = 2.4;
      for (const a of [ang, ang + Math.PI * 0.5]) {
        c.beginPath();
        c.moveTo(Math.cos(a) * -28, Math.sin(a) * -28);
        c.lineTo(Math.cos(a) * 28, Math.sin(a) * 28);
        c.stroke();
      }
    } else {
      // Swept-wing plane
      c.fillStyle = "#e2e8f0";
      c.beginPath();
      c.moveTo(0, -28);
      c.lineTo(6, -6);
      c.lineTo(34, 8);
      c.lineTo(32, 13);
      c.lineTo(6, 4);
      c.lineTo(4, 20);
      c.lineTo(14, 26);
      c.lineTo(13, 30);
      c.lineTo(0, 26);
      c.lineTo(-13, 30);
      c.lineTo(-14, 26);
      c.lineTo(-4, 20);
      c.lineTo(-6, 4);
      c.lineTo(-32, 13);
      c.lineTo(-34, 8);
      c.lineTo(-6, -6);
      c.closePath();
      c.fill();
      // Nav lights
      c.fillStyle = "#ef4444";
      c.beginPath();
      c.arc(-32, 10, 2.5, 0, Math.PI * 2);
      c.fill();
      c.fillStyle = "#22c55e";
      c.beginPath();
      c.arc(32, 10, 2.5, 0, Math.PI * 2);
      c.fill();
    }
    c.restore();
  }

  function renderFrame(nowMs) {
    if (!state.shown) {
      state.rafId = 0;
      return;
    }
    state.rafId = window.requestAnimationFrame(renderFrame);

    const dt = state.lastFrameMs ? Math.min(0.1, (nowMs - state.lastFrameMs) / 1000) : 0.016;
    state.lastFrameMs = nowMs;
    const timeSec = nowMs / 1000;

    // Periodic UI DOM refresh (~10 Hz) to pick up stale timeout / updates
    if (nowMs - state.lastUiSyncMs >= 100) {
      state.lastUiSyncMs = nowMs;
      updateDom();
    }

    resizeCanvas();
    const w = state.cw;
    const h = state.ch;
    ctx.setTransform(state.dpr, 0, 0, state.dpr, 0, 0);

    const live = isLive();
    const hud = live ? state.hud : null;
    const radar = live ? state.radar : null;
    const gps = live ? state.gps : null;
    const inVeh = live && (state.inVeh || (hud && hud.in_veh));
    const kind = inVeh && hud && Number.isFinite(hud.kind) ? Math.floor(hud.kind) : 1;
    const sid = live && hud && hud.state_id ? hud.state_id : live ? "off" : "waiting";

    const P = makeProjector(w, h);

    if (inVeh && kind === 3) {
      drawWaterScene(ctx, w, h, P, radar, hud, timeSec);
      return;
    }
    if (inVeh && (kind === 4 || kind === 5)) {
      drawAirScene(ctx, w, h, kind, hud, timeSec);
      return;
    }

    const spdKmh =
      hud && Number.isFinite(hud.spd)
        ? hud.spd
        : radar && Number.isFinite(radar.spd)
          ? radar.spd * 3.6
          : 0;
    const speedMps = spdKmh / 3.6;

    // Smooth ego brake light indicator
    const decel = (state.prevSpdKmh - spdKmh) / Math.max(dt, 0.05);
    state.prevSpdKmh = spdKmh;
    const wantBrake = live && inVeh && (sid === "light" || decel > 6.5 || (hud && hud.engaged && spdKmh < 2.5));
    state.brakingSmoothed += ((wantBrake ? 1 : 0) - state.brakingSmoothed) * Math.min(1, dt * 8);

    const center = buildRoadCenter(gps, state.egoLat, state.latOk, timeSec, live);
    drawRoadSurface(ctx, w, h, P, center, clamp(state.lanes || 2, 1, 3), live, speedMps, timeSec, sid);

    // Draw gap bar on road ahead if lead vehicle exists
    if (live && radar && Array.isArray(radar.cars)) {
      const leadCar = radar.cars.find((v) => Array.isArray(v) && v.length >= 5 && v[4] === 1);
      if (leadCar) {
        const lhl = clamp(leadCar.length >= 7 ? Number(leadCar[6]) || 2.35 : 2.35, 0.8, 12.0);
        const lhw = clamp(Number(leadCar[2]) || 1.0, 0.4, 3.2);
        const lf = clamp(Number(leadCar[0]) || 0, 3, 62);
        const ll = Number(leadCar[1]) || 0;
        const pA = P.proj(lf - lhl - 0.5, ll - lhw - 0.25);
        const pB = P.proj(lf - lhl - 0.5, ll + lhw + 0.25);
        ctx.strokeStyle = "rgba(96, 165, 250, 0.65)";
        ctx.lineWidth = 2.2;
        ctx.beginPath();
        ctx.moveTo(pA.x, pA.y);
        ctx.lineTo(pB.x, pB.y);
        ctx.stroke();
      }

      // Painter's order: draw farthest vehicles first
      const sorted = radar.cars
        .filter((v) => Array.isArray(v) && v.length >= 6)
        .slice()
        .sort((a, b) => (Number(b[0]) || 0) - (Number(a[0]) || 0));

      for (let i = 0; i < sorted.length; i++) {
        const v = sorted[i];
        const vf = Number(v[0]) || 0;
        const vl = Number(v[1]) || 0;
        const vhw = clamp(Number(v[2]) || 1.0, 0.4, 3.2);
        const vdir = Number(v[3]) || 0;
        const visLead = v[4] === 1;
        const vblk = Number(v[5]) || 0;
        const vhl = clamp(v.length >= 7 ? Number(v[6]) || 2.35 : 2.35, 0.8, 12.0);
        const otherSlow =
          vdir === 1 &&
          visLead &&
          radar.as !== undefined &&
          Number(radar.as) >= 0 &&
          Number(radar.as) < Math.max(2, speedMps * 0.72);
        drawVehicle(ctx, P, {
          fwd: vf,
          lat: vl,
          hw: vhw,
          hl: vhl,
          dir: vdir,
          isLead: visLead,
          blk: vblk,
          isEgo: false,
          egoKind: kind,
          braking: otherSlow,
          timeSec,
        });
      }
    }

    // On-foot pedestrians
    if (live && radar && Array.isArray(radar.peds)) {
      for (let i = 0; i < radar.peds.length; i++) {
        const p = radar.peds[i];
        if (!Array.isArray(p) || p.length < 2) continue;
        drawPedestrian(ctx, P, Number(p[0]) || 0, Number(p[1]) || 0, timeSec);
      }
    }

    // Ego vehicle (real dimensions when radar available)
    const ml = radar && Number.isFinite(radar.ml) && radar.ml > 1 ? radar.ml : 4.7;
    const mw = radar && Number.isFinite(radar.mw) && radar.mw > 0.5 ? radar.mw : 2.0;
    drawVehicle(ctx, P, {
      fwd: 0,
      lat: 0,
      hw: mw * 0.5,
      hl: ml * 0.5,
      dir: 1,
      isLead: false,
      blk: hud ? Number(hud.blinker) || 0 : 0,
      isEgo: true,
      egoKind: kind,
      braking: state.brakingSmoothed > 0.35,
      timeSec,
    });
  }

  function startLoop() {
    if (!state.rafId && state.shown) {
      state.lastFrameMs = 0;
      state.rafId = window.requestAnimationFrame(renderFrame);
    }
  }

  // ---- Incoming Mod Message Handler ----
  function handleModData(data) {
    if (!data || typeof data !== "object") return;
    if (data.type !== "state" && !data.hud && !data.radar && !data.gps) return;

    state.modHere = true;
    state.lastRxMs = performance.now();
    if (typeof data.in_veh === "boolean") state.inVeh = data.in_veh;
    if (Number.isFinite(data.lanes)) state.lanes = clamp(Math.floor(data.lanes), 1, 3);
    if (Number.isFinite(data.ego_lat)) state.egoLat = data.ego_lat;
    if (typeof data.lat_ok === "boolean") state.latOk = data.lat_ok;
    if (data.hud !== undefined) state.hud = data.hud && typeof data.hud === "object" ? data.hud : null;
    if (data.radar !== undefined)
      state.radar = data.radar && typeof data.radar === "object" ? data.radar : null;
    if (data.gps !== undefined) state.gps = data.gps && typeof data.gps === "object" ? data.gps : null;

    if (state.hud && (state.hud.cfg_lang === "es" || state.hud.cfg_lang === "en")) {
      state.lang = state.hud.cfg_lang;
    }
    updateDom();
  }

  // ---- Control Handlers (Touch + D-Pad Enter/Space) ----
  dom.btnToggle.addEventListener("click", () => {
    if (!isLive() || !state.inVeh) return;
    send({ cmd: "toggle" });
  });

  dom.modePills.forEach((btn) => {
    btn.addEventListener("click", () => {
      if (!isLive() || !state.inVeh) return;
      const mode = clamp(Math.floor(Number(btn.dataset.mode) || 2), 1, 4);
      send({ cmd: "mode", mode });
    });
  });

  function bindToggle(btn, key) {
    btn.addEventListener("click", () => {
      if (!isLive()) return;
      const cur = btn.getAttribute("aria-pressed") === "true";
      const next = !cur;
      btn.setAttribute("aria-pressed", next ? "true" : "false");
      send({ cmd: key, val: next });
    });
  }
  bindToggle(dom.togOvertake, "overtake");
  bindToggle(dom.togAntidrift, "antidrift");
  bindToggle(dom.togBlinkers, "blinkers");

  dom.btnHeliAlt.addEventListener("click", () => {
    if (!isLive() || !state.inVeh) return;
    const cur =
      state.hud && Number.isFinite(state.hud.cfg_heli_alt) ? Math.round(state.hud.cfg_heli_alt) : 80;
    let next = HELI_ALTS[0];
    for (let i = 0; i < HELI_ALTS.length; i++) {
      if (HELI_ALTS[i] > cur + 5) {
        next = HELI_ALTS[i];
        break;
      }
    }
    send({ cmd: "heli_alt", val: next });
  });

  // ---- Glass Car Screen Bridge Wiring ----
  if (carApi && typeof carApi.on === "function") {
    carApi.on("told", handleModData);
    carApi.on("mod", (here) => {
      state.modHere = Boolean(here);
      if (state.modHere) {
        send({ cmd: "sync" });
      }
      updateDom();
    });
    carApi.on("shown", (vis) => {
      state.shown = vis !== false;
      if (state.shown) {
        updateDom();
        startLoop();
      } else if (state.rafId) {
        window.cancelAnimationFrame(state.rafId);
        state.rafId = 0;
      }
    });
    if (carApi.ready && typeof carApi.ready.then === "function") {
      carApi.ready
        .then(() => {
          send({ cmd: "sync" });
          updateDom();
        })
        .catch(() => {});
    }
  }

  window.addEventListener("resize", () => {
    resizeCanvas();
  });

  updateDom();
  resizeCanvas();
  startLoop();
})();
