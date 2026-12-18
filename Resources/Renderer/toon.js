import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';

let cachedGradientTexture = null;
const washedTextureCache = new Map();

/**
 * Return a shared 4-band toon gradient texture with nearest-neighbor sampling.
 */
export function getToonGradientTexture() {
  if (cachedGradientTexture) {
    return cachedGradientTexture;
  }
  const bands = new Uint8Array([
    105, 105, 105, 255,
    158, 158, 158, 255,
    208, 208, 208, 255,
    248, 248, 248, 255,
  ]);
  const tex = new THREE.DataTexture(bands, 4, 1, THREE.RGBAFormat);
  tex.minFilter = THREE.NearestFilter;
  tex.magFilter = THREE.NearestFilter;
  tex.generateMipmaps = false;
  tex.needsUpdate = true;
  cachedGradientTexture = tex;
  return tex;
}

/**
 * Dispose cached toon textures on catalog unload.
 */
export function resetToonCaches() {
  if (cachedGradientTexture) {
    cachedGradientTexture.dispose();
    cachedGradientTexture = null;
  }
  for (const tex of washedTextureCache.values()) {
    if (tex && typeof tex.dispose === 'function') {
      tex.dispose();
    }
  }
  washedTextureCache.clear();
}

/**
 * Convert a color into a desaturated pencil-wash shade.
 */
export function toPencilWashColor(color, saturation = 0.34, lift = 0.08) {
  const c = color instanceof THREE.Color ? color.clone() : new THREE.Color(color);
  const hsl = { h: 0, s: 0, l: 0 };
  c.getHSL(hsl);
  const newSat = hsl.s * saturation;
  const newLight = Math.min(0.94, hsl.l * (1.0 - lift) + lift * 0.65);
  return new THREE.Color().setHSL(hsl.h, newSat, newLight);
}

/**
 * Deterministically convert an image texture to a muted pencil-wash texture.
 */
function washTexture(texture, saturation = 0.36, lift = 0.1) {
  if (!texture || !texture.image) {
    return texture;
  }
  const key = `${texture.uuid}:${saturation}:${lift}`;
  if (washedTextureCache.has(key)) {
    return washedTextureCache.get(key);
  }

  const img = texture.image;
  const width = img.width || img.naturalWidth || 0;
  const height = img.height || img.naturalHeight || 0;
  if (!width || !height) {
    return texture;
  }

  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  ctx.drawImage(img, 0, 0, width, height);
  const imageData = ctx.getImageData(0, 0, width, height);
  const data = imageData.data;

  // Warm paper tint mixed with desaturated albedo for a graphite storyboard wash.
  for (let i = 0; i < data.length; i += 4) {
    const r = data[i];
    const g = data[i + 1];
    const b = data[i + 2];
    const lum = Math.round(0.299 * r + 0.587 * g + 0.114 * b);
    const nr = Math.round(lum * (1 - saturation) + r * saturation);
    const ng = Math.round(lum * (1 - saturation) + g * saturation);
    const nb = Math.round(lum * (1 - saturation) + b * saturation);
    data[i] = Math.min(255, Math.round(nr * (1 - lift) + 236 * lift));
    data[i + 1] = Math.min(255, Math.round(ng * (1 - lift) + 232 * lift));
    data[i + 2] = Math.min(255, Math.round(nb * (1 - lift) + 224 * lift));
  }
  ctx.putImageData(imageData, 0, 0);

  const outTex = new THREE.CanvasTexture(canvas);
  outTex.colorSpace = THREE.SRGBColorSpace;
  outTex.flipY = texture.flipY;
  outTex.wrapS = texture.wrapS;
  outTex.wrapT = texture.wrapT;
  outTex.minFilter = THREE.LinearFilter;
  outTex.magFilter = THREE.LinearFilter;
  outTex.generateMipmaps = false;
  outTex.needsUpdate = true;

  washedTextureCache.set(key, outTex);
  return outTex;
}

/**
 * Compute averaged vertex normals at coincident positions so inverted-hull
 * outlines extrude cleanly without splitting corners on sharp-edged meshes.
 */
