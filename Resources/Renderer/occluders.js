import './detmath.js';
import { verifyDescriptionVisibility } from './descriptionVisibility.js';
import * as THREE from './vendor/three/build/three.module.js';
import { clampInsideRoom, isBehindForeground, fovDegToLensMm, gridPos, gridScore, hideOccludingWalls } from './cameraResolver.js';
import { cameraObstacles, clearCameraPosition, isCameraClear } from './cameraClearance.js';
import { isTransparentOrGlassMesh } from './normalize.js';

const DEG2RAD = Math.PI / 180;
const WORLD_UP = new THREE.Vector3(0, 1, 0);

const IGNORED_SET_OBJ_RE =
  /^(floor|exterior_ground|yard_grass|forest_ground|trail_path|street_base|road_|sidewalk_|cabin_floor|hall_floor|house_interior_floor|store_interior_floor|foundation_skirt|bar_wood_floor|plank_|rug_|living_rug|wall_ceiling|ceiling)/i;

const SEAT_OBJ_RE = /(chair|stool|bench|couch|armchair|bed|booth|bucket|boulder|porch_step|rock|crate|cushion)/i;
const LEAN_OBJ_RE = /(counter|bar_top|bar_front|desk|wall|ladder|window|door)/i;
const CAR_PROTECTED_NO_PROX_RE = /(dashboard_body|center_stack|driver_bucket|passenger_bucket|rear_bench|steering_wheel)/i;
const SOFT_ARC_FURN_RE = /^(couch|kitchen_table|bed_single|building_north|building_south|building_east)$/i;

function isHierarchyVisible(obj) {
  let cur = obj;
  while (cur) {
    if (!cur.visible) return false;
    cur = cur.parent;
  }
  return true;
}

function collectMeshesAndBox(node) {
  const meshes = [];
  const box = new THREE.Box3();
  node.updateMatrixWorld(true);
  node.traverse((obj) => {
    if (!obj.isMesh || obj.userData?.isOutline) return;
    if (isTransparentOrGlassMesh(obj)) return;
    meshes.push(obj);
    if (obj.geometry) {
      if (!obj.geometry.boundingBox) obj.geometry.computeBoundingBox();
      const b = obj.geometry.boundingBox.clone();
      b.applyMatrix4(obj.matrixWorld);
      box.union(b);
    }
  });
  return { meshes, box };
}

function isObjectProtectedByCast(id, box, castList, setSpec) {
  const isCar = setSpec?.id === 'set.car_interior';
  for (const c of castList) {
    const hold = c.spec?.hold || {};
    for (const pid of Object.values(hold)) {
      if (pid && id === pid) return true;
    }

    const pose = String(c.poseEntry?.id || c.spec?.pose || '').toLowerCase();
    const rawPose = String(c.spec?.pose || '').toLowerCase();

    if (pose.startsWith('pose.sit_') || rawPose.startsWith('pose.sit_') ||
        pose.startsWith('pose.lie_') || rawPose.startsWith('pose.lie_')) {
      if (isCar && /^(driver_bucket|passenger_bucket|rear_bench|steering_wheel)$/i.test(id)) {
        return true;
      }
      if (SEAT_OBJ_RE.test(id)) {
        const dXZ = box.distanceToPoint(new THREE.Vector3(c.position.x, box.min.y, c.position.z));
        if (gridPos(dXZ) < gridPos(0.35) && gridPos(box.min.y) <= gridPos(c.position.y + (c.seatY ?? 0.5) + 0.20)) {
          return true;
        }
      }
    }

    if (pose.startsWith('pose.lean_') || rawPose.startsWith('pose.lean_') ||
        pose.startsWith('pose.climb_') || rawPose.startsWith('pose.climb_')) {
      if (LEAN_OBJ_RE.test(id)) {
        const dXZ = box.distanceToPoint(new THREE.Vector3(c.position.x, box.min.y, c.position.z));
        if (gridPos(dXZ) < gridPos(0.55)) {
          return true;
        }
      }
    }
  }
  return false;
}

/**
 * Collect all non-cast, non-floor candidate occluder objects from the set and static props.
 */
