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

test('a corner that frames the group still has to be behind the anchor', () => {
  const set = {
    id: 'set.room', interior: true, size: [9, 3, 5], spots: [],
    walls: [
      { normal: [1, 0, 0], center: [-4.5, 0, 0] },
      { normal: [-1, 0, 0], center: [4.5, 0, 0] },
      { normal: [0, 0, 1], center: [0, 0, -2.5] },
      { normal: [0, 0, -1], center: [0, 0, 2.5] },
    ],
  };
  const marks = [[2.99, -2.58, 45], [0.17, -2.64, 45], [4.41, -2.94, 270],
    [0.58, 2.17, 225], [4.32, -1.44, 180]];
  const cast = new Map(marks.map(([x, z, yaw], index) => {
    const id = 'actor_' + index;
    const entry = actor(id, x, z, index === 0 ? { through: true } : undefined);
    return [id, { ...entry, yaw, baseYaw: yaw }];
  }));
  const spec = { shot: 'wide', frame_action: true, from: { behind: 'actor_0', distance: 1.07 },
    look_at: 'actor_0.head', lens_mm: 35 };
  const view = resolveCamera(spec, cast, set);
  const heading = new THREE.Vector3(-Math.SQRT1_2, 0, -Math.SQRT1_2);
  assert.ok(view.position.clone().sub(cast.get('actor_0').position).dot(heading) < -0.05,
    'the chosen corner cannot be on the front side');
});

function block(width, height, depth, z = 0) {
  const mesh = new THREE.Mesh(new THREE.BoxGeometry(width, height, depth), new THREE.MeshBasicMaterial());
  mesh.position.set(0, 1, z);
  return mesh;
}

test('description framing backs away from the group when an actor-centered view is too close', () => {
  const camera = new THREE.PerspectiveCamera(34, 16 / 9, 0.05, 60);
  const castList = [actor('a'), actor('b', -5), actor('c', 5)];
  const target = castList[0].headWorld.clone();
  camera.position.set(0, 1.5, 1.05);
  camera.lookAt(target);
  camera.updateMatrixWorld(true);
  const finalCam = { position: camera.position.clone(), target, fov: camera.fov };
  const { requiredVisibility } = resolveCameraAndHideOccluders({
    camera, finalCam, castList,
    camSpec: { shot: 'wide', from: { front: 'a' }, look_at: 'a.head', verify_visibility: true },
    setGroup: new THREE.Group(), staticPropGroups: [], walls: new Map(),
    setSpec: { interior: false, size: [24, 8, 24], spots: [] },
  });
  assert.equal(requiredVisibility.length, castList.length);
  assert.ok(requiredVisibility.every(({ inFrustum, visible }) => inFrustum && visible >= 0.6));
});

test('a dragged cast pin stays visible when the rebuilt kitchen shot cannot use its requested side', () => {
  const setSpec = {
    id: 'set.kitchen', interior: true, size: [6, 2.7, 5],
    walls: [
      { normal: [1, 0, 0], center: [-3, 0, 0] },
      { normal: [-1, 0, 0], center: [3, 0, 0] },
      { normal: [0, 0, 1], center: [0, 0, -2.5] },
      { normal: [0, 0, -1], center: [0, 0, 2.5] },
    ],
  };
  const mildred = actor('mildred', 2.6, 2.32, { through: true });
  mildred.spec.pinned = true;
  mildred.spec.at = { position: mildred.position.toArray() };
  const camera = new THREE.PerspectiveCamera(35, 16 / 9, 0.05, 60);
  const target = new THREE.Vector3(2.6, 1.25, 0.5);
  camera.position.set(2.6, 1.5, 2.2);
  camera.lookAt(target);
  const finalCam = { position: camera.position.clone(), target, fov: 35 };
  const result = resolveCameraAndHideOccluders({
    camera, finalCam,
    camSpec: {
      shot: 'medium', from: { behind: 'mildred' }, look_at: 'spot:door_1',
      frame_action: true, geometry_clearance: true,
    },
    castList: [mildred], setGroup: new THREE.Group(), staticPropGroups: [], walls: new Map(), setSpec,
  });
  assert.deepEqual(mildred.spec.at.position, [2.6, 0, 2.32]);
  assert.ok(result.subjectCoverage.get(mildred.id).headVisible >= 0.85);
  const head = mildred.headWorld.clone().project(camera);
  assert.ok(Math.abs(head.x) < 0.96 && Math.abs(head.y) < 0.96 && Math.abs(head.z) < 1);
});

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
  assert.deepEqual(result.toArray(), result.toArray().map(value => Math.round(value * 1e4) / 1e4));
});

for (const [axis, edge] of [['y', 0.96], ['z', 1]]) {
  test(`action framing treats sub-grid differences at the ${axis} edge consistently`, () => {
    function recover(coordinate) {
      const camera = new THREE.PerspectiveCamera(48, 16 / 9, 0.1, 8);
      const target = new THREE.Vector3(0, 1.5, 0);
      camera.position.set(0, 1.5, 6);
      camera.lookAt(target);
      camera.updateMatrixWorld(true);
      const head = new THREE.Vector3();
      head[axis] = coordinate;
      head.unproject(camera);
      const person = { ...actor('a'), headWorld: head, position: head.clone().setY(0) };
      const original = camera.position.clone();
      const finalCam = { position: original.clone(), target: target.clone(), fov: camera.fov };
      resolveCameraAndHideOccluders({
        camera, finalCam, camSpec: { shot: 'wide', frame_action: true, look_at: 'a.head' },
        castList: [person], walls: [], setSpec: {
          interior: true, size: [30, 12, 12], walls: [{ normal: [0, 0, -1], center: [0, 0, 6] }],
        },
      });
      return finalCam.position.distanceTo(original) > 0.1;
    }
    assert.equal(recover(edge - 1e-7), true, 'the boundary grid cell triggers recovery from the inside');
    assert.equal(recover(edge + 1e-7), true, 'the boundary grid cell triggers recovery from the outside');
    assert.equal(recover(edge - 0.001), false, 'a clearly in-frame subject keeps the original camera');
  });
}

