import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';
import { clampInsideRoom, gridPos, gridScore } from './cameraResolver.js';

const DEG2RAD = Math.PI / 180;
const MIN_CAST_SEPARATION_M = 0.55;
const TARGET_CAST_SEPARATION_M = 0.64;

const TOUCHING_POSE_KEYWORDS = [
  'hug',
  'embrace',
  'hand_on_shoulder',
  'hands_on_shoulder',
  'carry_person',
  'carry_body',
  'piggyback',
  'fight_',
  'armwrestle',
];

const SUPPORT_POSE_PREFIXES = ['pose.sit_', 'pose.lie_', 'pose.lean_', 'pose.climb_'];

const FLAT_OR_IGNORED_SET_NODES =
  /^(floor|exterior_ground|yard_grass|forest_ground|trail_path|street_base|road_|sidewalk_|cabin_floor|hall_floor|house_interior_floor|store_interior_floor|foundation_skirt|bar_wood_floor|plank_|rug_|living_rug|wall_ceiling|ceiling)/i;

const SUPPORT_FURNITURE_NAMES =
  /(chair|stool|bench|couch|armchair|bed|booth|bucket|boulder|porch_step|ladder|bar_top|bar_front|counter|desk|table|window|door)/i;

export function isTouchingPose(poseId, rawPoseId = '') {
  const combined = `${String(poseId || '')} ${String(rawPoseId || '')}`.toLowerCase();
  if (!combined.trim()) return false;
  if (combined.includes('carry_box') || combined.includes('carry_crate') || combined.includes('carton')) {
    return false;
  }
  return TOUCHING_POSE_KEYWORDS.some((kw) => combined.includes(kw));
}

function isSupportPose(poseId, rawPoseId = '') {
  const p = String(poseId || '').toLowerCase();
  const r = String(rawPoseId || '').toLowerCase();
  return SUPPORT_POSE_PREFIXES.some((pre) => p.startsWith(pre) || r.startsWith(pre));
}

function boxVolume(box) {
  if (!box || box.isEmpty()) return 0;
  const size = new THREE.Vector3();
  box.getSize(size);
  return Math.max(0.001, size.x * size.y * size.z);
}

function castEstimateSize(entry) {
  if (entry.bounds && !entry.bounds.isEmpty()) {
    return boxVolume(entry.bounds);
  }
  const h = entry.charSpec?.height_m || 1.65;
  return h * 0.42 * 0.28;
}

function getCastCollisionBoxAt(entry, pos) {
  if (entry.bounds && !entry.bounds.isEmpty()) {
    const dx = pos.x - entry.position.x;
    const dy = pos.y - entry.position.y;
    const dz = pos.z - entry.position.z;
    const shifted = entry.bounds.clone();
    shifted.min.x += dx + 0.06;
    shifted.max.x += dx - 0.06;
    shifted.min.y += dy + 0.06;
    shifted.max.y += dy - 0.02;
    shifted.min.z += dz + 0.06;
    shifted.max.z += dz - 0.06;
    if (shifted.min.x > shifted.max.x) {
      const mx = (shifted.min.x + shifted.max.x) * 0.5;
      shifted.min.x = mx - 0.10;
      shifted.max.x = mx + 0.10;
    }
    if (shifted.min.z > shifted.max.z) {
      const mz = (shifted.min.z + shifted.max.z) * 0.5;
      shifted.min.z = mz - 0.10;
      shifted.max.z = mz + 0.10;
    }
    return shifted;
  }
  const h = entry.charSpec?.height_m || 1.65;
  return new THREE.Box3(
    new THREE.Vector3(pos.x - 0.18, pos.y + 0.06, pos.z - 0.18),
    new THREE.Vector3(pos.x + 0.18, pos.y + h, pos.z + 0.18)
  );
}

function boxesIntersectWithMargin(a, b, margin = 0) {
  if (!a || !b || a.isEmpty() || b.isEmpty()) return false;
  return (
    gridPos(a.max.x + margin) > gridPos(b.min.x) &&
    gridPos(a.min.x - margin) < gridPos(b.max.x) &&
    gridPos(a.max.y) > gridPos(b.min.y) &&
    gridPos(a.min.y) < gridPos(b.max.y) &&
    gridPos(a.max.z + margin) > gridPos(b.min.z) &&
    gridPos(a.min.z - margin) < gridPos(b.max.z)
  );
}

