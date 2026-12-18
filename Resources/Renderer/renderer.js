import * as THREE from './vendor/three/build/three.module.js';
import { CatalogStore, resolveCatalogEntry } from './catalog.js';
import { mountEditor as mountEditorImpl, disposeActiveEditor } from './editor.js';
import { applyPencilToonAndOutlines, resetToonCaches } from './toon.js';
import { buildSet } from './setBuilder.js';
import { composeCastMember, resolveCastSelection } from './castBuilder.js';
import {
  applyPose,
  attachPropToHand,
  collectBones,
  getBone,
  getEyeCenterWorld,
  getPalmWorldPos,
  getPosedBounds,
} from './pose.js';
import {
  clampInsideRoom,
  computeYawToward,
  hideOccludingWalls,
  normalizeFacingAndAt,
  resolveAtPlacement,
  resolveCamera as resolveCameraGeometry,
  resolveCameraSpec,
  resolveLookAtPoint,
} from './cameraResolver.js';

const DEG2RAD = Math.PI / 180;

const store = new CatalogStore();
let sharedRenderer = null;
let sharedCanvas = null;
let lastRenderState = null;

function getOrCreateRenderer(width, height) {
  if (!sharedRenderer) {
    sharedCanvas = document.createElement('canvas');
    sharedRenderer = new THREE.WebGLRenderer({
      canvas: sharedCanvas,
      antialias: true,
      preserveDrawingBuffer: true,
      alpha: true,
      powerPreference: 'high-performance',
    });
    sharedRenderer.outputColorSpace = THREE.SRGBColorSpace;
    sharedRenderer.toneMapping = THREE.NoToneMapping;
    sharedRenderer.shadowMap.enabled = true;
    sharedRenderer.shadowMap.type = THREE.PCFSoftShadowMap;
  }
  sharedRenderer.setPixelRatio(1);
  sharedRenderer.setSize(width, height, false);
  return sharedRenderer;
}

function setupLighting(scene, setCfg, lamps, setSpec, backgroundMode) {
  const isNight = (setCfg.time || 'night') === 'night';
  const lampsOn = ['lamp_on', 'candlelight', 'fluorescent_on', 'overhead_on'].includes(setCfg.lights);
  const isTransparent = backgroundMode === 'transparent';

  for (const lamp of lamps) {
    if (lamp.bulb) lamp.bulb.visible = lampsOn;
  }

  if (setSpec?.lights?.day && setSpec?.lights?.night) {
    const cfg = isNight ? setSpec.lights.night : setSpec.lights.day;
    if (!isTransparent) {
      scene.background = new THREE.Color(cfg.background || (isNight ? '#22314d' : '#ebe7dd'));
      if (isNight) {
        scene.fog = new THREE.Fog(cfg.background || '#22314d', 18, 38);
      }
    }
    const amb = cfg.ambient || { color: '#ffffff', intensity: 0.7 };
    scene.add(new THREE.HemisphereLight(amb.color, '#4a505c', amb.intensity));
    if (cfg.key) {
      const key = new THREE.DirectionalLight(cfg.key.color, cfg.key.intensity);
      key.position.set(cfg.key.position[0], cfg.key.position[1], cfg.key.position[2]);
      key.castShadow = true;
      key.shadow.mapSize.set(2048, 2048);
      key.shadow.camera.near = 1;
      key.shadow.camera.far = 32;
      key.shadow.camera.left = -10;
      key.shadow.camera.right = 10;
      key.shadow.camera.top = 10;
      key.shadow.camera.bottom = -10;
      key.shadow.bias = -0.0005;
      key.shadow.normalBias = 0.025;
      scene.add(key);
    }
    if (cfg.fill) {
      const fill = new THREE.DirectionalLight(cfg.fill.color, cfg.fill.intensity);
      fill.position.set(cfg.fill.position[0], cfg.fill.position[1], cfg.fill.position[2]);
      scene.add(fill);
    }
    if (isNight && Array.isArray(cfg.lamps) && (lampsOn || setCfg.lights !== 'dark_powercut')) {
      const warmAmbient = new THREE.AmbientLight(0xffddb0, lampsOn ? 0.42 : 0.24);
      scene.add(warmAmbient);
      for (const lp of cfg.lamps) {
        const pt = new THREE.PointLight(lp.color || '#ffd28e', (lp.intensity || 0.9) * (lampsOn ? 1.0 : 0.55), 8, 1.5);
        pt.position.set(lp.position[0], lp.position[1], lp.position[2]);
        scene.add(pt);
      }
    }
    return;
  }

  if (!isTransparent) {
    scene.background = new THREE.Color(isNight ? '#283854' : '#ebe7dd');
    if (isNight) scene.fog = new THREE.Fog('#283854', 15, 32);
  }
  scene.add(new THREE.HemisphereLight(isNight ? 0x80a8e0 : 0xfffaf0, isNight ? 0x3b485e : 0x8c8478, isNight ? 0.48 : 0.95));
  const key = new THREE.DirectionalLight(isNight ? 0xcbe0ff : 0xfff5e4, isNight ? 1.45 : 1.35);
  key.position.set(-4.5, 8.5, -9.0);
  key.castShadow = true;
  key.shadow.mapSize.set(2048, 2048);
  key.shadow.bias = -0.0005;
  key.shadow.normalBias = 0.025;
  scene.add(key);
}

