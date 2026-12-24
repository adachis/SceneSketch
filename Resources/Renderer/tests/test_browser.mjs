import assert from 'assert';
import crypto from 'crypto';
import fs from 'fs';
import http from 'http';
import path from 'path';
import { fileURLToPath } from 'url';
import { createRequire } from 'module';
const require = createRequire(import.meta.url);
const puppeteer = require(process.env.PUPPETEER_CORE_PATH || 'puppeteer-core');

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const RENDERER_DIR = path.resolve(__dirname, '..');
const CATALOG_DIR = process.env.SCENESKETCH_CATALOG_DIR || '/mnt/logira-nas1/fleet/work/scenesketch/catalog/v1';
const TESTS_V1_1_DIR = '/mnt/logira-nas1/fleet/work/scenesketch/v2/renderer-v1.1/tests';
const CHROMIUM_PATH = process.env.CHROMIUM_PATH || '/usr/bin/chromium';

const MIME = {
  '.html': 'text/html',
  '.js': 'application/javascript',
  '.mjs': 'application/javascript',
  '.json': 'application/json',
  '.glb': 'model/gltf-binary',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
};

function sha256(str) {
  return crypto.createHash('sha256').update(str).digest('hex');
}

const server = http.createServer((req, res) => {
  const u = decodeURIComponent(req.url.split('?')[0]);
  if (u === '/favicon.ico') { res.writeHead(204); res.end(); return; }
  let fp;
  if (u.startsWith('/renderer/')) fp = path.join(RENDERER_DIR, u.slice('/renderer/'.length));
  else if (u.startsWith('/catalog/')) fp = path.join(CATALOG_DIR, u.slice('/catalog/'.length));
  else { res.writeHead(404); res.end(); return; }
  if (!fs.existsSync(fp) || fs.statSync(fp).isDirectory()) { res.writeHead(404); res.end(); return; }
  res.writeHead(200, { 'Content-Type': MIME[path.extname(fp)] || 'application/octet-stream' });
  res.end(fs.readFileSync(fp));
});

await new Promise((r) => server.listen(0, '127.0.0.1', r));
const { port } = server.address();
const baseCatalogUrl = `http://127.0.0.1:${port}/catalog/`;

const browser = await puppeteer.launch({
  executablePath: CHROMIUM_PATH,
  headless: true,
  protocolTimeout: 600000,
  args: [
    '--no-sandbox',
    '--disable-setuid-sandbox',
    '--use-gl=angle',
    `--use-angle=${process.env.WEBGL_ANGLE || 'swiftshader'}`,
    '--enable-webgl',
    '--ignore-gpu-blocklist',
  ],
});

