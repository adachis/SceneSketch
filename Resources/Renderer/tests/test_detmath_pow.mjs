import { execFileSync } from 'child_process';
import '../detmath.js';

// Deterministic PRNG (xorshift64*) so the 20,000 cases are reproducible
let seed = 0x9e3779b97f4a7c15n;
function nextU64() {
  seed ^= seed >> 12n;
  seed ^= seed << 25n;
  seed ^= seed >> 27n;
  return (seed * 0x2545f4914f6cdd1dn) & 0xffffffffffffffffn;
}
function nextFloat01() {
  return Number(nextU64() >> 11n) / 9007199254740992.0;
}

// 1. Reviewer's two cases from REVIEW.md Finding 20
const c1 = Math.pow(0.9999999999999999, 2 ** 53);
const c2 = Math.pow(1.0000000000000002, 2 ** 53);
if (!(Math.abs(c1 - Math.exp(-1)) < 1e-14)) {
  throw new Error(`Reviewer case 1 failed: got ${c1}, expected ~${Math.exp(-1)}`);
}
if (!(Math.abs(c2 - Math.exp(2)) < 1e-14)) {
  throw new Error(`Reviewer case 2 failed: got ${c2}, expected ~${Math.exp(2)}`);
}
console.log('Reviewer cases passed:', { c1, expected1: Math.exp(-1), c2, expected2: Math.exp(2) });

// 2. Generate 20,000 inputs: x within 1e-12 of 1 (not exactly 1), |y| > 2^31 (up to 2^70)
const cases = [
  [0.9999999999999999, 2 ** 53],
  [1.0000000000000002, 2 ** 53],
  [0.9999999999999999, -(2 ** 53)],
  [1.0000000000000002, -(2 ** 53)],
  [1 + 1e-12, 2 ** 31 + 1],
  [1 - 1e-12, 2 ** 31 + 1],
  [1 + 1e-15, 2 ** 50 + 0.5],
  [1 - 1e-15, -(2 ** 50 + 0.5)],
  [1 + 2 ** -52, 2 ** 65],
  [1 - 2 ** -53, 2 ** 65],
];

for (let i = 0; i < 20000; i++) {
  // Choose log-uniform delta in [2^-53, 1e-12] so both near-eps and 1e-12 are covered densely
  const expScale = -12 - nextFloat01() * 3.95; // 10^-12 down to ~10^-15.95
  const signX = nextFloat01() < 0.5 ? 1 : -1;
  let x = 1.0 + signX * Math.pow(10, expScale);
  if (x === 1.0) x = signX > 0 ? 1.0 + 2 ** -52 : 1.0 - 2 ** -53;

  // Choose huge |y| in (2^31, 2^66)
  const powExp = 31.0001 + nextFloat01() * 35.0;
  const signY = nextFloat01() < 0.5 ? 1 : -1;
  let y = signY * Math.pow(2, powExp);
  if (i % 5 === 0) y = Math.floor(y);
  cases.push([x, y]);
}

const buf = new ArrayBuffer(8);
const f64 = new Float64Array(buf);
const u64 = new BigUint64Array(buf);
function toHex(v) {
  f64[0] = v;
  return u64[0].toString(16).padStart(16, '0');
}

const resultsHex = cases.map(([x, y]) => [toHex(x), toHex(y), toHex(Math.pow(x, y))]);

// Find python with mpmath
const pyCandidates = [
  process.env.PYTHON_MPMATH,
  'python3',
].filter(Boolean);

let pyExe = null;
for (const cand of pyCandidates) {
  try {
    execFileSync(cand, ['-c', 'import mpmath'], { stdio: 'ignore' });
    pyExe = cand;
    break;
  } catch {
    // try next
  }
}

if (!pyExe) {
  throw new Error('python3 with mpmath is required for ULP verification');
}

const pyScript = `
import json, math, struct, sys
from mpmath import mp

mp.prec = 1500
rows = json.loads(sys.stdin.read())

def hex_to_f64(h):
    return struct.unpack(">d", bytes.fromhex(h))[0]

def f64_to_ordered_int(val):
    bits = struct.unpack(">Q", struct.pack(">d", val))[0]
    if bits >> 63:
        return (~bits) & 0xffffffffffffffff
    return bits | 0x8000000000000000

max_ulp = 0
failures = []
for idx, (xh, yh, gh) in enumerate(rows):
    x = hex_to_f64(xh)
    y = hex_to_f64(yh)
    got = hex_to_f64(gh)
    ref = float(mp.power(mp.mpf(x), mp.mpf(y)))
    if math.isnan(ref) or math.isnan(got):
        if not (math.isnan(ref) and math.isnan(got)):
            failures.append((idx, x, y, got, ref, "nan"))
        continue
    if ref == got:
        continue
    ulp = abs(f64_to_ordered_int(got) - f64_to_ordered_int(ref))
    if ulp > max_ulp:
        max_ulp = ulp
    if ulp > 1:
        failures.append((idx, x, y, got, ref, ulp))

print(json.dumps({"count": len(rows), "max_ulp": max_ulp, "failures": failures[:10], "failure_count": len(failures)}))
`;

const out = JSON.parse(
  execFileSync(pyExe, ['-c', pyScript], {
    input: JSON.stringify(resultsHex),
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
);
console.log('mpmath pow check:', out);
if (out.failure_count > 0 || out.max_ulp > 1) {
  throw new Error(`pow ULP check failed: ${JSON.stringify(out)}`);
}
