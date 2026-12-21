import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';

const DEG2RAD = Math.PI / 180;
const RAD2DEG = 180 / Math.PI;
const WORLD_UP = new THREE.Vector3(0, 1, 0);

/** Quantize a position or distance (meters) to a 0.1 mm integer grid. */
export function gridPos(v) {
  return Math.round(v * 1e4) || 0;
}

/** Quantize an angle (degrees) to a 0.001 degree integer grid. */
export function gridAngle(v) {
  return Math.round(v * 1e3) || 0;
}

/** Quantize a score or normalized projection coordinate to a 1e-6 integer grid. */
export function gridScore(v) {
  return Math.round(v * 1e6) || 0;
}

const LOW_POSES = new Set([
  'pose.lie_floor_unconscious',
  'pose.lie_floor_facedown',
  'pose.lie_floor_pinned',
  'pose.dragged_unconscious',
  'pose.kneel_one_knee',
  'pose.kneel_both_knees',
  'pose.kneel_check_wounded',
  'pose.crouch_hide',
  'pose.crouch_ready',
  'pose.pet_animal_crouch',
]);

const SIT_LOW_POSES = new Set([
  'pose.sit_floor_back_wall',
]);

const V0_SHOTS = new Set([
  'extreme wide',
  'wide',
  'medium',
  'medium close-up',
  'close-up',
  'extreme close-up',
  'over the shoulder',
  'POV',
]);

const LENS_BY_SHOT = {
  'extreme wide': 24,
  wide: 28,
  medium: 35,
  'medium close-up': 50,
  'close-up': 50,
  'extreme close-up': 85,
  'over the shoulder': 50,
  POV: 35,
  insert: 50,
};

export function findSpot(setSpec, spotId) {
  if (!setSpec?.spots) return null;
  if (Array.isArray(setSpec.spots)) {
    return setSpec.spots.find((s) => s.id === spotId) || null;
  }
  return setSpec.spots[spotId] || null;
}

function getSpotsList(setSpec) {
  if (!setSpec?.spots) return [];
  return Array.isArray(setSpec.spots) ? setSpec.spots : Object.values(setSpec.spots);
}

function getSpotsMap(setSpec) {
  const m = new Map();
  for (const sp of getSpotsList(setSpec)) {
    if (sp && sp.id) m.set(sp.id, sp);
  }
  return m;
}

function spotWorldTuple(atObj, setSpec) {
  if (!atObj || typeof atObj !== 'object') return [0, 0, 0];
  if (Array.isArray(atObj.position) && atObj.position.length === 3) {
    return [Number(atObj.position[0]), Number(atObj.position[1]), Number(atObj.position[2])];
  }
  const sp = findSpot(setSpec, atObj.spot);
  if (!sp) return [0, 0, 0];
  let [px, py, pz] = (sp.position || [0, 0, 0]).map(Number);
  const yaw = Number(sp.yaw || 0);
  if (Array.isArray(atObj.offset) && atObj.offset.length === 3) {
    const rad = yaw * DEG2RAD;
    const [ox, oy, oz] = atObj.offset.map(Number);
    px += ox * Math.cos(rad) + oz * Math.sin(rad);
    py += -ox * Math.sin(rad) + oz * Math.cos(rad);
    // Keep py = py + oy, pz = pz + (-ox*sin + oz*cos).
  }
  return [px, py, pz];
}

function spotWorldTupleAccurate(atObj, setSpec) {
  if (!atObj || typeof atObj !== 'object') return [0, 0, 0];
  if (Array.isArray(atObj.position) && atObj.position.length === 3) {
    return [Number(atObj.position[0]), Number(atObj.position[1]), Number(atObj.position[2])];
  }
  const sp = findSpot(setSpec, atObj.spot);
  if (!sp) return [0, 0, 0];
  let [px, py, pz] = (sp.position || [0, 0, 0]).map(Number);
  const yaw = Number(sp.yaw || 0);
  if (Array.isArray(atObj.offset) && atObj.offset.length === 3) {
    const rad = yaw * DEG2RAD;
    const [ox, oy, oz] = atObj.offset.map(Number);
    const wx = ox * Math.cos(rad) + oz * Math.sin(rad);
    const wz = -ox * Math.sin(rad) + oz * Math.cos(rad);
    px += wx;
    py += oy;
    pz += wz;
  }
  return [px, py, pz];
}

function distXZ(a, b) {
  return Math.hypot(a[0] - b[0], a[2] - b[2]);
}

function heightForCast(member) {
  const pose = member?.pose || '';
  if (LOW_POSES.has(pose) || SIT_LOW_POSES.has(pose)) {
    return 'low';
  }
  return 'eye';
}

function isThroughMember(member, spotsMap) {
  const facing = member?.facing || {};
  const at = member?.at || {};
  const atSpot = spotsMap.get(at.spot || '');
  const toward = facing.toward || '';
  if (toward === 'camera') return false;
  const twSpot = typeof toward === 'string' && toward.startsWith('spot:')
    ? spotsMap.get(toward.slice(5))
    : null;
  const atOpening = Boolean(atSpot && (atSpot.kind === 'window' || atSpot.kind === 'door') && at.side !== 'outside');
  const twOpening = Boolean(twSpot && (twSpot.kind === 'window' || twSpot.kind === 'door'));

  if (facing.through === true) {
    return atOpening || twOpening;
  }
  if (atOpening && twOpening && atSpot.id === twSpot.id) {
    return true;
  }
  return false;
}

/**
 * Port of `camera_resolver.py:_normalize_facing_and_at`.
 */
export function normalizeFacingAndAt(scene, setSpec) {
  if (!scene || typeof scene !== 'object') return;
  const spotsMap = getSpotsMap(setSpec);
  const propsList = Array.isArray(scene.props) ? scene.props : [];
  const castList = Array.isArray(scene.cast) ? scene.cast : [];

  const propSpotMap = new Map();
  for (const p of propsList) {
    if (p && typeof p === 'object' && typeof p.id === 'string') {
      const at = (p.at && typeof p.at === 'object') ? p.at : {};
      if (typeof at.spot === 'string' && spotsMap.has(at.spot)) {
        propSpotMap.set(p.id, `spot:${at.spot}`);
      }
      const sp = spotsMap.get(at.spot || '');
      if (typeof at.side === 'string' && !(sp?.sides && sp.sides.length)) {
        delete at.side;
      }
    }
  }

  const propHolderMap = new Map();
  for (const m of castList) {
    if (!m || typeof m !== 'object') continue;
    const at = (m.at && typeof m.at === 'object') ? m.at : {};
    const sp = spotsMap.get(at.spot || '');
    if (typeof at.side === 'string' && !(sp?.sides && sp.sides.length)) {
      delete at.side;
    }
    const hold = m.hold || {};
    if (hold && typeof hold === 'object' && typeof m.id === 'string') {
      for (const pid of Object.values(hold)) {
        if (typeof pid === 'string') {
          propHolderMap.set(pid, m.id);
        }
      }
    }
  }

  const castIds = new Set(castList.filter((m) => m && m.id).map((m) => m.id));
  for (const m of castList) {
    if (!m || typeof m !== 'object') continue;
    const facing = m.facing;
    if (!facing || typeof facing !== 'object') continue;
    const tw = facing.toward;
    if (typeof tw === 'string' && tw.startsWith('prop:')) {
      const pid = tw.slice(5);
      if (propSpotMap.has(pid)) {
        facing.toward = propSpotMap.get(pid);
      } else if (propHolderMap.has(pid) && propHolderMap.get(pid) !== m.id) {
        facing.toward = propHolderMap.get(pid);
      } else if (spotsMap.size > 0) {
        facing.toward = 'camera';
      }
    } else if (typeof tw === 'string' && spotsMap.has(tw) && !castIds.has(tw)) {
      facing.toward = `spot:${tw}`;
    }

    if ('through' in facing) {
      if (!facing.through) {
        delete facing.through;
      } else {
        const twAfter = facing.toward || '';
        const atSp = spotsMap.get(m.at?.spot || '') || {};
        const isAtOpening = atSp.kind === 'window' || atSp.kind === 'door';
        const isTwOpening =
          typeof twAfter === 'string' &&
          twAfter.startsWith('spot:') &&
          ['window', 'door', 'yard'].includes(spotsMap.get(twAfter.slice(5))?.kind);
        if (twAfter === 'camera' || !(isAtOpening || isTwOpening)) {
          delete facing.through;
        }
      }
    }
  }
}

function round2(n) {
  return Math.round(n * 100) / 100;
}

function computeEmptyCastPosition(targetSpotId, setSpec, shotType) {
  const spotsMap = getSpotsMap(setSpec);
  const spotsList = getSpotsList(setSpec);
  const sp = spotsMap.get(targetSpotId) || spotsList[0] || {};
  const spId = sp.id || targetSpotId;
  const [tx, ty, tz] = (sp.position || [0, 0, 0]).map(Number);
  const yawRad = Number(sp.yaw || 0) * DEG2RAD;

  if (shotType === 'POV' && spotsMap.has('house_window')) {
    const win = spotsMap.get('house_window').position;
    const pos = [round2(Number(win[0])), 1.45, round2(Number(win[2]) - 0.35)];
    return { pos, v0Shot: 'POV', lens: 100 };
  }

  const tight = shotType === 'insert' || shotType === 'close-up' || shotType === 'extreme close-up';
  const dist = tight ? 1.25 : 2.2;
  const height = tight ? 0.75 : 1.4;

  const centerSp = spotsMap.get('room_center') || spotsMap.get('yard_center');
  let vx;
  let vz;
  if (centerSp && centerSp.id !== spId) {
    const cx = Number(centerSp.position[0]);
    const cz = Number(centerSp.position[2]);
    const dx = cx - tx;
    const dz = cz - tz;
    const norm = Math.hypot(dx, dz);
    if (gridPos(norm) > gridPos(0.2)) {
      vx = dx / norm;
      vz = dz / norm;
    } else {
      vx = -Math.sin(yawRad);
      vz = -Math.cos(yawRad);
    }
  } else {
    vx = -Math.sin(yawRad);
    vz = -Math.cos(yawRad);
    if (gridScore(Math.abs(vx)) < gridScore(1e-4) && gridScore(Math.abs(vz)) < gridScore(1e-4)) {
      vx = 0;
      vz = 1;
    }
  }

  const pos = [round2(tx + vx * dist), round2(ty + height), round2(tz + vz * dist)];
  const v0Shot = shotType === 'insert' ? 'close-up' : (V0_SHOTS.has(shotType) ? shotType : 'wide');
  const lens = LENS_BY_SHOT[shotType] ?? 28;
  return { pos, v0Shot, lens };
}

