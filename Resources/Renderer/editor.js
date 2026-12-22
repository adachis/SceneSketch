import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';
import { resolveCatalogEntry } from './catalog.js';
import {
  applyPencilToonAndOutlines,
  attachSmoothOutlineNormalAttribute,
  createOutlineMaterial,
} from './toon.js';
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
  findSpot,
  fovDegToLensMm,
  normalizeFacingAndAt,
  resolveAtPlacement,
  resolveCamera as resolveCameraGeometry,
  resolveCameraFovDeg,
  sceneCameraSpec,
  resolveLookAtPoint,
} from './cameraResolver.js';
import { isTransparentOrGlassMesh, normalizeScene, resolvePropCatalogId, sceneObjectList } from './normalize.js';
import { settleLayout } from './settle.js';
import { resolveCameraAndHideOccluders, hideOccludersForView } from './occluders.js';
import { setupSceneLighting } from './lighting.js';

const DEG2RAD = Math.PI / 180;
const RAD2DEG = 180 / Math.PI;
const WORLD_UP = new THREE.Vector3(0, 1, 0);
const SNAP_DISTANCE_M = 0.25;
const NUDGE_STEP_M = 0.05;
const TURN_KEY_STEP_DEG = 15;

let disposeEditor = null;

export function disposeActiveEditor() {
  disposeEditor?.();
}

/**
 * Pure helper that removes a cast member from a scene JSON object, retargeting
 * dangling `facing.toward` references to `"camera"` and re-anchoring `camera`
 * on the first remaining cast member (or a wide set shot if none remain).
 */
export function removeCastMember(scene, id) {
  let next;
  try {
    next = structuredClone(scene && typeof scene === 'object' ? scene : {});
  } catch {
    next = {};
  }
  if (!next || typeof next !== 'object' || Array.isArray(next)) {
    next = {};
  }

  const isPlainObj = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
  next.cast = sceneObjectList(next.cast).filter((member) => member.id !== id);
  if (next.props !== undefined) next.props = sceneObjectList(next.props);

  const isRefToDeleted = (val) =>
    typeof val === 'string' && !val.startsWith('spot:') && (val === id || val.startsWith(`${id}.`));

  for (const m of next.cast) {
    if (m.hand_contact === id) delete m.hand_contact;
    if (isPlainObj(m.facing) && isRefToDeleted(m.facing.toward)) {
      m.facing = { ...m.facing, toward: 'camera' };
      delete m.facing.through;
    }
  }

  const firstRemaining = next.cast.find((m) => typeof m?.id === 'string' && m.id) || null;

  if (next.camera && typeof next.camera === 'object' && !Array.isArray(next.camera)) {
    const cam = next.camera;
    const from = (cam.from && typeof cam.from === 'object' && !Array.isArray(cam.from)) ? cam.from : null;
    const dirKey = from ? ['behind', 'front', 'left', 'right'].find((k) => from[k] === id) : null;
    const lookAtMatches = isRefToDeleted(cam.look_at);

    if (dirKey || lookAtMatches) {
      if (firstRemaining) {
        const nextCam = { ...cam };
        if (dirKey) {
          nextCam.from = { ...from, [dirKey]: firstRemaining.id };
        } else if (!from || Object.keys(from).length === 0) {
          nextCam.from = { front: firstRemaining.id, distance: 2.6, height: 'eye' };
        }
        if (lookAtMatches) {
          const dotIdx = cam.look_at.indexOf('.');
          const part = dotIdx >= 0 ? cam.look_at.slice(dotIdx + 1) : 'head';
          nextCam.look_at = `${firstRemaining.id}.${part || 'head'}`;
        } else if (!nextCam.look_at) {
          nextCam.look_at = `${firstRemaining.id}.head`;
        }
        if (!nextCam.shot) {
          nextCam.shot = typeof next.shot_type === 'string' && next.shot_type ? next.shot_type : 'wide';
        }
        next.camera = nextCam;
      } else {
        next.camera = { shot: 'wide', lens_mm: 28 };
      }
    }
  }

  if (isRefToDeleted(next.focus)) {
    if (firstRemaining) {
      const dotIdx = next.focus.indexOf('.');
      const part = dotIdx >= 0 ? `.${next.focus.slice(dotIdx + 1)}` : '';
      next.focus = `${firstRemaining.id}${part}`;
    } else {
      delete next.focus;
    }
  }

  return next;
}

function round1(n) {
  return Math.round(n * 10) / 10;
}

function round3(n) {
  return Math.round(n * 1000) / 1000;
}

function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v));
}

function normalizeYaw(deg) {
  let y = ((deg % 360) + 360) % 360;
  if (y > 180) y -= 360;
  return y;
}

function isHierarchyVisible(obj) {
  let cur = obj;
  while (cur) {
    if (!cur.visible) return false;
    cur = cur.parent;
  }
  return true;
}

function computeNonOutlineBox(root) {
  const box = new THREE.Box3();
  root.updateMatrixWorld(true);
  root.traverse((obj) => {
    if (!obj.isMesh || obj.userData?.isSelectionOutline) return;
    if (obj.geometry) {
      if (!obj.geometry.boundingBox) obj.geometry.computeBoundingBox();
      const b = obj.geometry.boundingBox.clone();
      b.applyMatrix4(obj.matrixWorld);
      box.union(b);
    }
  });
  return box;
}

function attachSelectionOutlines(root, accentColor, baseThickness) {
  root.updateWorldMatrix(true, true);
  const meshes = [];
  root.traverse((obj) => {
    if (obj.isMesh && !obj.userData.isOutline) {
      meshes.push(obj);
    }
  });
  const worldScale = new THREE.Vector3();
  const outlines = [];
  for (const mesh of meshes) {
    if (!mesh.visible) continue;
    const matName = Array.isArray(mesh.material)
      ? (mesh.material[0]?.name || '').toLowerCase()
      : (mesh.material?.name || '').toLowerCase();
    if (
      matName.includes('eyes') ||
      matName.includes('brows') ||
      matName.includes('age_line') ||
      matName.includes('top_detail') ||
      matName.includes('glass') ||
      matName.includes('ceiling') ||
      (mesh.name || '').toLowerCase().includes('glass') ||
      (mesh.name || '').toLowerCase().includes('ceiling') ||
      mesh.material?.transparent
    ) {
      continue;
    }
    attachSmoothOutlineNormalAttribute(mesh.geometry);
    mesh.getWorldScale(worldScale);
    const mat = createOutlineMaterial(baseThickness, worldScale, accentColor);
    let outlineMesh;
    if (mesh.isSkinnedMesh) {
      outlineMesh = new THREE.SkinnedMesh(mesh.geometry, mat);
      outlineMesh.bind(mesh.skeleton, mesh.bindMatrix);
      outlineMesh.frustumCulled = false;
    } else {
      outlineMesh = new THREE.Mesh(mesh.geometry, mat);
    }
    outlineMesh.name = `${mesh.name || 'mesh'}_sel_outline`;
    outlineMesh.userData.isOutline = true;
    outlineMesh.userData.isSelectionOutline = true;
    outlineMesh.castShadow = false;
    outlineMesh.receiveShadow = false;
    outlineMesh.visible = false;
    if (mesh.parent) {
      outlineMesh.position.copy(mesh.position);
      outlineMesh.quaternion.copy(mesh.quaternion);
      outlineMesh.scale.copy(mesh.scale);
      mesh.parent.add(outlineMesh);
    } else {
      mesh.add(outlineMesh);
    }
    outlines.push(outlineMesh);
  }
  return outlines;
}