export function collectCandidateOccluders(setGroup, staticPropGroups, castList, setSpec) {
  const candidates = [];
  const usedIds = new Set();

  const pushCandidate = (idBase, node, isStaticProp) => {
    if (!node) return;
    const { meshes, box } = collectMeshesAndBox(node);
    if (!meshes.length || box.isEmpty()) return;
    if (!isStaticProp && gridPos(box.max.y) <= gridPos(0.06)) return;

    let uid = idBase;
    if (usedIds.has(uid)) {
      let idx = 2;
      while (usedIds.has(`${idBase}#${idx}`)) idx++;
      uid = `${idBase}#${idx}`;
    }
    usedIds.add(uid);

    for (const m of meshes) {
      m.userData._occluderId = uid;
    }

    candidates.push({
      id: uid,
      reportId: idBase,
      node,
      meshes,
      box,
      isStaticProp,
      protectedByCast: isObjectProtectedByCast(idBase, box, castList, setSpec),
    });
  };

  for (const propObj of staticPropGroups || []) {
    pushCandidate(propObj.name || 'prop', propObj, true);
  }

  if (setGroup) {
    const furn = setGroup.getObjectByName('furniture');
    if (furn) {
      for (const ch of furn.children) {
        if (IGNORED_SET_OBJ_RE.test(ch.name || '')) continue;
        pushCandidate(ch.name || 'furniture', ch, false);
      }
    }
    const ext = setGroup.getObjectByName('floor_and_exterior');
    if (ext) {
      for (const ch of ext.children) {
        if (IGNORED_SET_OBJ_RE.test(ch.name || '')) continue;
        pushCandidate(ch.name || 'exterior', ch, false);
      }
    }
    const lamps = setGroup.getObjectByName('lamps');
    if (lamps) {
      for (const ch of lamps.children) {
        pushCandidate(ch.name || 'lamp', ch, false);
      }
    }
  }

  return candidates;
}

function buildSubjectSamplePoints(entry, camera) {
  const camRight = new THREE.Vector3(1, 0, 0).applyQuaternion(camera.quaternion).normalize();
  const camUp = new THREE.Vector3(0, 1, 0).applyQuaternion(camera.quaternion).normalize();

  const headCenter = (entry.headBoneWorld || entry.headWorld || entry.position.clone().add(new THREE.Vector3(0, 1.45, 0))).clone();
  const hipsCenter = (entry.hipsWorld || entry.position.clone().add(new THREE.Vector3(0, 0.85, 0))).clone();
  const chestCenter = (entry.chestWorld || headCenter.clone().lerp(hipsCenter, 0.5)).clone();

  const headPoints = [];
  for (let ix = -1.5; ix <= 1.5; ix += 1) {
    for (let iy = -1.5; iy <= 1.5; iy += 1) {
      headPoints.push(
        headCenter.clone()
          .addScaledVector(camRight, ix * 0.055)
          .addScaledVector(camUp, iy * 0.06 + 0.015)
      );
    }
  }

  const torsoPoints = [];
  const torsoTop = headCenter.clone().add(new THREE.Vector3(0, -0.14, 0));
  const torsoBot = hipsCenter.clone();
  // For prone/lying poses where torsoTop and torsoBot are horizontally separated, interpolate in 3D.
  if (gridPos(torsoTop.distanceTo(torsoBot)) < gridPos(0.15)) {
    torsoTop.copy(chestCenter).add(new THREE.Vector3(0, 0.15, 0));
  }
  for (let it = 0; it < 5; it++) {
    const t = it / 4;
    const spinePt = torsoBot.clone().lerp(torsoTop, t);
    for (let ix = -1.5; ix <= 1.5; ix += 1) {
      torsoPoints.push(spinePt.clone().addScaledVector(camRight, ix * 0.085));
    }
  }

  return { headPoints, torsoPoints };
}

