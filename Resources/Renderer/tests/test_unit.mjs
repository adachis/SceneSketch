import assert from 'assert';
import fs from 'fs';
import http from 'http';
import path from 'path';
import { Worker as NodeWorker } from 'worker_threads';
import { fileURLToPath } from 'url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const RENDERER_DIR = path.resolve(__dirname, '..');
const CATALOG_DIR = process.env.SCENESKETCH_CATALOG_DIR || '/mnt/logira-nas1/fleet/work/scenesketch/catalog/v1';
const SCENES_V1_1_DIR = process.env.SCENESKETCH_SCENES_DIR || '/mnt/logira-nas1/fleet/work/scenesketch/v2/integrate-src/scenes_v1_1';
const TESTS_V1_1_DIR = '/mnt/logira-nas1/fleet/work/scenesketch/v2/renderer-v1.1/tests';

// Minimal browser/worker shims for running renderer & GLTFLoader in pure Node
const blobMap = new Map();
let blobSeq = 1;
URL.createObjectURL = (blob) => {
  const id = `blob:node/${blobSeq++}`;
  blobMap.set(id, blob);
  return id;
};
URL.revokeObjectURL = (id) => blobMap.delete(id);
const origFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  if (url.startsWith('file://')) {
    return new Response(fs.readFileSync(fileURLToPath(url)), { status: 200 });
  }
  return origFetch(input, init);
};
globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.ProgressEvent = class ProgressEvent {
  constructor(type, init = {}) {
    this.type = type;
    Object.assign(this, init);
  }
};
globalThis.createImageBitmap = async () => ({ width: 1, height: 1, close() {} });
globalThis.document = {
  createElement: () => ({
    width: 0,
    height: 0,
    getContext: () => ({
      drawImage() {},
      getImageData: () => ({ data: new Uint8ClampedArray(0) }),
      putImageData() {},
    }),
  }),
};
globalThis.Worker = class WorkerShim {
  constructor(url) {
    this.onmessage = null;
    this.onerror = null;
    const blob = blobMap.get(url);
    this._ready = blob.text().then((code) => {
      const preamble = `
        const { parentPort } = require("worker_threads");
        globalThis.self = globalThis;
        globalThis.onmessage = null;
        globalThis.postMessage = (data, transfer) => parentPort.postMessage(data, transfer);
        parentPort.on("message", (data) => globalThis.onmessage && globalThis.onmessage({ data }));
        globalThis.process = undefined;
      `;
      const w = new NodeWorker(preamble + code, { eval: true });
      w.on('message', (data) => this.onmessage?.({ data }));
      w.on('error', (err) => this.onerror?.(err));
      this._w = w;
    });
  }
  postMessage(data, transfer) {
    this._ready.then(() => this._w.postMessage(data, transfer));
  }
  terminate() {
    this._ready.then(() => this._w.terminate());
  }
};

await import('../detmath.js');
const THREE = await import('../vendor/three/build/three.module.js');
const { CatalogStore } = await import('../catalog.js');
const { isBehindForeground, resolveAtPlacement, resolveCamera, resolveCameraSpec } = await import('../cameraResolver.js');
const { resolveCastSelection } = await import('../castBuilder.js');
const { normalizeScene, resolvePropCatalogId } = await import('../normalize.js');
const { removeCastMember } = await import('../editor.js');
const { SceneSketchRenderer } = await import('../renderer.js');
const { settleLayout } = await import('../settle.js');

{
  for (const hand of ['left', 'right']) {
    const { cast } = normalizeScene({ cast: [{
      id: 'caller', upper_pose: 'pose.talk_phone', hold: { [hand]: 'prop.smartphone' },
    }] });
    assert.equal(cast[0].upper_pose, 'pose.talk_phone');
  }
}

{
  const room = new THREE.Group();
  const furniture = new THREE.Group();
  furniture.name = 'furniture';
  const desk = new THREE.Mesh(new THREE.BoxGeometry(2, 0.9, 1));
  desk.name = 'desk';
  desk.position.y = 0.45;
  furniture.add(desk);
  room.add(furniture);
  const writer = {
    id: 'writer', spec: { layout_lock: true }, position: new THREE.Vector3(-1.15, 0, 0),
    hipsWorld: new THREE.Vector3(-1.15, 0.85, 0), chestWorld: new THREE.Vector3(-1.12, 1.3, 0),
    bounds: new THREE.Box3(new THREE.Vector3(-1.35, 0, -0.2), new THREE.Vector3(-0.12, 1.7, 0.2)),
  };
  const paper = (idx, support, pinned = false) => {
    const position = new THREE.Vector3(-0.55, 0.92, 0);
    const obj = new THREE.Group();
    obj.position.copy(position);
    return { idx, id: `paper-${idx}`, support, pinned, position, obj, volume: 0.002,
      box: new THREE.Box3(position.clone().add(new THREE.Vector3(-0.10, 0, -0.10)),
        position.clone().add(new THREE.Vector3(0.10, 0.025, 0.10))) };
  };
  const setSpec = { id: 'set.test', size: [6, 3, 6] };
  const workingPaper = paper(1, 'desk');
  assert.deepEqual(normalizeScene({ props: [{ id: 'paper', support: 'desk' }] }).props[0].support, 'desk');
  assert.deepEqual(settleLayout({ castList: [writer], propEntries: [workingPaper], setGroup: room, setSpec }), []);
  const blockedPaper = paper(2, 'desk');
  settleLayout({ castList: [writer], propEntries: [paper(3, 'desk', true), blockedPaper], setGroup: room, setSpec });
  assert.equal(blockedPaper.position.y, 0.92);
  assert.ok(blockedPaper.position.distanceTo(workingPaper.position) > 0.2);
  const unsupported = paper(4, 'missing');
  settleLayout({ castList: [writer], propEntries: [unsupported], setGroup: room, setSpec });
  assert.equal(unsupported.position.y, 0);
  console.log('PASS: props keep verified work surfaces, clear other props, and ignore missing support');
}

