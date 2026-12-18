import './detmath.js';
import { GLTFLoader } from './vendor/three/addons/loaders/GLTFLoader.js';
import { DRACOLoader } from './vendor/three/addons/loaders/DRACOLoader.js';
import { clone as cloneSkeletonScene } from './vendor/three/addons/utils/SkeletonUtils.js';

function joinUrl(baseURL, relPath) {
  const base = baseURL.endsWith('/') ? baseURL : `${baseURL}/`;
  return new URL(relPath, base).href;
}

function dirOf(relPath) {
  const idx = relPath.lastIndexOf('/');
  return idx >= 0 ? relPath.slice(0, idx + 1) : '';
}

async function fetchJson(url) {
  const res = await fetch(url);
  if (!res.ok) {
    throw new Error(`Failed to fetch ${url}: ${res.status}`);
  }
  return res.json();
}

/**
 * Tokenize an identifier or tag list for nearest-tag matching.
 */
export function tokenize(str) {
  return String(str || '')
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter((t) => t && t !== 'pose' && t !== 'prop' && t !== 'set' && t !== 'outfit' && t !== 'cast');
}

/**
 * Match an unknown ID to the nearest catalog entry by tag and ID token overlap.
 */
export function matchByTags(entries, requestedId, { filter = null } = {}) {
  const pool = filter ? entries.filter(filter) : entries;
  const searchPool = pool.length ? pool : entries;
  if (!searchPool.length) {
    return null;
  }

  const tokens = tokenize(requestedId);
  let best = null;
  let bestScore = -1;

  const sorted = [...searchPool].sort((a, b) => String(a.id).localeCompare(String(b.id)));
  for (const entry of sorted) {
    const tagTokens = new Set();
    for (const tag of entry.tags || []) {
      for (const tok of tokenize(tag)) {
        tagTokens.add(tok);
      }
    }
    for (const tok of tokenize(entry.id)) {
      tagTokens.add(tok);
    }

    let score = 0;
    for (const tok of tokens) {
      if (tagTokens.has(tok)) {
        score += 2;
      } else {
        for (const tt of tagTokens) {
          if (tt.includes(tok) || tok.includes(tt)) {
            score += 0.5;
            break;
          }
        }
      }
    }
    if (score > bestScore) {
      bestScore = score;
      best = entry;
    }
  }
  return best;
}

/**
 * Look up an entry by exact ID, or fall back to nearest tag match.
 */
export function resolveCatalogEntry(byIdMap, list, requestedId, substitutions, kind, { filter = null } = {}) {
  if (requestedId && byIdMap.has(requestedId)) {
    const entry = byIdMap.get(requestedId);
    if (!filter || filter(entry)) {
      return entry;
    }
  }
  const best = matchByTags(list, requestedId, { filter });
  if (!best) {
    throw new Error(`Catalog has no entries for ${kind} "${requestedId}"`);
  }
  if (substitutions) {
    substitutions.push({
      requested: String(requestedId || ''),
      used: best.id,
      reason: `unknown ${kind}; matched by tags`,
    });
  }
  return best;
}

/**
 * Load a catalog v1 folder and manage cached GLBs and pose definitions.
 */
export class CatalogStore {
  constructor() {
    this.baseURL = null;
    this.version = null;
    this.index = null;
    this.partDirs = { cast: 'cast/', sets: 'sets/', props: 'props/', poses: 'poses/' };
    this.sets = [];
    this.setsById = new Map();
    this.props = [];
    this.propsById = new Map();
    this.poses = [];
    this.posesById = new Map();
    this.poseData = {};
    this.castEntries = [];
    this.cast = null;
    this.gltfCache = new Map();
    this.dracoLoader = null;
    this.gltfLoader = null;
  }