function projectScreenBox(charRoot, camera, width, height) {
  charRoot.updateMatrixWorld(true);
  const v = new THREE.Vector3();
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  let frontCount = 0;

  charRoot.traverse((obj) => {
    if (!obj.isMesh || !obj.visible || obj.userData.isOutline) return;
    const pos = obj.geometry?.attributes?.position;
    if (!pos) return;
    if (obj.isSkinnedMesh) obj.skeleton.update();
    for (let i = 0; i < pos.count; i += 4) {
      v.fromBufferAttribute(pos, i);
      if (obj.isSkinnedMesh) obj.applyBoneTransform(i, v);
      v.applyMatrix4(obj.matrixWorld);
      const camSpace = v.clone().applyMatrix4(camera.matrixWorldInverse);
      if (camSpace.z >= -0.05) continue;
      frontCount++;
      v.project(camera);
      const px = (v.x * 0.5 + 0.5) * width;
      const py = (-v.y * 0.5 + 0.5) * height;
      if (px < minX) minX = px;
      if (py < minY) minY = py;
      if (px > maxX) maxX = px;
      if (py > maxY) maxY = py;
    }
  });

  if (!frontCount || !Number.isFinite(minX)) {
    return [0, 0, 0, 0];
  }
  return [
    Math.round(minX * 10) / 10,
    Math.round(minY * 10) / 10,
    Math.round(maxX * 10) / 10,
    Math.round(maxY * 10) / 10,
  ];
}

function isScreenBoxInFrustum(box, width, height) {
  const [x0, y0, x1, y1] = box;
  if (x1 <= x0 || y1 <= y0) return false;
  const ix0 = Math.max(0, x0);
  const iy0 = Math.max(0, y0);
  const ix1 = Math.min(width, x1);
  const iy1 = Math.min(height, y1);
  return ix1 - ix0 > 4 && iy1 - iy0 > 4;
}

function isHierarchyVisible(obj) {
  let cur = obj;
  while (cur) {
    if (!cur.visible) return false;
    cur = cur.parent;
  }
  return true;
}

function findPickInfo(obj) {
  let cur = obj;
  while (cur) {
    if (cur.userData?.pickInfo) return cur.userData.pickInfo;
    cur = cur.parent;
  }
  return { kind: 'none', id: null };
}

function disposeTempScene(scene) {
  scene.traverse((obj) => {
    if (obj.isMesh) {
      const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
      for (const m of mats) {
        if (m && typeof m.dispose === 'function') m.dispose();
      }
    }
  });
}

function collectOccluderMeshes(setGroup, staticPropGroups) {
  const meshes = [];
  const collectFrom = (root) => {
    root.traverse((obj) => {
      if (!obj.isMesh || obj.userData?.isOutline) return;
      const n = (obj.name || '').toLowerCase();
      const mn = (obj.material?.name || '').toLowerCase();
      if (n.includes('glass') || n.includes('ceiling') || mn.includes('glass') || obj.material?.transparent) return;
      if (!isHierarchyVisible(obj)) return;
      meshes.push(obj);
    });
  };
  collectFrom(setGroup);
  for (const p of staticPropGroups) collectFrom(p);
  return meshes;
}