// Generated blocking keeps its marks and resolves first-person and action coverage.
{
  const { settleCastPositions } = await import('../settle.js');
  const setSpec = { id: 'set.test', interior: true, size: [6, 3, 6], walls: [],
    spots: [{ id: 'window', position: [0, 1, -3] }],
    openings: [{ id: 'window', position: [0, 1.25, -3] }] };
  const scene = normalizeScene({ cast: [
    { id: 'viewer', at: { position: [0, 0, 0] }, layout_lock: true },
    { id: 'actor', at: { position: [0.2, 0, 0] } },
  ] });
  const viewer = { id: 'viewer', spec: scene.cast[0], position: new THREE.Vector3(0, 0, 0),
    headWorld: new THREE.Vector3(0, 1.6, 0), yaw: 0 };
  const actor = { id: 'actor', spec: scene.cast[1], position: new THREE.Vector3(0.2, 0, 0),
    headWorld: new THREE.Vector3(0.2, 1.5, 0), yaw: 0 };
  settleCastPositions([viewer, actor], setSpec);
  assert.deepEqual(viewer.position.toArray(), [0, 0, 0]);
  assert.ok(actor.position.distanceTo(viewer.position) > 0.55);

  const castMap = new Map([['viewer', viewer], ['actor', actor]]);
  const pov = resolveCamera({ shot: 'POV', side_intent: 'pov', from: { behind: 'viewer' },
    look_at: 'spot:window' }, castMap, setSpec);
  assert.ok(pov.position.distanceTo(viewer.headWorld) < 0.07);
  assert.deepEqual(pov.target.toArray(), [0, 1.25, -3]);

  actor.position.set(2, 0, 0);
  actor.headWorld.set(2, 1.5, 0);
  const group = resolveCamera({ shot: 'medium', frame_action: true,
    from: { front: 'viewer', distance: 2.6 }, look_at: 'viewer.head' }, castMap, setSpec);
  const camera = new THREE.PerspectiveCamera(group.fov, 16 / 9, 0.05, 60);
  camera.position.copy(group.position);
  camera.lookAt(group.target);
  camera.updateMatrixWorld(true);
  for (const person of castMap.values()) {
    const point = person.headWorld.clone().project(camera);
    assert.ok(Math.abs(point.x) < 1 && Math.abs(point.y) < 1 && Math.abs(point.z) < 1);
  }
  const foreground = new THREE.Vector3(0, 1.5, -1.7);
  const background = new THREE.Vector3(0, 1.5, -0.4);
  assert.equal(isBehindForeground(new THREE.Vector3(0.8, 1.5, -1.9), foreground, background, 180), true);
  assert.equal(isBehindForeground(new THREE.Vector3(0.8, 1.5, -1.9), foreground, background, -90), false);
  console.log('PASS: generated marks, eye position, named opening aim, and action framing');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const wall = new THREE.Group();
  for (const [x, z] of [[2, -1], [0, 0.5], [2, 3]]) {
    const section = new THREE.Mesh(new THREE.BoxGeometry(1, 2.8, 0.05), new THREE.MeshBasicMaterial());
    section.position.set(x, 1.4, z);
    wall.add(section);
  }
  const setGroup = new THREE.Group().add(wall);
  setGroup.updateMatrixWorld(true);
  const glass = new THREE.Mesh(new THREE.BoxGeometry(0.02, 0.05, 0.02),
    new THREE.MeshBasicMaterial({ transparent: true, opacity: 0.4 }));
  glass.name = 'prop.glass';
  glass.position.set(0, 1.43, 0.3);
  glass.updateMatrixWorld(true);
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.45, 0);
  const head = new THREE.Vector3(0, 1.5, 1.4);
  const actor = { id: 'actor', position: new THREE.Vector3(0, 0, 1.4), headWorld: head };
  const result = verifyDescriptionVisibility({
    camera, finalCam: { position: camera.position.clone(), target: head.clone() },
    camSpec: { shot: 'medium', required_props: [glass.name] }, castList: [actor], candidates: [],
    setGroup, staticPropGroups: [glass],
    walls: new Map([['wall', wall]]), setSpec: { interior: true, size: [6, 3, 8] }, checkOnly: true,
  });
  const [visibility, propVisibility] = result.requiredVisibility;
  assert.equal(visibility.inFrustum, true);
  assert.equal(visibility.visible, 0, 'a wall section can occlude a ray whose origin is inside the wall group bounds');
  assert.equal(propVisibility.visible, 1, 'required transparent props are measured even when they cannot block sightlines');
  console.log('PASS: sightlines intersect wall sections when the camera is inside the wall group bounds');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  const rear = new THREE.Vector3(0, 1.5, 2.6);
  const cast = [{ id: 'actor', position: new THREE.Vector3(), yaw: 0,
    headWorld: new THREE.Vector3(0, 1.55, 0), hipsWorld: new THREE.Vector3(0, 0.85, 0) }];
  const setGroup = new THREE.Group();
  for (const vantage of [undefined, 'vantage:spot:rear']) {
    camera.position.copy(rear);
    const finalCam = { position: rear.clone(), target: new THREE.Vector3(0, 1.35, 0) };
    const result = verifyDescriptionVisibility({
      camera, finalCam, camSpec: { shot: 'medium', prefer_visible_faces: true, vantage },
      castList: cast, candidates: [], setGroup, walls: new Map(), setSpec: {},
    });
    assert.ok(result.requiredVisibility[0].visible >= 0.6);
    if (vantage) assert.deepEqual(camera.position.toArray(), rear.toArray());
    else assert.ok(camera.position.z < 0.55, 'an unconstrained camera can turn toward a readable profile');
  }
  console.log('PASS: readable-face preference preserves named camera vantages');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  camera.position.set(2.6, 1.5, 0.4);
  const actor = { id: 'actor', position: new THREE.Vector3(), yaw: 0,
    spec: { facing: { through: true } }, headWorld: new THREE.Vector3(0, 1.55, 0),
    hipsWorld: new THREE.Vector3(0, 0.85, 0) };
  verifyDescriptionVisibility({
    camera, finalCam: { position: camera.position.clone(), target: actor.headWorld.clone() },
    camSpec: { shot: 'medium', from: { behind: actor.id } }, castList: [actor], candidates: [],
    setGroup: new THREE.Group(), walls: new Map(), setSpec: {},
  });
  const horizontalDistance = Math.hypot(camera.position.x, camera.position.z);
  assert.ok(camera.position.z >= horizontalDistance * 0.55, 'the observer camera must stay recognizably behind the cast');
  console.log('PASS: a window observer retains a rear view during visibility recovery');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.58, 2.6);
  const head = new THREE.Vector3(0, 1.57, 0);
  const actor = { id: 'actor', position: new THREE.Vector3(), headWorld: head,
    chestWorld: new THREE.Vector3(0, 1.18, 0), hipsWorld: new THREE.Vector3(0, 0.86, 0) };
  const wall = new THREE.Mesh(new THREE.BoxGeometry(0.16, 0.9, 0.05), new THREE.MeshBasicMaterial());
  wall.position.set(0, 0.91, 0.9);
  const setGroup = new THREE.Group().add(wall);
  setGroup.updateMatrixWorld(true);
  const result = verifyDescriptionVisibility({
    camera, finalCam: { position: camera.position.clone(), target: head.clone() },
    camSpec: { shot: 'medium', frame_action: true }, castList: [actor], candidates: [],
    setGroup, walls: new Map([['wall', wall]]), setSpec: {},
  });
  assert.equal(result.subjectCoverage.get(actor.id).torsoVisible, 1, 'a visible face cannot excuse a hidden action');
  console.log('PASS: action framing clears a partial torso obstruction');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.56, 1.65);
  const head = new THREE.Vector3(0, 1.55, 0);
  const held = new THREE.Mesh(new THREE.BoxGeometry(0.32, 0.22, 0.05), new THREE.MeshBasicMaterial());
  held.name = 'held_book';
  held.userData.pickInfo = { heldPropId: 'prop.book' };
  held.position.set(0, 1.42, 0.44);
  const charRoot = new THREE.Group().add(held);
  charRoot.updateMatrixWorld(true);
  const actor = { id: 'reader', yaw: 180, position: new THREE.Vector3(), charRoot, headWorld: head,
    chestWorld: new THREE.Vector3(0, 1.18, 0) };
  verifyDescriptionVisibility({
    camera, finalCam: { position: camera.position.clone(), target: head.clone() },
    camSpec: { shot: 'close-up', from: { front: actor.id }, tight_subject: actor.id, required_props: ['prop.book'] },
    castList: [actor], candidates: [], setGroup: new THREE.Group(), walls: new Map(), setSpec: {},
  });
  const lowerFace = head.clone().add(new THREE.Vector3(0, -0.07, 0));
  const offset = lowerFace.sub(camera.position);
  const ray = new THREE.Raycaster(camera.position, offset.clone().normalize(), 0.05, offset.length() - 0.045);
  assert.equal(ray.intersectObject(held).length, 0, 'a readable prop should leave the lower face clear');
  console.log('PASS: close framing keeps the lower face clear of a held prop');
}

