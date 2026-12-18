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
    this._lastBaseURL = null;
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
    this.generation = 0;
    this._inFlight = new Set();
    this._pendingUnload = Promise.resolve();
    this._reloadPromise = null;
  }

  _track(promise) {
    this._inFlight.add(promise);
    return promise.finally(() => {
      this._inFlight.delete(promise);
    });
  }

  _disposeSceneResources(scene) {
    if (!scene) return;
    scene.traverse((obj) => {
      if (obj.geometry) {
        obj.geometry.dispose();
      }
      const mats = Array.isArray(obj.material) ? obj.material : (obj.material ? [obj.material] : []);
      for (const m of mats) {
        if (m && m.map) m.map.dispose();
        if (m && m.dispose) m.dispose();
      }
    });
  }

  async ensureLoaded(generation = this.generation) {
    await this._pendingUnload;
    if (generation !== this.generation) return { cancelled: true };
    if (this.gltfLoader && this.sets.length) return;
    if (!this._lastBaseURL) {
      throw new Error('Catalog not loaded; call loadCatalog(baseURL) first');
    }
    return this._reloadPromise || this._startLoad(this._lastBaseURL, generation);
  }

  load(baseURL) {
    const normalizedBase = baseURL.endsWith('/') ? baseURL : `${baseURL}/`;
    this._lastBaseURL = normalizedBase;
    this.unload();
    return this._startLoad(normalizedBase, this.generation);
  }

  _startLoad(baseURL, generation) {
    const request = this._pendingUnload.then(() => this._load(baseURL, generation)).finally(() => {
      if (this._reloadPromise === request) this._reloadPromise = null;
    });
    this._reloadPromise = request;
    return request;
  }

  _load(normalizedBase, gen) {
    const cancelledResult = () => ({
      cancelled: true,
      version: this.version || 'v1',
      counts: { sets: 0, props: 0, poses: 0, bodies: 0 },
    });

    const loadTask = (async () => {
      if (gen !== this.generation) return cancelledResult();
      let index;
      try {
        index = await fetchJson(joinUrl(normalizedBase, 'index.json'));
      } catch {
        if (gen !== this.generation) return cancelledResult();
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
      if (gen !== this.generation) return cancelledResult();

      const parts = index.parts || {};
      const castRel = parts.cast?.manifest || 'cast/manifest.json';
      const setsRel = parts.sets?.manifest || 'sets/manifest.json';
      const propsRel = parts.props?.manifest || 'props/manifest.json';
      const posesRel = parts.poses?.manifest || 'poses/manifest.json';

      const partDirs = {
        cast: dirOf(castRel),
        sets: dirOf(setsRel),
        props: dirOf(propsRel),
        poses: dirOf(posesRel),
      };

      let castManifest, setsManifest, propsManifest, posesManifest;
      try {
        [castManifest, setsManifest, propsManifest, posesManifest] = await Promise.all([
          fetchJson(joinUrl(normalizedBase, castRel)),
          fetchJson(joinUrl(normalizedBase, setsRel)),
          fetchJson(joinUrl(normalizedBase, propsRel)),
          fetchJson(joinUrl(normalizedBase, posesRel)),
        ]);
      } catch (err) {
        if (gen !== this.generation) return cancelledResult();
        throw err;
      }
      if (gen !== this.generation) return cancelledResult();

      let poseData = {};
      try {
        poseData = await fetchJson(joinUrl(normalizedBase, `${partDirs.poses}poses.json`));
      } catch {
        if (gen !== this.generation) return cancelledResult();
        poseData = {};
      }
      if (gen !== this.generation) return cancelledResult();

      this.baseURL = normalizedBase;
      this.index = index;
      this.version = index.version || 'v1';
      this.partDirs = partDirs;

      this.sets = setsManifest;
      this.setsById = new Map(setsManifest.map((s) => [s.id, s]));

      this.props = propsManifest;
      this.propsById = new Map(propsManifest.map((p) => [p.id, p]));

      this.poses = posesManifest;
      this.posesById = new Map(posesManifest.map((p) => [p.id, p]));

      this.poseData = poseData;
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
    })();

    return this._track(loadTask);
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
    const gen = this.generation;
    if (this.poseData && this.poseData[poseEntry.id]) {
      return this.poseData[poseEntry.id];
    }
    const task = (async () => {
      try {
        const data = await fetchJson(joinUrl(this.baseURL, `${this.partDirs.poses}${poseEntry.file}`));
        if (gen !== this.generation) return { cancelled: true };
        this.poseData[poseEntry.id] = data;
        return data;
      } catch (err) {
        if (gen !== this.generation) return { cancelled: true };
        throw err;
      }
    })();
    return this._track(task);
  }

  async loadModel(partKind, fileRelPath) {
    const gen = this.generation;
    if (!this.gltfLoader || !this.baseURL) {
      return { cancelled: true };
    }
    const prefix = this.partDirs[partKind] || '';
    const url = joinUrl(this.baseURL, `${prefix}${fileRelPath}`);
    if (!this.gltfCache.has(url)) {
      const loader = this.gltfLoader;
      const task = (async () => {
        let gltf;
        try {
          gltf = await loader.loadAsync(url);
        } catch (err) {
          if (gen !== this.generation) return null;
          throw err;
        }
        if (gen !== this.generation) {
          this._disposeSceneResources(gltf?.scene);
          return null;
        }
        this.gltfCache.set(url, gltf);
        return gltf;
      })();
      const loaded = await this._track(task);
      if (!loaded || gen !== this.generation) {
        return { cancelled: true };
      }
    }
    if (gen !== this.generation) {
      return { cancelled: true };
    }
    const cached = this.gltfCache.get(url);
    if (!cached) {
      return { cancelled: true };
    }
    let hasSkin = false;
    cached.scene.traverse((obj) => {
      if (obj.isSkinnedMesh) {
        hasSkin = true;
      }
    });
    return hasSkin ? cloneSkeletonScene(cached.scene) : cached.scene.clone(true);
  }

  unload() {
    this.generation++;
    this._reloadPromise = null;
    for (const gltf of this.gltfCache.values()) {
      this._disposeSceneResources(gltf.scene);
    }
    this.gltfCache.clear();
    if (this.dracoLoader) {
      this.dracoLoader.dispose();
      this.dracoLoader = null;
    }
    this.gltfLoader = null;
    const pending = Array.from(this._inFlight);
    this._pendingUnload = Promise.allSettled(pending);
    return this._pendingUnload;
  }
}
