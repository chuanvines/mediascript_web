// Streaming executor for deferred video/gif filter chains and vegaswave warps.
//
// Reads a spec file describing a sequence of FFmpeg video filter fragments ("ff")
// and vegaswave stages ("vw") and applies them to an existing PNG frame sequence
// without round-tripping intermediate PNGs between steps. Consecutive "ff" steps
// are fused into one FFmpeg filtergraph; consecutive "vw" steps run together per
// frame in memory, and FFmpeg pipes connect everything with backpressure.
//
// Spec format (UTF-8 text, one field per line for the header, then tab-separated ops):
//   line 1: input directory containing frame_000001.png ...
//   line 2: output directory to write frame_000001.png ... into
//   line 3: fps (number)
//   line 4: frame count (integer)
//   line 5: input frame width (integer)
//   line 6: input frame height (integer)
//   op lines:
//     ff\t<outW>\t<outH>\t<ffmpeg filter fragment>
//     vw\t<xs>\t<xf>\t<xi>\t<xp>\t<ys>\t<yf>\t<yi>\t<yp>
//     im\t<amount>            (ImageMagick -implode amount; negative explodes)
//     inv                     (invert RGB channels, keeping alpha)
//     hsv\t<hue>\t<sat>\t<val>  (ImageMagick -modulate hue/degrees, saturation%, value%)
//     lr\t<sensitivity>\t<strength>  (lightrays sensitivity 0..1, strength 0..1)
//     snap                    (emit the current frame as a joined-reexport snapshot)

import fs from 'node:fs'
import zlib from 'node:zlib'
import path from 'node:path'
import { spawn } from 'node:child_process'
import { Transform } from 'node:stream'

// Horizontal-only wave (yi == 0): bilinear sampling with replicated (clamped) edges.
function makeWaveX(W, H, fps, xs, xf, xi, xp) {
  const wMax = Math.max(0, W - 2)
  const hMax = Math.max(0, H - 2)
  const dxRow = new Float64Array(H)
  const stride = W * 4
  const ax = xi * W
  const px = Math.PI * xf / H

  return function applyX(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const ph = xp + xs * t
    for (let y = 0; y < H; y++) {
      dxRow[y] = ax * Math.sin(px * y + ph)
    }
    for (let y = 0; y < H; y++) {
      const dx = dxRow[y]
      const srcRow = (y < hMax ? y : hMax) * stride
      const rowOff = y * stride
      for (let x = 0; x < W; x++) {
        const fx0 = x + dx
        const fx = fx0 < 0 ? 0 : (fx0 > wMax ? wMax : fx0)
        const ix = fx | 0, a = fx - ix, b = 1 - a
        const i0 = srcRow + (ix << 2), i1 = i0 + 4, o = rowOff + (x << 2)
        dst[o] = src[i0] * b + src[i1] * a
        dst[o + 1] = src[i0 + 1] * b + src[i1 + 1] * a
        dst[o + 2] = src[i0 + 2] * b + src[i1 + 2] * a
        dst[o + 3] = src[i0 + 3] * b + src[i1 + 3] * a
      }
    }
  }
}

// Vertical-only wave (xi == 0): bilinear sampling with replicated (clamped) edges.
function makeWaveY(W, H, fps, ys, yf, yi, yp) {
  const wMax = Math.max(0, W - 2)
  const hMax = Math.max(0, H - 2)
  const dyCol = new Float64Array(W)
  const stride = W * 4
  const ay = yi * H
  const py = Math.PI * yf / W

  return function applyY(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const ph = yp + ys * t
    for (let x = 0; x < W; x++) {
      dyCol[x] = ay * Math.sin(py * x + ph)
    }
    for (let y = 0; y < H; y++) {
      const rowOff = y * stride
      for (let x = 0; x < W; x++) {
        const fy0 = y + dyCol[x]
        const fy = fy0 < 0 ? 0 : (fy0 > hMax ? hMax : fy0)
        const ix = x < wMax ? x : wMax
        const iy = fy | 0, a = fy - iy, b = 1 - a
        const i0 = iy * stride + (ix << 2), i1 = i0 + stride, o = rowOff + (x << 2)
        dst[o] = src[i0] * b + src[i1] * a
        dst[o + 1] = src[i0 + 1] * b + src[i1 + 1] * a
        dst[o + 2] = src[i0 + 2] * b + src[i1 + 2] * a
        dst[o + 3] = src[i0 + 3] * b + src[i1 + 3] * a
      }
    }
  }
}

// General 2D wave when both X and Y intensities are non-zero.
// Uses bilinear sampling with replicated (clamped) edges.
function makeWave2D(W, H, fps, params) {
  const [xs, xf, xi, xp, ys, yf, yi, yp] = params.map(Number)
  const wMax = Math.max(0, W - 2), hMax = Math.max(0, H - 2)
  const dxRow = new Float64Array(H)
  const dyCol = new Float64Array(W)
  const stride = W * 4
  const ax = xi * W, px = Math.PI * xf / H
  const ay = yi * H, py = Math.PI * yf / W

  return function applyWave(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const phx = xp + xs * t, phy = yp + ys * t
    for (let y = 0; y < H; y++) {
      dxRow[y] = ax * Math.sin(px * y + phx)
    }
    for (let x = 0; x < W; x++) {
      dyCol[x] = ay * Math.sin(py * x + phy)
    }
    for (let y = 0; y < H; y++) {
      const dfx = dxRow[y], rowOff = y * stride
      for (let x = 0; x < W; x++) {
        const fx = Math.max(0, Math.min(wMax, x + dfx))
        const ix = fx | 0, axf = fx - ix

        const fy = Math.max(0, Math.min(hMax, y + dyCol[x]))
        const iy = fy | 0, ayf = fy - iy

        const i00 = iy * stride + (ix << 2), i01 = i00 + stride
        const w00 = (1 - axf) * (1 - ayf), w10 = axf * (1 - ayf)
        const w01 = (1 - axf) * ayf, w11 = axf * ayf
        const o = rowOff + (x << 2)
        dst[o] = src[i00] * w00 + src[i00 + 4] * w10 + src[i01] * w01 + src[i01 + 4] * w11
        dst[o + 1] = src[i00 + 1] * w00 + src[i00 + 5] * w10 + src[i01 + 1] * w01 + src[i01 + 5] * w11
        dst[o + 2] = src[i00 + 2] * w00 + src[i00 + 6] * w10 + src[i01 + 2] * w01 + src[i01 + 6] * w11
        dst[o + 3] = src[i00 + 3] * w00 + src[i00 + 7] * w10 + src[i01 + 3] * w01 + src[i01 + 7] * w11
      }
    }
  }
}

function makeWaveKernel(W, H, fps, params) {
  const xs = params[0], xf = params[1], xi = params[2], xp = params[3]
  const ys = params[4], yf = params[5], yi = params[6], yp = params[7]
  if (xi === 0 && yi === 0) return null
  if (yi === 0) return makeWaveX(W, H, fps, xs, xf, xi, xp)
  if (xi === 0) return makeWaveY(W, H, fps, ys, yf, yi, yp)
  return makeWave2D(W, H, fps, [xs, xf, xi, xp, ys, yf, yi, yp])
}

// ImageMagick's -implode/-explode radial mapping, sampled bilinearly with clamped
// edges. The coordinate map only depends on the image size and amount, so it is
// cached and reused across frames and reexport passes. Pixels outside the radial
// region are copied verbatim; only affected pixels carry precomputed tap offsets.
const implodeCoordinateCache = new Map()

