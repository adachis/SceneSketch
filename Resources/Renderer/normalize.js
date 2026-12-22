const MAX_COORD = 1e4;

function isPlainObject(v) {
  return Boolean(v) && typeof v === 'object' && !Array.isArray(v) && Object.prototype.toString.call(v) === '[object Object]';
}

function asList(value) {
  if (Array.isArray(value)) return value;
  return isPlainObject(value) ? [value] : [];
}

export function sceneObjectList(value) {
  return asList(value).filter(isPlainObject);
}

function ownProp(obj, key) {
  return Object.prototype.hasOwnProperty.call(obj, key) ? obj[key] : undefined;
}

function toFiniteNumber(v, clampAbs = null) {
  let n;
  if (typeof v === 'number') {
    n = v;
  } else if (typeof v === 'string' && v.trim() !== '') {
    n = Number(v);
  } else {
    return null;
  }
  if (!Number.isFinite(n)) return null;
  if (clampAbs !== null) {
    return Math.max(-clampAbs, Math.min(clampAbs, n));
  }
  return n;
}

function toVec3(v, clampAbs = MAX_COORD) {
  if (!Array.isArray(v) || v.length < 3) return null;
  const x = toFiniteNumber(v[0], clampAbs);
  const y = toFiniteNumber(v[1], clampAbs);
  const z = toFiniteNumber(v[2], clampAbs);
  return [x ?? 0, y ?? 0, z ?? 0];
}

function normalizeSet(rawSet, warnings) {
  if (!isPlainObject(rawSet)) {
    if (rawSet !== undefined && rawSet !== null) {
      warnings.push('Invalid set block; using default set');
    }
    return {};
  }
  const out = {};
  const id = ownProp(rawSet, 'id');
  if (id !== undefined) {
    if (typeof id === 'string' && id.trim()) {
      out.id = id;
    } else {
      warnings.push('Invalid set.id; using default set');
    }
  }
  const time = ownProp(rawSet, 'time');
  if (typeof time === 'string') {
    out.time = time;
  }
  const lights = ownProp(rawSet, 'lights');
  if (typeof lights === 'string') {
    out.lights = lights;
  }
  return out;
}

function normalizeAt(rawAt) {
  if (!isPlainObject(rawAt)) return {};
  const out = {};
  const spot = ownProp(rawAt, 'spot');
  if (typeof spot === 'string' && spot.trim()) {
    out.spot = spot;
  }
  const side = ownProp(rawAt, 'side');
  if (typeof side === 'string' && side.trim()) {
    out.side = side;
  }
  const rawPos = ownProp(rawAt, 'position');
  if (rawPos !== undefined) {
    const pos = toVec3(rawPos, MAX_COORD);
    if (pos) out.position = pos;
  }
  const rawOff = ownProp(rawAt, 'offset');
  if (rawOff !== undefined) {
    const off = toVec3(rawOff, MAX_COORD);
    if (off) out.offset = off;
  }
  const support = ownProp(rawAt, 'support_y');
  if (typeof support === 'number' && Number.isFinite(support) && out.spot) out.support_y = support;
  return out;
}

function normalizeFacing(rawFacing) {
  if (!isPlainObject(rawFacing)) return {};
  const out = {};
  const toward = ownProp(rawFacing, 'toward');
  if (typeof toward === 'string' && toward.trim()) {
    out.toward = toward;
  }
  const rawYaw = ownProp(rawFacing, 'yaw');
  if (rawYaw !== undefined) {
    const yaw = toFiniteNumber(rawYaw, 1e6);
    if (yaw !== null) out.yaw = yaw;
  }
  const through = ownProp(rawFacing, 'through');
  if (through !== undefined) {
    out.through = Boolean(through);
  }
  return out;
}

function normalizeHold(rawHold) {
  if (!isPlainObject(rawHold)) return {};
  const out = {};
  for (const key of ['both', 'right', 'left']) {
    const val = ownProp(rawHold, key);
    if (typeof val === 'string' && val.trim()) {
      out[key] = val;
    }
  }
  return out;
}

