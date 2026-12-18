/**
 * Deterministic IEEE-754 binary64 math library based on fdlibm algorithms.
 * Uses only basic arithmetic (+, -, *, /), Math.sqrt, Math.floor, Math.abs,
 * and typed-array bit manipulation so results are bit-identical across JS engines.
 */

const _sqrt = Math.sqrt;
const _floor = Math.floor;
const _abs = Math.abs;

const _buf = new ArrayBuffer(8);
const _f64 = new Float64Array(_buf);
const _i32 = new Int32Array(_buf);
const _u32 = new Uint32Array(_buf);
const _u8 = new Uint8Array(_buf);
_u32[0] = 0x01020304;
const LITTLE_ENDIAN = _u8[0] === 0x04;
const HI = LITTLE_ENDIAN ? 1 : 0;
const LO = LITTLE_ENDIAN ? 0 : 1;

function hiWord(x) {
  _f64[0] = x;
  return _i32[HI];
}

function loWord(x) {
  _f64[0] = x;
  return _i32[LO];
}

function fromWords(h, l) {
  _i32[HI] = h;
  _i32[LO] = l;
  return _f64[0];
}

function withHi(x, h) {
  _f64[0] = x;
  _i32[HI] = h;
  return _f64[0];
}

function withLo(x, l) {
  _f64[0] = x;
  _i32[LO] = l;
  return _f64[0];
}

const HUGE_VAL = 1.0e300 * 1.0e300;
const TINY_VAL = 1.0e-300;
const TWO54 = 18014398509481984.0; // 2^54
const TWOM54 = 5.55111512312578270212e-17; // 2^-54
const TWO53 = 9007199254740992.0; // 2^53
const TWO24 = 16777216.0; // 2^24
const TWON24 = 5.9604644775390625e-8; // 2^-24

// --- Payne-Hanek & Cody-Waite range reduction for pi/2 ---

const TWO_OVER_PI = new Int32Array([
  10680707, 7228996, 1387004, 2578385, 16069853, 12639074, 9804092, 4427841,
  16666979, 11263675, 12935607, 2387514, 4345298, 14681673, 3074569, 13734428,
  16653803, 1880361, 10960616, 8533493, 3062596, 8710556, 7349940, 6258241,
  3772886, 3769171, 3798172, 8675211, 12450088, 3874808, 9961438, 366607,
  15675153, 9132554, 7151469, 3571407, 2607881, 12013382, 4155038, 6285869,
  7677882, 13102053, 15825725, 473591, 9065106, 15363067, 6271263, 9264392,
  5636912, 4652155, 7056368, 13614112, 10155062, 1944035, 9527646, 15080200,
  6658437, 6231200, 6832269, 16767104, 5075751, 3212806, 1398474, 7579849,
  6349435, 12618859,
]);

const NPIO2_HW = new Int32Array([
  0x3ff921fb, 0x400921fb, 0x4012d97c, 0x401921fb,
  0x401f6a7a, 0x4022d97c, 0x4025fdbb, 0x402921fb,
  0x402c463a, 0x402f6a7a, 0x4031475c, 0x4032d97c,
  0x40346b9c, 0x4035fdbb, 0x40378fdb, 0x403921fb,
  0x403ab41b, 0x403c463a, 0x403dd85a, 0x403f6a7a,
  0x40407e4c, 0x4041475c, 0x4042106c, 0x4042d97c,
  0x4043a28c, 0x40446b9c, 0x404534ac, 0x4045fdbb,
  0x4046c6cb, 0x40478fdb, 0x404858eb, 0x404921fb,
]);

const PIO2 = new Float64Array([
  1.5707963109016418,
  1.5893252935939017e-8,
  1.8375890629155006e-15,
  1.164421173889907e-22,
  8.478379958695637e-32,
  4.770167052848493e-37,
  2.7337005381646456e-44,
  2.1674168387780482e-51,
]);

const INVPIO2 = 6.36619772367581382433e-1;
const PIO2_1 = 1.5707963267341256;
const PIO2_1T = 6.077100506506192e-11;
const PIO2_2 = 6.077100506303966e-11;
const PIO2_2T = 2.0222662487959506e-21;
const PIO2_3 = 2.0222662487111665e-21;
const PIO2_3T = 8.4784276603689e-32;

const INIT_JK = [2, 3, 4, 6];

// Reusable scratch arrays for rem_pio2
const _tx = new Float64Array(3);
const _ty = new Float64Array(2);
const _f = new Float64Array(20);
const _q = new Float64Array(20);
const _fq = new Float64Array(20);
const _iq = new Int32Array(20);

function kernelRemPio2(x, y, e0, nx, prec) {
  const jk = INIT_JK[prec];
  const jp = jk;
  const jx = nx - 1;
  const jv = _floor((e0 - 3) / 24) < 0 ? 0 : _floor((e0 - 3) / 24);
  let q0 = e0 - 24 * (jv + 1);

  let j = jv - jx;
  let m = jx + jk;
  for (let i = 0; i <= m; i++, j++) {
    _f[i] = j < 0 ? 0.0 : TWO_OVER_PI[j];
  }

  for (let i = 0; i <= jk; i++) {
    let fw = 0.0;
    for (j = 0; j <= jx; j++) {
      fw += x[j] * _f[jx + i - j];
    }
    _q[i] = fw;
  }

  let jz = jk;
  let z;
  let ih;
  let n;

  for (;;) {
    let i = 0;
    for (j = jz, z = _q[jz]; j > 0; j--, i++) {
      const fw = _floor(TWON24 * z);
      _iq[i] = (z - TWO24 * fw) | 0;
      z = _q[j - 1] + fw;
    }

    z = z * 1.0; // scalbn(z, q0) handled below via power of 2
    // Scale z by 2^q0; q0 is in [-24, 24]
    if (q0 !== 0) {
      let scale = 1.0;
      if (q0 > 0) {
        for (let s = 0; s < q0; s++) scale *= 2.0;
      } else {
        for (let s = 0; s < -q0; s++) scale *= 0.5;
      }
      z *= scale;
    }

    z -= 8.0 * _floor(z * 0.125);
    n = _floor(z) | 0;
    z -= n;
    ih = 0;
    if (q0 > 0) {
      i = _iq[jz - 1] >> (24 - q0);
      n += i;
      _iq[jz - 1] -= i << (24 - q0);
      ih = _iq[jz - 1] >> (23 - q0);
    } else if (q0 === 0) {
      ih = _iq[jz - 1] >> 23;
    } else if (z >= 0.5) {
      ih = 2;
    }

    if (ih > 0) {
      n += 1;
      let carry = 0;
      for (i = 0; i < jz; i++) {
        j = _iq[i];
        if (carry === 0) {
          if (j !== 0) {
            carry = 1;
            _iq[i] = 0x1000000 - j;
          }
        } else {
          _iq[i] = 0xffffff - j;
        }
      }
      if (q0 > 0) {
        switch (q0) {
          case 1: _iq[jz - 1] &= 0x7fffff; break;
          case 2: _iq[jz - 1] &= 0x3fffff; break;
        }
      }
      if (ih === 2) {
        z = 1.0 - z;
        if (carry !== 0) {
          // z -= scalbn(1.0, q0)
          let s = 1.0;
          for (let k = 0; k < -q0; k++) s *= 0.5;
          z -= s;
        }
      }
    }

    if (z === 0.0) {
      j = 0;
      for (i = jz - 1; i >= jk; i--) j |= _iq[i];
      if (j === 0) {
        let k = 1;
        while (_iq[jk - k] === 0) k++;
        for (i = jz + 1; i <= jz + k; i++) {
          _f[jx + i] = TWO_OVER_PI[jv + i];
          let fw = 0.0;
          for (j = 0; j <= jx; j++) fw += x[j] * _f[jx + i - j];
          _q[i] = fw;
        }
        jz += k;
        continue;
      }
    }
    break;
  }

  // Convert integer array _iq into floating point
  if (z === 0.0) {
    jz -= 1;
    q0 -= 24;
    while (_iq[jz] === 0) {
      jz--;
      q0 -= 24;
    }
  } else {
    // scalbn(z, -q0)
    let invScale = 1.0;
    if (q0 > 0) {
      for (let s = 0; s < q0; s++) invScale *= 0.5;
    } else if (q0 < 0) {
      for (let s = 0; s < -q0; s++) invScale *= 2.0;
    }
    z *= invScale;
    if (z >= TWO24) {
      const fw = _floor(TWON24 * z);
      _iq[jz] = (z - TWO24 * fw) | 0;
      jz += 1;
      q0 += 24;
      _iq[jz] = fw | 0;
    } else {
      _iq[jz] = z | 0;
    }
  }

  // Rebase floating numbers with 2^q0
  let fw = 1.0;
  if (q0 > 0) {
    // q0 can be negative or positive (up to ~60)
    for (let s = 0; s < q0; s++) fw *= 2.0;
  } else if (q0 < 0) {
    for (let s = 0; s < -q0; s++) fw *= 0.5;
  }
  for (let i = jz; i >= 0; i--) {
    _q[i] = fw * _iq[i];
    fw *= TWON24;
  }

  // Multiply by PIO2
  for (let i = jz; i >= 0; i--) {
    fw = 0.0;
    for (let k = 0; k <= jp && k <= jz - i; k++) {
      fw += PIO2[k] * _q[i + k];
    }
    _fq[jz - i] = fw;
  }

  switch (prec) {
    case 0:
      fw = 0.0;
      for (let i = jz; i >= 0; i--) fw += _fq[i];
      y[0] = ih === 0 ? fw : -fw;
      break;
    case 1:
    case 2: {
      fw = 0.0;
      for (let i = jz; i >= 0; i--) fw += _fq[i];
      y[0] = ih === 0 ? fw : -fw;
      fw = _fq[0] - fw;
      for (let i = 1; i <= jz; i++) fw += _fq[i];
      y[1] = ih === 0 ? fw : -fw;
      break;
    }
  }
  return n & 7;
}