function getSetBoundsXZ(setSpec) {
  const size = Array.isArray(setSpec?.size) && setSpec.size.length >= 3 ? setSpec.size : [10, 4, 10];
  const halfX = Math.max(1.5, Number(size[0]) * 0.5 - 0.45);
  const halfZ = Math.max(1.5, Number(size[2]) * 0.5 - 0.45);
  return { minX: -halfX, maxX: halfX, minZ: -halfZ, maxZ: halfZ };
}

function clampToSetBounds(pos, setSpec, halfExtent = 0.25) {
  const out = pos.clone();
  if (setSpec?.interior && setSpec.id !== 'set.car_interior') {
    return clampInsideRoom(out, setSpec, Math.max(0.28, halfExtent + 0.10));
  }
  const b = getSetBoundsXZ(setSpec);
  out.x = THREE.MathUtils.clamp(out.x, b.minX + halfExtent, b.maxX - halfExtent);
  out.z = THREE.MathUtils.clamp(out.z, b.minZ + halfExtent, b.maxZ - halfExtent);
  return out;
}

/**
 * Extract bounding boxes of solid furniture and exterior obstacles from a loaded set group.
 */
export function extractSetFurnitureBoxes(setGroup) {
  const boxes = [];
  if (!setGroup) return boxes;
  setGroup.updateMatrixWorld(true);

  const addChildBox = (node, category) => {
    if (!node || !node.visible) return;
    const name = node.name || '';
    if (FLAT_OR_IGNORED_SET_NODES.test(name)) return;
    if (name.includes('glass') || name.includes('door_leaf') || name.includes('sash')) return;
    const box = new THREE.Box3();
    node.traverse((obj) => {
      if (!obj.isMesh || obj.userData?.isOutline) return;
      const mn = (obj.material?.name || '').toLowerCase();
      if (mn.includes('glass') || obj.material?.transparent) return;
      if (obj.geometry) {
        if (!obj.geometry.boundingBox) obj.geometry.computeBoundingBox();
        const b = obj.geometry.boundingBox.clone();
        b.applyMatrix4(obj.matrixWorld);
        box.union(b);
      }
    });
    if (box.isEmpty()) return;
    if (gridPos(box.max.y) <= gridPos(0.06)) return;
    boxes.push({ id: name, node, box, category });
  };

  const furn = setGroup.getObjectByName('furniture');
  if (furn) {
    for (const ch of furn.children) {
      addChildBox(ch, 'furniture');
    }
  }

  const ext = setGroup.getObjectByName('floor_and_exterior');
  if (ext) {
    for (const ch of ext.children) {
      addChildBox(ch, 'exterior');
    }
  }

  const lamps = setGroup.getObjectByName('lamps');
  if (lamps) {
    for (const ch of lamps.children) {
      addChildBox(ch, 'lamp');
    }
  }

  return boxes;
}

function findSupportFurnitureIds(entry, furnitureBoxes) {
  const exempt = new Set();
  const pose = String(entry.poseEntry?.id || entry.spec?.pose || '');
  const rawPose = String(entry.spec?.pose || '');
  const spotStr = String(entry.spec?.at?.spot || '').toLowerCase();
  const isSupport = isSupportPose(pose, rawPose) || spotStr.includes('chair') || spotStr.includes('bench') || spotStr.includes('couch') || spotStr.includes('bed') || spotStr.includes('stool') || spotStr.includes('seat');
  if (!isSupport) return exempt;

  const initBox = getCastCollisionBoxAt(entry, entry.position);
  for (const fb of furnitureBoxes) {
    if (!SUPPORT_FURNITURE_NAMES.test(fb.id)) continue;
    if (boxesIntersectWithMargin(initBox, fb.box, 0.22)) {
      exempt.add(fb.id);
    }
  }
  return exempt;
}

function isCastPositionFree(candPos, entry, others, furnitureBoxes, exemptIds) {
  const headDelta = entry.headWorld ? entry.headWorld.clone().sub(entry.position) : new THREE.Vector3(0, 1.4, 0);
  const candHead = candPos.clone().add(headDelta);
  for (const other of others) {
    if (other.id === entry.id) continue;
    if (isTouchingPose(entry.poseEntry?.id || entry.spec?.pose, entry.spec?.pose) &&
        isTouchingPose(other.poseEntry?.id || other.spec?.pose, other.spec?.pose)) {
      continue;
    }
    const d = Math.hypot(candPos.x - other.position.x, candPos.z - other.position.z);
    if (gridPos(d) < gridPos(TARGET_CAST_SEPARATION_M - 0.04)) {
      return false;
    }
    if (other.headWorld) {
      const dh = Math.hypot(candHead.x - other.headWorld.x, candHead.z - other.headWorld.z);
      if (gridPos(dh) < gridPos(MIN_CAST_SEPARATION_M)) {
        return false;
      }
    }
  }

  if (furnitureBoxes.length) {
    const cBox = getCastCollisionBoxAt(entry, candPos);
    for (const fb of furnitureBoxes) {
      if (exemptIds.has(fb.id)) continue;
      if (gridPos(fb.box.min.y) > gridPos(candPos.y + 1.45)) continue;
      if (boxesIntersectWithMargin(cBox, fb.box, 0.02)) {
        return false;
      }
    }
  }
  return true;
}