/**
 * Port of `camera_resolver.py:resolve_camera_spec`.
 */
export function sceneCameraSpec(scene, sets) {
  const camera = scene.camera;
  if (camera && (camera.from || camera.look_at !== undefined)) return camera;
  const spec = resolveCameraSpec(scene, sets, camera?.shot || scene.shot_type, scene.focus);
  if (typeof camera?.lens_mm === 'number') spec.lens_mm = camera.lens_mm;
  for (const flag of ['pinned', 'geometry_clearance', 'frame_action', 'readable_cast']) {
    if (camera?.[flag]) spec[flag] = true;
  }
  return spec;
}

export function resolveCameraSpec(scene, setsListOrCatalog, shotType = null, focus = null) {
  const safeScene = scene && typeof scene === 'object' ? scene : {};
  const setId = (safeScene.set && typeof safeScene.set === 'object' && typeof safeScene.set.id === 'string')
    ? safeScene.set.id
    : '';
  const setsList = Array.isArray(setsListOrCatalog)
    ? setsListOrCatalog
    : (setsListOrCatalog?.sets || []);
  const setSpec = setsList.find((s) => s.id === setId) || { id: setId, spots: [], interior: true };
  const spotsMap = getSpotsMap(setSpec);
  const spotsList = getSpotsList(setSpec);

  const rawCast = Array.isArray(safeScene.cast) ? safeScene.cast : [];
  const rawProps = Array.isArray(safeScene.props) ? safeScene.props : [];
  const cast = rawCast.filter((m) => m && typeof m === 'object' && typeof m.id === 'string' && m.id);
  const castById = new Map(cast.map((m) => [m.id, m]));
  const props = rawProps.filter((p) => p && typeof p === 'object');

  let rawShot = String(shotType || safeScene.shot_type || '').trim();
  if (!V0_SHOTS.has(rawShot) && rawShot !== 'insert') {
    rawShot = (!cast.length || cast.length >= 3) ? 'wide' : 'medium';
  }

  const focusStr = focus !== null && focus !== undefined ? focus : scene?.focus;
  let subject = cast.length ? cast[0] : null;
  let focusPart = 'head';
  let focusSpot = null;

  if (typeof focusStr === 'string' && focusStr) {
    if (focusStr.startsWith('spot:') && spotsMap.has(focusStr.slice(5))) {
      focusSpot = focusStr.slice(5);
    } else if (focusStr.startsWith('prop:')) {
      const pid = focusStr.slice(5);
      let foundHolder = false;
      for (const m of cast) {
        const hold = m.hold || {};
        if (hold && typeof hold === 'object' && Object.values(hold).includes(pid)) {
          subject = m;
          focusPart = 'hands';
          foundHolder = true;
          break;
        }
      }
      if (!foundHolder) {
        for (const p of props) {
          if (p.id === pid && typeof p.at?.spot === 'string') {
            focusSpot = p.at.spot;
            break;
          }
        }
      }
    } else if (focusStr.includes('.')) {
      const idx = focusStr.indexOf('.');
      const cid = focusStr.slice(0, idx);
      const part = focusStr.slice(idx + 1);
      if (castById.has(cid)) {
        subject = castById.get(cid);
        focusPart = part === 'hands' ? 'hands' : 'head';
      }
    } else if (castById.has(focusStr)) {
      subject = castById.get(focusStr);
    } else if (spotsMap.has(focusStr)) {
      focusSpot = focusStr;
    }
  }

  // 1. Empty-cast shots.
  if (!cast.length) {
    if (!focusSpot) {
      for (const p of props) {
        const spName = p.at?.spot;
        if (typeof spName === 'string' && spotsMap.has(spName)) {
          focusSpot = spName;
          break;
        }
      }
    }
    if (!focusSpot && spotsList.length) {
      focusSpot = spotsList[0].id;
    }
    const { pos, v0Shot, lens } = computeEmptyCastPosition(focusSpot || 'room_center', setSpec, rawShot);
    return {
      shot: v0Shot,
      from: { position: pos },
      look_at: focusSpot ? `spot:${focusSpot}` : [0.0, 0.5, 0.0],
      lens_mm: lens,
    };
  }

  const subId = subject.id;
  const isCar = setId === 'set.car_interior';

  // 2. Through-opening framing.
  let throughMember = isThroughMember(subject, spotsMap) ? subject : null;
  if (!throughMember) {
    for (const m of cast) {
      if (isThroughMember(m, spotsMap)) {
        throughMember = m;
        break;
      }
    }
  }
  if (throughMember && ['extreme wide', 'wide', 'medium', 'over the shoulder', 'POV'].includes(rawShot)) {
    const tmId = throughMember.id;
    const tw = throughMember.facing?.toward || '';
    const atSp = throughMember.at?.spot;
    let lookAt;
    if (typeof tw === 'string' && castById.has(tw) && tw !== tmId) {
      lookAt = `${tw}.head`;
    } else if (typeof tw === 'string' && tw.startsWith('spot:') && tw.slice(5) !== atSp) {
      lookAt = tw;
    } else {
      lookAt = `${tmId}.head`;
    }
    const v0Shot = ['wide', 'extreme wide', 'POV'].includes(rawShot) ? 'wide' : rawShot;
    return {
      shot: v0Shot,
      from: { behind: tmId, distance: v0Shot === 'wide' ? 2.6 : 2.0, height: 'eye' },
      look_at: lookAt,
      lens_mm: v0Shot === 'wide' ? 28 : 35,
    };
  }

  // 3. Over-the-shoulder framing.
  if (rawShot === 'over the shoulder') {
    let looker = null;
    let targetLookAt = null;
    let targetMember = null;

    const candidates = [subject, ...cast.filter((m) => m.id !== subId)];
    for (const m of candidates) {
      const tw = m.facing?.toward || '';
      const mSpot = m.at?.spot;
      if (typeof tw === 'string' && castById.has(tw) && tw !== m.id) {
        looker = m;
        targetMember = castById.get(tw);
        targetLookAt = `${tw}.head`;
        break;
      }
      if (typeof tw === 'string' && tw.startsWith('spot:') && spotsMap.has(tw.slice(5)) && tw.slice(5) !== mSpot) {
        looker = m;
        targetLookAt = tw;
        break;
      }
    }

    if (looker && targetMember && subject.id !== targetMember.id) {
      for (const m of cast) {
        if (m.facing?.toward === subId && m.id !== subId) {
          looker = m;
          targetMember = subject;
          targetLookAt = `${subId}.head`;
          break;
        }
      }
    }

    if (!looker && cast.length >= 2) {
      const other = subId === cast[0].id ? cast[1] : cast[0];
      looker = subject;
      targetMember = other;
      targetLookAt = `${other.id}.head`;
    }

    if (looker && targetLookAt) {
      const ht = targetMember ? heightForCast(targetMember) : 'eye';
      const dist = isCar ? 1.2 : 1.8;
      return {
        shot: 'over the shoulder',
        from: { behind: looker.id, distance: dist, height: ht },
        look_at: targetLookAt,
        lens_mm: 50,
      };
    }
    rawShot = 'medium';
  }

  // 4. POV when cast is present.
  if (rawShot === 'POV') {
    const tw = subject.facing?.toward || '';
    const subSpot = subject.at?.spot;
    let lookAt = null;
    if (typeof tw === 'string' && castById.has(tw) && tw !== subId) {
      lookAt = `${tw}.head`;
    } else if (typeof tw === 'string' && tw.startsWith('spot:') && spotsMap.has(tw.slice(5)) && tw.slice(5) !== subSpot) {
      lookAt = tw;
    } else if (focusSpot && focusSpot !== subSpot) {
      lookAt = `spot:${focusSpot}`;
    } else {
      rawShot = 'medium';
    }
    if (rawShot === 'POV') {
      return {
        shot: 'POV',
        from: { front: subId, distance: 0.25, height: heightForCast(subject) },
        look_at: lookAt,
        lens_mm: 35,
      };
    }
  }

  // 5. Insert / close-up / MCU / ECU.
  if (rawShot === 'insert' || focusPart === 'hands') {
    const subFacingCam = subject.facing?.toward === 'camera';
    const hasHold = subject.hold && Object.keys(subject.hold).length > 0;
    if (focusSpot && rawShot === 'insert' && !hasHold && !subFacingCam) {
      const { pos, v0Shot, lens } = computeEmptyCastPosition(focusSpot, setSpec, 'insert');
      return {
        shot: v0Shot,
        from: { position: pos },
        look_at: `spot:${focusSpot}`,
        lens_mm: lens,
      };
    }
    if (subFacingCam && !hasHold) {
      return {
        shot: 'medium',
        from: { front: subId, distance: 1.6, height: heightForCast(subject) },
        look_at: `${subId}.head`,
        lens_mm: 35,
      };
    }
    return {
      shot: rawShot === 'insert' ? 'close-up' : rawShot,
      from: { front: subId, distance: isCar ? 1.0 : 1.2, height: heightForCast(subject) },
      look_at: `${subId}.hands`,
      lens_mm: 50,
    };
  }

  if (['medium close-up', 'close-up', 'extreme close-up'].includes(rawShot)) {
    const dist = isCar ? 1.0 : (rawShot === 'medium close-up' ? 1.4 : 1.1);
    return {
      shot: rawShot,
      from: { front: subId, distance: dist, height: heightForCast(subject) },
      look_at: `${subId}.head`,
      lens_mm: LENS_BY_SHOT[rawShot],
    };
  }

  // 6. Wide / extreme wide / medium framing.
  const v0Shot = ['extreme wide', 'wide', 'medium'].includes(rawShot) ? rawShot : 'medium';
  const lens = LENS_BY_SHOT[v0Shot];

  if (isCar) {
    return {
      shot: v0Shot === 'medium' ? 'medium' : 'wide',
      from: { front: subId, distance: 1.25, height: 'eye' },
      look_at: `${subId}.head`,
      lens_mm: 35,
    };
  }

  if (cast.length === 1) {
    const dist = v0Shot === 'wide' ? 2.6 : (v0Shot === 'extreme wide' ? 3.4 : 1.9);
    return {
      shot: v0Shot,
      from: { front: subId, distance: dist, height: heightForCast(subject) },
      look_at: `${subId}.head`,
      lens_mm: lens,
    };
  }

  const other = cast.find((m) => m.id !== subId) || cast[1];
  const posSub = spotWorldTupleAccurate(subject.at, setSpec);
  const posOth = spotWorldTupleAccurate(other.at, setSpec);
  const sep = distXZ(posSub, posOth);

  const subTw = subject.facing?.toward || '';
  const othTw = other.facing?.toward || '';

  if (gridPos(sep) > gridPos(2.3) && subTw === other.id) {
    return {
      shot: v0Shot,
      from: { behind: subId, distance: 2.2, height: heightForCast(other) },
      look_at: `${other.id}.head`,
      lens_mm: lens,
    };
  }
  if (gridPos(sep) > gridPos(2.3) && othTw === subId) {
    return {
      shot: v0Shot,
      from: { behind: other.id, distance: 2.2, height: heightForCast(subject) },
      look_at: `${subId}.head`,
      lens_mm: lens,
    };
  }

  if (subTw !== other.id && othTw !== subId) {
    const dist = v0Shot === 'wide' ? 2.6 : 2.0;
    return {
      shot: v0Shot,
      from: { front: subId, distance: dist, height: heightForCast(subject) },
      look_at: `${subId}.head`,
      lens_mm: lens,
    };
  }

  const dist = v0Shot === 'wide' ? 2.6 : 2.0;
  const ht = (heightForCast(subject) === 'low' || heightForCast(other) === 'low') ? 'low' : 'eye';
  return {
    shot: v0Shot,
    from: { left: subId, distance: dist, height: ht },
    look_at: `${other.id}.head`,
    lens_mm: lens,
  };
}