function isSightlineClear(camPos, checkPoints, occluders, raycaster) {
  for (const pt of checkPoints) {
    const dir = pt.clone().sub(camPos);
    const dist = dir.length();
    if (dist < 0.15) continue;
    dir.normalize();
    raycaster.set(camPos, dir);
    raycaster.near = 0.02;
    raycaster.far = dist - 0.18;
    const hits = raycaster.intersectObjects(occluders, false);
    if (hits.length > 0) {
      return false;
    }
  }
  return true;
}

function avoidCameraObstruction(camera, finalCam, camSpec, castList, setGroup, staticPropGroups, walls, setSpec) {
  const shotLower = String(camSpec?.shot || '').toLowerCase().trim();
  if (shotLower === 'pov' || shotLower === 'over the shoulder') {
    return hideOccludingWalls(camera, castList, walls);
  }

  let hiddenWalls = hideOccludingWalls(camera, castList, walls);
  const raycaster = new THREE.Raycaster();

  // Pick primary sightline points (subject head & chest, or look_at target when empty cast).
  const checkPoints = [];
  if (castList.length > 0) {
    let primary = castList[0];
    if (typeof camSpec?.look_at === 'string' && !camSpec.look_at.startsWith('spot:')) {
      const cid = camSpec.look_at.split('.')[0];
      const found = castList.find((c) => c.id === cid);
      if (found) primary = found;
    }
    checkPoints.push(primary.headWorld.clone());
    checkPoints.push(primary.chestWorld.clone());
  } else {
    checkPoints.push(finalCam.target.clone());
  }

  let occluders = collectOccluderMeshes(setGroup, staticPropGroups);
  if (isSightlineClear(camera.position, checkPoints, occluders, raycaster)) {
    return hiddenWalls;
  }

  const pivot = castList.length > 0 ? checkPoints[0] : finalCam.target;
  const origOffset = camera.position.clone().sub(pivot);
  const origHoriz = new THREE.Vector3(origOffset.x, 0, origOffset.z);
  const horizDist = Math.max(0.9, origHoriz.length());
  const isCar = setSpec?.id === 'set.car_interior';
  const maxY = setSpec?.interior && setSpec?.size ? setSpec.size[1] - 0.25 : 5.0;

  const azDeltas = [0, 22, -22, 42, -42, 65, -65, 92, -92, 125, -125, 165];
  const dyList = [0, 0.35, 0.70, -0.20];
  const distScales = [1.0, 0.72];

  for (const distScale of distScales) {
    for (const dy of dyList) {
      for (const azDeg of azDeltas) {
        if (azDeg === 0 && dy === 0 && distScale === 1.0) continue;
        const rot = origHoriz.clone().applyAxisAngle(new THREE.Vector3(0, 1, 0), azDeg * DEG2RAD).multiplyScalar(distScale);
        let candPos = new THREE.Vector3(
          pivot.x + rot.x,
          THREE.MathUtils.clamp(camera.position.y + dy, 0.35, maxY),
          pivot.z + rot.z
        );
        if (horizDist < 0.9) {
          candPos.x = pivot.x + rot.x;
          candPos.z = pivot.z + rot.z;
        }
        if (!isCar && setSpec?.interior) {
          candPos = clampInsideRoom(candPos, setSpec, 0.28);
        }

        camera.position.copy(candPos);
        camera.lookAt(finalCam.target);
        camera.updateMatrixWorld(true);

        hiddenWalls = hideOccludingWalls(camera, castList, walls);
        occluders = collectOccluderMeshes(setGroup, staticPropGroups);
        if (isSightlineClear(camera.position, checkPoints, occluders, raycaster)) {
          return hiddenWalls;
        }
      }
    }
  }

  // Restore original if no clearer angle found.
  camera.position.copy(finalCam.position);
  camera.lookAt(finalCam.target);
  camera.updateMatrixWorld(true);
  return hideOccludingWalls(camera, castList, walls);
}