function updateEntryPosition(entry, newPos) {
  const delta = newPos.clone().sub(entry.position);
  entry.position.copy(newPos);
  if (entry.charRoot) {
    entry.charRoot.position.copy(newPos);
  }
  if (entry.headWorld) entry.headWorld.add(delta);
  if (entry.headBoneWorld) entry.headBoneWorld.add(delta);
  if (entry.chestWorld) entry.chestWorld.add(delta);
  if (entry.hipsWorld) entry.hipsWorld.add(delta);
  if (entry.bounds && !entry.bounds.isEmpty()) {
    entry.bounds.translate(delta);
  }
}

/**
 * Settle cast positions so non-touching cast members stand >= 0.55 m apart and avoid furniture.
 */
export function settleCastPositions(castList, setSpec, { furnitureBoxes = [], settledLog = [] } = {}) {
  if (!castList || castList.length === 0) return settledLog;
  const isCar = setSpec?.id === 'set.car_interior';
  const exemptByCast = new Map();
  for (const entry of castList) {
    exemptByCast.set(entry.id, isCar ? new Set(furnitureBoxes.map((f) => f.id)) : findSupportFurnitureIds(entry, furnitureBoxes));
  }

  // First determine who must move because of cast-cast proximity (< 0.55 m).
  const fixedIds = new Set();
  const needMove = new Map();

  for (let i = 0; i < castList.length; i++) {
    for (let j = i + 1; j < castList.length; j++) {
      const a = castList[i];
      const b = castList[j];
      const aTouch = isTouchingPose(a.poseEntry?.id || a.spec?.pose, a.spec?.pose);
      const bTouch = isTouchingPose(b.poseEntry?.id || b.spec?.pose, b.spec?.pose);
      if (aTouch && bTouch) continue;

      const dist = Math.hypot(a.position.x - b.position.x, a.position.z - b.position.z);
      if (gridPos(dist) >= gridPos(MIN_CAST_SEPARATION_M)) continue;

      const aPinned = Boolean(a.spec?.pinned || a.spec?.layout_lock);
      const bPinned = Boolean(b.spec?.pinned || b.spec?.layout_lock);
      let mover = null;
      let anchor = null;
      if (aPinned && !bPinned) {
        mover = b;
        anchor = a;
      } else if (bPinned && !aPinned) {
        mover = a;
        anchor = b;
      } else if (!aPinned && !bPinned) {
        const sizeA = castEstimateSize(a);
        const sizeB = castEstimateSize(b);
        if (gridScore(Math.abs(sizeA - sizeB)) > gridScore(0.01)) {
          mover = gridScore(sizeA) < gridScore(sizeB) ? a : b;
          anchor = mover === a ? b : a;
        } else {
          mover = b;
          anchor = a;
        }
      }
      if (mover && !needMove.has(mover.id)) {
        needMove.set(mover.id, `cast spacing (< ${MIN_CAST_SEPARATION_M} m) with ${anchor.id}`);
      }
    }
  }

  // Also check cast-furniture intersection for non-pinned, non-car cast.
  if (!isCar && furnitureBoxes.length) {
    for (const entry of castList) {
      if (entry.spec?.pinned || entry.spec?.layout_lock || needMove.has(entry.id)) continue;
      const exempt = exemptByCast.get(entry.id) || new Set();
      const cBox = getCastCollisionBoxAt(entry, entry.position);
      for (const fb of furnitureBoxes) {
        if (exempt.has(fb.id)) continue;
        if (gridPos(fb.box.min.y) > gridPos(entry.position.y + 1.45)) continue;
        if (boxesIntersectWithMargin(cBox, fb.box, -0.02)) {
          needMove.set(entry.id, `furniture intersection with ${fb.id}`);
          break;
        }
      }
    }
  }

  for (const entry of castList) {
    if (!needMove.has(entry.id)) {
      fixedIds.add(entry.id);
    }
  }

  // Settle each mover into the nearest free position.
  const placed = castList.filter((c) => fixedIds.has(c.id));
  for (const mover of castList) {
    if (!needMove.has(mover.id)) continue;
    const origPos = mover.position.clone();
    const exempt = exemptByCast.get(mover.id) || new Set();

    // Bias search away from nearest stationary cast neighbor (or perpendicular to facing if coincident).
    let baseDir = null;
    let nearestDist = Infinity;
    for (const p of placed) {
      const dx = origPos.x - p.position.x;
      const dz = origPos.z - p.position.z;
      const d = Math.hypot(dx, dz);
      if (gridPos(d) < gridPos(nearestDist)) {
        nearestDist = d;
        if (gridPos(d) > gridPos(0.05)) {
          baseDir = new THREE.Vector3(dx / d, 0, dz / d);
        }
      }
    }
    if (!baseDir) {
      const yawRad = (mover.yaw || mover.baseYaw || 0) * DEG2RAD;
      baseDir = new THREE.Vector3(Math.cos(yawRad), 0, -Math.sin(yawRad)).normalize();
    }
    const sideDir = baseDir;
    const radii = isCar ? [0.65, 0.85] : [0.65, 0.78, 0.92, 1.12, 1.38, 1.70, 2.10];
    const anglesDeg = [0, 90, -90, 45, -45, 135, -135, 180, 22, -22, 68, -68, 112, -112, 158, -158];

    let bestPos = null;
    let bestDist = Infinity;

    for (const r of radii) {
      for (const aDeg of anglesDeg) {
        const dir = sideDir.clone().applyAxisAngle(new THREE.Vector3(0, 1, 0), aDeg * DEG2RAD);
        let cand = origPos.clone().addScaledVector(dir, r);
        cand.y = origPos.y;
        cand = clampToSetBounds(cand, setSpec, 0.25);
        if (!isCastPositionFree(cand, mover, placed, furnitureBoxes, exempt)) continue;
        const d = Math.hypot(cand.x - origPos.x, cand.z - origPos.z);
        if (gridPos(d) < gridPos(bestDist)) {
          bestDist = d;
          bestPos = cand;
        }
      }
      if (bestPos) break;
    }

    if (!bestPos) {
      // Fallback: guarantee at least cast-cast separation without furniture check.
      for (const r of [0.65, 0.85, 1.15, 1.5]) {
        for (const aDeg of anglesDeg) {
          const dir = sideDir.clone().applyAxisAngle(new THREE.Vector3(0, 1, 0), aDeg * DEG2RAD);
          let cand = origPos.clone().addScaledVector(dir, r);
          cand.y = origPos.y;
          cand = clampToSetBounds(cand, setSpec, 0.25);
          if (isCastPositionFree(cand, mover, placed, [], exempt)) {
            bestPos = cand;
            break;
          }
        }
        if (bestPos) break;
      }
    }

    if (bestPos && gridPos(bestPos.distanceTo(origPos)) > gridPos(1e-3)) {
      updateEntryPosition(mover, bestPos);
      settledLog.push({
        kind: 'cast',
        id: mover.id,
        from: origPos.toArray().map((v) => Math.round(v * 1000) / 1000),
        to: bestPos.toArray().map((v) => Math.round(v * 1000) / 1000),
        reason: needMove.get(mover.id),
      });
    }
    placed.push(mover);
  }

  return settledLog;
}

