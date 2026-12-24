import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';
import { CatalogStore, resolveCatalogEntry } from './catalog.js';
import { mountEditor as mountEditorImpl, disposeActiveEditor, removeCastMember } from './editor.js';
import { isTransparentOrGlassMesh, normalizeScene, resolvePropCatalogId } from './normalize.js';
import { applyPencilToonAndOutlines, resetToonCaches } from './toon.js';
import { buildSet } from './setBuilder.js';
import { composeCastMember, resolveCastSelection } from './castBuilder.js';
import {
  applyPose,
  clearHandContacts,
  poseHandContacts,
  poseForMember,
  attachPropToHand,
  storyboardGrip,
  collectBones,
  getBone,
  getEyeCenterWorld,
  getPalmWorldPos,
  getPosedBounds,
} from './pose.js';
import {
  cameraSide,
  computeYawToward,
  gridPos,
  normalizeFacingAndAt,
  resolveAtPlacement,
  resolveCamera as resolveCameraGeometry,
  sceneCameraSpec,
  resolveLookAtPoint,
} from './cameraResolver.js';
import { settleCastPositions, settleLayout } from './settle.js';
import { resolveCameraAndHideOccluders } from './occluders.js';
import { setupSceneLighting } from './lighting.js';

const DEG2RAD = Math.PI / 180;

