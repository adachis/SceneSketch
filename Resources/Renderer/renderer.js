const SHOT_FOV_DEG = {
  'extreme wide': 68,
  'extreme wide shot': 68,
  wide: 54,
  'wide shot': 54,
  medium: 42,
  'medium shot': 42,
  'medium close-up': 34,
  'close-up': 28,
  'extreme close-up': 22,
  'over the shoulder': 38,
  pov: 50,
};

let catalogState = null;
let sharedCanvas = null;
let sharedCtx = null;
let lastRenderBoxes = [];
let lastRenderSize = { width: 0, height: 0 };

function normalizeBaseURL(baseURL) {
  const raw = String(baseURL || '').trim();
  if (!raw) {
    throw new Error('Catalog baseURL is required');
  }
  return raw.endsWith('/') ? raw : `${raw}/`;
}

async function fetchJSON(url) {
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} fetching ${url}`);
  }
  return response.json();
}

function toIndexMap(entries) {
  const map = new Map();
  if (Array.isArray(entries)) {
    for (const entry of entries) {
      if (entry && entry.id) {
        map.set(entry.id, entry);
      }
    }
  }
  return map;
}

function hashSeed(text) {
  let h = 2166136261;
  for (let i = 0; i < text.length; i += 1) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (h >>> 0) / 4294967296;
}

function deriveMemberPosition(member, index, total, width, height) {
  const at = member?.at;
  let nx = (index + 1) / (total + 1);
  let ny = 0.54;

  if (at && Array.isArray(at.position) && at.position.length >= 3) {
    const x = Number(at.position[0]) || 0;
    const z = Number(at.position[2]) || 0;
    nx = Math.max(0.15, Math.min(0.85, 0.5 + x / 8));
    ny = Math.max(0.28, Math.min(0.78, 0.55 + z / 8));
  } else if (at && typeof at.spot === 'string') {
    const h1 = hashSeed(at.spot);
    const h2 = hashSeed(`${at.spot}:${at.side || ''}`);
    nx = 0.22 + h1 * 0.56;
    ny = 0.36 + h2 * 0.34;
    if (Array.isArray(at.offset) && at.offset.length >= 3) {
      nx = Math.max(0.15, Math.min(0.85, nx + (Number(at.offset[0]) || 0) * 0.08));
      ny = Math.max(0.28, Math.min(0.78, ny + (Number(at.offset[2]) || 0) * 0.08));
    }
    if (total > 1) {
      nx = Math.max(0.15, Math.min(0.85, nx + (index - (total - 1) / 2) * 0.14));
    }
  }

  return {
    cx: Math.round(nx * width),
    cy: Math.round(ny * height),
  };
}

function computeResolvedCamera(scene) {
  const cam = scene?.camera || {};
  const shotKey = String(cam.shot || 'wide').toLowerCase();
  const lensMm = Number(cam.lens_mm) > 0 ? Number(cam.lens_mm) : 35;
  const fovDeg = SHOT_FOV_DEG[shotKey] ?? 45;

  if (cam.from && Array.isArray(cam.from.position) && cam.from.position.length >= 3) {
    const position = cam.from.position.slice(0, 3).map((v) => Number(v) || 0);
    const target = Array.isArray(cam.look_at) && cam.look_at.length >= 3
      ? cam.look_at.slice(0, 3).map((v) => Number(v) || 0)
      : [0, 1.3, 0];
    return { position, target, lens_mm: lensMm, fovDeg };
  }

  const dist = Number(cam.from?.distance) > 0 ? Number(cam.from.distance) : 2.6;
  const heightLabel = String(cam.from?.height || 'eye').toLowerCase();
  const y = heightLabel === 'low' ? 0.8 : heightLabel === 'high' ? 2.1 : 1.45;
  return {
    position: [0, y, dist],
    target: [0, 1.25, 0],
    lens_mm: lensMm,
    fovDeg,
  };
}

function ensureCanvas(width, height) {
  if (!sharedCanvas) {
    sharedCanvas = document.createElement('canvas');
    sharedCtx = sharedCanvas.getContext('2d');
  }
  if (sharedCanvas.width !== width || sharedCanvas.height !== height) {
    sharedCanvas.width = width;
    sharedCanvas.height = height;
  }
  return { canvas: sharedCanvas, ctx: sharedCtx };
}

function checkCatalogSubstitutions(scene, substitutions, warnings) {
  if (!catalogState) {
    return;
  }
  const setId = scene?.set?.id;
  if (setId && !catalogState.sets.has(setId)) {
    const fallback = catalogState.sets.keys().next().value || 'set.bedroom_small';
    substitutions.push({ requested: setId, used: fallback, reason: 'unknown set id' });
  }
  if (Array.isArray(scene?.cast)) {
    for (const member of scene.cast) {
      if (member?.pose && !catalogState.poses.has(member.pose)) {
        const fallback = catalogState.poses.keys().next().value || 'pose.stand_neutral';
        substitutions.push({ requested: member.pose, used: fallback, reason: 'unknown pose id' });
      }
      if (member?.hold && typeof member.hold === 'object') {
        for (const propId of Object.values(member.hold)) {
          if (typeof propId === 'string' && !catalogState.props.has(propId)) {
            const fallback = catalogState.props.keys().next().value || 'prop.book_single';
            substitutions.push({ requested: propId, used: fallback, reason: 'unknown held prop id' });
          }
        }
      }
    }
  }
  if (Array.isArray(scene?.props)) {
    for (const prop of scene.props) {
      if (prop?.id && !catalogState.props.has(prop.id)) {
        const fallback = catalogState.props.keys().next().value || 'prop.book_single';
        substitutions.push({ requested: prop.id, used: fallback, reason: 'unknown prop id' });
      }
    }
  }
  if (!setId) {
    warnings.push('Missing set.id in scene');
  }
}

export const SceneSketchRenderer = {
  async loadCatalog(baseURL) {
    const normalized = normalizeBaseURL(baseURL);
    const index = await fetchJSON(new URL('index.json', normalized).href);
    const [castList, setsList, propsList, posesList] = await Promise.all([
      fetchJSON(new URL('cast/manifest.json', normalized).href),
      fetchJSON(new URL('sets/manifest.json', normalized).href),
      fetchJSON(new URL('props/manifest.json', normalized).href),
      fetchJSON(new URL('poses/manifest.json', normalized).href),
    ]);

    const bodiesCount = Array.isArray(castList)
      ? castList.filter((item) => item && item.kind === 'body').length
      : 0;

    catalogState = {
      baseURL: normalized,
      version: index.version || 'v1',
      sets: toIndexMap(setsList),
      props: toIndexMap(propsList),
      poses: toIndexMap(posesList),
      bodiesCount,
    };

    return {
      version: catalogState.version,
      counts: {
        sets: catalogState.sets.size,
        props: catalogState.props.size,
        poses: catalogState.poses.size,
        bodies: bodiesCount,
      },
    };
  },

  async render(scene, options = {}) {
    const t0 = performance.now();
    const width = Math.max(64, Math.round(Number(options.width) || 1024));
    const height = Math.max(64, Math.round(Number(options.height) || 576));
    const background = options.background === 'transparent' ? 'transparent' : 'paper';
    const wantDiagnostics = options.diagnostics !== false;

    const { canvas, ctx } = ensureCanvas(width, height);
    lastRenderBoxes = [];
    lastRenderSize = { width, height };

    const warnings = [];
    const substitutions = [];
    if (!scene || typeof scene !== 'object') {
      warnings.push('Scene payload is not an object');
    } else {
      checkCatalogSubstitutions(scene, substitutions, warnings);
    }

    ctx.clearRect(0, 0, width, height);
    if (background === 'paper') {
      ctx.fillStyle = '#faf6ee';
      ctx.fillRect(0, 0, width, height);
    }

    // Subtle storyboard frame guide
    ctx.strokeStyle = '#c8c0b0';
    ctx.lineWidth = 2;
    ctx.strokeRect(16, 16, width - 32, height - 32);

    // Horizon line
    ctx.strokeStyle = '#e0d8c8';
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(24, Math.round(height * 0.62));
    ctx.lineTo(width - 24, Math.round(height * 0.62));
    ctx.stroke();

    const setId = String(scene?.set?.id || 'set.unknown');
    const setMeta = [setId, scene?.set?.time, scene?.set?.lights].filter(Boolean).join(' · ');
    const shotSize = String(scene?.camera?.shot || 'wide');
    const lensText = scene?.camera?.lens_mm ? `${scene.camera.lens_mm} mm` : '';
    const cameraLabel = lensText ? `${shotSize} (${lensText})` : shotSize;

    // Header: set id (left) and camera shot size (right)
    ctx.fillStyle = '#2d2a26';
    ctx.font = '600 18px -apple-system, BlinkMacSystemFont, sans-serif';
    ctx.textBaseline = 'top';
    ctx.textAlign = 'left';
    ctx.fillText(setMeta, 32, 28);

    ctx.textAlign = 'right';
    ctx.fillText(`Shot: ${cameraLabel}`, width - 32, 28);

    // Draw props as small labeled markers
    const props = Array.isArray(scene?.props) ? scene.props : [];
    for (let i = 0; i < props.length; i += 1) {
      const prop = props[i];
      const propId = String(prop?.id || `prop_${i}`);
      const pos = deriveMemberPosition(prop, i, Math.max(1, props.length), width, height);
      const pw = 110;
      const ph = 34;
      const px0 = Math.max(24, Math.min(width - pw - 24, pos.cx - pw / 2));
      const py0 = Math.max(70, Math.min(height - ph - 24, pos.cy + 90));
      ctx.fillStyle = '#eef2ea';
      ctx.fillRect(px0, py0, pw, ph);
      ctx.strokeStyle = '#6c7c66';
      ctx.lineWidth = 1.5;
      ctx.strokeRect(px0, py0, pw, ph);
      ctx.fillStyle = '#334030';
      ctx.font = '12px -apple-system, BlinkMacSystemFont, sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(propId, px0 + pw / 2, py0 + ph / 2, pw - 10);
      lastRenderBoxes.push({ kind: 'prop', id: propId, box: [px0, py0, px0 + pw, py0 + ph] });
    }

    // Draw each cast member as a labeled box
    const cast = Array.isArray(scene?.cast) ? scene.cast : [];
    const castDiagnostics = [];
    for (let i = 0; i < cast.length; i += 1) {
      const member = cast[i];
      const id = String(member?.id || `cast_${i}`);
      const pos = deriveMemberPosition(member, i, Math.max(1, cast.length), width, height);
      const boxW = 160;
      const boxH = 190;
      const x0 = Math.max(28, Math.min(width - boxW - 28, Math.round(pos.cx - boxW / 2)));
      const y0 = Math.max(72, Math.min(height - boxH - 28, Math.round(pos.cy - boxH / 2)));
      const x1 = x0 + boxW;
      const y1 = y0 + boxH;

      ctx.fillStyle = 'rgba(225, 232, 240, 0.85)';
      ctx.fillRect(x0, y0, boxW, boxH);
      ctx.strokeStyle = '#3b5066';
      ctx.lineWidth = 2;
      ctx.strokeRect(x0, y0, boxW, boxH);

      ctx.fillStyle = '#1f2b38';
      ctx.font = '700 16px -apple-system, BlinkMacSystemFont, sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'top';
      ctx.fillText(id, x0 + boxW / 2, y0 + 14, boxW - 16);

      ctx.font = '12px -apple-system, BlinkMacSystemFont, sans-serif';
      ctx.fillStyle = '#405266';
      const poseText = member?.pose ? String(member.pose) : 'pose.stand_neutral';
      ctx.fillText(poseText, x0 + boxW / 2, y0 + 44, boxW - 16);

      const spotText = member?.at?.spot
        ? `@ ${member.at.spot}`
        : Array.isArray(member?.at?.position)
          ? `@ [${member.at.position.slice(0, 3).join(', ')}]`
          : '';
      if (spotText) {
        ctx.fillText(spotText, x0 + boxW / 2, y0 + 68, boxW - 16);
      }

      if (member?.look?.age != null || member?.look?.sex) {
        const lookSummary = [member.look.sex, member.look.age != null ? `age ${member.look.age}` : null]
          .filter(Boolean)
          .join(', ');
        ctx.fillText(lookSummary, x0 + boxW / 2, y0 + 92, boxW - 16);
      }

      lastRenderBoxes.push({ kind: 'cast', id, box: [x0, y0, x1, y1] });
      castDiagnostics.push({
        id,
        inFrustum: true,
        occluded: false,
        screenBox: [x0, y0, x1, y1],
        facingCamera: 1.0,
      });
    }

    const dataURL = canvas.toDataURL('image/png');
    const prefix = 'data:image/png;base64,';
    const png = dataURL.startsWith(prefix) ? dataURL.slice(prefix.length) : dataURL;
    const ms = Math.max(0, performance.now() - t0);

    const cam = computeResolvedCamera(scene);
    const result = { png, ms };
    if (wantDiagnostics) {
      result.diagnostics = {
        substitutions,
        cast: castDiagnostics,
        hiddenWalls: [],
        camera: {
          position: cam.position,
          target: cam.target,
          fovDeg: cam.fovDeg,
        },
        warnings,
      };
    }
    return result;
  },

  resolveCamera(scene) {
    const cam = computeResolvedCamera(scene);
    return {
      position: cam.position,
      target: cam.target,
      lens_mm: cam.lens_mm,
    };
  },

  pick(x, y) {
    const px = Number(x);
    const py = Number(y);
    if (Number.isNaN(px) || Number.isNaN(py) || px < 0 || py < 0 || px >= lastRenderSize.width || py >= lastRenderSize.height) {
      return { kind: 'none', id: null };
    }
    for (let i = lastRenderBoxes.length - 1; i >= 0; i -= 1) {
      const item = lastRenderBoxes[i];
      const [x0, y0, x1, y1] = item.box;
      if (px >= x0 && px <= x1 && py >= y0 && py <= y1) {
        return { kind: item.kind, id: item.id };
      }
    }
    return { kind: 'set', id: null };
  },

  unload() {
    catalogState = null;
    lastRenderBoxes = [];
    lastRenderSize = { width: 0, height: 0 };
    if (sharedCanvas) {
      sharedCanvas.width = 0;
      sharedCanvas.height = 0;
    }
    sharedCanvas = null;
    sharedCtx = null;
  },
};