function remPio2(x, y) {
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;

  if (ix <= 0x3fe921fb) {
    // |x| ~<= pi/4
    y[0] = x;
    y[1] = 0.0;
    return 0;
  }

  if (ix < 0x4002d97c) {
    // |x| < 3*pi/4
    if (hx > 0) {
      const z = x - PIO2_1;
      if (ix !== 0x3ff921fb) {
        y[0] = z - PIO2_1T;
        y[1] = z - y[0] - PIO2_1T;
      } else {
        const z2 = z - PIO2_2;
        y[0] = z2 - PIO2_2T;
        y[1] = z2 - y[0] - PIO2_2T;
      }
      return 1;
    } else {
      const z = x + PIO2_1;
      if (ix !== 0x3ff921fb) {
        y[0] = z + PIO2_1T;
        y[1] = z - y[0] + PIO2_1T;
      } else {
        const z2 = z + PIO2_2;
        y[0] = z2 + PIO2_2T;
        y[1] = z2 - y[0] + PIO2_2T;
      }
      return -1;
    }
  }

  if (ix <= 0x413921fb) {
    // |x| ~<= 2^19 * (pi/2)
    const t = _abs(x);
    let n = (t * INVPIO2 + 0.5) | 0;
    let fn = n * 1.0;
    let r = t - fn * PIO2_1;
    let w = fn * PIO2_1T;
    if (n < 32 && ix !== NPIO2_HW[n - 1]) {
      y[0] = r - w;
    } else {
      let j = ix >> 20;
      y[0] = r - w;
      let i = j - (hiWord(y[0]) >> 20);
      if (i > 16) {
        const t2 = r;
        w = fn * PIO2_2;
        r = t2 - w;
        w = fn * PIO2_2T - (t2 - r - w);
        y[0] = r - w;
        i = j - (hiWord(y[0]) >> 20);
        if (i > 49) {
          const t3 = r;
          w = fn * PIO2_3;
          r = t3 - w;
          w = fn * PIO2_3T - (t3 - r - w);
          y[0] = r - w;
        }
      }
    }
    y[1] = r - y[0] - w;
    if (hx < 0) {
      y[0] = -y[0];
      y[1] = -y[1];
      return -n;
    }
    return n;
  }

  // |x| > 2^19 * (pi/2)
  if (ix >= 0x7ff00000) {
    y[0] = x - x;
    y[1] = y[0];
    return 0;
  }

  const e0 = (ix >> 20) - 1046; // e0 = ilogb(x) - 23
  const z = fromWords(ix - (e0 << 20), loWord(x));
  let zcur = z;
  for (let i = 0; i < 2; i++) {
    _tx[i] = _floor(zcur);
    zcur = (zcur - _tx[i]) * TWO24;
  }
  _tx[2] = zcur;
  let nx = 3;
  while (_tx[nx - 1] === 0.0) nx--;
  let n = kernelRemPio2(_tx, y, e0, nx, 2);
  if (hx < 0) {
    y[0] = -y[0];
    y[1] = -y[1];
    return -n;
  }
  return n;
}

// --- Trig kernels ---

const S1 = -1.66666666666666324348e-1;
const S2 = 8.33333333332248946124e-3;
const S3 = -1.98412698298579493134e-4;
const S4 = 2.75573137070700676789e-6;
const S5 = -2.50507602534068634195e-8;
const S6 = 1.58969099521155010221e-10;

function kernelSin(x, y, iy) {
  const ix = hiWord(x) & 0x7fffffff;
  if (ix < 0x3e400000) {
    // |x| < 2^-27
    if ((x | 0) === 0) return x; // raise inexact if x != 0
  }
  const z = x * x;
  const v = z * x;
  const r = S2 + z * (S3 + z * (S4 + z * (S5 + z * S6)));
  if (iy === 0) {
    return x + v * (S1 + z * r);
  }
  return x - (z * (0.5 * y - v * r) - y - v * S1);
}

const C1 = 4.16666666666666019037e-2;
const C2 = -1.38888888888741095749e-3;
const C3 = 2.48015872894767294178e-5;
const C4 = -2.75573143513906633035e-7;
const C5 = 2.08757232129817482790e-9;
const C6 = -1.13596475577881948265e-11;

function kernelCos(x, y) {
  const ix = hiWord(x) & 0x7fffffff;
  if (ix < 0x3e400000) {
    if ((x | 0) === 0) return 1.0;
  }
  const z = x * x;
  const r = z * (C1 + z * (C2 + z * (C3 + z * (C4 + z * (C5 + z * C6)))));
  if (ix < 0x3fd33333) {
    // |x| < 0.3
    return 1.0 - (0.5 * z - (z * r - x * y));
  }
  const qx = ix > 0x3fe90000 ? 0.28125 : fromWords(ix - 0x00200000, 0);
  const hz = 0.5 * z - qx;
  const a = 1.0 - qx;
  return a - (hz - (z * r - x * y));
}

const PIO4 = 7.85398163397448278999e-1;
const PIO4LO = 3.06161699786838301793e-17;
const TAN_P = new Float64Array([
  3.33333333333334091986e-1,
  1.33333333333201242699e-1,
  5.39682539762260521377e-2,
  2.18694882948595424599e-2,
  8.86323982359930005737e-3,
  3.59207910759131235356e-3,
  1.45620945432529025516e-3,
  5.88041240820264096874e-4,
  2.46463134818469906812e-4,
  7.81794442939557092300e-5,
  7.14072491382608190305e-5,
  -1.85586374855275456654e-5,
  2.59073051863633712884e-5,
]);