function implodeCoordinates(W, H, amount) {
  const cacheKey = `${W}x${H}:${amount}`
  const cached = implodeCoordinateCache.get(cacheKey)
  if (cached) return cached
  if (implodeCoordinateCache.size >= 4) implodeCoordinateCache.clear()

  const cx = 0.5 * W, cy = 0.5 * H
  let sx = 1, sy = 1, radius = cx
  if (W > H) sy = W / H
  else if (W < H) { sx = H / W; radius = cy }
  const r2 = radius * radius, stride = W * 4

  let count = 0
  for (let y = 0; y < H; y++) {
    const dy = sy * (y - cy)
    for (let x = 0; x < W; x++) {
      const dx = sx * (x - cx)
      if (dx * dx + dy * dy < r2) count++
    }
  }

  const outOff = new Int32Array(count)
  const taps = new Int32Array(count * 4)
  const fracX = new Float64Array(count)
  const fracY = new Float64Array(count)
  let k = 0
  for (let y = 0; y < H; y++) {
    const dy = sy * (y - cy)
    for (let x = 0; x < W; x++) {
      const dx = sx * (x - cx)
      const dist = dx * dx + dy * dy
      if (dist >= r2) continue
      let factor = 1
      if (dist > 0) {
        const s = Math.sin((Math.PI * Math.sqrt(dist)) / radius / 2)
        if (amount === -1) factor = s
        else if (amount === 1) factor = 1 / s
        else factor = Math.pow(s, -amount)
      }
      const ox = Math.fround(factor * dx / sx + cx)
      const oy = Math.fround(factor * dy / sy + cy)
      let x0 = Math.floor(ox); if (x0 < 0) x0 = 0; else if (x0 > W - 1) x0 = W - 1
      let y0 = Math.floor(oy); if (y0 < 0) y0 = 0; else if (y0 > H - 1) y0 = H - 1
      const x1 = x0 < W - 1 ? x0 + 1 : x0
      const y1 = y0 < H - 1 ? y0 + 1 : y0
      let fx = ox - x0; if (fx < 0) fx = 0; else if (fx > 1) fx = 1
      let fy = oy - y0; if (fy < 0) fy = 0; else if (fy > 1) fy = 1
      const r0 = y0 * stride, r1 = y1 * stride
      outOff[k] = (y * W + x) << 2
      taps[k * 4] = r0 + (x0 << 2)
      taps[k * 4 + 1] = r0 + (x1 << 2)
      taps[k * 4 + 2] = r1 + (x0 << 2)
      taps[k * 4 + 3] = r1 + (x1 << 2)
      fracX[k] = fx
      fracY[k] = fy
      k++
    }
  }
  const plan = { count, outOff, taps, fracX, fracY }
  implodeCoordinateCache.set(cacheKey, plan)
  return plan
}

function makeImplodeKernel(W, H, amount) {
  const plan = implodeCoordinates(W, H, amount)
  const { count, outOff, taps, fracX, fracY } = plan
  return function applyImplode(src, dst) {
    dst.set(src)
    for (let k = 0; k < count; k++) {
      const o = outOff[k]
      const fx = fracX[k], fy = fracY[k]
      const a = 1 - fx, b = 1 - fy
      const w00 = a * b, w10 = fx * b, w01 = a * fy, w11 = fx * fy
      const p00 = taps[k * 4], p10 = taps[k * 4 + 1], p01 = taps[k * 4 + 2], p11 = taps[k * 4 + 3]
      dst[o] = Math.round(src[p00] * w00 + src[p10] * w10 + src[p01] * w01 + src[p11] * w11)
      dst[o + 1] = Math.round(src[p00 + 1] * w00 + src[p10 + 1] * w10 + src[p01 + 1] * w01 + src[p11 + 1] * w11)
      dst[o + 2] = Math.round(src[p00 + 2] * w00 + src[p10 + 2] * w10 + src[p01 + 2] * w01 + src[p11 + 2] * w11)
      dst[o + 3] = Math.round(src[p00 + 3] * w00 + src[p10 + 3] * w10 + src[p01 + 3] * w01 + src[p11 + 3] * w11)
    }
  }
}

// ImageMagick pinchpunch -fx coordinate map, sampled bilinearly with virtual-pixel
// black. The coordinate map only depends on the image size and parameters, so it is
// cached and reused across frames and reexport passes.
const pinchCoordinateCache = new Map()

function pinchCoordinates(W, H, intensity, px, py, pxs, pys) {
  const cacheKey = `${W}x${H}:${intensity}:${px}:${py}:${pxs}:${pys}`
  const cached = pinchCoordinateCache.get(cacheKey)
  if (cached) return cached
  if (pinchCoordinateCache.size >= 4) pinchCoordinateCache.clear()

  const cx = W * px, cy = H * py
  const rx = W * pxs / 2, ry = H * pys / 2
  const amt = intensity - intensity / 10
  const stride = W * 4

  let count = 0
  if (amt !== 0) {
    for (let y = 0; y < H; y++) {
      const dy = (y - cy) / ry
      for (let x = 0; x < W; x++) {
        const dx = (x - cx) / rx
        const dist = Math.hypot(dx, dy)
        if (!(dist < 1)) continue
        const sc = 1 - amt * Math.pow(1 - dist, 1.5)
        if (sc === 1) continue
        const ox = cx + dx * sc * rx, oy = cy + dy * sc * ry
        if (ox === x && oy === y) continue
        count++
      }
    }
  }

  const fullOut = new Int32Array(count)
  const fullTaps = new Int32Array(count * 4)
  const fullW = new Float64Array(count * 4)
  let fullCount = 0
  const edgeOut = [], edgeTaps = [], edgeW = []

  for (let y = 0; y < H && count > 0; y++) {
    const dy = (y - cy) / ry
    for (let x = 0; x < W; x++) {
      const dx = (x - cx) / rx
      const dist = Math.hypot(dx, dy)
      if (!(dist < 1)) continue
      const sc = 1 - amt * Math.pow(1 - dist, 1.5)
      if (sc === 1) continue
      const ox = cx + dx * sc * rx, oy = cy + dy * sc * ry
      if (ox === x && oy === y) continue

      const x0 = Math.floor(ox), y0 = Math.floor(oy)
      const fx = ox - x0, fy = oy - y0
      const ws = (1 - fx) * (1 - fy) + fx * (1 - fy) + (1 - fx) * fy + fx * fy
      const inv = ws !== 0 ? 1 / ws : 1
      const w00 = (1 - fx) * (1 - fy) * inv, w10 = fx * (1 - fy) * inv
      const w01 = (1 - fx) * fy * inv, w11 = fx * fy * inv
      const tx0 = x0, tx1 = x0 + 1, ty0 = y0, ty1 = y0 + 1
      const inX0 = tx0 >= 0 && tx0 < W, inX1 = tx1 >= 0 && tx1 < W
      const inY0 = ty0 >= 0 && ty0 < H, inY1 = ty1 >= 0 && ty1 < H
      let p00 = inX0 && inY0 ? ty0 * stride + (tx0 << 2) : -1
      let p10 = inX1 && inY0 ? ty0 * stride + (tx1 << 2) : -1
      let p01 = inX0 && inY1 ? ty1 * stride + (tx0 << 2) : -1
      let p11 = inX1 && inY1 ? ty1 * stride + (tx1 << 2) : -1
      let edge = false
      if (p00 < 0) { if (w00 !== 0) edge = true; else p00 = 0 }
      if (p10 < 0) { if (w10 !== 0) edge = true; else p10 = 0 }
      if (p01 < 0) { if (w01 !== 0) edge = true; else p01 = 0 }
      if (p11 < 0) { if (w11 !== 0) edge = true; else p11 = 0 }
      const o = (y * W + x) << 2
      if (!edge) {
        const k = fullCount++
        fullOut[k] = o
        fullTaps[k * 4] = p00
        fullTaps[k * 4 + 1] = p10
        fullTaps[k * 4 + 2] = p01
        fullTaps[k * 4 + 3] = p11
        fullW[k * 4] = w00
        fullW[k * 4 + 1] = w10
        fullW[k * 4 + 2] = w01
        fullW[k * 4 + 3] = w11
      } else {
        edgeOut.push(o)
        edgeTaps.push(p00, p10, p01, p11)
        edgeW.push(w00, w10, w01, w11)
      }
    }
  }

  const plan = {
    fullCount,
    fullOut,
    fullTaps,
    fullW,
    edgeCount: edgeOut.length,
    edgeOut: Int32Array.from(edgeOut),
    edgeTaps: Int32Array.from(edgeTaps),
    edgeW: Float64Array.from(edgeW),
  }
  pinchCoordinateCache.set(cacheKey, plan)
  return plan
}

