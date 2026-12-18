import assert from 'node:assert/strict';
import { test } from 'node:test';
import * as THREE from '../vendor/three/build/three.module.js';
import { resolveCamera } from '../cameraResolver.js';
import { cameraObstacles, clearCameraPosition } from '../cameraClearance.js';
import { resolveCameraAndHideOccluders } from '../occluders.js';

function actor(id, x = 0, z = 0, facing) {
  return {
    id, position: new THREE.Vector3(x, 0, z), headWorld: new THREE.Vector3(x, 1.5, z),
    eyeCenterWorld: new THREE.Vector3(x, 1.56, z), yaw: 0, baseYaw: 0, spec: { id, facing },
  };
}

test('pinning an anchored POV preserves the eye and the opening target', () => {
  const set = {
    id: 'set.room', interior: true, size: [4, 2.8, 4],
    spots: [{ id: 'window_1', position: [0, 0, -2], yaw: 0 }],
    openings: [{ id: 'window_1', kind: 'window', position: [0, 1.25, -2] }],
    walls: [],
  };
  const cast = new Map([['a', actor('a')]]);
  const base = { shot: 'POV', side_intent: 'pov', from: { behind: 'a' }, look_at: 'spot:window_1', lens_mm: 28 };
  const pinned = resolveCamera({ ...base, pinned: true }, cast, set);
  assert.deepEqual(pinned.position.toArray(), [0, 1.56, -0.055]);
  assert.deepEqual(pinned.target.toArray(), [0, 1.25, -2]);

  const exact = resolveCamera({ ...base, pinned: true, from: { position: [0.25, 1.5, 3] }, look_at: [1, 2, 3] }, cast, set);
  assert.deepEqual(exact.position.toArray(), [0.25, 1.5, 3]);
  assert.deepEqual(exact.target.toArray(), [1, 2, 3]);
});

test('the framing fallback respects the requested side of a through-facing actor', () => {
  const set = {
    id: 'set.wide', interior: true, size: [8, 2.8, 4],
    walls: [
      { normal: [1, 0, 0], center: [-4, 0, 0] },
      { normal: [-1, 0, 0], center: [4, 0, 0] },
      { normal: [0, 0, 1], center: [0, 0, -2] },
      { normal: [0, 0, -1], center: [0, 0, 2] },
    ],
    spots: [],
  };
  const cast = new Map([
    ['fg', actor('fg', 0, 1.4, { through: true })],
    ['c3', actor('c3', 3.5, 1.4)],
    ['c4', actor('c4', -3.5, 1.4)],
  ]);
  const resolved = resolveCamera({ shot: 'wide', frame_action: true, from: { behind: 'fg', distance: 0.4 }, look_at: 'fg.head' }, cast, set);
  assert.ok(resolved.position.z > 1.45, resolved.position.toArray().join(', '));
});

function block(width, height, depth, z = 0) {
  const mesh = new THREE.Mesh(new THREE.BoxGeometry(width, height, depth), new THREE.MeshBasicMaterial());
  mesh.position.set(0, 1, z);
  return mesh;
}

test('clearance keeps a POV inside the vehicle even when all allowed positions are obstructed', () => {
  const set = {
    id: 'set.car_interior', interior: true, size: [1.74, 1.46, 4.3],
    walls: [
      { normal: [1, 0, 0], center: [-0.8, 0, 0] },
      { normal: [-1, 0, 0], center: [0.8, 0, 0] },
      { normal: [0, 0, 1], center: [0, 0, -0.8] },
      { normal: [0, 0, -1], center: [0, 0, 1.2] },
    ],
  };
  const setGroup = new THREE.Group();
  setGroup.add(block(2, 2, 2, 0.2));
  const camera = new THREE.PerspectiveCamera(55, 16 / 9, 0.05, 60);
  const eye = new THREE.Vector3(0, 1, 0);
  const target = new THREE.Vector3(0, 1, -2);
  camera.position.copy(eye);
  camera.lookAt(target);
  camera.updateMatrixWorld(true);
  const finalCam = { position: eye.clone(), target, fov: 55 };
  resolveCameraAndHideOccluders({
    camera, finalCam,
    camSpec: { shot: 'POV', side_intent: 'pov', inside_vehicle: true, geometry_clearance: true },
    castList: [], setGroup, staticPropGroups: [], walls: [], setSpec: set,
  });
  assert.deepEqual(finalCam.position.toArray(), eye.toArray());
});

test('geometry clearance ignores hidden walls and their children', () => {
  const shown = block(1, 1, 1, -2);
  const wall = new THREE.Group();
  wall.visible = false;
  wall.add(block(2, 2, 2));
  const set = new THREE.Group();
  set.add(wall, shown);
  assert.equal(cameraObstacles(set, []).length, 1);
});

test('geometry clearance walks the exact position grid', () => {
  const set = new THREE.Group();
  set.add(block(2, 2, 0.5, -0.05));
  const camera = new THREE.PerspectiveCamera(55, 16 / 9, 0.05, 60);
  const position = new THREE.Vector3(0, 1, 0);
  const result = clearCameraPosition(position, new THREE.Vector3(0, 1, -1), camera, cameraObstacles(set, []));
  assert.ok(result);
  assert.deepEqual(result.toArray(), result.toArray().map(value => Math.round(value * 1000) / 1000));
});