function buildSyncCastMap(sceneJson, setSpec, warnings) {
  const castMap = new Map();
  const castList = [];
  for (const member of sceneJson.cast || []) {
    if (!member || !member.id) continue;
    const sel = resolveCastSelection(member.look || {}, store, [], warnings);
    const { position, yaw: spotYaw, seatY } = resolveAtPlacement(member.at, setSpec, warnings);
    const heightM = sel.body?.height_m || 1.65;
    const poseStr = String(member.pose || '');
    let estEye = heightM * 0.92;
    if (poseStr.includes('sit_') && poseStr !== 'pose.sit_floor') {
      estEye = (seatY ?? 0.45) + heightM * 0.42;
    } else if (poseStr.includes('lie_')) {
      estEye = 0.25;
    } else if (poseStr.includes('kneel_') || poseStr.includes('crouch_')) {
      estEye = heightM * 0.58;
    }

    let resolvedYaw = spotYaw;
    const facing = member.facing || {};
    if (typeof facing.yaw === 'number') {
      resolvedYaw = facing.yaw;
    } else if (typeof facing.toward === 'string' && facing.toward !== 'camera') {
      const pt = resolveLookAtPoint(facing.toward, castMap, setSpec);
      resolvedYaw = computeYawToward(position, pt);
    }

    const entry = {
      id: member.id,
      spec: member,
      charSpec: sel.body,
      position: position.clone(),
      seatY,
      baseYaw: spotYaw,
      yaw: resolvedYaw,
      eyeHeight: estEye,
      headWorld: position.clone().add(new THREE.Vector3(0, estEye, 0)),
    };
    castMap.set(member.id, entry);
    castList.push(entry);
  }
  for (const entry of castList) {
    const tw = entry.spec.facing?.toward;
    if (typeof tw === 'string' && tw !== 'camera' && !tw.startsWith('spot:')) {
      const pt = resolveLookAtPoint(tw, castMap, setSpec);
      entry.yaw = computeYawToward(entry.position, pt);
    }
  }
  return castMap;
}

export async function loadCatalog(baseURL) {
  return store.load(baseURL);
}

export function resolveCamera(scene, options = {}) {
  if (!store.sets.length) {
    throw new Error('Catalog not loaded; call loadCatalog(baseURL) first');
  }
  const sceneCopy = structuredClone(scene || {});
  const setSpec = resolveCatalogEntry(store.setsById, store.sets, sceneCopy.set?.id || 'set.bedroom_small', [], 'set');
  normalizeFacingAndAt(sceneCopy, setSpec);
  const camSpec = sceneCopy.camera && Object.keys(sceneCopy.camera).length
    ? sceneCopy.camera
    : resolveCameraSpec(sceneCopy, store.sets, sceneCopy.shot_type, sceneCopy.focus);
  const castMap = buildSyncCastMap(sceneCopy, setSpec, []);
  const res = resolveCameraGeometry(camSpec, castMap, setSpec, options);
  return {
    position: res.position.toArray(),
    target: res.target.toArray(),
    lens_mm: res.lens_mm,
    fovDeg: Math.round(res.fov * 100) / 100,
  };
}