function evaluateOccluders(camera, castList, candidates, setSpec, target, heldMeshes = []) {
  camera.updateMatrixWorld(true);
  const projScreenMatrix = new THREE.Matrix4().multiplyMatrices(
    camera.projectionMatrix,
    camera.matrixWorldInverse
  );
  const frustum = new THREE.Frustum().setFromProjectionMatrix(projScreenMatrix);
  const isCar = setSpec?.id === 'set.car_interior';

  const activeMeshes = [];
  const proximityFlagged = new Set();

  for (const cand of candidates) {
    if (!isHierarchyVisible(cand.node)) continue;
    const camDist = cand.box.distanceToPoint(camera.position);
    const inFrustum = frustum.intersectsBox(cand.box);
    if (!inFrustum && gridPos(camDist) >= gridPos(0.35)) continue;

    if (gridPos(camDist) < gridPos(0.6)) {
      if (!(isCar && CAR_PROTECTED_NO_PROX_RE.test(cand.reportId))) {
        proximityFlagged.add(cand.id);
      }
    }
    if (inFrustum) {
      activeMeshes.push(...cand.meshes);
    }
  }

  const raycaster = new THREE.Raycaster();
  const flagged = new Set(proximityFlagged);
  const coverageBySubject = new Map();

  if (castList.length > 0) {
    for (const entry of castList) {
      const headCam = (entry.headWorld || entry.position).clone().applyMatrix4(camera.matrixWorldInverse);
      if (gridPos(headCam.z) >= gridPos(-0.05)) {
        coverageBySubject.set(entry.id, { headBlocked: 0, torsoBlocked: 0, inFront: false });
        continue;
      }

      const { headPoints, torsoPoints } = buildSubjectSamplePoints(entry, camera);
      const headHitsByCand = new Map();
      const torsoHitsByCand = new Map();
      let headBlockedAny = 0;
      let torsoBlockedAny = 0;

      const castRayBatch = (points, hitsMap, meshes) => {
        let blockedAny = 0;
        for (const pt of points) {
          const dir = pt.clone().sub(camera.position);
          const dist = dir.length();
          if (gridPos(dist) < gridPos(0.12)) continue;
          dir.normalize();
          raycaster.set(camera.position, dir);
          raycaster.near = 0.02;
          raycaster.far = dist - 0.079;
          const hits = raycaster.intersectObjects(meshes, false)
            .filter((h) => gridPos(h.distance) >= gridPos(0.02) && gridPos(h.distance) <= gridPos(dist - 0.08));
          if (hits.length > 0) {
            blockedAny++;
            const seenThisRay = new Set();
            for (const h of hits) {
              const cid = h.object.userData?._occluderId;
              if (cid && !seenThisRay.has(cid)) {
                seenThisRay.add(cid);
                hitsMap.set(cid, (hitsMap.get(cid) || 0) + 1);
              }
            }
          }
        }
        return blockedAny;
      };

      const headMeshes = heldMeshes.length ? activeMeshes.concat(heldMeshes) : activeMeshes;
      headBlockedAny = castRayBatch(headPoints, headHitsByCand, headMeshes);
      torsoBlockedAny = castRayBatch(torsoPoints, torsoHitsByCand, activeMeshes);

      for (const [cid, cnt] of headHitsByCand.entries()) {
        if (gridScore(cnt / headPoints.length) > gridScore(0.15)) flagged.add(cid);
      }
      for (const [cid, cnt] of torsoHitsByCand.entries()) {
        if (gridScore(cnt / torsoPoints.length) > gridScore(0.15)) flagged.add(cid);
      }

      coverageBySubject.set(entry.id, {
        headBlocked: headBlockedAny / headPoints.length,
        torsoBlocked: torsoBlockedAny / torsoPoints.length,
        inFront: true,
      });
    }
  } else if (target) {
    // Empty-cast scene: flag objects blocking the sightline cone to target.
    const camRight = new THREE.Vector3(1, 0, 0).applyQuaternion(camera.quaternion).normalize();
    const camUp = new THREE.Vector3(0, 1, 0).applyQuaternion(camera.quaternion).normalize();
    const coneHits = new Map();
    const totalRays = 25;
    for (let ix = -2; ix <= 2; ix++) {
      for (let iy = -2; iy <= 2; iy++) {
        const pt = target.clone().addScaledVector(camRight, ix * 0.12).addScaledVector(camUp, iy * 0.10);
        const dir = pt.sub(camera.position);
        const dist = dir.length();
        if (gridPos(dist) < gridPos(0.2)) continue;
        dir.normalize();
        raycaster.set(camera.position, dir);
        raycaster.near = 0.02;
        const farBound = Math.max(0.1, dist - 0.35);
        raycaster.far = farBound + 0.001;
        const hits = raycaster.intersectObjects(activeMeshes, false)
          .filter((h) => gridPos(h.distance) >= gridPos(0.02) && gridPos(h.distance) <= gridPos(farBound));
        const seen = new Set();
        for (const h of hits) {
          const cid = h.object.userData?._occluderId;
          if (cid && !seen.has(cid)) {
            seen.add(cid);
            coneHits.set(cid, (coneHits.get(cid) || 0) + 1);
          }
        }
      }
    }
    for (const [cid, cnt] of coneHits.entries()) {
      if (gridScore(cnt / totalRays) > gridScore(0.28)) {
        flagged.add(cid);
      }
    }
  }

  return { flagged, coverageBySubject };
}

function isCastInViewAndClear(camera, castList, shotLower) {
  camera.updateMatrixWorld(true);
  for (const c of castList) {
    const camPt = (c.headWorld || c.position).clone().applyMatrix4(camera.matrixWorldInverse);
    if (gridPos(camPt.z) >= gridPos(-0.22)) return false;
    if (shotLower === 'wide' || shotLower === 'extreme wide' || shotLower === 'medium') {
      const p = c.headWorld.clone().project(camera);
      if (gridScore(Math.abs(p.x)) > gridScore(0.94) || gridScore(Math.abs(p.y)) > gridScore(0.94)) return false;
    }
  }
  return true;
}