export function attachSmoothOutlineNormalAttribute(geometry) {
  if (geometry.getAttribute('outlineNormal')) {
    return geometry;
  }
  const pos = geometry.getAttribute('position');
  const norm = geometry.getAttribute('normal');
  if (!pos || !norm) {
    return geometry;
  }

  const buckets = new Map();
  const q = 10000;
  for (let i = 0; i < pos.count; i++) {
    const key = `${Math.round(pos.getX(i) * q)},${Math.round(pos.getY(i) * q)},${Math.round(pos.getZ(i) * q)}`;
    let acc = buckets.get(key);
    if (!acc) {
      acc = [0, 0, 0];
      buckets.set(key, acc);
    }
    acc[0] += norm.getX(i);
    acc[1] += norm.getY(i);
    acc[2] += norm.getZ(i);
  }

  const smooth = new Float32Array(pos.count * 3);
  for (let i = 0; i < pos.count; i++) {
    const key = `${Math.round(pos.getX(i) * q)},${Math.round(pos.getY(i) * q)},${Math.round(pos.getZ(i) * q)}`;
    const acc = buckets.get(key);
    const x = acc[0];
    const y = acc[1];
    const z = acc[2];
    const len = Math.hypot(x, y, z) || 1;
    smooth[i * 3] = x / len;
    smooth[i * 3 + 1] = y / len;
    smooth[i * 3 + 2] = z / len;
  }

  geometry.setAttribute('outlineNormal', new THREE.BufferAttribute(smooth, 3));
  return geometry;
}

/**
 * Create a BackSide material that extrudes along smoothed vertex normals.
 */
export function createOutlineMaterial(worldThickness, worldScale = new THREE.Vector3(1, 1, 1), color = 0x24201c) {
  const sx = Math.abs(worldScale.x) > 1e-4 ? worldThickness / Math.abs(worldScale.x) : worldThickness;
  const sy = Math.abs(worldScale.y) > 1e-4 ? worldThickness / Math.abs(worldScale.y) : worldThickness;
  const sz = Math.abs(worldScale.z) > 1e-4 ? worldThickness / Math.abs(worldScale.z) : worldThickness;

  const mat = new THREE.MeshBasicMaterial({
    color,
    side: THREE.BackSide,
  });
  mat.customProgramCacheKey = () => 'inverted-hull-outline-v1';
  mat.onBeforeCompile = (shader) => {
    shader.uniforms.uOutlineScale = { value: new THREE.Vector3(sx, sy, sz) };
    shader.vertexShader = shader.vertexShader
      .replace(
        '#include <common>',
        '#include <common>\nattribute vec3 outlineNormal;\nuniform vec3 uOutlineScale;'
      )
      .replace(
        '#include <begin_vertex>',
        '#include <begin_vertex>\ntransformed += outlineNormal * uOutlineScale;'
      );
  };
  return mat;
}

/**
 * Convert a single standard/basic material into a pencil-palette MeshToonMaterial.
 */
export function convertMaterialToPencilToon(
  srcMat,
  { saturation = 0.36, lift = 0.1, emissiveHex = null, emissiveIntensity = 0 } = {}
) {
  const matName = srcMat && srcMat.name ? srcMat.name.toLowerCase() : '';
  const isDetailDark =
    matName.includes('eyes') ||
    matName.includes('brows') ||
    matName.includes('glasses') ||
    matName.includes('age_line');
  const effSat = isDetailDark ? Math.max(saturation, 0.85) : saturation;
  const effLift = isDetailDark ? Math.min(lift, 0.02) : lift;

  const gradientMap = getToonGradientTexture();
  const baseColor = srcMat && srcMat.color
    ? toPencilWashColor(srcMat.color, effSat, effLift)
    : new THREE.Color(0xdcd8ce);
  const map = srcMat && srcMat.map ? washTexture(srcMat.map, effSat, effLift) : null;

  const toon = new THREE.MeshToonMaterial({
    name: srcMat && srcMat.name ? srcMat.name : '',
    color: map ? new THREE.Color(0xffffff) : baseColor,
    map,
    gradientMap,
    side: srcMat && srcMat.side !== undefined ? srcMat.side : THREE.FrontSide,
    transparent: Boolean(srcMat && srcMat.transparent),
    opacity: srcMat && srcMat.opacity !== undefined ? srcMat.opacity : 1,
  });
  if (emissiveHex !== null) {
    toon.emissive = new THREE.Color(emissiveHex);
    toon.emissiveIntensity = emissiveIntensity;
  }
  return toon;
}