function makePinchKernel(W, H, params) {
  const [intensity, px, py, pxs, pys] = params
  const {
    fullCount, fullOut, fullTaps, fullW,
    edgeCount, edgeOut, edgeTaps, edgeW,
  } = pinchCoordinates(W, H, intensity, px, py, pxs, pys)
  return function applyPinch(src, dst) {
    dst.set(src)
    for (let k = 0; k < fullCount; k++) {
      const o = fullOut[k], t = k * 4
      const p00 = fullTaps[t], p10 = fullTaps[t + 1], p01 = fullTaps[t + 2], p11 = fullTaps[t + 3]
      const w00 = fullW[t], w10 = fullW[t + 1], w01 = fullW[t + 2], w11 = fullW[t + 3]
      const a00 = src[p00 + 3], a10 = src[p10 + 3], a01 = src[p01 + 3], a11 = src[p11 + 3]
      if ((a00 & a10 & a01 & a11) === 255) {
        dst[o] = Math.round(src[p00] * w00 + src[p10] * w10 + src[p01] * w01 + src[p11] * w11)
        dst[o + 1] = Math.round(src[p00 + 1] * w00 + src[p10 + 1] * w10 + src[p01 + 1] * w01 + src[p11 + 1] * w11)
        dst[o + 2] = Math.round(src[p00 + 2] * w00 + src[p10 + 2] * w10 + src[p01 + 2] * w01 + src[p11 + 2] * w11)
        dst[o + 3] = 255
      } else {
        const f00 = a00 / 255, f10 = a10 / 255, f01 = a01 / 255, f11 = a11 / 255
        const pa = w00 * f00 + w10 * f10 + w01 * f01 + w11 * f11
        if (pa <= 0) {
          dst[o] = dst[o + 1] = dst[o + 2] = dst[o + 3] = 0
        } else {
          dst[o] = Math.round((src[p00] * f00 * w00 + src[p10] * f10 * w10 + src[p01] * f01 * w01 + src[p11] * f11 * w11) / pa)
          dst[o + 1] = Math.round((src[p00 + 1] * f00 * w00 + src[p10 + 1] * f10 * w10 + src[p01 + 1] * f01 * w01 + src[p11 + 1] * f11 * w11) / pa)
          dst[o + 2] = Math.round((src[p00 + 2] * f00 * w00 + src[p10 + 2] * f10 * w10 + src[p01 + 2] * f01 * w01 + src[p11 + 2] * f11 * w11) / pa)
          dst[o + 3] = Math.round(pa * 255)
        }
      }
    }
    for (let k = 0; k < edgeCount; k++) {
      const o = edgeOut[k], t = k * 4
      let pr = 0, pg = 0, pb = 0, pa = 0
      for (let s = 0; s < 4; s++) {
        const w = edgeW[t + s]
        if (w === 0) continue
        const p = edgeTaps[t + s]
        if (p < 0) { pa += w; continue }
        const a = src[p + 3] / 255
        pr += w * src[p] * a
        pg += w * src[p + 1] * a
        pb += w * src[p + 2] * a
        pa += w * a
      }
      if (pa <= 0) {
        dst[o] = dst[o + 1] = dst[o + 2] = dst[o + 3] = 0
      } else {
        dst[o] = Math.round(pr / pa)
        dst[o + 1] = Math.round(pg / pa)
        dst[o + 2] = Math.round(pb / pa)
        dst[o + 3] = Math.round(pa * 255)
      }
    }
  }
}

function makeInvertKernel() {
  return function applyInvert(src, dst) {
    for (let i = 0; i < src.length; i += 4) {
      dst[i] = 255 - src[i]
      dst[i + 1] = 255 - src[i + 1]
      dst[i + 2] = 255 - src[i + 2]
      dst[i + 3] = src[i + 3]
    }
  }
}

function hueToRgb(p, q, t) {
  if (t < 0) t += 1
  if (t > 1) t -= 1
  if (t < 1 / 6) return p + (q - p) * 6 * t
  if (t < 1 / 2) return q
  if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6
  return p
}

function makeHsvKernel(hueDeg, satPct, valPct) {
  const hShift = hueDeg / 360
  const sMul = (100 + satPct) / 100
  const lMul = (100 + valPct) / 100
  return function applyHsv(src, dst) {
    for (let i = 0; i < src.length; i += 4) {
      const r = src[i] / 255, g = src[i + 1] / 255, b = src[i + 2] / 255
      const max = Math.max(r, g, b), min = Math.min(r, g, b)
      let h = 0, s = 0
      let l = (max + min) / 2
      if (max !== min) {
        const d = max - min
        s = l > 0.5 ? d / (2 - max - min) : d / (max + min)
        if (max === r) h = (g - b) / d + (g < b ? 6 : 0)
        else if (max === g) h = (b - r) / d + 2
        else h = (r - g) / d + 4
        h /= 6
      }
      h += hShift
      h -= Math.floor(h)
      s *= sMul
      l *= lMul
      let rr, gg, bb
      if (s === 0) {
        rr = gg = bb = l
      } else {
        const q = l < 0.5 ? l * (1 + s) : l + s - l * s
        const p = 2 * l - q
        rr = hueToRgb(p, q, h + 1 / 3)
        gg = hueToRgb(p, q, h)
        bb = hueToRgb(p, q, h - 1 / 3)
      }
      dst[i] = Math.max(0, Math.min(255, Math.round(rr * 255)))
      dst[i + 1] = Math.max(0, Math.min(255, Math.round(gg * 255)))
      dst[i + 2] = Math.max(0, Math.min(255, Math.round(bb * 255)))
      dst[i + 3] = src[i + 3]
    }
  }
}