function measurePostHideCoverage(camera, castList, candidates, walls) {
  const activeMeshes = [];
  for (const cand of candidates) {
    if (!isHierarchyVisible(cand.node)) continue;
    activeMeshes.push(...cand.meshes);
  }
  for (const w of walls.values()) {
    if (!w.visible) continue;
    w.traverse((obj) => {
      if (obj.isMesh && !obj.userData?.isOutline) activeMeshes.push(obj);
    });
  }

  const raycaster = new THREE.Raycaster();
  const out = new Map();
  for (const entry of castList) {
    const headCam = (entry.headWorld || entry.position).clone().applyMatrix4(camera.matrixWorldInverse);
    if (gridPos(headCam.z) >= gridPos(-0.05)) {
      out.set(entry.id, { headVisible: 0, torsoVisible: 0 });
      continue;
    }
    const { headPoints, torsoPoints } = buildSubjectSamplePoints(entry, camera);
    let headClear = 0;
    for (const pt of headPoints) {
      const dir = pt.clone().sub(camera.position);
      const dist = dir.length();
      if (gridPos(dist) < gridPos(0.12)) { headClear++; continue; }
      raycaster.set(camera.position, dir.normalize());
      raycaster.near = 0.02;
      raycaster.far = dist - 0.079;
      const hits = raycaster.intersectObjects(activeMeshes, false)
        .filter((h) => gridPos(h.distance) >= gridPos(0.02) && gridPos(h.distance) <= gridPos(dist - 0.08));
      if (hits.length === 0) headClear++;
    }
    let torsoClear = 0;
    for (const pt of torsoPoints) {
      const dir = pt.clone().sub(camera.position);
      const dist = dir.length();
      if (gridPos(dist) < gridPos(0.12)) { torsoClear++; continue; }
      raycaster.set(camera.position, dir.normalize());
      raycaster.near = 0.02;
      raycaster.far = dist - 0.079;
      const hits = raycaster.intersectObjects(activeMeshes, false)
        .filter((h) => gridPos(h.distance) >= gridPos(0.02) && gridPos(h.distance) <= gridPos(dist - 0.08));
      if (hits.length === 0) torsoClear++;
    }
    out.set(entry.id, {
      headVisible: Math.round((headClear / headPoints.length) * 1000) / 1000,
      torsoVisible: Math.round((torsoClear / torsoPoints.length) * 1000) / 1000,
    });
  }
  return out;
}

function inActionFrame(entry, camera, tight) {
  const center = entry.headWorld || entry.position;
  const projected = center.clone().project(camera);
  if (gridScore(Math.abs(projected.x)) < gridScore(0.96)
      && gridScore(Math.abs(projected.y)) < gridScore(0.96)
      && gridScore(Math.abs(projected.z)) < gridScore(1)) return true;
  if (!tight || !entry.bounds) return false;
  const matrix = camera.projectionMatrix.clone().multiply(camera.matrixWorldInverse);
  return new THREE.Frustum().setFromProjectionMatrix(matrix).intersectsBox(entry.bounds);
}