function kernelTan(x, y, iy) {
  let hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  let z;
  if (ix < 0x3e300000) {
    // |x| < 2^-28
    if (((ix | loWord(x)) === 0)) return x; // +-0
    if (ix >= 0x00100000) {
      if ((x + 0.0) === x) {
        return iy === 1 ? x : -1.0 / x;
      }
    }
  }
  let xVal = x;
  let yVal = y;
  if (ix >= 0x3fe59428) {
    // |x| >= 0.6744
    if (hx < 0) {
      xVal = -xVal;
      yVal = -yVal;
    }
    z = PIO4 - xVal;
    const w = PIO4LO - yVal;
    xVal = z + w;
    yVal = 0.0;
  }
  z = xVal * xVal;
  const w = z * z;
  const r = TAN_P[1] + w * (TAN_P[3] + w * (TAN_P[5] + w * (TAN_P[7] + w * (TAN_P[9] + w * TAN_P[11]))));
  const v = z * (TAN_P[2] + w * (TAN_P[4] + w * (TAN_P[6] + w * (TAN_P[8] + w * (TAN_P[10] + w * TAN_P[12])))));
  const s = z * xVal;
  let rVal = yVal + z * (s * (r + v) + yVal) + s * TAN_P[0];
  let wVal = xVal + rVal;
  if (ix >= 0x3fe59428) {
    const vSign = iy * 1.0;
    const rFinal = (hx < 0 ? -1.0 : 1.0) * (vSign - 2.0 * (xVal - (wVal * wVal / (wVal + vSign) - rVal)));
    return rFinal;
  }
  if (iy === 1) {
    return wVal;
  }
  z = withLo(wVal, 0);
  const vRem = rVal - (z - xVal);
  const a0 = -1.0 / wVal;
  const a = withLo(a0, 0);
  const t = 1.0 + a * z;
  const s2 = a * vRem;
  return a + a0 * (t + s2);
}

function detSin(x) {
  x = +x;
  const ix = hiWord(x) & 0x7fffffff;
  if (ix <= 0x3fe921fb) {
    if (ix < 0x3e400000) {
      if (x === 0.0) return x;
    }
    return kernelSin(x, 0.0, 0);
  }
  if (ix >= 0x7ff00000) return x - x;
  const n = remPio2(x, _ty);
  switch (n & 3) {
    case 0: return kernelSin(_ty[0], _ty[1], 1);
    case 1: return kernelCos(_ty[0], _ty[1]);
    case 2: return -kernelSin(_ty[0], _ty[1], 1);
    default: return -kernelCos(_ty[0], _ty[1]);
  }
}

function detCos(x) {
  x = +x;
  const ix = hiWord(x) & 0x7fffffff;
  if (ix <= 0x3fe921fb) {
    if (ix < 0x3e46a09e) {
      if ((x | 0) === 0 || _abs(x) < 1.0) {
        if (ix < 0x3e400000) return 1.0;
      }
    }
    return kernelCos(x, 0.0);
  }
  if (ix >= 0x7ff00000) return x - x;
  const n = remPio2(x, _ty);
  switch (n & 3) {
    case 0: return kernelCos(_ty[0], _ty[1]);
    case 1: return -kernelSin(_ty[0], _ty[1], 1);
    case 2: return -kernelCos(_ty[0], _ty[1]);
    default: return kernelSin(_ty[0], _ty[1], 1);
  }
}

function detTan(x) {
  x = +x;
  const ix = hiWord(x) & 0x7fffffff;
  if (ix <= 0x3fe921fb) {
    if (x === 0.0) return x;
    return kernelTan(x, 0.0, 1);
  }
  if (ix >= 0x7ff00000) return x - x;
  const n = remPio2(x, _ty);
  return kernelTan(_ty[0], _ty[1], 1 - ((n & 1) << 1));
}

// --- Inverse trig: asin, acos, atan, atan2 ---

const ASIN_P0 = 1.66666666666666657415e-1;
const ASIN_P1 = -3.25565818622400915405e-1;
const ASIN_P2 = 2.01212532134862925881e-1;
const ASIN_P3 = -4.00555345006794114027e-2;
const ASIN_P4 = 7.91534994289814532176e-4;
const ASIN_P5 = 3.47933107596021167570e-5;
const ASIN_Q1 = -2.40339491173441421878e0;
const ASIN_Q2 = 2.02094576023350569471e0;
const ASIN_Q3 = -6.88283971605453293030e-1;
const ASIN_Q4 = 7.70381505559019352791e-2;

function detAsin(x) {
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  if (ix >= 0x3ff00000) {
    if (((ix - 0x3ff00000) | loWord(x)) === 0) {
      return x * PIO2_1 + x * PIO2_1T;
    }
    return (x - x) / (x - x);
  }
  if (ix < 0x3fe00000) {
    if (ix < 0x3e400000) {
      if (x === 0.0) return x;
      return x;
    }
    const t = x * x;
    const p = t * (ASIN_P0 + t * (ASIN_P1 + t * (ASIN_P2 + t * (ASIN_P3 + t * (ASIN_P4 + t * ASIN_P5)))));
    const q = 1.0 + t * (ASIN_Q1 + t * (ASIN_Q2 + t * (ASIN_Q3 + t * ASIN_Q4)));
    return x + x * (p / q);
  }
  const w = 1.0 - _abs(x);
  const t = w * 0.5;
  const p = t * (ASIN_P0 + t * (ASIN_P1 + t * (ASIN_P2 + t * (ASIN_P3 + t * (ASIN_P4 + t * ASIN_P5)))));
  const q = 1.0 + t * (ASIN_Q1 + t * (ASIN_Q2 + t * (ASIN_Q3 + t * ASIN_Q4)));
  const s = _sqrt(t);
  let r;
  if (ix >= 0x3fef3333) {
    const ww = p / q;
    r = PIO2_1 - (2.0 * (s + s * ww) - PIO2_1T);
  } else {
    const ww = withLo(s, 0);
    const c = (t - ww * ww) / (s + ww);
    const r0 = p / q;
    const p1 = 2.0 * s * r0 - (PIO2_1T - 2.0 * c);
    const q1 = PIO2_1 - 2.0 * ww;
    r = q1 - p1;
  }
  return hx > 0 ? r : -r;
}

function detAcos(x) {
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  if (ix >= 0x3ff00000) {
    if (((ix - 0x3ff00000) | loWord(x)) === 0) {
      if (hx > 0) return 0.0;
      return 2.0 * PIO2_1 + 2.0 * PIO2_1T;
    }
    return (x - x) / (x - x);
  }
  if (ix < 0x3fe00000) {
    if (ix <= 0x3c600000) return PIO2_1 + PIO2_1T;
    const z = x * x;
    const p = z * (ASIN_P0 + z * (ASIN_P1 + z * (ASIN_P2 + z * (ASIN_P3 + z * (ASIN_P4 + z * ASIN_P5)))));
    const q = 1.0 + z * (ASIN_Q1 + z * (ASIN_Q2 + z * (ASIN_Q3 + z * ASIN_Q4)));
    const r = p / q;
    return PIO2_1 - (x - (PIO2_1T - x * r));
  }
  if (hx < 0) {
    const z = (1.0 + x) * 0.5;
    const p = z * (ASIN_P0 + z * (ASIN_P1 + z * (ASIN_P2 + z * (ASIN_P3 + z * (ASIN_P4 + z * ASIN_P5)))));
    const q = 1.0 + z * (ASIN_Q1 + z * (ASIN_Q2 + z * (ASIN_Q3 + z * ASIN_Q4)));
    const s = _sqrt(z);
    const r = p / q;
    const w = r * s - PIO2_1T;
    return 2.0 * PIO2_1 - 2.0 * (s + w);
  }
  const z = (1.0 - x) * 0.5;
  const s = _sqrt(z);
  const df = withLo(s, 0);
  const c = (z - df * df) / (s + df);
  const p = z * (ASIN_P0 + z * (ASIN_P1 + z * (ASIN_P2 + z * (ASIN_P3 + z * (ASIN_P4 + z * ASIN_P5)))));
  const q = 1.0 + z * (ASIN_Q1 + z * (ASIN_Q2 + z * (ASIN_Q3 + z * ASIN_Q4)));
  const r = p / q;
  const w = r * s + c;
  return 2.0 * (df + w);
}