/**
 * Port of `camera_resolver.py:resolve_scene_layout`.
 */
export function resolveSceneLayout(layout, setsListOrCatalog) {
  const safeLayout = layout && typeof layout === 'object' ? layout : {};
  const setsList = Array.isArray(setsListOrCatalog)
    ? setsListOrCatalog
    : (setsListOrCatalog?.sets || []);
  const setObj = (safeLayout.set && typeof safeLayout.set === 'object' && !Array.isArray(safeLayout.set))
    ? safeLayout.set
    : {};
  const setId = typeof setObj.id === 'string' ? setObj.id : '';
  const setSpec = setsList.find((s) => s.id === setId) || { id: setId, spots: [], interior: true };

  const scene = {
    format: typeof safeLayout.format === 'string' ? safeLayout.format : 'scenesketch.scene/1',
    set: structuredClone(setObj),
    cast: Array.isArray(safeLayout.cast) ? structuredClone(safeLayout.cast) : [],
    props: Array.isArray(safeLayout.props) ? structuredClone(safeLayout.props) : [],
  };
  normalizeFacingAndAt(scene, setSpec);
  scene.camera = resolveCameraSpec(scene, setsList, safeLayout.shot_type, safeLayout.focus);
  return scene;
}

function finiteOr(v, fallback = 0) {
  const n = Number(v);
  return Number.isFinite(n) ? n : fallback;
}

/**
 * Resolve a spot-based or explicit position into world { position, yaw, seatY }.
 */
export function resolveAtPlacement(at, setSpec, warnings = null) {
  if (!at || typeof at !== 'object') {
    return { position: new THREE.Vector3(0, 0, 0), yaw: 0, seatY: null };
  }
  if (Array.isArray(at.position) && at.position.length >= 3) {
    return {
      position: new THREE.Vector3(finiteOr(at.position[0]), finiteOr(at.position[1]), finiteOr(at.position[2])),
      yaw: 0,
      seatY: null,
    };
  }
  let spot = typeof at.spot === 'string' ? findSpot(setSpec, at.spot) : null;
  if (!spot) {
    const list = getSpotsList(setSpec);
    spot = list[0] || null;
    if (warnings && at.spot !== undefined) {
      warnings.push(`Unknown spot "${at.spot}" in set "${setSpec?.id}"; using fallback`);
    }
    if (!spot) {
      return { position: new THREE.Vector3(0, 0, 0), yaw: 0, seatY: null };
    }
  }

  let basePos = spot.position || [0, 0, 0];
  let baseYaw = finiteOr(spot.yaw, 0);
  if (typeof at.side === 'string') {
    if (spot[at.side] && Array.isArray(spot[at.side].position)) {
      basePos = spot[at.side].position;
      baseYaw = finiteOr(spot[at.side].yaw, baseYaw);
    } else if (spot.sides && !Array.isArray(spot.sides) && spot.sides[at.side]) {
      basePos = spot.sides[at.side].position;
      baseYaw = finiteOr(spot.sides[at.side].yaw, baseYaw);
    }
  }

  const worldPos = new THREE.Vector3(finiteOr(basePos[0]), finiteOr(basePos[1]), finiteOr(basePos[2]));
  if (Array.isArray(at.offset) && at.offset.length >= 3) {
    const localOffset = new THREE.Vector3(finiteOr(at.offset[0]), finiteOr(at.offset[1]), finiteOr(at.offset[2]));
    localOffset.applyAxisAngle(WORLD_UP, baseYaw * DEG2RAD);
    worldPos.add(localOffset);
  }
  const seatY = setSpec?.id === 'set.hospital_corridor' && spot.id.startsWith('bench_') ? 0.24 : spot.seatY;
  return {
    position: worldPos,
    yaw: baseYaw,
    seatY: Number.isFinite(at.support_y) ? at.support_y : Number.isFinite(seatY) ? seatY : null,
  };
}

export function computeYawToward(sourcePos, targetPos) {
  const dx = targetPos.x - sourcePos.x;
  const dz = targetPos.z - sourcePos.z;
  if (gridPos(Math.hypot(dx, dz)) < gridPos(1e-3)) {
    return 0;
  }
  return Math.atan2(-dx, -dz) * RAD2DEG;
}

export function lensMmToFovDeg(lensMm = 28) {
  return 2 * Math.atan(24 / (2 * lensMm)) * RAD2DEG;
}

export function fovDegToLensMm(fovDeg = 46.4) {
  return 24 / (2 * Math.tan((fovDeg * DEG2RAD) / 2));
}

function shotPreset(shotName = 'wide', isThrough = false, isAtDoor = false, applyFramingFixes = true) {
  const key = String(shotName).toLowerCase().trim();
  const presets = {
    'extreme wide': { distScale: 1.65, lensScale: 0.78, behindAzimuthDeg: 20 },
    wide: {
      distScale: applyFramingFixes ? 1.0 : (isThrough ? 1.44 : 1.0),
      lensScale: applyFramingFixes ? 1.0 : (isThrough ? 0.65 : 1.0),
      behindAzimuthDeg: isAtDoor ? 10 : (isThrough ? (applyFramingFixes ? -35 : 11) : 32),
    },
    medium: {
      distScale: isThrough ? 0.66 : 0.68,
      lensScale: 1.15,
      behindAzimuthDeg: isAtDoor ? 12 : (isThrough ? 26 : 34),
    },
    'medium close-up': {
      distScale: 0.52,
      lensScale: 1.15,
      behindAzimuthDeg: isThrough ? 28 : 36,
    },
    'close-up': {
      distScale: applyFramingFixes ? 0.74 : 0.46,
      lensScale: 1.15,
      behindAzimuthDeg: isThrough ? 32 : 42,
    },
    'extreme close-up': { distScale: 0.28, lensScale: 1.4, behindAzimuthDeg: 35 },
    'over the shoulder': { distScale: 0.58, lensScale: 1.08, behindAzimuthDeg: 22 },
    pov: { distScale: 0.08, lensScale: 1.0, behindAzimuthDeg: 0 },
  };
  return presets[key] || presets.wide;
}

export function resolveCameraFovDeg(
  lensMm = 28,
  shotName = 'wide',
  { pinned = false, isThrough = false, isAtDoor = false, applyFramingFixes = true } = {}
) {
  const baseLens = (typeof lensMm === 'number' && Number.isFinite(lensMm) && lensMm > 0) ? lensMm : 28;
  const scale = pinned ? 1 : shotPreset(shotName, isThrough, isAtDoor, applyFramingFixes).lensScale;
  return THREE.MathUtils.clamp(lensMmToFovDeg(baseLens * scale), 16, 82);
}

export function resolveLookAtPoint(lookAt, castMap, setSpec) {
  if (Array.isArray(lookAt) && lookAt.length >= 3) {
    return new THREE.Vector3(finiteOr(lookAt[0]), finiteOr(lookAt[1], 1.0), finiteOr(lookAt[2]));
  }
  if (typeof lookAt === 'string') {
    if (lookAt.startsWith('spot:')) {
      const spotId = lookAt.slice(5);
      const spot = findSpot(setSpec, spotId);
      if (spot) {
        return new THREE.Vector3(
          Number(spot.position[0]),
          spot.lookY ?? Number(spot.position[1]) + 1.0,
          Number(spot.position[2])
        );
      }
    }
    const [castId, part] = lookAt.split('.');
    const entry = castMap.get(castId);
    if (entry) {
      if (part === 'hands' && entry.handTargetWorld) {
        return entry.handTargetWorld.clone();
      }
      if (entry.headWorld) {
        return entry.headWorld.clone();
      }
      return entry.position.clone().add(new THREE.Vector3(0, 1.1, 0));
    }
  }
  return new THREE.Vector3(0, 1.0, 0);
}