function getBoxForPropAt(prop, pos) {
  const dx = pos.x - prop.position.x;
  const dy = pos.y - prop.position.y;
  const dz = pos.z - prop.position.z;
  const box = prop.box.clone();
  box.translate(new THREE.Vector3(dx, dy, dz));
  return box;
}

function restsOnSurface(propBox, surfaceBox) {
  if (!surfaceBox) return false;
  return Math.abs(propBox.min.y - surfaceBox.max.y) < 0.08 &&
    propBox.min.x >= surfaceBox.min.x - 0.04 && propBox.max.x <= surfaceBox.max.x + 0.04 &&
    propBox.min.z >= surfaceBox.min.z - 0.04 && propBox.max.z <= surfaceBox.max.z + 0.04;
}

function overlapsCastCore(propBox, cast) {
  const hips = cast.hipsWorld || cast.position;
  const chest = cast.chestWorld || cast.position;
  const torso = new THREE.Box3().setFromPoints([hips, chest]);
  torso.expandByVector(new THREE.Vector3(0.19, 0.20, 0.19));
  return boxesIntersectWithMargin(propBox, torso);
}

function isPropSpotFree(candPos, prop, castList, furnitureBoxes, placedProps, setSpec, support) {
  const propBox = getBoxForPropAt(prop, candPos);
  if (support && !restsOnSurface(propBox, support.box)) return false;

  for (const c of castList) {
    if (support) {
      if (overlapsCastCore(propBox, c)) return false;
      continue;
    }
    const d = Math.hypot(candPos.x - c.position.x, candPos.z - c.position.z);
    if (gridPos(d) < gridPos(0.42)) return false;
    const cBox = getCastCollisionBoxAt(c, c.position);
    if (boxesIntersectWithMargin(propBox, cBox, 0.08)) return false;
  }

  if (setSpec?.id !== 'set.car_interior') {
    for (const fb of furnitureBoxes) {
      if (fb === support) continue;
      if (gridPos(fb.box.min.y) > gridPos(propBox.max.y + 0.02)) continue;
      if (boxesIntersectWithMargin(propBox, fb.box, 0.03)) return false;
    }
  }

  for (const other of placedProps) {
    if (other.idx === prop.idx) continue;
    if (boxesIntersectWithMargin(propBox, other.box, 0.04)) return false;
  }

  return true;
}