{
  const { verifyDescriptionVisibility } = await import('../descriptionVisibility.js');
  const geometry = new THREE.BoxGeometry(0.75, 1.35, 0.15);
  const count = geometry.getAttribute('position').count;
  const weights = new Float32Array(count * 4);
  for (let index = 0; index < count; index++) weights[index * 4] = 1;
  geometry.setAttribute('skinIndex', new THREE.Uint16BufferAttribute(new Uint16Array(count * 4), 4));
  geometry.setAttribute('skinWeight', new THREE.Float32BufferAttribute(weights, 4));
  const body = new THREE.SkinnedMesh(geometry, new THREE.MeshBasicMaterial());
  const bone = new THREE.Bone();
  body.add(bone);
  body.position.set(0, 1.14, 0.8);
  const scene = new THREE.Group().add(body);
  scene.updateMatrixWorld(true);
  body.bind(new THREE.Skeleton([bone]));
  const head = new THREE.Vector3(0, 1.51, 0);
  const actor = { id: 'subject', position: new THREE.Vector3(), headWorld: head };
  const blocker = { id: 'nearby', position: body.position.clone(), charRoot: body,
    bounds: new THREE.Box3(new THREE.Vector3(-0.4, 0.45, 0.72), new THREE.Vector3(1.5, 1.83, 0.88)) };
  const camera = new THREE.PerspectiveCamera(45, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.58, 2.6);
  const visible = () => verifyDescriptionVisibility({
    camera, finalCam: { position: camera.position.clone(), target: head.clone() },
    camSpec: { shot: 'medium' }, castList: [actor, blocker], candidates: [],
    setGroup: scene, walls: new Map(), setSpec: {}, checkOnly: true,
  }).subjectCoverage.get(actor.id).headVisible;
  assert.equal(visible(), 0);
  bone.position.x = 1.25;
  scene.updateMatrixWorld(true);
  assert.equal(visible(), 1, 'visibility checks use the current posed mesh');
  console.log('PASS: posed actor occlusion remains accurate after a bone moves');
}

{
  const { poseForMember } = await import('../pose.js');
  const walk = { id: 'pose.walk_test', group: 'locomotion' };
  const contact = { left_foot: 'floor' };
  const fixture = {
    'pose.walk_test': { contact, bone_rotations: { thigh_l: 'stride', head: 'ahead', hand_r: 'swing' } },
    'pose.talk_phone': { bone_rotations: { thigh_l: 'standing', hand_r: 'ear' } },
    'pose.look_back_shoulder': { bone_rotations: { thigh_l: 'standing', head: 'back' } },
  };
  const store = {
    getPoseData: async ({ id }) => fixture[id],
    posesById: new Map(Object.keys(fixture).map((id) => [id, { id }])),
  };
  const phone = await poseForMember(store, walk, { upper_pose: 'pose.talk_phone' });
  const backwardGlance = await poseForMember(store, walk, { upper_pose: 'pose.look_back_shoulder' });
  assert.deepEqual(phone.bone_rotations, { thigh_l: 'stride', head: 'ahead', hand_r: 'ear' });
  assert.deepEqual(backwardGlance.bone_rotations, { thigh_l: 'stride', head: 'back', hand_r: 'swing' });
  assert.deepEqual(phone.contact, contact);
  assert.deepEqual(backwardGlance.contact, contact);
  console.log('PASS: catalog upper-body gestures preserve a moving pose’s stride and floor contact');
}