function resolveOpeningInfo(subject, setSpec) {
  const toward = subject?.spec?.facing?.toward;
  const spotName =
    typeof toward === 'string' && toward.startsWith('spot:')
      ? toward.slice(5)
      : subject?.spec?.at?.spot;

  if (Array.isArray(setSpec?.openings)) {
    const op = setSpec.openings.find((o) => o.id === spotName) ||
      setSpec.openings.find((o) => o.id === subject?.spec?.at?.spot);
    if (op) {
      const [ox, oy, oz] = op.position.map(Number);
      const centerY = op.kind === 'window' ? oy + 1.45 : oy + 1.15;
      const halfW = op.kind === 'window' ? 0.50 : 0.48;
      const minY = op.kind === 'window' ? oy + 0.78 : oy;
      const maxY = op.kind === 'window' ? oy + 2.12 : oy + 2.1;
      const td = op.through_dir || [0, 0, -1];
      const alongX = gridScore(Math.abs(td[2])) > gridScore(Math.abs(td[0]));
      const corners = [
        new THREE.Vector3(ox + (alongX ? -halfW : 0), minY, oz + (alongX ? 0 : -halfW)),
        new THREE.Vector3(ox + (alongX ? halfW : 0), minY, oz + (alongX ? 0 : halfW)),
        new THREE.Vector3(ox + (alongX ? -halfW : 0), maxY, oz + (alongX ? 0 : -halfW)),
        new THREE.Vector3(ox + (alongX ? halfW : 0), maxY, oz + (alongX ? 0 : halfW)),
      ];
      return { center: new THREE.Vector3(ox, centerY, oz), corners };
    }
  }

  if (spotName && spotName.startsWith('window') && setSpec?.room?.window) {
    const win = setSpec.room.window;
    const halfD = setSpec.room.depth * 0.5;
    return {
      center: new THREE.Vector3(win.centerX, (win.sillY + win.topY) * 0.5, -halfD),
      corners: [],
    };
  }
  return null;
}

function isInsideInteriorRoom(pos, setSpec, margin = 0.22) {
  if (!setSpec?.interior || setSpec.id === 'set.car_interior') return true;
  if (!Array.isArray(setSpec.walls) || !setSpec.walls.length) return true;
  for (const w of setSpec.walls) {
    if (!w.normal || !w.center) continue;
    const n = w.normal;
    const c = w.center;
    const dot = (pos.x - c[0]) * n[0] + (pos.y - c[1]) * n[1] + (pos.z - c[2]) * n[2];
    if (gridPos(dot) < gridPos(margin)) {
      return false;
    }
  }
  return true;
}

function clampInsideRoom(pos, setSpec, margin = 0.26, includeVehicle = false) {
  if (!setSpec?.interior || (setSpec.id === 'set.car_interior' && !includeVehicle)) return pos;
  if (!Array.isArray(setSpec.walls)) return pos;
  const out = pos.clone();
  for (const w of setSpec.walls) {
    if (!w.normal || !w.center) continue;
    const n = new THREE.Vector3(w.normal[0], w.normal[1], w.normal[2]).normalize();
    const c = new THREE.Vector3(w.center[0], w.center[1], w.center[2]);
    const dot = out.clone().sub(c).dot(n);
    if (gridPos(dot) < gridPos(margin)) {
      out.addScaledVector(n, margin - dot);
    }
  }
  return out;
}

function estimateCastBox(entry) {
  if (entry.bounds && !entry.bounds.isEmpty()) {
    return entry.bounds;
  }
  const h = entry.charSpec?.height_m || 1.65;
  const pos = entry.position || new THREE.Vector3();
  const topY = entry.headWorld ? Math.max(entry.headWorld.y + 0.14, pos.y + 0.4) : pos.y + h;
  return new THREE.Box3(
    new THREE.Vector3(pos.x - 0.22, pos.y, pos.z - 0.22),
    new THREE.Vector3(pos.x + 0.22, topY, pos.z + 0.22)
  );
}

function projectBoxNdc(box, camera) {
  const pts = [
    new THREE.Vector3(box.min.x, box.min.y, box.min.z),
    new THREE.Vector3(box.max.x, box.min.y, box.min.z),
    new THREE.Vector3(box.min.x, box.max.y, box.min.z),
    new THREE.Vector3(box.max.x, box.max.y, box.min.z),
    new THREE.Vector3(box.min.x, box.min.y, box.max.z),
    new THREE.Vector3(box.max.x, box.min.y, box.max.z),
    new THREE.Vector3(box.min.x, box.max.y, box.max.z),
    new THREE.Vector3(box.max.x, box.max.y, box.max.z),
  ];
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  let inFront = 0;
  for (const p of pts) {
    const pCam = p.clone().applyMatrix4(camera.matrixWorldInverse);
    if (gridPos(pCam.z) < gridPos(-0.02)) inFront++;
    p.project(camera);
    minX = Math.min(minX, p.x);
    minY = Math.min(minY, p.y);
    maxX = Math.max(maxX, p.x);
    maxY = Math.max(maxY, p.y);
  }
  return { minX, minY, maxX, maxY, inFront };
}

function boxOverlapRatio(a, b) {
  const ax0 = Math.max(-1, a.minX);
  const ay0 = Math.max(-1, a.minY);
  const ax1 = Math.min(1, a.maxX);
  const ay1 = Math.min(1, a.maxY);
  const bx0 = Math.max(-1, b.minX);
  const by0 = Math.max(-1, b.minY);
  const bx1 = Math.min(1, b.maxX);
  const by1 = Math.min(1, b.maxY);
  if (gridScore(ax1) <= gridScore(ax0) || gridScore(ay1) <= gridScore(ay0) ||
      gridScore(bx1) <= gridScore(bx0) || gridScore(by1) <= gridScore(by0)) return 0;
  const ix0 = Math.max(ax0, bx0);
  const iy0 = Math.max(ay0, by0);
  const ix1 = Math.min(ax1, bx1);
  const iy1 = Math.min(ay1, by1);
  if (gridScore(ix1) <= gridScore(ix0) || gridScore(iy1) <= gridScore(iy0)) return 0;
  const iArea = (ix1 - ix0) * (iy1 - iy0);
  const areaA = (ax1 - ax0) * (ay1 - ay0);
  const areaB = (bx1 - bx0) * (by1 - by0);
  return iArea / Math.max(1e-6, Math.min(areaA, areaB));
}

export function isBehindForeground(camera, foreground, background, foregroundYaw) {
  const toward = background.clone().sub(foreground).setY(0).normalize();
  const from = camera.clone().sub(foreground).setY(0);
  if (gridPos(from.length()) > gridPos(3.2) ||
      gridPos(camera.distanceTo(foreground) + 0.1) >= gridPos(camera.distanceTo(background))) return false;
  from.normalize();
  if (gridScore(from.dot(toward)) >= gridScore(-0.05)) return false;
  if (!Number.isFinite(foregroundYaw)) return true;
  const yaw = foregroundYaw * DEG2RAD;
  return gridScore(from.dot(new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw)))) < gridScore(-0.03);
}

function solveOverTheShoulder({ fgEntry, bgEntry, camY, baseLens, setSpec, aspect, allCast = [], exactSide = false }) {
  const fgHead = (fgEntry.headWorld || fgEntry.position.clone().add(new THREE.Vector3(0, 1.45, 0))).clone();
  const bgHead = (bgEntry.headWorld || bgEntry.position.clone().add(new THREE.Vector3(0, 1.45, 0))).clone();
  const fgBox = estimateCastBox(fgEntry);
  const bgBox = estimateCastBox(bgEntry);

  const toBg = bgHead.clone().sub(fgHead);
  toBg.y = 0;
  if (gridPos(toBg.length()) < gridPos(0.01)) {
    const yawRad = (fgEntry.yaw || 0) * DEG2RAD;
    toBg.set(-Math.sin(yawRad), 0, -Math.cos(yawRad));
  }
  const dirFgToBg = toBg.normalize();
  const sideRight = new THREE.Vector3(-dirFgToBg.z, 0, dirFgToBg.x).normalize();

  const isCar = setSpec?.id === 'set.car_interior';
  const sep = fgHead.distanceTo(bgHead);
  const dists = isCar ? [0.95, 1.15] : (gridPos(sep) < gridPos(1.1) ? [0.95, 1.18, 1.45, 1.75] : [1.15, 1.40, 1.70, 2.05]);
  if (exactSide) dists.unshift(0.65, 0.8);
  const azList = gridPos(sep) < gridPos(1.1) ? [42, 54, 66, 78, 86] : [28, 38, 48, 60, 72, 84];
  const lensList = [baseLens, 38, 30, 26];
  const heightDiff = Math.abs(fgHead.y - bgHead.y);
  const camYChoices = gridPos(heightDiff) > gridPos(0.45)
    ? [camY, (fgHead.y + bgHead.y) * 0.5 + 0.35, bgHead.y + 0.65]
    : [camY];
  const targetYChoices = gridPos(heightDiff) > gridPos(0.45)
    ? [bgHead.y * 0.55 + fgHead.y * 0.45, bgHead.y * 0.35 + fgHead.y * 0.65, bgHead.y * 0.72 + fgHead.y * 0.28]
    : [bgHead.y * 0.72 + fgHead.y * 0.28];

  let best = null;
  let bestScore = Infinity;
  let fallbackBest = null;
  let fallbackOverlap = Infinity;
  const cam = new THREE.PerspectiveCamera(40, aspect, 0.05, 60);

  for (const lens of lensList) {
    const fov = THREE.MathUtils.clamp(lensMmToFovDeg(lens), 16, 72);
    cam.fov = fov;
    cam.updateProjectionMatrix();

    for (const testCamY of camYChoices) {
      for (const sideSign of [1, -1]) {
        for (const dist of dists) {
          for (const azDeg of azList) {
            const az = azDeg * DEG2RAD;
            const dirBehind = dirFgToBg.clone().negate().multiplyScalar(Math.cos(az))
              .addScaledVector(sideRight, sideSign * Math.sin(az));
            let candPos = fgHead.clone().addScaledVector(dirBehind, dist);
            candPos.y = testCamY;
            if (!isCar && setSpec?.interior) {
              candPos = clampInsideRoom(candPos, setSpec, exactSide ? 0.08 : 0.28);
            }
            if (gridPos(candPos.distanceTo(fgHead)) < gridPos(0.60)) continue;
            if (exactSide && !isBehindForeground(candPos, fgHead, bgHead, fgEntry.yaw)) continue;

            const camToBg = bgHead.clone().sub(candPos);
            camToBg.y = 0;
            const camRight = gridPos(camToBg.length()) > gridPos(0.01)
              ? new THREE.Vector3().crossVectors(camToBg.normalize(), WORLD_UP).normalize()
              : sideRight;

            for (const targetY of targetYChoices) {
              for (const panDist of [0.0, 0.18, 0.35, 0.55, 0.75, 1.0, 1.25, -0.18, -0.35, -0.55]) {
                const target = bgHead.clone().addScaledVector(camRight, -sideSign * panDist);
                target.y = targetY;

                cam.position.copy(candPos);
                cam.lookAt(target);
                cam.updateMatrixWorld(true);

                const fgNdc = fgHead.clone().project(cam);
                const bgNdc = bgHead.clone().project(cam);
                if (gridScore(fgNdc.z) > gridScore(1) || gridScore(bgNdc.z) > gridScore(1) ||
                    gridScore(fgNdc.z) < gridScore(-1) || gridScore(bgNdc.z) < gridScore(-1)) continue;

                const fgAbsX = Math.abs(fgNdc.x);
                const bgAbsX = Math.abs(bgNdc.x);
                if (gridScore(fgAbsX) < gridScore(0.44) || gridScore(fgAbsX) > gridScore(0.84)) continue;
                if (gridScore(fgNdc.y) < gridScore(-0.62) || gridScore(fgNdc.y) > gridScore(0.85)) continue;
                if (gridScore(bgAbsX) > gridScore(0.78) || gridScore(bgNdc.y) < gridScore(-0.70) ||
                    gridScore(bgNdc.y) > gridScore(0.82)) continue;
                if (Math.sign(gridScore(fgNdc.x)) === Math.sign(gridScore(bgNdc.x)) &&
                    gridScore(Math.abs(fgNdc.x - bgNdc.x)) < gridScore(0.45)) continue;

                const fgScr = projectBoxNdc(fgBox, cam);
                const bgScr = projectBoxNdc(bgBox, cam);
                if (fgScr.inFront < 4 || bgScr.inFront < 4) continue;
                const fgBoxCenterX = (fgScr.minX + fgScr.maxX) * 0.5;
                if (gridScore(Math.abs(fgBoxCenterX)) < gridScore(0.42)) continue;

                const overlap = boxOverlapRatio(fgScr, bgScr);
                let behindCount = 0;
                for (const other of allCast) {
                  const pCam = (other.headWorld || other.position).clone().applyMatrix4(cam.matrixWorldInverse);
                  if (gridPos(pCam.z) >= gridPos(-0.20)) behindCount++;
                }

                const fbScore = overlap + behindCount * 0.5;
                if (gridScore(fbScore) < gridScore(fallbackOverlap)) {
                  fallbackOverlap = fbScore;
                  fallbackBest = { position: candPos.clone(), target: target.clone(), fov };
                }
                if (gridScore(overlap) >= gridScore(0.16)) continue;

                const insideBonus = isInsideInteriorRoom(candPos, setSpec, 0.22) ? 0 : 50;
                const fgTargetDist = Math.abs(fgAbsX - 0.55);
                const bgTargetDist = Math.abs(bgNdc.x - (-Math.sign(fgNdc.x) * 0.20));
                const score =
                  insideBonus +
                  behindCount * 25 +
                  overlap * 20 +
                  fgTargetDist * 3 +
                  bgTargetDist * 2 +
                  (azDeg - 26) * 0.03 +
                  (lens !== baseLens ? 1.5 : 0);

                if (gridScore(score) < gridScore(bestScore)) {
                  bestScore = score;
                  best = { position: candPos.clone(), target: target.clone(), fov };
                }
              }
            }
          }
        }
      }
    }
    if (best && gridScore(bestScore) < gridScore(6)) break;
  }

  return best || fallbackBest;
}

