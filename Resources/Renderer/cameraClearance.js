import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';

import { gridPos } from './cameraResolver.js';

const probe = new THREE.Vector3();

export function cameraObstacles(setGroup, propGroups) {
  const obstacles = [];
  for (const root of [setGroup, ...propGroups]) {
    if (!root) continue;
    root.updateWorldMatrix(true, true);
    let ancestor = root;
    while (ancestor?.visible) ancestor = ancestor.parent;
    if (ancestor) continue;
    root.traverseVisible((mesh) => {
      if (!mesh.isMesh || mesh.userData?.isOutline || !mesh.geometry) return;
      if (!mesh.geometry.boundingBox) mesh.geometry.computeBoundingBox();
      const box = mesh.geometry.boundingBox;
      if (box.isEmpty() || mesh.matrixWorld.determinant() === 0) return;
      const inverse = mesh.matrixWorld.clone().invert();
      const e = inverse.elements;
      const scale = new THREE.Vector3(Math.hypot(e[0], e[4], e[8]),
        Math.hypot(e[1], e[5], e[9]), Math.hypot(e[2], e[6], e[10]));
      obstacles.push({ box, inverse, scale, matrixWorld: mesh.matrixWorld.clone() });
    });
  }
  return obstacles;
}

export function isCameraClear(position, camera, obstacles) {
  // Enclose the eye and all four near-plane corners, including at wide lenses.
  const vertical = camera.near * Math.tan(camera.fov * Math.PI / 360) / camera.zoom;
  const radius = Math.hypot(camera.near, vertical, vertical * camera.aspect);
  return obstacles.every(({ box, inverse, scale }) => {
    probe.copy(position).applyMatrix4(inverse);
    return ['x', 'y', 'z'].some((axis) => {
      const point = gridPos(probe[axis]);
      const padding = radius * scale[axis];
      return point < gridPos(box.min[axis] - padding) || point > gridPos(box.max[axis] + padding);
    });
  });
}

export function clearCameraPosition(position, target, camera, obstacles, accepts = () => true) {
  if (accepts(position) && isCameraClear(position, camera, obstacles)) return position;
  const direction = position.clone().sub(target);
  const distance = direction.length();
  if (gridPos(distance) === 0) direction.set(0, 0, 1);
  else direction.divideScalar(distance);
  const minDistance = Math.max(camera.near * 3, 0.16);
  const increment = Math.max(camera.near * 0.5, 0.025);
  const limit = Math.max(distance + 1.5, 2);
  const candidate = new THREE.Vector3();
  const clear = () => {
    candidate.set(gridPos(candidate.x) / 1e4, gridPos(candidate.y) / 1e4, gridPos(candidate.z) / 1e4);
    return accepts(candidate) && isCameraClear(candidate, camera, obstacles);
  };

  for (let step = 1; gridPos(distance - step * increment) >= gridPos(minDistance); step++) {
    candidate.copy(target).addScaledVector(direction, distance - step * increment);
    if (clear()) return candidate.clone();
  }
  for (let step = 1; gridPos(distance + step * increment) <= gridPos(limit); step++) {
    candidate.copy(target).addScaledVector(direction, distance + step * increment);
    if (clear()) return candidate.clone();
  }
  const oppositeStart = Math.max(distance, minDistance);
  for (let step = 0; gridPos(oppositeStart - step * increment) >= gridPos(minDistance); step++) {
    candidate.copy(target).addScaledVector(direction, step * increment - oppositeStart);
    if (clear()) return candidate.clone();
  }
  // A line parallel to a wall can stay inside it in both directions.
  const offset = new THREE.Vector3();
  for (const clearance of [0.1, 0.25, 0.5, 1, 2]) {
    for (const axis of ['y', 'x', 'z']) {
      for (const sign of [1, -1]) {
        offset.set(0, 0, 0);
        offset[axis] = sign * clearance;
        candidate.copy(position).add(offset);
        if (clear()) return candidate.clone();
      }
    }
  }
  // Oversized geometry can cover the entire local search. Find a point past
  // the combined bounds on the view line before giving up a constrained search.
  const bounds = new THREE.Box3();
  for (const { box, matrixWorld } of obstacles) bounds.union(box.clone().applyMatrix4(matrixWorld));
  if (!bounds.isEmpty()) {
    const extent = bounds.getSize(new THREE.Vector3()).length();
    const safeDistance = extent + bounds.getCenter(new THREE.Vector3()).distanceTo(target) + camera.near;
    for (const sign of [1, -1]) {
      candidate.copy(target).addScaledVector(direction, sign * safeDistance);
      if (clear()) return candidate.clone();
    }
  }
  return null;
}
