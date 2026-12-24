import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';
import { matchByTags } from './catalog.js';

const AVAILABLE_AGES = [4, 7, 9, 11, 13, 15, 18, 25, 35, 45, 60, 70, 85];

const HAIR_HEX = {
  black: 0x161416,
  dark_brown: 0x2a1a12,
  chestnut: 0x4d2816,
  brown: 0x4d2816,
  light_brown: 0x6b4424,
  auburn: 0x7a2814,
  red: 0x9e3416,
  ginger: 0xb0431c,
  blond: 0xbe923c,
  blonde: 0xbe923c,
  gray: 0x77797d,
  grey: 0x77797d,
  silver: 0xb8bac0,
  white: 0xf4f4f6,
};

const SKIN_HEX = {
  fair: 0xe8bda1,
  light: 0xdcab8c,
  medium: 0xba8563,
  tan: 0x99684a,
  dark: 0x6e4730,
};

const LINES_SHADE_BY_LEVEL = {
  1: 0.56,
  2: 0.44,
  3: 0.34,
  4: 0.24,
};

function nearestAge(age) {
  const target = typeof age === 'number' && Number.isFinite(age) ? age : 25;
  let best = AVAILABLE_AGES[0];
  let bestDiff = Infinity;
  for (const cand of AVAILABLE_AGES) {
    const diff = Math.abs(cand - target);
    if (diff < bestDiff || (diff === bestDiff && cand >= target)) {
      bestDiff = diff;
      best = cand;
    }
  }
  return best;
}

function normalizeSex(sex, warnings) {
  const s = String(sex || 'female').toLowerCase().trim();
  if (s === 'female' || s === 'f') return 'female';
  if (s === 'male' || s === 'm') return 'male';
  if (warnings) {
    warnings.push(`Unknown sex "${sex}", defaulting to female`);
  }
  return 'female';
}

function normalizeBuild(build, age) {
  if (age <= 13) return 'average';
  const b = String(build || 'average').toLowerCase().trim();
  if (b === 'slim' || b === 'thin' || b === 'lean' || b === 'slender') return 'thin';
  if (b === 'heavy' || b === 'large' || b === 'heavyset' || b === 'stout') return 'heavy';
  return 'average';
}

function parseColorHex(name, table, fallbackHex) {
  if (!name) return fallbackHex;
  const key = String(name).toLowerCase().trim().replace(/\s+/g, '_');
  if (Object.prototype.hasOwnProperty.call(table, key)) {
    return table[key];
  }
  if (/^#?[0-9a-f]{6}$/i.test(key)) {
    return parseInt(key.replace('#', ''), 16);
  }
  return fallbackHex;
}

/**
 * Strip body skin polygons occluded by the chosen outfit's `hides` flags.
 */