export async function render(sceneInput, options = {}) {
  const t0 = performance.now();
  const width = options.width || 1024;
  const height = options.height || 576;
  const backgroundMode = options.background === 'transparent' ? 'transparent' : 'paper';

  const substitutions = [];
  const warnings = [];

  if (!store.sets.length) {
    throw new Error('Catalog not loaded; call loadCatalog(baseURL) first');
  }

  let sceneJson;
  try {
    sceneJson = structuredClone(sceneInput || {});
  } catch {
    sceneJson = {};
    warnings.push('Invalid scene input; using empty scene');
  }

  const scene = new THREE.Scene();
  const setCfg = sceneJson.set || {};
  const setSpec = resolveCatalogEntry(store.setsById, store.sets, setCfg.id || 'set.bedroom_small', substitutions, 'set');
  normalizeFacingAndAt(sceneJson, setSpec);

  const { setGroup, walls, lamps } = await buildSet(setSpec, (k, f) => store.loadModel(k, f));
  scene.add(setGroup);
  setupLighting(scene, setCfg, lamps, setSpec, backgroundMode);

  // Place static props.
  const staticPropGroups = [];
  for (const propItem of sceneJson.props || []) {
    if (!propItem || !propItem.id) continue;
    try {
      const propSpec = resolveCatalogEntry(store.propsById, store.props, propItem.id, substitutions, 'prop');
      const propObj = await store.loadModel('props', propSpec.file);
      propObj.name = propItem.id;
      propObj.userData.pickInfo = { kind: 'prop', id: propItem.id };
      const { position, yaw } = resolveAtPlacement(propItem.at, setSpec, warnings);
      const propYaw = typeof propItem.facing?.yaw === 'number'
        ? propItem.facing.yaw
        : (typeof propItem.yaw === 'number' ? propItem.yaw : yaw);
      propObj.position.copy(position);
      propObj.rotation.y = propYaw * DEG2RAD;
      propObj.traverse((obj) => {
        if (obj.isMesh) {
          obj.castShadow = true;
          obj.receiveShadow = true;
        }
      });
      applyPencilToonAndOutlines(propObj, { outlineThickness: 0.008, saturation: 0.42, lift: 0.1 });
      scene.add(propObj);
      staticPropGroups.push(propObj);
    } catch (err) {
      warnings.push(`Failed prop "${propItem.id}": ${err.message}`);
    }
  }

  // Instantiate cast members.
  const castMap = new Map();
  const castList = [];
  for (const member of sceneJson.cast || []) {
    if (!member || !member.id) continue;
    try {
      const selection = resolveCastSelection(member.look || {}, store, substitutions, warnings);
      const poseEntry = resolveCatalogEntry(
        store.posesById,
        store.poses,
        member.pose || 'pose.stand_neutral',
        substitutions,
        'pose'
      );
      const poseDef = await store.getPoseData(poseEntry);

      const charRoot = await composeCastMember(selection, (k, f) => store.loadModel(k, f));
      charRoot.name = `cast_${member.id}`;
      charRoot.userData.pickInfo = { kind: 'cast', id: member.id };

      const bones = collectBones(charRoot);
      const { position, yaw: spotYaw, seatY } = resolveAtPlacement(member.at, setSpec, warnings);
      charRoot.position.copy(position);

      let resolvedYaw = spotYaw;
      const facing = member.facing || {};
      if (typeof facing.yaw === 'number') {
        resolvedYaw = facing.yaw;
      } else if (typeof facing.toward === 'string' && facing.toward !== 'camera') {
        const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        resolvedYaw = computeYawToward(position, targetPt);
      }
      charRoot.rotation.y = resolvedYaw * DEG2RAD;

      const estEye = selection.body.height_m ? selection.body.height_m * 0.92 : 1.5;
      const entry = {
        id: member.id,
        spec: member,
        charSpec: selection.body,
        poseEntry,
        poseDef,
        charRoot,
        position: position.clone(),
        seatY,
        baseYaw: spotYaw,
        yaw: resolvedYaw,
        eyeHeight: estEye,
        bones,
        headWorld: position.clone().add(new THREE.Vector3(0, estEye, 0)),
        headBoneWorld: position.clone().add(new THREE.Vector3(0, estEye - 0.08, 0)),
        chestWorld: position.clone().add(new THREE.Vector3(0, estEye * 0.72, 0)),
        hipsWorld: position.clone().add(new THREE.Vector3(0, estEye * 0.52, 0)),
        handTargetWorld: null,
        bounds: null,
        eyeCenterWorld: null,
        palmLeftWorld: null,
        palmRightWorld: null,
      };
      castMap.set(member.id, entry);
      castList.push(entry);
      scene.add(charRoot);
    } catch (err) {
      warnings.push(`Failed cast "${member.id}": ${err.message}`);
    }
  }

  // Initial camera pass so `facing: { toward: "camera" }` resolves cleanly.
  const camSpec = sceneJson.camera && Object.keys(sceneJson.camera).length
    ? sceneJson.camera
    : resolveCameraSpec(sceneJson, store.sets, sceneJson.shot_type, sceneJson.focus);
  const initCam = resolveCameraGeometry(camSpec, castMap, setSpec, { width, height });

  // Apply facing, poses, toon outlines, and held props.
  for (const entry of castList) {
    const facing = entry.spec.facing || {};
    if (facing.toward === 'camera') {
      entry.yaw = computeYawToward(entry.position, initCam.position);
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    } else if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:')) {
      const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
      entry.yaw = computeYawToward(entry.position, targetPt);
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    }

    let lookPitchDeg = 0;
    if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:') && facing.toward !== 'camera') {
      const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
      const horizDist = Math.hypot(targetPt.x - entry.position.x, targetPt.z - entry.position.z);
      const dy = targetPt.y - (entry.position.y + entry.eyeHeight);
      if (horizDist > 0.2) {
        lookPitchDeg = THREE.MathUtils.clamp(-Math.atan2(dy, horizDist) * (180 / Math.PI), -25, 25);
      }
    }

    const { usedBinocIK } = applyPose(entry.charRoot, entry.poseDef, {
      seatY: entry.seatY,
      basePosition: entry.position,
      lookPitchDeg,
      poseId: entry.poseEntry.id,
    });

    applyPencilToonAndOutlines(entry.charRoot, {
      outlineThickness: 0.0038,
      outlineColor: 0x1e1b18,
      saturation: 0.56,
      lift: 0.07,
    });

    entry.charRoot.updateWorldMatrix(true, true);
    const headBone = getBone(entry.bones, 'head');
    const chestBone = getBone(entry.bones, 'spine_02', 'chest');
    const hipsBone = getBone(entry.bones, 'pelvis', 'hips');
    if (headBone) headBone.getWorldPosition(entry.headBoneWorld);
    entry.headWorld = getEyeCenterWorld(entry.charRoot, entry.bones);
    entry.eyeCenterWorld = entry.headWorld.clone();
    if (chestBone) chestBone.getWorldPosition(entry.chestWorld);
    if (hipsBone) hipsBone.getWorldPosition(entry.hipsWorld);

    entry.palmLeftWorld = getPalmWorldPos(entry.bones, 'l');
    entry.palmRightWorld = getPalmWorldPos(entry.bones, 'r');
    entry.handTargetWorld = entry.palmLeftWorld.clone().add(entry.palmRightWorld).multiplyScalar(0.5);
    entry.bounds = getPosedBounds(entry.charRoot);

    const hold = entry.spec.hold || {};
    for (const handKey of ['both', 'right', 'left']) {
      const propId = hold[handKey];
      if (!propId || typeof propId !== 'string') continue;
      try {
        const propSpec = resolveCatalogEntry(
          store.propsById,
          store.props,
          propId,
          substitutions,
          'prop',
          { filter: (p) => p.holdable && p.holdable !== 'none' }
        );
        const heldObj = await store.loadModel('props', propSpec.file);
        heldObj.name = `held_${propId}_${handKey}`;
        heldObj.userData.pickInfo = { kind: 'prop', id: propId };
        heldObj.traverse((obj) => {
          if (obj.isMesh) {
            obj.castShadow = true;
            obj.receiveShadow = false;
          }
        });
        attachPropToHand(heldObj, propSpec, entry.bones, handKey, {
          charRoot: entry.charRoot,
          usedBinocIK,
        });
        applyPencilToonAndOutlines(heldObj, {
          outlineThickness: 0.0026,
          outlineColor: 0x1e1b18,
          saturation: 0.55,
          lift: 0.08,
        });
      } catch (err) {
        warnings.push(`Failed held prop "${propId}" on "${entry.id}": ${err.message}`);
      }
    }
  }

  // Final camera resolution using posed character coordinates and bounds.
  const finalCam = resolveCameraGeometry(camSpec, castMap, setSpec, { width, height });
  const camera = new THREE.PerspectiveCamera(finalCam.fov, width / height, 0.05, 60);
  camera.position.copy(finalCam.position);
  camera.lookAt(finalCam.target);
  camera.updateMatrixWorld(true);

  const hiddenWalls = avoidCameraObstruction(
    camera,
    finalCam,
    camSpec,
    castList,
    setGroup,
    staticPropGroups,
    walls,
    setSpec
  );

  const renderer = getOrCreateRenderer(width, height);
  renderer.setClearColor(0x000000, backgroundMode === 'transparent' ? 0 : 1);
  renderer.clear();
  renderer.render(scene, camera);

  const dataUrl = renderer.domElement.toDataURL('image/png');
  const png = dataUrl.split(',')[1] || '';

  // Diagnostics.
  const raycaster = new THREE.Raycaster();
  const visibleWallMeshes = [];
  for (const wallGroup of walls.values()) {
    if (!wallGroup.visible) continue;
    wallGroup.traverse((obj) => {
      if (obj.isMesh && !obj.userData.isOutline) visibleWallMeshes.push(obj);
    });
  }

  const castDiagnostics = castList.map((entry) => {
    const screenBox = projectScreenBox(entry.charRoot, camera, width, height);
    const inFrustum = isScreenBoxInFrustum(screenBox, width, height);

    const dir = entry.headBoneWorld.clone().sub(camera.position);
    const dist = dir.length();
    let occluded = false;
    if (dist > 1e-4 && visibleWallMeshes.length > 0) {
      raycaster.set(camera.position, dir.normalize());
      raycaster.near = 0.02;
      raycaster.far = dist - 0.05;
      occluded = raycaster.intersectObjects(visibleWallMeshes, false).length > 0;
    }

    const yawRad = entry.yaw * DEG2RAD;
    const charFwdXZ = new THREE.Vector2(-Math.sin(yawRad), -Math.cos(yawRad)).normalize();
    const toCamXZ = new THREE.Vector2(camera.position.x - entry.position.x, camera.position.z - entry.position.z);
    const facingCamera = toCamXZ.lengthSq() > 1e-6
      ? Math.round(charFwdXZ.dot(toCamXZ.normalize()) * 1000) / 1000
      : 0;

    return {
      id: entry.id,
      inFrustum,
      occluded,
      screenBox,
      facingCamera,
    };
  });

  if (lastRenderState?.scene) {
    disposeTempScene(lastRenderState.scene);
  }
  lastRenderState = { scene, camera, width, height, castList, setSpec };

  const ms = Math.round((performance.now() - t0) * 100) / 100;
  const result = { png, ms };
  if (options.diagnostics !== false) {
    result.diagnostics = {
      substitutions,
      cast: castDiagnostics,
      hiddenWalls,
      camera: {
        position: camera.position.toArray(),
        target: finalCam.target.toArray(),
        fovDeg: Math.round(finalCam.fov * 100) / 100,
      },
      warnings,
    };
  }
  return result;
}