function getCastRequiredBox(entry, shotLower, castCount) {
  const full = estimateCastBox(entry);
  const isWide = shotLower === 'wide' || shotLower === 'extreme wide';
  if (isWide) return full;
  const isTight = shotLower === 'close-up' || shotLower === 'medium close-up' || shotLower === 'extreme close-up';
  if (isTight) {
    const head = entry.headWorld || entry.position.clone().add(new THREE.Vector3(0, 1.4, 0));
    return new THREE.Box3(
      new THREE.Vector3(head.x - 0.16, Math.max(full.min.y, head.y - 0.24), head.z - 0.16),
      new THREE.Vector3(head.x + 0.16, Math.min(full.max.y, head.y + 0.14), head.z + 0.16)
    );
  }
  // Medium and two-shots: head to waist.
  const waistY = entry.hipsWorld
    ? Math.max(full.min.y, entry.hipsWorld.y - 0.08)
    : Math.max(full.min.y, entry.position.y + 0.78);
  const topY = Math.max(waistY + 0.25, full.max.y);
  return new THREE.Box3(
    new THREE.Vector3(full.min.x, waistY, full.min.z),
    new THREE.Vector3(full.max.x, topY, full.max.z)
  );
}

function isFramingSatisfied(cam, castList, shotLower, primaryIds, fgBehindId = null, frameAction = false) {
  cam.updateMatrixWorld(true);
  const isTight = shotLower === 'close-up' || shotLower === 'medium close-up' || shotLower === 'extreme close-up';
  const isOts = shotLower === 'over the shoulder';

  for (const c of castList) {
    const headPt = c.headWorld || c.position.clone().add(new THREE.Vector3(0, 1.35, 0));
    const headCam = headPt.clone().applyMatrix4(cam.matrixWorldInverse);
    if (gridPos(headCam.z) >= gridPos(-0.22)) return false;
    const posCam = c.position.clone().applyMatrix4(cam.matrixWorldInverse);
    if (gridPos(posCam.z) >= gridPos(-0.15)) return false;

    if (isOts) {
      // In OTS, foreground shoulder may extend past edge; require foreground head & background upper body in frame.
      if (c.id === fgBehindId) {
        const hp = headPt.clone().project(cam);
        if (gridScore(Math.abs(hp.x)) > gridScore(0.94) || gridScore(Math.abs(hp.y)) > gridScore(0.92)) return false;
      } else if (primaryIds.has(c.id)) {
        const head = c.headWorld || c.position.clone().add(new THREE.Vector3(0, 1.4, 0));
        const chest = c.chestWorld || c.position.clone().add(new THREE.Vector3(0, 1.0, 0));
        for (const pt of [head, chest]) {
          const p = pt.clone().project(cam);
          if (gridScore(p.z) < gridScore(-1) || gridScore(p.z) > gridScore(1) ||
              gridScore(Math.abs(p.x)) > gridScore(0.94) || gridScore(Math.abs(p.y)) > gridScore(0.94)) return false;
        }
      } else {
        // Non-primary cast (e.g. spot-targeted OTS like bw_08): ensure head is inside frustum.
        const hp = headPt.clone().project(cam);
        if (gridScore(hp.z) < gridScore(-1) || gridScore(hp.z) > gridScore(1) ||
            gridScore(Math.abs(hp.x)) > gridScore(0.96) || gridScore(Math.abs(hp.y)) > gridScore(0.96)) return false;
      }
      continue;
    }

    if (isTight) {
      const distClose = c.position.distanceTo(headPt) + 0.1;
      if (primaryIds.has(c.id)) {
        if (gridPos(headCam.length()) < gridPos(shotLower === 'extreme close-up' ? 0.45 : 0.65)) return false;
        const reqBox = getCastRequiredBox(c, shotLower, castList.length);
        const scr = projectBoxNdc(reqBox, cam);
        if (scr.inFront < 8 || gridScore(scr.minX) < gridScore(-0.96) || gridScore(scr.maxX) > gridScore(0.96) ||
            gridScore(scr.minY) < gridScore(-0.96) || gridScore(scr.maxY) > gridScore(0.96)) {
          return false;
        }
      } else if (c.headWorld) {
        // Secondary cast near the primary subject shouldn't sit just outside the bottom/side frustum edge.
        const hp = headPt.clone().project(cam);
        if (gridScore(Math.abs(hp.x)) > gridScore(0.98) || gridScore(Math.abs(hp.y)) > gridScore(0.98)) {
          if (frameAction) {
            const partial = projectBoxNdc(estimateCastBox(c), cam);
            if (!partial.inFront || partial.minX >= 0.96 || partial.maxX <= -0.96 ||
                partial.minY >= 0.96 || partial.maxY <= -0.96) return false;
          } else if (gridPos(distClose) > 0 && gridPos(headCam.length()) < gridPos(2.2)) return false;
        }
      }
      continue;
    }

    if (gridPos(headCam.length()) < gridPos(0.62)) return false;
    const reqBox = getCastRequiredBox(c, shotLower, castList.length);
    const scr = projectBoxNdc(reqBox, cam);
    if (scr.inFront < 8) return false;
    const isThroughCast = Boolean(c.spec?.facing?.through);
    const pad = (shotLower === 'wide' || shotLower === 'extreme wide') ? (isThroughCast ? 1.05 : 1.015) : 0.995;
    if (gridScore(scr.minX) < gridScore(-pad) || gridScore(scr.maxX) > gridScore(pad) ||
        gridScore(scr.minY) < gridScore(-pad) || gridScore(scr.maxY) > gridScore(pad)) {
      return false;
    }
  }
  return true;
}

