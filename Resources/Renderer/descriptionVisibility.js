import * as THREE from './vendor/three/build/three.module.js';
import { isTransparentOrGlassMesh } from './normalize.js';
import { cameraOpening, cameraSide, clampInsideRoom, fovDegToLensMm, isBehindForeground } from './cameraResolver.js';
import { cameraObstacles, isCameraClear } from './cameraClearance.js';

const up = new THREE.Vector3(0, 1, 0);
const degrees = Math.PI / 180;

function meshesFor(node, includeTransparent = false) {
  const meshes = [];
  node?.traverseVisible((object) => {
    if (object.isMesh && !object.userData.isOutline && (includeTransparent || !isTransparentOrGlassMesh(object))) {
      meshes.push(object);
    }
  });
  return meshes;
}

function posedOccluder(mesh) {
  if (!mesh.isSkinnedMesh) return mesh;
  // A sightline search tests many cameras against one pose.  Skin vertices once
  // for the search instead of reskinning each triangle on every ray.
  const source = mesh.geometry;
  const count = source.getAttribute('position').count;
  const positions = new Float64Array(count * 3);
  const vertex = new THREE.Vector3();
  for (let index = 0; index < count; index++) {
    mesh.getVertexPosition(index, vertex).toArray(positions, index * 3);
  }
  const geometry = new THREE.BufferGeometry();
  geometry.setAttribute('position', new THREE.BufferAttribute(positions, 3));
  geometry.setIndex(source.index);
  geometry.groups = source.groups;
  geometry.drawRange = source.drawRange;
  const proxy = new THREE.Mesh(geometry, mesh.material);
  proxy.layers.mask = mesh.layers.mask;
  proxy.matrixWorld.copy(mesh.matrixWorld);
  return proxy;
}

function measureObject(node, id, kind, owner = null) {
  const meshes = meshesFor(node, kind === 'prop');
  if (!meshes.length) return null;
  const bounds = new THREE.Box3();
  for (const mesh of meshes) {
    if (!mesh.geometry.boundingBox) mesh.geometry.computeBoundingBox();
    bounds.union(mesh.geometry.boundingBox.clone().applyMatrix4(mesh.matrixWorld));
  }
  if (bounds.isEmpty()) return null;
  const center = bounds.getCenter(new THREE.Vector3());
  const size = bounds.getSize(new THREE.Vector3());
  const points = [center];
  for (const x of [-0.32, 0.32]) {
    for (const y of [-0.26, 0.26]) {
      for (const z of [-0.32, 0.32]) {
        points.push(center.clone().add(new THREE.Vector3(x, y, z).multiply(size)));
      }
    }
  }
  return { id, kind, owner, node, bounds, meshes, points, center };
}

function inView(point, camera) {
  const p = point.clone().project(camera);
  return Math.abs(p.x) < 0.98 && Math.abs(p.y) < 0.98 && p.z > -1 && p.z < 1;
}