function recoverActionVisibility({
  camera, target, castList, candidates, walls, setSpec, camSpec, foreground, background, applyHidden, obstacles,
}) {
  const initial = { position: camera.position.clone(), target, fov: camera.fov };
  const shot = String(camSpec.shot).toLowerCase();
  const tight = shot.includes('close-up');
  const primaryId = typeof camSpec.look_at === 'string' ? camSpec.look_at.split('.')[0] : null;
  const primary = castList.find((entry) => entry.id === primaryId) || castList[0];
  const anchor = castList.find((entry) => camSpec.from?.behind === entry.id && entry.spec?.facing?.through);
  const readable = camSpec.readable_cast === true;
  const faceFraming = /^(?:extreme |medium )?close-up$/.test(shot) &&
    !String(camSpec.look_at).endsWith('.hands');
  const headShot = readable && faceFraming && primary?.headWorld && primary?.hipsWorld;
  const angled = readable && ['low', 'high'].includes(camSpec.from?.height);
  const clearSightlines = readable && (shot === 'medium' || foreground != null || headShot);
  const heldMeshes = [];
  if (clearSightlines) {
    for (const entry of castList) {
      entry.charRoot?.traverse((node) => {
        if (node.name.startsWith('held_') && (node.userData.pickInfo?.kind === 'prop' || node.userData.pickInfo?.heldPropId)) {
          heldMeshes.push(...collectMeshesAndBox(node).meshes);
        }
      });
    }
  }
  const requiredCast = headShot ? [primary] : castList;
  if (headShot) {
    initial.target = primary.headWorld.clone().lerp(primary.hipsWorld, 0.15);
    const span = Math.max(0.33, primary.headWorld.distanceTo(primary.hipsWorld) * 0.82);
    const angle = 2 * Math.atan(span / (2 * initial.position.distanceTo(initial.target))) / DEG2RAD;
    initial.fov = Math.min(initial.fov, Math.max(8, angle));
    target = initial.target;
  }
  const opening = setSpec?.openings?.find((item) => item.id === camSpec.outside_opening);
  const openingPoint = opening?.position && new THREE.Vector3(...opening.position);
  const outward = opening?.through_dir && new THREE.Vector3(...opening.through_dir).normalize();
  const groupAim = new THREE.Vector3();
  for (const person of castList) groupAim.add(person.headWorld || person.position);
  groupAim.divideScalar(castList.length);
  const viewPoint = (person) => person.headWorld || person.position;

  function readableFrame(entry) {
    if (entry === foreground) {
      const shoulder = entry.chestWorld || viewPoint(entry).clone().lerp(entry.hipsWorld || entry.position, 0.29);
      const projection = shoulder.clone().project(camera);
      return Math.abs(projection.x) < 1.2 && Math.abs(projection.y) < 0.96 && Math.abs(projection.z) < 1;
    }
    const points = [viewPoint(entry)];
    if (entry.hipsWorld) {
      points.push(tight ? viewPoint(entry).clone().lerp(entry.hipsWorld, 0.36) : entry.hipsWorld);
    }
    if (!tight && entry.bounds) {
      const body = entry.bounds.getCenter(new THREE.Vector3());
      points.push(body);
      if (/^pose\.(?:kneel_|crouch_|lie_|walk_|run_|sit_floor$)/.test(entry.spec?.pose || '')) {
        // A low gesture is only readable when the frame includes its support.
        points.push(body.clone().lerp(new THREE.Vector3(body.x, entry.bounds.min.y, body.z), 0.92));
      }
    }
    return points.every((point) => {
      const view = point.clone().project(camera);
      return Math.abs(view.x) < 0.95 && Math.abs(view.y) < 0.95 && Math.abs(view.z) < 1;
    });
  }

  function visible(coverage) {
    return requiredCast.filter((entry) => {
      const data = coverage.get(entry.id);
      if (readable && entry !== foreground) {
        return data && data.headVisible >= 0.85 && data.torsoVisible >= 0.65 && readableFrame(entry);
      }
      return data && (data.headVisible >= 0.85 || data.torsoVisible >= 0.85)
        && (readable && entry === foreground ? readableFrame(entry)
          : inActionFrame(entry, camera, tight && entry.id !== primary.id));
    });
  }

  function apply(candidate) {
    camera.position.copy(candidate.position);
    camera.fov = candidate.fov;
    camera.updateProjectionMatrix();
    camera.lookAt(candidate.target);
    camera.updateMatrixWorld(true);
    for (const item of candidates) item.node.visible = true;
    const hiddenWalls = hideOccludingWalls(camera, castList, walls);
    const evaluated = evaluateOccluders(camera, castList, candidates, setSpec, candidate.target, heldMeshes);
    const hiddenObjects = applyHidden(evaluated.flagged);
    const subjectCoverage = measurePostHideCoverage(camera, castList, candidates, walls);
    const obstruction = clearSightlines ? Math.max(0, ...requiredCast.map((entry) => {
      const coverage = evaluated.coverageBySubject.get(entry.id);
      if (!coverage?.inFront) return 0;
      return Math.max(coverage.headBlocked, headShot ? 0 : coverage.torsoBlocked * 0.6);
    })) : 0;
    return { hiddenWalls, hiddenObjects, subjectCoverage, target: candidate.target, obstruction };
  }

  let best = initial;
  let result = apply(initial);
  let seen = visible(result.subjectCoverage);
  const clear = (trial) => seen.length === requiredCast.length && trial.obstruction <= 0.15;
  const scoreView = (trial) => seen.length + (seen.includes(primary) ? 0.5 : 0) - trial.obstruction * 0.4;
  if (clear(result)) return result;
  let bestScore = scoreView(result);
  const isCar = setSpec?.id === 'set.car_interior';
  const pivot = tight ? target : groupAim;
  const offset = initial.position.clone().sub(pivot).setY(0);
  if (offset.length() < 0.4) offset.set(0, 0, 1.25);
  if (isCar) offset.setLength(Math.max(0.85, offset.length()));

  const room = setSpec?.interior || isCar ? setSpec : { ...setSpec, interior: true };
  const angles = [0, 25, -25, 50, -50, 78, -78, 105, -105, 145, -145, 180];
  const keepShotSize = tight || foreground != null;
  const aimChoices = keepShotSize ? [target, target.clone().lerp(groupAim, 0.25)]
    : [target, groupAim.clone().add(new THREE.Vector3(0, -0.16, 0))];
  const distances = isCar ? [1.0, 1.5] : [1.0, 1.35, 1.75];
  const heights = angled ? [0] : foreground ? [0, -0.25] : headShot ? [0, 0.25, 0.5, -0.2]
    : isCar ? [0, 0.28, -0.2] : [0, 0.38, 0.75];
  const trialKeys = new Set();
  function validPosition(position) {
    if (openingPoint && outward && position.clone().sub(openingPoint).dot(outward) < 0.25) return false;
    if (background && !isBehindForeground(position, viewPoint(foreground), viewPoint(background), foreground.yaw)) return false;
    if (anchor) {
      const yaw = (anchor.yaw || 0) * DEG2RAD;
      const forward = new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw));
      if (position.clone().sub(anchor.position).dot(forward) >= -0.1) return false;
    }
    return true;
  }
  search: for (const scale of distances) {
    for (const azimuth of angles) {
      for (const dy of heights) {
        let position = pivot.clone().addScaledVector(offset.clone().applyAxisAngle(WORLD_UP, azimuth * DEG2RAD), scale);
        position.y = initial.position.y + dy;
        if (!opening) position = clampInsideRoom(position, room, isCar ? 0.13 : foreground ? 0.08 : 0.22, isCar);
        if (!validPosition(position)) continue;
        for (const aim of aimChoices) {
          const fov = keepShotSize ? initial.fov : Math.max(initial.fov, isCar ? 72 : 63);
          const candidate = { position, target: aim, fov };
          const key = [...position.toArray(), ...aim.toArray()].map(gridPos).join(',');
          if (trialKeys.has(key)) continue;
          trialKeys.add(key);
          camera.position.copy(position);
          camera.fov = fov;
          camera.updateProjectionMatrix();
          camera.lookAt(aim);
          camera.updateMatrixWorld(true);
          if (obstacles && !isCameraClear(position, camera, obstacles)) continue;
          if (readable ? !readableFrame(primary) : !inActionFrame(primary, camera, false)) continue;
          if (requiredCast.filter((entry) => inActionFrame(entry, camera, tight && entry !== primary)).length < Math.floor(bestScore)) continue;
          const candidateResult = apply(candidate);
          seen = visible(candidateResult.subjectCoverage);
          const score = scoreView(candidateResult);
          if (score > bestScore) {
            best = candidate;
            bestScore = score;
          }
          if (clear(candidateResult)) break search;
        }
      }
    }
  }
  if (bestScore < requiredCast.length) {
    // The requested side or tight subject may be impossible after a cast move.
    // Search around the actual cast without the original side constraint.
    const aim = groupAim.clone().lerp(primary.hipsWorld || primary.position, 0.22);
    const radius = Math.max(1.35, ...castList.map((entry) => viewPoint(entry).distanceTo(aim))) + 1;
    const groupOffset = initial.position.clone().sub(groupAim).setY(0);
    if (groupOffset.lengthSq() < 0.04) groupOffset.set(0, 0, 1);
    fallback: for (const distance of [radius, radius * 1.5, radius * 2]) {
      for (const azimuth of angles) {
        for (const dy of angled ? [0] : [0, 0.6, -0.35]) {
          const offset = groupOffset.clone().setLength(distance).applyAxisAngle(WORLD_UP, azimuth * DEG2RAD);
          const position = groupAim.clone().add(offset);
          position.y = angled ? initial.position.y : Math.max(0.38, groupAim.y + dy);
          const clamped = opening ? position : clampInsideRoom(position, room, 0.13, isCar);
          if (readable && !validPosition(clamped)) continue;
          const fov = readable && tight ? initial.fov : Math.max(initial.fov, isCar ? 78 : 67);
          camera.position.copy(clamped);
          camera.fov = fov;
          camera.updateProjectionMatrix();
          camera.lookAt(aim);
          camera.updateMatrixWorld(true);
          if (obstacles && !isCameraClear(clamped, camera, obstacles)) continue;
          if (!requiredCast.every((entry) => inActionFrame(entry, camera, false))) continue;
          const candidate = { position: clamped, target: aim, fov };
          const candidateResult = apply(candidate);
          seen = visible(candidateResult.subjectCoverage);
          const score = scoreView(candidateResult);
          if (score > bestScore) {
            best = candidate;
            bestScore = score;
          }
          if (clear(candidateResult)) break fallback;
        }
      }
    }
  }
  return apply(best);
}