function enforceFramingRequirements({ position, target, fov, aspect, castMap, setSpec, spec, anchorSubject }) {
  const castList = Array.from(castMap.values());
  if (!castList.length) return { position, target, fov };
  const shotLower = String(spec.shot || 'wide').toLowerCase().trim();
  if (shotLower === 'pov') return { position, target, fov };

  const fgBehindId = spec.from?.behind || null;
  const frameAction = spec.frame_action === true;
  const otsForeground = spec.side_intent === 'over_shoulder' ? castMap.get(fgBehindId) : null;
  const otsBackground = otsForeground && typeof spec.look_at === 'string'
    ? castMap.get(spec.look_at.split('.')[0]) : null;
  const throughAnchor = frameAction && fgBehindId && castMap.get(fgBehindId)?.spec?.facing?.through
    ? castMap.get(fgBehindId) : null;
  const respectsSide = (candidate) => {
    if (otsBackground) return isBehindForeground(candidate, otsForeground.headWorld, otsBackground.headWorld, otsForeground.yaw);
    if (!throughAnchor) return true;
    const yaw = (throughAnchor.yaw ?? throughAnchor.baseYaw ?? 0) * DEG2RAD;
    const toward = new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw));
    return gridPos(candidate.clone().sub(throughAnchor.position).dot(toward)) < gridPos(-0.05);
  };
  const primaryIds = new Set();
  if (anchorSubject) primaryIds.add(anchorSubject.id);
  if (typeof spec.look_at === 'string' && !spec.look_at.startsWith('spot:')) {
    const cid = spec.look_at.split('.')[0];
    if (castMap.has(cid)) primaryIds.add(cid);
  }
  if (!primaryIds.size) primaryIds.add(castList[0].id);

  const testCam = new THREE.PerspectiveCamera(fov, aspect, 0.05, 60);
  testCam.position.copy(position);
  testCam.lookAt(target);
  if (respectsSide(position) && isFramingSatisfied(testCam, castList, shotLower, primaryIds, fgBehindId, frameAction)) {
    return { position, target, fov };
  }

  const isCar = setSpec?.id === 'set.car_interior';
  const isTight = shotLower === 'close-up' || shotLower === 'medium close-up' || shotLower === 'extreme close-up';

  // Check if any cast member is currently behind the camera.
  let anyBehind = false;
  for (const c of castList) {
    const hc = (c.headWorld || c.position).clone().applyMatrix4(testCam.matrixWorldInverse);
    if (gridPos(hc.z) >= gridPos(-0.22)) {
      anyBehind = true;
      break;
    }
  }

  const frameList = (!frameAction && isTight && !anyBehind && castList.some((c) => primaryIds.has(c.id)))
    ? castList.filter((c) => primaryIds.has(c.id) || (c.headWorld && gridPos(c.headWorld.distanceTo((anchorSubject || castList[0]).headWorld || new THREE.Vector3())) < gridPos(1.5)))
    : castList;

  const centroid = new THREE.Vector3();
  for (const c of frameList) {
    const reqBox = getCastRequiredBox(c, shotLower === 'over the shoulder' ? 'medium' : shotLower, castList.length);
    centroid.add(reqBox.getCenter(new THREE.Vector3()));
  }
  centroid.divideScalar(Math.max(1, frameList.length));

  const allCentroid = new THREE.Vector3();
  for (const c of castList) {
    allCentroid.add((c.headWorld || c.position).clone());
  }
  allCentroid.divideScalar(castList.length);

  const pivot = anyBehind ? allCentroid : centroid;
  const origDir = position.clone().sub(pivot);
  const origHoriz = new THREE.Vector3(origDir.x, 0, origDir.z);
  if (gridPos(origHoriz.length()) < gridPos(0.01)) origHoriz.set(0, 0, 1);
  const baseDist = Math.max(1.2, origHoriz.length());
  const baseUnit = origHoriz.clone().normalize();
  const maxY = setSpec?.interior && setSpec?.size ? setSpec.size[1] - 0.25 : 4.5;

  const targetChoices = anyBehind
    ? [allCentroid.clone(), centroid.clone(), target.clone().lerp(allCentroid, 0.6)]
    : [target.clone(), target.clone().lerp(centroid, 0.5), centroid.clone(), allCentroid.clone()];

  const azGroups = isCar
    ? [[0], [8, -8, 18, -18, 180]]
    : [[0], [20, -20, 42, -42, 68, -68, 95, -95, 125, -125, 155, -155, 180]];
  const distScales = isCar
    ? [1.0, 1.3, 1.7]
    : (anyBehind ? [0.75, 1.0, 1.28, 1.6, 2.1, 2.8] : [1.0, 1.28, 1.6, 2.0, 2.6, 3.3]);
  const dyList = isCar ? [0, -0.18, 0.12] : [0, 0.18, -0.18];
  const fovList = [];
  const seenFovGrid = new Set();
  for (const candF of [
    fov,
    gridAngle(fov + 8) < gridAngle(64) ? fov + 8 : 64,
    gridAngle(fov) > gridAngle(54) ? fov : 54,
    gridAngle(fov) > gridAngle(64) ? fov : 64,
  ]) {
    const gf = gridAngle(candF);
    if (!seenFovGrid.has(gf)) {
      seenFovGrid.add(gf);
      fovList.push(candF);
    }
  }

  let best = null;
  let bestScore = Infinity;

  // Prefer keeping the original azimuth (group 0: azDeg === 0) by widening FOV or stepping back before orbiting.
  for (const azList of azGroups) {
    for (const candFov of fovList) {
      testCam.fov = candFov;
      testCam.updateProjectionMatrix();
      for (const candTarget of targetChoices) {
        for (const dScale of distScales) {
          for (const dy of dyList) {
            for (const azDeg of azList) {
              const dir = baseUnit.clone().applyAxisAngle(WORLD_UP, azDeg * DEG2RAD);
              let candPos = new THREE.Vector3(
                pivot.x + dir.x * baseDist * dScale,
                THREE.MathUtils.clamp(position.y + dy, 0.45, maxY),
                pivot.z + dir.z * baseDist * dScale
              );
              if (isCar) {
                candPos.x = THREE.MathUtils.clamp(candPos.x, -0.48, 0.48);
                candPos.y = THREE.MathUtils.clamp(candPos.y, 0.72, 1.25);
                candPos.z = THREE.MathUtils.clamp(candPos.z, -0.78, 1.28);
              } else if (setSpec?.interior) {
                candPos = clampInsideRoom(candPos, setSpec, otsForeground ? 0.08 : 0.28);
                if (setSpec.id === 'set.bar' && gridPos(candPos.z) < gridPos(-2.05)) continue;
              }

              if (!respectsSide(candPos)) continue;
              testCam.position.copy(candPos);
              testCam.lookAt(candTarget);
              if (!isFramingSatisfied(testCam, castList, shotLower, primaryIds, fgBehindId, frameAction)) continue;

              const score =
                (candFov - fov) * 0.04 +
                Math.abs(azDeg) * 0.05 +
                candTarget.distanceTo(target) * 1.1 +
                Math.abs(dScale - 1.0) * 0.9;
              if (gridScore(score) < gridScore(bestScore)) {
                bestScore = score;
                best = { position: candPos.clone(), target: candTarget.clone(), fov: candFov };
              }
            }
          }
        }
        if (best && gridScore(bestScore) < gridScore(1.5)) break;
      }
      if (best && gridScore(bestScore) < gridScore(2.0)) break;
    }
    if (best) break;
  }

  // Fallback for interior sets where one cast member stepped just outside a room wall (e.g. doorway).
  if (!best && anyBehind && setSpec?.interior && !isCar && Array.isArray(setSpec?.size)) {
    const hw = Math.max(1.2, setSpec.size[0] * 0.5 - 0.32);
    const hd = Math.max(1.2, setSpec.size[2] * 0.5 - 0.32);
    const corners = [
      new THREE.Vector3(-hw, 1.45, -hd),
      new THREE.Vector3(hw, 1.45, -hd),
      new THREE.Vector3(-hw, 1.45, hd),
      new THREE.Vector3(hw, 1.45, hd),
      new THREE.Vector3(-hw, 1.45, 0),
      new THREE.Vector3(hw, 1.45, 0),
    ];
    for (const candFov of [Math.max(fov, 54), 64, 72]) {
      testCam.fov = candFov;
      testCam.updateProjectionMatrix();
      for (const candPos of corners) {
        for (const candTarget of [allCentroid.clone(), allCentroid.clone().setY(1.15)]) {
          testCam.position.copy(candPos);
          testCam.lookAt(candTarget);
          if (respectsSide(candPos) && isFramingSatisfied(testCam, castList, shotLower, primaryIds, fgBehindId, frameAction)) {
            return { position: candPos, target: candTarget, fov: candFov };
          }
        }
      }
    }
  }

  return best || { position, target, fov };
}

/**
 * Compute camera position, target, and vertical FOV from `camera` block.
 */
export function cameraSide(position, spec, castMap, setSpec) {
  const from = spec?.from;
  const requestedSide = ['front', 'behind', 'left', 'right'].find((key) => typeof from?.[key] === 'string');
  const subject = castMap.get(from?.[requestedSide]);
  if (Array.isArray(from?.position) || !subject) return { side: 'free' };
  if (String(spec.shot).toLowerCase() === 'pov' || spec.side_intent === 'pov') return { side: requestedSide, requestedSide };

  const yaw = ['camera', 'away_from_camera'].includes(subject.spec?.facing?.toward)
    ? (subject.baseYaw ?? subject.yaw)
    : (subject.yaw ?? subject.baseYaw);
  const angle = (yaw || 0) * DEG2RAD;
  const x = position.x - subject.position.x;
  const z = position.z - subject.position.z;
  const forward = -x * Math.sin(angle) - z * Math.cos(angle);
  const right = x * Math.cos(angle) - z * Math.sin(angle);
  const side = Math.abs(forward) >= Math.abs(right)
    ? (forward >= 0 ? 'front' : 'behind')
    : (right >= 0 ? 'right' : 'left');
  return {
    side,
    requestedSide,
    ...(side !== requestedSide ? {
      sideAdjustment: setSpec?.interior && setSpec.id !== 'set.car_interior' ? 'inside_room' : 'framing',
    } : {}),
  };
}

export function cameraOpening(setSpec, id) {
  const opening = setSpec?.openings?.find((entry) => entry.id === id);
  if (opening || setSpec?.id !== 'set.car_interior' || id !== 'passenger_window') return opening;
  const driverWindow = setSpec.openings?.find((entry) => entry.id === 'driver_window');
  if (!driverWindow?.position || !driverWindow.through_dir) return null;
  const mirror = ([x, y, z]) => [-x, y, z];
  return {
    ...driverWindow,
    id,
    wall: 'wall_right',
    position: mirror(driverWindow.position),
    through_dir: mirror(driverWindow.through_dir),
  };
}