// --- Fix 6: Pinned camera test (reviewer script + OTS + behind-subject) ---
{
  const setSpec = {
    id: 'set.bedroom_small',
    interior: true,
    size: [4, 2.8, 4],
    spots: [{ id: 'center', position: [0, 0, 0], yaw: 0 }],
    walls: [
      { id: 'north', normal: [0, 0, 1], center: [0, 1.4, -2] },
      { id: 'south', normal: [0, 0, -1], center: [0, 1.4, 2] },
    ],
  };
  const castMap = new Map([
    [
      'a',
      {
        id: 'a',
        position: new THREE.Vector3(0, 0, 0),
        headWorld: new THREE.Vector3(0, 1.5, 0),
        yaw: 0,
        baseYaw: 0,
        spec: { id: 'a', at: { spot: 'center' } },
      },
    ],
    [
      'b',
      {
        id: 'b',
        position: new THREE.Vector3(0, 0, -1.5),
        headWorld: new THREE.Vector3(0, 1.5, -1.5),
        yaw: 180,
        baseYaw: 180,
        spec: { id: 'b', at: { position: [0, 0, -1.5] } },
      },
    ],
  ]);

  // Reviewer script exact check
  const pinnedOut = resolveCamera(
    {
      shot: 'extreme close-up',
      from: { front: 'a', distance: 2.6, height: 'eye' },
      look_at: 'a.head',
      lens_mm: 50,
      pinned: true,
    },
    castMap,
    setSpec,
    { width: 1024, height: 576 }
  );
  assert.strictEqual(pinnedOut.lens_mm, 50, `Expected pinned lens_mm=50, got ${pinnedOut.lens_mm}`);

  const unpinnedOut = resolveCamera(
    {
      shot: 'extreme close-up',
      from: { front: 'a', distance: 2.6, height: 'eye' },
      look_at: 'a.head',
      lens_mm: 50,
    },
    castMap,
    setSpec,
    { width: 1024, height: 576 }
  );
  assert.strictEqual(unpinnedOut.lens_mm, 70, `Expected unpinned ECU lens_mm=70, got ${unpinnedOut.lens_mm}`);

  // Pinned OTS and behind-subject wide should keep exact lens_mm and skip OTS solver / behind-subject fix
  const pinnedOts = resolveCamera(
    {
      shot: 'over the shoulder',
      from: { behind: 'a', distance: 1.8, height: 'eye' },
      look_at: 'b.head',
      lens_mm: 42,
      pinned: true,
    },
    castMap,
    setSpec,
    { width: 1024, height: 576 }
  );
  assert.strictEqual(pinnedOts.lens_mm, 42);
  assert.deepStrictEqual(pinnedOts.target.toArray(), [0, 1.5, -1.5]);

  const pinnedWideBehind = resolveCamera(
    {
      shot: 'wide',
      from: { behind: 'a', distance: 2.6, height: 'eye' },
      look_at: 'a.head',
      lens_mm: 31,
      pinned: true,
    },
    castMap,
    setSpec,
    { width: 1024, height: 576 }
  );
  assert.strictEqual(pinnedWideBehind.lens_mm, 31);

  // Finding 10: Pinned behind-subject through-window camera must keep explicit look_at / target exact
  const windowSetSpec = {
    id: 'set.bedroom_small',
    interior: true,
    size: [4, 2.8, 4],
    spots: [
      {
        id: 'window_1',
        kind: 'window',
        position: [0, 0, -2],
        yaw: 0,
        sides: ['inside', 'outside'],
        inside: { position: [0, 0, -1.52], yaw: 0 },
        outside: { position: [0, -0.15, -2.65], yaw: 180 },
      },
    ],
    openings: [
      { id: 'window_1', kind: 'window', position: [0, 0, -2], through_dir: [0, 0, -1] },
    ],
    walls: [
      { id: 'north', normal: [0, 0, 1], center: [0, 1.4, -2] },
    ],
  };
  const throughCastMap = new Map([
    [
      'a',
      {
        id: 'a',
        position: new THREE.Vector3(0, 0, -1.52),
        headWorld: new THREE.Vector3(0, 1.5, -1.52),
        yaw: 0,
        baseYaw: 0,
        spec: { id: 'a', at: { spot: 'window_1', side: 'inside' }, facing: { toward: 'spot:window_1', through: true } },
      },
    ],
    [
      'b',
      {
        id: 'b',
        position: new THREE.Vector3(1.0, 0, 0),
        headWorld: new THREE.Vector3(1.0, 1.5, 0),
        yaw: 0,
        baseYaw: 0,
        spec: { id: 'b', at: { position: [1.0, 0, 0] } },
      },
    ],
  ]);
  const pinnedThrough = resolveCamera(
    {
      shot: 'wide',
      from: { behind: 'a', distance: 2.6, height: 'eye' },
      look_at: [0, 1, 0],
      lens_mm: 28,
      pinned: true,
    },
    throughCastMap,
    windowSetSpec,
    { width: 1024, height: 576 }
  );
  assert.deepStrictEqual(pinnedThrough.target.toArray(), [0, 1, 0], `Pinned through-window camera modified target: ${pinnedThrough.target.toArray()}`);

  const pinnedMediumTwo = resolveCamera(
    {
      shot: 'medium',
      from: { behind: 'a', distance: 2.2, height: 'eye' },
      look_at: [0, 1, 0],
      lens_mm: 35,
      pinned: true,
    },
    throughCastMap,
    windowSetSpec,
    { width: 1024, height: 576 }
  );
  assert.deepStrictEqual(pinnedMediumTwo.target.toArray(), [0, 1, 0]);
  const pinnedPOV = resolveCamera(
    { shot: 'pov', pinned: true, from: { front: 'a' }, look_at: [0, 1, 0] },
    throughCastMap, windowSetSpec
  );
  assert.deepStrictEqual(pinnedPOV.target.toArray(), [0, 1, 0], 'Pinned POV must preserve the explicit target');
  console.log('PASS Fix 6 / F10: pinned cameras keep exact lens and target');
}

// Layout camera intent survives normalization and resolves from the subject's eyes.
{
  const set = {
    id: 'set.car_interior', interior: true,
    walls: [
      { normal: [1, 0, 0], center: [-0.8, 0, 0] },
      { normal: [-1, 0, 0], center: [0.8, 0, 0] },
      { normal: [0, 0, 1], center: [0, 0, -0.8] },
    ],
  };
  const subject = {
    id: 'driver', position: new THREE.Vector3(-0.37, 0, 0),
    headWorld: new THREE.Vector3(-0.37, 1, 0), yaw: 0, baseYaw: 0,
  };
  const cast = new Map([['driver', subject]]);
  const root = normalizeScene({ camera: {
    shot: 'POV', from: { behind: 'driver' }, look_at: [0, 1, -2],
    side_intent: 'pov', inside_vehicle: true,
  } }, []);
  const pov = resolveCamera(root.camera, cast, set);
  assert(pov.position.distanceTo(subject.headWorld) < 0.3, 'POV starts at the eye, not the target');
  assert.deepStrictEqual(pov.target.toArray(), [0, 1, -2], 'POV preserves the chosen target');
  const wide = resolveCamera({ shot: 'wide', from: { front: 'driver' }, inside_vehicle: true }, cast, set);
  assert(wide.position.z >= -0.8, 'Interior framing stays behind the windshield');
  console.log('PASS: layout camera intent survives normalization and resolves inside the vehicle');
}