const ATAN_HI = [
  4.63647609000806093515e-1,
  7.85398163397448278999e-1,
  9.82793723247329054082e-1,
  1.57079632679489655800e0,
];
const ATAN_LO = [
  2.26987774529616870924e-17,
  3.06161699786838301793e-17,
  1.39033110312309984516e-17,
  6.12323399573676603587e-17,
];
const ATAN_T = [
  3.33333333333329318027e-1,
  -1.99999999998764832476e-1,
  1.42857142725034663711e-1,
  -1.11111104054623557880e-1,
  9.09088713343650656196e-2,
  -7.69187620504482999495e-2,
  6.66107313738753120669e-2,
  -5.83357013379057348645e-2,
  4.97687799461593236017e-2,
  -3.65315727442169155270e-2,
  1.62858201153657823623e-2,
];

function detAtan(x) {
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  if (ix >= 0x44100000) {
    // |x| >= 2^66
    if (ix > 0x7ff00000 || (ix === 0x7ff00000 && loWord(x) !== 0)) return x + x;
    return hx > 0 ? ATAN_HI[3] + ATAN_LO[3] : -ATAN_HI[3] - ATAN_LO[3];
  }
  let xVal = x;
  let id;
  if (ix < 0x3fdc0000) {
    // |x| < 0.4375
    if (ix < 0x3e200000) {
      // |x| < 2^-29
      if (x === 0.0) return x;
      return x;
    }
    id = -1;
  } else {
    xVal = _abs(xVal);
    if (ix < 0x3ff30000) {
      if (ix < 0x3fe60000) {
        id = 0;
        xVal = (2.0 * xVal - 1.0) / (2.0 + xVal);
      } else {
        id = 1;
        xVal = (xVal - 1.0) / (xVal + 1.0);
      }
    } else if (ix < 0x40038000) {
      id = 2;
      xVal = (xVal - 1.5) / (1.0 + 1.5 * xVal);
    } else {
      id = 3;
      xVal = -1.0 / xVal;
    }
  }
  const z = xVal * xVal;
  const w = z * z;
  const s1 = z * (ATAN_T[0] + w * (ATAN_T[2] + w * (ATAN_T[4] + w * (ATAN_T[6] + w * (ATAN_T[8] + w * ATAN_T[10])))));
  const s2 = w * (ATAN_T[1] + w * (ATAN_T[3] + w * (ATAN_T[5] + w * (ATAN_T[7] + w * ATAN_T[9]))));
  if (id < 0) return xVal - xVal * (s1 + s2);
  const zRes = ATAN_HI[id] - (xVal * (s1 + s2) - ATAN_LO[id] - xVal);
  return hx < 0 ? -zRes : zRes;
}

const PI_O_4 = 7.8539816339744827900e-1;
const PI_VAL = 3.1415926535897931160e0;
const PI_LO = 1.2246467991473531772e-16;

function detAtan2(y, x) {
  y = +y;
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  const lx = loWord(x);
  const hy = hiWord(y);
  const iy = hy & 0x7fffffff;
  const ly = loWord(y);

  if (((ix | ((lx | -lx) >>> 31)) > 0x7ff00000) ||
      ((iy | ((ly | -ly) >>> 31)) > 0x7ff00000)) {
    return x + y;
  }
  if ((hx - 0x3ff00000 | lx) === 0) return detAtan(y);
  const m = ((hy >> 31) & 1) | ((hx >> 30) & 2);

  if ((iy | ly) === 0) {
    switch (m) {
      case 0:
      case 1: return y;
      case 2: return PI_VAL + TINY_VAL;
      case 3: return -PI_VAL - TINY_VAL;
    }
  }
  if ((ix | lx) === 0) return hy < 0 ? -PIO2_1 - PIO2_1T : PIO2_1 + PIO2_1T;

  if (ix === 0x7ff00000) {
    if (iy === 0x7ff00000) {
      switch (m) {
        case 0: return PI_O_4 + TINY_VAL;
        case 1: return -PI_O_4 - TINY_VAL;
        case 2: return 3.0 * PI_O_4 + TINY_VAL;
        case 3: return -3.0 * PI_O_4 - TINY_VAL;
      }
    } else {
      switch (m) {
        case 0: return 0.0;
        case 1: return -0.0;
        case 2: return PI_VAL + TINY_VAL;
        case 3: return -PI_VAL - TINY_VAL;
      }
    }
  }
  if (iy === 0x7ff00000) return hy < 0 ? -PIO2_1 - PIO2_1T : PIO2_1 + PIO2_1T;

  let z;
  const k = (iy - ix) >> 20;
  if (k > 60) {
    z = PIO2_1 + PIO2_1T;
  } else if (hx < 0 && k < -60) {
    z = 0.0;
  } else {
    z = detAtan(_abs(y / x));
  }

  switch (m) {
    case 0: return z;
    case 1: return -z;
    case 2: return PI_VAL - (z - PI_LO);
    default: return (z - PI_LO) - PI_VAL;
  }
}

// --- Exponential & Logarithmic functions ---

const LN2_HI = 6.93147180369123816490e-1;
const LN2_LO = 1.90821492927058770002e-10;
const INVLN2 = 1.44269504088896338700e0;
const EXP_P1 = 1.66666666666666019037e-1;
const EXP_P2 = -2.77777777770155933842e-3;
const EXP_P3 = 6.61375632143793436117e-5;
const EXP_P4 = -1.65339022054652515390e-6;
const EXP_P5 = 4.13813679705723846039e-8;
const EXP_HALFN = [0.5, -0.5];
const EXP_LN2HI = [LN2_HI, -LN2_HI];
const EXP_LN2LO = [LN2_LO, -LN2_LO];
const O_THRESHOLD = 7.09782712893383973096e2;
const U_THRESHOLD = -7.45133219101941108420e2;
const TWOM1000 = 9.33263618503218878990e-302;

function scalbnPow2(x, k) {
  // Fast IEEE exponent scaling via bit manipulation for normal result; handles subnormals cleanly
  if (k === 0 || x === 0.0) return x;
  let kk = k;
  let y = x;
  while (kk > 1023) {
    y *= 8.98846567431158e307; // 2^1023
    kk -= 1023;
    if (y === HUGE_VAL || y === -HUGE_VAL) return y;
  }
  while (kk < -1022) {
    y *= 2.2250738585072014e-308; // 2^-1022
    kk += 1022;
    if (y === 0.0) return y;
  }
  return y * fromWords((0x3ff + kk) << 20, 0);
}

function detExp(x) {
  x = +x;
  const hx = hiWord(x);
  const xsb = (hx >>> 31) & 1;
  const ix = hx & 0x7fffffff;

  if (ix >= 0x7ff00000) {
    if (ix === 0x7ff00000 && loWord(x) === 0) {
      return xsb === 0 ? x : 0.0;
    }
    return x + x;
  }
  if (x > O_THRESHOLD) return HUGE_VAL;
  if (x < U_THRESHOLD) return 0.0;

  let k = 0;
  let hi = 0.0;
  let lo = 0.0;
  let xVal = x;

  if (ix > 0x3fd62e42) {
    // |x| > 0.5 ln2
    if (ix < 0x3ff0a2b2) {
      hi = xVal - EXP_LN2HI[xsb];
      lo = EXP_LN2LO[xsb];
      k = 1 - xsb - xsb;
    } else {
      k = (INVLN2 * xVal + EXP_HALFN[xsb]) | 0;
      const t = k * 1.0;
      hi = xVal - t * LN2_HI;
      lo = t * LN2_LO;
    }
    xVal = hi - lo;
  } else if (ix < 0x3e300000) {
    return 1.0 + xVal;
  } else {
    k = 0;
  }

  const t = xVal * xVal;
  const c = xVal - t * (EXP_P1 + t * (EXP_P2 + t * (EXP_P3 + t * (EXP_P4 + t * EXP_P5))));
  let y;
  if (k === 0) {
    return 1.0 - ((xVal * c) / (c - 2.0) - xVal);
  }
  y = 1.0 - ((lo - (xVal * c) / (2.0 - c)) - hi);
  if (k >= -1021) {
    return withHi(y, hiWord(y) + (k << 20));
  }
  return withHi(y, hiWord(y) + ((k + 1000) << 20)) * TWOM1000;
}