// Sony VEGAS-style radial Light Rays: highlight-gated bright pass on a reduced
// grid, 3-pass overlapping radial zoom blur (smooth exponential tail with no
// stepped ghosts), and Screen compositing so darks and midtones stay clean.
const LIGHTRAYS_PASSES = [
  { offsets: [0, 0.010, 0.020, 0.030], weights: [0.38, 0.28, 0.20, 0.14] },
  { offsets: [0, 0.028, 0.056, 0.084], weights: [0.39, 0.28, 0.20, 0.13] },
  { offsets: [0, 0.060, 0.120], weights: [0.50, 0.31, 0.19] },
]
const LIGHTRAYS_GRID = 2
const LIGHTRAYS_LUT_SIZE = 4096
const LIGHTRAYS_WHITE_LIFT = 0.25
const lightraysPlanCache = new Map()

function makeLightraysMap(size, center, offset) {
  const i0 = new Int32Array(size), i1 = new Int32Array(size)
  const w0 = new Float32Array(size), w1 = new Float32Array(size)
  const s = 1 - offset
  for (let g = 0; g < size; g++) {
    const tx = g * s + center * offset
    const it = Math.floor(tx)
    const f = tx - it
    const a = it < 0 ? 0 : (it >= size ? size - 1 : it)
    const b = it + 1 < 0 ? 0 : (it + 1 >= size ? size - 1 : it + 1)
    i0[g] = a; i1[g] = b
    w1[g] = f; w0[g] = 1 - f
  }
  return { i0, i1, w0, w1 }
}

function makeUpsampleMap(size, gridSize, step) {
  const i0 = new Int32Array(size), i1 = new Int32Array(size)
  const w0 = new Float32Array(size), w1 = new Float32Array(size)
  for (let x = 0; x < size; x++) {
    const g = x / step
    let a = Math.floor(g)
    if (a >= gridSize) a = gridSize - 1
    let b = a + 1
    if (b >= gridSize) b = gridSize - 1
    const f = g - a
    i0[x] = a; i1[x] = b
    w1[x] = f; w0[x] = 1 - f
  }
  return { i0, i1, w0, w1 }
}

function makeLightraysPlan(W, H) {
  const cacheKey = `${W}x${H}`
  const cached = lightraysPlanCache.get(cacheKey)
  if (cached) return cached
  if (lightraysPlanCache.size >= 2) lightraysPlanCache.clear()

  const step = (W < 32 || H < 32) ? 1 : LIGHTRAYS_GRID
  const GW = Math.ceil((W - 1) / step) + 1
  const GH = Math.ceil((H - 1) / step) + 1
  const gridN = GW * GH
  const cx = (W / 2) / step
  const cy = (H / 2) / step

  const passes = LIGHTRAYS_PASSES.map(({ offsets, weights }) => ({
    taps: offsets.map((offset, k) => {
      const x = makeLightraysMap(GW, cx, offset)
      const y = makeLightraysMap(GH, cy, offset)
      return {
        weight: weights[k],
        isIdentity: offset === 0,
        x0: x.i0, x1: x.i1, xw0: x.w0, xw1: x.w1,
        y0: y.i0, y1: y.i1, yw0: y.w0, yw1: y.w1,
      }
    }),
  }))

  const plan = {
    W, H, step, GW, GH, gridN, passes,
    ux: makeUpsampleMap(W, GW, step),
    uy: makeUpsampleMap(H, GH, step),
    aR: new Float32Array(gridN), aG: new Float32Array(gridN), aB: new Float32Array(gridN),
    bR: new Float32Array(gridN), bG: new Float32Array(gridN), bB: new Float32Array(gridN),
    workR: new Float32Array(GH * W), workG: new Float32Array(GH * W), workB: new Float32Array(GH * W),
  }
  lightraysPlanCache.set(cacheKey, plan)
  return plan
}

function runRadialZoomPass(GW, GH, taps, inR, inG, inB, outR, outG, outB) {
  outR.fill(0)
  outG.fill(0)
  outB.fill(0)
  for (let k = 0; k < taps.length; k++) {
    const tap = taps[k]
    const wt = tap.weight
    if (tap.isIdentity) {
      const n = GW * GH
      for (let i = 0; i < n; i++) {
        outR[i] += inR[i] * wt
        outG[i] += inG[i] * wt
        outB[i] += inB[i] * wt
      }
      continue
    }
    const { x0, x1, xw0, xw1, y0, y1, yw0, yw1 } = tap
    for (let gy = 0; gy < GH; gy++) {
      const r0 = y0[gy] * GW, r1 = y1[gy] * GW
      const wy0 = yw0[gy] * wt, wy1 = yw1[gy] * wt
      const row = gy * GW
      for (let gx = 0; gx < GW; gx++) {
        const xa = x0[gx], xb = x1[gx]
        const wx0 = xw0[gx], wx1 = xw1[gx]
        const w00 = wx0 * wy0, w10 = wx1 * wy0
        const w01 = wx0 * wy1, w11 = wx1 * wy1
        const p00 = r0 + xa, p10 = r0 + xb, p01 = r1 + xa, p11 = r1 + xb
        const o = row + gx
        outR[o] += inR[p00] * w00 + inR[p10] * w10 + inR[p01] * w01 + inR[p11] * w11
        outG[o] += inG[p00] * w00 + inG[p10] * w10 + inG[p01] * w01 + inG[p11] * w11
        outB[o] += inB[p00] * w00 + inB[p10] * w10 + inB[p01] * w01 + inB[p11] * w11
      }
    }
  }
}