test('description visibility recovers a named object without hiding it or leaving the room', () => {
  const box = (name, x, y, z, w, h, d) => {
    const node = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), new THREE.MeshBasicMaterial());
    node.name = name;
    node.position.set(x, y, z);
    node.updateMatrixWorld(true);
    return node;
  };
  const setGroup = new THREE.Group();
  const furniture = new THREE.Group();
  furniture.name = 'furniture';
  setGroup.add(furniture);
  const desk = box('desk', 1.25, 0.4, 0, 0.9, 0.8, 0.55);
  furniture.add(desk);
  const prop = box('prop.book', 1.25, 0.88, 0, 0.28, 0.13, 0.22);
  const room = {
    interior: true,
    walls: [
      { normal: [0, 0, -1], center: [0, 1.4, 2.4] },
      { normal: [0, 0, 1], center: [0, 1.4, -2.4] },
      { normal: [0, -1, 0], center: [0, 2.8, 0] },
    ],
  };
  const person = actor('person', -0.8, 0);
  person.hipsWorld = new THREE.Vector3(-0.8, 0.82, 0);
  const camera = new THREE.PerspectiveCamera(30, 16 / 9, 0.05, 60);
  camera.position.set(-0.8, 1.5, 2.3);
  camera.lookAt(person.headWorld);
  const finalCam = { position: camera.position.clone(), target: person.headWorld.clone(), fov: camera.fov };
  const camSpec = {
    shot: 'medium', verify_visibility: true, look_at: 'person.head',
    required_furniture: ['desk'], required_props: ['prop.book', 'prop.missing'],
  };
  const result = resolveCameraAndHideOccluders({
    camera, finalCam, camSpec, castList: [person], setGroup, staticPropGroups: [prop], walls: new Map(), setSpec: room,
  });
  assert.ok(camera.position.z <= 2.26);
  for (const name of ['person', 'desk', 'prop.book']) {
    const element = result.requiredVisibility.find((item) => item.id === name);
    assert.ok(element?.inFrustum && element.visible >= 0.6, JSON.stringify(result.requiredVisibility));
  }
  assert.equal(result.requiredVisibility.find((item) => item.id === 'prop.missing')?.visible, 0);
  assert.equal(desk.visible && prop.visible, true);
});


test('an interior feature viewpoint clears a performer already occupying the mark', () => {
  const setGroup = new THREE.Group();
  const performer = actor('person');
  performer.bounds = new THREE.Box3(new THREE.Vector3(-0.21, 0, -0.21), new THREE.Vector3(0.21, 1.8, 0.21));
  performer.hipsWorld = new THREE.Vector3(0, 0.82, 0);
  const camera = new THREE.PerspectiveCamera(52, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.5, 0);
  const target = new THREE.Vector3(0, 1.18, 0);
  camera.lookAt(target);
  const finalCam = { position: camera.position.clone(), target, fov: camera.fov };
  resolveCameraAndHideOccluders({
    camera, finalCam, castList: [performer], setGroup, staticPropGroups: [], walls: new Map(),
    camSpec: { shot: 'close-up', verify_visibility: true, vantage: 'vantage:spot:seat', look_at: 'person.head' },
    setSpec: { interior: true, walls: [] },
  });
  assert.ok(!performer.bounds.containsPoint(camera.position));
  assert.ok(camera.position.distanceTo(performer.headWorld) >= 0.28);
});

test('a rear close shot fits head and shoulders without including the knees', () => {
  const performer = actor('person');
  performer.headWorld.set(0, 1.57, 0);
  performer.chestWorld = new THREE.Vector3(0, 1.28, 0);
  performer.hipsWorld = new THREE.Vector3(0, 0.85, 0);
  const camera = new THREE.PerspectiveCamera(30, 16 / 9, 0.05, 60);
  camera.position.set(0, 1.55, 2.6);
  camera.lookAt(performer.headWorld);
  const finalCam = { position: camera.position.clone(), target: performer.headWorld.clone(), fov: camera.fov };
  resolveCameraAndHideOccluders({
    camera, finalCam, castList: [performer], setGroup: new THREE.Group(), staticPropGroups: [], walls: new Map(),
    camSpec: { shot: 'close-up', verify_visibility: true, tight_subject: 'person',
      from: { behind: 'person' }, look_at: 'person.head' },
    setSpec: { interior: false },
  });
  assert.ok(camera.position.z > 0);
  assert.ok(Math.abs(performer.headWorld.clone().project(camera).y) < 0.9);
  assert.ok(Math.abs(performer.chestWorld.clone().project(camera).y) < 1);
  assert.ok(new THREE.Vector3(0, 0.48, 0).project(camera).y < -1);
});