const Q1 = -3.33333333333331316428e-2;
const Q2 = 1.58730158725481460165e-3;
const Q3 = -7.93650757867487942473e-5;
const Q4 = 4.00821782732936239552e-6;
const Q5 = -2.01099218183624371326e-7;

function detExpm1(x) {
  x = +x;
  let hx = hiWord(x);
  const xsb = hx & 0x80000000;
  const y0 = _abs(x);
  hx &= 0x7fffffff;

  if (hx >= 0x4043687a) {
    // |x| >= 56*ln2
    if (hx >= 0x40862e42) {
      if (hx >= 0x7ff00000) {
        if (((hx & 0xfffff) | loWord(x)) !== 0) return x + x;
        return xsb === 0 ? x : -1.0;
      }
      if (x > O_THRESHOLD) return HUGE_VAL;
    }
    if (xsb !== 0) return -1.0;
  }

  let k;
  let hi;
  let lo;
  let c = 0.0;
  let xVal = x;

  if (hx > 0x3fd62e42) {
    if (hx < 0x3ff0a2b2) {
      if (xsb === 0) {
        hi = xVal - LN2_HI;
        lo = LN2_LO;
        k = 1;
      } else {
        hi = xVal + LN2_HI;
        lo = -LN2_LO;
        k = -1;
      }
    } else {
      k = (INVLN2 * xVal + (xsb === 0 ? 0.5 : -0.5)) | 0;
      const t = k * 1.0;
      hi = xVal - t * LN2_HI;
      lo = t * LN2_LO;
    }
    xVal = hi - lo;
    c = (hi - xVal) - lo;
  } else if (hx < 0x3c900000) {
    return x;
  } else {
    k = 0;
  }

  const hfx = 0.5 * xVal;
  const hxs = xVal * hfx;
  const r1 = 1.0 + hxs * (Q1 + hxs * (Q2 + hxs * (Q3 + hxs * (Q4 + hxs * Q5))));
  let t = 3.0 - r1 * hfx;
  let e = hxs * ((r1 - t) / (6.0 - xVal * t));

  if (k !== 0) {
    e = xVal * (e - c) - c;
    e -= hxs;
    if (k === -1) return 0.5 * (xVal - e) - 0.5;
    if (k === 1) {
      if (xVal < -0.25) return -2.0 * (e - (xVal + 0.5));
      return 1.0 + 2.0 * (xVal - e);
    }
    if (k <= -2 || k > 56) {
      let y = 1.0 - (e - xVal);
      if (k === 1024) y = y * 2.0 * 8.98846567431158e307;
      else y = withHi(y, hiWord(y) + (k << 20));
      return y - 1.0;
    }
    t = 1.0;
    if (k < 20) {
      t = withHi(t, 0x3ff00000 - (0x200000 >> k));
      let y = t - (e - xVal);
      return withHi(y, hiWord(y) + (k << 20));
    }
    t = withHi(t, (0x3ff - k) << 20);
    let y = xVal - (e + t);
    y += 1.0;
    return withHi(y, hiWord(y) + (k << 20));
  }
  return xVal - (xVal * e - hxs);
}

const Lg1 = 6.666666666666735130e-1;
const Lg2 = 3.999999999940941908e-1;
const Lg3 = 2.857142874366239149e-1;
const Lg4 = 2.222219843214978396e-1;
const Lg5 = 1.818357216161805012e-1;
const Lg6 = 1.531383769920937332e-1;
const Lg7 = 1.479819860511658591e-1;

function detLog(x) {
  x = +x;
  let hx = hiWord(x);
  const lx = loWord(x);
  let k = 0;

  if (hx < 0x00100000) {
    if (((hx & 0x7fffffff) | lx) === 0) return -HUGE_VAL;
    if (hx < 0) return (x - x) / 0.0;
    k -= 54;
    x *= TWO54;
    hx = hiWord(x);
  }
  if (hx >= 0x7ff00000) return x + x;
  k += (hx >> 20) - 1023;
  hx &= 0x000fffff;
  const i = (hx + 0x95f64) & 0x100000;
  x = withHi(x, hx | (i ^ 0x3ff00000));
  k += i >> 20;
  const f = x - 1.0;
  if ((0x000fffff & (2 + hx)) < 3) {
    if (f === 0.0) {
      if (k === 0) return 0.0;
      const dk = k * 1.0;
      return dk * LN2_HI + dk * LN2_LO;
    }
    const R = f * f * (0.5 - 0.33333333333333333 * f);
    if (k === 0) return f - R;
    const dk = k * 1.0;
    return dk * LN2_HI - (R - dk * LN2_LO - f);
  }
  const s = f / (2.0 + f);
  const dk = k * 1.0;
  const z = s * s;
  const i2 = hx - 0x6147a;
  const w = z * z;
  const j = 0x6b851 - hx;
  const t1 = w * (Lg2 + w * (Lg4 + w * Lg6));
  const t2 = z * (Lg1 + w * (Lg3 + w * (Lg5 + w * Lg7)));
  const R = t2 + t1;
  if ((i2 | j) > 0) {
    const hfsq = 0.5 * f * f;
    if (k === 0) return f - (hfsq - s * (hfsq + R));
    return dk * LN2_HI - (hfsq - (s * (hfsq + R) + dk * LN2_LO) - f);
  }
  if (k === 0) return f - s * (f - R);
  return dk * LN2_HI - ((s * (f - R) - dk * LN2_LO) - f);
}

const Lp1 = 6.666666666666735130e-1;
const Lp2 = 3.999999999940941908e-1;
const Lp3 = 2.857142874366239149e-1;
const Lp4 = 2.222219843214978396e-1;
const Lp5 = 1.818357216161805012e-1;
const Lp6 = 1.531383769920937332e-1;
const Lp7 = 1.479819860511658591e-1;

function detLog1p(x) {
  x = +x;
  let hx = hiWord(x);
  const ax = hx & 0x7fffffff;
  let k = 1;
  let c = 0.0;
  let f = x;
  let hu = 0;

  if (hx < 0x3fda827a) {
    // x < 0.41422
    if (ax >= 0x3ff00000) {
      if (x === -1.0) return -HUGE_VAL;
      return (x - x) / (x - x);
    }
    if (ax < 0x3e200000) {
      if (x === 0.0) return x;
      if (ax < 0x3c900000) return x;
      return x - x * x * 0.5;
    }
    if (hx > 0 || hx <= -1076707645 /* (int)0xbfd2bec3 */) {
      k = 0;
      f = x;
      hu = 1;
    }
  }
  if (hx >= 0x7ff00000) return x + x;
  if (k !== 0) {
    let u;
    if (hx < 0x43400000) {
      u = 1.0 + x;
      hu = hiWord(u);
      k = (hu >> 20) - 1023;
      c = k > 0 ? 1.0 - (u - x) : x - (u - 1.0);
      c /= u;
    } else {
      u = x;
      hu = hiWord(u);
      k = (hu >> 20) - 1023;
      c = 0.0;
    }
    hu &= 0x000fffff;
    if (hu < 0x6a09e) {
      u = withHi(u, hu | 0x3ff00000);
    } else {
      k += 1;
      u = withHi(u, hu | 0x3fe00000);
      hu = (0x00100000 - hu) >> 2;
    }
    f = u - 1.0;
  }
  const hfsq = 0.5 * f * f;
  if (hu === 0) {
    if (f === 0.0) {
      if (k === 0) return 0.0;
      const dk = k * 1.0;
      return dk * LN2_HI + dk * LN2_LO + c;
    }
    const R = hfsq * (1.0 - 0.66666666666666666 * f);
    if (k === 0) return f - R;
    const dk = k * 1.0;
    return dk * LN2_HI - ((R - (dk * LN2_LO + c)) - f);
  }
  const s = f / (2.0 + f);
  const z = s * s;
  const R = z * (Lp1 + z * (Lp2 + z * (Lp3 + z * (Lp4 + z * (Lp5 + z * (Lp6 + z * Lp7))))));
  if (k === 0) {
    const fHi = withLo(f, 0);
    const fLo = f - fHi;
    const hfsqHi = 0.5 * fHi * fHi;
    const hfsqLo = 0.5 * fLo * (f + fHi);
    return f - (hfsqHi - (s * (hfsqHi + hfsqLo + R) - hfsqLo));
  }
  const dk = k * 1.0;
  return dk * LN2_HI - ((hfsq - (s * (hfsq + R) + (dk * LN2_LO + c))) - f);
}