function makeLightraysKernel(W, H, sensitivity, strength) {
  const threshold = 0.84 - 0.30 * sensitivity
  const gamma = 1.65 - 0.35 * sensitivity
  const rayGain = 2.6 * strength
  const invThreshold = Math.max(1e-4, 1 - threshold)
  const inv255 = 1 / 255
  const inv4x255 = 0.25 / 255
  const lut = new Float32Array(LIGHTRAYS_LUT_SIZE + 1)
  for (let i = 0; i <= LIGHTRAYS_LUT_SIZE; i++) lut[i] = Math.pow(i / LIGHTRAYS_LUT_SIZE, gamma)
  const plan = makeLightraysPlan(W, H)
  const {
    step, GW, GH, passes, ux, uy,
    aR, aG, aB, bR, bG, bB, workR, workG, workB,
  } = plan

  return function applyLightrays(src, dst) {
    // 2x2 box-averaged downsample + soft highlight extraction into buffer A.
    for (let gy = 0; gy < GH; gy++) {
      const sy0 = Math.min(H - 1, gy * step)
      const sy1 = Math.min(H - 1, sy0 + (step > 1 ? 1 : 0))
      const row0 = sy0 * W, row1 = sy1 * W, grow = gy * GW
      for (let gx = 0; gx < GW; gx++) {
        const sx0 = Math.min(W - 1, gx * step)
        const sx1 = Math.min(W - 1, sx0 + (step > 1 ? 1 : 0))
        const i00 = (row0 + sx0) << 2, i10 = (row0 + sx1) << 2
        const i01 = (row1 + sx0) << 2, i11 = (row1 + sx1) << 2
        const r = (src[i00] + src[i10] + src[i01] + src[i11]) * inv4x255
        const g = (src[i00 + 1] + src[i10 + 1] + src[i01 + 1] + src[i11 + 1]) * inv4x255
        const b = (src[i00 + 2] + src[i10 + 2] + src[i01 + 2] + src[i11 + 2]) * inv4x255
        const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        const gi = grow + gx
        if (lum <= threshold) {
          aR[gi] = 0; aG[gi] = 0; aB[gi] = 0
          continue
        }
        let norm = (lum - threshold) / invThreshold
        if (norm > 1) norm = 1
        const m = lut[(norm * LIGHTRAYS_LUT_SIZE) | 0]
        const wl = LIGHTRAYS_WHITE_LIFT * m
        const ow = 1 - wl
        aR[gi] = (r * ow + wl) * m
        aG[gi] = (g * ow + wl) * m
        aB[gi] = (b * ow + wl) * m
      }
    }

    // 3 overlapping inward radial zoom-blur passes (A -> B -> A -> B).
    let inR = aR, inG = aG, inB = aB
    let outR = bR, outG = bG, outB = bB
    for (let p = 0; p < passes.length; p++) {
      runRadialZoomPass(GW, GH, passes[p].taps, inR, inG, inB, outR, outG, outB)
      const tR = inR, tG = inG, tB = inB
      inR = outR; inG = outG; inB = outB
      outR = tR; outG = tG; outB = tB
    }

    // Separable bilinear upsample (horizontal into work, vertical + Screen blend into dst).
    const { i0: ux0, i1: ux1, w0: uxw0, w1: uxw1 } = ux
    for (let gy = 0; gy < GH; gy++) {
      const grow = gy * GW, orow = gy * W
      for (let x = 0; x < W; x++) {
        const g0 = grow + ux0[x], g1 = grow + ux1[x]
        const w0 = uxw0[x], w1 = uxw1[x]
        workR[orow + x] = inR[g0] * w0 + inR[g1] * w1
        workG[orow + x] = inG[g0] * w0 + inG[g1] * w1
        workB[orow + x] = inB[g0] * w0 + inB[g1] * w1
      }
    }

    const { i0: uy0, i1: uy1, w0: uyw0, w1: uyw1 } = uy
    for (let y = 0; y < H; y++) {
      const r0 = uy0[y] * W, r1 = uy1[y] * W
      const yw0 = uyw0[y], yw1 = uyw1[y]
      const out = y * W
      for (let x = 0; x < W; x++) {
        const i = (out + x) << 2
        let gr = (workR[r0 + x] * yw0 + workR[r1 + x] * yw1) * rayGain
        let gg = (workG[r0 + x] * yw0 + workG[r1 + x] * yw1) * rayGain
        let gb = (workB[r0 + x] * yw0 + workB[r1 + x] * yw1) * rayGain
        if (gr > 1) gr = 1
        if (gg > 1) gg = 1
        if (gb > 1) gb = 1
        const origR = src[i] * inv255
        const origG = src[i + 1] * inv255
        const origB = src[i + 2] * inv255
        dst[i] = Math.round((origR + (1 - origR) * gr) * 255)
        dst[i + 1] = Math.round((origG + (1 - origG) * gg) * 255)
        dst[i + 2] = Math.round((origB + (1 - origB) * gb) * 255)
        dst[i + 3] = src[i + 3]
      }
    }
  }
}

function makeKernel(W, H, fps, op) {
  if (op.kind === 'vw') return makeWaveKernel(W, H, fps, op.params)
  if (op.kind === 'im') return makeImplodeKernel(W, H, op.amount)
  if (op.kind === 'pp') return makePinchKernel(W, H, op.params)
  if (op.kind === 'inv') return makeInvertKernel()
  if (op.kind === 'hsv') return makeHsvKernel(...op.params)
  if (op.kind === 'lr') return makeLightraysKernel(W, H, ...op.params)
  return null
}

class KernelTransform extends Transform {
  constructor(W, H, kernels) {
    super()
    this.W = W
    this.H = H
    this.frameBytes = W * H * 4
    this.acc = Buffer.allocUnsafe(this.frameBytes)
    this.accLen = 0
    this.bufA = Buffer.allocUnsafe(this.frameBytes)
    this.bufB = Buffer.allocUnsafe(this.frameBytes)
    this.n = 0
    this.kernels = kernels
  }

  _transform(chunk, _enc, cb) {
    if (this.kernels.length === 0) {
      cb(null, chunk)
      return
    }
    let off = 0
    while (off < chunk.length) {
      const take = Math.min(this.frameBytes - this.accLen, chunk.length - off)
      chunk.copy(this.acc, this.accLen, off, off + take)
      this.accLen += take
      off += take
      if (this.accLen === this.frameBytes) {
        this.acc.copy(this.bufA)
        let cur = this.bufA, next = this.bufB
        for (let s = 0; s < this.kernels.length; s++) {
          this.kernels[s](cur, next, this.n)
          const tmp = cur
          cur = next
          next = tmp
        }
        const out = Buffer.allocUnsafe(this.frameBytes)
        cur.copy(out)
        this.push(out)
        this.n++
        this.accLen = 0
      }
    }
    cb()
  }

  _flush(cb) {
    if (this.kernels.length > 0 && this.accLen !== 0) {
      cb(new Error(`Incomplete video frame received (${this.accLen}/${this.frameBytes} bytes)`))
      return
    }
    cb()
  }
}

function parseOpSegments(lines, startIndex, startW, startH) {
  const segments = []
  for (let i = startIndex; i < lines.length; i++) {
    const line = lines[i]
    if (!line) continue
    const cols = line.split('\t')
    if (cols[0] === 'ff') {
      const outW = Number.parseInt(cols[1], 10)
      const outH = Number.parseInt(cols[2], 10)
      const filter = cols.slice(3).join('\t')
      if (!filter) continue
      const last = segments[segments.length - 1]
      if (last && last.type === 'ff') {
        last.filter += ',' + filter
        last.outW = outW
        last.outH = outH
      } else {
        segments.push({ type: 'ff', filter, outW, outH })
      }
    } else if (cols[0] === 'vw') {
      const params = cols.slice(1, 9).map(Number)
      if (params.length !== 8 || params.some((v) => !Number.isFinite(v))) {
        throw new Error('Invalid vegaswave parameters in spec')
      }
      if (params[2] === 0 && params[6] === 0) continue // identity displacement
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'vw', params })
      else segments.push({ type: 'js', ops: [{ kind: 'vw', params }] })
    } else if (cols[0] === 'im') {
      const amount = Number(cols[1])
      if (!Number.isFinite(amount)) throw new Error('Invalid implode amount in spec')
      if (amount === 0) continue
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'im', amount })
      else segments.push({ type: 'js', ops: [{ kind: 'im', amount }] })
    } else if (cols[0] === 'pp') {
      const params = cols.slice(1, 6).map(Number)
      if (params.length !== 5 || params.some((v) => !Number.isFinite(v)) ||
          params[1] < 0 || params[1] > 1 || params[2] < 0 || params[2] > 1 ||
          params[3] <= 0 || params[4] <= 0) {
        throw new Error('Invalid pinchpunch parameters in spec')
      }
      if (params[0] === 0) continue
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'pp', params })
      else segments.push({ type: 'js', ops: [{ kind: 'pp', params }] })
    } else if (cols[0] === 'inv') {
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'inv' })
      else segments.push({ type: 'js', ops: [{ kind: 'inv' }] })
    } else if (cols[0] === 'hsv') {
      const params = cols.slice(1, 4).map(Number)
      if (params.length !== 3 || params.some((v) => !Number.isFinite(v))) {
        throw new Error('Invalid hsv parameters in spec')
      }
      if (params[0] === 0 && params[1] === 0 && params[2] === 0) continue
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'hsv', params })
      else segments.push({ type: 'js', ops: [{ kind: 'hsv', params }] })
    } else if (cols[0] === 'lr') {
      const params = cols.slice(1, 3).map(Number)
      if (params.length !== 2 || params.some((v) => !Number.isFinite(v)) ||
          params[0] <= 0 || params[0] > 1 || params[1] < 0 || params[1] > 1) {
        throw new Error('Invalid lightrays parameters in spec')
      }
      if (params[1] === 0) continue
      const last = segments[segments.length - 1]
      if (last && last.type === 'js') last.ops.push({ kind: 'lr', params })
      else segments.push({ type: 'js', ops: [{ kind: 'lr', params }] })
    } else if (cols[0] === 'snap') {
      segments.push({ type: 'snap' })
    }
  }

  let curW = startW, curH = startH
  for (const seg of segments) {
    if (seg.type === 'snap') {
      seg.inW = curW
      seg.inH = curH
      seg.outW = curW
      seg.outH = curH
      continue
    }
    seg.inW = curW
    seg.inH = curH
    if (seg.type === 'ff') {
      curW = seg.outW
      curH = seg.outH
    }
    seg.outW = curW
    seg.outH = curH
  }

  return segments
}

