import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';

const WARM_LAMP_MODES = new Set([
  'lamp_on',
  'candlelight',
  'fluorescent_on',
  'overhead_on',
  'streetlight',
  'streetlight_night',
  'night_dash',
]);

function isNightTime(timeVal) {
  const t = String(timeVal || 'night').toLowerCase().trim();
  return ['night', 'evening', 'dusk', 'dawn', 'midnight'].includes(t);
}

function disableCeilingShadowCast(setGroup) {
  if (!setGroup) return;
  setGroup.traverse((obj) => {
    const n = (obj.name || '').toLowerCase();
    if (n.includes('wall_ceiling') || n.includes('wall_roof') || n === 'ceiling') {
      obj.traverse((child) => {
        if (child.isMesh) {
          child.castShadow = false;
        }
      });
    }
  });
}

/**
 * Configure scene lighting with a night luminance floor (>= 70% of day) while preserving
 * night readability via dark sky/window backgrounds and a cooler key light.
 */
export function setupSceneLighting(scene, setCfg, lamps, setSpec, backgroundMode, { setGroup = null, cameraPos = null } = {}) {
  const night = isNightTime(setCfg?.time);
  const time = String(setCfg?.time || '').toLowerCase().trim();
  const twilight = {
    dawn: { background: '#c9a6aa', ambient: '#b1c2f2', key: '#ffd09d', position: [7, 2.4, -6] },
    dusk: { background: '#524569', ambient: '#9298cc', key: '#ffc291', position: [-7, 2.1, -6] },
    evening: { background: '#30405e', ambient: '#7fa6e4', key: '#accbff' },
  }[time];
  const lampsOn = WARM_LAMP_MODES.has(setCfg?.lights);
  const isTransparent = backgroundMode === 'transparent';

  for (const lamp of lamps || []) {
    if (lamp.bulb) lamp.bulb.visible = lampsOn;
  }

  const dayCfg = setSpec?.lights?.day || null;
  const nightCfg = setSpec?.lights?.night || null;

  if (!night) {
    const cfg = dayCfg;
    if (!isTransparent) {
      scene.background = new THREE.Color(cfg?.background || '#ebe7dd');
    }
    const amb = cfg?.ambient || { color: '#fff8ec', intensity: 0.85 };
    scene.add(new THREE.HemisphereLight(amb.color, '#726b62', amb.intensity));

    const keySpec = cfg?.key || { color: '#fff5e4', intensity: 1.35, position: [-4.5, 8.5, -9.0] };
    const key = new THREE.DirectionalLight(keySpec.color, keySpec.intensity);
    key.position.set(keySpec.position[0], keySpec.position[1], keySpec.position[2]);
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

    if (cfg?.fill) {
      const fill = new THREE.DirectionalLight(cfg.fill.color, cfg.fill.intensity);
      fill.position.set(cfg.fill.position[0], cfg.fill.position[1], cfg.fill.position[2]);
      scene.add(fill);
    } else {
      const fill = new THREE.DirectionalLight('#dde8f6', 0.35);
      fill.position.set(3.5, 4.0, 5.5);
      scene.add(fill);
    }
    return;
  }

  // Night / evening lighting: keep sky dark and key cool, but floor cast illumination.
  disableCeilingShadowCast(setGroup);

  const bgHex = twilight?.background || nightCfg?.background || '#1d2b44';
  if (!isTransparent) {
    scene.background = new THREE.Color(bgHex);
    if (!setSpec?.interior) {
      scene.fog = new THREE.Fog(bgHex, 20, 44);
    }
  }

  const dayAmbInt = dayCfg?.ambient?.intensity ?? 0.85;
  const dayKeyInt = dayCfg?.key?.intensity ?? 1.35;
  const dayFillInt = dayCfg?.fill?.intensity ?? 0.45;

  const hasInteriorLamps = Boolean(
    setSpec?.interior && Array.isArray(nightCfg?.lamps) && nightCfg.lamps.length > 0 && lampsOn
  );
  const nightAmbInt = Math.max(
    nightCfg?.ambient?.intensity ?? 0.40,
    dayAmbInt * (hasInteriorLamps ? 0.44 : 0.62),
    hasInteriorLamps ? 0.38 : 0.56
  );
  scene.add(new THREE.HemisphereLight(twilight?.ambient || '#7fa6e4', '#46546b', nightAmbInt));

  const keyPos = twilight?.position || nightCfg?.key?.position || [-4.5, 8.5, -9.0];
  const nightKeyInt = Math.max(
    nightCfg?.key?.intensity ?? 1.05,
    dayKeyInt * (hasInteriorLamps ? 0.60 : 0.78),
    hasInteriorLamps ? 0.86 : 1.10
  );
  const key = new THREE.DirectionalLight(twilight?.key || '#accbff', nightKeyInt);
  key.position.set(keyPos[0], keyPos[1], keyPos[2]);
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

  // Cool non-shadowed moonlight fill from camera-upper side so faces/bodies stay legible indoors and out.
  const fillPos = cameraPos
    ? new THREE.Vector3(cameraPos.x + 1.5, Math.max(2.6, cameraPos.y + 1.8), cameraPos.z + 2.0)
    : new THREE.Vector3(3.0, 5.0, 6.0);
  const nightFillInt = Math.max(dayFillInt * (hasInteriorLamps ? 0.46 : 0.68), hasInteriorLamps ? 0.28 : 0.44);
  const coolFill = new THREE.DirectionalLight('#b0cefa', nightFillInt);
  coolFill.position.copy(fillPos);
  coolFill.userData._nightFillRole = 'coolFill';
  scene.add(coolFill);

  // Add subtle cool bounce from opposite side to prevent harsh dark side silhouettes.
  const backBounce = new THREE.DirectionalLight('#8daee4', hasInteriorLamps ? 0.12 : 0.22);
  backBounce.position.set(-fillPos.x, 3.5, -fillPos.z);
  backBounce.userData._nightFillRole = 'backBounce';
  scene.add(backBounce);

  if (Array.isArray(nightCfg?.lamps) && lampsOn) {
    for (const lp of nightCfg.lamps) {
      const pt = new THREE.PointLight(lp.color || '#ffd28e', (lp.intensity || 0.9) * 0.55, 8, 1.5);
      pt.position.set(lp.position[0], lp.position[1], lp.position[2]);
      scene.add(pt);
    }
  }
}