const IVLN2HI = 1.44269504072144627571e0;
const IVLN2LO = 1.67517131648865118353e-10;

function detLog2(x) {
  x = +x;
  let hx = hiWord(x);
  const lx = loWord(x);
  let k = 0;

  if (hx < 0x00100000) {
    if (((hx & 0x7fffffff) | lx) === 0) return -HUGE_VAL;
    if (hx < 0) return (x - x) / 0.0;
    k -= 54;
    x *= TWO54;
    hx = hiWord(x);
  }
  if (hx >= 0x7ff00000) return x + x;
  if (hx === 0x3ff00000 && lx === 0) return 0.0;
  k += (hx >> 20) - 1023;
  hx &= 0x000fffff;
  const i = (hx + 0x95f64) & 0x100000;
  x = withHi(x, hx | (i ^ 0x3ff00000));
  k += i >> 20;
  const f = x - 1.0;
  const hfsq = 0.5 * f * f;
  const s = f / (2.0 + f);
  const z = s * s;
  const w = z * z;
  const t1 = w * (Lg2 + w * (Lg4 + w * Lg6));
  const t2 = z * (Lg1 + w * (Lg3 + w * (Lg5 + w * Lg7)));
  const R = t2 + t1;
  const valHi = withLo(f - hfsq, 0);
  const valLo = f - valHi - hfsq + s * (hfsq + R);
  const fHi = valHi * IVLN2HI;
  const fLo = (valLo + valHi) * IVLN2LO + valLo * IVLN2HI;
  const t = k * 1.0;
  return t + fHi + fLo;
}

const IVLN10HI = 4.34294481878168880939e-1;
const IVLN10LO = 2.50829467116452752298e-11;
const LOG10_2HI = 3.01029995663611771306e-1;
const LOG10_2LO = 3.69423907715893078616e-13;

function detLog10(x) {
  x = +x;
  let hx = hiWord(x);
  const lx = loWord(x);
  let k = 0;

  if (hx < 0x00100000) {
    if (((hx & 0x7fffffff) | lx) === 0) return -HUGE_VAL;
    if (hx < 0) return (x - x) / 0.0;
    k -= 54;
    x *= TWO54;
    hx = hiWord(x);
  }
  if (hx >= 0x7ff00000) return x + x;
  if (hx === 0x3ff00000 && lx === 0) return 0.0;
  k += (hx >> 20) - 1023;
  hx &= 0x000fffff;
  const i = (hx + 0x95f64) & 0x100000;
  x = withHi(x, hx | (i ^ 0x3ff00000));
  k += i >> 20;
  const f = x - 1.0;
  const hfsq = 0.5 * f * f;
  const s = f / (2.0 + f);
  const z = s * s;
  const w = z * z;
  const t1 = w * (Lg2 + w * (Lg4 + w * Lg6));
  const t2 = z * (Lg1 + w * (Lg3 + w * (Lg5 + w * Lg7)));
  const R = t2 + t1;
  const valHi = withLo(f - hfsq, 0);
  const valLo = f - valHi - hfsq + s * (hfsq + R);
  const dk = k * 1.0;
  const y = dk * LOG10_2LO + (valLo + valHi) * IVLN10LO + valLo * IVLN10HI;
  const w1 = dk * LOG10_2HI;
  const hi = valHi * IVLN10HI;
  return w1 + hi + y;
}

// --- Power, Hypot, Cube Root ---

const BP = [1.0, 1.5];
const DP_H = [0.0, 5.84962487220764160156e-1];
const DP_L = [0.0, 1.35003920212974897128e-8];
const POW_L1 = 5.99999999999994648725e-1;
const POW_L2 = 4.28571428578550184252e-1;
const POW_L3 = 3.33333329818377432918e-1;
const POW_L4 = 2.72728123808534006489e-1;
const POW_L5 = 2.30660745775561754067e-1;
const POW_L6 = 2.06975017800338417784e-1;
const POW_P1 = 1.66666666666666019037e-1;
const POW_P2 = -2.77777777770155933842e-3;
const POW_P3 = 6.61375632143793436117e-5;
const POW_P4 = -1.65339022054652515390e-6;
const POW_P5 = 4.13813679705723846039e-8;
const LG2 = 6.93147180559945286227e-1;
const LG2_H = 6.93147182464599609375e-1;
const LG2_L = -1.90465429995776804525e-9;
const OVT = 8.0085662595372944372e-17;
const CP = 9.61796693925975554329e-1;
const CP_H = 9.61796700954437255859e-1;
const CP_L = -7.02846165095275826516e-9;
const IVLN2 = 1.44269504088896338700e0;
const IVLN2_H = 1.44269502162933349609e0;
const IVLN2_L = 1.92596299112661746887e-8;

