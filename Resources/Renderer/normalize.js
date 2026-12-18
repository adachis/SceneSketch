const MAX_COORD = 1e4;

function isPlainObject(v) {
  return Boolean(v) && typeof v === 'object' && !Array.isArray(v);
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

function normalizeAt(rawAt) {
  if (!isPlainObject(rawAt)) return {};
  const out = {};
  if (typeof rawAt.spot === 'string' && rawAt.spot.trim()) {
    out.spot = rawAt.spot;
  }
  if (typeof rawAt.side === 'string' && rawAt.side.trim()) {
    out.side = rawAt.side;
  }
  if (rawAt.position !== undefined) {
    const pos = toVec3(rawAt.position, MAX_COORD);
    if (pos) out.position = pos;
  }
  if (rawAt.offset !== undefined) {
    const off = toVec3(rawAt.offset, MAX_COORD);
    if (off) out.offset = off;
  }
  return out;
}

function normalizeFacing(rawFacing) {
  if (!isPlainObject(rawFacing)) return {};
  const out = {};
  if (typeof rawFacing.toward === 'string' && rawFacing.toward.trim()) {
    out.toward = rawFacing.toward;
  }
  if (rawFacing.yaw !== undefined) {
    const yaw = toFiniteNumber(rawFacing.yaw, 1e6);
    if (yaw !== null) out.yaw = yaw;
  }
  if (rawFacing.through !== undefined) {
    out.through = Boolean(rawFacing.through);
  }
  return out;
}

function normalizeHold(rawHold) {
  if (!isPlainObject(rawHold)) return {};
  const out = {};
  for (const key of ['both', 'right', 'left']) {
    if (typeof rawHold[key] === 'string' && rawHold[key].trim()) {
      out[key] = rawHold[key];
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
  const out = { ...rawLook };
  if (out.age !== undefined) {
    const age = toFiniteNumber(out.age, 1e6);
    if (age === null) {
      delete out.age;
      warnings.push(`Cast "${memberId}" had non-finite age; using default`);
    } else {
      out.age = age;
    }
  }
  if (out.lines !== undefined) {
    const lines = toFiniteNumber(out.lines, 1e6);
    if (lines === null) {
      delete out.lines;
    } else {
      out.lines = lines;
    }
  }
  for (const key of ['sex', 'build', 'skin', 'gray', 'outfit']) {
    if (out[key] !== undefined && typeof out[key] !== 'string') {
      delete out[key];
    }
  }
  if (out.hair !== undefined && out.hair !== null) {
    if (typeof out.hair === 'string') {
      // valid shorthand
    } else if (isPlainObject(out.hair)) {
      const hairObj = {};
      if (typeof out.hair.style === 'string') hairObj.style = out.hair.style;
      if (typeof out.hair.color === 'string') hairObj.color = out.hair.color;
      out.hair = hairObj;
    } else {
      delete out.hair;
    }
  }
  if (out.glasses !== undefined && out.glasses !== null && typeof out.glasses !== 'boolean' && typeof out.glasses !== 'string') {
    delete out.glasses;
  }
  if (out.beard !== undefined && out.beard !== null && typeof out.beard !== 'string') {
    delete out.beard;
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
  const out = { ...rawCam };
  if (out.shot !== undefined && typeof out.shot !== 'string') {
    delete out.shot;
  }
  if (out.lens_mm !== undefined) {
    const lens = toFiniteNumber(out.lens_mm, 1e4);
    if (lens === null || lens <= 0) {
      delete out.lens_mm;
      warnings.push('Invalid camera.lens_mm; using default');
    } else {
      out.lens_mm = lens;
    }
  }
  if (out.pinned !== undefined) {
    out.pinned = Boolean(out.pinned);
  }
  if (out.look_at !== undefined) {
    if (typeof out.look_at === 'string') {
      // valid
    } else {
      const vec = toVec3(out.look_at, MAX_COORD);
      if (vec) {
        out.look_at = vec;
      } else {
        delete out.look_at;
      }
    }
  }
  if (out.from !== undefined) {
    if (!isPlainObject(out.from)) {
      delete out.from;
    } else {
      const from = {};
      for (const dirKey of ['behind', 'front', 'left', 'right']) {
        if (typeof out.from[dirKey] === 'string' && out.from[dirKey].trim()) {
          from[dirKey] = out.from[dirKey];
        }
      }
      if (typeof out.from.height === 'string' && out.from.height.trim()) {
        from.height = out.from.height;
      }
      if (out.from.distance !== undefined) {
        const dist = toFiniteNumber(out.from.distance, MAX_COORD);
        if (dist !== null && dist >= 0) {
          from.distance = dist;
        }
      }
      if (out.from.position !== undefined) {
        const pos = toVec3(out.from.position, MAX_COORD);
        if (pos) from.position = pos;
      }
      out.from = from;
    }
  }
  return out;
}

function makeUniqueId(baseId, usedIds) {
  if (!usedIds.has(baseId)) {
    usedIds.add(baseId);
    return baseId;
  }
  let suffix = 2;
  while (usedIds.has(`${baseId}-${suffix}`)) {
    suffix++;
  }
  const nextId = `${baseId}-${suffix}`;
  usedIds.add(nextId);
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
  let cloned;
  if (!isPlainObject(sceneInput)) {
    if (sceneInput !== undefined && sceneInput !== null) {
      warnings.push('Invalid scene input; using empty scene');
    }
    cloned = {};
  } else {
    try {
      cloned = structuredClone(sceneInput);
    } catch {
      try {
        cloned = JSON.parse(JSON.stringify(sceneInput));
      } catch {
        cloned = {};
        warnings.push('Invalid scene input; using empty scene');
      }
    }
    if (!isPlainObject(cloned)) {
      cloned = {};
    }
  }

  // Normalize set
  if (!isPlainObject(cloned.set)) {
    if (cloned.set !== undefined && cloned.set !== null) {
      warnings.push('Invalid set block; using default set');
    }
    cloned.set = {};
  } else {
    if (cloned.set.id !== undefined && (typeof cloned.set.id !== 'string' || !cloned.set.id.trim())) {
      warnings.push('Invalid set.id; using default set');
      delete cloned.set.id;
    }
    if (cloned.set.time !== undefined && typeof cloned.set.time !== 'string') {
      delete cloned.set.time;
    }
    if (cloned.set.lights !== undefined && typeof cloned.set.lights !== 'string' && !isPlainObject(cloned.set.lights)) {
      delete cloned.set.lights;
    }
  }

  // Normalize cast
  let rawCast = cloned.cast;
  if (!Array.isArray(rawCast)) {
    if (rawCast !== undefined && rawCast !== null) {
      warnings.push('Coerced non-array cast to []');
    }
    rawCast = [];
  }
  const usedCastIds = new Set();
  const normalizedCast = [];
  for (let i = 0; i < rawCast.length; i++) {
    const rawMember = rawCast[i];
    if (!isPlainObject(rawMember)) {
      warnings.push(`Dropped non-object cast entry at index ${i}`);
      continue;
    }
    const member = { ...rawMember };
    let baseId;
    if (typeof member.id === 'string' && member.id.trim()) {
      baseId = member.id;
    } else if (typeof member.id === 'number' && Number.isFinite(member.id)) {
      baseId = String(member.id);
    } else {
      baseId = `cast-${i + 1}`;
      warnings.push(`Cast entry at index ${i} missing id; assigned "${baseId}"`);
    }
    const uniqueId = makeUniqueId(baseId, usedCastIds);
    if (uniqueId !== baseId) {
      warnings.push(`Duplicate cast id "${baseId}" renamed to "${uniqueId}"`);
    }
    member.id = uniqueId;
    member.look = normalizeLook(member.look, warnings, uniqueId);
    member.at = normalizeAt(member.at);
    if (member.facing !== undefined) {
      member.facing = normalizeFacing(member.facing);
    }
    if (member.hold !== undefined) {
      member.hold = normalizeHold(member.hold);
    }
    if (member.pose !== undefined && typeof member.pose !== 'string') {
      delete member.pose;
    }
    if (member.pinned !== undefined) {
      member.pinned = Boolean(member.pinned);
    }
    normalizedCast.push(member);
  }
  cloned.cast = normalizedCast;

  // Normalize props
  let rawProps = cloned.props;
  if (!Array.isArray(rawProps)) {
    if (rawProps !== undefined && rawProps !== null) {
      warnings.push('Coerced non-array props to []');
    }
    rawProps = [];
  }
  const usedPropIds = new Set();
  const normalizedProps = [];
  for (let i = 0; i < rawProps.length; i++) {
    const rawProp = rawProps[i];
    if (!isPlainObject(rawProp)) {
      warnings.push(`Dropped non-object prop entry at index ${i}`);
      continue;
    }
    if (typeof rawProp.id !== 'string' || !rawProp.id.trim()) {
      warnings.push(`Dropped prop entry at index ${i} missing valid id`);
      continue;
    }
    const prop = { ...rawProp };
    const origId = prop.id;
    const uniqueId = makeUniqueId(origId, usedPropIds);
    if (uniqueId !== origId) {
      warnings.push(`Duplicate prop id "${origId}" renamed to "${uniqueId}"`);
      if (propCatalogIds) {
        propCatalogIds.set(uniqueId, origId);
      }
    }
    prop.id = uniqueId;
    prop.at = normalizeAt(prop.at);
    if (prop.facing !== undefined) {
      prop.facing = normalizeFacing(prop.facing);
    }
    if (prop.yaw !== undefined) {
      const y = toFiniteNumber(prop.yaw, 1e6);
      if (y === null) delete prop.yaw;
      else prop.yaw = y;
    }
    if (prop.pinned !== undefined) {
      prop.pinned = Boolean(prop.pinned);
    }
    normalizedProps.push(prop);
  }
  cloned.props = normalizedProps;

  // Normalize camera & top-level framing hints
  if (cloned.camera !== undefined) {
    const cam = normalizeCamera(cloned.camera, warnings);
    if (cam) cloned.camera = cam;
    else delete cloned.camera;
  }
  if (cloned.shot_type !== undefined && typeof cloned.shot_type !== 'string') {
    delete cloned.shot_type;
  }
  if (cloned.focus !== undefined && typeof cloned.focus !== 'string') {
    delete cloned.focus;
  }

  return cloned;
}