export function resolveCamera(cameraSpec, castMap, setSpec, options = {}) {
  const safeCastMap = castMap instanceof Map ? castMap : new Map();
  const width = options.width || 1024;
  const height = options.height || 576;
  const aspect = width / height;
  const applyFramingFixes = options.applyFramingFixes !== false;

  const spec = (cameraSpec && typeof cameraSpec === 'object' && !Array.isArray(cameraSpec)) ? cameraSpec : {};
  const from = (spec.from && typeof spec.from === 'object' && !Array.isArray(spec.from)) ? spec.from : {};
  const dirKey = ['behind', 'front', 'left', 'right'].find((k) => typeof from[k] === 'string' && from[k]);
  const anchorSubject = dirKey ? safeCastMap.get(from[dirKey]) : null;
  const isThrough = Boolean(
    anchorSubject && anchorSubject.spec?.facing?.through && dirKey === 'behind'
  );
  const isAtDoor = Boolean(
    anchorSubject && anchorSubject.spec?.at?.spot === 'door' && dirKey === 'behind'
  );

  const isPinned = Boolean(spec.pinned);
  const preset = shotPreset(spec.shot, isThrough, isAtDoor, applyFramingFixes);
  const baseLens = (typeof spec.lens_mm === 'number' && Number.isFinite(spec.lens_mm) && spec.lens_mm > 0)
    ? spec.lens_mm
    : 28;
  let fov = resolveCameraFovDeg(baseLens, spec.shot, {
    pinned: isPinned,
    isThrough,
    isAtDoor,
    applyFramingFixes,
  });

  const lookAt = spec.look_at ?? spec.target;
  const target = resolveLookAtPoint(lookAt, safeCastMap, setSpec);
  if (spec.vantage && !lookAt && safeCastMap.size === 0) target.y = 0.9;
  const shotLower = String(spec.shot || 'wide').toLowerCase().trim();
  if (spec.side_intent === 'pov' && anchorSubject && !Array.isArray(from.position)) {
    const eye = anchorSubject.eyeCenterWorld || anchorSubject.headWorld;
    if (eye) {
      const yaw = (anchorSubject.yaw ?? anchorSubject.baseYaw ?? 0) * DEG2RAD;
      const forward = new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw));
      const position = eye.clone().addScaledVector(forward, 0.055);
      if (setSpec?.interior) position.copy(clampInsideRoom(position, setSpec, 0.03, true));
      if (typeof lookAt === 'string' && lookAt.startsWith('spot:')) {
        const opening = setSpec?.openings?.find((entry) => entry.id === lookAt.slice(5));
        if (opening?.position) target.set(...opening.position);
      } else if (!lookAt || lookAt === `${anchorSubject.id}.head`) {
        target.copy(position).addScaledVector(forward, 4);
      }
      const through = setSpec?.openings?.find((entry) => entry.id === spec.through_opening);
      if (!isPinned && through?.position) {
        const [x, y, z] = through.position;
        const openingCenter = new THREE.Vector3(x, y < 0.3 ? y + 1.35 : y, z);
        const aim = target.clone().sub(position).normalize();
        const toOpening = openingCenter.clone().sub(position);
        if (toOpening.dot(aim) > 0.05) {
          const distance = target.distanceTo(position);
          const openingDir = toOpening.normalize();
          const angle = aim.angleTo(openingDir) * RAD2DEG;
          aim.lerp(openingDir, 0.4).normalize();
          target.copy(position).addScaledVector(aim, distance);
          fov = Math.min(76, Math.max(fov, angle * 1.35 + 12));
        }
      }
      return { position, target, fov, lens_mm: round2(fovDegToLensMm(fov)),
        ...cameraSide(position, spec, safeCastMap, setSpec) };
    }
  }

  const openingInfo = isThrough ? resolveOpeningInfo(anchorSubject, setSpec) : null;
  if (!isPinned && isThrough && ['wide', 'medium', 'over the shoulder'].includes(shotLower)) {
    if (openingInfo) {
      target.lerp(openingInfo.center, applyFramingFixes ? 0.42 : 0.28);
    }
  }

  let position = new THREE.Vector3(0, 1.4, 2.2);
  if (Array.isArray(from.position) && from.position.length >= 3) {
    position.set(finiteOr(from.position[0]), finiteOr(from.position[1], 1.4), finiteOr(from.position[2], 2.2));
  } else if (dirKey && anchorSubject) {
    const rawDist = (typeof from.distance === 'number' && Number.isFinite(from.distance)) ? from.distance : 2.6;
    const baseDist = rawDist * preset.distScale;
    const facing = anchorSubject.spec?.facing || {};
    const yawDeg =
      ['camera', 'away_from_camera'].includes(facing.toward)
        ? (anchorSubject.baseYaw ?? anchorSubject.yaw)
        : (anchorSubject.yaw ?? anchorSubject.baseYaw);
    const forward = new THREE.Vector3(0, 0, -1).applyAxisAngle(WORLD_UP, yawDeg * DEG2RAD);
    const right = new THREE.Vector3(1, 0, 0).applyAxisAngle(WORLD_UP, yawDeg * DEG2RAD);

    let dirVec;
    if (dirKey === 'behind') {
      const hasRightHold = Boolean(anchorSubject.spec?.hold?.right || anchorSubject.spec?.hold?.both);
      const azDeg = (!isThrough && !isAtDoor && shotLower === 'wide' && hasRightHold)
        ? 54
        : preset.behindAzimuthDeg;
      const az = azDeg * DEG2RAD;
      dirVec = forward.clone().negate().multiplyScalar(Math.cos(az)).addScaledVector(right, Math.sin(az));
    } else if (dirKey === 'front') {
      const az = 12 * DEG2RAD;
      dirVec = forward.clone().multiplyScalar(Math.cos(az)).addScaledVector(right, Math.sin(az));
    } else if (dirKey === 'left') {
      dirVec = right.clone().negate();
    } else {
      dirVec = right.clone();
    }

    const heightMode = from.height || 'eye';
    const eyeY = anchorSubject.headWorld
      ? anchorSubject.headWorld.y
      : anchorSubject.position.y + (anchorSubject.eyeHeight || 1.2);
    let camY = eyeY;
    if (heightMode === 'low') {
      camY = anchorSubject.position.y + 0.55;
    } else if (heightMode === 'high') {
      const high = spec.verify_visibility
        ? (setSpec?.interior ? Math.max(1.2, (setSpec.size?.[1] || 2.7) - 0.27) : 3.55) : 2.05;
      camY = anchorSubject.position.y + high;
    } else if (isThrough && (shotLower === 'wide' || shotLower === 'over the shoulder')) {
      camY = Math.max(eyeY + (applyFramingFixes ? 0.14 : 0.24), anchorSubject.position.y + 1.32);
    } else if (shotLower === 'wide' || shotLower === 'extreme wide') {
      camY = Math.max(eyeY + 0.1, anchorSubject.position.y + 1.38);
    }

    if (shotLower === 'pov' || spec.side_intent === 'pov') {
      const eye = spec.side_intent === 'pov' && anchorSubject.headWorld ? anchorSubject.headWorld : target;
      position = eye.clone().addScaledVector(forward, 0.15);
      if (spec.side_intent === 'pov') {
        if (lookAt == null || lookAt === `${anchorSubject.id}.head`) target.copy(position).addScaledVector(forward, 4.0);
      } else if (!isPinned) {
        target.copy(position).addScaledVector(forward, 4.0).add(new THREE.Vector3(0, -1.2, 0));
      }
    } else {
      const isTight =
        shotLower === 'close-up' || shotLower === 'extreme close-up' || shotLower === 'medium close-up';
      const anchor = isTight
        ? target
        : new THREE.Vector3(anchorSubject.position.x, camY, anchorSubject.position.z);
      position = anchor.clone().addScaledVector(dirVec, baseDist);
      position.y = camY;
    }

    // Framing fix 1: Over-the-shoulder separation (foreground head in side third, overlap < 20%).
    if (!isPinned && applyFramingFixes && shotLower === 'over the shoulder' && dirKey === 'behind') {
      let bgEntry = null;
      if (typeof spec.look_at === 'string' && !spec.look_at.startsWith('spot:')) {
        const cid = spec.look_at.split('.')[0];
        if (safeCastMap.has(cid) && cid !== anchorSubject.id) {
          bgEntry = safeCastMap.get(cid);
        }
      }
      if (bgEntry) {
        // Use shoulder/eye height for standing foreground OTS so camera clears knees/legs.
        const fgPose = String(anchorSubject.spec?.pose || '');
        const otsCamY = (!LOW_POSES.has(fgPose) && !SIT_LOW_POSES.has(fgPose) && heightMode === 'low')
          ? Math.max(eyeY - 0.10, anchorSubject.position.y + 1.15)
          : camY;
        const ots = solveOverTheShoulder({
          fgEntry: anchorSubject,
          bgEntry,
          camY: otsCamY,
          baseLens,
          setSpec,
          aspect,
          allCast: Array.from(safeCastMap.values()),
          exactSide: spec.side_intent === 'over_shoulder',
        });
        if (ots) {
          position.copy(ots.position);
          target.copy(ots.target);
          fov = ots.fov;
        }
      }
    }

    // Two-shot framing: when camera is from left/right (or behind in medium) targeting another cast member,
    // aim between both cast members so the anchor cast member stays inside the frustum.
    if (
      !isPinned &&
      applyFramingFixes &&
      (dirKey === 'left' || dirKey === 'right' || (dirKey === 'behind' && shotLower === 'medium')) &&
      typeof spec.look_at === 'string' &&
      !spec.look_at.startsWith('spot:')
    ) {
      const cid = spec.look_at.split('.')[0];
      const otherEntry = safeCastMap.get(cid);
      if (otherEntry && otherEntry.id !== anchorSubject.id) {
        const subHead = anchorSubject.headWorld || anchorSubject.position.clone().add(new THREE.Vector3(0, 1.4, 0));
        target.lerp(subHead, 0.45);
        if (dirKey === 'behind' && shotLower === 'medium') {
          fov = Math.max(fov, 44);
        }
      }
    }

    // Framing fix 2: Keep behind-subject at >= 35% of frame height in wide/extreme wide shots,
    // keep interior through-opening cameras inside the room, and fit opening corners in frame.
    if (!isPinned && applyFramingFixes && dirKey === 'behind' && (shotLower === 'wide' || shotLower === 'extreme wide')) {
      if (isThrough && setSpec?.interior) {
        position = clampInsideRoom(position, setSpec, 0.30);
      }

      const subBox = estimateCastBox(anchorSubject);
      const testCam = new THREE.PerspectiveCamera(fov, aspect, 0.05, 60);
      for (let iter = 0; iter < 8; iter++) {
        testCam.fov = fov;
        testCam.updateProjectionMatrix();
        testCam.position.copy(position);
        testCam.lookAt(target);
        testCam.updateMatrixWorld(true);
        const scr = projectBoxNdc(subBox, testCam);
        const clampedMinY = Math.max(-1, scr.minY);
        const clampedMaxY = Math.min(1, scr.maxY);
        const fracH = Math.max(0, (clampedMaxY - clampedMinY) * 0.5);
        if (gridScore(fracH) >= gridScore(0.38)) {
          break;
        }
        const subCenter = subBox.getCenter(new THREE.Vector3());
        const d = position.distanceTo(subCenter);
        if (gridPos(d) > gridPos(1.35)) {
          position.lerp(subCenter, 0.18);
          position.y = Math.max(camY, position.y);
        } else {
          fov = Math.max(24, fov - 4);
        }
      }

      // Ensure whole opening fits inside frame for through-window/door shots.
      if (isThrough && openingInfo?.corners?.length) {
        for (let iter = 0; iter < 8; iter++) {
          testCam.fov = fov;
          testCam.updateProjectionMatrix();
          testCam.position.copy(position);
          testCam.lookAt(target);
          testCam.updateMatrixWorld(true);
          let clipped = false;
          for (const c of openingInfo.corners) {
            const p = c.clone().project(testCam);
            if (gridScore(Math.abs(p.x)) > gridScore(0.94) || gridScore(Math.abs(p.y)) > gridScore(0.94)) {
              clipped = true;
              break;
            }
          }
          if (!clipped) break;
          target.lerp(openingInfo.center, 0.25);
          fov = Math.min(62, fov + 2.5);
        }
      }
    }
  }

  if (!isPinned && applyFramingFixes && setSpec?.interior && setSpec.id !== 'set.car_interior' && !Array.isArray(from.position)) {
    const preClamp = position.clone();
    position = clampInsideRoom(position, setSpec, spec.side_intent === 'over_shoulder' ? 0.08 : 0.28);
    const clampAmt = preClamp.distanceTo(position);
    if (dirKey && anchorSubject && shotLower !== 'over the shoulder' && shotLower !== 'pov') {
      const baseDist = Math.max(0.85, (from.distance ?? 2.6) * preset.distScale);
      const anchorPos = anchorSubject.position;
      const horizDist = Math.hypot(position.x - anchorPos.x, position.z - anchorPos.z);
      const nearBackbar = setSpec.id === 'set.bar' && gridPos(position.z) < gridPos(-2.3);
      const sideClamped = (dirKey === 'left' || dirKey === 'right') && gridPos(clampAmt) > gridPos(0.25);
      if (gridPos(horizDist) < gridPos(Math.min(1.15, baseDist * 0.72)) || nearBackbar || sideClamped) {
        const origOffset = preClamp.clone().sub(anchorPos);
        origOffset.y = 0;
        const unit = gridPos(origOffset.length()) > gridPos(0.01) ? origOffset.normalize() : new THREE.Vector3(0, 0, 1);
        const tryAngles = (dirKey === 'left' || dirKey === 'right')
          ? [180, 150, -150, 120, -120, 90, -90]
          : [180, 150, -150, 120, -120, 90, -90, 60, -60];
        let bestAlt = null;
        let bestScoreAlt = -Infinity;
        for (const aDeg of tryAngles) {
          const rot = unit.clone().applyAxisAngle(WORLD_UP, aDeg * DEG2RAD);
          const rawCand = new THREE.Vector3(anchorPos.x + rot.x * baseDist, position.y, anchorPos.z + rot.z * baseDist);
          const cand = clampInsideRoom(rawCand, setSpec, 0.28);
          if (setSpec.id === 'set.bar' && gridPos(cand.z) < gridPos(-2.1)) continue;
          if (spec.frame_action && isThrough && gridPos(cand.clone().sub(anchorPos).dot(
            new THREE.Vector3(0, 0, -1).applyAxisAngle(WORLD_UP, (anchorSubject.yaw ?? anchorSubject.baseYaw ?? 0) * DEG2RAD)
          )) >= gridPos(-0.05)) continue;
          const hd = Math.hypot(cand.x - anchorPos.x, cand.z - anchorPos.z);
          const cAmt = rawCand.distanceTo(cand);
          const scoreAlt = hd - cAmt * 1.5;
          if (gridScore(scoreAlt) > gridScore(bestScoreAlt)) {
            bestScoreAlt = scoreAlt;
            bestAlt = cand;
          }
        }
        const curScore = horizDist - clampAmt * 1.5;
        if (bestAlt && (nearBackbar || gridScore(bestScoreAlt) > gridScore(curScore + 0.15))) {
          position.copy(bestAlt);
        }
      }
    }
  }

  if (!isPinned && applyFramingFixes && !Array.isArray(from.position)) {
    const enforced = enforceFramingRequirements({
      position,
      target,
      fov,
      aspect,
      castMap: safeCastMap,
      setSpec,
      spec,
      anchorSubject,
    });
    position.copy(enforced.position);
    target.copy(enforced.target);
    fov = enforced.fov;
  }

  if (!isPinned) {
    const opening = cameraOpening(setSpec, spec.outside_opening);
    if (opening?.position && opening.through_dir) {
      const center = new THREE.Vector3(...opening.position);
      const direction = new THREE.Vector3(...opening.through_dir);
      const isVehicle = setSpec.id === 'set.car_interior';
      if (center.y < 0.3) center.y += 1.35;
      position.copy(center).addScaledVector(direction, isVehicle ? 1.05 : 1.55);
      position.y = Math.max(1.0, position.y);
      target.lerp(center, isVehicle ? 0.25 : 0.65);
      fov = Math.max(isVehicle ? 43 : 50, fov);
    } else if (spec.inside_vehicle && setSpec?.id === 'set.car_interior') {
      position.copy(clampInsideRoom(position, setSpec, 0.12, true));
      if (shotLower !== 'pov' && spec.side_intent !== 'pov') fov = Math.max(55, fov);
    }
  }

  if (spec.verify_visibility && !isPinned && setSpec?.interior &&
      !spec.outside_opening && !spec.vantage_opening) {
    position.copy(clampInsideRoom(position, setSpec, 0.14, true));
  }

  if (spec.frame_action && !isPinned && !setSpec?.interior && !spec.vantage_opening) {
    // Exterior locations with building facades still define which side is outdoors.
    position.copy(clampInsideRoom(position, { ...setSpec, interior: true }, 0.06));
  }
  if (!isPinned && applyFramingFixes && anchorSubject &&
      !Array.isArray(from.position) && ['wide', 'extreme wide', 'medium'].includes(shotLower)) {
    fov = frameBackFacingSubject(position, target, fov, aspect, anchorSubject, safeCastMap, shotLower);
  }
  return { position, target, fov, lens_mm: round2(fovDegToLensMm(fov)),
    ...cameraSide(position, spec, safeCastMap, setSpec) };
}