// --- Fix 2 & 3: normalizeScene + direct malformed calls ---
{
  // Reviewer malformed direct calls
  const camSpec = resolveCameraSpec(
    { set: { id: 'set.bedroom_small' }, cast: {}, props: [] },
    [{ id: 'set.bedroom_small', spots: [] }]
  );
  assert.strictEqual(camSpec.shot, 'wide');

  const emptyIdx = {
    cast: {
      bodies: [],
      bodiesByKey: new Map(),
      outfitsByKey: new Map(),
      outfitStyles: [],
      hairByKey: new Map(),
      hairStyles: [],
      glassesByKey: new Map(),
      beardsByKey: new Map(),
      linesByKey: new Map(),
    },
  };
  const sel = resolveCastSelection(null, emptyIdx, [], []);
  assert.ok(sel && sel.body);

  // Duplicate cast & prop IDs
  const warnings = [];
  const propMap = new Map();
  const norm = normalizeScene(
    {
      set: { id: 'set.bedroom_small' },
      cast: [
        { id: 'mildred', look: { age: 11 } },
        { id: 'mildred', look: { age: 25 } },
        { id: 'mildred', look: { age: 40 } },
      ],
      props: [
        { id: 'prop.crate', at: { spot: 'room_center' } },
        { id: 'prop.crate', at: { position: [1, 0, 1] } },
      ],
    },
    warnings,
    propMap
  );
  assert.deepStrictEqual(norm.cast.map((c) => c.id), ['mildred', 'mildred-2', 'mildred-3']);
  assert.deepStrictEqual(norm.props.map((p) => p.id), ['prop.crate', 'prop.crate-2']);
  assert.strictEqual(warnings.filter((w) => w.includes('Duplicate')).length, 3);
  const propsManifest = JSON.parse(fs.readFileSync(path.join(CATALOG_DIR, 'props/manifest.json'), 'utf8'));
  const propsById = new Map(propsManifest.map((p) => [p.id, p]));
  assert.strictEqual(resolvePropCatalogId('prop.crate-2', propsById, propMap), 'prop.crate');
  assert.strictEqual(resolvePropCatalogId('prop.crate-2', propsById, null), 'prop.crate');

  // M2: Duplicate renaming must not steal explicit IDs anywhere in the scene
  const m2Warnings = [];
  const m2Scene = normalizeScene(
    {
      set: { id: 'set.bedroom_small' },
      cast: [
        { id: 'a', look: { age: 20 }, at: { position: [-1, 0, 0] }, facing: { toward: 'a' } },
        { id: 'a', look: { age: 30 }, at: { position: [0, 0, 0] }, facing: { toward: 'a' } },
        { id: 'a-2', look: { age: 40 }, at: { position: [1, 0, 0] } },
      ],
      props: [
        { id: 'prop.crate', at: { position: [0, 0, 0] } },
        { id: 'prop.crate', at: { position: [1, 0, 0] } },
        { id: 'prop.crate-2', at: { position: [2, 0, 0] } },
      ],
      camera: { from: { behind: 'a-2', distance: 2, height: 'eye' }, look_at: 'a.head', shot: 'medium' },
    },
    m2Warnings
  );
  assert.deepStrictEqual(m2Scene.cast.map((c) => c.id), ['a', 'a-3', 'a-2']);
  assert.deepStrictEqual(m2Scene.props.map((p) => p.id), ['prop.crate', 'prop.crate-3', 'prop.crate-2']);
  assert.strictEqual(m2Scene.camera.from.behind, 'a-2');
  assert.strictEqual(m2Scene.camera.look_at, 'a.head');
  assert.strictEqual(m2Scene.cast[1].facing.toward, 'a');

  // M2: 3-deep chains
  const chain1 = normalizeScene({
    cast: [
      { id: 'a' },
      { id: 'a' },
      { id: 'a-2' },
      { id: 'a-2' },
      { id: 'a-2-2' },
    ],
  });
  assert.deepStrictEqual(chain1.cast.map((c) => c.id), ['a', 'a-3', 'a-2', 'a-2-3', 'a-2-2']);

  const chain2 = normalizeScene({
    cast: [
      { id: 'a' },
      { id: 'a' },
      { id: 'a-2' },
      { id: 'a-3' },
      { id: 'a-4' },
    ],
  });
  assert.deepStrictEqual(chain2.cast.map((c) => c.id), ['a', 'a-5', 'a-2', 'a-3', 'a-4']);

  const chain3 = normalizeScene({
    cast: [
      { id: 'a' },
      { id: 'a' },
      { id: 'a' },
      { id: 'a-2' },
      { id: 'a-2' },
      { id: 'a-2-2' },
      { id: 'a-2-2' },
    ],
  });
  assert.deepStrictEqual(chain3.cast.map((c) => c.id), ['a', 'a-3', 'a-4', 'a-2', 'a-2-3', 'a-2-2', 'a-2-2-2']);

  // Finding 7: Rebuild every nested object from known fields, stripping unknown and prototype-like keys
  const protoKeys = ['toString', 'valueOf', 'constructor', '__proto__', 'hasOwnProperty'];
  const injectProto = (obj) => {
    for (const k of protoKeys) {
      Object.defineProperty(obj, k, { value: null, enumerable: true, configurable: true, writable: true });
    }
    obj.unknownExtra = { nested: 1 };
    return obj;
  };
  const pollutedScene = injectProto({
    format: 'scenesketch.scene/1',
    set: injectProto({
      id: 'set.bedroom_small',
      time: 'night',
      lights: injectProto({}),
    }),
    cast: [
      injectProto({
        id: 'a',
        look: injectProto({
          age: 25,
          hair: injectProto({ style: 'short_textured', color: 'brown' }),
        }),
        at: injectProto({ spot: 'room_center' }),
        facing: injectProto({ toward: 'camera' }),
        hold: injectProto({ right: 'prop.flashlight' }),
      }),
    ],
    props: [
      injectProto({
        id: 'prop.crate',
        at: injectProto({ spot: 'yard_center' }),
        facing: injectProto({ yaw: 45 }),
      }),
    ],
    camera: injectProto({
      shot: 'wide',
      lens_mm: 28,
      look_at: 'a.head',
      from: injectProto({ behind: 'a', distance: 2.6, height: 'eye' }),
    }),
  });
  const cleaned = normalizeScene(pollutedScene);
  const checkCleanObj = (obj, label) => {
    assert.ok(obj && typeof obj === 'object' && !Array.isArray(obj), `${label} should be plain object`);
    assert.strictEqual(Object.prototype.hasOwnProperty.call(obj, 'unknownExtra'), false, `${label} kept unknownExtra`);
    for (const k of protoKeys) {
      assert.strictEqual(Object.prototype.hasOwnProperty.call(obj, k), false, `${label} kept prototype key ${k}`);
    }
  };
  checkCleanObj(cleaned, 'root');
  checkCleanObj(cleaned.set, 'set');
  assert.strictEqual(cleaned.set.lights, undefined, 'Non-string set.lights must be dropped');
  checkCleanObj(cleaned.cast[0], 'cast[0]');
  checkCleanObj(cleaned.cast[0].look, 'cast[0].look');
  checkCleanObj(cleaned.cast[0].look.hair, 'cast[0].look.hair');
  checkCleanObj(cleaned.cast[0].at, 'cast[0].at');
  checkCleanObj(cleaned.cast[0].facing, 'cast[0].facing');
  checkCleanObj(cleaned.cast[0].hold, 'cast[0].hold');
  checkCleanObj(cleaned.props[0], 'props[0]');
  checkCleanObj(cleaned.props[0].at, 'props[0].at');
  checkCleanObj(cleaned.props[0].facing, 'props[0].facing');
  checkCleanObj(cleaned.camera, 'camera');
  checkCleanObj(cleaned.camera.from, 'camera.from');
  assert.strictEqual(`${cleaned.set.lights || ''}`, '');
  const lone = normalizeScene({ cast: { id: 'a' }, props: { id: 'prop.crate' } });
  assert.deepStrictEqual(lone.cast.map(({ id }) => id), ['a']);
  assert.deepStrictEqual(lone.props.map(({ id }) => id), ['prop.crate']);
  for (const value of [null, false, 5, 'invalid']) {
    const normalized = normalizeScene({ cast: value, props: value });
    assert.deepStrictEqual([normalized.cast, normalized.props], [[], []]);
  }
  console.log('PASS Fix 2 & 3 (unit): normalizeScene + M2 + F7 + malformed direct calls');
}