  async load(baseURL) {
    this.unload();
    this.baseURL = baseURL.endsWith('/') ? baseURL : `${baseURL}/`;

    let index;
    try {
      index = await fetchJson(joinUrl(this.baseURL, 'index.json'));
    } catch {
      index = {
        version: 'v1',
        parts: {
          cast: { manifest: 'cast/manifest.json' },
          sets: { manifest: 'sets/manifest.json' },
          props: { manifest: 'props/manifest.json' },
          poses: { manifest: 'poses/manifest.json' },
        },
      };
    }
    this.index = index;
    this.version = index.version || 'v1';

    const parts = index.parts || {};
    const castRel = parts.cast?.manifest || 'cast/manifest.json';
    const setsRel = parts.sets?.manifest || 'sets/manifest.json';
    const propsRel = parts.props?.manifest || 'props/manifest.json';
    const posesRel = parts.poses?.manifest || 'poses/manifest.json';

    this.partDirs = {
      cast: dirOf(castRel),
      sets: dirOf(setsRel),
      props: dirOf(propsRel),
      poses: dirOf(posesRel),
    };

    const [castManifest, setsManifest, propsManifest, posesManifest] = await Promise.all([
      fetchJson(joinUrl(this.baseURL, castRel)),
      fetchJson(joinUrl(this.baseURL, setsRel)),
      fetchJson(joinUrl(this.baseURL, propsRel)),
      fetchJson(joinUrl(this.baseURL, posesRel)),
    ]);

    this.sets = setsManifest;
    this.setsById = new Map(setsManifest.map((s) => [s.id, s]));

    this.props = propsManifest;
    this.propsById = new Map(propsManifest.map((p) => [p.id, p]));

    this.poses = posesManifest;
    this.posesById = new Map(posesManifest.map((p) => [p.id, p]));

    try {
      this.poseData = await fetchJson(joinUrl(this.baseURL, `${this.partDirs.poses}poses.json`));
    } catch {
      this.poseData = {};
    }

    this.castEntries = castManifest;
    this.cast = this._indexCast(castManifest);

    this.dracoLoader = new DRACOLoader();
    this.dracoLoader.setDecoderPath(new URL('./vendor/three/addons/libs/draco/gltf/', import.meta.url).href);
    this.gltfLoader = new GLTFLoader();
    this.gltfLoader.setDRACOLoader(this.dracoLoader);

    return {
      version: this.version,
      counts: {
        sets: this.sets.length,
        props: this.props.length,
        poses: this.poses.length,
        bodies: this.cast.bodies.length,
      },
    };
  }

  _indexCast(entries) {
    const bodies = [];
    const bodiesByKey = new Map();
    const outfitsByKey = new Map();
    const outfitStylesMap = new Map();
    const hairByKey = new Map();
    const hairStylesMap = new Map();
    const glassesByKey = new Map();
    const beardsByKey = new Map();
    const linesByKey = new Map();

    for (const e of entries) {
      if (e.kind === 'body') {
        bodies.push(e);
        bodiesByKey.set(`${e.sex}|${e.age}|${e.build}`, e);
      } else if (e.kind === 'outfit') {
        outfitsByKey.set(`${e.style}|${e.sex}|${e.age}|${e.build}`, e);
        if (!outfitStylesMap.has(e.style)) {
          outfitStylesMap.set(e.style, { id: e.style, tags: [...(e.tags || [])] });
        }
      } else if (e.kind === 'hair') {
        const graying = e.graying || 'none';
        hairByKey.set(`${e.style}|${graying}|${e.sex}|${e.age}`, e);
        if (!hairStylesMap.has(e.style)) {
          hairStylesMap.set(e.style, { id: e.style, tags: [...(e.tags || [])] });
        }
      } else if (e.kind === 'glasses') {
        glassesByKey.set(`${e.style}|${e.sex}|${e.age}`, e);
      } else if (e.kind === 'beard') {
        const isGray = Boolean(e.gray);
        beardsByKey.set(`${e.style}|${isGray}|${e.sex}|${e.age}`, e);
      } else if (e.kind === 'lines') {
        linesByKey.set(`${e.sex}|${e.age}|${e.build}`, e);
      }
    }

    return {
      bodies,
      bodiesByKey,
      outfitsByKey,
      outfitStyles: Array.from(outfitStylesMap.values()),
      hairByKey,
      hairStyles: Array.from(hairStylesMap.values()),
      glassesByKey,
      beardsByKey,
      linesByKey,
    };
  }

  async getPoseData(poseEntry) {
    if (this.poseData && this.poseData[poseEntry.id]) {
      return this.poseData[poseEntry.id];
    }
    const data = await fetchJson(joinUrl(this.baseURL, `${this.partDirs.poses}${poseEntry.file}`));
    this.poseData[poseEntry.id] = data;
    return data;
  }

  async loadModel(partKind, fileRelPath) {
    const prefix = this.partDirs[partKind] || '';
    const url = joinUrl(this.baseURL, `${prefix}${fileRelPath}`);
    if (!this.gltfCache.has(url)) {
      const gltf = await this.gltfLoader.loadAsync(url);
      this.gltfCache.set(url, gltf);
    }
    const cached = this.gltfCache.get(url);
    let hasSkin = false;
    cached.scene.traverse((obj) => {
      if (obj.isSkinnedMesh) {
        hasSkin = true;
      }
    });
    return hasSkin ? cloneSkeletonScene(cached.scene) : cached.scene.clone(true);
  }

  unload() {
    for (const gltf of this.gltfCache.values()) {
      gltf.scene.traverse((obj) => {
        if (obj.geometry) {
          obj.geometry.dispose();
        }
        const mats = Array.isArray(obj.material) ? obj.material : (obj.material ? [obj.material] : []);
        for (const m of mats) {
          if (m.map) m.map.dispose();
          if (m.dispose) m.dispose();
        }
      });
    }
    this.gltfCache.clear();
    if (this.dracoLoader) {
      this.dracoLoader.dispose();
      this.dracoLoader = null;
    }
    this.gltfLoader = null;
  }
}
