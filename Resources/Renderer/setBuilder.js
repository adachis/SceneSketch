import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';
import { applyPencilToonAndOutlines } from './toon.js';

/**
 * Load and prepare a catalog v1 GLB set with wall groups and lamp metadata.
 */
export async function buildSet(setSpec, loadModel) {
  const setGroup = await loadModel('sets', setSpec.file);
  if (!setGroup || setGroup.cancelled) {
    return { cancelled: true };
  }
  setGroup.name = setSpec.id;
  setGroup.userData.pickInfo = { kind: 'set', id: setSpec.id };

  setGroup.traverse((obj) => {
    if (obj.isMesh) {
      const isGlass = (obj.name || '').toLowerCase().includes('glass') || Boolean(obj.material?.transparent);
      obj.castShadow = !isGlass;
      obj.receiveShadow = !isGlass;
    }
  });
  applyPencilToonAndOutlines(setGroup, { outlineThickness: 0.006, saturation: 0.44, lift: 0.08 });

  const walls = new Map();
  for (const w of setSpec.walls || []) {
    const node = setGroup.getObjectByName(w.node || w.id);
    if (node) {
      node.userData.isWall = true;
      node.userData.wallId = w.id;
      node.userData.wallNormal = w.normal;
      node.userData.wallCenter = w.center;
      walls.set(w.id, node);
    }
  }

  const lamps = [];
  for (const l of setSpec.lights?.night?.lamps || []) {
    lamps.push({
      model: null,
      bulb: null,
      worldPos: new THREE.Vector3(l.position[0], l.position[1], l.position[2]),
      color: l.color,
      intensity: l.intensity,
    });
  }

  return { setGroup, walls, lamps };
}