// --- Fix 8: removeCastMember pure function ---
{
  const scene = {
    format: 'scenesketch.scene/1',
    set: { id: 'set.bedroom_small' },
    cast: [
      { id: 'a', at: { spot: 'bed_1' }, facing: { toward: 'b' } },
      { id: 'b', at: { spot: 'window_1' }, facing: { toward: 'a', through: true } },
      { id: 'c', at: { spot: 'room_center' }, facing: { toward: 'a' } },
    ],
    props: [],
    camera: {
      shot: 'medium close-up',
      from: { front: 'a', distance: 1.4, height: 'eye' },
      look_at: 'a.head',
      lens_mm: 50,
    },
  };
  const origJson = JSON.stringify(scene);
  const afterA = removeCastMember(scene, 'a');
  assert.strictEqual(JSON.stringify(scene), origJson, 'removeCastMember must be pure');
  assert.deepStrictEqual(afterA.cast.map((c) => c.id), ['b', 'c']);
  assert.strictEqual(afterA.cast[0].facing.toward, 'camera');
  assert.strictEqual(afterA.cast[0].facing.through, undefined);
  assert.strictEqual(afterA.cast[1].facing.toward, 'camera');
  assert.strictEqual(afterA.camera.shot, 'medium close-up');
  assert.strictEqual(afterA.camera.from.front, 'b');
  assert.strictEqual(afterA.camera.look_at, 'b.head');
  assert.strictEqual(afterA.camera.lens_mm, 50);

  const afterB = removeCastMember(afterA, 'b');
  assert.strictEqual(afterB.camera.from.front, 'c');
  assert.strictEqual(afterB.camera.look_at, 'c.head');

  const afterC = removeCastMember(afterB, 'c');
  assert.strictEqual(afterC.cast.length, 0);
  assert.deepStrictEqual(afterC.camera, { shot: 'wide', lens_mm: 28 });

  // Finding 12: Drop non-object entries in cast and props before removing cast member
  const malformed1 = removeCastMember({ cast: [{ id: 'a' }, [], null] }, 'a');
  assert.deepStrictEqual(malformed1.cast, []);

  const malformed2 = removeCastMember(
    {
      cast: [{ id: 'a' }, [], null, 42, 'bad', { id: 'b' }],
      props: [null, [], 'bad', 7, { id: 'prop.crate' }],
      camera: { from: { front: 'a' }, look_at: 'a.head' },
    },
    'a'
  );
  assert.deepStrictEqual(malformed2.cast, [{ id: 'b' }]);
  assert.deepStrictEqual(malformed2.props, [{ id: 'prop.crate' }]);
  assert.strictEqual(malformed2.camera.from.front, 'b');
  assert.strictEqual(malformed2.camera.look_at, 'b.head');

  const malformed3 = removeCastMember({ cast: 'bad', props: 'bad' }, 'a');
  assert.deepStrictEqual(malformed3, { cast: [], props: [] });
  assert.deepStrictEqual(removeCastMember({ cast: [{ id: 'a' }], props: { id: 'prop.crate' } }, 'a'),
    { cast: [], props: [{ id: 'prop.crate' }] });
  assert.deepStrictEqual(removeCastMember({ cast: { id: 'b' }, props: null }, 'a'),
    { cast: [{ id: 'b' }], props: [] });
  console.log('PASS Fix 8 & F12: removeCastMember pure logic and malformed cleanup');
}