/**
 * Replace all mesh materials under `root` with MeshToonMaterial and add
 * inverted-hull outline meshes.  Must be called after `root` has its final scale.
 */
export function applyPencilToonAndOutlines(root, options = {}) {
  const {
    outlineThickness = 0.011,
    outlineColor = 0x24201c,
    saturation = 0.36,
    lift = 0.1,
    emissiveHex = null,
    emissiveIntensity = 0,
  } = options;

  root.updateWorldMatrix(true, true);

  const meshes = [];
  root.traverse((obj) => {
    if (obj.isMesh && !obj.userData.isOutline) {
      meshes.push(obj);
    }
  });

  const worldScale = new THREE.Vector3();
  const toAttach = [];
  for (const mesh of meshes) {
    if (!mesh.visible) {
      continue;
    }
    const origMatName = Array.isArray(mesh.material)
      ? (mesh.material[0]?.name || '').toLowerCase()
      : (mesh.material?.name || '').toLowerCase();

    if (Array.isArray(mesh.material)) {
      mesh.material = mesh.material.map((m) =>
        convertMaterialToPencilToon(m, { saturation, lift, emissiveHex, emissiveIntensity })
      );
    } else {
      mesh.material = convertMaterialToPencilToon(mesh.material, {
        saturation,
        lift,
        emissiveHex,
        emissiveIntensity,
      });
    }

    if (
      origMatName.includes('eyes') ||
      origMatName.includes('brows') ||
      origMatName.includes('age_line') ||
      origMatName.includes('top_detail') ||
      origMatName.includes('glass') ||
      origMatName.includes('ceiling') ||
      (mesh.name || '').toLowerCase().includes('glass') ||
      (mesh.name || '').toLowerCase().includes('ceiling') ||
      mesh.material?.transparent
    ) {
      continue;
    }

    let meshThickness = outlineThickness;
    if (origMatName.includes('glasses')) {
      meshThickness = outlineThickness * 0.4;
    } else if (origMatName.includes('hair') || origMatName.includes('beard')) {
      meshThickness = outlineThickness * 0.45;
    } else if (origMatName.includes('button') || origMatName.includes('detail') || origMatName.includes('badge')) {
      meshThickness = outlineThickness * 0.35;
    }

    attachSmoothOutlineNormalAttribute(mesh.geometry);
    mesh.getWorldScale(worldScale);
    const outlineMat = createOutlineMaterial(meshThickness, worldScale, outlineColor);

    let outlineMesh;
    if (mesh.isSkinnedMesh) {
      outlineMesh = new THREE.SkinnedMesh(mesh.geometry, outlineMat);
      outlineMesh.bind(mesh.skeleton, mesh.bindMatrix);
      outlineMesh.frustumCulled = false;
    } else {
      outlineMesh = new THREE.Mesh(mesh.geometry, outlineMat);
    }
    outlineMesh.name = `${mesh.name || 'mesh'}_outline`;
    outlineMesh.userData.isOutline = true;
    outlineMesh.castShadow = false;
    outlineMesh.receiveShadow = false;
    outlineMesh.position.copy(mesh.position);
    outlineMesh.quaternion.copy(mesh.quaternion);
    outlineMesh.scale.copy(mesh.scale);
    toAttach.push({ parent: mesh.parent || mesh, outlineMesh, isChildOfMesh: !mesh.parent });
  }

  for (const item of toAttach) {
    if (item.isChildOfMesh) {
      item.outlineMesh.position.set(0, 0, 0);
      item.outlineMesh.quaternion.identity();
      item.outlineMesh.scale.set(1, 1, 1);
    }
    item.parent.add(item.outlineMesh);
  }
}