function disposeObjectMaterials(root) {
  if (!root || root.cancelled) return;
  root.traverse((obj) => {
    if (obj.isMesh) {
      const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
      for (const m of mats) {
        if (m && typeof m.dispose === 'function') m.dispose();
      }
    }
    if ((obj.userData?.isTurnHandle || obj.geometry?.userData?._ownedGeometry) && obj.geometry) {
      obj.geometry.dispose();
    }
  });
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
  return [round1(minX), round1(minY), round1(maxX), round1(maxY)];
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

function enumerateSpotCandidates(setSpec) {
  const candidates = [];
  const list = Array.isArray(setSpec?.spots)
    ? setSpec.spots
    : Object.values(setSpec?.spots || {});
  for (const sp of list) {
    if (!sp || !sp.id) continue;
    const baseSeatY = typeof sp.seatY === 'number' && Number.isFinite(sp.seatY) ? sp.seatY : null;
    if (Array.isArray(sp.sides) && sp.sides.length) {
      for (const side of sp.sides) {
        const sub = sp[side] || sp.sides?.[side];
        const pos = sub?.position || sp.position || [0, 0, 0];
        candidates.push({
          spot: sp.id,
          side,
          x: Number(pos[0]),
          y: Number(pos[1]),
          z: Number(pos[2]),
          yaw: Number(sub?.yaw ?? sp.yaw ?? 0),
          seatY: typeof sub?.seatY === 'number' && Number.isFinite(sub.seatY) ? sub.seatY : baseSeatY,
        });
      }
    } else {
      const pos = sp.position || [0, 0, 0];
      candidates.push({
        spot: sp.id,
        side: null,
        x: Number(pos[0]),
        y: Number(pos[1]),
        z: Number(pos[2]),
        yaw: Number(sp.yaw || 0),
        seatY: baseSeatY,
      });
    }
  }
  return candidates;
}

function findSnapSpot(x, z, setSpec) {
  let best = null;
  let bestDist = SNAP_DISTANCE_M;
  for (const cand of enumerateSpotCandidates(setSpec)) {
    const d = Math.hypot(x - cand.x, z - cand.z);
    if (d <= bestDist) {
      bestDist = d;
      best = cand;
    }
  }
  return best;
}

function findNearestSeatSpot(x, z, setSpec) {
  let best = null;
  let bestDist = SNAP_DISTANCE_M;
  for (const cand of enumerateSpotCandidates(setSpec)) {
    if (typeof cand.seatY !== 'number') continue;
    const d = Math.hypot(x - cand.x, z - cand.z);
    if (d <= bestDist) {
      bestDist = d;
      best = cand;
    }
  }
  return best;
}

export async function mountEditor(store, container, initialScene, options = {}) {
  if (!store || !store.sets.length) {
    throw new Error('Catalog not loaded; call loadCatalog(baseURL) first');
  }
  if (!container) {
    throw new Error('Editor container is required');
  }

  const mountGen = store.generation;

  disposeActiveEditor();

  const onChange = typeof options.onChange === 'function' ? options.onChange : () => {};
  const onSelect = typeof options.onSelect === 'function' ? options.onSelect : () => {};
  let accentColor = new THREE.Color(options.accentColor || '#007aff');

  const canvas = document.createElement('canvas');
  canvas.style.width = '100%';
  canvas.style.height = '100%';
  canvas.style.display = 'block';
  canvas.style.outline = 'none';
  canvas.tabIndex = 0;

  const renderer = new THREE.WebGLRenderer({
    canvas,
    antialias: true,
    preserveDrawingBuffer: true,
    alpha: true,
    powerPreference: 'high-performance',
  });
  container.appendChild(canvas);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.NoToneMapping;
  renderer.shadowMap.enabled = true;
  renderer.shadowMap.type = THREE.PCFSoftShadowMap;
  renderer.shadowMap.autoUpdate = false;

  const pixelRatio = options.pixelRatio ?? Math.min(window.devicePixelRatio || 1, 2);
  let viewWidth = Math.max(1, container.clientWidth || options.width || 1024);
  let viewHeight = Math.max(1, container.clientHeight || options.height || 576);
  renderer.setPixelRatio(pixelRatio);
  renderer.setSize(viewWidth, viewHeight, false);

  const threeScene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(46, viewWidth / viewHeight, 0.05, 60);
  const cameraTarget = new THREE.Vector3(0, 1.0, 0);
  let cameraLensMm = 28;

  // Selection turn ring gizmo
  const ringGroup = new THREE.Group();
  ringGroup.name = 'editor_turn_ring';
  ringGroup.visible = false;
  ringGroup.userData.isTurnHandle = true;

  const ringMat = new THREE.MeshBasicMaterial({
    color: accentColor,
    side: THREE.DoubleSide,
    transparent: true,
    opacity: 0.9,
    depthTest: true,
  });
  const ringGeom = new THREE.RingGeometry(0.42, 0.50, 48);
  ringGeom.rotateX(-Math.PI / 2);
  const ringMesh = new THREE.Mesh(ringGeom, ringMat);
  ringMesh.userData.isTurnHandle = true;
  ringGroup.add(ringMesh);

  const hitGeom = new THREE.RingGeometry(0.35, 0.58, 32);
  hitGeom.rotateX(-Math.PI / 2);
  const hitMat = new THREE.MeshBasicMaterial({
    transparent: true,
    opacity: 0.0,
    side: THREE.DoubleSide,
    depthWrite: false,
  });
  const hitMesh = new THREE.Mesh(hitGeom, hitMat);
  hitMesh.userData.isTurnHandle = true;
  ringGroup.add(hitMesh);

  const arrowGeom = new THREE.ConeGeometry(0.065, 0.14, 16);
  arrowGeom.rotateX(-Math.PI / 2);
  const arrowMesh = new THREE.Mesh(arrowGeom, ringMat);
  arrowMesh.position.set(0, 0.01, -0.53);
  arrowMesh.userData.isTurnHandle = true;
  ringGroup.add(arrowMesh);

  threeScene.add(ringGroup);

  let disposed = false;
  let tool = 'arrange';
  let currentScene = null;
  let setSpec = null;
  let setGroup = null;
  let walls = new Map();
  let lamps = [];
  let hiddenWalls = [];
  let hiddenObjects = [];
  let lastSettled = [];
  let lightingRoot = new THREE.Group();
  threeScene.add(lightingRoot);

  let castEntries = [];
  let castMap = new Map();
  let propEntries = [];
  let castCache = new Map();
  let propCache = new Map();
  let setCacheKey = null;
  let lightKeyBase = null;
  let lastLightCamPos = new THREE.Vector3(Infinity, Infinity, Infinity);
  let occluderDragSlow = false;
  let lastDragOccCostMs = 0;
  let lastDragOccAt = 0;

  let substitutions = [];
  let warnings = [];
  let selected = null; // { kind: 'cast' | 'prop', id, propIndex? }
  let rafId = null;
  let wheelTimer = null;
  let syncQueue = Promise.resolve();

  renderer.setClearColor(0x000000, 1);

  function renderNow() {
    if (disposed) return;
    renderer.render(threeScene, camera);
  }

  function applyEditorLighting(setCfg, force = false) {
    if (!setSpec) return;
    const nextBase = `${setSpec.id}|${setCfg?.time || 'night'}|${setCfg?.lights || ''}`;
    const isNight = ['night', 'evening', 'dusk', 'dawn', 'midnight'].includes(
      String(setCfg?.time || 'night').toLowerCase().trim()
    );
    const camMoved = lastLightCamPos.distanceToSquared(camera.position) > 1e-6;
    if (force || lightKeyBase !== nextBase) {
      while (lightingRoot.children.length) {
        lightingRoot.remove(lightingRoot.children[0]);
      }
      lightingRoot.background = null;
      lightingRoot.fog = null;
      setupSceneLighting(lightingRoot, setCfg, lamps, setSpec, 'paper', {
        setGroup,
        cameraPos: camera.position,
      });
      threeScene.background = lightingRoot.background || threeScene.background;
      threeScene.fog = lightingRoot.fog || null;
      lightKeyBase = nextBase;
      lastLightCamPos.copy(camera.position);
    } else if (isNight && camMoved) {
      const fillPos = new THREE.Vector3(
        camera.position.x + 1.5,
        Math.max(2.6, camera.position.y + 1.8),
        camera.position.z + 2.0
      );
      for (const ch of lightingRoot.children) {
        if (ch.userData?._nightFillRole === 'coolFill') {
          ch.position.copy(fillPos);
        } else if (ch.userData?._nightFillRole === 'backBounce') {
          ch.position.set(-fillPos.x, 3.5, -fillPos.z);
        }
      }
      lastLightCamPos.copy(camera.position);
    }
  }

  function recomputeOccluders({ duringDrag = false, excludedNodes = [] } = {}) {
    if (!setGroup) return;
    refreshHandContacts();
    if (duringDrag && occluderDragSlow) return;
    const now = performance.now();
    if (duringDrag && lastDragOccCostMs > 12 && now - lastDragOccAt < 32) return;

    const t0 = performance.now();
    const res = hideOccludersForView({
      camera,
      target: cameraTarget,
      castList: castEntries,
      setGroup,
      staticPropGroups: propEntries.map((p) => p.propObj),
      walls,
      setSpec,
      excludedNodes,
    });
    hiddenWalls = res.hiddenWalls;
    hiddenObjects = res.hiddenObjects;
    const dt = performance.now() - t0;
    lastDragOccCostMs = dt;
    lastDragOccAt = now;
    if (duringDrag && dt > 25) {
      occluderDragSlow = true;
    }
    renderer.shadowMap.needsUpdate = true;
  }

  function requestRender() {
    if (disposed || rafId !== null) return;
    rafId = requestAnimationFrame(() => {
      rafId = null;
      renderNow();
    });
  }

  function updateRingVisual() {
    if (!selected || tool !== 'arrange') {
      ringGroup.visible = false;
      return;
    }
    if (selected.kind === 'cast') {
      const entry = castMap.get(selected.id);
      if (!entry) {
        ringGroup.visible = false;
        return;
      }
      ringGroup.visible = true;
      ringGroup.position.set(entry.position.x, entry.position.y + 0.018, entry.position.z);
      ringGroup.scale.set(1, 1, 1);
      ringGroup.rotation.y = entry.yaw * DEG2RAD;
    } else if (selected.kind === 'prop') {
      const pEntry = propEntries.find((p) => p.propIndex === selected.propIndex)
        || propEntries.find((p) => p.id === selected.id);
      if (!pEntry) {
        ringGroup.visible = false;
        return;
      }
      const box = new THREE.Box3().setFromObject(pEntry.propObj);
      const size = box.getSize(new THREE.Vector3());
      const radius = clamp(Math.max(size.x, size.z) * 0.55, 0.34, 1.3);
      const s = radius / 0.46;
      ringGroup.visible = true;
      ringGroup.position.set(pEntry.position.x, pEntry.position.y + 0.018, pEntry.position.z);
      ringGroup.scale.set(s, 1, s);
      ringGroup.rotation.y = pEntry.yaw * DEG2RAD;
    }
  }

  function updateSelectionOutlines() {
    for (const entry of castEntries) {
      const isSel = selected?.kind === 'cast' && selected.id === entry.id;
      entry.charRoot.traverse((obj) => {
        if (obj.userData?.isOutline && !obj.userData.isSelectionOutline) {
          obj.visible = !isSel;
        }
      });
      for (const om of entry.selectionOutlines) {
        om.visible = isSel;
        if (isSel) om.material.color.copy(accentColor);
      }
    }
    for (const pEntry of propEntries) {
      const isSel = selected?.kind === 'prop' && (
        (selected.propIndex !== undefined && pEntry.propIndex === selected.propIndex) ||
        (selected.propIndex === undefined && pEntry.id === selected.id)
      );
      pEntry.propObj.traverse((obj) => {
        if (obj.userData?.isOutline && !obj.userData.isSelectionOutline) {
          obj.visible = !isSel;
        }
      });
      for (const om of pEntry.selectionOutlines) {
        om.visible = isSel;
        if (isSel) om.material.color.copy(accentColor);
      }
    }
    ringMat.color.copy(accentColor);
    updateRingVisual();
  }

  function updateCastTransforms(entry) {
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
    const hiddenHeldMeshes = [];
    for (const hp of entry.heldProps || []) {
      hp.propObj.traverse((obj) => {
        if (obj.isMesh && obj.visible) {
          obj.visible = false;
          hiddenHeldMeshes.push(obj);
        }
      });
    }
    entry.bounds = getPosedBounds(entry.charRoot);
    for (const m of hiddenHeldMeshes) {
      m.visible = true;
    }
  }

  function refreshHandContacts() {
    const restored = clearHandContacts(castEntries);
    const changed = poseHandContacts(castEntries, castMap);
    for (const entry of new Set([...restored, ...changed])) updateCastTransforms(entry);
  }

  function refreshTowardFacing() {
    clearHandContacts(castEntries);
    for (const entry of castEntries) {
      const facing = entry.spec.facing || {};
      if (typeof facing.yaw === 'number') {
        entry.yaw = facing.yaw;
      } else if (facing.toward === 'camera') {
        entry.yaw = computeYawToward(entry.position, camera.position);
      } else if (typeof facing.toward === 'string') {
        const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        entry.yaw = computeYawToward(entry.position, targetPt);
      } else {
        entry.yaw = entry.baseYaw;
      }
      entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
    }
  }

  async function applySceneInternal(sceneInput, expectedGen = mountGen) {
    const isCancelled = () => disposed || (expectedGen !== null && store.generation !== expectedGen);
    if (isCancelled()) return { cancelled: true };
    await store.ensureLoaded();
    if (isCancelled()) return { cancelled: true };

    substitutions = [];
    warnings = [];
    const propCatalogIds = new Map();
    const sceneJson = normalizeScene(sceneInput, warnings, propCatalogIds);
    clearHandContacts(castEntries);

    const setCfg = sceneJson.set || {};
    let resolvedSetSpec = resolveCatalogEntry(
      store.setsById,
      store.sets,
      setCfg.id || 'set.bedroom_small',
      substitutions,
      'set'
    );
    setSpec = resolvedSetSpec;
    normalizeFacingAndAt(sceneJson, setSpec);
    currentScene = sceneJson;

    const nextSetKey = setSpec.id;
    if (setCacheKey !== nextSetKey) {
      if (setGroup) {
        threeScene.remove(setGroup);
        disposeObjectMaterials(setGroup);
        setGroup = null;
      }
      let built = null;
      try {
        built = await buildSet(setSpec, (k, f) => store.loadModel(k, f));
      } catch (err) {
        if (isCancelled()) return { cancelled: true };
        warnings.push(`Failed set "${setSpec.id}": ${err.message}`);
        const fallbackSet = store.sets[0];
        if (fallbackSet && fallbackSet.id !== setSpec.id) {
          substitutions.push({ requested: setSpec.id, used: fallbackSet.id, reason: 'set load failed; using fallback' });
          try {
            built = await buildSet(fallbackSet, (k, f) => store.loadModel(k, f));
            setSpec = fallbackSet;
          } catch (err2) {
            if (isCancelled()) return { cancelled: true };
            warnings.push(`Failed fallback set "${fallbackSet.id}": ${err2.message}`);
          }
        }
      }
      if (isCancelled() || built?.cancelled) {
        if (built?.setGroup) disposeObjectMaterials(built.setGroup);
        return { cancelled: true };
      }
      if (built && built.setGroup) {
        setGroup = built.setGroup;
        walls = built.walls;
        lamps = built.lamps;
      } else {
        setGroup = new THREE.Group();
        setGroup.name = setSpec.id || 'set';
        setGroup.userData.pickInfo = { kind: 'set', id: setSpec.id || 'set' };
        walls = new Map();
        lamps = [];
      }
      threeScene.add(setGroup);
      setCacheKey = setSpec.id;
      lightKeyBase = null;
    }
    occluderDragSlow = false;

    // Build or reuse static props
    const nextPropEntries = [];
    const nextPropCache = new Map();
    const disposePendingProps = () => {
      for (const p of nextPropCache.values()) {
        threeScene.remove(p.propObj);
        disposeObjectMaterials(p.propObj);
      }
      nextPropCache.clear();
    };
    const rawProps = sceneJson.props || [];
    for (let idx = 0; idx < rawProps.length; idx++) {
      const propItem = rawProps[idx];
      if (!propItem || !propItem.id) continue;
      const catalogPropId = resolvePropCatalogId(propItem.id, store.propsById, propCatalogIds);
      const cacheKey = `${idx}:${propItem.id}`;
      let cached = propCache.get(cacheKey);
      let propObj;
      let propSpec;
      let selectionOutlines;
      if (cached) {
        propObj = cached.propObj;
        propSpec = cached.propSpec;
        selectionOutlines = cached.selectionOutlines;
        propCache.delete(cacheKey);
        propObj.visible = true;
      } else {
        try {
          propSpec = resolveCatalogEntry(store.propsById, store.props, catalogPropId, substitutions, 'prop');
          propObj = await store.loadModel('props', propSpec.file);
        } catch (err) {
          if (isCancelled()) {
            disposePendingProps();
            return { cancelled: true };
          }
          warnings.push(`Failed prop "${propItem.id}": ${err.message}`);
          continue;
        }
        if (isCancelled() || propObj?.cancelled) {
          if (propObj && !propObj.cancelled) disposeObjectMaterials(propObj);
          disposePendingProps();
          return { cancelled: true };
        }
        propObj.name = propItem.id;
        propObj.userData.pickInfo = { kind: 'prop', id: propItem.id, propIndex: idx };
        propObj.traverse((obj) => {
          if (obj.isMesh) {
            obj.castShadow = true;
            obj.receiveShadow = true;
          }
        });
        applyPencilToonAndOutlines(propObj, { outlineThickness: 0.008, saturation: 0.42, lift: 0.1 });
        selectionOutlines = attachSelectionOutlines(propObj, accentColor, 0.015);
        threeScene.add(propObj);
      }

      const { position, yaw } = resolveAtPlacement(propItem.at, setSpec, warnings);
      const propYaw = typeof propItem.facing?.yaw === 'number'
        ? propItem.facing.yaw
        : (typeof propItem.yaw === 'number' ? propItem.yaw : yaw);
      propObj.position.copy(position);
      propObj.rotation.y = propYaw * DEG2RAD;
      propObj.userData.pickInfo = { kind: 'prop', id: propItem.id, propIndex: idx };
      const box = computeNonOutlineBox(propObj);
      const size = new THREE.Vector3();
      box.getSize(size);
      const volume = Math.max(1e-5, size.x * size.y * size.z);

      const pEntry = {
        idx,
        id: propItem.id,
        propIndex: idx,
        spec: propItem,
        propSpec,
        propObj,
        obj: propObj,
        box,
        volume,
        atSpot: propItem.at?.spot || null,
        support: propItem.support,
        pinned: Boolean(propItem.pinned),
        position: position.clone(),
        yaw: propYaw,
        selectionOutlines,
      };
      nextPropEntries.push(pEntry);
      nextPropCache.set(cacheKey, pEntry);
    }
    for (const unused of propCache.values()) {
      threeScene.remove(unused.propObj);
      disposeObjectMaterials(unused.propObj);
    }
    propCache = nextPropCache;
    propEntries = nextPropEntries;

    // Build or reuse cast members
    const nextCastList = [];
    const nextCastMap = new Map();
    const nextCastCache = new Map();
    const disposePendingCast = () => {
      for (const c of nextCastCache.values()) {
        threeScene.remove(c.charRoot);
        disposeObjectMaterials(c.charRoot);
      }
      nextCastCache.clear();
    };
    for (const member of sceneJson.cast || []) {
      if (!member || !member.id) continue;
      const sig = JSON.stringify({
        look: member.look || {},
        pose: member.pose || 'pose.stand_neutral',
        upperPose: member.upper_pose,
        verifyVisibility: sceneJson.camera?.verify_visibility === true,
        hold: member.hold || {},
        readableCast: sceneJson.camera?.readable_cast === true,
      });
      const existing = castCache.get(member.id);
      const { position, yaw: spotYaw, seatY } = resolveAtPlacement(member.at, setSpec, warnings);

      let entry;
      if (existing && existing.sig === sig && existing.seatY === seatY) {
        entry = existing;
        castCache.delete(member.id);
        entry.spec = member;
        entry.position.copy(position);
        entry.baseYaw = spotYaw;
        entry.seatY = seatY;
      } else {
        let selection, poseEntry, poseDef, charRoot;
        try {
          selection = resolveCastSelection(member.look || {}, store, substitutions, warnings);
          poseEntry = resolveCatalogEntry(
            store.posesById,
            store.poses,
            member.pose || 'pose.stand_neutral',
            substitutions,
            'pose'
          );
          poseDef = await poseForMember(store, poseEntry, member, setGroup, sceneJson.camera?.verify_visibility);
          if (isCancelled() || poseDef?.cancelled) {
            disposePendingCast();
            return { cancelled: true };
          }
          charRoot = await composeCastMember(selection, (k, f) => store.loadModel(k, f));
        } catch (err) {
          if (isCancelled()) {
            disposePendingCast();
            return { cancelled: true };
          }
          warnings.push(`Failed cast "${member.id}": ${err.message}`);
          continue;
        }
        if (isCancelled() || charRoot?.cancelled) {
          if (charRoot && !charRoot.cancelled) disposeObjectMaterials(charRoot);
          disposePendingCast();
          return { cancelled: true };
        }
        charRoot.name = `cast_${member.id}`;
        charRoot.userData.pickInfo = { kind: 'cast', id: member.id };
        const bones = collectBones(charRoot);
        charRoot.position.copy(position);

        let initYaw = spotYaw;
        const initFacing = member.facing || {};
        if (typeof initFacing.yaw === 'number') {
          initYaw = initFacing.yaw;
        } else if (typeof initFacing.toward === 'string' && initFacing.toward !== 'camera') {
          const targetPt = resolveLookAtPoint(initFacing.toward, nextCastMap, setSpec);
          initYaw = computeYawToward(position, targetPt);
        }
        charRoot.rotation.y = initYaw * DEG2RAD;

        const { usedBinocIK } = applyPose(charRoot, poseDef, {
          seatY,
          basePosition: position,
          lookPitchDeg: 0,
          poseId: poseEntry.id,
        });

        applyPencilToonAndOutlines(charRoot, {
          outlineThickness: 0.0038,
          outlineColor: 0x1e1b18,
          saturation: 0.56,
          lift: 0.07,
        });

        const heldProps = [];
        const hold = member.hold || {};
        for (const handKey of ['both', 'right', 'left']) {
          const propId = hold[handKey];
          if (!propId || typeof propId !== 'string') continue;
          if (sceneJson.camera?.verify_visibility && propId === 'prop.steering_wheel' && member.at?.spot === 'driver_seat' &&
              setGroup?.getObjectByName('steering_wheel')) continue;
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
            if (isCancelled() || heldObj?.cancelled) {
              if (heldObj && !heldObj.cancelled) disposeObjectMaterials(heldObj);
              disposeObjectMaterials(charRoot);
              for (const hp of heldProps) disposeObjectMaterials(hp.propObj);
              disposePendingCast();
              return { cancelled: true };
            }
            heldObj.name = `held_${propId}_${handKey}`;
            heldObj.userData.pickInfo = { kind: 'cast', id: member.id, heldPropId: propId };
            heldObj.traverse((obj) => {
              if (obj.isMesh) {
                obj.castShadow = true;
                obj.receiveShadow = false;
              }
            });
            const grip = storyboardGrip(handKey, poseEntry.id, propSpec.id, sceneJson.camera?.readable_cast);
            attachPropToHand(heldObj, propSpec, bones, grip, { charRoot, usedBinocIK });
            applyPencilToonAndOutlines(heldObj, {
              outlineThickness: 0.0026,
              outlineColor: 0x1e1b18,
              saturation: 0.55,
              lift: 0.08,
            });
            heldProps.push({ propObj: heldObj, propSpec, handKey: grip });
          } catch (err) {
            if (isCancelled()) {
              disposeObjectMaterials(charRoot);
              for (const hp of heldProps) disposeObjectMaterials(hp.propObj);
              disposePendingCast();
              return { cancelled: true };
            }
            warnings.push(`Failed held prop "${propId}" on "${member.id}": ${err.message}`);
          }
        }

        const selectionOutlines = attachSelectionOutlines(charRoot, accentColor, 0.012);
        threeScene.add(charRoot);

        const estEye = selection.body?.height_m ? selection.body.height_m * 0.92 : 1.5;
        entry = {
          id: member.id,
          sig,
          spec: member,
          charSpec: selection.body,
          poseEntry,
          poseDef,
          charRoot,
          position: position.clone(),
          seatY,
          baseYaw: spotYaw,
          yaw: initYaw,
          eyeHeight: estEye,
          bones,
          heldProps,
          headWorld: position.clone().add(new THREE.Vector3(0, estEye, 0)),
          headBoneWorld: position.clone().add(new THREE.Vector3(0, estEye - 0.08, 0)),
          chestWorld: position.clone().add(new THREE.Vector3(0, estEye * 0.72, 0)),
          hipsWorld: position.clone().add(new THREE.Vector3(0, estEye * 0.52, 0)),
          handTargetWorld: null,
          bounds: null,
          eyeCenterWorld: null,
          palmLeftWorld: null,
          palmRightWorld: null,
          selectionOutlines,
        };
      }

      // Preliminary facing & pose application as each member joins nextCastMap (matches renderer.js).
      const facing = entry.spec.facing || {};
      let resolvedYaw = entry.baseYaw;
      if (typeof facing.yaw === 'number') {
        resolvedYaw = facing.yaw;
      } else if (typeof facing.toward === 'string' && !['camera', 'away_from_camera'].includes(facing.toward)) {
        const pt = resolveLookAtPoint(facing.toward, nextCastMap, setSpec);
        resolvedYaw = computeYawToward(entry.position, pt);
      }
      entry.yaw = resolvedYaw;
      if (existing && existing.sig === sig && existing.seatY === seatY) {
        entry.charRoot.position.copy(entry.position);
        entry.charRoot.rotation.y = resolvedYaw * DEG2RAD;
        const { usedBinocIK } = applyPose(entry.charRoot, entry.poseDef, {
          seatY: entry.seatY,
          basePosition: entry.position,
          lookPitchDeg: 0,
          poseId: entry.poseEntry.id,
        });
        for (const hp of entry.heldProps || []) {
          attachPropToHand(hp.propObj, hp.propSpec, entry.bones, hp.handKey, {
            charRoot: entry.charRoot,
            usedBinocIK,
          });
        }
      }
      updateCastTransforms(entry);

      nextCastMap.set(member.id, entry);
      nextCastList.push(entry);
      nextCastCache.set(member.id, entry);
    }

    for (const unused of castCache.values()) {
      threeScene.remove(unused.charRoot);
      disposeObjectMaterials(unused.charRoot);
    }
    castCache = nextCastCache;
    castEntries = nextCastList;
    castMap = nextCastMap;

    // Settle layout on mount / setScene (only unpinned items). Never write back settled positions.
    const settled = settleLayout({ castList: castEntries, propEntries, setGroup, setSpec });
    lastSettled = settled;

    // Refresh inter-cast facing after settling, then compute initial camera for `toward: "camera"`.
    for (const entry of castEntries) {
      const facing = entry.spec.facing || {};
      if (typeof facing.toward === 'string' && !['camera', 'away_from_camera'].includes(facing.toward) && !facing.toward.startsWith('spot:')) {
        const pt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        entry.yaw = computeYawToward(entry.position, pt);
        entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
      }
    }

    const camSpec = sceneCameraSpec(sceneJson, store.sets);
    const hasExplicitPos = Array.isArray(camSpec?.from?.position) || Boolean(camSpec?.pinned);
    const initCam = resolveCameraGeometry(camSpec, castMap, setSpec, {
      width: viewWidth,
      height: viewHeight,
      applyFramingFixes: !hasExplicitPos,
    });

    // Apply final facing, poses, and held props.
    for (const entry of castEntries) {
      const facing = entry.spec.facing || {};
      if (facing.toward === 'camera' || facing.toward === 'away_from_camera') {
        entry.yaw = computeYawToward(entry.position, initCam.position) + (facing.toward === 'away_from_camera' ? 180 : 0);
        entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
      } else if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:')) {
        const pt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        entry.yaw = computeYawToward(entry.position, pt);
        entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
      }

      let lookPitchDeg = 0;
      if (typeof facing.toward === 'string' && !facing.toward.startsWith('spot:') && !['camera', 'away_from_camera'].includes(facing.toward)) {
        const targetPt = resolveLookAtPoint(facing.toward, castMap, setSpec);
        const horizDist = Math.hypot(targetPt.x - entry.position.x, targetPt.z - entry.position.z);
        const dy = targetPt.y - (entry.position.y + entry.eyeHeight);
        if (horizDist > 0.2) {
          lookPitchDeg = clamp(-Math.atan2(dy, horizDist) * (180 / Math.PI), -25, 25);
        }
      }

      const { usedBinocIK } = applyPose(entry.charRoot, entry.poseDef, {
        seatY: entry.seatY,
        basePosition: entry.position,
        lookPitchDeg,
        poseId: entry.poseEntry.id,
      });
      for (const hp of entry.heldProps || []) {
        attachPropToHand(hp.propObj, hp.propSpec, entry.bones, hp.handKey, {
          charRoot: entry.charRoot,
          usedBinocIK,
        });
      }
      updateCastTransforms(entry);
    }

    refreshHandContacts();

    // Final camera resolution using settled, posed character coordinates and bounds.
    const finalCam = resolveCameraGeometry(camSpec, castMap, setSpec, {
      width: viewWidth,
      height: viewHeight,
      applyFramingFixes: !hasExplicitPos,
    });
    const faceCamera = (from, to) => {
      if (gridPos(from.distanceTo(to)) <= gridPos(0.25) ||
          !castEntries.some((entry) => ['camera', 'away_from_camera'].includes(entry.spec.facing?.toward))) return;
      for (const entry of clearHandContacts(castEntries)) updateCastTransforms(entry);
      for (const entry of castEntries) {
        const toward = entry.spec.facing?.toward;
        if (toward === 'camera' || toward === 'away_from_camera') {
          entry.yaw = computeYawToward(entry.position, to) + (toward === 'away_from_camera' ? 180 : 0);
          entry.charRoot.rotation.y = entry.yaw * DEG2RAD;
          const { usedBinocIK } = applyPose(entry.charRoot, entry.poseDef, {
            seatY: entry.seatY,
            basePosition: entry.position,
            lookPitchDeg: 0,
            poseId: entry.poseEntry.id,
          });
          for (const hp of entry.heldProps || []) {
            attachPropToHand(hp.propObj, hp.propSpec, entry.bones, hp.handKey, {
              charRoot: entry.charRoot,
              usedBinocIK,
            });
          }
          updateCastTransforms(entry);
        }
      }
      refreshHandContacts();
    };
    faceCamera(initCam.position, finalCam.position);
    if (!camSpec?.pinned && castEntries.length === 0 && propEntries.length > 0 && typeof camSpec?.look_at === 'string' && camSpec.look_at.startsWith('spot:')) {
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

    camera.fov = finalCam.fov;
    camera.aspect = viewWidth / viewHeight;
    camera.updateProjectionMatrix();
    camera.position.copy(finalCam.position);
    cameraTarget.copy(finalCam.target);
    cameraLensMm = (camSpec.pinned && typeof camSpec.lens_mm === 'number')
      ? clamp(camSpec.lens_mm, 18, 85)
      : clamp(fovDegToLensMm(finalCam.fov), 18, 85);
    camera.lookAt(cameraTarget);
    camera.updateMatrixWorld(true);

    const beforeOcclusionRecovery = camera.position.clone();
    const occRes = resolveCameraAndHideOccluders({
      camera,
      finalCam,
      camSpec,
      castList: castEntries,
      setGroup,
      staticPropGroups: propEntries.map((p) => p.propObj),
      walls,
      setSpec,
    });
    faceCamera(beforeOcclusionRecovery, camera.position);
    hiddenWalls = occRes.hiddenWalls;
    hiddenObjects = occRes.hiddenObjects;
    if (occRes.target) {
      cameraTarget.copy(occRes.target);
      cameraLensMm = clamp(fovDegToLensMm(camera.fov), 18, 85);
    }

    applyEditorLighting(setCfg, true);

    // Keep selection if ID still exists
    if (selected) {
      if (selected.kind === 'cast' && castMap.has(selected.id)) {
        // valid
      } else if (selected.kind === 'prop') {
        const found = propEntries.find((p) => p.propIndex === selected.propIndex && p.id === selected.id)
          || propEntries.find((p) => p.id === selected.id);
        if (found) {
          selected = { kind: 'prop', id: found.id, propIndex: found.propIndex };
        } else {
          selected = null;
        }
      } else {
        selected = null;
      }
    }

    updateSelectionOutlines();
    renderer.shadowMap.needsUpdate = true;
    renderNow();
  }

  function getSelectedItem() {
    if (!selected) return null;
    if (selected.kind === 'cast') {
      const entry = castMap.get(selected.id);
      if (!entry) return null;
      return { kind: 'cast', id: entry.id, entry, root: entry.charRoot, spec: entry.spec };
    }
    if (selected.kind === 'prop') {
      const pEntry = propEntries.find((p) => p.propIndex === selected.propIndex)
        || propEntries.find((p) => p.id === selected.id);
      if (!pEntry) return null;
      return { kind: 'prop', id: pEntry.id, entry: pEntry, root: pEntry.propObj, spec: pEntry.spec };
    }
    return null;
  }

  function getNDC(clientX, clientY) {
    const rect = canvas.getBoundingClientRect();
    const w = rect.width || viewWidth;
    const h = rect.height || viewHeight;
    return new THREE.Vector2(
      ((clientX - rect.left) / w) * 2 - 1,
      -((clientY - rect.top) / h) * 2 + 1
    );
  }

  function findSelectableHit(hits) {
    for (const hit of hits) {
      const obj = hit.object;
      if (!obj || obj.userData?.isOutline || obj.userData?.isTurnHandle) continue;
      if (!isHierarchyVisible(obj)) continue;
      if (isTransparentOrGlassMesh(obj)) continue;
      let cur = obj;
      while (cur) {
        if (cur.userData?.pickInfo) {
          const info = cur.userData.pickInfo;
          if (info.kind === 'cast' || info.kind === 'prop') {
            return info;
          }
          if (info.kind === 'set') return null;
        }
        cur = cur.parent;
      }
    }
    return null;
  }

  function commitMove(item, x, y, z, snapSpot, customAt = null) {
    if (customAt) {
      item.spec.at = customAt;
    } else if (snapSpot) {
      item.spec.at = snapSpot.side
        ? { spot: snapSpot.spot, side: snapSpot.side }
        : { spot: snapSpot.spot };
    } else {
      item.spec.at = { position: [round3(x), round3(y), round3(z)] };
    }
    item.spec.pinned = true;
    renderer.shadowMap.needsUpdate = true;
    onChange(structuredClone(currentScene), { kind: 'move', id: item.id });
  }

  function commitTurn(item, yawDeg) {
    const rounded = round1(normalizeYaw(yawDeg));
    item.spec.facing = { yaw: rounded };
    item.spec.pinned = true;
    renderer.shadowMap.needsUpdate = true;
    onChange(structuredClone(currentScene), { kind: 'turn', id: item.id });
  }

  function commitCamera() {
    currentScene.camera = {
      ...(currentScene.camera || {}),
      from: {
        position: [round3(camera.position.x), round3(camera.position.y), round3(camera.position.z)],
      },
      look_at: [round3(cameraTarget.x), round3(cameraTarget.y), round3(cameraTarget.z)],
      lens_mm: round1(clamp(cameraLensMm, 18, 85)),
      pinned: true,
    };
    onChange(structuredClone(currentScene), { kind: 'camera', id: null });
  }

  function selectInternal(idOrInfo, fireCallback = true) {
    let next = null;
    if (typeof idOrInfo === 'string' && idOrInfo.length > 0) {
      if (castMap.has(idOrInfo)) {
        next = { kind: 'cast', id: idOrInfo };
      } else {
        const pEntry = (selected?.kind === 'prop' && selected.id === idOrInfo
          ? propEntries.find((p) => p.propIndex === selected.propIndex)
          : null) || propEntries.find((p) => p.id === idOrInfo);
        if (pEntry) {
          next = { kind: 'prop', id: pEntry.id, propIndex: pEntry.propIndex };
        }
      }
    } else if (idOrInfo && typeof idOrInfo === 'object') {
      next = idOrInfo;
    }

    const changed = JSON.stringify(selected) !== JSON.stringify(next);
    selected = next;
    updateSelectionOutlines();
    renderNow();
    if (fireCallback && changed) {
      onSelect(selected ? selected.id : null);
    }
  }

  // Pointer & keyboard interaction
  let dragState = null;
  const raycaster = new THREE.Raycaster();
  const floorPlane = new THREE.Plane(WORLD_UP, 0);
  const planeHit = new THREE.Vector3();

  function trySetPointerCapture(pointerId) {
    try {
      canvas.setPointerCapture?.(pointerId);
    } catch {
      // ignore if pointer is no longer active
    }
  }

  function onPointerDown(e) {
    if (disposed || e.button !== 0) return;
    canvas.focus();
    occluderDragSlow = false;
    const ndc = getNDC(e.clientX, e.clientY);
    raycaster.setFromCamera(ndc, camera);

    if (tool === 'camera') {
      dragState = {
        mode: 'orbit',
        startX: e.clientX,
        startY: e.clientY,
        lastX: e.clientX,
        lastY: e.clientY,
        startCamPos: camera.position.clone(),
        moved: false,
      };
      trySetPointerCapture(e.pointerId);
      return;
    }

    // Arrange tool: check turn ring handle first when visible
    if (ringGroup.visible) {
      const ringHits = raycaster.intersectObject(ringGroup, true);
      if (ringHits.length > 0) {
        const item = getSelectedItem();
        if (item) {
          floorPlane.set(WORLD_UP, -item.entry.position.y);
          if (raycaster.ray.intersectPlane(floorPlane, planeHit)) {
            const dx = planeHit.x - item.entry.position.x;
            const dz = planeHit.z - item.entry.position.z;
            dragState = {
              mode: 'turn',
              item,
              startAngle: Math.atan2(dx, dz) * RAD2DEG,
              startYaw: item.entry.yaw,
              currentYaw: item.entry.yaw,
              startX: e.clientX,
              startY: e.clientY,
              moved: false,
            };
            trySetPointerCapture(e.pointerId);
            return;
          }
        }
      }
    }

    const hits = raycaster.intersectObjects(threeScene.children, true);
    const hitInfo = findSelectableHit(hits);
    if (!hitInfo) {
      selectInternal(null, true);
      return;
    }

    selectInternal(
      hitInfo.kind === 'prop'
        ? { kind: 'prop', id: hitInfo.id, propIndex: hitInfo.propIndex }
        : { kind: 'cast', id: hitInfo.id },
      true
    );

    const item = getSelectedItem();
    if (!item) return;
    const planeY = item.entry.position.y;
    floorPlane.set(WORLD_UP, -planeY);
    if (raycaster.ray.intersectPlane(floorPlane, planeHit)) {
      dragState = {
        mode: 'move',
        item,
        planeY,
        offsetX: item.entry.position.x - planeHit.x,
        offsetZ: item.entry.position.z - planeHit.z,
        startPos: item.entry.position.clone(),
        startBaseYaw: item.entry.baseYaw,
        startSeatY: item.entry.seatY,
        startX: e.clientX,
        startY: e.clientY,
        moved: false,
        snapSpot: null,
      };
      trySetPointerCapture(e.pointerId);
    }
  }

  function onPointerMove(e) {
    if (disposed || !dragState) return;
    const totalDist = Math.hypot(e.clientX - dragState.startX, e.clientY - dragState.startY);

    if (dragState.mode === 'move') {
      if (!dragState.moved && totalDist < 3) return;
      dragState.moved = true;
      const ndc = getNDC(e.clientX, e.clientY);
      raycaster.setFromCamera(ndc, camera);
      floorPlane.set(WORLD_UP, -dragState.planeY);
      if (!raycaster.ray.intersectPlane(floorPlane, planeHit)) return;

      const rawX = planeHit.x + dragState.offsetX;
      const rawZ = planeHit.z + dragState.offsetZ;
      const snap = findSnapSpot(rawX, rawZ, setSpec);
      const item = dragState.item;

      if (snap) {
        dragState.snapSpot = snap.side ? { spot: snap.spot, side: snap.side } : { spot: snap.spot };
        const resolved = resolveAtPlacement(dragState.snapSpot, setSpec);
        item.entry.position.copy(resolved.position);
        item.entry.baseYaw = resolved.yaw;
        if (item.kind === 'cast') {
          item.entry.seatY = resolved.seatY;
        }
      } else {
        dragState.snapSpot = null;
        const floorY = item.kind === 'cast' ? 0 : dragState.planeY;
        item.entry.position.set(rawX, floorY, rawZ);
        if (item.kind === 'cast') {
          item.entry.seatY = null;
        }
      }

      if (item.kind === 'cast') {
        refreshTowardFacing();
        const { usedBinocIK } = applyPose(item.entry.charRoot, item.entry.poseDef, {
          seatY: item.entry.seatY,
          basePosition: item.entry.position,
          lookPitchDeg: 0,
          poseId: item.entry.poseEntry.id,
        });
        for (const hp of item.entry.heldProps || []) {
          attachPropToHand(hp.propObj, hp.propSpec, item.entry.bones, hp.handKey, {
            charRoot: item.entry.charRoot,
            usedBinocIK,
          });
        }
        for (const c of castEntries) {
          updateCastTransforms(c);
        }
      } else {
        item.root.position.copy(item.entry.position);
        item.root.updateMatrixWorld(true);
      }
      recomputeOccluders({
        duringDrag: true,
        excludedNodes: item.kind === 'prop' ? [item.root] : [],
      });
      updateRingVisual();
      renderer.shadowMap.needsUpdate = true;
      requestRender();
    } else if (dragState.mode === 'turn') {
      if (!dragState.moved && totalDist < 2) return;
      dragState.moved = true;
      const ndc = getNDC(e.clientX, e.clientY);
      raycaster.setFromCamera(ndc, camera);
      const item = dragState.item;
      floorPlane.set(WORLD_UP, -item.entry.position.y);
      if (!raycaster.ray.intersectPlane(floorPlane, planeHit)) return;

      const dx = planeHit.x - item.entry.position.x;
      const dz = planeHit.z - item.entry.position.z;
      const curAngle = Math.atan2(dx, dz) * RAD2DEG;
      const newYaw = normalizeYaw(dragState.startYaw + (curAngle - dragState.startAngle));
      dragState.currentYaw = newYaw;
      item.entry.yaw = newYaw;
      item.root.rotation.y = newYaw * DEG2RAD;
      if (item.kind === 'cast') {
        updateCastTransforms(item.entry);
        refreshHandContacts();
      }
      updateRingVisual();
      renderer.shadowMap.needsUpdate = true;
      requestRender();
    } else if (dragState.mode === 'orbit') {
      if (!dragState.moved && totalDist < 2) return;
      dragState.moved = true;
      const dx = e.clientX - dragState.lastX;
      const dy = e.clientY - dragState.lastY;
      dragState.lastX = e.clientX;
      dragState.lastY = e.clientY;

      const offset = camera.position.clone().sub(cameraTarget);
      const spherical = new THREE.Spherical().setFromVector3(offset);
      spherical.theta -= dx * 0.0065;
      spherical.phi = clamp(spherical.phi - dy * 0.0065, 0.08, Math.PI - 0.08);
      offset.setFromSpherical(spherical);
      camera.position.copy(cameraTarget).add(offset);
      camera.lookAt(cameraTarget);
      camera.updateMatrixWorld(true);

      refreshTowardFacing();
      for (const c of castEntries) {
        updateCastTransforms(c);
      }
      recomputeOccluders({ duringDrag: true });
      applyEditorLighting(currentScene?.set || {});
      requestRender();
    }
  }

  function onPointerUp(e) {
    if (disposed || !dragState) return;
    const state = dragState;
    dragState = null;
    try {
      canvas.releasePointerCapture?.(e.pointerId);
    } catch {
      // ignore if not captured
    }

    if (state.mode === 'move' && state.moved) {
      recomputeOccluders({ duringDrag: false });
      renderNow();
      const p = state.item.entry.position;
      commitMove(state.item, p.x, p.y, p.z, state.snapSpot);
    } else if (state.mode === 'turn' && state.moved) {
      commitTurn(state.item, state.currentYaw);
    } else if (state.mode === 'orbit' && state.moved) {
      recomputeOccluders({ duringDrag: false });
      applyEditorLighting(currentScene?.set || {});
      renderNow();
      commitCamera();
    }
  }

  function onPointerCancel(e) {
    if (disposed || !dragState) return;
    const state = dragState;
    dragState = null;
    try {
      canvas.releasePointerCapture?.(e.pointerId);
    } catch {
      // ignore if not captured
    }
    if (!state.moved) return;

    if (state.mode === 'move') {
      const item = state.item;
      item.entry.position.copy(state.startPos);
      item.entry.baseYaw = state.startBaseYaw;
      if (item.kind === 'cast') {
        item.entry.seatY = state.startSeatY;
        refreshTowardFacing();
        const { usedBinocIK } = applyPose(item.entry.charRoot, item.entry.poseDef, {
          seatY: item.entry.seatY,
          basePosition: item.entry.position,
          lookPitchDeg: 0,
          poseId: item.entry.poseEntry.id,
        });
        for (const hp of item.entry.heldProps || []) {
          attachPropToHand(hp.propObj, hp.propSpec, item.entry.bones, hp.handKey, {
            charRoot: item.entry.charRoot,
            usedBinocIK,
          });
        }
        for (const c of castEntries) {
          updateCastTransforms(c);
        }
      } else {
        item.root.position.copy(item.entry.position);
        item.root.updateMatrixWorld(true);
      }
      recomputeOccluders({ duringDrag: false });
      updateRingVisual();
      renderer.shadowMap.needsUpdate = true;
      renderNow();
    } else if (state.mode === 'turn') {
      const item = state.item;
      item.entry.yaw = state.startYaw;
      item.root.rotation.y = state.startYaw * DEG2RAD;
      if (item.kind === 'cast') {
        updateCastTransforms(item.entry);
        refreshHandContacts();
      }
      updateRingVisual();
      renderer.shadowMap.needsUpdate = true;
      renderNow();
    } else if (state.mode === 'orbit') {
      camera.position.copy(state.startCamPos);
      camera.lookAt(cameraTarget);
      camera.updateMatrixWorld(true);
      refreshTowardFacing();
      for (const c of castEntries) {
        updateCastTransforms(c);
      }
      recomputeOccluders({ duringDrag: false });
      applyEditorLighting(currentScene?.set || {});
      renderNow();
    }
  }

  function onWheel(e) {
    if (disposed || tool !== 'camera') return;
    e.preventDefault();

    if (e.altKey) {
      cameraLensMm = clamp(cameraLensMm - e.deltaY * 0.08, 18, 85);
      camera.fov = resolveCameraFovDeg(round1(cameraLensMm), currentScene?.camera?.shot, { pinned: true });
      camera.updateProjectionMatrix();
      recomputeOccluders({ duringDrag: true });
    } else {
      const offset = camera.position.clone().sub(cameraTarget);
      const dist = offset.length();
      if (dist > 1e-4) {
        const nextDist = clamp(dist * Math.exp(e.deltaY * 0.0025), 0.45, 25.0);
        offset.setLength(nextDist);
        camera.position.copy(cameraTarget).add(offset);
        camera.lookAt(cameraTarget);
        camera.updateMatrixWorld(true);
      }
      refreshTowardFacing();
      for (const c of castEntries) {
        updateCastTransforms(c);
      }
      recomputeOccluders({ duringDrag: true });
      applyEditorLighting(currentScene?.set || {});
    }

    requestRender();
    if (wheelTimer !== null) clearTimeout(wheelTimer);
    wheelTimer = setTimeout(() => {
      wheelTimer = null;
      if (!disposed) {
        recomputeOccluders({ duringDrag: false });
        applyEditorLighting(currentScene?.set || {});
        renderNow();
        commitCamera();
      }
    }, 180);
  }

  function onKeyDown(e) {
    if (disposed || tool !== 'arrange') return;
    const item = getSelectedItem();
    if (!item) return;

    if ((e.key === 'r' || e.key === 'R') && !e.metaKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      const delta = e.shiftKey ? -TURN_KEY_STEP_DEG : TURN_KEY_STEP_DEG;
      const nextYaw = normalizeYaw(item.entry.yaw + delta);
      item.entry.yaw = nextYaw;
      item.root.rotation.y = nextYaw * DEG2RAD;
      if (item.kind === 'cast') {
        updateCastTransforms(item.entry);
      }
      updateRingVisual();
      requestRender();
      commitTurn(item, nextYaw);
      return;
    }

    if (e.key === 'ArrowUp' || e.key === 'ArrowDown' || e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
      e.preventDefault();
      const camFwd = new THREE.Vector3();
      camera.getWorldDirection(camFwd);
      camFwd.y = 0;
      if (camFwd.lengthSq() < 1e-6) camFwd.set(0, 0, -1);
      camFwd.normalize();
      const camRight = new THREE.Vector3().crossVectors(camFwd, WORLD_UP).normalize();

      const step = new THREE.Vector3();
      if (e.key === 'ArrowUp') step.addScaledVector(camFwd, NUDGE_STEP_M);
      if (e.key === 'ArrowDown') step.addScaledVector(camFwd, -NUDGE_STEP_M);
      if (e.key === 'ArrowRight') step.addScaledVector(camRight, NUDGE_STEP_M);
      if (e.key === 'ArrowLeft') step.addScaledVector(camRight, -NUDGE_STEP_M);

      item.entry.position.add(step);
      let customAt = null;
      if (item.kind === 'cast') {
        const wasSeated = typeof item.entry.seatY === 'number';
        if (wasSeated) {
          const seatSpot = findNearestSeatSpot(item.entry.position.x, item.entry.position.z, setSpec);
          if (seatSpot) {
            item.entry.seatY = seatSpot.seatY;
            item.entry.baseYaw = seatSpot.yaw;
            const worldDelta = new THREE.Vector3(
              item.entry.position.x - seatSpot.x,
              0,
              item.entry.position.z - seatSpot.z
            );
            worldDelta.applyAxisAngle(WORLD_UP, -seatSpot.yaw * DEG2RAD);
            customAt = {
              spot: seatSpot.spot,
              ...(seatSpot.side ? { side: seatSpot.side } : {}),
              offset: [round3(worldDelta.x), round3(item.entry.position.y - seatSpot.y), round3(worldDelta.z)],
            };
          } else {
            item.entry.seatY = null;
          }
        }
        item.root.position.copy(item.entry.position);
        refreshTowardFacing();
        const { usedBinocIK } = applyPose(item.entry.charRoot, item.entry.poseDef, {
          seatY: item.entry.seatY,
          basePosition: item.entry.position,
          lookPitchDeg: 0,
          poseId: item.entry.poseEntry.id,
        });
        for (const hp of item.entry.heldProps || []) {
          attachPropToHand(hp.propObj, hp.propSpec, item.entry.bones, hp.handKey, {
            charRoot: item.entry.charRoot,
            usedBinocIK,
          });
        }
        for (const c of castEntries) {
          updateCastTransforms(c);
        }
      } else {
        item.root.position.copy(item.entry.position);
        item.root.updateMatrixWorld(true);
      }
      recomputeOccluders({ duringDrag: false });
      updateRingVisual();
      requestRender();
      commitMove(item, item.entry.position.x, item.entry.position.y, item.entry.position.z, null, customAt);
      return;
    }

    if (e.key === 'Delete' || e.key === 'Backspace') {
      e.preventDefault();
      const deletedId = item.id;
      if (item.kind === 'cast') {
        const prevCamJson = JSON.stringify(currentScene.camera || null);
        currentScene = removeCastMember(currentScene, deletedId);
        threeScene.remove(item.root);
        disposeObjectMaterials(item.root);
        castCache.delete(deletedId);
        castEntries = castEntries.filter((c) => c.id !== deletedId);
        castMap.delete(deletedId);
        for (const entry of castEntries) {
          const updatedSpec = (currentScene.cast || []).find((m) => m?.id === entry.id);
          if (updatedSpec) {
            entry.spec = updatedSpec;
          }
        }
        if (JSON.stringify(currentScene.camera || null) !== prevCamJson) {
          const camSpec = sceneCameraSpec(currentScene, store.sets);
          const hasExplicitPos = Array.isArray(camSpec?.from?.position) || Boolean(camSpec?.pinned);
          const nextCam = resolveCameraGeometry(camSpec, castMap, setSpec, {
            width: viewWidth,
            height: viewHeight,
            applyFramingFixes: !hasExplicitPos,
          });
          camera.fov = nextCam.fov;
          camera.updateProjectionMatrix();
          camera.position.copy(nextCam.position);
          cameraTarget.copy(nextCam.target);
          cameraLensMm = (camSpec.pinned && typeof camSpec.lens_mm === 'number')
            ? clamp(camSpec.lens_mm, 18, 85)
            : clamp(fovDegToLensMm(nextCam.fov), 18, 85);
          camera.lookAt(cameraTarget);
          camera.updateMatrixWorld(true);
        }
        refreshTowardFacing();
        for (const entry of castEntries) {
          const { usedBinocIK } = applyPose(entry.charRoot, entry.poseDef, {
            seatY: entry.seatY,
            basePosition: entry.position,
            lookPitchDeg: 0,
            poseId: entry.poseEntry.id,
          });
          for (const hp of entry.heldProps || []) {
            attachPropToHand(hp.propObj, hp.propSpec, entry.bones, hp.handKey, {
              charRoot: entry.charRoot,
              usedBinocIK,
            });
          }
          updateCastTransforms(entry);
        }
      } else {
        const pIdx = item.entry.propIndex;
        currentScene.props = (currentScene.props || []).filter((_, i) => i !== pIdx);
        threeScene.remove(item.root);
        disposeObjectMaterials(item.root);
        propCache.clear();
        propEntries = propEntries.filter((p) => p.propIndex !== pIdx);
        propEntries.forEach((p, idx) => {
          p.propIndex = idx;
          p.propObj.userData.pickInfo = { kind: 'prop', id: p.id, propIndex: idx };
          propCache.set(`${idx}:${p.id}`, p);
        });
      }
      selected = null;
      updateSelectionOutlines();
      recomputeOccluders({ duringDrag: false });
      renderer.shadowMap.needsUpdate = true;
      requestRender();
      onSelect(null);
      onChange(structuredClone(currentScene), { kind: 'delete', id: deletedId });
    }
  }

  canvas.addEventListener('pointerdown', onPointerDown);
  canvas.addEventListener('pointermove', onPointerMove);
  canvas.addEventListener('pointerup', onPointerUp);
  canvas.addEventListener('pointercancel', onPointerCancel);
  canvas.addEventListener('lostpointercapture', onPointerCancel);
  canvas.addEventListener('wheel', onWheel, { passive: false });
  canvas.addEventListener('keydown', onKeyDown);

  const resizeObserver = new ResizeObserver((entries) => {
    if (disposed) return;
    for (const entry of entries) {
      const w = Math.max(1, Math.round(entry.contentRect.width));
      const h = Math.max(1, Math.round(entry.contentRect.height));
      if (w !== viewWidth || h !== viewHeight) {
        viewWidth = w;
        viewHeight = h;
        renderer.setSize(w, h, false);
        camera.aspect = w / h;
        camera.updateProjectionMatrix();
        requestRender();
      }
    }
  });
  resizeObserver.observe(container);

  function cleanupResources() {
    if (disposed) return;
    disposed = true;
    dragState = null;
    if (disposeEditor === cleanupResources) disposeEditor = null;
    if (rafId !== null) {
      cancelAnimationFrame(rafId);
      rafId = null;
    }
    if (wheelTimer !== null) {
      clearTimeout(wheelTimer);
      wheelTimer = null;
    }
    resizeObserver.disconnect();
    canvas.removeEventListener('pointerdown', onPointerDown);
    canvas.removeEventListener('pointermove', onPointerMove);
    canvas.removeEventListener('pointerup', onPointerUp);
    canvas.removeEventListener('pointercancel', onPointerCancel);
    canvas.removeEventListener('lostpointercapture', onPointerCancel);
    canvas.removeEventListener('wheel', onWheel);
    canvas.removeEventListener('keydown', onKeyDown);

    if (setGroup) disposeObjectMaterials(setGroup);
    for (const c of castCache.values()) disposeObjectMaterials(c.charRoot);
    for (const p of propCache.values()) disposeObjectMaterials(p.propObj);
    disposeObjectMaterials(ringGroup);
    ringMat.dispose();
    hitMat.dispose();
    renderer.dispose();
    if (canvas.parentNode === container) {
      container.removeChild(canvas);
    }
  }

  disposeEditor = cleanupResources;
  try {
    const result = await applySceneInternal(initialScene, mountGen);
    if (disposed || result?.cancelled || store.generation !== mountGen) {
      cleanupResources();
      return { cancelled: true };
    }
  } catch (error) {
    cleanupResources();
    throw error;
  }

  return {
    async setScene(scene) {
      syncQueue = syncQueue.then(() => applySceneInternal(scene, mountGen));
      return syncQueue;
    },
    select(id) {
      selectInternal(id, false);
    },
    setTool(nextTool) {
      tool = nextTool === 'camera' ? 'camera' : 'arrange';
      updateRingVisual();
      renderNow();
    },
    setAccentColor(color) {
      accentColor = new THREE.Color(color || '#007aff');
      updateSelectionOutlines();
      renderNow();
    },
    diagnostics() {
      const cameraSpec = currentScene?.camera?.verify_visibility && !currentScene.camera.pinned
        ? sceneCameraSpec(currentScene, store.sets) : null;
      const visibility = cameraSpec && setGroup ? resolveCameraAndHideOccluders({
        camera,
        finalCam: { position: camera.position.clone(), target: cameraTarget.clone(), fov: camera.fov },
        camSpec: cameraSpec,
        castList: castEntries,
        setGroup,
        staticPropGroups: propEntries.map((p) => p.propObj),
        walls,
        setSpec,
        checkOnly: true,
      }) : null;
      const verifiedCast = new Map(visibility?.requiredVisibility?.filter((item) => item.kind === 'cast')
        .map((item) => [item.id, item]));
      const diagRaycaster = new THREE.Raycaster();
      const visibleWallMeshes = [];
      for (const wallGroup of walls.values()) {
        if (!wallGroup.visible) continue;
        wallGroup.traverse((obj) => {
          if (obj.isMesh && !obj.userData.isOutline && !isTransparentOrGlassMesh(obj)) {
            visibleWallMeshes.push(obj);
          }
        });
      }

      const castDiag = castEntries.map((entry) => {
        const screenBox = projectScreenBox(entry.charRoot, camera, viewWidth, viewHeight);
        const verified = verifiedCast.get(entry.id);
        const inFrustum = verified?.inFrustum ?? isScreenBoxInFrustum(screenBox, viewWidth, viewHeight);

        const dir = entry.headBoneWorld.clone().sub(camera.position);
        const dist = dir.length();
        let wallOccluded = false;
        if (!verified && dist > 1e-4 && visibleWallMeshes.length > 0) {
          diagRaycaster.set(camera.position, dir.normalize());
          diagRaycaster.near = 0.02;
          diagRaycaster.far = dist - 0.05;
          wallOccluded = diagRaycaster.intersectObjects(visibleWallMeshes, false).length > 0;
        }

        let occlusionFraction = verified ? round3(1 - verified.visible) : wallOccluded ? 1 : 0;
        if (!verified && inFrustum && !wallOccluded) {
          const [x0, y0, x1, y1] = screenBox;
          const bw = x1 - x0;
          const bh = y1 - y0;
          let hitsOwn = 0;
          let hitsBlocked = 0;
          const cols = 4;
          const rows = 5;
          for (let r = 0; r < rows; r++) {
            const py = y0 + ((r + 0.5) / rows) * bh;
            if (py < 0 || py > viewHeight) continue;
            for (let c = 0; c < cols; c++) {
              const px = x0 + ((c + 0.5) / cols) * bw;
              if (px < 0 || px > viewWidth) continue;
              const ndc = new THREE.Vector2((px / viewWidth) * 2 - 1, -(py / viewHeight) * 2 + 1);
              diagRaycaster.setFromCamera(ndc, camera);
              const hits = diagRaycaster.intersectObjects(threeScene.children, true);
              for (const h of hits) {
                const o = h.object;
                if (!o || o.userData?.isOutline || o.userData?.isTurnHandle) continue;
                if (!isHierarchyVisible(o)) continue;
                if (isTransparentOrGlassMesh(o)) continue;
                let cur = o;
                let hitSelf = false;
                let hitPick = null;
                while (cur) {
                  if (cur === entry.charRoot) {
                    hitSelf = true;
                    break;
                  }
                  if (cur.userData?.pickInfo) {
                    hitPick = cur.userData.pickInfo;
                    break;
                  }
                  cur = cur.parent;
                }
                if (hitSelf) {
                  hitsOwn++;
                } else if (hitPick) {
                  hitsBlocked++;
                }
                break;
              }
            }
          }
          const total = hitsOwn + hitsBlocked;
          occlusionFraction = total > 0 ? round3(hitsBlocked / total) : 0;
        }

        const occluded = verified ? inFrustum && verified.visible < 0.6 : wallOccluded || occlusionFraction > 0.6;
        const yawRad = entry.yaw * DEG2RAD;
        const charFwdXZ = new THREE.Vector2(-Math.sin(yawRad), -Math.cos(yawRad)).normalize();
        const toCamXZ = new THREE.Vector2(
          camera.position.x - entry.position.x,
          camera.position.z - entry.position.z
        );
        const facingCamera = toCamXZ.lengthSq() > 1e-6
          ? round3(charFwdXZ.dot(toCamXZ.normalize()))
          : 0;

        return {
          id: entry.id,
          inFrustum,
          occluded,
          occlusionFraction,
          screenBox,
          facingCamera,
        };
      });

      return {
        substitutions: structuredClone(substitutions),
        cast: castDiag,
        requiredVisibility: visibility?.requiredVisibility,
        hiddenWalls: hiddenWalls.slice(),
        hiddenObjects: hiddenObjects.slice(),
        settled: structuredClone(lastSettled),
        camera: {
          position: camera.position.toArray(),
          target: cameraTarget.toArray(),
          fovDeg: Math.round(camera.fov * 100) / 100,
          ...cameraSide(camera.position, currentScene.camera, castMap, setSpec),
        },
        warnings: warnings.slice(),
      };
    },
    getDebugState() {
      const toScreen = (worldVec) => {
        const p = worldVec.clone().project(camera);
        return {
          x: (p.x * 0.5 + 0.5) * viewWidth,
          y: (-p.y * 0.5 + 0.5) * viewHeight,
          z: p.z,
        };
      };
      const castPoints = {};
      for (const entry of castEntries) {
        const mid = entry.chestWorld || entry.position.clone().add(new THREE.Vector3(0, 0.9, 0));
        castPoints[entry.id] = {
          center: toScreen(mid),
          base: toScreen(entry.position),
          yaw: entry.yaw,
          seatY: entry.seatY,
          position: entry.position.toArray(),
        };
      }
      const propPoints = propEntries.map((p) => {
        const box = new THREE.Box3().setFromObject(p.propObj);
        const center = box.isEmpty() ? p.position.clone() : box.getCenter(new THREE.Vector3());
        return {
          id: p.id,
          propIndex: p.propIndex,
          center: toScreen(center),
          base: toScreen(p.position),
          yaw: p.yaw,
          position: p.position.toArray(),
        };
      });
      let ringPoint = null;
      if (ringGroup.visible) {
        const localPt = new THREE.Vector3(0, 0.02, -0.46);
        ringGroup.updateWorldMatrix(true, false);
        ringPoint = toScreen(localPt.applyMatrix4(ringGroup.matrixWorld));
      }
      return {
        width: viewWidth,
        height: viewHeight,
        tool,
        selected,
        castPoints,
        propPoints,
        ringPoint,
        camera: {
          position: camera.position.toArray(),
          target: cameraTarget.toArray(),
          lens_mm: cameraLensMm,
          fovDeg: Math.round(camera.fov * 100) / 100,
        },
        memory: {
          geometries: renderer.info.memory.geometries,
          textures: renderer.info.memory.textures,
        },
      };
    },
    renderFrame() {
      renderNow();
    },
    dispose() {
      cleanupResources();
    },
  };
}