// --- Fix 9 (CatalogStore unit): interrupted load resolves cancelled & leaves gltfLoader === null ---
{
  const savedFetch = globalThis.fetch;
  globalThis.fetch = async () => {
    await new Promise((r) => setTimeout(r, 25));
    return { ok: true, json: async () => [] };
  };
  try {
    const testStore = new CatalogStore();
    const loading = testStore.load('sscatalog://v1');
    setTimeout(() => testStore.unload(), 5);
    const res = await loading;
    assert.strictEqual(res.cancelled, true);
    assert.strictEqual(testStore.gltfLoader, null);

    // H4: Synchronous same-turn unload right after store.load() must cancel load and leave gltfLoader === null
    const testStore2 = new CatalogStore();
    const p = testStore2.load('sscatalog://v1');
    await testStore2.unload();
    const res2 = await p;
    assert.strictEqual(res2.cancelled, true);
    assert.strictEqual(testStore2.gltfLoader, null);
    console.log('PASS Fix 9 & H4 (CatalogStore): interrupted and same-turn unload cancelled cleanly');
  } finally {
    globalThis.fetch = savedFetch;
  }
}

// --- Integration tests using real catalog + 51 scenes in Node ---
const server = http.createServer((req, res) => {
  const u = decodeURIComponent(req.url.split('?')[0]);
  const fp = u.startsWith('/catalog/') ? path.join(CATALOG_DIR, u.slice(9)) : path.join(RENDERER_DIR, u.slice(10));
  if (!fs.existsSync(fp)) { res.writeHead(404); res.end(); return; }
  res.writeHead(200);
  res.end(fs.readFileSync(fp));
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const { port } = server.address();
const baseUrl = `http://127.0.0.1:${port}/catalog/`;

try {
  await SceneSketchRenderer.loadCatalog(baseUrl);

  {
    const scene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.street' },
      cast: [{
        id: 'subject', at: { position: [0, 0, 0.25] }, pose: 'pose.stand_neutral',
        layout_lock: true, facing: { toward: 'camera' },
      }],
      props: [{ id: 'prop.crate', at: { position: [0, 0, 0] } }],
      camera: { shot: 'medium', from: { position: [0, 0.2, 0] },
        look_at: [2, 0.2, 0], geometry_clearance: true },
    };
    const { diagnostics } = await SceneSketchRenderer.render(scene, { diagnosticsOnly: true });
    assert.notDeepEqual(diagnostics.camera.position, scene.camera.from.position, 'fixture must relocate the camera');
    assert.equal(diagnostics.cast[0].facingCamera, 1, 'cast should face the relocated camera');
  }

  const clearanceStore = new CatalogStore();
  await clearanceStore.load(baseUrl);
  const { buildSet } = await import('../setBuilder.js');
  const { cameraObstacles, clearCameraPosition, isCameraClear } = await import('../cameraClearance.js');
  const { resolveCameraAndHideOccluders } = await import('../occluders.js');
  const view = new THREE.PerspectiveCamera(60, 16 / 9, 0.05, 60);
  const up = new THREE.Vector3(0, 1, 0);
  for (const spec of clearanceStore.sets) {
    const { setGroup, walls } = await buildSet(spec, (kind, file) => clearanceStore.loadModel(kind, file));
    const obstacles = cameraObstacles(setGroup, []);
    const mesh = setGroup.getObjectByProperty('isMesh', true);
    assert.ok(mesh && obstacles.length, spec.id);
    const embedded = mesh.geometry.boundingBox.getCenter(new THREE.Vector3()).applyMatrix4(mesh.matrixWorld);
    assert.ok(!isCameraClear(embedded, view, obstacles), spec.id);
    const cleared = clearCameraPosition(embedded, embedded.clone().add(up), view, obstacles);
    assert.ok(cleared && isCameraClear(cleared, view, obstacles), spec.id);
    assert.equal(clearCameraPosition(cleared, embedded, view, obstacles), cleared, spec.id);
    const target = embedded.clone().add(up);
    view.position.copy(embedded);
    view.lookAt(target);
    view.updateMatrixWorld(true);
    const finalCam = { position: embedded.clone(), target, fov: view.fov };
    resolveCameraAndHideOccluders({
      camera: view, finalCam, camSpec: { geometry_clearance: true }, castList: [],
      setGroup, staticPropGroups: [], walls, setSpec: spec,
    });
    assert.ok(isCameraClear(view.position, view, obstacles), spec.id);
    assert.deepEqual(finalCam.position.toArray(), view.position.toArray(), spec.id);
  }
  const glass = new THREE.Mesh(new THREE.BoxGeometry(2, 2, 0.01),
    new THREE.MeshBasicMaterial({ transparent: true, opacity: 0.25 }));
  glass.position.z = 0.04;
  const glassObstacles = cameraObstacles(null, [glass]);
  const eye = new THREE.Vector3(0, 0, 0);
  const target = new THREE.Vector3(0, 0, -1);
  assert.equal(isCameraClear(eye, view, glassObstacles), false);
  const escaped = clearCameraPosition(eye, target, view, glassObstacles);
  assert.ok(escaped.z < 0 && isCameraClear(escaped, view, glassObstacles));
  const opposite = clearCameraPosition(eye, target, view, glassObstacles, (p) => p.z < -1);
  assert.ok(opposite.z < -1 && isCameraClear(opposite, view, glassObstacles));
  console.log(`PASS: near-plane clearance on ${clearanceStore.sets.length} catalog sets and glass props`);
  const loadedSets = clearanceStore.sets;
  await clearanceStore.unload();

  // Collect 51 scenes
  const { convertAll9b, loadV1AndMockCatalogs } = await import(path.join(TESTS_V1_1_DIR, 'convert_9b.mjs'));
  const { sets } = loadV1AndMockCatalogs();
  const scenes51 = [
    {
      id: 'mildred',
      scene: {
        format: 'scenesketch.scene/1',
        set: { id: 'set.bedroom_small', time: 'night', lights: 'lamp_on' },
        cast: [
          {
            id: 'mildred',
            look: { age: 11, sex: 'female', outfit: 'tshirt_jeans', glasses: 'round' },
            at: { spot: 'window_1', side: 'inside', offset: [0, 0, 0.15] },
            facing: { toward: 'spot:window_1', through: true },
            pose: 'pose.lean_binoculars',
            hold: { both: 'prop.binoculars' },
          },
        ],
        props: [{ id: 'prop.crate', at: { spot: 'yard_center' } }],
        camera: { shot: 'wide', from: { behind: 'mildred', distance: 2.6, height: 'eye' }, look_at: 'mildred.head', lens_mm: 28 },
      },
    },
    ...sets.map((s) => ({
      id: s.id,
      scene: {
        format: 'scenesketch.scene/1',
        set: { id: s.id, time: 'day', lights: 'daylight' },
        cast: [
          { id: 'elder', look: { age: 70, sex: 'male', outfit: 'cardigan' }, at: { spot: s.spots?.[0]?.id || 'room_center' }, pose: 'pose.stand_neutral' },
          { id: 'youth', look: { age: 11, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: s.spots?.[1]?.id || 'room_center' }, pose: 'pose.stand_neutral' },
        ],
        props: [],
        shot_type: 'wide',
        focus: 'elder',
      },
    })),
    ...convertAll9b().map((it) => ({ id: it.id, scene: it.scene })),
  ];

  // Baking a settle pass retains the mark, and with it the mark's yaw and support height.
  function bakeSettled(scene, moves) {
    const baked = structuredClone(scene);
    const setSpec = loadedSets.find((set) => set.id === baked.set.id);
    for (const move of moves) {
      const list = move.kind === 'cast' ? baked.cast : baked.props;
      const item = list?.find((entry) => entry.id === move.id);
      if (!item) continue;
      const at = item.at || {};
      if (move.kind === 'cast' && at.spot) {
        const { position, yaw } = resolveAtPlacement({ ...at, offset: undefined }, setSpec);
        const offset = new THREE.Vector3(...move.to).sub(position);
        offset.applyAxisAngle(new THREE.Vector3(0, 1, 0), -yaw * Math.PI / 180);
        item.at = { ...at, offset: offset.toArray() };
      } else {
        const { yaw } = resolveAtPlacement(at, setSpec);
        if (move.kind === 'prop' && yaw && item.yaw == null && item.facing?.yaw == null) item.yaw = yaw;
        item.at = { position: move.to };
      }
    }
    return baked;
  }

  const renderSettled = (scene) => SceneSketchRenderer.render(scene, {
    width: 1024, height: 576, diagnosticsOnly: true,
  });
  for (const item of scenes51) {
    const first = await renderSettled(item.scene);
    const repeated = await renderSettled(item.scene);
    for (const key of ['cast', 'camera', 'settled']) {
      assert.deepEqual(first.diagnostics[key], repeated.diagnostics[key], item.id);
    }

    let scene = normalizeScene(item.scene, []);
    let result = first;
    for (let pass = 0; pass < 8 && result.diagnostics.settled.length; pass++) {
      scene = bakeSettled(scene, result.diagnostics.settled);
      result = await renderSettled(scene);
      if (item.id === 'set.kitchen' && pass === 0) {
        // Diagnostics persist millimeter positions, so a projected edge can round differently.
        for (const [index, { screenBox }] of first.diagnostics.cast.entries()) {
          const replay = result.diagnostics.cast[index].screenBox;
          assert.ok(screenBox.every((value, edge) => Math.abs(value - replay[edge]) <= 0.25),
            'kitchen settling replay must retain the original spot yaw');
        }
      }
    }
    assert.deepEqual(result.diagnostics.settled, [], 'Settling did not converge for ' + item.id);
  }
  console.log('PASS: deterministic rendering and settling convergence across all 51 scenes');

  // --- Fix 9 (Renderer): 10 renders interrupted by unload(), then render again ---
  const mildred = scenes51[0].scene;
  const expectedMildred = await SceneSketchRenderer.render(mildred, { width: 512, height: 288, diagnosticsOnly: true });
  const batch = [];
  for (let i = 0; i < 10; i++) {
    batch.push(SceneSketchRenderer.render(scenes51[i % scenes51.length].scene, { width: 512, height: 288, diagnosticsOnly: true }));
  }
  const unloadPromise = SceneSketchRenderer.unload();
  const afterUnloadRender = await SceneSketchRenderer.render(mildred, { width: 512, height: 288, diagnosticsOnly: true });
  await unloadPromise;
  const batchResults = await Promise.all(batch);
  assert.strictEqual(batchResults.length, 10);
  assert.strictEqual(afterUnloadRender.cancelled, undefined);
  assert.deepStrictEqual(afterUnloadRender.diagnostics.camera, expectedMildred.diagnostics.camera);
  assert.deepStrictEqual(afterUnloadRender.diagnostics.cast, expectedMildred.diagnostics.cast);
  console.log('PASS Fix 9 (Node): 10 renders + mid-way unload() + re-render');

  // --- Fix 3 (Fuzz): 2,000 mutated scenes through resolveCamera ---
  let fuzzed = 0;
  let rngState = 0x12345678;
  const rand = () => {
    rngState = (rngState * 1664525 + 1013904223) >>> 0;
    return rngState / 0x100000000;
  };
  const garbageValues = [null, undefined, 0, -1e30, 1e30, Infinity, -Infinity, NaN, 'NaN', 'bad', '', {}, [], [NaN, 'x', Infinity], true, false, { toString: null }];
  const protoInjectionKeys = ['toString', 'valueOf', 'constructor', '__proto__', 'hasOwnProperty'];
  const pickGarbage = () => garbageValues[Math.floor(rand() * garbageValues.length)];
  const mutateVal = (val, depth = 0) => {
    if (depth > 4) return val;
    if (rand() < 0.18) return pickGarbage();
    if (Array.isArray(val)) {
      if (rand() < 0.15) return pickGarbage();
      return val.map((x) => mutateVal(x, depth + 1));
    }
    if (val && typeof val === 'object') {
      const out = {};
      for (const k of Object.keys(val)) {
        if (rand() < 0.15) continue; // drop key
        out[k] = mutateVal(val[k], depth + 1);
      }
      if (rand() < 0.1) out.extra = pickGarbage();
      if (rand() < 0.25) {
        const pk = protoInjectionKeys[Math.floor(rand() * protoInjectionKeys.length)];
        Object.defineProperty(out, pk, { value: pickGarbage(), enumerable: true, configurable: true, writable: true });
      }
      return out;
    }
    return val;
  };

  for (let i = 0; i < 2000; i++) {
    const base = scenes51[i % scenes51.length].scene;
    const mutated = mutateVal(base);
    const cam = SceneSketchRenderer.resolveCamera(mutated);
    assert.ok(Array.isArray(cam.position) && cam.position.every(Number.isFinite));
    assert.ok(Array.isArray(cam.target) && cam.target.every(Number.isFinite));
    assert.ok(Number.isFinite(cam.lens_mm));
    fuzzed++;
  }
  console.log(`PASS Fix 3 (resolveCamera fuzz): ${fuzzed}/2000 mutated scenes resolved without throwing`);
} finally {
  await SceneSketchRenderer.unload();
  server.close();
}