function normalizeLook(rawLook, warnings, memberId) {
  if (!isPlainObject(rawLook)) {
    if (rawLook !== undefined && rawLook !== null) {
      warnings.push(`Cast "${memberId}" had invalid look; using defaults`);
    }
    return {};
  }
  const out = {};
  const rawAge = ownProp(rawLook, 'age');
  if (rawAge !== undefined) {
    const age = toFiniteNumber(rawAge, 1e6);
    if (age === null) {
      warnings.push(`Cast "${memberId}" had non-finite age; using default`);
    } else {
      out.age = age;
    }
  }
  const rawLines = ownProp(rawLook, 'lines');
  if (rawLines !== undefined) {
    const lines = toFiniteNumber(rawLines, 1e6);
    if (lines !== null) {
      out.lines = lines;
    }
  }
  for (const key of ['sex', 'build', 'skin', 'gray', 'outfit']) {
    const val = ownProp(rawLook, key);
    if (typeof val === 'string') {
      out[key] = val;
    }
  }
  const rawHair = ownProp(rawLook, 'hair');
  if (rawHair !== undefined) {
    if (rawHair === null) {
      out.hair = null;
    } else if (typeof rawHair === 'string') {
      out.hair = rawHair;
    } else if (isPlainObject(rawHair)) {
      const hairObj = {};
      const style = ownProp(rawHair, 'style');
      const color = ownProp(rawHair, 'color');
      if (typeof style === 'string') hairObj.style = style;
      if (typeof color === 'string') hairObj.color = color;
      out.hair = hairObj;
    }
  }
  const glasses = ownProp(rawLook, 'glasses');
  if (glasses === null || typeof glasses === 'boolean' || typeof glasses === 'string') {
    out.glasses = glasses;
  }
  const beard = ownProp(rawLook, 'beard');
  if (beard === null || typeof beard === 'string') {
    out.beard = beard;
  }
  return out;
}

function normalizeCamera(rawCam, warnings) {
  if (!isPlainObject(rawCam)) {
    if (rawCam !== undefined && rawCam !== null) {
      warnings.push('Invalid camera block; using defaults');
    }
    return undefined;
  }
  const out = {};
  const shot = ownProp(rawCam, 'shot');
  if (typeof shot === 'string') {
    out.shot = shot;
  }
  const rawLens = ownProp(rawCam, 'lens_mm');
  if (rawLens !== undefined) {
    const lens = toFiniteNumber(rawLens, 1e4);
    if (lens === null || lens <= 0) {
      warnings.push('Invalid camera.lens_mm; using default');
    } else {
      out.lens_mm = lens;
    }
  }
  const pinned = ownProp(rawCam, 'pinned');
  if (pinned !== undefined) {
    out.pinned = Boolean(pinned);
  }
  const sideIntent = ownProp(rawCam, 'side_intent');
  if (sideIntent === 'pov' || sideIntent === 'over_shoulder') out.side_intent = sideIntent;
  if (ownProp(rawCam, 'frame_action') === true) out.frame_action = true;
  if (ownProp(rawCam, 'readable_cast') === true) out.readable_cast = true;
  if (ownProp(rawCam, 'geometry_clearance') === true) out.geometry_clearance = true;
  if (ownProp(rawCam, 'verify_visibility') === true) out.verify_visibility = true;
  if (ownProp(rawCam, 'show_environment') === true) out.show_environment = true;
  if (ownProp(rawCam, 'prefer_visible_faces') === true) out.prefer_visible_faces = true;
  for (const key of ['vantage', 'vantage_opening', 'tight_subject']) {
    const value = ownProp(rawCam, key);
    if (typeof value === 'string' && value) out[key] = value;
  }
  for (const key of ['required_furniture', 'required_props', 'required_route']) {
    const value = ownProp(rawCam, key);
    if (Array.isArray(value)) out[key] = value.filter((id) => typeof id === 'string' && id);
  }
  if (ownProp(rawCam, 'inside_vehicle') === true) out.inside_vehicle = true;
  const throughOpening = ownProp(rawCam, 'through_opening');
  if (typeof throughOpening === 'string' && throughOpening) out.through_opening = throughOpening;
  const outsideOpening = ownProp(rawCam, 'outside_opening');
  if (typeof outsideOpening === 'string' && outsideOpening) out.outside_opening = outsideOpening;
  const rawLookAt = ownProp(rawCam, 'look_at') ?? ownProp(rawCam, 'target');
  if (rawLookAt !== undefined) {
    if (typeof rawLookAt === 'string') {
      out.look_at = rawLookAt;
    } else {
      const vec = toVec3(rawLookAt, MAX_COORD);
      if (vec) {
        out.look_at = vec;
      }
    }
  }
  const rawFrom = ownProp(rawCam, 'from');
  if (isPlainObject(rawFrom)) {
    const from = {};
    for (const dirKey of ['behind', 'front', 'left', 'right']) {
      const val = ownProp(rawFrom, dirKey);
      if (typeof val === 'string' && val.trim()) {
        from[dirKey] = val;
      }
    }
    const height = ownProp(rawFrom, 'height');
    if (typeof height === 'string' && height.trim()) {
      from.height = height;
    }
    const rawDist = ownProp(rawFrom, 'distance');
    if (rawDist !== undefined) {
      const dist = toFiniteNumber(rawDist, MAX_COORD);
      if (dist !== null && dist >= 0) {
        from.distance = dist;
      }
    }
    const rawPos = ownProp(rawFrom, 'position');
    if (rawPos !== undefined) {
      const pos = toVec3(rawPos, MAX_COORD);
      if (pos) from.position = pos;
    }
    out.from = from;
  }
  return out;
}