export function pick(x, y) {
  if (!lastRenderState || !lastRenderState.scene || !lastRenderState.camera) {
    return { kind: 'none', id: null };
  }
  const { scene, camera, width, height } = lastRenderState;
  const ndc = new THREE.Vector2((x / width) * 2 - 1, -(y / height) * 2 + 1);
  const raycaster = new THREE.Raycaster();
  raycaster.setFromCamera(ndc, camera);
  const hits = raycaster.intersectObjects(scene.children, true);
  for (const hit of hits) {
    const obj = hit.object;
    if (!obj || obj.userData?.isOutline) continue;
    if (!isHierarchyVisible(obj)) continue;
    const info = findPickInfo(obj);
    if (info.kind !== 'none') {
      return { kind: info.kind, id: info.id };
    }
  }
  return { kind: 'none', id: null };
}

export async function mountEditor(container, scene, options = {}) {
  return mountEditorImpl(store, container, scene, options);
}

export function unload() {
  disposeActiveEditor();
  if (lastRenderState?.scene) {
    disposeTempScene(lastRenderState.scene);
    lastRenderState = null;
  }
  store.unload();
  resetToonCaches();
  if (sharedRenderer) {
    sharedRenderer.dispose();
    sharedRenderer = null;
    sharedCanvas = null;
  }
}

export const SceneSketchRenderer = {
  loadCatalog,
  render,
  resolveCamera,
  pick,
  mountEditor,
  unload,
  getDebugInfo() {
    if (!lastRenderState) return null;
    const { camera, width, height, castList, setSpec } = lastRenderState;
    return {
      width,
      height,
      setId: setSpec?.id,
      openings: setSpec?.openings || [],
      walls: setSpec?.walls || [],
      cameraMatrixWorldInverse: camera.matrixWorldInverse.elements.slice(),
      cameraProjectionMatrix: camera.projectionMatrix.elements.slice(),
      cast: (castList || []).map((e) => ({
        id: e.id,
        eyeCenter: e.eyeCenterWorld?.toArray() || null,
        palmLeft: e.palmLeftWorld?.toArray() || null,
        palmRight: e.palmRightWorld?.toArray() || null,
      })),
    };
  },
};

if (typeof window !== 'undefined') {
  window.SceneSketchRenderer = SceneSketchRenderer;
}