/**
 * Full scene layout settling: cast-cast, cast-furniture, prop-cast, prop-furniture, and prop-prop.
 */
export function settleLayout({ castList, propEntries, setGroup, setSpec }) {
  const settled = [];
  const furnitureBoxes = extractSetFurnitureBoxes(setGroup);

  // 1. Settle cast positions.
  settleCastPositions(castList, setSpec, { furnitureBoxes, settledLog: settled });

  if (!propEntries || !propEntries.length) {
    return settled;
  }

  // 2. Determine which props must move.
  const castSpots = new Set(castList.map((c) => c.spec?.at?.spot).filter(Boolean));
  const propMoveReason = new Map();
  const surfaces = new Map(furnitureBoxes.map((item) => [item.id, item]));
  const isCar = setSpec?.id === 'set.car_interior';

  for (const prop of propEntries) {
    if (prop.pinned) continue;
    // Check if dropped on a spot a cast member uses.
    if (prop.atSpot && castSpots.has(prop.atSpot)) {
      propMoveReason.set(prop.idx, `prop on cast spot "${prop.atSpot}"`);
      continue;
    }
    // Check cast-prop intersection.
    const support = surfaces.get(prop.support);
    const onSurface = restsOnSurface(prop.box, support?.box);
    for (const c of castList) {
      const d = Math.hypot(prop.position.x - c.position.x, prop.position.z - c.position.z);
      const cBox = getCastCollisionBoxAt(c, c.position);
      const collision = onSurface ? overlapsCastCore(prop.box, c)
        : gridPos(d) < gridPos(0.45) || boxesIntersectWithMargin(prop.box, cBox, 0.04);
      if (collision) {
        propMoveReason.set(prop.idx, `intersects cast "${c.id}"`);
        break;
      }
    }
    if (propMoveReason.has(prop.idx)) continue;

    // Check prop-furniture intersection (skip floor/car cabin props inside car).
    if (!isCar) {
      const shrunkProp = prop.box.clone();
      shrunkProp.min.y += 0.03;
      for (const fb of furnitureBoxes) {
        if (onSurface && fb === support) continue;
        if (gridPos(fb.box.min.y) > gridPos(shrunkProp.max.y)) continue;
        if (boxesIntersectWithMargin(shrunkProp, fb.box, -0.02)) {
          propMoveReason.set(prop.idx, `intersects furniture "${fb.id}"`);
          break;
        }
      }
    }
  }

  // Check prop-prop intersections: move the non-pinned, smaller one.
  for (let i = 0; i < propEntries.length; i++) {
    for (let j = i + 1; j < propEntries.length; j++) {
      const a = propEntries[i];
      const b = propEntries[j];
      if (propMoveReason.has(a.idx) || propMoveReason.has(b.idx)) continue;
      if (!boxesIntersectWithMargin(a.box, b.box, 0.01)) continue;

      let mover = null;
      let other = null;
      if (a.pinned && !b.pinned) {
        mover = b;
        other = a;
      } else if (b.pinned && !a.pinned) {
        mover = a;
        other = b;
      } else if (!a.pinned && !b.pinned) {
        mover = gridScore(a.volume) < gridScore(b.volume) ? a : b;
        other = mover === a ? b : a;
      }
      if (mover) {
        propMoveReason.set(mover.idx, `intersects prop "${other.id}"`);
      }
    }
  }

  // 3. Look on the same work surface before moving a flagged prop to the floor.
  const placedProps = propEntries.filter((p) => !propMoveReason.has(p.idx));
  const floorY = setSpec?.id === 'set.street' ? 0.12 : 0.0;
  const radii = isCar ? [0.35, 0.55] : [0.45, 0.70, 1.0, 1.35, 1.75, 2.20, 2.75, 3.40];
  const angles = [0, 90, -90, 45, -45, 135, -135, 180, 22, -22, 68, -68, 112, -112, 158, -158];

  for (const prop of propEntries) {
    if (!propMoveReason.has(prop.idx)) continue;
    const origPos = prop.position.clone();
    const size = new THREE.Vector3();
    prop.box.getSize(size);
    const halfExt = Math.min(0.6, Math.max(0.15, Math.max(size.x, size.z) * 0.5));
    const targetY = gridPos(origPos.y) <= gridPos(0.25) ? origPos.y : floorY;

    let bestPos = null;
    let bestDist = Infinity;
    const support = surfaces.get(prop.support);
    if (support && Math.abs(prop.box.min.y - support.box.max.y) < 0.08) {
      for (const radius of [0, 0.10, 0.20, 0.35, 0.55]) {
        for (const angle of angles) {
          const rad = angle * DEG2RAD;
          const candidate = new THREE.Vector3(origPos.x + Math.cos(rad) * radius, origPos.y,
            origPos.z + Math.sin(rad) * radius);
          if (isPropSpotFree(candidate, prop, castList, furnitureBoxes, placedProps, setSpec, support)) {
            bestPos = candidate;
            break;
          }
        }
        if (bestPos) break;
      }
    }

    for (const r of bestPos ? [] : radii) {
      for (const aDeg of angles) {
        const rad = aDeg * DEG2RAD;
        let cand = new THREE.Vector3(origPos.x + Math.cos(rad) * r, targetY, origPos.z + Math.sin(rad) * r);
        if (isCar) {
          cand.x = THREE.MathUtils.clamp(cand.x, -0.65, 0.65);
          cand.z = THREE.MathUtils.clamp(cand.z, -0.85, 1.15);
        } else {
          cand = clampToSetBounds(cand, setSpec, halfExt);
        }
        if (!isPropSpotFree(cand, prop, castList, furnitureBoxes, placedProps, setSpec)) continue;
        const d = cand.distanceTo(origPos);
        if (gridPos(d) < gridPos(bestDist)) {
          bestDist = d;
          bestPos = cand;
        }
      }
      if (bestPos) break;
    }

    if (!bestPos && !isCar) {
      const furnitureOverlaps = (point) => {
        const box = getBoxForPropAt(prop, point);
        box.min.y += 0.03;
        return furnitureBoxes.filter((furniture) => boxesIntersectWithMargin(box, furniture.box, -0.02)).length;
      };
      const initialOverlaps = furnitureOverlaps(origPos);
      // A crowded floor can justify a partial move only when it improves clearance.
      for (const r of [0.7, 1.2, 1.8, 2.5]) {
        for (const aDeg of angles) {
          const rad = aDeg * DEG2RAD;
          const cand = clampToSetBounds(
            new THREE.Vector3(origPos.x + Math.cos(rad) * r, targetY, origPos.z + Math.sin(rad) * r),
            setSpec,
            halfExt
          );
          if (isPropSpotFree(cand, prop, castList, [], placedProps, setSpec) &&
              furnitureOverlaps(cand) < initialOverlaps) {
            bestPos = cand;
            break;
          }
        }
        if (bestPos) break;
      }
    }

    if (bestPos && gridPos(bestPos.distanceTo(origPos)) > gridPos(1e-3)) {
      const delta = bestPos.clone().sub(prop.position);
      prop.position.copy(bestPos);
      prop.obj.position.copy(bestPos);
      prop.obj.updateMatrixWorld(true);
      prop.box.translate(delta);
      settled.push({
        kind: 'prop',
        id: prop.id,
        from: origPos.toArray().map((v) => Math.round(v * 1000) / 1000),
        to: bestPos.toArray().map((v) => Math.round(v * 1000) / 1000),
        reason: propMoveReason.get(prop.idx),
      });
    }
    placedProps.push(prop);
  }

  return settled;
}