// Search with the original lens first. The second pass widens by one lens step.
export function verifyDescriptionVisibility({
  camera, finalCam, camSpec, castList, candidates, setGroup, staticPropGroups = [], walls, setSpec, checkOnly = false,
}) {
  const pov = camSpec.side_intent === 'pov' || /^pov$/i.test(camSpec.shot);
  const close = /close-up/i.test(camSpec.shot) || String(camSpec.look_at).endsWith('.hands') || Boolean(camSpec.tight_subject);
  const foreground = camSpec.side_intent === 'over_shoulder'
    ? castList.find((entry) => entry.id === camSpec.from?.behind) : null;
  const focusID = typeof camSpec.look_at === 'string' ? camSpec.look_at.split('.')[0] : null;
  const focus = castList.find((entry) => entry.id === focusID);
  const windowObserver = castList.find((entry) => entry.id === camSpec.from?.behind && entry.spec?.facing?.through);
  const exteriorID = camSpec.vantage_opening || camSpec.outside_opening;
  const opening = cameraOpening(setSpec, exteriorID);
  const constrained = Boolean(camSpec.vantage || opening || foreground || pov);
  const preferFaces = camSpec.prefer_visible_faces && !constrained;
  const angled = ['low', 'high'].includes(camSpec.from?.height);
  const initialPosition = camera.position.clone();
  const initialTarget = finalCam.target.clone();
  const initialFov = camera.fov;
  const exterior = Boolean(opening?.position && opening?.through_dir);
  const wallPoint = exterior ? new THREE.Vector3(...opening.position) : null;
  const normal = exterior ? new THREE.Vector3(...opening.through_dir).normalize() : null;
  const interior = setSpec.interior === true;
  const dashboard = interior && !exterior && camSpec.inside_vehicle && !constrained
    ? setSpec.spots?.find((spot) => spot.id === 'dashboard') : null;
  const obstacles = cameraObstacles(setGroup, candidates.filter((candidate) => candidate.isStaticProp).map((candidate) => candidate.node));
  const wallObjects = [...walls.values()].map((node) => measureObject(node, node.name, 'wall')).filter(Boolean);
  const furniture = new Set(camSpec.required_furniture || []);
  const propIDs = new Set(camSpec.required_props || []);
  const measuredProps = [];
  const heldObjects = [];
  const actorObjects = castList.map((entry) => {
    entry.charRoot?.traverseVisible((node) => {
      const info = node.userData.pickInfo;
      const id = info?.heldPropId || (info?.kind === 'prop' ? info.id : null);
      if (!id || !node.name.startsWith('held_')) return;
      const held = measureObject(node, id, 'prop', entry);
      if (held) {
        heldObjects.push({ ...held, meshes: meshesFor(node) });
        if (propIDs.has(id)) measuredProps.push(held);
      }
    });
    return {
      owner: entry, node: entry.charRoot, bounds: entry.bounds,
      meshes: meshesFor(entry.charRoot).filter((mesh) => !heldObjects.some((held) => held.meshes.includes(mesh))),
    };
  });
  if (castList.length > 1 || measuredProps.length) {
    for (const actor of actorObjects) actor.meshes = actor.meshes.map(posedOccluder);
  }
  const requiredFurniture = candidates.flatMap((candidate) => {
    if (candidate.isStaticProp || !furniture.has(candidate.reportId)) return [];
    const target = measureObject(candidate.node, candidate.reportId, 'furniture');
    return target ? [target] : [];
  });
  const requiredStaticProps = staticPropGroups.filter((node) => propIDs.has(node.name))
    .map((node) => measureObject(node, node.name, 'prop')).filter(Boolean);
  const requiredSetParts = wallObjects.filter((wall) => furniture.has(wall.id))
    .map((wall) => ({ ...wall, kind: 'set' }));
  const requiredObjects = [...requiredFurniture, ...requiredStaticProps, ...measuredProps, ...requiredSetParts];
  const missing = [...furniture, ...propIDs].filter((id) => !requiredObjects.some((object) => object.id === id));
  const tightSubject = close && castList.find((entry) => entry.id === camSpec.tight_subject);
  const faceShot = tightSubject && (tightSubject.headWorld || tightSubject.headBoneWorld);
  const headAim = faceShot && faceShot.clone().lerp(tightSubject.chestWorld || faceShot, 0.26);
  const headSize = faceShot && Math.max(0.27, Math.min(0.48,
    faceShot.distanceTo(tightSubject.chestWorld || faceShot) * 1.12 + 0.12));
  if (headAim) headAim.y += 0.035;
  const closeFramingPoints = headAim ? [
    faceShot.clone().addScaledVector(up, headSize * 0.32),
    tightSubject.chestWorld || faceShot,
    ...measuredProps.filter((item) => item.owner === tightSubject &&
      (camSpec.frame_action || Math.abs(item.center.y - headAim.y) <= headSize * 0.75)).flatMap((item) => item.points),
  ] : [];
  const closeHeldProp = tightSubject && measuredProps.some((item) => item.owner === tightSubject);
  const requiredActors = tightSubject ? [tightSubject] : castList.filter((entry) => !pov || entry.id !== camSpec.from?.behind);
  const landmarks = !pov && setGroup ? (setSpec.landmarks || []).flatMap((name) => {
    const node = setGroup.getObjectByName(name);
    if (!node) return [];
    const bounds = new THREE.Box3().setFromObject(node);
    return bounds.isEmpty() ? [] : [{ center: bounds.getCenter(new THREE.Vector3()),
      size: bounds.getSize(new THREE.Vector3()) }];
  }) : [];
  const routes = (camSpec.required_route || []).flatMap((id) => {
    const node = setGroup?.getObjectByName(id);
    const route = measureObject(node, id, 'route');
    if (!route) return [];
    const { min, max } = route.bounds;
    const along = max.x - min.x > max.z - min.z ? 'x' : 'z';
    const points = Array.from({ length: 9 }, (_, index) => {
      const point = route.center.clone().setY(max.y + 0.01);
      point[along] = THREE.MathUtils.lerp(min[along], max[along], (index + 0.5) / 9);
      return point;
    });
    return [{ ...route, points }];
  });
  const showEnvironment = camSpec.show_environment && !close && !pov;
  const wholeBodies = !close && !pov ? requiredActors.filter((entry) => entry.bounds &&
    (showEnvironment || entry.poseEntry?.group === 'locomotion') && entry !== foreground) : [];
  const bodyLimits = wholeBodies.map((entry) => {
    const head = (entry.headWorld || entry.position).clone();
    head.y = Math.max(head.y, entry.bounds.max.y - 0.025);
    const feet = new THREE.Vector3(entry.position.x, entry.bounds.min.y + 0.035, entry.position.z);
    return [head, feet];
  });
  const strides = new Map(wholeBodies.flatMap((entry) => {
    if (entry.poseEntry?.group !== 'locomotion') return [];
    const points = ['calf_l', 'calf_r', 'foot_l', 'foot_r'].map((name) => entry.bones?.get(name))
      .filter(Boolean).map((bone) => bone.getWorldPosition(new THREE.Vector3()));
    return points.length ? [[entry.id, points]] : [];
  }));
  const lowActors = new Map(requiredActors.flatMap((entry) => {
    if (close || !/^pose\.(?:kneel|crouch)/.test(entry.spec?.pose || '')) return [];
    const knees = ['calf_l', 'calf_r'].map((bone) => entry.bones?.get(bone))
      .filter(Boolean).map((bone) => bone.getWorldPosition(new THREE.Vector3()));
    return knees.length ? [[entry.id, knees]] : [];
  }));
  const soloTraveler = !close && !constrained && requiredActors.length === 1 && camSpec.from?.front
    ? requiredActors.find((entry) => entry.poseEntry?.group === 'locomotion' && entry.spec?.facing?.toward === 'camera')
    : null;
  const strideFloor = soloTraveler?.bounds && new THREE.Vector3(
    soloTraveler.position.x, soloTraveler.bounds.min.y + 0.06, soloTraveler.position.z,
  );
  const strideHead = strideFloor && new THREE.Vector3(
    soloTraveler.position.x, soloTraveler.bounds.max.y, soloTraveler.position.z,
  );
  const blockers = candidates.concat(wallObjects, heldObjects, actorObjects).filter((item) => item.bounds || item.box);
  const ray = new THREE.Raycaster();
  const direction = new THREE.Vector3();
  const hitPoint = new THREE.Vector3();
  const intersections = [];
  const cutCandidates = new Set(candidates.filter((item) => !item.protectedByCast &&
    !furniture.has(item.reportId) && !propIDs.has(item.reportId) && !item.isStaticProp));
  const obstructions = new Map();

  function blocked(point, item, owner, includeOwner) {
    direction.copy(point).sub(camera.position);
    const distance = direction.length();
    if (distance < 0.12) return false;
    ray.set(camera.position, direction.divideScalar(distance));
    ray.near = camera.near;
    ray.far = distance - 0.045;
    for (const blocker of blockers) {
      const bounds = blocker.bounds || blocker.box;
      if (blocker.node === item || (owner && !includeOwner && blocker.owner === owner) ||
          !blocker.node?.visible || !ray.ray.intersectBox(bounds, hitPoint) ||
          (!bounds.containsPoint(camera.position) && hitPoint.distanceTo(camera.position) > ray.far)) continue;
      intersections.length = 0;
      ray.intersectObjects(blocker.meshes, false, intersections);
      if (intersections.length) {
        if (cutCandidates.has(blocker)) obstructions.set(blocker, (obstructions.get(blocker) || 0) + 1);
        return true;
      }
    }
    return false;
  }

  function samples(points, node, owner, includeOwner = false) {
    const framed = points.filter((point) => inView(point, camera));
    const seen = framed.filter((point) => !blocked(point, node, owner, includeOwner)).length;
    return { inFrustum: framed.length / points.length >= 0.6, visible: seen / points.length };
  }

  const framedPoint = (entry) => entry.headWorld || entry.position;
  function facePenalty() {
    if (!preferFaces) return 0;
    let penalty = 0;
    for (const entry of requiredActors) {
      if (entry.spec?.pose === 'pose.lie_floor_back' && !angled && entry.spec?.facing?.toward !== 'away_from_camera') {
        const head = framedPoint(entry);
        const offset = camera.position.clone().sub(head);
        const axis = head.clone().sub(entry.hipsWorld || entry.position).setY(0).normalize();
        const alongBody = offset.clone().setY(0).normalize().dot(axis);
        penalty += Math.max(0, 0.40 - offset.normalize().y) * 1.6 + Math.max(0, -0.30 - alongBody) * 0.65;
        continue;
      }
      if (['camera', 'away_from_camera'].includes(entry.spec?.facing?.toward) ||
          /^pose\.lie/.test(entry.spec?.pose || '')) continue;
      const yaw = (entry.yaw || 0) * degrees;
      const cameraOffset = camera.position.clone().sub(framedPoint(entry)).setY(0).normalize();
      const headDirection = entry.headBoneWorld && framedPoint(entry).clone().sub(entry.headBoneWorld).setY(0);
      const direction = headDirection && headDirection.lengthSq() > 0.0009
        ? headDirection.normalize().dot(cameraOffset)
        : -Math.sin(yaw) * cameraOffset.x - Math.cos(yaw) * cameraOffset.z;
      penalty += Math.max(0, -0.12 - direction);
    }
    return penalty * 0.65 / Math.max(1, requiredActors.length);
  }

  function evaluate() {
    obstructions.clear();
    const subjectCoverage = new Map();
    const visibility = [];
    let obstructionPenalty = 0;
    const right = new THREE.Vector3(1, 0, 0).applyQuaternion(camera.quaternion);
    const measureActor = (entry) => {
      const head = framedPoint(entry);
      const hip = entry.hipsWorld || entry.position;
      const chest = entry.chestWorld || head.clone().lerp(hip, 0.3);
      const offsets = (point, width) => [-width, 0, width].map((offset) => point.clone().addScaledVector(right, offset));
      const headSamples = samples(offsets(head, 0.055), entry.charRoot, entry, true);
      const torsoSamples = samples([...offsets(chest, 0.09), ...offsets(chest.clone().lerp(hip, 0.45), 0.11)],
                                   entry.charRoot, entry, true);
      const shoulder = entry === foreground;
      const inFrustum = shoulder ? torsoSamples.inFrustum || headSamples.inFrustum : headSamples.inFrustum;
      let visible = shoulder ? Math.max(headSamples.visible, torsoSamples.visible)
        : headSamples.visible * 0.55 + (close && !torsoSamples.inFrustum ? headSamples.visible : torsoSamples.visible) * 0.45;
      if (closeHeldProp && entry === tightSubject) {
        const lowerFace = head.clone().addScaledVector(up, -headSize * 0.15);
        const lowerFaceSamples = samples(offsets(lowerFace, 0.045), entry.charRoot, entry, true);
        obstructionPenalty += Math.max(0, headSamples.visible - lowerFaceSamples.visible) * 1.4;
      }
      if (!shoulder && !close && camSpec.frame_action) {
        // A clear head can mask a clipped torso in the aggregate visibility score.
        const visibleBody = Math.min(headSamples.visible, torsoSamples.visible);
        obstructionPenalty += Math.max(0, 0.95 - visibleBody) * 1.5;
      }
      const knees = lowActors.get(entry.id);
      if (knees && !shoulder) {
        const nearSurface = knees.map((point) => point.clone().lerp(camera.position, 0.035));
        const readableKnees = nearSurface.some((point) => inView(point, camera) && !blocked(point, entry.charRoot, entry, false));
        if (!readableKnees) visible *= 0.59;
      }
      const stride = strides.get(entry.id);
      if (stride && !stride.some((point) => inView(point, camera) && !blocked(point, entry.charRoot, entry, false))) {
        visible *= 0.59;
      }
      const lowPose = /^pose\.(?:kneel|crouch|lie)/.test(entry.spec?.pose || '');
      const floor = lowPose && entry.bounds ? new THREE.Vector3(entry.position.x, entry.bounds.min.y, entry.position.z) : null;
      const supportInFrame = close || floor == null || inView(floor, camera);
      subjectCoverage.set(entry.id, { headVisible: headSamples.visible, torsoVisible: torsoSamples.visible });
      return { id: entry.id, kind: 'cast', inFrustum: inFrustum && supportInFrame, visible };
    };
    requiredActors.forEach((entry) => visibility.push(measureActor(entry)));
    let heldDetailPenalty = 0;
    for (const object of requiredObjects) {
      const result = samples(object.points, object.node, object.owner, object.kind === 'prop');
      if (object.owner && object.kind === 'prop' && result.inFrustum && result.visible > 0) {
        const projected = object.points.map((point) => point.clone().project(camera));
        const width = Math.max(...projected.map((point) => point.x)) - Math.min(...projected.map((point) => point.x));
        const height = Math.max(...projected.map((point) => point.y)) - Math.min(...projected.map((point) => point.y));
        const projectedSize = Math.max(width * camera.aspect, height);
        heldDetailPenalty += Math.max(0, 0.075 - projectedSize) * 8;
      }
      visibility.push({ id: object.id, kind: object.kind, ...result });
    }
    if (routes.length) {
      const visible = Math.max(...routes.map((route) => route.points.filter((point) =>
        inView(point, camera) && !blocked(point, route.node, null, false)).length));
      const needed = tightSubject ? 2 : 4;
      visibility.push({ id: routes[0].id, kind: 'route', inFrustum: visible > 0,
        visible: Math.min(1, visible / needed) });
    }
    const passing = (item) => item.inFrustum && item.visible >= 0.6;
    const passingCount = visibility.filter(passing).length;
    const deficit = visibility.reduce((sum, item) => sum +
      (item.inFrustum ? 0 : 1) + Math.max(0, 0.6 - item.visible), 0);
    const motionPenalty = strideFloor && [strideFloor, strideHead].some((point) =>
      Math.abs(point.clone().project(camera).y) > 0.87) ? 0.27 : 0;
    const bodyPenalty = bodyLimits.reduce((sum, points) => {
      const ys = points.map((point) => point.clone().project(camera).y);
      const clipping = Math.max(0, ...ys.map((y) => Math.abs(y) - 0.90));
      const crowding = showEnvironment ? Math.max(0, Math.abs(ys[0] - ys[1]) - 1.3) : 0;
      return sum + 2 * clipping + 1.35 * crowding;
    }, 0) / Math.max(1, bodyLimits.length);
    const hasSetting = landmarks.some(({center, size}) => {
      const projected = center.clone().project(camera);
      if (projected.z <= -1 || projected.z >= 1) return false;
      const top = center.clone().addScaledVector(up, size.y * 0.48).project(camera);
      const span = Math.abs(top.y - projected.y);
      return Math.abs(projected.x) <= 1.04 && span > 0.035 &&
        Math.min(projected.y + span, 1) - Math.max(projected.y - span, -1) >= 0.10;
    });
    const settingPenalty = landmarks.length && !hasSetting ? close ? 0.16 : 0.44 : 0;
    return { visibility, subjectCoverage, passing: passingCount === visibility.length, passingCount, deficit,
      framingPenalty: facePenalty() + motionPenalty + bodyPenalty + heldDetailPenalty + settingPenalty + obstructionPenalty,
      obstructions: new Map(obstructions) };
  }

  function setCamera(position, target, fov) {
    camera.position.copy(position);
    camera.fov = fov;
    camera.updateProjectionMatrix();
    camera.lookAt(target);
    camera.updateMatrixWorld(true);
  }

  function positionAllowed(position) {
    if (wallPoint && position.clone().sub(wallPoint).dot(normal) < 0.15) return false;
    if (foreground && focus && focus !== foreground &&
        !isBehindForeground(position, framedPoint(foreground), framedPoint(focus), foreground.yaw)) return false;
    if (windowObserver) {
      const yaw = (windowObserver.yaw || 0) * degrees;
      const ahead = new THREE.Vector3(-Math.sin(yaw), 0, -Math.cos(yaw));
      const offset = position.clone().sub(windowObserver.position).setY(0);
      if (offset.dot(ahead) > -Math.max(0.09, offset.length() * 0.55)) return false;
    }
    if (requiredActors.some((entry) => {
      const clearance = close || entry === foreground ? 0.28 : dashboard ? 0.32 : 0.65;
      return position.distanceTo(framedPoint(entry)) < clearance || entry.bounds?.containsPoint(position);
    })) return false;
    return isCameraClear(position, camera, obstacles);
  }

  const groupAim = new THREE.Vector3();
  const points = requiredActors.map(framedPoint).concat(requiredObjects.map((item) => item.center));
  for (const point of points) groupAim.add(point);
  if (points.length) groupAim.divideScalar(points.length);
  else groupAim.copy(initialTarget);

  let best = null;
  const seen = new Set();
  const tightCast = tightSubject && new Map([[tightSubject.id, tightSubject]]);
  const startsWide = initialFov + Math.max(10, initialFov * 0.27);
  function tryView(position, target, fov, penalty) {
    if (interior && !exterior) position = clampInsideRoom(position, setSpec, pov ? 0.055 : 0.14, true);
    if (headAim) {
      target = headAim;
      const cameraDistance = Math.max(0.28, position.distanceTo(headAim));
      const frameHeight = headSize * (fov >= startsWide - 0.05 ? 1.21 : 1);
      const halfAngle = Math.atan(frameHeight / (2 * cameraDistance));
      fov = THREE.MathUtils.clamp(2 * halfAngle / degrees, 8, 78);
      if (closeFramingPoints.length) {
        const forward = target.clone().sub(position).normalize();
        const screenUp = up.clone().addScaledVector(forward, -up.dot(forward)).normalize();
        if (screenUp.lengthSq() > 0.01) {
          const angles = closeFramingPoints.map((point) => {
            const offset = point.clone().sub(position);
            return Math.atan2(offset.dot(screenUp), Math.max(0.12, offset.dot(forward)));
          });
          const bottom = Math.min(-halfAngle * 0.66, ...angles);
          const top = Math.max(halfAngle * 0.66, ...angles);
          const tilt = THREE.MathUtils.clamp((bottom + top) / 2, -0.35, 0.35);
          target = position.clone().addScaledVector(forward, Math.cos(tilt) * cameraDistance)
            .addScaledVector(screenUp, Math.sin(tilt) * cameraDistance);
          fov = THREE.MathUtils.clamp(2.16 * Math.max(top - tilt, tilt - bottom) / degrees, 8, 78);
        }
      }
    }
    const key = [...position.toArray(), ...target.toArray(), fov].map((n) => Math.round(n * 100)).join(',');
    if (seen.has(key)) return false;
    seen.add(key);
    setCamera(position, target, fov);
    if (!positionAllowed(position)) return false;
    const evaluation = evaluate();
    const side = tightCast && cameraSide(position, camSpec, tightCast, setSpec);
    const changedSide = side && side.requestedSide && side.side !== side.requestedSide;
    const reversed = tightCast && (side.requestedSide === 'behind' && side.side === 'front' ||
      side.requestedSide === 'front' && side.side === 'behind');
    const score = evaluation.deficit + evaluation.framingPenalty + penalty + (changedSide ? 0.48 : 0);
    if (!best || Boolean(best.reversed) > Boolean(reversed) ||
        Boolean(best.reversed) === Boolean(reversed) && (evaluation.passingCount > best.evaluation.passingCount ||
          evaluation.passingCount === best.evaluation.passingCount && score < best.score)) {
      best = { position, target, fov, evaluation, score, reversed };
    }
    return evaluation.passing && !changedSide && evaluation.framingPenalty <= 0.035;
  }

  const baseline = initialPosition.clone().sub(initialTarget).setY(0);
  if (baseline.lengthSq() < 0.01) baseline.set(0, 0, 1);
  const wide = Math.min(88, startsWide);
  const motionAim = strideFloor && framedPoint(soloTraveler).clone().lerp(strideFloor, 0.47);
  const bodyAim = bodyLimits.length > 0 && bodyLimits.reduce((center, [head, feet]) =>
    center.add(head.clone().lerp(feet, 0.48)), new THREE.Vector3()).divideScalar(bodyLimits.length);
  const aim = initialTarget.clone().lerp(motionAim || bodyAim || groupAim, foreground ? 0.28 : 0.72);
  const castCenter = requiredActors.length > 1 && !foreground && !pov
    ? requiredActors.reduce((center, entry) => center.add(
      framedPoint(entry).clone().lerp(entry.chestWorld || framedPoint(entry), 0.28)
    ), new THREE.Vector3()).divideScalar(requiredActors.length) : null;
  const radial = baseline.clone().normalize();
  const truck = radial.clone().cross(up);
  const nearby = [
    [0, 0, 0], [0.35, 0, 0], [0, 0.25, 0], [0, -0.25, 0], [0.55, 0.25, 0], [0.55, -0.25, 0],
    [0, 0, 0.28], [0.3, 0.2, 0.28], [0.3, -0.2, 0.28], [0, 0, -0.2], [-0.45, 0, 0],
    [0.30, 0, 0.58], [0.30, 0.25, 0.58], [0.30, -0.25, 0.58],
  ];
  const angles = [24, -24, 48, -48, 78, -78, 110, -110, 155, -155, 180];
  const supine = preferFaces && requiredActors.some((entry) => entry.spec?.pose === 'pose.lie_floor_back');
  const orbitHeights = supine ? [0.3, 0.75, 1.15] : windowObserver ? [0.3, 0.6, 0.9] : [0.3];
  const lensChoices = camSpec.vantage && !close && !pov && requiredActors.length > 1
    ? [initialFov, wide, Math.min(88, Math.max(wide + 12, initialFov * 1.52))]
    : [initialFov, wide];
  search: for (const fov of checkOnly ? [] : lensChoices) {
    if (tryView(initialPosition, initialTarget, fov, fov === initialFov ? 0 : 0.12)) break;
    if (motionAim && tryView(initialPosition, motionAim, fov, 0.06)) break;
    if (!foreground && tryView(initialPosition, aim, fov, 0.06)) break;
    if (castCenter && tryView(initialPosition, castCenter, fov, 0.085)) break;
    if (pov) continue;
    for (const [dolly, slide, rise] of nearby) {
      const position = initialPosition.clone().addScaledVector(radial, dolly).addScaledVector(truck, slide);
      position.y = Math.max(0.32, position.y + (angled ? 0 : rise));
      const penalty = 0.09 + position.distanceTo(initialPosition) * 0.14;
      if ((motionAim && tryView(position, motionAim, fov, penalty)) || tryView(position, aim, fov, penalty) ||
          (castCenter && tryView(position, castCenter, fov, penalty + 0.025))) break search;
    }
    if (camSpec.vantage && !close && !pov && castCenter) {
      // Give a doorway view enough room to include people spread across its interior.
      for (const [shift, rise] of [[-0.50, 0.38], [0.50, 0.38], [0, 0.86], [-0.38, 0.76], [0.38, 0.76]]) {
        const position = initialPosition.clone().addScaledVector(truck, shift);
        if (!angled) position.y += rise;
        if (tryView(position, castCenter, fov, 0.24 + Math.abs(shift) * 0.12)) break search;
      }
    }
    if (constrained) continue;
    if (dashboard?.position && !angled) {
      const cabinWidth = setSpec.size?.[0] || 1.7;
      const cabinHeight = setSpec.size?.[1] || 1.5;
      for (const x of [0, -0.16, 0.16, -0.31, 0.31]) {
        for (const [height, depth] of [[0.75, 0.26], [0.81, 0.28], [0.65, 0.39]]) {
          const position = new THREE.Vector3(dashboard.position[0] + x * cabinWidth, cabinHeight * height,
                                            dashboard.position[2] + depth);
          const penalty = 0.19 + Math.abs(x) * 0.14;
          if ((castCenter && tryView(position, castCenter, fov, penalty)) ||
              tryView(position, groupAim, fov, penalty + 0.02)) break search;
        }
      }
    }
    for (const angle of angles) {
      const position = aim.clone().add(baseline.clone().applyAxisAngle(up, angle * degrees).multiplyScalar(1.12));
      position.y = initialPosition.y;
      const target = motionAim || aim;
      if (tryView(position, target, fov, 0.22 + Math.abs(angle) * 0.001)) break search;
      if (angled) continue;
      for (const rise of orbitHeights) {
        const raised = position.clone().setY(initialPosition.y + rise);
        if (tryView(raised, target, fov, 0.25 + (rise - 0.3) * 0.1 + Math.abs(angle) * 0.001)) break search;
      }
    }
  }

  const featureVantage = /^(?:vantage:side:|vantage:spot:)/.test(camSpec.vantage || '');
  const hiddenActor = best?.evaluation.visibility.some((item) => item.kind === 'cast' && item.visible < 0.25);
  if (!checkOnly && interior && featureVantage && !opening && !foreground && !pov && hiddenActor) {
    // Move around the near edge of the named feature when it covers the performer.
    featureSearch: for (const fov of lensChoices) {
      for (const [slide, rise] of [[0.65, 0], [-0.65, 0], [0.95, 0], [-0.95, 0],
        [1.25, 0.25], [-1.25, 0.25], [1.55, 0.30], [-1.55, 0.30]]) {
        const position = initialPosition.clone().addScaledVector(truck, slide);
        if (!angled) position.y += rise;
        if (tryView(position, aim, fov, 0.40 + Math.abs(slide) * 0.12)) break featureSearch;
      }
    }
  }

  if (!checkOnly && !constrained && !close && castCenter && !best?.evaluation.passing) {
    // Scale the recovery distance by the actual group rather than the distance
    // to the originally selected actor. A single actor's view can start too close
    // or between people on opposite ends of a set.
    const radius = Math.max(...requiredActors.map((entry) =>
      framedPoint(entry).clone().sub(castCenter).setY(0).length()));
    const positions = [Math.max(1.55, radius * 0.85), Math.max(2.1, radius * 1.3), Math.max(2.75, radius * 1.75)];
    const elevations = angled ? [initialPosition.y] : [
      Math.max(initialPosition.y, castCenter.y + 0.25), castCenter.y + 0.75, castCenter.y + 1.15,
    ];
    groupSearch: for (const fov of [initialFov, wide]) {
      for (const distance of positions) {
        for (const angle of [0, 35, -35, 70, -70, 105, -105, 145, -145, 180]) {
          const direction = radial.clone().applyAxisAngle(up, angle * degrees);
          const base = castCenter.clone().addScaledVector(direction, distance);
          for (const height of elevations) {
            const position = base.clone().setY(height);
            const penalty = 0.38 + Math.abs(angle) * 0.001 + 0.025 * position.distanceTo(initialPosition);
            if (tryView(position, castCenter, fov, penalty) || tryView(position, aim, fov, penalty + 0.03)) {
              break groupSearch;
            }
          }
        }
      }
    }
  }

  if (!best) {
    const center = !checkOnly && interior && !exterior ? clampInsideRoom(initialPosition, setSpec, 0.14, true) : initialPosition;
    const position = center.clone();
    for (const offset of checkOnly ? [] : [0.2, -0.2, 0.42, -0.42, 0.65, -0.65]) {
      if (tryView(center.clone().addScaledVector(truck, offset), aim, wide, 0.5)) break;
    }
    if (!best && !checkOnly && !pov) {
      rescue: for (const distance of [0.7, 1.05, 1.45]) {
        for (const angle of [0, 45, -45, 90, -90, 135, -135, 180]) {
          const offset = radial.clone().applyAxisAngle(up, angle * degrees).multiplyScalar(distance);
          if (tryView(center.clone().add(offset), aim, wide, 0.8)) break rescue;
        }
      }
    }
    if (!best) {
      setCamera(position, initialTarget, initialFov);
      best = { position, target: initialTarget, fov: initialFov, evaluation: evaluate() };
    }
  }
  setCamera(best.position, best.target, best.fov);
  if (!checkOnly && !best.evaluation.passing) {
    for (let cut = 0; cut < 2 && !best.evaluation.passing; cut++) {
      const [blocker] = [...best.evaluation.obstructions.entries()].sort((left, right) => right[1] - left[1])[0] || [];
      if (!blocker) break;
      blocker.node.visible = false;
      const evaluation = evaluate();
      if (evaluation.deficit >= best.evaluation.deficit) {
        blocker.node.visible = true;
        break;
      }
      best.evaluation = evaluation;
    }
  }
  finalCam.position.copy(best.position);
  finalCam.target.copy(best.target);
  finalCam.fov = best.fov;
  finalCam.lens_mm = Math.round(100 * fovDegToLensMm(best.fov)) / 100;
  const requiredVisibility = best.evaluation.visibility.concat(missing.map((id) => ({
    id, kind: propIDs.has(id) ? 'prop' : 'furniture', inFrustum: false, visible: 0,
  })));
  const hiddenObjects = candidates.filter((item) => !item.node.visible).map((item) => item.reportId);
  return { hiddenWalls: [], hiddenObjects, subjectCoverage: best.evaluation.subjectCoverage,
    target: best.target, requiredVisibility };
}