function parseSpec(specPath) {
  const lines = fs.readFileSync(specPath, 'utf8').split('\n')
  const inDir = lines[0]
  const outDir = lines[1]
  const fps = Number(lines[2])
  const count = Number.parseInt(lines[3], 10)
  const startW = Number.parseInt(lines[4], 10)
  const startH = Number.parseInt(lines[5], 10)
  if (!inDir || !outDir || !(fps > 0) || !(count > 0) || !(startW > 0) || !(startH > 0)) {
    throw new Error('Invalid deferred pipeline spec header')
  }

  const segments = parseOpSegments(lines, 6, startW, startH)
  return { inDir, outDir, fps, count, startW, startH, segments }
}

// Stream spec format (passed with --stream-video <spec-file>):
//   line 1: input video path
//   line 2: output video path
//   line 3: fps (number)
//   line 4: output format (mp4 or webm)
//   line 5: input frame width (integer)
//   line 6: input frame height (integer)
//   line 7: audio input path (empty string if no audio)
//   lines 8+: same tab-separated op lines as parseSpec
function parseStreamVideoSpec(specPath) {
  const lines = fs.readFileSync(specPath, 'utf8').split('\n').map((l) => l.replace(/\r$/, ''))
  const inFile = lines[0]
  const outFile = lines[1]
  const fps = Number(lines[2])
  const format = (lines[3] || '').toLowerCase()
  const startW = Number.parseInt(lines[4], 10)
  const startH = Number.parseInt(lines[5], 10)
  const audioFile = lines[6] || ''
  if (!inFile || !outFile || !(fps > 0) || (format !== 'mp4' && format !== 'webm') || !(startW > 0) || !(startH > 0)) {
    throw new Error('Invalid stream-video pipeline spec header')
  }
  const segments = parseOpSegments(lines, 7, startW, startH)
  return { inFile, outFile, fps, format, startW, startH, audioFile, segments }
}

function wrapFilter(filter) {
  return `format=rgba,${filter},format=rgba`
}

const children = new Set()

function runProcess(args, stdio) {
  const proc = spawn('ffmpeg', args, { stdio })
  children.add(proc)
  let stderr = ''
  proc.stderr?.on('data', (d) => {
    if (stderr.length < 16384) stderr += d.toString('utf8')
  })
  proc.on('close', () => children.delete(proc))
  return { proc, getStderr: () => stderr }
}

function pngOutputArgs(outDir, count) {
  return [
    '-frames:v', String(count),
    '-fps_mode', 'passthrough',
    '-start_number', '1',
    '-compression_level', '1',
    '-pred', 'paeth',
    path.join(outDir, 'frame_%06d.png'),
  ]
}

function pngInputArgs(fpsStr) {
  return ['-f', 'image2pipe', '-framerate', fpsStr, '-c:v', 'png', '-i', 'pipe:0']
}

function frameName(i) {
  return `frame_${String(i).padStart(6, '0')}.png`
}

function waitDrain(stream) {
  return new Promise((resolve, reject) => {
    const cleanup = () => {
      stream.off('drain', onDrain)
      stream.off('close', onClose)
      stream.off('error', onError)
    }
    const onDrain = () => { cleanup(); resolve() }
    const onClose = () => { cleanup(); reject(new Error('ffmpeg closed its input early')) }
    const onError = (err) => { cleanup(); reject(err) }
    stream.on('drain', onDrain)
    stream.on('close', onClose)
    stream.on('error', onError)
  })
}

// Streams the input PNGs into ffmpeg one at a time. When the caller owns the input
// directory, each frame is deleted as soon as it is sent, so the source and output
// sequences never both sit on disk in full (serverless /tmp is only 512 MB).
async function feedFrames(inDir, count, stdin, consume) {
  for (let i = 1; i <= count; i++) {
    const file = path.join(inDir, frameName(i))
    const data = await fs.promises.readFile(file)
    if (!stdin.write(data)) await waitDrain(stdin)
    if (consume) await fs.promises.rm(file, { force: true })
  }
  stdin.end()
}

const PNG_CRC_TABLE = (() => {
  const table = new Uint32Array(256)
  for (let n = 0; n < 256; n++) {
    let c = n
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1
    table[n] = c >>> 0
  }
  return table
})()

function pngCrc32(buf) {
  let c = 0xffffffff
  for (let i = 0; i < buf.length; i++) c = PNG_CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8)
  return (c ^ 0xffffffff) >>> 0
}

function pngChunk(type, data) {
  const out = Buffer.allocUnsafe(12 + data.length)
  out.writeUInt32BE(data.length, 0)
  out.write(type, 4, 'ascii')
  data.copy(out, 8)
  out.writeUInt32BE(pngCrc32(out.subarray(4, 8 + data.length)), 8 + data.length)
  return out
}

// Minimal RGBA PNG encoder (Sub filter) so snapshots can be emitted in any filename
// order directly from the frame buffers without another FFmpeg round-trip.
function encodePngRgba(src, W, H) {
  const stride = W * 4
  const raw = Buffer.allocUnsafe((stride + 1) * H)
  for (let y = 0; y < H; y++) {
    const ro = y * (stride + 1), ri = y * stride
    raw[ro] = 1
    for (let i = 0; i < stride; i++) {
      const left = i >= 4 ? src[ri + i - 4] : 0
      raw[ro + 1 + i] = (src[ri + i] - left) & 0xff
    }
  }
  const ihdr = Buffer.allocUnsafe(13)
  ihdr.writeUInt32BE(W, 0)
  ihdr.writeUInt32BE(H, 4)
  ihdr[8] = 8
  ihdr[9] = 6
  ihdr[10] = 0
  ihdr[11] = 0
  ihdr[12] = 0
  const idat = zlib.deflateSync(raw, { level: 1 })
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', idat),
    pngChunk('IEND', Buffer.alloc(0)),
  ])
}