/**
 * Resolve sightline obstructions:
 * - Hide walls via `hideOccludingWalls`.
 * - Identify non-cast objects covering > 15% of subject head/torso or within 0.6 m of camera.
 * - If hiding would remove something a cast member holds, sits on, or leans on, move camera along its arc.
 * - Hide flagged non-protected objects and return `{ hiddenWalls, hiddenObjects, subjectCoverage }`.
 */
export function resolveCameraAndHideOccluders({
  camera,
  finalCam,
  camSpec,
  castList,
  setGroup,
  staticPropGroups,
  walls,
  setSpec,
  checkOnly = false,
}) {
  const candidates = collectCandidateOccluders(setGroup, staticPropGroups, castList, setSpec);
  const candById = new Map(candidates.map((c) => [c.id, c]));
  if (!checkOnly) for (const c of candidates) c.node.visible = true;
  if (camSpec?.verify_visibility && !camSpec.pinned) {
    return verifyDescriptionVisibility({
      camera, finalCam, camSpec, castList, candidates, setGroup, staticPropGroups, walls, setSpec, checkOnly,
    });
  }

  const shotLower = String(camSpec?.shot || '').toLowerCase().trim();
  const isPOV = shotLower === 'pov' || camSpec?.side_intent === 'pov';
  const isCar = setSpec?.id === 'set.car_interior';
  const foreground = camSpec?.side_intent === 'over_shoulder'
    ? castList.find((entry) => entry.id === camSpec.from?.behind) : null;
  const background = foreground && typeof camSpec.look_at === 'string'
    ? castList.find((entry) => entry.id === camSpec.look_at.split('.')[0]) : null;
  const target = finalCam.target.clone();
  let hiddenWalls = hideOccludingWalls(camera, castList, walls);
  let obstacles = null;
  if (camSpec?.geometry_clearance && !camSpec?.pinned) {
    const props = [...(staticPropGroups || [])];
    for (const cast of castList) {
      cast.charRoot?.traverse((node) => {
        if (node.name.startsWith('held_') && node.userData.pickInfo?.kind === 'prop') props.push(node);
      });
    }
    obstacles = cameraObstacles(setGroup, props);
    const insideVehicle = isCar && camSpec.inside_vehicle;
    const requestedPosition = camera.position.clone();
    const accepts = (point) =>
      (!isPOV || gridPos(requestedPosition.distanceTo(point)) <= gridPos(0.5)) &&
      (!insideVehicle || gridPos(clampInsideRoom(point, setSpec, 0.12, true).distanceTo(point)) === 0);
    const clear = clearCameraPosition(camera.position, target, camera, obstacles, accepts);
    if (clear) {
      camera.position.copy(clear);
      camera.lookAt(target);
      camera.updateMatrixWorld(true);
      finalCam.position.copy(clear);
      hiddenWalls = hideOccludingWalls(camera, castList, walls);
    }
  }
  const origPos = finalCam.position.clone();

  let evalRes = evaluateOccluders(camera, castList, candidates, setSpec, target);

  const hasProtectedFlagged = (flaggedSet) => {
    for (const cid of flaggedSet) {
      if (candById.get(cid)?.protectedByCast) return true;
    }
    return false;
  };

  const hasSoftArcFlagged = (flaggedSet) => {
    for (const cid of flaggedSet) {
      const c = candById.get(cid);
      if (c && SOFT_ARC_FURN_RE.test(c.reportId)) return true;
    }
    return false;
  };

  const needsClearSightline = (evaluation) => camSpec?.readable_cast === true && shotLower === 'medium' &&
    [...evaluation.coverageBySubject.values()].some((subject) => subject.headBlocked > 0.12 || subject.torsoBlocked > 0.22);
  // Try an unobstructed angle before hiding furniture in a storyboard panel.
  if (!camSpec?.pinned && !camSpec?.outside_opening &&
      (hasProtectedFlagged(evalRes.flagged) || hasSoftArcFlagged(evalRes.flagged) || needsClearSightline(evalRes)) && !isPOV) {
    const needStrict = hasProtectedFlagged(evalRes.flagged);
    const pivot = target.clone();
    const offset = origPos.clone().sub(pivot);
    const horiz = new THREE.Vector3(offset.x, 0, offset.z);
    const maxY = setSpec?.interior && setSpec?.size ? setSpec.size[1] - 0.25 : 5.0;
    const azDeltas = [18, -18, 36, -36, 56, -56, 82, -82, 110, -110, 140, -140, 170];
    const dyList = ['low', 'high'].includes(camSpec.from?.height) ? [0]
      : foreground && camSpec?.readable_cast ? [0, -0.15] : [0, 0.28, 0.55, -0.15];
    const distScales = hasSoftArcFlagged(evalRes.flagged) && !needStrict ? [1.0, 0.78, 1.25] : [1.0];

    let chosenPos = null;
    let chosenWalls = hiddenWalls;
    let chosenEval = evalRes;
    let bestFacingSum = -Infinity;

    for (const distScale of distScales) {
      for (const dy of dyList) {
        for (const azDeg of azDeltas) {
          const rot = horiz.clone().applyAxisAngle(WORLD_UP, azDeg * DEG2RAD).multiplyScalar(distScale);
          let candPos = new THREE.Vector3(
            pivot.x + rot.x,
            THREE.MathUtils.clamp(origPos.y + dy, 0.35, maxY),
            pivot.z + rot.z
          );
          if (camSpec?.inside_vehicle && isCar) {
            candPos = clampInsideRoom(candPos, setSpec, 0.12, true);
          } else if (!isCar && setSpec?.interior) {
            candPos = clampInsideRoom(candPos, setSpec, foreground ? 0.08 : 0.28);
          }
          if (background && !isBehindForeground(candPos, foreground.headWorld, background.headWorld, foreground.yaw)) continue;
          if (camSpec?.frame_action && !setSpec?.interior) {
            candPos = clampInsideRoom(candPos, { ...setSpec, interior: true }, 0.06);
          }
          camera.position.copy(candPos);
          camera.lookAt(target);
          camera.updateMatrixWorld(true);

          if (obstacles && !isCameraClear(candPos, camera, obstacles)) continue;
          if (castList.length > 0 && !isCastInViewAndClear(camera, castList, shotLower)) {
            continue;
          }

          const candWalls = hideOccludingWalls(camera, castList, walls);
          const candEval = evaluateOccluders(camera, castList, candidates, setSpec, target);
          const ok = needStrict
            ? !hasProtectedFlagged(candEval.flagged)
            : (!hasProtectedFlagged(candEval.flagged) && !hasSoftArcFlagged(candEval.flagged));
          if (ok && !needsClearSightline(candEval)) {
            let fSum = 0;
            for (const c of castList) {
              const yawRad = (c.yaw || 0) * DEG2RAD;
              const fwdX = -Math.sin(yawRad);
              const fwdZ = -Math.cos(yawRad);
              const dx = candPos.x - c.position.x;
              const dz = candPos.z - c.position.z;
              const d = Math.hypot(dx, dz) || 1;
              fSum += (fwdX * dx + fwdZ * dz) / d;
            }
            if (!chosenPos || (needStrict && gridScore(fSum) > gridScore(bestFacingSum + 0.35))) {
              chosenPos = candPos;
              chosenWalls = candWalls;
              chosenEval = candEval;
              bestFacingSum = fSum;
            }
            if (!needStrict || gridScore(bestFacingSum) > gridScore(0.4)) break;
          }
        }
        if (chosenPos && (!needStrict || gridScore(bestFacingSum) > gridScore(0.4))) break;
      }
      if (chosenPos && (!needStrict || gridScore(bestFacingSum) > gridScore(0.4))) break;
    }

    if (chosenPos) {
      camera.position.copy(chosenPos);
      camera.lookAt(target);
      camera.updateMatrixWorld(true);
      hiddenWalls = chosenWalls;
      evalRes = chosenEval;
    } else {
      camera.position.copy(origPos);
      camera.lookAt(target);
      camera.updateMatrixWorld(true);
      hiddenWalls = hideOccludingWalls(camera, castList, walls);
      evalRes = evaluateOccluders(camera, castList, candidates, setSpec, target);
    }
  }

  // Hide flagged objects that are free to move out of the camera's view.
  const applyHidden = (flagged) => {
    const hidden = [];
    for (const cid of [...flagged].sort()) {
      const cand = candById.get(cid);
      if (!cand || cand.protectedByCast) continue;
      cand.node.visible = false;
      hidden.push(cand.reportId);
    }
    return hidden;
  };
  if (camSpec?.frame_action && !camSpec.pinned && !isPOV && castList.length) {
    const recovered = recoverActionVisibility({
      camera, target, castList, candidates, walls, setSpec, camSpec, foreground, background, applyHidden, obstacles,
    });
    finalCam.position.copy(camera.position);
    finalCam.target.copy(recovered.target);
    finalCam.fov = camera.fov;
    finalCam.lens_mm = Math.round(100 * fovDegToLensMm(camera.fov)) / 100;
    return recovered;
  }
  if (obstacles) finalCam.position.copy(camera.position);
  const hiddenObjects = applyHidden(evalRes.flagged);
  const subjectCoverage = measurePostHideCoverage(camera, castList, candidates, walls);
  return { hiddenWalls, hiddenObjects, subjectCoverage };
}

/**
 * Recompute wall and object occluder hiding for the current camera without moving it.
 * Never hides cast-protected objects or anything in `excludedNodes` (e.g. a dragged item).
 */
export function hideOccludersForView({
  camera,
  target,
  castList,
  setGroup,
  staticPropGroups,
  walls,
  setSpec,
  excludedNodes = [],
}) {
  const candidates = collectCandidateOccluders(setGroup, staticPropGroups, castList, setSpec);
  for (const c of candidates) c.node.visible = true;

  const hiddenWalls = hideOccludingWalls(camera, castList, walls);
  const evalRes = evaluateOccluders(camera, castList, candidates, setSpec, target);
  const excludedSet = new Set(excludedNodes.filter(Boolean));
  const candById = new Map(candidates.map((c) => [c.id, c]));

  const hiddenObjects = [];
  for (const cid of [...evalRes.flagged].sort()) {
    const cand = candById.get(cid);
    if (!cand || cand.protectedByCast || excludedSet.has(cand.node)) continue;
    cand.node.visible = false;
    hiddenObjects.push(cand.reportId);
  }
  return { hiddenWalls, hiddenObjects };
}