export function hideCoveredBodyPolygons(bodyRoot, hides = []) {
  if (!hides || !hides.length) return;
  const hideSet = new Set(hides);
  const coveredBones = new Set();
  if (hideSet.has('pelvis')) coveredBones.add('pelvis');
  if (hideSet.has('torso_lower')) { coveredBones.add('spine_01'); coveredBones.add('spine_02'); }
  if (hideSet.has('torso_upper')) { coveredBones.add('spine_03'); }
  if (hideSet.has('upper_arms')) { coveredBones.add('upperarm_l'); coveredBones.add('upperarm_r'); }
  if (hideSet.has('forearms')) { coveredBones.add('lowerarm_l'); coveredBones.add('lowerarm_r'); }
  if (hideSet.has('thighs')) { coveredBones.add('thigh_l'); coveredBones.add('thigh_r'); }
  if (hideSet.has('calves')) { coveredBones.add('calf_l'); coveredBones.add('calf_r'); }
  if (hideSet.has('feet')) { coveredBones.add('foot_l'); coveredBones.add('foot_r'); coveredBones.add('ball_l'); coveredBones.add('ball_r'); }

  const hideTorsoUpper = hideSet.has('torso_upper');
  const hideUpperArmsFull = hideSet.has('upper_arms');
  const hideUpperArmsUpper = hideSet.has('upper_arms_upper');
  const hideThighsUpper = hideSet.has('thighs_upper');

  let shoulderAbsX = 0.14;
  let elbowAbsX = 0.42;
  let hipY = 0.85;
  let kneeY = 0.45;
  bodyRoot.updateMatrixWorld(true);
  bodyRoot.traverse((o) => {
    if (o.isBone && o.name === 'upperarm_l') {
      const p = new THREE.Vector3();
      o.getWorldPosition(p);
      shoulderAbsX = Math.max(0.06, Math.abs(p.x));
    }
    if (o.isBone && o.name === 'lowerarm_l') {
      const p = new THREE.Vector3();
      o.getWorldPosition(p);
      elbowAbsX = Math.max(shoulderAbsX + 0.10, Math.abs(p.x));
    }
    if (o.isBone && o.name === 'thigh_l') {
      const p = new THREE.Vector3();
      o.getWorldPosition(p);
      hipY = p.y;
    }
    if (o.isBone && o.name === 'calf_l') {
      const p = new THREE.Vector3();
      o.getWorldPosition(p);
      kneeY = p.y;
    }
  });
  const shortSleeveCutX = shoulderAbsX + 0.42 * (elbowAbsX - shoulderAbsX);
  const dressHemCutY = kneeY + 0.25 * (hipY - kneeY);

  const readVec4 = (attr, i, out) => {
    out[0] = attr.getX(i);
    out[1] = attr.getY(i);
    out[2] = attr.getZ(i);
    out[3] = attr.getW(i);
  };

  bodyRoot.traverse((obj) => {
    if (!obj.isSkinnedMesh || obj.userData.isOutline) return;
    const matName = (obj.material?.name || '').toLowerCase();
    if (!matName.includes('skin')) return;
    const geo = obj.geometry;
    const pos = geo.attributes.position;
    const idx = geo.index;
    const si = geo.attributes.skinIndex;
    const sw = geo.attributes.skinWeight;
    const bones = obj.skeleton?.bones;
    if (!pos || !idx || !si || !sw || !bones) return;

    const vertCovered = new Uint8Array(pos.count);
    const idx4 = [0, 0, 0, 0];
    const w4 = [0, 0, 0, 0];
    for (let i = 0; i < pos.count; i++) {
      readVec4(si, i, idx4);
      readVec4(sw, i, w4);
      let covW = 0;
      let upperArmW = 0;
      let shoulderW = 0;
      let thighW = 0;
      for (let k = 0; k < 4; k++) {
        const w = w4[k];
        if (w <= 0) continue;
        const bName = bones[idx4[k]]?.name || '';
        if (coveredBones.has(bName)) covW += w;
        if (bName === 'upperarm_l' || bName === 'upperarm_r') upperArmW += w;
        if (bName === 'clavicle_l' || bName === 'clavicle_r') shoulderW += w;
        if (bName === 'thigh_l' || bName === 'thigh_r') thighW += w;
      }
      const absX = Math.abs(pos.getX(i));
      const shoulderCovered = hideTorsoUpper && shoulderW >= 0.45 && absX > 0.050;
      const shortSleeveCovered = hideUpperArmsUpper && upperArmW >= 0.25 && absX < shortSleeveCutX;
      const longSleeveArmpit = hideUpperArmsFull && upperArmW >= 0.20;
      const upperThighCovered = hideThighsUpper && thighW >= 0.45 && pos.getY(i) > dressHemCutY;
      if (covW >= 0.55 || shoulderCovered || shortSleeveCovered || longSleeveArmpit || upperThighCovered) {
        vertCovered[i] = 1;
      }
    }

    const kept = [];
    for (let t = 0; t < idx.count; t += 3) {
      const a = idx.getX(t);
      const b = idx.getX(t + 1);
      const c = idx.getX(t + 2);
      if (vertCovered[a] + vertCovered[b] + vertCovered[c] < 2) {
        kept.push(a, b, c);
      }
    }
    if (kept.length !== idx.count) {
      const cloned = geo.clone();
      cloned.setIndex(kept);
      cloned.userData._ownedGeometry = true;
      obj.geometry = cloned;
    }
  });
}

