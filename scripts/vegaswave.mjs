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

import fs from 'node:fs'
import path from 'node:path'
import { spawn } from 'node:child_process'
import { Transform } from 'node:stream'

// Horizontal-only wave (yi == 0): bit-identical to single-threaded ffmpeg geq
// with bilinear interpolation and mirrored edges.
function makeWaveX(W, H, fps, xs, xf, xi, xp) {
  const twoW = 2 * W
  const wMax = Math.max(0, W - 2)
  const hMax = Math.max(0, H - 2)
  const u0Row = new Int32Array(H)
  const dfRow = new Float64Array(H)
  const stride = W * 4
  const ax = xi * W
  const px = Math.PI * xf / H

  return function applyX(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const ph = xp + xs * t
    for (let y = 0; y < H; y++) {
      const dx = ax * Math.sin(px * y + ph)
      const d0 = Math.floor(dx)
      u0Row[y] = ((d0 % twoW) + twoW) % twoW
      dfRow[y] = dx - d0
    }
    for (let y = 0; y < H; y++) {
      const u0 = u0Row[y], df = dfRow[y]
      const srcRow = (y < hMax ? y : hMax) * stride
      const rowOff = y * stride
      for (let x = 0; x < W; x++) {
        let ux = x + u0
        if (ux >= twoW) ux -= twoW
        const fx0 = ux < W ? ux + df : (twoW - 1 - ux) - df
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

// Vertical-only wave (xi == 0): bit-identical to single-threaded geq.
function makeWaveY(W, H, fps, ys, yf, yi, yp) {
  const twoH = 2 * H
  const wMax = Math.max(0, W - 2)
  const hMax = Math.max(0, H - 2)
  const dyMod = new Int32Array(W)
  const dyF = new Float64Array(W)
  const stride = W * 4
  const ay = yi * H
  const py = Math.PI * yf / W

  return function applyY(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const ph = yp + ys * t
    for (let x = 0; x < W; x++) {
      const dy = ay * Math.sin(py * x + ph)
      const d0 = Math.floor(dy)
      dyMod[x] = ((d0 % twoH) + twoH) % twoH
      dyF[x] = dy - d0
    }
    for (let y = 0; y < H; y++) {
      const rowOff = y * stride
      for (let x = 0; x < W; x++) {
        let uy = y + dyMod[x]
        if (uy >= twoH) uy -= twoH
        const fy0 = uy < H ? uy + dyF[x] : (twoH - 1 - uy) - dyF[x]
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
function makeWave2D(W, H, fps, params) {
  const [xs, xf, xi, xp, ys, yf, yi, yp] = params.map(Number)
  const twoW = 2 * W, twoH = 2 * H
  const wMax = Math.max(0, W - 2), hMax = Math.max(0, H - 2)
  const u0Row = new Int32Array(H), dfRow = new Float64Array(H)
  const v0Col = new Int32Array(W), dfCol = new Float64Array(W)
  const stride = W * 4
  const ax = xi * W, px = Math.PI * xf / H
  const ay = yi * H, py = Math.PI * yf / W

  return function applyWave(src, dst, n) {
    const t = Math.floor((n / fps) * 1e9 + 0.5) / 1e9
    const phx = xp + xs * t, phy = yp + ys * t
    for (let y = 0; y < H; y++) {
      const dx = ax * Math.sin(px * y + phx)
      const d0 = Math.floor(dx)
      u0Row[y] = ((d0 % twoW) + twoW) % twoW
      dfRow[y] = dx - d0
    }
    for (let x = 0; x < W; x++) {
      const dy = ay * Math.sin(py * x + phy)
      const d0 = Math.floor(dy)
      v0Col[x] = ((d0 % twoH) + twoH) % twoH
      dfCol[x] = dy - d0
    }
    for (let y = 0; y < H; y++) {
      const u0 = u0Row[y], dfx = dfRow[y], rowOff = y * stride
      for (let x = 0; x < W; x++) {
        let ux = x + u0
        if (ux >= twoW) ux -= twoW
        const fx0 = ux < W ? ux + dfx : (twoW - 1 - ux) - dfx
        const fx = fx0 < 0 ? 0 : (fx0 > wMax ? wMax : fx0)
        const ix = fx | 0, axf = fx - ix

        let uy = y + v0Col[x]
        if (uy >= twoH) uy -= twoH
        const fy0 = uy < H ? uy + dfCol[x] : (twoH - 1 - uy) - dfCol[x]
        const fy = fy0 < 0 ? 0 : (fy0 > hMax ? hMax : fy0)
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

class WaveTransform extends Transform {
  constructor(W, H, fps, paramLists) {
    super()
    this.W = W
    this.H = H
    this.frameBytes = W * H * 4
    this.acc = Buffer.allocUnsafe(this.frameBytes)
    this.accLen = 0
    this.bufA = Buffer.allocUnsafe(this.frameBytes)
    this.bufB = Buffer.allocUnsafe(this.frameBytes)
    this.n = 0
    this.kernels = []
    for (const p of paramLists) {
      const k = makeWaveKernel(W, H, fps, p)
      if (k) this.kernels.push(k)
    }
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

  const segments = []
  for (let i = 6; i < lines.length; i++) {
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
      if (last && last.type === 'vw') last.stages.push(params)
      else segments.push({ type: 'vw', stages: [params] })
    }
  }

  let curW = startW, curH = startH
  for (const seg of segments) {
    seg.inW = curW
    seg.inH = curH
    if (seg.type === 'ff') {
      curW = seg.outW
      curH = seg.outH
    }
    seg.outW = curW
    seg.outH = curH
  }

  return { inDir, outDir, fps, count, startW, startH, segments }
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

async function main() {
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
      if (seg.type === 'vw') {
        const wt = new WaveTransform(seg.inW, seg.inH, fps, seg.stages)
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