function detPow(x, y) {
  x = +x;
  y = +y;
  const hx = hiWord(x);
  const lx = loWord(x);
  const hy = hiWord(y);
  const ly = loWord(y);
  let ix = hx & 0x7fffffff;
  const iy = hy & 0x7fffffff;

  // y == 0: pow(x, +-0) is 1.0 even for NaN in ECMAScript
  if ((iy | ly) === 0) return 1.0;

  // NaN checks (ECMAScript: pow(1, NaN) is NaN, handled here)
  if (ix > 0x7ff00000 || (ix === 0x7ff00000 && lx !== 0) ||
      iy > 0x7ff00000 || (iy === 0x7ff00000 && ly !== 0)) {
    return x + y;
  }

  // Determine if y is an odd integer when x < 0
  let yisint = 0;
  if (hx < 0) {
    if (iy >= 0x43400000) {
      yisint = 2; // even
    } else if (iy >= 0x3ff00000) {
      const k = (iy >> 20) - 0x3ff;
      if (k > 20) {
        const j = ly >>> (52 - k);
        if ((j << (52 - k)) === ly) yisint = 2 - (j & 1);
      } else if (ly === 0) {
        const j = iy >> (20 - k);
        if ((j << (20 - k)) === iy) yisint = 2 - (j & 1);
      }
    }
  }

  // Special values of y: +-Inf
  if (ly === 0 && iy === 0x7ff00000) {
    if (((ix - 0x3ff00000) | lx) === 0) {
      // ECMAScript: Math.pow(+-1, +-Inf) is NaN
      return (x - x) / (x - x);
    }
    if (ix >= 0x3ff00000) return hy >= 0 ? HUGE_VAL : 0.0;
    return hy < 0 ? HUGE_VAL : 0.0;
  }
  if (iy === 0x3ff00000 && ly === 0) {
    return hy < 0 ? 1.0 / x : x;
  }
  if (hy === 0x40000000 && ly === 0) return x * x;
  if (hy === 0x3fe00000 && ly === 0) {
    if (hx >= 0) return _sqrt(x);
  }

  let ax = _abs(x);

  // Special values of x: +-0, +-Inf, -1
  if (lx === 0 && (ix === 0x7ff00000 || ix === 0 || ix === 0x3ff00000)) {
    let z = ax;
    if (hy < 0) z = 1.0 / z;
    if (hx < 0) {
      if (((ix - 0x3ff00000) | yisint) === 0) {
        z = (z - z) / (z - z);
      } else if (yisint === 1) {
        z = -z;
      }
    }
    return z;
  }

  let n = (hx >>> 31) + 1; // +1 if x >= 0, +2 if x < 0... wait:
  // s = (hx < 0) ? -1 : 1
  let s = 1.0;
  if (hx < 0) {
    if (yisint === 0) return (x - x) / (x - x);
    if (yisint === 1) s = -1.0;
  }

  // |y| > 2^31
  if (iy > 0x41e00000) {
    if (iy > 0x43f00000) {
      if (ix <= 0x3fefffff) return hy < 0 ? HUGE_VAL : 0.0;
      if (ix >= 0x3ff00000) return hy > 0 ? HUGE_VAL : 0.0;
    }
    if (ix < 0x3fefffff) return hy < 0 ? s * HUGE_VAL : s * 0.0;
    if (ix > 0x3ff00000) return hy > 0 ? s * HUGE_VAL : s * 0.0;
    const t = ax - 1.0;
    const w = t * t * (0.5 - t * (0.3333333333333333333333 - t * 0.25));
    const u = IVLN2_H * t;
    const v = t * IVLN2_L - w * IVLN2;
    const t1 = withLo(u + v, 0);
    const t2 = v - (t1 - u);
    // Continue to p_h, p_l -> z = s * exp(p_h + p_l)
    const pH = withLo(y * t1, 0);
    const pL = y * t2 + (t1 * y - pH);
    const j2 = hiWord(pH);
    if (j2 > 0x40900000) return s * HUGE_VAL;
    if (j2 < -1064304640) return s * 0.0;
    return s * detExp(pH + pL);
  }

  // |y| <= 2^31
  let nExp = 0;
  if (ix < 0x00100000) {
    ax *= TWO53;
    nExp -= 53;
    ix = hiWord(ax);
  }
  nExp += (ix >> 20) - 0x3ff;
  const j = ix & 0x000fffff;
  ix = j | 0x3ff00000;
  let k;
  if (j <= 0x3988e) {
    k = 0;
  } else if (j < 0xbb67a) {
    k = 1;
  } else {
    k = 0;
    nExp += 1;
    ix -= 0x00100000;
  }
  ax = withHi(ax, ix);

  const u = ax - BP[k];
  const v = 1.0 / (ax + BP[k]);
  const ss = u * v;
  const ssH = withLo(ss, 0);
  const tH = withHi(0.0, ((ix >> 1) | 0x20000000) + 0x00080000 + (k << 18));
  const tL = ax - (tH - BP[k]);
  const ssL = v * ((u - ssH * tH) - ssH * tL);

  const s2 = ss * ss;
  const s2H = withLo(ssH * ssH, 0);
  const s2L = (ss + ssH) * ssL + (ssH * ssH - s2H);
  const r = s2 * s2 * (POW_L1 + s2 * (POW_L2 + s2 * (POW_L3 + s2 * (POW_L4 + s2 * (POW_L5 + s2 * POW_L6))))) + s2L;

  let t1 = withLo(3.0 + s2H + r, 0);
  let t2 = r - (t1 - 3.0 - s2H);
  const u2 = ssH * t1;
  const v2 = ssL * t1 + t2 * ss;
  let pH = withLo(u2 + v2, 0);
  let pL = v2 - (pH - u2);
  let zH = CP_H * pH;
  let zL = CP_L * pH + pL * CP + DP_L[k];

  const t = nExp * 1.0;
  t1 = withLo(zH + zL + DP_H[k] + t, 0);
  t2 = zL - (t1 - t - DP_H[k] - zH);

  // Compute y * (t1 + t2) = pH + pL
  const y1 = withLo(y, 0);
  pL = (y - y1) * t1 + y * t2;
  pH = y1 * t1;
  let z = pL + pH;
  const jhi = hiWord(z);
  const jlo = loWord(z);
  if (jhi >= 0x40900000) {
    if (((jhi - 0x40900000) | jlo) !== 0) return s * HUGE_VAL;
    if (pL + OVT > z - pH) return s * HUGE_VAL;
  } else if ((jhi & 0x7fffffff) >= 0x4090cc00) {
    if (jhi < 0) {
      if ((jhi >>> 0) > 0xc090cc00) return s * 0.0;
      if (((jhi >>> 0) === 0xc090cc00) && jlo !== 0) return s * 0.0;
      if (pL <= z - pH) return s * 0.0;
    }
  }

  const i = jhi & 0x7fffffff;
  let kExp = (i >> 20) - 0x3ff;
  let nInt = 0;
  if (i > 0x3fe00000) {
    nInt = jhi + (0x00100000 >> (kExp + 1));
    kExp = ((nInt & 0x7fffffff) >> 20) - 0x3ff;
    const tInt = withHi(0.0, nInt & ~(0x000fffff >> kExp));
    nInt = ((nInt & 0x000fffff) | 0x00100000) >> (20 - kExp);
    if (jhi < 0) nInt = -nInt;
    pH -= tInt;
  }
  const tSum = pL + pH;
  const tSumH = withLo(tSum, 0);
  const uFinal = tSumH * LG2_H;
  const vFinal = (pL - (tSumH - pH)) * LG2 + tSumH * LG2_L;
  z = uFinal + vFinal;
  const wFinal = vFinal - (z - uFinal);
  const t3 = z * z;
  const t4 = z - t3 * (POW_P1 + t3 * (POW_P2 + t3 * (POW_P3 + t3 * (POW_P4 + t3 * POW_P5))));
  const rFinal = (z * t4) / (t4 - 2.0) - (wFinal + z * wFinal);
  z = 1.0 - (rFinal - z);
  let jRes = hiWord(z) + (nInt << 20);
  if ((jRes >> 20) <= 0) {
    z = scalbnPow2(z, nInt);
  } else {
    z = withHi(z, jRes);
  }
  return s * z;
}

function hypot2(x, y) {
  let a = _abs(+x);
  let b = _abs(+y);
  let ha = hiWord(a);
  let hb = hiWord(b);
  if (ha === 0x7ff00000 && loWord(a) === 0) return a;
  if (hb === 0x7ff00000 && loWord(b) === 0) return b;
  if (ha >= 0x7ff00000 || hb >= 0x7ff00000) return a + b;
  if (hb > ha) {
    const tmp = a;
    a = b;
    b = tmp;
    const th = ha;
    ha = hb;
    hb = th;
  }
  if ((ha - hb) > 0x03c00000) return a + b; // x/y > 2^60
  let k = 0;
  if (ha > 0x5f300000) {
    if (ha >= 0x7ff00000) {
      let w = a + b;
      if ((ha & 0xfffff) === 0 && loWord(a) === 0) w = a;
      if ((hb & 0xfffff) === 0 && loWord(b) === 0) w = b;
      return w;
    }
    ha -= 0x25800000;
    hb -= 0x25800000;
    k += 600;
    a = withHi(a, ha);
    b = withHi(b, hb);
  }
  if (hb < 0x20b00000) {
    if (hb <= 0x000fffff) {
      if ((hb | loWord(b)) === 0) return a;
      const t1 = withHi(0.0, 0x7fd00000); // 2^1022
      b *= t1;
      a *= t1;
      k -= 1022;
    } else {
      ha += 0x25800000;
      hb += 0x25800000;
      k -= 600;
      a = withHi(a, ha);
      b = withHi(b, hb);
    }
  }
  let w = a - b;
  if (w > b) {
    const t1 = withLo(a, 0);
    const t2 = a - t1;
    w = _sqrt(t1 * t1 - (b * (-b) - t2 * (a + t1)));
  } else {
    a = a + a;
    const y1 = withLo(b, 0);
    const y2 = b - y1;
    const t1 = withLo(a, 0);
    const t2 = a - t1;
    w = _sqrt(t1 * y1 - (w * (-w) - (t1 * y2 + t2 * b)));
  }
  if (k !== 0) return scalbnPow2(w, k);
  return w;
}

function detHypot() {
  const n = arguments.length;
  if (n === 0) return 0.0;
  if (n === 1) return _abs(+arguments[0]);
  if (n === 2) return hypot2(arguments[0], arguments[1]);
  let maxVal = 0.0;
  let hasNaN = false;
  for (let i = 0; i < n; i++) {
    const v = _abs(+arguments[i]);
    if (v === HUGE_VAL) return HUGE_VAL;
    if (v !== v) hasNaN = true;
    else if (v > maxVal) maxVal = v;
  }
  if (hasNaN) return 0.0 / 0.0;
  if (maxVal === 0.0) return 0.0;
  // Scale by exact power of 2 near maxVal
  const exp = (hiWord(maxVal) >> 20) - 1023;
  const invScale = exp;
  let sum = 0.0;
  let comp = 0.0;
  for (let i = 0; i < n; i++) {
    const s = scalbnPow2(+arguments[i], -invScale);
    const sq = s * s;
    const y = sq - comp;
    const t = sum + y;
    comp = (t - sum) - y;
    sum = t;
  }
  return scalbnPow2(_sqrt(sum), invScale);
}