function nextAvailableId(baseId, reservedIds) {
  let suffix = 2;
  while (reservedIds.has(`${baseId}-${suffix}`)) {
    suffix++;
  }
  const nextId = `${baseId}-${suffix}`;
  reservedIds.add(nextId);
  return nextId;
}

/**
 * Determine if a Three.js mesh should be treated as transparent or glass (skipped by picking/occlusion).
 */
export function isTransparentOrGlassMesh(obj) {
  if (!obj || !obj.isMesh) return false;
  const n = (obj.name || '').toLowerCase();
  if (n.includes('glass') || n.includes('ceiling')) return true;
  const mats = Array.isArray(obj.material) ? obj.material : (obj.material ? [obj.material] : []);
  for (const m of mats) {
    if (!m) continue;
    const mn = (m.name || '').toLowerCase();
    if (mn.includes('glass') || m.transparent) return true;
  }
  return false;
}

/**
 * Look up the underlying catalog prop ID when a duplicate prop was renamed to `<id>-2`, `<id>-3`, etc.
 */
export function resolvePropCatalogId(propId, propsById, propCatalogIds = null) {
  if (propCatalogIds && propCatalogIds.has(propId)) {
    return propCatalogIds.get(propId);
  }
  if (propsById && propsById.has(propId)) {
    return propId;
  }
  if (typeof propId === 'string' && propsById) {
    const stripped = propId.replace(/-\d+$/, '');
    if (stripped !== propId && propsById.has(stripped)) {
      return stripped;
    }
  }
  return propId;
}

/**
 * Validate, coerce, and deduplicate a scene object so downstream rendering and editing never throw.
 */