// Runs a spec that contains `snap` markers: every frame is pushed through all JS
// ops (vegaswave / implode) and each `snap` writes the current frame directly to the
// joined output numbering (snapshotIndex * count + frameNumber). This lets reexport
// fuse all its passes into one decode/encode cycle.
async function runSnapshotPipeline({ inDir, outDir, fps, count, startW, startH, segments, consume }) {
  const fpsStr = String(fps)
  const frameBytes = startW * startH * 4
  const steps = []
  let snapIndex = 0
  for (const seg of segments) {
    if (seg.type === 'snap') {
      steps.push({ kind: 'snap', index: snapIndex++ })
    } else if (seg.type === 'js') {
      if (seg.inW !== startW || seg.inH !== startH || seg.outW !== startW || seg.outH !== startH) {
        throw new Error('Snapshot pipeline does not support size-changing ops')
      }
      const kernels = seg.ops.map((op) => makeKernel(seg.inW, seg.inH, fps, op)).filter(Boolean)
      steps.push({ kind: 'js', kernels })
    } else {
      throw new Error('Snapshot pipeline only supports frame ops')
    }
  }
  if (snapIndex === 0) throw new Error('Snapshot pipeline has no snap markers')

  const input = runProcess([
    '-nostdin', '-hide_banner', '-loglevel', 'error',
    ...pngInputArgs(fpsStr),
    '-vf', 'format=rgba', '-fps_mode', 'passthrough',
    '-f', 'rawvideo', '-pix_fmt', 'rgba', 'pipe:1',
  ], ['pipe', 'pipe', 'pipe'])
  input.proc.stdin.on('error', () => {})
  const feeding = feedFrames(inDir, count, input.proc.stdin, consume)
  let feedError = null
  feeding.catch((err) => { feedError = err })
  const closed = new Promise((resolve) => input.proc.on('close', (code) => resolve(code)))

  const acc = Buffer.allocUnsafe(frameBytes)
  const bufA = Buffer.allocUnsafe(frameBytes)
  let accLen = 0
  let frameIdx = 0
  for await (const chunk of input.proc.stdout) {
    let off = 0
    while (off < chunk.length) {
      const take = Math.min(frameBytes - accLen, chunk.length - off)
      chunk.copy(acc, accLen, off, off + take)
      accLen += take
      off += take
      if (accLen !== frameBytes) continue
      let cur = acc, next = bufA
      for (const step of steps) {
        if (step.kind === 'js') {
          for (const kernel of step.kernels) {
            kernel(cur, next, frameIdx)
            const tmp = cur
            cur = next
            next = tmp
          }
        } else {
          const number = step.index * count + frameIdx + 1
          fs.writeFileSync(path.join(outDir, frameName(number)), encodePngRgba(cur, startW, startH))
        }
      }
      frameIdx++
      accLen = 0
    }
  }
  const code = await closed
  if (code !== 0) throw new Error(`ffmpeg failed (${code}): ${input.getStderr().trim()}`)
  if (feedError) throw feedError
  if (frameIdx !== count) throw new Error(`Snapshot pipeline got ${frameIdx} frames, expected ${count}`)
}

// Direct video-to-video streaming pipeline: decodes input video to rawvideo RGBA,
// runs queued JS/FFmpeg stages in memory, and encodes directly to MP4/WebM with no
// intermediate PNG frames written to disk.
async function runDirectVideoPipeline({ inFile, outFile, fps, format, startW, startH, audioFile, segments }) {
  if (segments.some((seg) => seg.type === 'snap')) {
    throw new Error('Direct video pipeline does not support snap markers')
  }
  const fpsStr = String(fps)
  const x264Preset = process.env.MEDIASCRIPT_X264_PRESET || 'veryfast'
  const vp9CpuUsed = process.env.MEDIASCRIPT_VP9_CPU_USED || '5'
  fs.mkdirSync(path.dirname(outFile), { recursive: true })

  const procs = []
  const transforms = []
  try {
    const rest = [...segments]
    let headFf = null
    if (rest.length > 0 && rest[0].type === 'ff') headFf = rest.shift()
    let tailFf = null
    if (rest.length > 0 && rest[rest.length - 1].type === 'ff') tailFf = rest.pop()

    const decodeFilter = headFf
      ? `fps=${fpsStr},${wrapFilter(headFf.filter)}`
      : `fps=${fpsStr},format=rgba`
    const input = runProcess([
      '-nostdin', '-hide_banner', '-loglevel', 'error',
      '-i', inFile,
      '-map', '0:v:0',
      '-vf', decodeFilter,
      '-fps_mode', 'cfr',
      '-f', 'rawvideo', '-pix_fmt', 'rgba', 'pipe:1',
    ], ['ignore', 'pipe', 'pipe'])
    procs.push(input)
    let stream = input.proc.stdout

    for (const seg of rest) {
      if (seg.type === 'js') {
        const kernels = seg.ops.map((op) => makeKernel(seg.inW, seg.inH, fps, op)).filter(Boolean)
        const wt = new KernelTransform(seg.inW, seg.inH, kernels)
        transforms.push(wt)
        stream = stream.pipe(wt)
      } else {
        const mid = runProcess([
          '-nostdin', '-hide_banner', '-loglevel', 'error',
          '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', `${seg.inW}x${seg.inH}`, '-r', fpsStr, '-i', 'pipe:0',
          '-filter_complex', `[0:v]${wrapFilter(seg.filter)}[vout]`, '-map', '[vout]',
          '-fps_mode', 'passthrough', '-f', 'rawvideo', '-pix_fmt', 'rgba', 'pipe:1',
        ], ['pipe', 'pipe', 'pipe'])
        procs.push(mid)
        mid.proc.stdin.on('error', () => {})
        stream.pipe(mid.proc.stdin)
        stream = mid.proc.stdout
      }
    }

    const lastW = rest.length > 0 ? rest[rest.length - 1].outW : (headFf ? headFf.outW : startW)
    const lastH = rest.length > 0 ? rest[rest.length - 1].outH : (headFf ? headFf.outH : startH)
    const encodeFilter = tailFf
      ? `${wrapFilter(tailFf.filter)},pad=ceil(iw/2)*2:ceil(ih/2)*2`
      : 'pad=ceil(iw/2)*2:ceil(ih/2)*2'

    const outArgs = [
      '-nostdin', '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', `${lastW}x${lastH}`, '-r', fpsStr, '-i', 'pipe:0',
    ]
    if (audioFile) {
      outArgs.push('-i', audioFile, '-map', '0:v:0', '-map', '1:a:0')
    }
    outArgs.push('-vf', encodeFilter)
    if (format === 'webm') {
      outArgs.push('-c:v', 'libvpx-vp9', '-deadline', 'good', '-cpu-used', vp9CpuUsed, '-row-mt', '1', '-pix_fmt', 'yuv420p', '-r', fpsStr)
      if (audioFile) {
        outArgs.push('-c:a', 'libopus', '-b:a', '128k', '-af', 'aresample=async=1:first_pts=0')
      }
    } else {
      outArgs.push('-c:v', 'libx264', '-preset', x264Preset, '-pix_fmt', 'yuv420p', '-r', fpsStr)
      if (audioFile) {
        outArgs.push('-c:a', 'aac', '-b:a', '192k', '-af', 'aresample=async=1:first_pts=0')
      }
      outArgs.push('-movflags', '+faststart')
    }
    outArgs.push(outFile)

    const output = runProcess(outArgs, ['pipe', 'ignore', 'pipe'])
    procs.push(output)
    output.proc.stdin.on('error', () => {})
    stream.pipe(output.proc.stdin)

    await new Promise((resolve, reject) => {
      let remaining = procs.length
      let failed = false
      const fail = (err) => {
        if (failed) return
        failed = true
        for (const child of children) {
          try { child.kill('SIGKILL') } catch {}
        }
        reject(err)
      }
      for (const p of procs) {
        p.proc.on('error', fail)
        p.proc.on('close', (code) => {
          remaining--
          if (code !== 0) {
            fail(new Error(`ffmpeg exited with ${code}: ${p.getStderr().trim()}`))
          } else if (remaining === 0 && !failed) {
            resolve()
          }
        })
      }
      for (const wt of transforms) {
        wt.on('error', fail)
      }
    })
  } catch (err) {
    for (const child of children) {
      try { child.kill('SIGKILL') } catch {}
    }
    // Wait for killed ffmpeg processes to exit so the partial output file is unlocked before unlinking.
    await Promise.all([...children].map((child) =>
      child.exitCode !== null || child.signalCode !== null
        ? Promise.resolve()
        : new Promise((resolve) => child.once('close', resolve))
    ))
    try { fs.rmSync(outFile, { force: true }) } catch {}
    throw err
  }
}