const B1 = 715094163;
const B2 = 696219795;
const CBRT_C = 5.42857142857142815906e-1;
const CBRT_D = -7.05306122448979611050e-1;
const CBRT_E = 1.41428571428571436819e0;
const CBRT_F = 1.60714285714285720630e0;
const CBRT_G = 3.57142857142857150787e-1;

function detCbrt(x) {
  x = +x;
  let hx = hiWord(x);
  const sign = hx & 0x80000000;
  hx ^= sign;
  if (hx >= 0x7ff00000) return x + x;
  if ((hx | loWord(x)) === 0) return x;
  x = withHi(x, hx);
  let t = 0.0;
  if (hx < 0x00100000) {
    t = TWO54;
    t *= x;
    t = withHi(t, (hiWord(t) / 3 | 0) + B2);
  } else {
    t = withHi(t, (hx / 3 | 0) + B1);
  }
  const r = t * t / x;
  const s = CBRT_C + r * t;
  t *= CBRT_G + CBRT_F / (s + CBRT_E + CBRT_D / s);
  t = withLo(t, 0);
  const s2 = t * t;
  const r2 = x / s2;
  const w = t + t;
  const r3 = (r2 - t) / (w + r2);
  t = t + t * r3;
  return withHi(t, hiWord(t) | sign);
}

// --- Hyperbolic & inverse hyperbolic ---

function detSinh(x) {
  x = +x;
  const jx = hiWord(x);
  const ix = jx & 0x7fffffff;
  if (ix >= 0x7ff00000) return x + x;
  const h = jx < 0 ? -0.5 : 0.5;
  if (ix < 0x40360000) {
    if (ix < 0x3e300000) {
      if (x === 0.0) return x;
      return x;
    }
    const t = detExpm1(_abs(x));
    if (ix < 0x3ff00000) return h * (2.0 * t - t * t / (t + 1.0));
    return h * (t + t / (t + 1.0));
  }
  if (ix < 0x40862e42) return h * detExp(_abs(x));
  if (ix <= 0x408633ce) {
    const w = detExp(0.5 * _abs(x));
    const t = h * w;
    return t * w;
  }
  return x * HUGE_VAL;
}

function detCosh(x) {
  x = +x;
  const ix = hiWord(x) & 0x7fffffff;
  if (ix >= 0x7ff00000) return x * x;
  if (ix < 0x3fd62e43) {
    const t = detExpm1(_abs(x));
    const w = 1.0 + t;
    if (ix < 0x3c800000) return w;
    return 1.0 + (t * t) / (w + w);
  }
  if (ix < 0x40360000) {
    const t = detExp(_abs(x));
    return 0.5 * t + 0.5 / t;
  }
  if (ix < 0x40862e42) return 0.5 * detExp(_abs(x));
  if (ix <= 0x408633ce) {
    const w = detExp(0.5 * _abs(x));
    const t = 0.5 * w;
    return t * w;
  }
  return HUGE_VAL * HUGE_VAL;
}

function detTanh(x) {
  x = +x;
  const jx = hiWord(x);
  const ix = jx & 0x7fffffff;
  if (ix >= 0x7ff00000) {
    if (jx >= 0) return 1.0 / x + 1.0;
    return 1.0 / x - 1.0;
  }
  let z;
  if (ix < 0x40360000) {
    if (ix < 0x3c800000) return x * (1.0 + x);
    if (ix >= 0x3ff00000) {
      const t = detExpm1(2.0 * _abs(x));
      z = 1.0 - 2.0 / (t + 2.0);
    } else if (ix >= 0x3fd00000) {
      // Compute exp(2 * |x|) as hi + lo so (e - 1) / (e + 1) stays within 1 ulp
      const ax2 = 2.0 * _abs(x);
      const k = (INVLN2 * ax2 + 0.5) | 0;
      const tk = k * 1.0;
      const hi = ax2 - tk * LN2_HI;
      const lo = tk * LN2_LO;
      const xr = hi - lo;
      const xt = xr * xr;
      const xc = xr - xt * (EXP_P1 + xt * (EXP_P2 + xt * (EXP_P3 + xt * (EXP_P4 + xt * EXP_P5))));
      const r = (lo - (xr * xc) / (2.0 - xc)) - hi;
      const yHi = withLo(1.0 - r, 0);
      const yLo = (1.0 - yHi) - r;
      const eHi = scalbnPow2(yHi, k);
      const eLo = scalbnPow2(yLo, k);
      z = ((eHi - 1.0) + eLo) / ((eHi + 1.0) + eLo);
    } else {
      const t = detExpm1(-2.0 * _abs(x));
      z = -t / (t + 2.0);
    }
  } else {
    z = 1.0 - TINY_VAL;
  }
  return jx >= 0 ? z : -z;
}

function detAsinh(x) {
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  if (ix >= 0x7ff00000) return x + x;
  if (ix < 0x3e300000) {
    if (x === 0.0) return x;
    return x;
  }
  let w;
  if (ix > 0x41b00000) {
    w = detLog(_abs(x)) + LN2_HI + LN2_LO;
  } else if (ix > 0x40000000) {
    const t = _abs(x);
    w = detLog(2.0 * t + 1.0 / (_sqrt(x * x + 1.0) + t));
  } else {
    const t = x * x;
    w = detLog1p(_abs(x) + t / (1.0 + _sqrt(1.0 + t)));
  }
  return hx > 0 ? w : -w;
}

function detAcosh(x) {
  x = +x;
  const hx = hiWord(x);
  if (hx < 0x3ff00000) return (x - x) / (x - x);
  if (hx >= 0x41b00000) {
    if (hx >= 0x7ff00000) return x + x;
    return detLog(x) + LN2_HI + LN2_LO;
  }
  if (((hx - 0x3ff00000) | loWord(x)) === 0) return 0.0;
  if (hx > 0x40000000) {
    const t = x * x;
    return detLog(2.0 * x - 1.0 / (x + _sqrt(t - 1.0)));
  }
  const t = x - 1.0;
  return detLog1p(t + _sqrt(2.0 * t + t * t));
}

function detAtanh(x) {
  x = +x;
  const hx = hiWord(x);
  const ix = hx & 0x7fffffff;
  if (ix > 0x3ff00000) return (x - x) / (x - x);
  if (ix === 0x3ff00000 && loWord(x) !== 0) return (x - x) / (x - x);
  if (ix === 0x3ff00000) return x / 0.0;
  if (ix < 0x3e300000) {
    if (x === 0.0) return x;
    return x;
  }
  const ax = _abs(x);
  let t;
  if (ix < 0x3fe00000) {
    const a2 = ax + ax;
    t = 0.5 * detLog1p(a2 + a2 * ax / (1.0 - ax));
  } else {
    t = 0.5 * detLog1p((ax + ax) / (1.0 - ax));
  }
  return hx >= 0 ? t : -t;
}

export const DET_MATH = {
  sin: detSin,
  cos: detCos,
  tan: detTan,
  asin: detAsin,
  acos: detAcos,
  atan: detAtan,
  atan2: detAtan2,
  exp: detExp,
  expm1: detExpm1,
  log: detLog,
  log1p: detLog1p,
  log2: detLog2,
  log10: detLog10,
  pow: detPow,
  hypot: detHypot,
  cbrt: detCbrt,
  sinh: detSinh,
  cosh: detCosh,
  tanh: detTanh,
  asinh: detAsinh,
  acosh: detAcosh,
  atanh: detAtanh,
};

let installed = false;

export function installDetMath() {
  if (installed) return;
  for (const [name, fn] of Object.entries(DET_MATH)) {
    Math[name] = fn;
  }
  installed = true;
}

installDetMath();