/**
 * Resolve `look` traits to concrete catalog v1 body, outfit, hair, glasses, beard, and lines parts.
 */
export function resolveCastSelection(look = {}, catalog, substitutions = [], warnings = []) {
  const safeLook = look && typeof look === 'object' && !Array.isArray(look) ? look : {};
  const castIdx = catalog?.cast || {
    bodies: [],
    bodiesByKey: new Map(),
    outfitsByKey: new Map(),
    outfitStyles: [],
    hairByKey: new Map(),
    hairStyles: [],
    glassesByKey: new Map(),
    beardsByKey: new Map(),
    linesByKey: new Map(),
  };
  const sex = normalizeSex(safeLook.sex, warnings);
  const rawAge = typeof safeLook.age === 'number' && Number.isFinite(safeLook.age) ? safeLook.age : 25;
  const age = nearestAge(rawAge);
  const build = normalizeBuild(safeLook.build, age);

  const body =
    castIdx.bodiesByKey.get(`${sex}|${age}|${build}`) ||
    castIdx.bodiesByKey.get(`${sex}|${age}|average`) ||
    castIdx.bodies[0] ||
    { sex, age, build, height_m: 1.65, file: '' };

  // Outfit resolution.
  const rawOutfit = typeof safeLook.outfit === 'string' && safeLook.outfit ? safeLook.outfit : 'tshirt_jeans';
  const cleanOutfit = String(rawOutfit).replace(/^outfit\./i, '').trim();
  let outfitStyle = cleanOutfit;
  if (!castIdx.outfitsByKey.has(`${outfitStyle}|${body.sex}|${body.age}|${body.build}`)) {
    const matched = matchByTags(castIdx.outfitStyles, rawOutfit);
    outfitStyle = matched ? matched.id : 'tshirt_jeans';
    if (outfitStyle !== cleanOutfit) {
      substitutions.push({
        requested: String(rawOutfit),
        used: outfitStyle,
        reason: 'unknown outfit; matched by tags',
      });
    }
  }
  const outfit =
    castIdx.outfitsByKey.get(`${outfitStyle}|${body.sex}|${body.age}|${body.build}`) ||
    castIdx.outfitsByKey.get(`tshirt_jeans|${body.sex}|${body.age}|${body.build}`) ||
    null;

  // Hair & graying resolution.
  let hairEntry = null;
  let hairHex = HAIR_HEX.chestnut;
  const hairSpec = safeLook.hair;
  const hairStyleReq = typeof hairSpec === 'string'
    ? hairSpec
    : (hairSpec && typeof hairSpec === 'object' && typeof hairSpec.style === 'string' ? hairSpec.style : null);
  const hairColorReq = hairSpec && typeof hairSpec === 'object' && typeof hairSpec.color === 'string' ? hairSpec.color : null;
  const cleanHairStyle = hairStyleReq ? String(hairStyleReq).toLowerCase().trim() : (sex === 'female' ? 'bob_inverted' : 'short_textured');

  let grayMode = typeof safeLook.gray === 'string' && safeLook.gray ? safeLook.gray.toLowerCase().trim() : null;
  if (!grayMode) {
    if (rawAge >= 60) grayMode = 'full';
    else if (rawAge >= 45) grayMode = 'temples';
    else grayMode = 'none';
  }
  if (grayMode === 'gray') grayMode = 'full';

  if (hairSpec !== null && cleanHairStyle !== 'bald' && cleanHairStyle !== 'none') {
    let style = cleanHairStyle === 'short' ? 'short_textured' : cleanHairStyle;
    if (!castIdx.hairByKey.has(`${style}|none|${body.sex}|${body.age}`)) {
      const matched = matchByTags(castIdx.hairStyles, style);
      style = matched ? matched.id : (sex === 'female' ? 'bob_inverted' : 'short_textured');
    }
    if (style !== cleanHairStyle) {
      substitutions.push({
        requested: String(hairStyleReq || cleanHairStyle),
        used: style,
        reason: 'unknown hair.style; matched by tags',
      });
    }

    const baseColorHex = parseColorHex(hairColorReq, HAIR_HEX, HAIR_HEX.chestnut);
    if (grayMode === 'full') {
      hairEntry =
        castIdx.hairByKey.get(`${style}|gray|${body.sex}|${body.age}`) ||
        castIdx.hairByKey.get(`${style}|none|${body.sex}|${body.age}`) ||
        null;
      const colorName = String(hairColorReq || '').toLowerCase();
      hairHex = (colorName === 'silver' || colorName === 'white' || colorName === 'gray' || colorName === 'grey')
        ? baseColorHex
        : HAIR_HEX.gray;
    } else if (grayMode === 'temples') {
      hairEntry =
        castIdx.hairByKey.get(`${style}|temples|${body.sex}|${body.age}`) ||
        castIdx.hairByKey.get(`${style}|none|${body.sex}|${body.age}`) ||
        null;
      hairHex = baseColorHex;
    } else {
      hairEntry = castIdx.hairByKey.get(`${style}|none|${body.sex}|${body.age}`) || null;
      hairHex = baseColorHex;
    }
  }

  // Glasses resolution (`true` means `rectangular`).
  let glassesEntry = null;
  if (safeLook.glasses && safeLook.glasses !== 'none') {
    const gStyle = safeLook.glasses === true ? 'rectangular' : String(safeLook.glasses).toLowerCase().trim();
    const resolvedGStyle = gStyle === 'round' ? 'round' : 'rectangular';
    glassesEntry = castIdx.glassesByKey.get(`${resolvedGStyle}|${body.sex}|${body.age}`) || null;
  }

  // Beard resolution.
  let beardEntry = null;
  if (safeLook.beard && safeLook.beard !== 'none') {
    const rawBeard = String(safeLook.beard).toLowerCase().trim();
    const beardStyle = rawBeard === 'full' ? 'full' : 'trimmed';
    const wantGrayBeard =
      grayMode === 'full' ||
      ['gray', 'grey', 'silver', 'white'].includes(String(hairColorReq || '').toLowerCase());
    if (body.sex === 'male' && body.age >= 15) {
      beardEntry =
        castIdx.beardsByKey.get(`${beardStyle}|${wantGrayBeard}|${body.sex}|${body.age}`) ||
        castIdx.beardsByKey.get(`${beardStyle}|false|${body.sex}|${body.age}`) ||
        null;
    } else {
      warnings.push(`Beard "${safeLook.beard}" skipped for ${body.sex} age ${body.age}`);
    }
  }

  // Age lines resolution (0..4; default by age).
  let linesLevel = typeof safeLook.lines === 'number' && Number.isFinite(safeLook.lines)
    ? Math.max(0, Math.min(4, Math.round(safeLook.lines)))
    : null;
  if (linesLevel === null) {
    if (rawAge < 35) linesLevel = 0;
    else if (rawAge < 45) linesLevel = 1;
    else if (rawAge < 60) linesLevel = 2;
    else if (rawAge < 70) linesLevel = 3;
    else linesLevel = 4;
  }
  const linesEntry = linesLevel > 0 ? (castIdx.linesByKey.get(`${body.sex}|${body.age}|${body.build}`) || null) : null;

  const skinHex = parseColorHex(safeLook.skin, SKIN_HEX, SKIN_HEX.light);

  return {
    body,
    outfit,
    hair: hairEntry,
    glasses: glassesEntry,
    beard: beardEntry,
    lines: linesEntry,
    linesLevel,
    skinHex,
    hairHex,
    grayMode,
  };
}

