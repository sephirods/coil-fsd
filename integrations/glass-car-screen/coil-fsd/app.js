/* Coil FSD — Offline Glass Car Screen dashboard app (MIT-compatible original code)
 * Visual projection, arc-length curve smoothing, lane inference, and vehicle silhouettes
 * mirror our own Coil FSD scripts/lib/fsd_ui.luau module.
 */
(function () {
  "use strict";

  const HELI_ALTS = [40, 80, 130, 200];
  const STALE_MS = 2500;
  const EGO_PROJ_FWD = 7.0;
  const PROJ_MAX_FWD = 64.0;
  const NUM_BINS = 20;

  const I18N = {
    en: {
      waiting: "Disconnected",
      onFoot: "On foot",
      off: "Standby",
      cruise: "Following GPS",
      cruiseFree: "Cruise",
      overtake: "Overtaking",
      hold: "Holding lane",
      light: "Stopped",
      oncoming: "Waiting oncoming",
      parking: "Parking",
      air_cruise: "Flying to waypoint",
      landing: "Landing",
      start: "Start",
      stop: "Stop",
      street: "Street",
      modeCruise: "Cruise",
      fast: "Fast",
      race: "Race",
      overtakeLbl: "Overtake",
      antidriftLbl: "Anti-drift",
      blinkersLbl: "Blinkers",
      limit: "LIM",
      car: "Car",
      bike: "Bike",
      boat: "Boat",
      heli: "Helicopter",
      plane: "Plane",
      boatNote: "Open-water routing",
      planeNote: "Cruise flight mode",
      alt: "Alt",
      heliAltTitle: "Heli altitude",
      settings: "Settings",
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
      waiting: "Sin conexión",
      onFoot: "A pie",
      off: "En espera",
      cruise: "Siguiendo GPS",
      cruiseFree: "Crucero",
      overtake: "Adelantando",
      hold: "Carril libre",
      light: "Detenido",
      oncoming: "Esperando frente",
      parking: "Aparcando",
      air_cruise: "Volando al marcador",
      landing: "Aterrizando",
      start: "Iniciar",
      stop: "Detener",
      street: "Calle",
      modeCruise: "Crucero",
      fast: "Rápido",
      race: "Carrera",
      overtakeLbl: "Adelantar",
      antidriftLbl: "Antiderrape",
      blinkersLbl: "Intermitentes",
      limit: "LIM",
      car: "Auto",
      bike: "Moto",
      boat: "Lancha",
      heli: "Helicóptero",
      plane: "Avión",
      boatNote: "Navegación en agua",
      planeNote: "Crucero aéreo",
      alt: "Alt",
      heliAltTitle: "Altura heli",
      settings: "Ajustes",
      pedAlert: "Peatón",
      navContinue: "Recto",
      navArrive: "Llegada",
      navUturn: "Cambio sentido",
      navKeepLeft: "Mantén izq.",
      navKeepRight: "Mantén der.",
      navTurnLeft: "Gira izq.",
      navTurnRight: "Gira der.",
    },
  };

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
    statusText: document.getElementById("status-text"),
    metaChip: document.getElementById("meta-chip"),
    vehicleChip: document.getElementById("vehicle-chip"),
    drawerBackdrop: document.getElementById("drawer-backdrop"),
    settingsDrawer: document.getElementById("settings-drawer"),
    drawerTitle: document.getElementById("drawer-title"),
    btnDrawerClose: document.getElementById("btn-drawer-close"),
    btnSettings: document.getElementById("btn-settings"),
    btnToggle: document.getElementById("btn-toggle"),
    toggleLabel: document.getElementById("toggle-label"),
    modeGroup: document.getElementById("mode-group"),
    modePills: Array.from(document.querySelectorAll(".mode-pill")),
    craftBar: document.getElementById("craft-bar"),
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

  const curveF = new Array(NUM_BINS);
  const curveL = new Array(NUM_BINS);
  for (let i = 0; i < NUM_BINS; i++) {
    curveF[i] = i * 4.0;
    curveL[i] = 0.0;
  }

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
    egoLatSmooth: 0,
    latOk: false,
    laneLeftAtMs: -99999,
    laneRightAtMs: -99999,
    closeOncAtMs: -99999,
    lastLaneSide: "left",
    scrollPhase: 0,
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

  function clamp(v, lo, hi) {
    return v < lo ? lo : v > hi ? hi : v;
  }

  function isLive() {
    return state.modHere && state.lastRxMs > 0 && performance.now() - state.lastRxMs < STALE_MS;
  }

  // Match Coil FSD's own HUD units: metric (km/h, m, km) by default unless hud.imperial === true
  function useMetric() {
    return !(state.hud && state.hud.imperial === true);
  }

  function formatSpeed(kmh) {
    const val = Number.isFinite(kmh) ? Math.max(0, kmh) : 0;
    if (useMetric()) return { num: Math.round(val), unit: "km/h" };
    return { num: Math.round(val * 0.621371), unit: "mph" };
  }

  function formatDist(meters) {
    const m = Number.isFinite(meters) ? Math.max(0, meters) : 0;
    if (useMetric()) {
      if (m >= 1000) return (m / 1000).toFixed(1) + " km";
      return Math.round(m) + " m";
    }
    const ft = m * 3.28084;
    if (ft >= 528) return (m / 1609.344).toFixed(1) + " mi";
    return Math.round(ft / 10) * 10 + " ft";
  }

  function send(payload) {
    if (!carApi || typeof carApi.tell !== "function" || !state.modHere) return;
    try {
      carApi.tell(payload);
    } catch (_err) {
      // link may close mid-click
    }
  }

  function setDisabled(el, disabled) {
    el.setAttribute("aria-disabled", disabled ? "true" : "false");
  }

  function stateRgb(sid) {
    if (sid === "light" || sid === "overtake" || sid === "hold") return [245, 158, 11];
    if (sid === "oncoming") return [239, 68, 68];
    if (sid === "parking" || sid === "landing") return [34, 197, 94];
    if (sid === "waiting" || sid === "off") return [100, 116, 139];
    return [96, 165, 250];
  }

  function rgba(rgb, a) {
    return "rgba(" + rgb[0] + "," + rgb[1] + "," + rgb[2] + "," + a + ")";
  }

  function buildTurnSvg(code, side) {
    if (code === 7) {
      return (
        '<svg viewBox="0 0 28 28" fill="none">' +
        '<circle cx="14" cy="14" r="10" stroke="#22c55e" stroke-width="2.5"/>' +
        '<path d="M9.5 14.5l3 3 6-6.5" stroke="#22c55e" stroke-width="2.7" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }
    if (code === 6) {
      return (
        '<svg viewBox="0 0 28 28" fill="none">' +
        '<path d="M19 22V10.5a5 5 0 0 0-10 0V19" stroke="currentColor" stroke-width="2.7" stroke-linecap="round"/>' +
        '<path d="M5.5 15.5L9 19.5l3.5-4" stroke="currentColor" stroke-width="2.7" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</svg>"
      );
    }
    const flip = side === 2 ? ' transform="translate(28 0) scale(-1 1)"' : "";
    if (code === 3) {
      return (
        '<svg viewBox="0 0 28 28" fill="none"><g' +
        flip +
        ">" +
        '<path d="M11 23V14.5c0-2.5 1.8-4.5 5-6.5l3-1.8" stroke="currentColor" stroke-width="2.7" stroke-linecap="round"/>' +
        '<path d="M14.5 5.2L19.6 5.8 18.2 10.8" stroke="currentColor" stroke-width="2.7" stroke-linecap="round" stroke-linejoin="round"/>' +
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
        '" stroke="currentColor" stroke-width="2.9" stroke-linecap="round" stroke-linejoin="round"/>' +
        '<path d="M16.8 5.6L21.5 10l-4.7 4.4" stroke="currentColor" stroke-width="2.9" stroke-linecap="round" stroke-linejoin="round"/>' +
        "</g></svg>"
      );
    }
    return (
      '<svg viewBox="0 0 28 28" fill="none">' +
      '<path d="M14 23V6" stroke="currentColor" stroke-width="2.9" stroke-linecap="round"/>' +
      '<path d="M9.2 10.6L14 5.5l4.8 5.1" stroke="currentColor" stroke-width="2.9" stroke-linecap="round" stroke-linejoin="round"/>' +
      "</svg>"
    );
  }

  function updateDom() {
    const live = isLive();
    const hud = live ? state.hud : null;
    const radar = live ? state.radar : null;
    const gps = live ? state.gps : null;
    const inVeh = live && (state.inVeh || Boolean(hud && hud.in_veh));
    const kind = inVeh && hud && Number.isFinite(hud.kind) ? Math.floor(hud.kind) : inVeh ? 1 : 0;
    const t = tr();

    let sid = "waiting";
    let statusTxt = t.waiting;
    if (live) {
      if (!inVeh) {
        sid = "off";
        statusTxt = t.onFoot;
      } else if (hud && typeof hud.state_id === "string" && hud.state_id.length > 0) {
        sid = hud.state_id;
        if (sid === "cruise") {
          statusTxt = gps && gps.active ? t.cruise : t.cruiseFree;
        } else {
          statusTxt = t[sid] || t.cruise;
        }
      } else if (hud && hud.engaged) {
        sid = "cruise";
        statusTxt = gps && gps.active ? t.cruise : t.cruiseFree;
      } else {
        sid = "off";
        statusTxt = t.off;
      }
    }

    dom.app.className = "app state-" + sid;
    dom.app.dataset.kind = String(kind);
    dom.statusText.textContent = statusTxt;

    const kindMap = { 1: t.car, 2: t.bike, 3: t.boat, 4: t.heli, 5: t.plane };
    if (live && inVeh && kindMap[kind]) {
      dom.vehicleChip.textContent = kindMap[kind];
      dom.vehicleChip.classList.remove("hidden");
    } else {
      dom.vehicleChip.classList.add("hidden");
    }

    // Speed & speed-limit sign (metric km/h default, matching fsd_ui.luau)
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

    const remM =
      gps && gps.active && Number.isFinite(gps.rem_m) && gps.rem_m > 1
        ? gps.rem_m
        : hud && hud.wp_active && Number.isFinite(hud.dest_left) && hud.dest_left > 1
          ? hud.dest_left
          : 0;
    if (inVeh && remM > 1) {
      dom.remPill.textContent = formatDist(remM);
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

    // Bottom-right contextual gap / alt / ped alert chip (matches fsd_ui.luau color thresholds)
    let metaText = "";
    let metaClass = "hud-chip meta-chip tabular";
    if (live && inVeh) {
      const peds = radar && Array.isArray(radar.peds) ? radar.peds : [];
      const pedHazard = peds.some(
        (p) => Array.isArray(p) && p.length >= 2 && p[0] > 0 && p[0] < 24 && Math.abs(p[1]) < 2.1
      );
      if (pedHazard && kind !== 3 && kind !== 4 && kind !== 5) {
        metaText = t.pedAlert;
        metaClass += " alert";
      } else if (kind === 4 || kind === 5) {
        const alt = hud && Number.isFinite(hud.alt_m) ? Math.round(hud.alt_m) : 0;
        const hdg = hud && Number.isFinite(hud.hdg_deg) ? Math.round((hud.hdg_deg + 360) % 360) : 0;
        metaText = t.alt + " " + formatDist(alt) + "  " + String(hdg).padStart(3, "0") + "°";
      } else if (kind === 3) {
        const hdg = hud && Number.isFinite(hud.hdg_deg) ? Math.round((hud.hdg_deg + 360) % 360) : 0;
        metaText = String(hdg).padStart(3, "0") + "°";
      } else {
        const ag = radar && Number.isFinite(radar.ag) && radar.ag < 900 ? radar.ag : null;
        const gap = ag !== null ? ag : hud && Number.isFinite(hud.gap) && hud.gap < 900 ? hud.gap : null;
        if (gap !== null) {
          metaText = formatDist(gap);
          if (gap < 6) metaClass += " warn";
          else if (gap < 10) metaClass += " alert";
        }
      }
    }
    if (metaText) {
      dom.metaChip.textContent = metaText;
      dom.metaChip.className = metaClass;
    } else {
      dom.metaChip.className = metaClass + " hidden";
    }

    // Controls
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
      btn.textContent = modeNames[idx];
      btn.setAttribute("aria-pressed", idx + 1 === activeMode ? "true" : "false");
      setDisabled(btn, !canControl);
    });

    if (isCraft) {
      if (kind === 4) {
        const hAlt = hud && Number.isFinite(hud.cfg_heli_alt) ? Math.round(hud.cfg_heli_alt) : 80;
        dom.craftSub.textContent = t.heli + " · " + hAlt + " m";
        dom.heliAltLabel.textContent = t.heliAltTitle;
        dom.heliAltVal.textContent = hAlt + " m";
        dom.btnHeliAlt.classList.remove("hidden");
        setDisabled(dom.btnHeliAlt, !canControl);
      } else {
        dom.craftSub.textContent = kind === 3 ? t.boatNote : t.planeNote;
        dom.btnHeliAlt.classList.add("hidden");
      }
    } else {
      dom.btnHeliAlt.classList.add("hidden");
    }

    dom.drawerTitle.textContent = t.settings;
    dom.btnSettings.setAttribute("aria-label", t.settings);
    dom.lblOvertake.textContent = t.overtakeLbl;
    dom.lblAntidrift.textContent = t.antidriftLbl;
    dom.lblBlinkers.textContent = t.blinkersLbl;
    dom.togOvertake.setAttribute("aria-pressed", hud ? (hud.cfg_overtake !== false ? "true" : "false") : "true");
    dom.togAntidrift.setAttribute("aria-pressed", hud ? (hud.cfg_antidrift !== false ? "true" : "false") : "true");
    dom.togBlinkers.setAttribute("aria-pressed", hud ? (hud.cfg_blinkers !== false ? "true" : "false") : "true");
    setDisabled(dom.togOvertake, !live);
    setDisabled(dom.togAntidrift, !live);
    setDisabled(dom.togBlinkers, !live);
  }

  // ---- Battle-tested curve smoothing & arc-length resampling (ported from fsd_ui.luau) ----
  function curveRawAtS(sM, arcS, ptsF, ptsL, n) {
    if (n < 2) return [sM, 0.0];
    if (sM <= 0.0) return [ptsF[0], ptsL[0]];
    for (let i = 0; i < n - 1; i++) {
      if (sM <= arcS[i + 1]) {
        const span = arcS[i + 1] - arcS[i];
        const t = span > 0.01 ? (sM - arcS[i]) / span : 0.0;
        return [ptsF[i] + (ptsF[i + 1] - ptsF[i]) * t, ptsL[i] + (ptsL[i + 1] - ptsL[i]) * t];
      }
    }
    const total = arcS[n - 1];
    const df = ptsF[n - 1] - ptsF[n - 2];
    const dl = ptsL[n - 1] - ptsL[n - 2];
    const seg = Math.hypot(df, dl);
    if (seg > 0.01) {
      const extra = sM - total;
      return [ptsF[n - 1] + (df / seg) * extra, ptsL[n - 1] + (dl / seg) * extra];
    }
    return [ptsF[n - 1], ptsL[n - 1]];
  }

  function smoothCurveBins(dt, gps, live, timeSec) {
    const a = clamp(dt * 12.0, 0.10, 0.48);
    const ptsF = [];
    const ptsL = [];
    const arcS = [];

    if (live && gps && gps.active && Array.isArray(gps.pts) && gps.pts.length >= 2) {
      const clean = [];
      for (let i = 0; i < gps.pts.length; i++) {
        const p = gps.pts[i];
        if (!Array.isArray(p) || p.length < 2) continue;
        const pf = Number(p[0]);
        const pl = Number(p[1]);
        if (Number.isFinite(pf) && Number.isFinite(pl)) {
          clean.push({ fwd: clamp(pf, -20, 90), lat: clamp(pl, -80, 80) });
        }
      }
      if (clean.length >= 2) {
        if (clean[0].fwd > 0.6 && Math.abs(clean[0].lat) < 1.1) {
          ptsF.push(0.0);
          ptsL.push(0.0);
          arcS.push(0.0);
        }
        for (let i = 0; i < clean.length; i++) {
          const pt = clean[i];
          if (pt.fwd >= -1.0 || ptsF.length > 0) {
            const n = ptsF.length;
            if (n === 0) {
              ptsF.push(pt.fwd);
              ptsL.push(pt.lat);
              arcS.push(0.0);
            } else {
              const df = pt.fwd - ptsF[n - 1];
              const dl = pt.lat - ptsL[n - 1];
              const seg = Math.hypot(df, dl);
              if (seg >= 0.25) {
                ptsF.push(pt.fwd);
                ptsL.push(pt.lat);
                arcS.push(arcS[n - 1] + seg);
              }
            }
          }
        }
      }
    }

    const n = ptsF.length;
    const standbyAmp = !live ? (reducedMotion ? 2.4 : 2.4 + Math.sin(timeSec * 0.3) * 1.1) : 0.0;
    for (let i = 0; i < NUM_BINS; i++) {
      const sM = i * 4.0;
      let tf = sM;
      let tl = 0.0;
      if (n >= 2) {
        const res = curveRawAtS(sM, arcS, ptsF, ptsL, n);
        tf = res[0];
        tl = res[1];
      } else if (!live) {
        const k = sM / 64.0;
        tl = standbyAmp * k * k;
      }
      // Guard against NaN/Inf spikes on malformed incoming data
      if (!Number.isFinite(tf)) tf = sM;
      if (!Number.isFinite(tl)) tl = 0.0;
      curveF[i] += (tf - curveF[i]) * a;
      curveL[i] += (tl - curveL[i]) * a;
    }
  }

  // Returns [cf, cl, nf, nl] where (nf, nl) is unit right-hand perpendicular normal in (fwd, lat)
  function curveFrameAt(sM) {
    const pos = clamp(sM / 4.0, 0.0, 18.999);
    const i = Math.floor(pos);
    const t = pos - i;
    const cf = curveF[i] + (curveF[i + 1] - curveF[i]) * t;
    const cl = curveL[i] + (curveL[i + 1] - curveL[i]) * t;
    const i0 = Math.max(0, i - 1);
    const i1 = Math.min(NUM_BINS - 1, i + 2);
    const df = curveF[i1] - curveF[i0];
    const dl = curveL[i1] - curveL[i0];
    const mag = Math.hypot(df, dl);
    if (mag < 0.05) return [cf, cl, 0.0, 1.0];
    return [cf, cl, -dl / mag, df / mag];
  }

  function resizeCanvas() {
    const rect = dom.canvas.parentElement.getBoundingClientRect();
    const w = Math.max(120, Math.floor(rect.width));
    const h = Math.max(96, Math.floor(rect.height));
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    if (w !== state.cw || h !== state.ch || dpr !== state.dpr) {
      state.cw = w;
      state.ch = h;
      state.dpr = dpr;
      dom.canvas.width = Math.floor(w * dpr);
      dom.canvas.height = Math.floor(h * dpr);
    }
  }

  // Exact perspective projection ported from scripts/lib/fsd_ui.luau
  function makeProjector(w, h) {
    const hy = h * 0.12;
    const by = h - Math.max(8, h * 0.05);
    const laneUnit = clamp(w * 0.135, 26, 68);
    // Vehicle pixel scale anchored to BOTH canvas height & width so cars never tower into HUD signs
    const vehScale = clamp(Math.min(h / 240, w / 360), 0.68, 1.75);

    return {
      hy,
      by,
      laneUnit,
      vehScale,
      proj(latM, fwdM) {
        const t = clamp(fwdM / PROJ_MAX_FWD, -0.06, 1.0);
        const p = t >= 0.0 ? 1.0 - Math.pow(1.0 - t, 1.85) : t * 1.85;
        const y = by - p * (by - hy);
        const s = clamp(1.0 - p * 0.78, 0.22, 1.08);
        const x = w * 0.5 + (latM / 3.6) * laneUnit * s;
        return { x, y, s };
      },
    };
  }

  function drawRoundedRect(c, x, y, w, h, r) {
    const rad = Math.max(0, Math.min(r, w * 0.5, h * 0.5));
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

  function drawSegment(c, x0, y0, x1, y1, color, width) {
    c.strokeStyle = color;
    c.lineWidth = width;
    c.lineCap = "round";
    c.beginPath();
    c.moveTo(x0, y0);
    c.lineTo(x1, y1);
    c.stroke();
  }

  function drawCircle(c, cx, cy, r, fill) {
    c.fillStyle = fill;
    c.beginPath();
    c.arc(cx, cy, Math.max(1, r), 0, Math.PI * 2);
    c.fill();
  }

  function drawBackground(c, w, h, isBoat, sid) {
    c.fillStyle = isBoat ? "#060e18" : "#090b10";
    c.fillRect(0, 0, w, h);

    // Multi-band horizon atmosphere mist matching fsd_ui.luau
    let mr = 61, mg = 107, mb = 224;
    if (isBoat) {
      mr = 36; mg = 143; mb = 199;
    } else if (sid === "oncoming") {
      mr = 240; mg = 69; mb = 69;
    }
    const band = Math.max(18, h * 0.24);
    const mist = c.createLinearGradient(0, 0, 0, band * 1.4);
    mist.addColorStop(0, "rgba(" + mr + "," + mg + "," + mb + ",0.16)");
    mist.addColorStop(0.5, "rgba(" + mr + "," + mg + "," + mb + ",0.06)");
    mist.addColorStop(1, "rgba(" + mr + "," + mg + "," + mb + ",0)");
    c.fillStyle = mist;
    c.fillRect(0, 0, w, band * 1.4);
  }

  // Exact vehicle silhouette scaling & classes ported from fsd_ui.luau
  function drawVehicle(c, P, opts) {
    const { lat, projFwd, hw, hl, br, er, isEgo, blk, oncoming, isLead, isBoat, braking, blinkOn } = opts;
    const widM = hw * 2.0;
    const lenM = (hl || 2.4) * 2.0;
    const isMoto = !isBoat && widM < 1.15;
    const isTruck = !isBoat && !isMoto && lenM >= 6.8;
    const isSuv = !isBoat && !isMoto && !isTruck && (lenM >= 5.3 || widM >= 2.2);

    const pr = P.proj(lat, projFwd);
    const s = pr.s * P.vehScale;
    const cx = pr.x;
    const cy = pr.y;

    let cw;
    if (isMoto) cw = clamp(widM * 11.0, 8.0, 12.0) * s;
    else if (isTruck) cw = clamp(hw * 12.2, 24.0, 38.0) * s;
    else if (isSuv) cw = clamp(hw * 11.8, 21.0, 35.0) * s;
    else if (isBoat) cw = clamp(hw * 11.2, 16.0, 30.0) * s;
    else cw = clamp(hw * 11.5, 18.0, 32.0) * s;

    const baseH = isMoto ? 12.0 : isTruck ? 24.0 : isSuv ? 18.5 : isBoat ? 20.0 : 15.0;
    const ch = (isEgo ? baseH + 1.0 : baseH) * s;
    const x0 = cx - cw * 0.5;
    const y0 = cy - ch;
    const rd = Math.max(2.0, (isMoto ? 5.0 : isTruck ? 3.0 : 4.0) * s);
    const th = Math.max(1.5, 2.2 * s);

    c.save();

    if (isBoat) {
      // Sleek tapered hull + wake lines
      drawSegment(c, cx - cw * 0.35, cy + 1.5 * s, cx - cw * 0.72, cy + 9 * s, "rgba(96,165,250,0.40)", Math.max(1.2, 1.8 * s));
      drawSegment(c, cx + cw * 0.35, cy + 1.5 * s, cx + cw * 0.72, cy + 9 * s, "rgba(96,165,250,0.40)", Math.max(1.2, 1.8 * s));
      const shoulderY = y0 + ch * 0.42;
      const bowY = y0 - ch * 0.14;
      c.fillStyle = "rgba(0,0,0,0.36)";
      drawRoundedRect(c, x0 - cw * 0.06, cy - 2.5 * s, cw * 1.12, Math.max(2.5, 4.5 * s), rd);
      c.fill();
      c.fillStyle = br;
      c.beginPath();
      c.moveTo(cx, bowY);
      c.quadraticCurveTo(x0 + cw, shoulderY * 0.8 + bowY * 0.2, x0 + cw, shoulderY);
      c.lineTo(x0 + cw, cy);
      c.lineTo(x0, cy);
      c.lineTo(x0, shoulderY);
      c.quadraticCurveTo(x0, shoulderY * 0.8 + bowY * 0.2, cx, bowY);
      c.closePath();
      c.fill();
      c.strokeStyle = er;
      c.lineWidth = Math.max(1.2, 1.5 * s);
      c.stroke();
      c.fillStyle = "rgba(15,20,30,0.85)";
      drawRoundedRect(c, x0 + cw * 0.22, shoulderY + ch * 0.08, cw * 0.56, ch * 0.24, Math.max(1, 2 * s));
      c.fill();
      c.fillStyle = "rgba(240,69,69,0.92)";
      c.fillRect(cx - cw * 0.16, cy - th - s, cw * 0.32, th);
      c.restore();
      return;
    }

    // Brake-light bloom behind ego
    if (isEgo && braking) {
      c.fillStyle = "rgba(242,46,46,0.36)";
      drawRoundedRect(c, x0 - cw * 0.22, cy - 3 * s, cw * 1.44, Math.max(5, 9 * s), rd + 2);
      c.fill();
    }

    // Ground shadow
    c.fillStyle = "rgba(0,0,0,0.46)";
    drawRoundedRect(c, x0 - cw * 0.08, cy - 3 * s, cw * 1.16, Math.max(2.5, 5 * s), rd);
    c.fill();

    // Subtle side mirrors on ego and non-moto cars
    if (!isMoto) {
      const mw = Math.max(1.8, cw * 0.11);
      const mh = Math.max(1.8, ch * 0.14);
      c.fillStyle = br;
      c.fillRect(x0 - mw * 0.8, y0 + ch * 0.38, mw, mh);
      c.fillRect(x0 + cw - mw * 0.2, y0 + ch * 0.38, mw, mh);
    }

    // Body + outline
    c.fillStyle = br;
    drawRoundedRect(c, x0, y0, cw, ch, rd);
    c.fill();
    c.strokeStyle = er;
    c.lineWidth = Math.max(1.0, 1.25 * s);
    c.stroke();

    if (isMoto) {
      drawCircle(c, cx, y0 + ch * 0.38, Math.max(1.8, cw * 0.34), "rgba(20,25,36,0.92)");
      drawCircle(
        c,
        cx,
        cy - th - 0.9 * s,
        Math.max(1.5, 2.2 * s),
        oncoming ? "rgba(250,245,219,0.98)" : "rgba(240,69,69,0.96)"
      );
    } else {
      if (isTruck) {
        c.fillStyle = "rgba(25,30,40,0.44)";
        drawRoundedRect(c, x0 + cw * 0.10, y0 + ch * 0.08, cw * 0.80, ch * 0.56, Math.max(1, 1.6 * s));
        c.fill();
        drawSegment(c, x0 + cw * 0.10, y0 + ch * 0.64, x0 + cw * 0.90, y0 + ch * 0.64, "rgba(255,255,255,0.28)", Math.max(0.8, s));
        c.fillStyle = "rgba(15,20,30,0.78)";
        drawRoundedRect(c, x0 + cw * 0.14, y0 + ch * 0.68, cw * 0.72, ch * 0.16, Math.max(1, 1.5 * s));
        c.fill();
      } else if (isSuv) {
        c.fillStyle = "rgba(36,43,56,0.55)";
        drawRoundedRect(c, x0 + cw * 0.14, y0 + ch * 0.12, cw * 0.72, ch * 0.26, Math.max(1, 1.8 * s));
        c.fill();
        c.fillStyle = "rgba(15,20,30,0.84)";
        drawRoundedRect(c, x0 + cw * 0.15, y0 + ch * 0.42, cw * 0.70, ch * 0.30, Math.max(1, 2 * s));
        c.fill();
      } else {
        c.fillStyle = "rgba(15,20,30,0.82)";
        drawRoundedRect(c, x0 + cw * 0.16, y0 + ch * 0.18, cw * 0.68, ch * 0.40, Math.max(1, 2 * s));
        c.fill();
      }

      if (oncoming) {
        // Warm-white oncoming headlights + subtle glow cone facing ego
        const coneH = Math.max(4, 7 * s);
        const cg = c.createLinearGradient(0, cy - s, 0, cy + coneH);
        cg.addColorStop(0, "rgba(252,244,214,0.28)");
        cg.addColorStop(1, "rgba(252,244,214,0)");
        c.fillStyle = cg;
        c.fillRect(x0 - cw * 0.08, cy - s, cw * 1.16, coneH);
        c.fillStyle = "rgba(252,244,214,0.98)";
        c.fillRect(x0 + cw * 0.10, cy - th - s, cw * 0.22, th);
        c.fillRect(x0 + cw * 0.68, cy - th - s, cw * 0.22, th);
      } else if (braking) {
        // Full-width bright red brake lightbar
        c.fillStyle = "#ff2929";
        c.fillRect(x0 + cw * 0.06, cy - th - s, cw * 0.88, th * 1.15);
      } else {
        c.fillStyle = "rgba(240,69,69,0.95)";
        c.fillRect(x0 + cw * 0.10, cy - th - s, cw * 0.22, th);
        c.fillRect(x0 + cw * 0.68, cy - th - s, cw * 0.22, th);
        if (isTruck) {
          c.fillStyle = "rgba(245,69,69,0.88)";
          c.fillRect(x0 + cw * 0.08, y0 + 1.5 * s, cw * 0.12, Math.max(1.2, 1.8 * s));
          c.fillRect(x0 + cw * 0.80, y0 + 1.5 * s, cw * 0.12, Math.max(1.2, 1.8 * s));
        }
      }
    }

    // Lead-car chevron marker above roof (matches fsd_ui.luau)
    if (isLead) {
      const byTop = y0 - 4.5 * s;
      drawSegment(c, cx - 5 * s, byTop - 2 * s, cx, byTop + 1.5 * s, er, Math.max(1.2, 1.4 * s));
      drawSegment(c, cx, byTop + 1.5 * s, cx + 5 * s, byTop - 2 * s, er, Math.max(1.2, 1.4 * s));
    }

    // Active blinker amber dot
    if (blk !== 0 && blinkOn) {
      const bx = oncoming ? (blk > 0 ? x0 + cw - 2 : x0 + 2) : (blk > 0 ? x0 + 2 : x0 + cw - 2);
      drawCircle(c, bx, y0 + 3 * s, Math.max(2.0, 2.7 * s), "#f59e0b");
    }

    c.restore();
  }

  function drawPedestrian(c, P, latM, projFwd, inLane) {
    const pr = P.proj(latM, projFwd);
    const s = pr.s * P.vehScale;
    const cx = pr.x;
    const cy = pr.y;
    const rHead = Math.max(1.5, 2.2 * s);
    const tw = Math.max(2.8, 4.8 * s);
    const th = Math.max(4.4, 7.6 * s);
    const col = inLane ? "rgba(250,173,41,0.95)" : "rgba(204,217,235,0.92)";

    c.save();
    c.fillStyle = "rgba(0,0,0,0.42)";
    drawRoundedRect(c, cx - tw * 0.72, cy - 1.5 * s, tw * 1.44, Math.max(1.8, 3 * s), 2);
    c.fill();
    c.fillStyle = col;
    drawRoundedRect(c, cx - tw * 0.5, cy - th, tw, th, Math.max(1.2, 2.2 * s));
    c.fill();
    drawCircle(c, cx, cy - th - rHead * 0.95, rHead, col);
    if (inLane) {
      c.strokeStyle = "rgba(250,173,41,0.62)";
      c.lineWidth = Math.max(1.0, 1.3 * s);
      c.beginPath();
      c.arc(cx, cy - th * 0.55, Math.max(4.2, 6.4 * s), 0, Math.PI * 2);
      c.stroke();
    }
    c.restore();
  }

  function drawAirScene(c, w, h, isHeli, hud, timeSec) {
    c.fillStyle = "#08101c";
    c.fillRect(0, 0, w, h);

    const cx = w * 0.5;
    const cy = h * 0.54;
    const r = Math.min(w, h) * 0.36;
    const alt = hud && Number.isFinite(hud.alt_m) ? Math.max(0, hud.alt_m) : 0;

    c.strokeStyle = "rgba(96,165,250,0.24)";
    c.lineWidth = 1.4;
    c.beginPath();
    c.arc(cx, cy, r, 0, Math.PI * 2);
    c.stroke();
    c.strokeStyle = "rgba(255,255,255,0.08)";
    c.beginPath();
    c.arc(cx, cy, r * 0.56, 0, Math.PI * 2);
    c.stroke();

    if (hud && hud.engaged) {
      const fg = c.createLinearGradient(0, cy - r * 1.15, 0, cy);
      fg.addColorStop(0, "rgba(59,130,246,0)");
      fg.addColorStop(1, "rgba(59,130,246,0.36)");
      c.fillStyle = fg;
      c.beginPath();
      c.moveTo(cx - 10, cy);
      c.lineTo(cx + 10, cy);
      c.lineTo(cx + 3, cy - r * 1.15);
      c.lineTo(cx - 3, cy - r * 1.15);
      c.closePath();
      c.fill();
    }

    const shOff = clamp(alt * 0.08, 4, 20);
    c.fillStyle = "rgba(0,0,0,0.32)";
    c.beginPath();
    c.ellipse(cx + shOff * 0.7, cy + shOff, 12, 6, 0, 0, Math.PI * 2);
    c.fill();

    c.save();
    c.translate(cx, cy);
    if (isHeli) {
      c.fillStyle = "#e2e8f0";
      drawRoundedRect(c, -7, -14, 14, 22, 7);
      c.fill();
      c.fillRect(-2, 7, 4, 16);
      c.fillRect(-7, 20, 14, 2.5);
      const ang = reducedMotion ? 0.6 : timeSec * 14;
      c.strokeStyle = "rgba(226,232,240,0.72)";
      c.lineWidth = 2.2;
      for (const a of [ang, ang + Math.PI * 0.5]) {
        drawSegment(c, Math.cos(a) * -24, Math.sin(a) * -24, Math.cos(a) * 24, Math.sin(a) * 24, "rgba(226,232,240,0.72)", 2.2);
      }
    } else {
      c.fillStyle = "#e2e8f0";
      c.beginPath();
      c.moveTo(0, -24);
      c.lineTo(5, -5);
      c.lineTo(29, 7);
      c.lineTo(27, 11);
      c.lineTo(5, 3.5);
      c.lineTo(3.5, 17);
      c.lineTo(12, 22);
      c.lineTo(11, 25);
      c.lineTo(0, 22);
      c.lineTo(-11, 25);
      c.lineTo(-12, 22);
      c.lineTo(-3.5, 17);
      c.lineTo(-5, 3.5);
      c.lineTo(-27, 11);
      c.lineTo(-29, 7);
      c.lineTo(-5, -5);
      c.closePath();
      c.fill();
      drawCircle(c, -27, 8.5, 2.3, "#ef4444");
      drawCircle(c, 27, 8.5, 2.3, "#22c55e");
    }
    c.restore();
  }

  function renderFrame(nowMs) {
    if (!state.shown) {
      state.rafId = 0;
      return;
    }
    state.rafId = window.requestAnimationFrame(renderFrame);

    const dt = state.lastFrameMs ? Math.min(0.1, Math.max(0.001, (nowMs - state.lastFrameMs) / 1000)) : 1 / 60;
    state.lastFrameMs = nowMs;
    const timeSec = nowMs / 1000;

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
    const inVeh = live && (state.inVeh || Boolean(hud && hud.in_veh));
    const kind = inVeh && hud && Number.isFinite(hud.kind) ? Math.floor(hud.kind) : 1;
    const sid = live && hud && hud.state_id ? hud.state_id : live ? "off" : "waiting";
    const isBoat = inVeh && kind === 3;
    const engaged = Boolean(hud && hud.engaged);

    if (inVeh && (kind === 4 || kind === 5)) {
      drawAirScene(ctx, w, h, kind === 4, hud, timeSec);
      return;
    }

    smoothCurveBins(dt, gps, live, timeSec);
    const P = makeProjector(w, h);
    drawBackground(ctx, w, h, isBoat, sid);

    // Collect & sort radar vehicles
    const aheadCars = [];
    const rearCars = [];
    let leadFwd = null;
    if (live && radar && Array.isArray(radar.cars)) {
      for (let i = 0; i < radar.cars.length; i++) {
        const c = radar.cars[i];
        if (!Array.isArray(c) || c.length < 6) continue;
        const fwd = Number(c[0]) || 0;
        const lat = Number(c[1]) || 0;
        if (fwd >= -4.0 && fwd <= 65.0 && Math.abs(lat) <= 10.5) {
          if (fwd > 0.0) {
            aheadCars.push(c);
            if ((Number(c[4]) || 0) === 1) leadFwd = fwd;
          } else {
            rearCars.push(c);
          }
        }
      }
      aheadCars.sort((a, b) => (Number(b[0]) || 0) - (Number(a[0]) || 0));
      rearCars.sort((a, b) => (Number(b[0]) || 0) - (Number(a[0]) || 0));
    }

    const spdKmh =
      hud && Number.isFinite(hud.spd)
        ? hud.spd
        : radar && Number.isFinite(radar.spd)
          ? radar.spd * 3.6
          : 0;
    const spdMps = spdKmh / 3.6;
    if (!reducedMotion && (spdMps > 0.3 || !live)) {
      state.scrollPhase = (state.scrollPhase + (live ? spdMps : 7.5) * dt * 0.85) % 12.0;
    }

    // Real lane count & ego lateral smoothing (ported from fsd_ui.luau)
    let roadLanes = clamp(state.lanes || 2, 1, 3);
    const prevEl = state.egoLatSmooth;
    state.egoLatSmooth = state.latOk
      ? prevEl + (state.egoLat - prevEl) * clamp(dt * 6.0, 0.05, 0.4)
      : prevEl * 0.92;

    let seenLeftSame = false;
    let seenRightSame = false;
    for (const c of aheadCars.concat(rearCars)) {
      if ((Number(c[3]) || 0) === 1) {
        const clat = Number(c[1]) || 0;
        if (clat >= -5.6 && clat <= -1.9) seenLeftSame = true;
        if (clat >= 1.9 && clat <= 5.6) seenRightSame = true;
      }
    }
    if (seenLeftSame) state.laneLeftAtMs = nowMs;
    if (seenRightSame) state.laneRightAtMs = nowMs;
    const leftCarMem = nowMs - state.laneLeftAtMs < 5000;
    const rightCarMem = nowMs - state.laneRightAtMs < 5000;
    if ((leftCarMem || rightCarMem) && roadLanes < 2) roadLanes = 2;

    let closeOncLeft = false;
    for (const c of aheadCars) {
      if ((Number(c[3]) || 0) === -1) {
        const clat = Number(c[1]) || 0;
        if (clat >= -4.8 && clat <= -1.35) {
          closeOncLeft = true;
          break;
        }
      }
    }
    if (closeOncLeft) state.closeOncAtMs = nowMs;
    const showOncoming = closeOncLeft || nowMs - state.closeOncAtMs < 8000;

    // Resolve same-direction neighboring lanes around ego lane (0.0)
    const extra = Math.max(0, roadLanes - 1);
    let leftSame = 0;
    let rightSame = 0;
    if (leftCarMem && !rightCarMem) {
      leftSame = Math.max(1, extra);
      state.lastLaneSide = "right";
    } else if (rightCarMem && !leftCarMem) {
      rightSame = Math.max(1, extra);
      state.lastLaneSide = "left";
    } else if (leftCarMem && rightCarMem) {
      leftSame = 1;
      rightSame = Math.max(1, extra - 1);
      state.lastLaneSide = "mid";
    } else if (extra === 1) {
      if (state.latOk && state.egoLatSmooth > 0.65) {
        leftSame = 1;
        state.lastLaneSide = "right";
      } else if (state.latOk && state.egoLatSmooth < -0.65) {
        rightSame = 1;
        state.lastLaneSide = "left";
      } else if (state.lastLaneSide === "right") {
        leftSame = 1;
      } else {
        rightSame = 1;
      }
    } else if (extra >= 2) {
      if (state.latOk && state.egoLatSmooth > 2.0) leftSame = 2;
      else if (state.latOk && state.egoLatSmooth < -2.0) rightSame = 2;
      else {
        leftSame = 1;
        rightSame = 1;
      }
    }

    // Safe arc-length cutoff before a U-turn folds back behind ego (never twists/pinches!)
    let roadMaxS = 60.0;
    for (let sChk = 8.0; sChk <= 60.0; sChk += 2.0) {
      const fr = curveFrameAt(sChk);
      if (fr[0] < 0.0 || fr[3] < -0.15) {
        roadMaxS = Math.max(8.0, sChk - 2.0);
        break;
      }
    }

    if (isBoat) {
      let sW = -state.scrollPhase;
      while (sW < roadMaxS) {
        if (sW >= 0) {
          const p0 = P.proj(-10.5, sW + EGO_PROJ_FWD);
          const p1 = P.proj(10.5, sW + EGO_PROJ_FWD);
          drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(61,158,214,0.14)", 1.0 + 0.5 * p0.s);
        }
        sW += 10.0;
      }
    } else {
      // Asphalt road polygon following real smoothed curve normal frame
      const outerL = -(leftSame * 3.6 + 1.8) - (showOncoming ? 3.6 : 0);
      const outerR = rightSame * 3.6 + 1.8;
      const polyL = [];
      const polyR = [];
      for (let sM = 0.0; sM <= roadMaxS; sM += 3.0) {
        const [cf, cl, nf, nl] = curveFrameAt(sM);
        if (cf < -1.0) continue;
        const kl = 1.0 - 0.35 * clamp((Math.abs(nf) - 0.55) / 0.45, 0.0, 1.0);
        const lOff = outerL * kl;
        const rOff = outerR * kl;
        polyL.push(P.proj(cl + nl * lOff, cf + nf * lOff + EGO_PROJ_FWD));
        polyR.push(P.proj(cl + nl * rOff, cf + nf * rOff + EGO_PROJ_FWD));
      }
      if (polyL.length >= 2) {
        const rg = ctx.createLinearGradient(0, P.hy, 0, P.by);
        rg.addColorStop(0, "rgba(22,28,38,0.12)");
        rg.addColorStop(0.28, "rgba(26,32,44,0.58)");
        rg.addColorStop(1, "rgba(22,28,39,0.88)");
        ctx.fillStyle = rg;
        ctx.beginPath();
        ctx.moveTo(polyL[0].x, polyL[0].y);
        for (let i = 1; i < polyL.length; i++) ctx.lineTo(polyL[i].x, polyL[i].y);
        for (let i = polyR.length - 1; i >= 0; i--) ctx.lineTo(polyR[i].x, polyR[i].y);
        ctx.closePath();
        ctx.fill();
      }

      // Lane markings around ego lane (0.0)
      const laneDefs = [];
      const yellowLat = -(leftSame * 3.6 + 1.8);
      if (showOncoming) {
        laneDefs.push({ lat: yellowLat - 3.6, kind: "edge" });
        laneDefs.push({ lat: yellowLat, kind: "amber_dash" });
      } else {
        laneDefs.push({ lat: yellowLat, kind: "amber_solid" });
      }
      for (let i = leftSame; i >= 1; i--) laneDefs.push({ lat: -i * 3.6 + 1.8, kind: "dash" });
      for (let i = 1; i <= rightSame; i++) laneDefs.push({ lat: i * 3.6 - 1.8, kind: "dash" });
      laneDefs.push({ lat: rightSame * 3.6 + 1.8, kind: "edge" });

      for (const ld of laneDefs) {
        if (ld.kind === "edge" || ld.kind === "amber_solid") {
          const col = ld.kind === "amber_solid" ? "rgba(245,158,11,0.56)" : "rgba(255,255,255,0.28)";
          let prev = null;
          for (let sM = 0.0; sM <= roadMaxS; sM += 3.0) {
            const [cf, cl, nf, nl] = curveFrameAt(sM);
            if (cf >= -1.0) {
              const kl = 1.0 - 0.35 * clamp((Math.abs(nf) - 0.55) / 0.45, 0.0, 1.0);
              const pt = P.proj(cl + nl * (ld.lat * kl), cf + nf * (ld.lat * kl) + EGO_PROJ_FWD);
              if (prev) drawSegment(ctx, prev.x, prev.y, pt.x, pt.y, col, 1.0 + 0.7 * pt.s);
              prev = pt;
            } else {
              prev = null;
            }
          }
        } else {
          const col = ld.kind === "amber_dash" ? "rgba(245,158,11,0.44)" : "rgba(255,255,255,0.26)";
          let sD = -state.scrollPhase;
          while (sD < roadMaxS) {
            const d0 = Math.max(0.0, sD);
            const d1 = Math.min(roadMaxS, sD + 5.2);
            if (d1 > d0) {
              const [cf0, cl0, nf0, nl0] = curveFrameAt(d0);
              const [cf1, cl1, nf1, nl1] = curveFrameAt(d1);
              if (cf0 >= -1.0 && cf1 >= -1.0) {
                const k0 = 1.0 - 0.35 * clamp((Math.abs(nf0) - 0.55) / 0.45, 0.0, 1.0);
                const k1 = 1.0 - 0.35 * clamp((Math.abs(nf1) - 0.55) / 0.45, 0.0, 1.0);
                const p0 = P.proj(cl0 + nl0 * (ld.lat * k0), cf0 + nf0 * (ld.lat * k0) + EGO_PROJ_FWD);
                const p1 = P.proj(cl1 + nl1 * (ld.lat * k1), cf1 + nf1 * (ld.lat * k1) + EGO_PROJ_FWD);
                drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, col, 1.0 + 0.6 * p0.s);
              }
            }
            sD += 12.0;
          }
        }
      }

      if (sid === "light" && roadMaxS >= 13.5) {
        const [cf, cl, nf, nl] = curveFrameAt(13.5);
        const p0 = P.proj(cl - nl * 1.75, cf - nf * 1.75 + EGO_PROJ_FWD);
        const p1 = P.proj(cl + nl * 1.75, cf + nf * 1.75 + EGO_PROJ_FWD);
        drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(240,69,69,0.92)", 2.8);
      }
    }

    // Glowing FSD path ribbon (exact layered glow from fsd_ui.luau)
    if (engaged || !live) {
      const maxS = Math.min(roadMaxS, sid === "light" ? 14.5 : sid === "parking" ? 26.0 : 60.0);
      const rgb = engaged ? stateRgb(sid) : [96, 165, 250];
      const ribAlphaScale = engaged ? 1.0 : 0.34;
      let prev = null;
      for (let sM = 0.0; sM <= maxS; sM += 2.5) {
        let shift = 0.0;
        if (sid === "parking") {
          const k = clamp((sM - 4.0) / 18.0, 0.0, 1.0);
          shift = 1.9 * k * k * (3.0 - 2.0 * k);
        }
        const [cf, cl, nf, nl] = isBoat ? [sM, 0.0, 0.0, 1.0] : curveFrameAt(sM);
        if (cf >= -1.0) {
          const hw = 0.88 * (1.0 - sM / 120.0);
          const lOff = shift - hw;
          const rOff = shift + hw;
          const pL = P.proj(cl + nl * lOff, cf + nf * lOff + EGO_PROJ_FWD);
          const pR = P.proj(cl + nl * rOff, cf + nf * rOff + EGO_PROJ_FWD);
          if (prev) {
            const pmx = (prev.l.x + prev.r.x) * 0.5;
            const pmy = (prev.l.y + prev.r.y) * 0.5;
            const mx = (pL.x + pR.x) * 0.5;
            const my = (pL.y + pR.y) * 0.5;
            const cwRib = Math.max(3.0, Math.hypot(pR.x - pL.x, pR.y - pL.y));
            drawSegment(ctx, pmx, pmy, mx, my, rgba(rgb, 0.12 * ribAlphaScale), cwRib * 1.14);
            drawSegment(ctx, pmx, pmy, mx, my, rgba(rgb, 0.24 * ribAlphaScale), cwRib * 0.62);
            drawSegment(ctx, pmx, pmy, mx, my, rgba(rgb, 0.58 * ribAlphaScale), Math.max(1.2, 2.2 * pL.s));
            drawSegment(ctx, prev.l.x, prev.l.y, pL.x, pL.y, rgba(rgb, 0.88 * ribAlphaScale), Math.max(1.0, 1.4 * pL.s));
            drawSegment(ctx, prev.r.x, prev.r.y, pR.x, pR.y, rgba(rgb, 0.88 * ribAlphaScale), Math.max(1.0, 1.4 * pL.s));
          }
          prev = { l: pL, r: pR };
        } else {
          prev = null;
        }
      }

      // Pulsing amber overtake directional arrow
      if (sid === "overtake" && hud) {
        const ovSign = (Number(hud.overtake_dir) || 0) >= 0 ? -1.0 : 1.0;
        const pulse = reducedMotion ? 1.0 : 0.72 + 0.28 * Math.sin(nowMs * 0.008);
        const p0 = P.proj(ovSign * 0.15, 2.8 + EGO_PROJ_FWD);
        const p1 = P.proj(ovSign * 1.45, 7.6 + EGO_PROJ_FWD);
        drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(250,184,41," + (0.28 * pulse).toFixed(2) + ")", Math.max(5, 8.5 * p0.s));
        drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(255,204,61," + (0.96 * pulse).toFixed(2) + ")", Math.max(2.2, 3.4 * p0.s));
        const vx = p1.x - p0.x;
        const vy = p1.y - p0.y;
        const vlen = Math.hypot(vx, vy);
        if (vlen > 2) {
          const ux = vx / vlen;
          const uy = vy / vlen;
          const px = -uy;
          const py = ux;
          const hLen = Math.max(7, 11.5 * p1.s);
          const hW = Math.max(5, 8 * p1.s);
          drawSegment(ctx, p1.x, p1.y, p1.x - ux * hLen + px * hW, p1.y - uy * hLen + py * hW, "rgba(255,204,61," + (0.96 * pulse).toFixed(2) + ")", Math.max(2.2, 3.2 * p1.s));
          drawSegment(ctx, p1.x, p1.y, p1.x - ux * hLen - px * hW, p1.y - uy * hLen - py * hW, "rgba(255,204,61," + (0.96 * pulse).toFixed(2) + ")", Math.max(2.2, 3.2 * p1.s));
        }
      }

      if (sid === "parking") {
        const [cf, cl, nf, nl] = curveFrameAt(24.0);
        const p0 = P.proj(cl + nl * 0.6, cf + nf * 0.6 + EGO_PROJ_FWD);
        const p1 = P.proj(cl + nl * 3.2, cf + nf * 3.2 + EGO_PROJ_FWD);
        const bw = Math.max(10, Math.abs(p1.x - p0.x) + 8);
        const bh = Math.max(10, Math.abs(p1.y - p0.y) + 12);
        ctx.strokeStyle = "rgba(34,197,94,0.82)";
        ctx.fillStyle = "rgba(34,197,94,0.14)";
        ctx.lineWidth = 1.6;
        drawRoundedRect(ctx, (p0.x + p1.x) * 0.5 - bw * 0.5, (p0.y + p1.y) * 0.5 - bh * 0.5, bw, bh, 4);
        ctx.fill();
        ctx.stroke();
      }
    }

    // Smooth ego brake detection
    const decel = (state.prevSpdKmh - spdKmh) / Math.max(dt, 0.05);
    state.prevSpdKmh = spdKmh;
    const wantBrake = live && inVeh && (sid === "light" || decel > 6.5 || (engaged && spdKmh < 2.5));
    state.brakingSmoothed += ((wantBrake ? 1 : 0) - state.brakingSmoothed) * Math.min(1, dt * 8);
    const blinkOn = Math.floor(nowMs / 240) % 2 === 0;

    // On-foot pedestrians (sorted back-to-front, skipped on water)
    if (!isBoat && live && radar && Array.isArray(radar.peds)) {
      const peds = [];
      for (const p of radar.peds) {
        if (!Array.isArray(p) || p.length < 2) continue;
        const pf = Number(p[0]) || 0;
        const pl = Number(p[1]) || 0;
        if (pf >= -3.0 && pf <= 42.0 && Math.abs(pl) <= 11.5) peds.push({ fwd: pf, lat: pl });
      }
      peds.sort((a, b) => b.fwd - a.fwd);
      for (const p of peds) {
        const inLane = p.fwd > 0 && p.fwd < 24 && Math.abs(p.lat) < 2.1;
        drawPedestrian(ctx, P, p.lat, clamp(p.fwd + EGO_PROJ_FWD, 0.9, 52.0), inLane);
      }
    }

    const egoHw = radar && Number.isFinite(radar.mw) && radar.mw > 0.5 ? Math.max(0.42, radar.mw * 0.5) : 1.05;
    const egoHl = radar && Number.isFinite(radar.ml) && radar.ml > 1.0 ? Math.max(1.0, radar.ml * 0.5) : 2.4;

    const drawNpc = (c) => {
      const fwd = Number(c[0]) || 0;
      const lat = Number(c[1]) || 0;
      const hw = clamp(Number(c[2]) || 1.0, 0.35, 3.2);
      const dir = Number(c[3]) || 0;
      const lead = (Number(c[4]) || 0) === 1;
      const blk = Number(c[5]) || 0;
      const hl = clamp(c.length >= 7 ? Number(c[6]) || 2.4 : 2.4, 0.8, 12.0);
      // Keep ahead/lead cars visually clear of ego's front bumper even at bumper-to-bumper stops
      const minAhead = lead || (fwd > 0 && Math.abs(lat) < egoHw + hw + 0.5)
        ? EGO_PROJ_FWD + egoHl + hl + 1.2
        : 1.4;
      const drawFwd = clamp(Math.max(fwd + EGO_PROJ_FWD, fwd > 0 ? minAhead : 1.4), 1.4, 62.0);
      if (dir === -1) {
        drawVehicle(ctx, P, { lat, projFwd: drawFwd, hw, hl, br: "#ad4747", er: "#ef4444", isEgo: false, blk, oncoming: true, isLead: false, isBoat, braking: false, blinkOn });
      } else if (lead) {
        const er = sid === "light" || sid === "overtake" ? "#f59e0b" : "#60a5fa";
        const otherSlow = radar && Number.isFinite(radar.as) && radar.as >= 0 && radar.as < Math.max(2, spdMps * 0.72);
        drawVehicle(ctx, P, { lat, projFwd: drawFwd, hw, hl, br: "#78879e", er, isEgo: false, blk, oncoming: false, isLead: true, isBoat, braking: otherSlow, blinkOn });
      } else {
        drawVehicle(ctx, P, { lat, projFwd: drawFwd, hw, hl, br: "#647085", er: "rgba(255,255,255,0.92)", isEgo: false, blk, oncoming: false, isLead: false, isBoat, braking: false, blinkOn });
      }
    };

    for (const c of aheadCars) drawNpc(c);

    // Lead-car following gap bar between ego bumper and lead bumper (matches fsd_ui.luau)
    const gapVal = radar && Number.isFinite(radar.ag) && radar.ag < 900 ? radar.ag : hud && Number.isFinite(hud.gap) ? hud.gap : 999;
    if (leadFwd !== null && gapVal < 900) {
      const midF = clamp(leadFwd * 0.5 + EGO_PROJ_FWD, EGO_PROJ_FWD + 2.4, 58.0);
      const col = gapVal < 8 ? "rgba(240,69,69,0.78)" : gapVal < 18 ? "rgba(245,158,11,0.78)" : "rgba(96,165,250,0.74)";
      const p0 = P.proj(-1.1, midF);
      const p1 = P.proj(1.1, midF);
      drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, col, 2.0);
    }

    // Blind-spot flank bars beside ego
    if (live && radar) {
      if ((Number(radar.lsb) || 0) >= 0.5) {
        const p0 = P.proj(-1.75, 3.5);
        const p1 = P.proj(-1.75, 10.5);
        drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(245,158,11,0.88)", 2.8);
      }
      if ((Number(radar.rsb) || 0) >= 0.5) {
        const p0 = P.proj(1.75, 3.5);
        const p1 = P.proj(1.75, 10.5);
        drawSegment(ctx, p0.x, p0.y, p1.x, p1.y, "rgba(245,158,11,0.88)", 2.8);
      }
    }

    // Ego vehicle (sleek real scale matching fsd_ui.luau)
    drawVehicle(ctx, P, {
      lat: 0.0,
      projFwd: EGO_PROJ_FWD,
      hw: egoHw,
      hl: egoHl,
      br: "#e6edf5",
      er: engaged ? "#60a5fa" : "#94a3b8",
      isEgo: true,
      blk: hud ? Number(hud.blinker) || 0 : 0,
      oncoming: false,
      isLead: false,
      isBoat,
      braking: state.brakingSmoothed > 0.35,
      blinkOn,
    });

    for (const c of rearCars) drawNpc(c);
  }

  function startLoop() {
    if (!state.rafId && state.shown) {
      state.lastFrameMs = 0;
      state.rafId = window.requestAnimationFrame(renderFrame);
    }
  }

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
    if (data.radar !== undefined) state.radar = data.radar && typeof data.radar === "object" ? data.radar : null;
    if (data.gps !== undefined) state.gps = data.gps && typeof data.gps === "object" ? data.gps : null;

    if (state.hud && (state.hud.cfg_lang === "es" || state.hud.cfg_lang === "en")) {
      state.lang = state.hud.cfg_lang;
    }
    updateDom();
  }

  // ---- Collapsible Settings Drawer (D-pad / touch / Escape / Backspace friendly) ----
  function setDrawerOpen(open) {
    dom.settingsDrawer.classList.toggle("hidden", !open);
    dom.drawerBackdrop.classList.toggle("hidden", !open);
    dom.btnSettings.setAttribute("aria-expanded", open ? "true" : "false");
    if (open) {
      dom.togOvertake.focus();
    }
  }

  dom.btnSettings.addEventListener("click", () => {
    const isOpen = dom.btnSettings.getAttribute("aria-expanded") === "true";
    setDrawerOpen(!isOpen);
  });

  dom.btnDrawerClose.addEventListener("click", () => {
    setDrawerOpen(false);
    dom.btnSettings.focus();
  });

  dom.drawerBackdrop.addEventListener("click", () => {
    setDrawerOpen(false);
    dom.btnSettings.focus();
  });

  window.addEventListener("keydown", (ev) => {
    if ((ev.key === "Escape" || ev.key === "Backspace") && dom.btnSettings.getAttribute("aria-expanded") === "true") {
      ev.preventDefault();
      setDrawerOpen(false);
      dom.btnSettings.focus();
    }
  });

  // ---- Controls (Touch + D-Pad Enter/Space) ----
  dom.btnToggle.addEventListener("click", () => {
    if (!isLive() || !state.inVeh) return;
    send({ cmd: "toggle" });
  });

  dom.modePills.forEach((btn) => {
    btn.addEventListener("click", () => {
      if (!isLive() || !state.inVeh) return;
      send({ cmd: "mode", mode: clamp(Math.floor(Number(btn.dataset.mode) || 2), 1, 4) });
    });
  });

  function bindToggle(btn, key) {
    btn.addEventListener("click", () => {
      if (!isLive()) return;
      const next = btn.getAttribute("aria-pressed") !== "true";
      btn.setAttribute("aria-pressed", next ? "true" : "false");
      send({ cmd: key, val: next });
    });
  }
  bindToggle(dom.togOvertake, "overtake");
  bindToggle(dom.togAntidrift, "antidrift");
  bindToggle(dom.togBlinkers, "blinkers");

  dom.btnHeliAlt.addEventListener("click", () => {
    if (!isLive() || !state.inVeh) return;
    const cur = state.hud && Number.isFinite(state.hud.cfg_heli_alt) ? Math.round(state.hud.cfg_heli_alt) : 80;
    let next = HELI_ALTS[0];
    for (let i = 0; i < HELI_ALTS.length; i++) {
      if (HELI_ALTS[i] > cur + 5) {
        next = HELI_ALTS[i];
        break;
      }
    }
    send({ cmd: "heli_alt", val: next });
  });

  if (carApi && typeof carApi.on === "function") {
    carApi.on("told", handleModData);
    carApi.on("mod", (here) => {
      state.modHere = Boolean(here);
      if (state.modHere) send({ cmd: "sync" });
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
      carApi.ready.then(() => { send({ cmd: "sync" }); updateDom(); }).catch(() => {});
    }
  }

  window.addEventListener("resize", resizeCanvas);

  updateDom();
  resizeCanvas();
  startLoop();
})();