try {
  const page = await browser.newPage();
  await page.setViewport({ width: 1024, height: 576 });
  const pageErrors = [];
  page.on('pageerror', (e) => pageErrors.push(e.message));

  await page.goto(`http://127.0.0.1:${port}/renderer/renderer.html`, { waitUntil: 'networkidle0' });
  await page.evaluate((u) => window.SceneSketchRenderer.loadCatalog(u), baseCatalogUrl);

  const actionFrame = await page.evaluate(async () => {
    const renderer = window.SceneSketchRenderer;
    const scene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.living_room' },
      cast: [
        { id: 'a', at: { position: [-1.3, 0, 0.4] }, pose: 'pose.stand_neutral', layout_lock: true },
        { id: 'b', at: { position: [1.3, 0, 0.6] }, pose: 'pose.stand_neutral', layout_lock: true },
      ],
      focus: 'a',
      props: [],
      camera: { shot: 'close-up', frame_action: true },
    };
    const options = { width: 640, height: 360, diagnosticsOnly: true };
    const { resolveCameraSpec } = await import('/renderer/cameraResolver.js');
    const explicit = { ...scene, camera: { ...resolveCameraSpec(scene, [], 'close-up', 'a'), frame_action: true } };
    const host = document.body.appendChild(document.createElement('div'));
    async function cameraFor(input) {
      const editor = await renderer.mountEditor(host, input, options);
      const camera = editor.diagnostics().camera;
      editor.dispose();
      return camera;
    }
    const derived = await cameraFor(scene);
    const action = await cameraFor(explicit);
    host.remove();
    return { derived, action };
  });
  for (const key of ['position', 'target', 'fovDeg']) {
    assert.deepEqual(actionFrame.derived[key], actionFrame.action[key], 'Shot-only editor camera must retain action framing');
  }
  console.log('PASS: shot-only action camera agrees between renderer and editor');

  const mountRaces = await page.evaluate(async (catalogURL) => {
    const renderer = window.SceneSketchRenderer;
    const bedroom = { set: { id: 'set.bedroom_small' } };
    const livingRoom = { set: { id: 'set.living_room' } };
    const options = { width: 160, height: 90 };
    const first = document.body.appendChild(document.createElement('div'));
    const second = document.body.appendChild(document.createElement('div'));
    const originalFetch = window.fetch;
    let entered, release;
    const enteredFetch = new Promise((resolve) => { entered = resolve; });
    const releaseFetch = new Promise((resolve) => { release = resolve; });
    let gated = false;
    try {
      window.fetch = async (url, init) => {
        const address = typeof url === 'string' ? url : url.url;
        if (!gated && address.includes('/sets/') && address.endsWith('.glb')) {
          gated = true;
          entered();
          await releaseFetch;
        }
        return originalFetch(url, init);
      };
      const older = renderer.mountEditor(first, bedroom, options);
      await enteredFetch;
      const newer = await renderer.mountEditor(second, livingRoom, options);
      release();
      const superseded = await older;
      const mountOwnership = superseded.cancelled === true && first.querySelectorAll('canvas').length === 0 &&
        second.querySelectorAll('canvas').length === 1 && !newer.cancelled;
      newer.dispose();
      superseded.dispose?.();
      window.fetch = originalFetch;

      await renderer.loadCatalog(catalogURL);
      const mounting = renderer.mountEditor(first, bedroom, options);
      await renderer.unload();
      const oldMount = await mounting;
      const cancelledMount = oldMount.cancelled === true && first.querySelectorAll('canvas').length === 0;
      oldMount.dispose?.();

      await renderer.loadCatalog(catalogURL);
      const rendering = renderer.render(bedroom, options);
      await renderer.unload();
      const oldRender = await rendering;
      const cancelledRender = oldRender.cancelled === true && !oldRender.png;

      await renderer.unload();
      const [afterRender, afterMount] = await Promise.all([
        renderer.render(bedroom, options),
        renderer.mountEditor(second, livingRoom, options),
      ]);
      const reloadedRender = !afterRender.cancelled && afterRender.png.length > 1000;
      const reloadedMount = !afterMount.cancelled && second.querySelectorAll('canvas').length === 1;
      afterMount.dispose?.();
      return { mountOwnership, cancelledMount, cancelledRender, reloadedRender, reloadedMount };
    } finally {
      window.fetch = originalFetch;
      release();
      await renderer.unload();
      first.remove();
      second.remove();
    }
  }, baseCatalogUrl);
  assert.deepStrictEqual(mountRaces, {
    mountOwnership: true, cancelledMount: true, cancelledRender: true, reloadedRender: true, reloadedMount: true,
  });
  console.log('PASS: superseded mounts own their canvas; same-turn unload cancels mount and render; both reload');
  await page.evaluate((u) => window.SceneSketchRenderer.loadCatalog(u), baseCatalogUrl);

  const { convertAll9b, loadV1AndMockCatalogs } = await import(path.join(TESTS_V1_1_DIR, 'convert_9b.mjs'));
  const { sets } = loadV1AndMockCatalogs();
  const scenes51 = [
    {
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
    ...sets.map((s) => ({
      format: 'scenesketch.scene/1',
      set: { id: s.id, time: 'day', lights: 'daylight' },
      cast: [
        { id: 'elder', look: { age: 70, sex: 'male', outfit: 'cardigan' }, at: { spot: s.spots?.[0]?.id || 'room_center' }, pose: 'pose.stand_neutral' },
        { id: 'youth', look: { age: 11, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: s.spots?.[1]?.id || 'room_center' }, pose: 'pose.stand_neutral' },
      ],
      props: [],
      shot_type: 'wide',
      focus: 'elder',
    })),
    ...convertAll9b().map((it) => it.scene),
  ];

  // Helper in browser page for mounting an editor cleanly
  await page.evaluate(() => {
    window.__createEditorHost = () => {
      let el = document.getElementById('ed-host');
      if (!el) {
        el = document.createElement('div');
        el.id = 'ed-host';
        el.style.width = '640px';
        el.style.height = '360px';
        document.body.appendChild(el);
      }
      return el;
    };
  });

  // --- 1. Fix 1: Editor never emits onChange({ kind: 'settle' }) on mount or setScene ---
  {
    const unsettled1 = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.forest_trail', time: 'day', lights: 'daylight' },
      cast: [
        { id: 'a', look: { age: 11, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: 'trail_mid', offset: [0, 0, 0] }, pose: 'pose.stand_neutral' },
        { id: 'b', look: { age: 35, sex: 'male', outfit: 'tshirt_jeans' }, at: { spot: 'trail_mid', offset: [0.1, 0, 0] }, pose: 'pose.stand_neutral' },
      ],
      props: [
        { id: 'prop.crate', pinned: true, at: { position: [1.5, 0, 0] } },
        { id: 'prop.book_single', at: { position: [1.5, 0, 0.05] } },
      ],
      camera: { shot: 'wide', from: { position: [0, 1.5, 3.5] }, look_at: 'a.head', lens_mm: 28 },
    };
    const unsettled2 = {
      ...unsettled1,
      cast: [
        { id: 'a', look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' }, at: { position: [0, 0, 0] }, pose: 'pose.stand_neutral' },
        { id: 'b', look: { age: 30, sex: 'male', outfit: 'tshirt_jeans' }, at: { position: [0.05, 0, 0] }, pose: 'pose.stand_neutral' },
      ],
    };
    const res = await page.evaluate(async ({ s1, s2 }) => {
      const events = [];
      const host = window.__createEditorHost();
      const ed = await window.SceneSketchRenderer.mountEditor(host, s1, {
        width: 640,
        height: 360,
        onChange: (_sc, meta) => events.push(meta),
      });
      const diag1 = ed.diagnostics();
      await ed.setScene(s2);
      const diag2 = ed.diagnostics();
      ed.dispose();
      return { events, settled1: diag1.settled.length, settled2: diag2.settled.length };
    }, { s1: unsettled1, s2: unsettled2 });
    assert.strictEqual(res.events.length, 0, `Expected 0 settle onChange events, got ${JSON.stringify(res.events)}`);
    assert.ok(res.settled1 > 0 && res.settled2 > 0, 'Editor must still display settled layout');
    console.log('PASS Fix 1 (Browser): no onChange({ kind: "settle" }) emitted');
  }

  // --- 2. Fix 2: Duplicate cast & prop IDs in render, pick, and mountEditor/setScene ---
  {
    const dupScene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.forest_trail', time: 'day', lights: 'daylight' },
      cast: [
        { id: 'dup', look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' }, at: { position: [-0.8, 0, 0] }, facing: { toward: 'camera' }, pose: 'pose.stand_neutral' },
        { id: 'dup', look: { age: 25, sex: 'male', outfit: 'cardigan' }, at: { position: [0.8, 0, 0] }, facing: { toward: 'camera' }, pose: 'pose.stand_neutral' },
      ],
      props: [
        { id: 'prop.crate', pinned: true, at: { position: [-1.6, 0, 0.2] } },
        { id: 'prop.crate', pinned: true, at: { position: [1.6, 0, 0.2] } },
      ],
      camera: { shot: 'wide', from: { position: [0, 1.4, 4.2] }, look_at: [0, 0.8, 0], lens_mm: 24, pinned: true },
    };
    const res = await page.evaluate(async (sc) => {
      const r = await window.SceneSketchRenderer.render(sc, { width: 640, height: 360, diagnostics: true });
      const secondCast = r.diagnostics.cast.find((c) => c.id === 'dup-2');
      const cx = (secondCast.screenBox[0] + secondCast.screenBox[2]) * 0.5;
      const cy = (secondCast.screenBox[1] + secondCast.screenBox[3]) * 0.5;
      const pickCast2 = window.SceneSketchRenderer.pick(cx, cy);

      // Project second crate center [1.6, 0.2, 0.2]
      const dbg = window.SceneSketchRenderer.getDebugInfo();
      const v = [1.6, 0.2, 0.2];
      const vm = dbg.cameraMatrixWorldInverse;
      const pm = dbg.cameraProjectionMatrix;
      const vx = vm[0]*v[0] + vm[4]*v[1] + vm[8]*v[2] + vm[12];
      const vy = vm[1]*v[0] + vm[5]*v[1] + vm[9]*v[2] + vm[13];
      const vz = vm[2]*v[0] + vm[6]*v[1] + vm[10]*v[2] + vm[14];
      const vw = vm[3]*v[0] + vm[7]*v[1] + vm[11]*v[2] + vm[15];
      const px = (pm[0]*vx + pm[4]*vy + pm[8]*vz + pm[12]*vw) / (pm[3]*vx + pm[7]*vy + pm[11]*vz + pm[15]*vw);
      const py = (pm[1]*vx + pm[5]*vy + pm[9]*vz + pm[13]*vw) / (pm[3]*vx + pm[7]*vy + pm[11]*vz + pm[15]*vw);
      const sx = (px * 0.5 + 0.5) * 640;
      const sy = (-py * 0.5 + 0.5) * 360;
      const pickProp2 = window.SceneSketchRenderer.pick(sx, sy);

      const host = window.__createEditorHost();
      const ed = await window.SceneSketchRenderer.mountEditor(host, sc, { width: 640, height: 360 });
      const edDiag = ed.diagnostics();
      // Remove second cast member via setScene and verify no orphaned cast remains
      await ed.setScene({ ...sc, cast: [sc.cast[0]] });
      const afterDiag = ed.diagnostics();
      ed.dispose();
      return {
        warnings: r.diagnostics.warnings,
        substitutions: r.diagnostics.substitutions,
        castIds: r.diagnostics.cast.map((c) => c.id),
        pickCast2,
        pickProp2,
        edWarnings: edDiag.warnings,
        edCastIds: edDiag.cast.map((c) => c.id),
        afterCastIds: afterDiag.cast.map((c) => c.id),
      };
    }, dupScene);
    assert.deepStrictEqual(res.castIds, ['dup', 'dup-2']);
    assert.strictEqual(res.substitutions.length, 0, `Duplicate prop should not cause bogus substitution: ${JSON.stringify(res.substitutions)}`);
    assert.ok(res.warnings.some((w) => w.includes('Duplicate cast id "dup" renamed to "dup-2"')));
    assert.ok(res.warnings.some((w) => w.includes('Duplicate prop id "prop.crate" renamed to "prop.crate-2"')));
    assert.deepStrictEqual(res.pickCast2, { kind: 'cast', id: 'dup-2' });
    assert.deepStrictEqual(res.pickProp2, { kind: 'prop', id: 'prop.crate-2' });
    assert.deepStrictEqual(res.edCastIds, ['dup', 'dup-2']);
    assert.deepStrictEqual(res.afterCastIds, ['dup']);
    console.log('PASS Fix 2 (Browser): duplicate cast & prop IDs in render, pick, editor');
  }

  // --- 3. Fix 4: Geometry leak across 50 renders, editor rebuilds, and unload() ---
  {
    const leakScene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.forest_trail', time: 'day', lights: 'daylight' },
      cast: [
        { id: 'a', look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: 'trail_mid' }, pose: 'pose.stand_neutral' },
      ],
      props: [],
      camera: { shot: 'wide', from: { front: 'a', distance: 2.6, height: 'eye' }, look_at: 'a.head', lens_mm: 28 },
    };
    const mem = await page.evaluate(async (sc) => {
      await window.SceneSketchRenderer.render(sc, { width: 256, height: 144 });
      const startGeoms = window.SceneSketchRenderer.getMemoryInfo().geometries;
      for (let i = 0; i < 50; i++) {
        await window.SceneSketchRenderer.render(sc, { width: 256, height: 144 });
      }
      const after50Geoms = window.SceneSketchRenderer.getMemoryInfo().geometries;
      await window.SceneSketchRenderer.unload();
      const afterUnloadGeoms = window.SceneSketchRenderer.getMemoryInfo().geometries;

      // Editor 50 rebuilds (warm both outfits first, then rebuild 50 times)
      const host = window.__createEditorHost();
      const ed = await window.SceneSketchRenderer.mountEditor(host, sc, { width: 256, height: 144 });
      await ed.setScene({ ...sc, cast: [{ ...sc.cast[0], look: { ...sc.cast[0].look, outfit: 'cardigan' } }] });
      await ed.setScene(sc);
      const edStartGeoms = ed.getDebugState().memory.geometries;
      for (let i = 0; i < 50; i++) {
        const outfit = i % 2 === 0 ? 'cardigan' : 'tshirt_jeans';
        await ed.setScene({
          ...sc,
          cast: [{ ...sc.cast[0], look: { ...sc.cast[0].look, outfit } }],
        });
      }
      const edAfter50Geoms = ed.getDebugState().memory.geometries;
      ed.dispose();
      await window.SceneSketchRenderer.unload();
      return { startGeoms, after50Geoms, afterUnloadGeoms, edStartGeoms, edAfter50Geoms };
    }, leakScene);
    assert.strictEqual(mem.after50Geoms, mem.startGeoms, `Renderer leaked geometries: ${mem.startGeoms} -> ${mem.after50Geoms}`);
    assert.strictEqual(mem.afterUnloadGeoms, 0, `Unload left geometries: ${mem.afterUnloadGeoms}`);
    assert.strictEqual(mem.edAfter50Geoms, mem.edStartGeoms, `Editor leaked geometries across 50 rebuilds: ${mem.edStartGeoms} -> ${mem.edAfter50Geoms}`);
    console.log('PASS Fix 4 (Browser): geometry memory stable across 50 renders/rebuilds and 0 after unload', mem);
  }

  // Re-load catalog after unload test
  await page.evaluate((u) => window.SceneSketchRenderer.loadCatalog(u), baseCatalogUrl);

  // --- 4. Fix 5: Glass picking (Mildred behind window glass) & car interior driver not hidden ---
  {
    const mildredThroughGlass = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.bedroom_small', time: 'day', lights: 'daylight' },
      cast: [
        {
          id: 'mildred',
          look: { age: 11, sex: 'female', outfit: 'tshirt_jeans' },
          at: { spot: 'window_1', side: 'inside', offset: [0, 0, 0.2] },
          facing: { toward: 'spot:window_1', through: true },
          pose: 'pose.stand_neutral',
        },
      ],
      props: [],
      // Camera positioned outside window_1 looking inside through the glass pane
      camera: {
        shot: 'medium',
        from: { position: [0, 1.45, -3.2] },
        look_at: 'mildred.head',
        lens_mm: 35,
        pinned: true,
      },
    };
    const carScene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.car_interior', time: 'day', lights: 'daylight' },
      cast: [
        {
          id: 'driver',
          look: { age: 35, sex: 'male', outfit: 'tshirt_jeans' },
          at: { spot: 'driver_seat' },
          facing: { toward: 'spot:windshield' },
          pose: 'pose.sit_drive',
        },
      ],
      props: [],
      camera: {
        shot: 'medium',
        from: { front: 'driver', distance: 1.5, height: 'eye' },
        look_at: 'driver.head',
        lens_mm: 35,
        pinned: true,
      },
    };

    const glassRes = await page.evaluate(async ({ mSc, cSc }) => {
      const rM = await window.SceneSketchRenderer.render(mSc, { width: 640, height: 360, diagnostics: true });
      const mBox = rM.diagnostics.cast[0].screenBox;
      const mx = (mBox[0] + mBox[2]) * 0.5;
      const my = (mBox[1] + mBox[3]) * 0.5;
      const pickMildred = window.SceneSketchRenderer.pick(mx, my);

      const host = window.__createEditorHost();
      let selectedId = null;
      const ed = await window.SceneSketchRenderer.mountEditor(host, mSc, {
        width: 640,
        height: 360,
        onSelect: (id) => { selectedId = id; },
      });
      const edDiagM = ed.diagnostics();
      const canvas = host.querySelector('canvas');
      const rect = canvas.getBoundingClientRect();
      const mEdBox = edDiagM.cast[0].screenBox;
      const clickX = rect.left + (mEdBox[0] + mEdBox[2]) * 0.5;
      const clickY = rect.top + (mEdBox[1] + mEdBox[3]) * 0.5;
      canvas.dispatchEvent(new PointerEvent('pointerdown', { button: 0, clientX: clickX, clientY: clickY, pointerId: 1, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointerup', { button: 0, clientX: clickX, clientY: clickY, pointerId: 1, bubbles: true }));

      await ed.setScene(cSc);
      const carDiag = ed.diagnostics();
      ed.dispose();
      return { pickMildred, editorSelectedId: selectedId, carDriverDiag: carDiag.cast[0], mildredDiag: edDiagM.cast[0] };
    }, { mSc: mildredThroughGlass, cSc: carScene });

    assert.deepStrictEqual(glassRes.pickMildred, { kind: 'cast', id: 'mildred' });
    assert.strictEqual(glassRes.editorSelectedId, 'mildred');
    assert.strictEqual(glassRes.mildredDiag.occluded, false);
    assert.strictEqual(glassRes.carDriverDiag.occluded, false, `Car driver reported occluded: ${JSON.stringify(glassRes.carDriverDiag)}`);
    console.log('PASS Fix 5 (Browser): glass skipped for picking and car interior diagnostics');
  }

  // --- 5. Fix 7: Lens preview jump across every shot size ---
  {
    const shotSizes = [
      'extreme wide',
      'wide',
      'medium',
      'medium close-up',
      'close-up',
      'extreme close-up',
      'over the shoulder',
      'POV',
    ];
    for (const shot of shotSizes) {
      const sc = {
        format: 'scenesketch.scene/1',
        set: { id: 'set.forest_trail', time: 'day', lights: 'daylight' },
        cast: [
          { id: 'a', look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: 'trail_start' }, facing: { toward: 'b' }, pose: 'pose.stand_neutral' },
          { id: 'b', look: { age: 30, sex: 'male', outfit: 'tshirt_jeans' }, at: { spot: 'trail_mid' }, facing: { toward: 'a' }, pose: 'pose.stand_neutral' },
        ],
        props: [],
        camera: {
          shot,
          from: { behind: 'a', distance: 2.2, height: 'eye' },
          look_at: 'b.head',
          lens_mm: shot === 'extreme close-up' ? 50 : 35,
        },
      };
      const fovRes = await page.evaluate(async (sceneIn) => {
        let committed = null;
        const host = window.__createEditorHost();
        const ed = await window.SceneSketchRenderer.mountEditor(host, sceneIn, {
          width: 640,
          height: 360,
          onChange: (next, meta) => {
            if (meta.kind === 'camera') committed = next;
          },
        });
        ed.setTool('camera');
        const canvas = host.querySelector('canvas');
        canvas.dispatchEvent(new WheelEvent('wheel', { deltaY: -60, altKey: true, cancelable: true, bubbles: true }));
        const previewFov = ed.getDebugState().camera.fovDeg;
        await new Promise((r) => setTimeout(r, 260));
        if (!committed) throw new Error('Expected camera commit after wheel');
        await ed.setScene(committed);
        const postCommitFov = ed.getDebugState().camera.fovDeg;
        ed.dispose();
        return { previewFov, postCommitFov };
      }, sc);
      assert.strictEqual(
        fovRes.previewFov,
        fovRes.postCommitFov,
        `FOV jumped for shot "${shot}": preview=${fovRes.previewFov}, postCommit=${fovRes.postCommitFov}`
      );
    }
    console.log(`PASS Fix 7 (Browser): preview FOV === post-commit FOV across all ${shotSizes.length} shot sizes`);
  }

  // --- 6. Fix 8 (Editor Delete key) & Fix 10 (pointercancel / lostpointercapture & Arrow nudge seatY) ---
  {
    const barScene = {
      format: 'scenesketch.scene/1',
      set: { id: 'set.bar', time: 'day', lights: 'daylight' },
      cast: [
        { id: 'a', look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' }, at: { spot: 'stool_1' }, facing: { toward: 'b' }, pose: 'pose.sit_chair' },
        { id: 'b', look: { age: 30, sex: 'male', outfit: 'cardigan' }, at: { spot: 'bar_counter' }, facing: { toward: 'a' }, pose: 'pose.lean_counter' },
      ],
      props: [],
      camera: { shot: 'medium', from: { front: 'a', distance: 2.2, height: 'eye' }, look_at: 'a.head', lens_mm: 35 },
    };

    const intRes = await page.evaluate(async (sc) => {
      const events = [];
      const host = window.__createEditorHost();
      const ed = await window.SceneSketchRenderer.mountEditor(host, sc, {
        width: 640,
        height: 360,
        onChange: (next, meta) => events.push({ next, meta }),
      });
      const canvas = host.querySelector('canvas');
      const rect = canvas.getBoundingClientRect();

      // 6a. pointercancel during move drag -> no commit & position reverted
      ed.select('a');
      const dbg0 = ed.getDebugState();
      const p0 = dbg0.castPoints.a.center;
      const pos0 = dbg0.castPoints.a.position.slice();
      canvas.dispatchEvent(new PointerEvent('pointerdown', { button: 0, clientX: rect.left + p0.x, clientY: rect.top + p0.y, pointerId: 10, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointermove', { clientX: rect.left + p0.x + 45, clientY: rect.top + p0.y, pointerId: 10, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointercancel', { pointerId: 10, bubbles: true }));
      const posAfterCancel = ed.getDebugState().castPoints.a.position.slice();

      // 6b. lostpointercapture during move drag -> no commit & position reverted
      canvas.dispatchEvent(new PointerEvent('pointerdown', { button: 0, clientX: rect.left + p0.x, clientY: rect.top + p0.y, pointerId: 11, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointermove', { clientX: rect.left + p0.x + 45, clientY: rect.top + p0.y, pointerId: 11, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('lostpointercapture', { pointerId: 11, bubbles: true }));
      const posAfterLost = ed.getDebugState().castPoints.a.position.slice();

      // 6c. pointercancel during orbit drag -> no commit & camera reverted
      ed.setTool('camera');
      const cam0 = ed.getDebugState().camera.position.slice();
      canvas.dispatchEvent(new PointerEvent('pointerdown', { button: 0, clientX: rect.left + 200, clientY: rect.top + 150, pointerId: 12, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointermove', { clientX: rect.left + 260, clientY: rect.top + 180, pointerId: 12, bubbles: true }));
      canvas.dispatchEvent(new PointerEvent('pointercancel', { pointerId: 12, bubbles: true }));
      const camAfterCancel = ed.getDebugState().camera.position.slice();
      const eventsBeforeArrow = events.length;

      // 6d. Arrow nudge within 25 cm keeps seated height; > 25 cm clears seatY
      ed.setTool('arrange');
      ed.select('a');
      const seatYInitial = ed.getDebugState().castPoints.a.seatY;
      // 1 nudge = 5 cm (<= 25 cm of stool_1) -> still seated
      canvas.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
      const after1Nudge = events[events.length - 1];
      const seatY1 = ed.getDebugState().castPoints.a.seatY;
      const box1 = ed.diagnostics().cast[0].screenBox;
      // 6 more nudges = 35 cm total (> 25 cm from stool_1) -> unseated (seatY cleared)
      for (let i = 0; i < 6; i++) {
        canvas.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
      }
      const after7Nudges = events[events.length - 1];
      const seatY7 = ed.getDebugState().castPoints.a.seatY;
      const box7 = ed.diagnostics().cast[0].screenBox;

      // 6e. Delete cast 'a' via Delete key -> b faces camera, camera re-anchors on b
      canvas.dispatchEvent(new KeyboardEvent('keydown', { key: 'Delete', bubbles: true }));
      const afterDelete = events[events.length - 1];

      ed.dispose();

      // 6f. M4: Standing actor at [0, 1, 0] away from any seat stays at Y=1 on ArrowRight
      const elevatedEvents = [];
      const elevatedScene = {
        format: 'scenesketch.scene/1',
        set: { id: 'set.bedroom_small', time: 'day', lights: 'daylight' },
        cast: [
          {
            id: 'a',
            look: { age: 25, sex: 'female', outfit: 'tshirt_jeans' },
            at: { position: [0, 1, 0] },
            pose: 'pose.stand_neutral',
          },
        ],
        props: [],
        camera: { shot: 'wide', from: { position: [0, 2, 3.5] }, look_at: [0, 1.5, 0], lens_mm: 28, pinned: true },
      };
      const edElev = await window.SceneSketchRenderer.mountEditor(host, elevatedScene, {
        width: 640,
        height: 360,
        onChange: (next, meta) => elevatedEvents.push({ next, meta }),
      });
      edElev.setTool('arrange');
      edElev.select('a');
      const elevCanvas = host.querySelector('canvas');
      elevCanvas.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
      const afterElevNudge = elevatedEvents[elevatedEvents.length - 1];
      const elevDebugAfter = edElev.getDebugState().castPoints.a;
      edElev.dispose();

      return {
        pos0,
        posAfterCancel,
        posAfterLost,
        cam0,
        camAfterCancel,
        eventsBeforeArrow,
        seatYInitial,
        seatY1,
        seatY7,
        after1Nudge,
        box1,
        after7Nudges,
        box7,
        afterDelete,
        afterElevNudge,
        elevDebugAfter,
        hasRemoveExport: typeof window.SceneSketchRenderer.removeCastMember === 'function',
      };
    }, barScene);

    assert.strictEqual(intRes.eventsBeforeArrow, 0, 'pointercancel/lostpointercapture must not commit');
    assert.deepStrictEqual(intRes.posAfterCancel, intRes.pos0);
    assert.deepStrictEqual(intRes.posAfterLost, intRes.pos0);
    assert.deepStrictEqual(intRes.camAfterCancel, intRes.cam0);
    assert.strictEqual(intRes.seatYInitial, 0.66);
    assert.strictEqual(intRes.seatY1, 0.66, 'Within 25 cm must re-seat at stool_1 seatY');
    assert.strictEqual(intRes.after1Nudge.next.cast[0].at.spot, 'stool_1', 'Within 25 cm must stay anchored to seat spot');
    assert.strictEqual(intRes.seatY7, null, 'Beyond 25 cm must clear seatY');
    assert.ok(intRes.after7Nudges.next.cast[0].at.position, 'Beyond 25 cm must switch to floor position');
    assert.ok(intRes.box7[1] > intRes.box1[1] + 5, `Seated cast should drop in screen Y when unseated from stool_1: box1=${intRes.box1}, box7=${intRes.box7}`);
    assert.strictEqual(intRes.hasRemoveExport, true);
    assert.strictEqual(intRes.afterDelete.meta.kind, 'delete');
    assert.strictEqual(intRes.afterDelete.next.cast.length, 1);
    assert.strictEqual(intRes.afterDelete.next.cast[0].facing.toward, 'camera');
    assert.strictEqual(intRes.afterDelete.next.camera.from.front, 'b');
    assert.strictEqual(intRes.afterDelete.next.camera.shot, 'medium');
    assert.strictEqual(intRes.afterElevNudge.next.cast[0].at.position[1], 1, `M4: standing actor at Y=1 dropped to ${intRes.afterElevNudge.next.cast[0].at.position[1]}`);
    assert.strictEqual(intRes.elevDebugAfter.position[1], 1);
    assert.strictEqual(intRes.elevDebugAfter.seatY, null);
    console.log('PASS Fix 8, 10 & M4 (Browser): delete re-anchors, pointercancel/lostpointercapture, Arrow nudge seatY & standing Y');
  }

  // --- 7. Fix 9 (Browser): 10 concurrent renders interrupted mid-way by unload(), then render again ---
  {
    const mildred = scenes51[0];
    const raceRes = await page.evaluate(async ({ batchScenes, mildredSc }) => {
      const ref = await window.SceneSketchRenderer.render(mildredSc, { width: 512, height: 288, diagnostics: true });
      const promises = [];
      for (let i = 0; i < 10; i++) {
        promises.push(window.SceneSketchRenderer.render(batchScenes[i % batchScenes.length], { width: 512, height: 288 }));
      }
      const unloadP = window.SceneSketchRenderer.unload();
      const finalR = await window.SceneSketchRenderer.render(mildredSc, { width: 512, height: 288, diagnostics: true });
      await unloadP;
      const settledBatch = await Promise.all(promises);
      return {
        batchCount: settledBatch.length,
        refPngLen: ref.png.length,
        finalPngLen: finalR.png.length,
        samePng: ref.png === finalR.png,
        finalCancelled: Boolean(finalR.cancelled),
      };
    }, { batchScenes: scenes51.slice(0, 10), mildredSc: mildred });
    assert.strictEqual(raceRes.batchCount, 10);
    assert.strictEqual(raceRes.finalCancelled, false);
    assert.ok(raceRes.finalPngLen > 1000);
    assert.strictEqual(raceRes.samePng, true, 'Final render after unload race must match reference PNG');
    console.log('PASS Fix 9 (Browser): 10 renders + mid-way unload() + re-render deterministic');
  }

  // --- 7b. M5 (Browser): unload() while mountEditor is awaiting set-model load disposes and removes canvas ---
  {
    const m5Res = await page.evaluate(async (catUrl) => {
      await window.SceneSketchRenderer.unload();
      await window.SceneSketchRenderer.loadCatalog(catUrl);
      const host = window.__createEditorHost();
      host.innerHTML = '';

      let signalSetFetchStarted;
      const setFetchStarted = new Promise((r) => { signalSetFetchStarted = r; });
      let releaseSetFetch;
      const setFetchGate = new Promise((r) => { releaseSetFetch = r; });

      const origFetch = window.fetch;
      let pausedOnce = false;
      let hadCanvasWhilePaused = false;
      window.fetch = async (url, init) => {
        const u = typeof url === 'string' ? url : (url?.url || '');
        if (!pausedOnce && u.includes('/sets/') && u.endsWith('.glb')) {
          pausedOnce = true;
          hadCanvasWhilePaused = Boolean(host.querySelector('canvas'));
          signalSetFetchStarted();
          await setFetchGate;
        }
        return origFetch(url, init);
      };

      let mountRes;
      try {
        const mountP = window.SceneSketchRenderer.mountEditor(host, {
          format: 'scenesketch.scene/1',
          set: { id: 'set.bedroom_small', time: 'day', lights: 'daylight' },
          cast: [{ id: 'a', look: { age: 25, outfit: 'tshirt_jeans' }, pose: 'pose.stand_neutral', at: { spot: 'room_center' } }],
          props: [],
          camera: { shot: 'wide', lens_mm: 28 },
        }, { width: 320, height: 180 });

        await setFetchStarted;
        const unloadP = window.SceneSketchRenderer.unload();
        releaseSetFetch();
        [mountRes] = await Promise.all([mountP, unloadP]);
      } finally {
        window.fetch = origFetch;
      }

      const canvasAfter = host.querySelector('canvas');
      const childCountAfter = host.children.length;

      // Verify catalog reload + subsequent mount works cleanly
      await window.SceneSketchRenderer.loadCatalog(catUrl);
      const edAfter = await window.SceneSketchRenderer.mountEditor(host, {
        format: 'scenesketch.scene/1',
        set: { id: 'set.bedroom_small', time: 'day', lights: 'daylight' },
        cast: [{ id: 'a', look: { age: 25, outfit: 'tshirt_jeans' }, pose: 'pose.stand_neutral', at: { spot: 'room_center' } }],
        props: [],
        camera: { shot: 'wide', lens_mm: 28 },
      }, { width: 320, height: 180 });
      const remountOk = Boolean(edAfter && !edAfter.cancelled && host.querySelector('canvas'));
      if (edAfter && typeof edAfter.dispose === 'function') edAfter.dispose();

      return {
        hadCanvasWhilePaused,
        cancelled: Boolean(mountRes?.cancelled),
        hasCanvasAfter: Boolean(canvasAfter),
        childCountAfter,
        remountOk,
      };
    }, baseCatalogUrl);
    assert.strictEqual(m5Res.hadCanvasWhilePaused, true, 'mountEditor should have appended canvas before pausing on set load');
    assert.strictEqual(m5Res.cancelled, true, 'mountEditor interrupted by unload() must resolve with cancelled: true');
    assert.strictEqual(m5Res.hasCanvasAfter, false, 'M5: container must have no canvas after mount + unload settle');
    assert.strictEqual(m5Res.childCountAfter, 0);
    assert.strictEqual(m5Res.remountOk, true);
    console.log('PASS M5 (Browser): mountEditor interrupted by unload() cleans up canvas and cancels');
  }

  // --- 7c. Finding 7 explicit set.lights: { toString: null } in render, resolveCamera, and mountEditor ---
  {
    const f7Res = await page.evaluate(async () => {
      const badScene = {
        format: 'scenesketch.scene/1',
        set: { id: 'set.bedroom_small', time: 'night', lights: { toString: null } },
        cast: [{ id: 'a', look: { age: 25, toString: null }, at: { spot: 'room_center', constructor: null } }],
        props: [],
        camera: { shot: 'wide', lens_mm: 28, valueOf: null },
      };
      const cam = window.SceneSketchRenderer.resolveCamera(badScene);
      const r = await window.SceneSketchRenderer.render(badScene, { width: 160, height: 90 });
      const host = window.__createEditorHost();
      const ed = await window.SceneSketchRenderer.mountEditor(host, badScene, { width: 160, height: 90 });
      const diag = ed.diagnostics();
      ed.dispose();
      return { hasCam: Array.isArray(cam.position), hasPng: typeof r.png === 'string' && r.png.startsWith('iVBOR'), castLen: diag.cast.length };
    });
    assert.strictEqual(f7Res.hasCam, true);
    assert.strictEqual(f7Res.hasPng, true);
    assert.strictEqual(f7Res.castLen, 1);
    console.log('PASS F7 explicit (Browser): set.lights: { toString: null } handled safely');
  }

  // --- 8. Fix 3 (Browser): 2,000 fuzzed scenes through render, resolveCamera, and editor + broken GLB fallback ---
  {
    const brokenWarnings = await page.evaluate(async (catUrl) => {
      // 8a. Test editor.js wrapped model load fallback when GLB fetch fails
      await window.SceneSketchRenderer.unload();
      await window.SceneSketchRenderer.loadCatalog(catUrl);
      const origFetch = window.fetch;
      window.fetch = async (url, init) => {
        const u = typeof url === 'string' ? url : (url?.url || '');
        if (u.includes('crate.glb')) {
          return new Response('', { status: 404 });
        }
        return origFetch(url, init);
      };
      try {
        const host = window.__createEditorHost();
        const edBroken = await window.SceneSketchRenderer.mountEditor(host, {
          format: 'scenesketch.scene/1',
          set: { id: 'set.bedroom_small' },
          cast: [{ id: 'm', look: { age: 25, outfit: 'tshirt_jeans' }, pose: 'pose.stand_neutral', at: { spot: 'window_1' } }],
          props: [{ id: 'prop.crate', at: { spot: 'room_center' } }],
          camera: { shot: 'wide', lens_mm: 28 },
        }, { width: 256, height: 144 });
        const w = edBroken.diagnostics().warnings;
        edBroken.dispose();
        return w;
      } finally {
        window.fetch = origFetch;
      }
    }, baseCatalogUrl);
    assert.ok(brokenWarnings.some((w) => w.includes('Failed prop')), `Expected failed prop warning, got ${JSON.stringify(brokenWarnings)}`);

    // 8b. 2,000 mutated scenes through render, resolveCamera, and mountEditor/setScene (in batches of 200)
    let totalFuzzed = 0;
    const batchSize = 200;
    for (let start = 0; start < 2000; start += batchSize) {
      const batchCount = await page.evaluate(async ({ baseScenes, start, batchSize }) => {
        let rng = (0x51a7b3c9 ^ (start * 2654435761)) >>> 0;
        const rand = () => {
          rng = (rng * 1664525 + 1013904223) >>> 0;
          return rng / 0x100000000;
        };
        const garbage = [null, undefined, 0, -1e30, 1e30, 1e309, -1e309, 'NaN', 'bad', '', {}, [], ['x', 1e30, null], true, false, { toString: null }];
        const protoKeys = ['toString', 'valueOf', 'constructor', '__proto__', 'hasOwnProperty'];
        const pickG = () => garbage[Math.floor(rand() * garbage.length)];
        const mutate = (val, depth = 0) => {
          if (depth > 4) return val;
          if (rand() < 0.2) return pickG();
          if (Array.isArray(val)) {
            if (rand() < 0.15) return pickG();
            return val.map((x) => mutate(x, depth + 1));
          }
          if (val && typeof val === 'object') {
            const out = {};
            for (const k of Object.keys(val)) {
              if (rand() < 0.15) continue;
              out[k] = mutate(val[k], depth + 1);
            }
            if (rand() < 0.12) out.extra = pickG();
            if (rand() < 0.25) {
              const pk = protoKeys[Math.floor(rand() * protoKeys.length)];
              Object.defineProperty(out, pk, { value: pickG(), enumerable: true, configurable: true, writable: true });
            }
            return out;
          }
          return val;
        };

        const host = window.__createEditorHost();
        let ed = await window.SceneSketchRenderer.mountEditor(host, baseScenes[start % baseScenes.length], { width: 160, height: 90 });
        let done = 0;
        for (let i = start; i < start + batchSize; i++) {
          const mutated = mutate(baseScenes[i % baseScenes.length]);
          const cam = window.SceneSketchRenderer.resolveCamera(mutated);
          if (!Array.isArray(cam.position) || cam.position.length !== 3) throw new Error(`bad cam at ${i}`);
          const r = await window.SceneSketchRenderer.render(mutated, { width: 128, height: 72, diagnostics: false });
          if (!r || typeof r.png !== 'string' || !r.png.startsWith('iVBOR')) {
            throw new Error(`render did not return PNG at ${i}`);
          }
          if (i % 200 === 0) {
            ed.dispose();
            ed = await window.SceneSketchRenderer.mountEditor(host, mutated, { width: 160, height: 90 });
          } else {
            await ed.setScene(mutated);
          }
          done++;
        }
        ed.dispose();
        return done;
      }, { baseScenes: scenes51, start, batchSize });
      totalFuzzed += batchCount;
      console.log(`  fuzz progress: ${totalFuzzed}/2000`);
    }
    assert.strictEqual(totalFuzzed, 2000);
    console.log('PASS Fix 3 (Browser): 2000/2000 fuzzed scenes rendered PNG + mounted/updated in editor without throwing');
  }

  assert.strictEqual(pageErrors.length, 0, `Page errors occurred: ${JSON.stringify(pageErrors)}`);
  console.log('ALL BROWSER REGRESSION TESTS PASSED');
} finally {
  await browser.close();
  server.close();
}