function disposeTempCastRoot(root) {
  if (!root || root.cancelled) return;
  root.traverse((obj) => {
    if (obj.geometry?.userData?._ownedGeometry) {
      obj.geometry.dispose();
    }
    const mats = Array.isArray(obj.material) ? obj.material : (obj.material ? [obj.material] : []);
    for (const m of mats) {
      if (m && typeof m.dispose === 'function') m.dispose();
    }
  });
}

/**
 * Assemble a complete character hierarchy from resolved cast selection parts.
 */
export async function composeCastMember(selection, loadModel) {
  const charRoot = new THREE.Group();
  const bodyRoot = await loadModel('cast', selection.body.file);
  if (!bodyRoot || bodyRoot.cancelled) {
    return { cancelled: true };
  }

  const bodyBones = new Map();
  bodyRoot.traverse((o) => {
    if (o.isBone) {
      bodyBones.set(o.name, o);
    }
    if (o.isMesh) {
      o.castShadow = true;
      o.receiveShadow = true;
      const mn = (o.material?.name || '').toLowerCase();
      if (mn.includes('skin')) {
        o.material = o.material.clone();
        o.material.color.setHex(selection.skinHex);
      }
    }
  });

  if (selection.outfit) {
    const outfitObj = await loadModel('cast', selection.outfit.file);
    if (!outfitObj || outfitObj.cancelled) {
      disposeTempCastRoot(bodyRoot);
      return { cancelled: true };
    }
    const toMove = [];
    outfitObj.traverse((o) => {
      if (o.isSkinnedMesh) {
        const newBones = o.skeleton.bones.map((b) => bodyBones.get(b.name) || b);
        const newSkel = new THREE.Skeleton(newBones, o.skeleton.boneInverses);
        o.bind(newSkel, o.bindMatrix);
        o.frustumCulled = false;
        o.castShadow = true;
        o.receiveShadow = true;
        toMove.push(o);
      }
    });
    for (const m of toMove) {
      bodyRoot.add(m);
    }
    if (selection.outfit.hides?.length) {
      hideCoveredBodyPolygons(bodyRoot, selection.outfit.hides);
    }
  }

  const headBone = bodyBones.get('head');
  const attachHeadPart = async (entry, { colorHex = null, lineScale = null } = {}) => {
    if (!entry || !headBone) return true;
    const part = await loadModel('cast', entry.file);
    if (!part || part.cancelled) return false;
    part.traverse((o) => {
      if (!o.isMesh) return;
      o.castShadow = true;
      o.receiveShadow = true;
      const mats = Array.isArray(o.material) ? o.material : [o.material];
      const cloned = mats.map((m) => {
        const mc = m.clone();
        const mn = (mc.name || '').toLowerCase();
        if (colorHex !== null && (mn === 'mat_hair' || mn === 'mat_beard')) {
          mc.color.setHex(colorHex);
        } else if (lineScale !== null && mn.includes('age_line')) {
          const skinCol = new THREE.Color(selection.skinHex);
          mc.color.setRGB(
            Math.max(0.04, skinCol.r * lineScale),
            Math.max(0.03, skinCol.g * lineScale * 0.85),
            Math.max(0.025, skinCol.b * lineScale * 0.78)
          );
        }
        return mc;
      });
      o.material = Array.isArray(o.material) ? cloned : cloned[0];
    });
    headBone.add(part);
    return true;
  };

  if (!(await attachHeadPart(selection.hair, { colorHex: selection.hairHex }))) {
    disposeTempCastRoot(bodyRoot);
    return { cancelled: true };
  }
  if (!(await attachHeadPart(selection.glasses))) {
    disposeTempCastRoot(bodyRoot);
    return { cancelled: true };
  }
  if (!(await attachHeadPart(selection.beard, { colorHex: selection.hairHex }))) {
    disposeTempCastRoot(bodyRoot);
    return { cancelled: true };
  }
  if (selection.lines) {
    const scale = LINES_SHADE_BY_LEVEL[selection.linesLevel] || 0.44;
    if (!(await attachHeadPart(selection.lines, { lineScale: scale }))) {
      disposeTempCastRoot(bodyRoot);
      return { cancelled: true };
    }
  }

  charRoot.add(bodyRoot);
  return charRoot;
}