async function main() {
  if (process.argv[2] === '--stream-video') {
    const specPath = process.argv[3]
    if (!specPath) throw new Error('Usage: vegaswave.mjs --stream-video <spec-file>')
    const spec = parseStreamVideoSpec(specPath)
    await runDirectVideoPipeline(spec)
    return
  }
  const specPath = process.argv[2]
  if (!specPath) throw new Error('Usage: vegaswave.mjs <spec-file>')
  const { inDir, outDir, fps, count, startW, startH, segments } = parseSpec(specPath)
  const consume = process.env.VEGASWAVE_CONSUME_INPUT === '1'
  fs.mkdirSync(outDir, { recursive: true })

  if (segments.length === 0) {
    for (let i = 1; i <= count; i++) {
      const src = path.join(inDir, frameName(i))
      const dst = path.join(outDir, frameName(i))
      if (consume) fs.renameSync(src, dst)
      else fs.copyFileSync(src, dst)
    }
    return
  }

  const fpsStr = String(fps)
  const procs = []
  const transforms = []
  let feeding = null

  try {
    if (segments.some((seg) => seg.type === 'snap')) {
      await runSnapshotPipeline({ inDir, outDir, fps, count, startW, startH, segments, consume })
      return
    }
    // Pure FFmpeg chain: a single process straight from PNG sequence to PNG sequence.
    if (segments.length === 1 && segments[0].type === 'ff') {
      const seg = segments[0]
      const p = runProcess([
        '-nostdin', '-hide_banner', '-loglevel', 'error', '-y',
        ...pngInputArgs(fpsStr),
        '-filter_complex', `[0:v]${wrapFilter(seg.filter)}[vout]`, '-map', '[vout]',
        ...pngOutputArgs(outDir, count),
      ], ['pipe', 'ignore', 'pipe'])
      procs.push(p)
      p.proc.stdin.on('error', () => {})
      const closed = new Promise((resolve) => p.proc.on('close', resolve))
      feeding = feedFrames(inDir, count, p.proc.stdin, consume)
      const [code] = await Promise.all([closed, feeding.catch((err) => err)])
      if (code !== 0) throw new Error(`ffmpeg failed (${code}): ${p.getStderr().trim()}`)
      const feedErr = await feeding.then(() => null, (err) => err)
      if (feedErr) throw feedErr
      return
    }

    const rest = [...segments]
    // Fold a leading FFmpeg segment into the input PNG decoder and a trailing
    // FFmpeg segment into the output PNG encoder to avoid extra pipes.
    let headFf = null
    if (rest[0].type === 'ff') headFf = rest.shift()
    let tailFf = null
    if (rest.length > 0 && rest[rest.length - 1].type === 'ff') tailFf = rest.pop()

    const inArgs = [
      '-nostdin', '-hide_banner', '-loglevel', 'error',
      ...pngInputArgs(fpsStr),
    ]
    if (headFf) {
      inArgs.push('-filter_complex', `[0:v]${wrapFilter(headFf.filter)}[vout]`, '-map', '[vout]')
    } else {
      inArgs.push('-vf', 'format=rgba')
    }
    inArgs.push('-fps_mode', 'passthrough', '-f', 'rawvideo', '-pix_fmt', 'rgba', 'pipe:1')

    const input = runProcess(inArgs, ['pipe', 'pipe', 'pipe'])
    procs.push(input)
    input.proc.stdin.on('error', () => {})
    feeding = feedFrames(inDir, count, input.proc.stdin, consume)
    let stream = input.proc.stdout

    for (const seg of rest) {
      if (seg.type === 'js') {
        const kernels = seg.ops.map((op) => makeKernel(seg.inW, seg.inH, fps, op)).filter(Boolean)
        const wt = new KernelTransform(seg.inW, seg.inH, kernels)
        transforms.push(wt)
        stream = stream.pipe(wt)
      } else {
        const mid = runProcess([
          '-nostdin', '-hide_banner', '-loglevel', 'error',
          '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', `${seg.inW}x${seg.inH}`, '-r', fpsStr, '-i', 'pipe:0',
          '-filter_complex', `[0:v]${wrapFilter(seg.filter)}[vout]`, '-map', '[vout]',
          '-fps_mode', 'passthrough', '-f', 'rawvideo', '-pix_fmt', 'rgba', 'pipe:1',
        ], ['pipe', 'pipe', 'pipe'])
        procs.push(mid)
        mid.proc.stdin.on('error', () => {})
        stream.pipe(mid.proc.stdin)
        stream = mid.proc.stdout
      }
    }

    const lastW = rest.length > 0 ? rest[rest.length - 1].outW : (headFf ? headFf.outW : startW)
    const lastH = rest.length > 0 ? rest[rest.length - 1].outH : (headFf ? headFf.outH : startH)
    const outGraph = tailFf ? wrapFilter(tailFf.filter) : 'format=rgba'
    const output = runProcess([
      '-nostdin', '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', `${lastW}x${lastH}`, '-r', fpsStr, '-i', 'pipe:0',
      '-filter_complex', `[0:v]${outGraph}[vout]`, '-map', '[vout]',
      ...pngOutputArgs(outDir, count),
    ], ['pipe', 'ignore', 'pipe'])
    procs.push(output)
    output.proc.stdin.on('error', () => {})
    stream.pipe(output.proc.stdin)

    await new Promise((resolve, reject) => {
      let remaining = procs.length
      let failed = false
      for (const p of procs) {
        p.proc.on('error', (err) => {
          if (!failed) { failed = true; reject(err) }
        })
        p.proc.on('close', (code) => {
          remaining--
          if (code !== 0 && !failed) {
            failed = true
            reject(new Error(`ffmpeg exited with ${code}: ${p.getStderr().trim()}`))
          } else if (remaining === 0 && !failed) {
            resolve()
          }
        })
      }
      for (const wt of transforms) {
        wt.on('error', (err) => {
          if (!failed) { failed = true; reject(err) }
        })
      }
      feeding.catch((err) => {
        if (!failed) { failed = true; reject(err) }
      })
    })
  } catch (err) {
    for (const child of children) {
      try { child.kill('SIGKILL') } catch {}
    }
    try { fs.rmSync(outDir, { recursive: true, force: true }) } catch {}
    throw err
  }
}

main().catch((err) => {
  console.error(`Error: deferred video pipeline failed: ${err?.message || err}`)
  process.exit(1)
})