export function normalizeScene(sceneInput, warnings = [], propCatalogIds = null) {
  let rawRoot;
  if (!isPlainObject(sceneInput)) {
    if (sceneInput !== undefined && sceneInput !== null) {
      warnings.push('Invalid scene input; using empty scene');
    }
    rawRoot = {};
  } else {
    rawRoot = sceneInput;
  }

  // Normalize cast
  const castValue = ownProp(rawRoot, 'cast');
  const rawCast = asList(castValue);
  if (castValue != null && !Array.isArray(castValue) && !rawCast.length) {
    warnings.push('Coerced non-object cast to []');
  }
  const reservedCastIds = new Set();
  for (let i = 0; i < rawCast.length; i++) {
    const rawMember = rawCast[i];
    if (!isPlainObject(rawMember)) continue;
    const rawId = ownProp(rawMember, 'id');
    if (typeof rawId === 'string' && rawId.trim()) {
      reservedCastIds.add(rawId);
    } else if (typeof rawId === 'number' && Number.isFinite(rawId)) {
      reservedCastIds.add(String(rawId));
    }
  }
  const seenCastIds = new Set();
  const normalizedCast = [];
  for (let i = 0; i < rawCast.length; i++) {
    const rawMember = rawCast[i];
    if (!isPlainObject(rawMember)) {
      warnings.push(`Dropped non-object cast entry at index ${i}`);
      continue;
    }
    const rawId = ownProp(rawMember, 'id');
    let baseId;
    let hasExplicitId = true;
    if (typeof rawId === 'string' && rawId.trim()) {
      baseId = rawId;
    } else if (typeof rawId === 'number' && Number.isFinite(rawId)) {
      baseId = String(rawId);
    } else {
      hasExplicitId = false;
      baseId = `cast-${i + 1}`;
      warnings.push(`Cast entry at index ${i} missing id; assigned "${baseId}"`);
    }
    let uniqueId;
    if (hasExplicitId) {
      if (!seenCastIds.has(baseId)) {
        seenCastIds.add(baseId);
        reservedCastIds.add(baseId);
        uniqueId = baseId;
      } else {
        uniqueId = nextAvailableId(baseId, reservedCastIds);
        warnings.push(`Duplicate cast id "${baseId}" renamed to "${uniqueId}"`);
      }
    } else if (!reservedCastIds.has(baseId)) {
      reservedCastIds.add(baseId);
      seenCastIds.add(baseId);
      uniqueId = baseId;
    } else {
      uniqueId = nextAvailableId(baseId, reservedCastIds);
    }

    const member = {
      id: uniqueId,
      look: normalizeLook(ownProp(rawMember, 'look'), warnings, uniqueId),
      at: normalizeAt(ownProp(rawMember, 'at')),
    };
    const rawFacing = ownProp(rawMember, 'facing');
    if (rawFacing !== undefined) {
      member.facing = normalizeFacing(rawFacing);
    }
    const rawHold = ownProp(rawMember, 'hold');
    if (rawHold !== undefined) {
      member.hold = normalizeHold(rawHold);
    }
    const rawPose = ownProp(rawMember, 'pose');
    if (typeof rawPose === 'string') {
      member.pose = rawPose;
    }
    const upperPose = ownProp(rawMember, 'upper_pose');
    if (upperPose === 'pose.look_back_shoulder' ||
        (upperPose === 'pose.carry_box' && member.hold?.both) ||
        (upperPose === 'pose.talk_phone' &&
          (member.hold?.right === 'prop.smartphone' || member.hold?.left === 'prop.smartphone')) ||
        (upperPose === 'pose.hold_flashlight' && member.hold?.right === 'prop.flashlight') ||
        (['pose.drink_cup', 'pose.eat_bite', 'pose.hold_out_give'].includes(upperPose) && member.hold?.right)) {
      member.upper_pose = upperPose;
    }
    const rawPinned = ownProp(rawMember, 'pinned');
    if (rawPinned !== undefined) {
      member.pinned = Boolean(rawPinned);
    }
    if (ownProp(rawMember, 'layout_lock') === true) member.layout_lock = true;
    const handContact = ownProp(rawMember, 'hand_contact');
    if (typeof handContact === 'string' && handContact !== uniqueId && reservedCastIds.has(handContact)) {
      member.hand_contact = handContact;
    }
    normalizedCast.push(member);
  }

  // Normalize props
  const propsValue = ownProp(rawRoot, 'props');
  const rawProps = asList(propsValue);
  if (propsValue != null && !Array.isArray(propsValue) && !rawProps.length) {
    warnings.push('Coerced non-object props to []');
  }
  const reservedPropIds = new Set();
  for (let i = 0; i < rawProps.length; i++) {
    const rawProp = rawProps[i];
    if (!isPlainObject(rawProp)) continue;
    const rawId = ownProp(rawProp, 'id');
    if (typeof rawId === 'string' && rawId.trim()) {
      reservedPropIds.add(rawId);
    }
  }
  const seenPropIds = new Set();
  const normalizedProps = [];
  for (let i = 0; i < rawProps.length; i++) {
    const rawProp = rawProps[i];
    if (!isPlainObject(rawProp)) {
      warnings.push(`Dropped non-object prop entry at index ${i}`);
      continue;
    }
    const origId = ownProp(rawProp, 'id');
    if (typeof origId !== 'string' || !origId.trim()) {
      warnings.push(`Dropped prop entry at index ${i} missing valid id`);
      continue;
    }
    let uniqueId;
    if (!seenPropIds.has(origId)) {
      seenPropIds.add(origId);
      reservedPropIds.add(origId);
      uniqueId = origId;
    } else {
      uniqueId = nextAvailableId(origId, reservedPropIds);
      warnings.push(`Duplicate prop id "${origId}" renamed to "${uniqueId}"`);
      if (propCatalogIds) {
        propCatalogIds.set(uniqueId, origId);
      }
    }
    const prop = {
      id: uniqueId,
      at: normalizeAt(ownProp(rawProp, 'at')),
    };
    const support = ownProp(rawProp, 'support');
    if (typeof support === 'string' && support.trim()) prop.support = support;
    const rawFacing = ownProp(rawProp, 'facing');
    if (rawFacing !== undefined) {
      prop.facing = normalizeFacing(rawFacing);
    }
    const rawYaw = ownProp(rawProp, 'yaw');
    if (rawYaw !== undefined) {
      const y = toFiniteNumber(rawYaw, 1e6);
      if (y !== null) prop.yaw = y;
    }
    const rawPinned = ownProp(rawProp, 'pinned');
    if (rawPinned !== undefined) {
      prop.pinned = Boolean(rawPinned);
    }
    normalizedProps.push(prop);
  }

  const out = {};
  const format = ownProp(rawRoot, 'format');
  if (typeof format === 'string') {
    out.format = format;
  }
  out.set = normalizeSet(ownProp(rawRoot, 'set'), warnings);
  out.cast = normalizedCast;
  out.props = normalizedProps;
  const rawCam = ownProp(rawRoot, 'camera');
  if (rawCam !== undefined) {
    const cam = normalizeCamera(rawCam, warnings);
    if (cam) out.camera = cam;
  }
  const shotType = ownProp(rawRoot, 'shot_type');
  if (typeof shotType === 'string') {
    out.shot_type = shotType;
  }
  const focus = ownProp(rawRoot, 'focus');
  if (typeof focus === 'string') {
    out.focus = focus;
  }
  return out;
}