const store = new CatalogStore();
let sharedRenderer = null;
let sharedCanvas = null;
let lastRenderState = null;
let lastUnloadedMemory = null;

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
  if (!scene) return;
  scene.traverse((obj) => {
    if (obj.isMesh) {
      const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
      for (const m of mats) {
        if (m && typeof m.dispose === 'function') m.dispose();
      }
    }
    if (obj.geometry?.userData?._ownedGeometry) {
      obj.geometry.dispose();
    }
  });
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
    } else if (typeof facing.toward === 'string' && !['camera', 'away_from_camera'].includes(facing.toward)) {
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
    if (typeof tw === 'string' && !['camera', 'away_from_camera'].includes(tw) && !tw.startsWith('spot:')) {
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
  const sceneCopy = normalizeScene(scene, []);
  const setSpec = resolveCatalogEntry(store.setsById, store.sets, sceneCopy.set?.id || 'set.bedroom_small', [], 'set');
  normalizeFacingAndAt(sceneCopy, setSpec);
  const camSpec = sceneCameraSpec(sceneCopy, store.sets);
  const castMap = buildSyncCastMap(sceneCopy, setSpec, []);
  const castArr = Array.from(castMap.values());
  settleCastPositions(castArr, setSpec, {});
  for (const entry of castArr) {
    const tw = entry.spec.facing?.toward;
    if (typeof tw === 'string' && !['camera', 'away_from_camera'].includes(tw) && !tw.startsWith('spot:')) {
      entry.yaw = computeYawToward(entry.position, resolveLookAtPoint(tw, castMap, setSpec));
    }
  }
  const res = resolveCameraGeometry(camSpec, castMap, setSpec, options);
  return {
    position: res.position.toArray(),
    target: res.target.toArray(),
    lens_mm: res.lens_mm,
    ...cameraSide(res.position, camSpec, castMap, setSpec),
    fovDeg: Math.round(res.fov * 100) / 100,
  };
}

function updateCastWorldTelemetry(entry) {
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
}

export async function render(sceneInput, options = {}) {
  const renderGen = store.generation;
  const t0 = performance.now();
  const width = options.width || 1024;
  const height = options.height || 576;
  const backgroundMode = options.background === 'transparent' ? 'transparent' : 'paper';

  const substitutions = Array.isArray(sceneInput?.substitutions)
    ? sceneInput.substitutions.filter((entry) =>
      typeof entry?.requested === 'string' && typeof entry.used === 'string' && typeof entry.reason === 'string')
    : [];
  const warnings = [];

  const cancelledReturn = (sceneToDispose) => {
    disposeTempScene(sceneToDispose);
    const ms = Math.round((performance.now() - t0) * 100) / 100;
    const out = { png: '', ms, cancelled: true };
    if (options.diagnostics !== false) {
      out.diagnostics = {
        substitutions,
        cast: [],
        hiddenWalls: [],
        hiddenObjects: [],
        settled: [],
        camera: { position: [0, 1.4, 2.2], target: [0, 1, 0], fovDeg: 46.4, lens_mm: 28 },
        warnings: [...warnings, 'Render cancelled by unload()'],
      };
    }
    return out;
  };

  const loaded = await store.ensureLoaded(renderGen);
  if (loaded?.cancelled || renderGen !== store.generation) return cancelledReturn();
  if (!store.sets.length) {
    throw new Error('Catalog not loaded; call loadCatalog(baseURL) first');
  }

  const propCatalogIds = new Map();
  const sceneJson = normalizeScene(sceneInput, warnings, propCatalogIds);
  const scene = new THREE.Scene();
  const setCfg = sceneJson.set || {};
  let setSpec = resolveCatalogEntry(store.setsById, store.sets, setCfg.id || 'set.bedroom_small', substitutions, 'set');
  normalizeFacingAndAt(sceneJson, setSpec);

  let builtSet = null;
  try {
    builtSet = await buildSet(setSpec, (k, f) => store.loadModel(k, f));
  } catch (err) {
    warnings.push(`Failed set "${setSpec.id}": ${err.message}`);
    const fallbackSet = store.sets[0];
    if (fallbackSet && fallbackSet.id !== setSpec.id) {
      substitutions.push({ requested: setSpec.id, used: fallbackSet.id, reason: 'set load failed; using fallback' });
      try {
        builtSet = await buildSet(fallbackSet, (k, f) => store.loadModel(k, f));
        setSpec = fallbackSet;
      } catch (err2) {
        warnings.push(`Failed fallback set "${fallbackSet.id}": ${err2.message}`);
      }
    }
  }
  if (renderGen !== store.generation || builtSet?.cancelled) {
    if (builtSet?.setGroup) scene.add(builtSet.setGroup);
    return cancelledReturn(scene);
  }
  const setGroup = builtSet?.setGroup || new THREE.Group();
  const walls = builtSet?.walls || new Map();
  const lamps = builtSet?.lamps || [];
  if (!builtSet?.setGroup) {
    setGroup.name = setSpec.id || 'set';
    setGroup.userData.pickInfo = { kind: 'set', id: setSpec.id || 'set' };
  }
  scene.add(setGroup);

  // Place static props and measure bounds for settling.
  const staticPropGroups = [];
  const propEntries = [];
  let propIdx = 0;
  for (const propItem of sceneJson.props || []) {
    if (!propItem || !propItem.id) continue;
    const catalogPropId = resolvePropCatalogId(propItem.id, store.propsById, propCatalogIds);
    try {
      const propSpec = resolveCatalogEntry(store.propsById, store.props, catalogPropId, substitutions, 'prop');
      const propObj = await store.loadModel('props', propSpec.file);
      if (renderGen !== store.generation || propObj?.cancelled) {
        return cancelledReturn(scene);
      }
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
      propObj.updateMatrixWorld(true);
      const box = new THREE.Box3().setFromObject(propObj);
      const size = new THREE.Vector3();
      box.getSize(size);
      const volume = Math.max(1e-5, size.x * size.y * size.z);
      scene.add(propObj);
      staticPropGroups.push(propObj);
      propEntries.push({
        idx: propIdx++,
        id: propItem.id,
        spec: propSpec,
        obj: propObj,
        box,
        volume,
        atSpot: propItem.at?.spot || null,
        support: propItem.support,
        pinned: Boolean(propItem.pinned),
        position: position.clone(),
      });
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
      const poseDef = await poseForMember(store, poseEntry, member, setGroup, sceneJson.camera?.verify_visibility);
      if (renderGen !== store.generation || poseDef?.cancelled) {
        return cancelledReturn(scene);
      }

      const charRoot = await composeCastMember(selection, (k, f) => store.loadModel(k, f));
      if (renderGen !== store.generation || charRoot?.cancelled) {
        return cancelledReturn(scene);
      }
      charRoot.name = `cast_${member.id}`;
      charRoot.userData.pickInfo = { kind: 'cast', id: member.id };

      const bones = collectBones(charRoot);
      const { position, yaw: spotYaw, seatY } = resolveAtPlacement(member.at, setSpec, warnings);
      charRoot.position.copy(position);

      let resolvedYaw = spotYaw;
      const facing = member.facing || {};
      if (typeof facing.yaw === 'number') {
        resolvedYaw = facing.yaw;
      } else if (typeof facing.toward === 'string' && !['camera', 'away_from_camera'].includes(facing.toward)) {
        const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        resolvedYaw = computeYawToward(position, targetPt);
      }
      charRoot.rotation.y = resolvedYaw * DEG2RAD;

      const estEye = selection.body?.height_m ? selection.body.height_m * 0.92 : 1.5;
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
      // Preliminary pose application so settling has accurate posed bounds.
      applyPose(charRoot, poseDef, {
        seatY,
        basePosition: position,
        lookPitchDeg: 0,
        poseId: poseEntry.id,
      });
      updateCastWorldTelemetry(entry);

      castMap.set(member.id, entry);
      castList.push(entry);
      scene.add(charRoot);
    } catch (err) {
      warnings.push(`Failed cast "${member.id}": ${err.message}`);
    }
  }

  // Settle layout before camera resolution and final posing.
  const settled = settleLayout({ castList, propEntries, setGroup, setSpec });

  // Refresh inter-cast facing after settling, then compute initial camera for `toward: "camera"`.
  for (const entry of castList) {
    const facing = entry.spec.facing || {};
    if (typeof facing.toward === 'string' && !['camera', 'away_from_camera'].includes(facing.toward) && !facing.toward.startsWith('spot:')) {
      const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
      entry.yaw = computeYawToward(entry.position, targetPt);
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    }
  }

  const camSpec = sceneCameraSpec(sceneJson, store.sets);
  const initCam = resolveCameraGeometry(camSpec, castMap, setSpec, { width, height });

  // Apply final facing, poses, toon outlines, and held props.
  for (const entry of castList) {
    const facing = entry.spec.facing || {};
    if (facing.toward === 'camera' || facing.toward === 'away_from_camera') {
      entry.yaw = computeYawToward(entry.position, initCam.position) + (facing.toward === 'away_from_camera' ? 180 : 0);
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    } else if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:')) {
      const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
      entry.yaw = computeYawToward(entry.position, targetPt);
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    }

    let lookPitchDeg = 0;
    if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:') && !['camera', 'away_from_camera'].includes(facing.toward)) {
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

    updateCastWorldTelemetry(entry);

    const hold = entry.spec.hold || {};
    for (const handKey of ['both', 'right', 'left']) {
      const propId = hold[handKey];
      if (!propId || typeof propId !== 'string') continue;
      if (camSpec.verify_visibility && propId === 'prop.steering_wheel' && entry.spec.at?.spot === 'driver_seat' &&
          setGroup.getObjectByName('steering_wheel')) continue;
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
        if (renderGen !== store.generation || heldObj?.cancelled) {
          return cancelledReturn(scene);
        }
        heldObj.name = `held_${propId}_${handKey}`;
        heldObj.userData.pickInfo = { kind: 'prop', id: propId };
        heldObj.traverse((obj) => {
          if (obj.isMesh) {
            obj.castShadow = true;
            obj.receiveShadow = false;
          }
        });
        const grip = storyboardGrip(handKey, entry.poseEntry.id, propSpec.id, camSpec.readable_cast);
        attachPropToHand(heldObj, propSpec, entry.bones, grip, {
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

  if (renderGen !== store.generation) {
    return cancelledReturn(scene);
  }

  for (const entry of poseHandContacts(castList, castMap)) updateCastWorldTelemetry(entry);

  // Final camera resolution using settled, posed character coordinates and bounds.
  const finalCam = resolveCameraGeometry(camSpec, castMap, setSpec, { width, height });
  const faceCamera = (from, to) => {
    if (gridPos(from.distanceTo(to)) <= gridPos(0.25) ||
        !castList.some((entry) => ['camera', 'away_from_camera'].includes(entry.spec.facing?.toward))) return;
    const restored = clearHandContacts(castList);
    for (const entry of castList) {
      if (['camera', 'away_from_camera'].includes(entry.spec.facing?.toward)) {
        entry.yaw = computeYawToward(entry.position, to) + (entry.spec.facing.toward === 'away_from_camera' ? 180 : 0);
        entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
        applyPose(entry.charRoot, entry.poseDef, {
          seatY: entry.seatY,
          basePosition: entry.position,
          lookPitchDeg: 0,
          poseId: entry.poseEntry.id,
        });
        updateCastWorldTelemetry(entry);
      }
    }
    const changed = poseHandContacts(castList, castMap);
    for (const entry of new Set([...restored, ...changed])) updateCastWorldTelemetry(entry);
  };
  faceCamera(initCam.position, finalCam.position);
  if (!camSpec?.pinned && castList.length === 0 && propEntries.length > 0 && typeof camSpec?.look_at === 'string' && camSpec.look_at.startsWith('spot:')) {
    const spotId = camSpec.look_at.slice(5);
    const nearProps = propEntries.filter((p) => p.atSpot === spotId);
    if (nearProps.length > 0) {
      let avgY = 0;
      const center = new THREE.Vector3();
      for (const p of nearProps) {
        p.box.getCenter(center);
        avgY += center.y;
      }
      finalCam.target.y = Math.max(0.2, Math.min(finalCam.target.y, avgY / nearProps.length + 0.12));
    }
  }

  const camera = new THREE.PerspectiveCamera(finalCam.fov, width / height, 0.05, 60);
  camera.position.copy(finalCam.position);
  camera.lookAt(finalCam.target);
  camera.updateMatrixWorld(true);

  const beforeOcclusionRecovery = camera.position.clone();
  const cameraContext = {
    camera,
    finalCam,
    camSpec,
    castList,
    setGroup,
    staticPropGroups,
    walls,
    setSpec,
  };
  let checkedCamera = resolveCameraAndHideOccluders(cameraContext);
  faceCamera(beforeOcclusionRecovery, camera.position);
  if (camSpec.verify_visibility && !camSpec.pinned && camera.position.distanceTo(beforeOcclusionRecovery) > 0.25 &&
      castList.some((entry) => ['camera', 'away_from_camera'].includes(entry.spec.facing?.toward))) {
    checkedCamera = resolveCameraAndHideOccluders({ ...cameraContext, checkOnly: true });
  }
  const { hiddenWalls, hiddenObjects, subjectCoverage, requiredVisibility } = checkedCamera;
  setupSceneLighting(scene, setCfg, lamps, setSpec, backgroundMode, {
    setGroup,
    cameraPos: camera.position,
  });

  let png = '';
  if (!options.diagnosticsOnly) {
    const renderer = getOrCreateRenderer(width, height);
    renderer.setClearColor(0x000000, backgroundMode === 'transparent' ? 0 : 1);
    renderer.clear();
    renderer.render(scene, camera);

    const dataUrl = renderer.domElement.toDataURL('image/png');
    png = dataUrl.split(',')[1] || '';
  }

  // Diagnostics.
  const castDiagnostics = castList.map((entry) => {
    const screenBox = projectScreenBox(entry.charRoot, camera, width, height);
    const verified = requiredVisibility?.find((item) => item.kind === 'cast' && item.id === entry.id);
    const inFrustum = verified?.inFrustum ?? isScreenBoxInFrustum(screenBox, width, height);
    const cov = subjectCoverage.get(entry.id) || { headVisible: inFrustum ? 1 : 0, torsoVisible: inFrustum ? 1 : 0 };
    const occluded = inFrustum && (verified ? verified.visible < 0.6 : cov.headVisible < 0.85 && cov.torsoVisible < 0.85);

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
      occlusionFraction: verified ? 1 - verified.visible : undefined,
      screenBox,
      facingCamera,
      headVisible: cov.headVisible,
      torsoVisible: cov.torsoVisible,
    };
  });

  if (lastRenderState?.scene) {
    disposeTempScene(lastRenderState.scene);
  }
  lastRenderState = { scene, camera, width, height, castList, setSpec, settled, hiddenObjects };

  const ms = Math.round((performance.now() - t0) * 100) / 100;
  const result = { png, ms };
  if (options.diagnostics !== false) {
    result.diagnostics = {
      substitutions,
      cast: castDiagnostics,
      hiddenWalls,
      hiddenObjects,
      requiredVisibility,
      settled,
      camera: {
        position: camera.position.toArray(),
        target: finalCam.target.toArray(),
        fovDeg: Math.round(finalCam.fov * 100) / 100,
        lens_mm: finalCam.lens_mm,
        ...cameraSide(camera.position, camSpec, castMap, setSpec),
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
    if (isTransparentOrGlassMesh(obj)) continue;
    const info = findPickInfo(obj);
    if (info.kind !== 'none') {
      return { kind: info.kind, id: info.id };
    }
  }
  return { kind: 'none', id: null };
}

export async function mountEditor(container, scene, options = {}) {
  const mountGen = store.generation;
  const ensureRes = await store.ensureLoaded(mountGen);
  if (ensureRes?.cancelled || mountGen !== store.generation || !store.gltfLoader || !store.sets.length) {
    return { cancelled: true };
  }
  return mountEditorImpl(store, container, scene, options);
}

export function unload() {
  disposeActiveEditor();
  if (lastRenderState?.scene) {
    disposeTempScene(lastRenderState.scene);
    lastRenderState = null;
  }
  const unloadPromise = store.unload();
  resetToonCaches();
  if (sharedRenderer) {
    lastUnloadedMemory = {
      geometries: sharedRenderer.info.memory.geometries,
      textures: sharedRenderer.info.memory.textures,
    };
    sharedRenderer.dispose();
    sharedRenderer = null;
    sharedCanvas = null;
  }
  return unloadPromise;
}

export { removeCastMember };

export const SceneSketchRenderer = {
  loadCatalog,
  render,
  resolveCamera,
  pick,
  mountEditor,
  unload,
  removeCastMember,
  getMemoryInfo() {
    if (sharedRenderer) {
      return {
        geometries: sharedRenderer.info.memory.geometries,
        textures: sharedRenderer.info.memory.textures,
      };
    }
    return lastUnloadedMemory ? { ...lastUnloadedMemory } : { geometries: 0, textures: 0 };
  },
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
      memory: sharedRenderer
        ? {
            geometries: sharedRenderer.info.memory.geometries,
            textures: sharedRenderer.info.memory.textures,
          }
        : null,
      cast: (castList || []).map((e) => ({
        id: e.id,
        position: e.position?.toArray() || null,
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