// A small back-facing silhouette is easy to misread in wide panels. Tighten the
// lens without moving the camera across the action or overriding a pinned view.
function frameBackFacingSubject(position, target, fov, aspect, subject, castMap, shot) {
  const yaw = (subject.yaw ?? subject.baseYaw ?? 0) * DEG2RAD;
  const toCamera = position.clone().sub(subject.position).setY(0).normalize();
  const forward = new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw));
  const facing = subject.spec?.facing?.toward;
  if (facing === 'camera' ||
      (facing !== 'away_from_camera' && gridScore(toCamera.dot(forward)) > gridScore(-0.7))) return fov;

  const camera = new THREE.PerspectiveCamera(fov, aspect, 0.05, 60);
  camera.position.copy(position);
  camera.lookAt(target);
  camera.updateMatrixWorld(true);
  const box = estimateCastBox(subject);
  const screen = projectBoxNdc(box, camera);
  const height = (screen.maxY - screen.minY) / 2;
  const minimumHeight = 0.52;
  if (screen.inFront < 8 || gridScore(height) >= gridScore(minimumHeight)) return fov;

  const cast = [...castMap.values()];
  const primary = new Set([subject.id]);
  const desired = 2 * Math.atan(Math.tan(fov * DEG2RAD / 2) * height / minimumHeight) * RAD2DEG;
  const narrowest = Math.max(22, desired);
  for (const fraction of [1, 0.75, 0.5, 0.25]) {
    const candidate = fov + (narrowest - fov) * fraction;
    if (gridAngle(candidate) >= gridAngle(fov)) continue;
    camera.fov = candidate;
    camera.updateProjectionMatrix();
    if (isFramingSatisfied(camera, cast, shot, primary, null, true)) return candidate;
  }
  return fov;
}

export { clampInsideRoom };

/**
 * Hide any wall group that lies between the camera and any cast member.
 */
export function hideOccludingWalls(camera, castEntries, walls) {
  const raycaster = new THREE.Raycaster();
  const hiddenWallIds = [];
  const hasDoorwayCast = castEntries.some((c) => c.spec?.at?.spot === 'door' || c.spec?.at?.spot === 'door_1');
  const roomSamples = hasDoorwayCast
    ? []
    : [
        new THREE.Vector3(-1.4, 0.9, -0.4),
        new THREE.Vector3(1.4, 0.9, -0.4),
        new THREE.Vector3(0, 0.9, 0),
      ];

  for (const wallGroup of walls.values()) {
    wallGroup.visible = true;
  }
  camera.updateMatrixWorld(true);

  for (const [wallId, wallGroup] of walls.entries()) {
    if (wallGroup.userData.wallNormal && wallGroup.userData.wallCenter) {
      const n = wallGroup.userData.wallNormal;
      const c = wallGroup.userData.wallCenter;
      const dot =
        (camera.position.x - c[0]) * n[0] +
        (camera.position.y - c[1]) * n[1] +
        (camera.position.z - c[2]) * n[2];
      if (gridPos(dot) < gridPos(-0.05)) {
        wallGroup.visible = false;
        hiddenWallIds.push(wallId);
      }
      continue;
    }

    const wallMeshes = [];
    wallGroup.traverse((obj) => {
      if (obj.isMesh && !obj.userData.isOutline) {
        wallMeshes.push(obj);
      }
    });
    if (!wallMeshes.length) continue;

    let blocksCast = false;
    const testPoints = [];
    for (const cast of castEntries) {
      if (cast.headWorld) testPoints.push(cast.headWorld);
      if (cast.chestWorld) testPoints.push(cast.chestWorld);
      if (cast.hipsWorld) testPoints.push(cast.hipsWorld);
    }
    if (wallId !== 'north' && wallId !== 'wall_north') {
      testPoints.push(...roomSamples);
    }

    for (const pt of testPoints) {
      if (blocksCast) break;
      const dir = pt.clone().sub(camera.position);
      const dist = dir.length();
      if (gridPos(dist) < gridPos(1e-4)) continue;
      dir.normalize();
      raycaster.set(camera.position, dir);
      raycaster.near = 0.02;
      raycaster.far = dist - 0.059;
      const hits = raycaster.intersectObjects(wallMeshes, false);
      if (hits.some((h) => gridPos(h.distance) >= gridPos(0.02) && gridPos(h.distance) <= gridPos(dist - 0.06))) {
        blocksCast = true;
        break;
      }
    }

    if (blocksCast) {
      wallGroup.visible = false;
      hiddenWallIds.push(wallId);
    }
  }

  return hiddenWallIds;
}
