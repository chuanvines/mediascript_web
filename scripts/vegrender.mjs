// vegrender.mjs - plays a Vegas Pro project (.veg) back with your media in every clip.
// usage: node vegrender.mjs PROJECT.veg OUT.mp4 CUTOFF(0|1) (VIDEO FPS AUDIO)...
//   VIDEO: video file, image, frame pattern or "-"; AUDIO: file or "-". One triple per media key.
// The .veg layout is undocumented and was worked out from Vegas 13 files. Anything not read here is ignored.
import { readFileSync, writeFileSync, statSync } from "node:fs"
import { spawn, spawnSync } from "node:child_process"
import { once } from "node:events"

const fail = (m) => { console.error("Error: " + m); process.exit(1) }
const [vegPath, outPath, cutoffArg, ...mediaArgs] = process.argv.slice(2)
const d = readFileSync(vegPath)
if (d.length < 40 || d.toString("latin1", 0, 4) !== "riff") fail("not a Vegas project (.veg)")

// ---------- Parse (Sony Wave64 chunks) ----------
function kids(off, end) {
  const out = []
  while (off + 24 <= end) {
    const size = Number(d.readBigUInt64LE(off + 16))
    if (size < 24 || off + size > end) break
    const tag = d.toString("hex", off, off + 4)
    const list = tag === "6c697374" // "list"
    out.push(list ? { tag: d.toString("hex", off + 24, off + 28), s: off + 40, e: off + size, list } : { tag, s: off + 24, e: off + size, list })
    off += Math.ceil(size / 8) * 8
  }
  return out
}
const ch = (c) => (c?.list ? kids(c.s, c.e) : [])
const body = (c) => d.subarray(c.s, c.e)
const child = (c, tag) => ch(c).find((x) => x.tag === tag)
const ticks = (b, o) => Number(b.readBigUInt64LE(o)) / 1e7
const utf16 = (s) => Buffer.from(s, "utf16le")

const root = kids(40, d.length)
const head = body(root[0])
const fps = head.readDoubleLE(16)
const dims = head.indexOf(Buffer.from([0x40, 3, 0, 0]))
const PW = dims >= 0 ? head.readUInt32LE(dims + 4) : 1920
const PH = dims >= 0 ? head.readUInt32LE(dims + 8) : 1080
if (!(fps > 1 && fps <= 120) || !(PW > 0 && PH > 0)) fail("unsupported project header")

const GENERATED = /VEGAS Titles|\(Legacy\) Text|Solid Color|Noise Texture|Checkerboard|Test Pattern|Color Gradient/i
const skipped = new Set()

function panCrop(fx) {
  const b = body(fx), keys = []
  for (let p = b.indexOf("POSK"); p >= 0; p = b.indexOf("POSK", p + 4)) {
    const o = p + 8
    if (b.readUInt32LE(p + 4) < 64 || o + 64 > b.length) continue
    const [w, h, cx, cy, angle] = [20, 28, 36, 44, 52].map((k) => b.readDoubleLE(o + k))
    if (w && h) keys.push({ t: b.readUInt32LE(o) / 1e7, w, h, cx, cy, angle })
  }
  return keys.sort((a, b) => a.t - b.t)
}

function linearBlur(fx) {
  for (const c of ch(fx)) {
    const b = body(c)
    if (b.indexOf(utf16("linearblur")) < 0) { skipped.add("an unsupported video effect"); continue }
    const value = (name) => { const p = b.indexOf(utf16(name + "\0")); return p < 0 ? 0 : b.readDoubleLE(p + (name.length + 1) * 2) }
    return { angle: (value("Angle") * Math.PI) / 180, amount: value("Amount") }
  }
  return null
}

function pitchPlugin(fx) {
  let semis = 0
  for (const c of ch(fx)) {
    const b = body(c)
    if (b.indexOf(utf16("Pitch Shift")) < 0) { skipped.add("an unsupported audio effect"); continue }
    const p = b.lastIndexOf(Buffer.from("f82f4441", "hex"))
    const ratio = p >= 20 ? b.readDoubleLE(p - 20) : 1
    if (ratio >= 0.25 && ratio <= 4) semis += 12 * Math.log2(ratio)
  }
  return semis
}

function readEvent(ev) {
  const parts = ch(ev)
  const h = parts.find((x) => x.tag === "6a208d16")
  const take = parts.filter((x) => x.tag === "6d208d16").at(-1)
  if (!h || !take || h.e - h.s < 152) return null
  const b = body(h), t = body(take)
  const e = {
    start: ticks(b, 16), len: ticks(b, 24), rate: b.readDoubleLE(40),
    audio: b.readUInt32LE(68) >>> 28 === 2, fadeIn: ticks(b, 136), fadeOut: ticks(b, 144),
    offset: ticks(t, 24), name: (t.toString("utf16le", 40 + (t.length % 2)).match(/[^\x00-\x1f]{4,}/) || [""])[0],
    crop: [], size: null, blur: null, semis: 0,
  }
  if (!(e.rate >= 0.01 && e.rate <= 100)) e.rate = 1
  for (const p of parts) {
    if (p.tag === "ffac4b88") {
      e.crop = panCrop(p)
      const f = body(p)
      if (f.length >= 72) {
        const w = f.readUInt32LE(64), h = f.readUInt32LE(68)
        if (w > 0 && h > 0 && w <= 16384 && h <= 16384) e.size = [w, h]
      }
    }
    if (p.tag === "e4e4f01a") e.blur = linearBlur(p)
    if (p.tag === "ce956ab6") e.semis += pitchPlugin(p)
    if (p.tag === "2ad84ad5") for (const c of ch(p)) if (c.e - c.s >= 28) {
      const s = body(c).readDoubleLE(20)
      if (Math.abs(s) <= 48) e.semis += s
    }
  }
  return e
}

function readTrack(tr) {
  const track = { events: [], motion: null, add: false, level: 1, channel: -1 }
  for (const c of ch(tr)) {
    if (c.tag === "49076c4d" && c.list) {
      for (const ev of ch(c)) { const e = readEvent(ev); if (e) track.events.push(e) }
    } else if (c.tag === "286cd469") {
      const b = body(c)
      const level = b.length >= 132 ? b.readFloatLE(128) : 1 // track composite level
      if (level >= 0 && level <= 1) track.level = level
      track.add = b.length >= 28 && b.readUInt32LE(b.length - 28) === 1 && b.readUInt32LE(b.length - 24) === 2
    } else if (c.tag === "87f94dd2") {
      const m = child(c, "d81569cd")
      if (m && m.e - m.s >= 136) {
        const v = (i) => body(m).readDoubleLE(48 + 8 * i)
        track.motion = { x: v(5), y: v(6), w: v(9), h: v(10) }
      }
    } else if (c.tag === "e5e4f01a") {
      for (const fx of ch(c)) {
        const b = body(fx)
        const channel = ["rojo", "verde", "azul"].findIndex((n, i) => b.indexOf(utf16("Sólo " + n)) >= 0 || b.indexOf(utf16(["Red", "Green", "Blue"][i] + " Only")) >= 0)
        if (channel >= 0) track.channel = channel
        else if (b.indexOf(utf16("(Predeterminado)")) >= 0) track.channel = 3 // matched to a render: red and green
        else skipped.add("an unsupported track effect")
      }
    }
  }
  return track
}

const timeline = root.find((x) => x.tag === "47076c4d") || fail("no timeline found in the project")
const trackChunks = ch(timeline).filter((x) => x.tag === "48076c4d")
if (trackChunks.length > 512) fail("the project has more than 512 tracks")
const tracks = trackChunks.map(readTrack)
const all = tracks.flatMap((t) => t.events)
if (all.length > 20000) fail("the project has more than 20000 events")
if (!all.length) fail("no events found (only Vegas 13 style projects are read)")
// Events without Pan/Crop data use the size most events were saved with.
const sizes = new Map()
for (const e of all) if (e.size) sizes.set(String(e.size), (sizes.get(String(e.size)) || 0) + 1)
const commonSize = [...sizes].sort((a, b) => b[1] - a[1])[0]?.[0].split(",").map(Number) || [PW, PH]

let projectEnd = 0
for (const t of tracks) {
  for (const e of t.events) projectEnd = Math.max(projectEnd, e.start + e.len)
  t.events = t.events.filter((e) => {
    if (GENERATED.test(e.name)) { skipped.add("generated media (titles, text, solids)"); return false }
    return true
  }).sort((a, b) => a.start - b.start)
  t.events.forEach((e, i) => {
    e.end = e.start + e.len
    const next = t.events[i + 1]
    if (cutoffArg === "1" && next && next.start < e.end && !(next.fadeIn > 0)) e.end = next.start
  })
}
const clips = tracks.flatMap((t) => t.events).sort((a, b) => a.start - b.start)
const duration = Math.min(600, projectEnd)
if (!clips.length || !(duration > 0)) fail("nothing to play in this project")

// ---------- Media ----------
const media = []
for (let i = 0; i + 2 < mediaArgs.length; i += 3) {
  const [video, mfps, audio] = mediaArgs.slice(i, i + 3)
  media.push({ video: video === "-" ? null : video, fps: Number(mfps) || 0, audio: audio === "-" ? null : audio })
}
// Several media keys: project files are shared out between them in the order they first play.
const names = [...new Set(clips.map((e) => e.name))]
for (const e of clips) {
  e.media = media[names.indexOf(e.name) % media.length]
  e.need = e.offset + (e.end - e.start) * e.rate
}

function ffmpeg(args, maxBuffer = 1 << 30) {
  const r = spawnSync("ffmpeg", ["-nostdin", "-hide_banner", "-loglevel", "error", ...args], { maxBuffer })
  if (r.status !== 0) fail("ffmpeg failed: " + (r.stderr?.toString().trim() || r.error?.message))
  return r.stdout
}
function probe(path) {
  const r = spawnSync("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0:s=x", path])
  return r.stdout.toString().trim().split("x").map(Number)
}

const fit = Math.min(1, 1280 / PW, 720 / PH)
const W = Math.round((PW * fit) / 2) * 2, H = Math.round((PH * fit) / 2) * 2

for (const m of media) {
  if (!m.video) continue
  const need = Math.max(0.1, ...clips.filter((e) => e.media === m && !e.audio).map((e) => e.need))
  const pattern = m.video.includes("%")
  const [mw, mh] = probe(pattern ? m.video.replace("%06d", "000001") : m.video)
  if (!mw || !mh) fail("could not read the media's picture")
  let scale = Math.min(1, W / mw, H / mh)
  const rate = m.fps || fps
  // Keep the decoded frames of all media together under about 250 MB.
  scale *= Math.min(1, Math.sqrt(2.5e8 / media.length / (Math.min(need, 600) * rate * mw * mh * scale * scale * 3)))
  m.w = Math.max(2, Math.round(mw * scale)); m.h = Math.max(2, Math.round(mh * scale))
  m.rate = rate
  const input = pattern ? ["-framerate", String(rate), "-start_number", "1", "-i", m.video] : ["-i", m.video]
  m.frames = ffmpeg([...input, "-t", String(need), "-vf", `scale=${m.w}:${m.h}`, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], 3e8)
  m.count = Math.floor(m.frames.length / (m.w * m.h * 3))
  if (!m.count) fail("no frames in the media")
}

// ---------- Audio ----------
const SR = 48000
const total = Math.ceil(duration * SR)
const mix = new Float32Array(total * 2)
// Events that share a pitch and speed share one converted copy of the sound. Only as much of it as
// they play is converted, and only one copy is held at a time: long media would fill the memory.
const groups = new Map()
for (const e of clips) {
  if (!e.audio || !e.media.audio || e.start >= duration) continue
  const key = `${media.indexOf(e.media)}|${e.semis.toFixed(3)}|${e.rate.toFixed(6)}`
  if (!groups.has(key)) groups.set(key, [])
  groups.get(key).push(e)
}
function convert(path, semis, rate, seconds) {
  const p = 2 ** (semis / 12)
  let tempo = rate / p
  const filters = [`aresample=${SR}`]
  if (Math.abs(p - 1) > 1e-4) filters.push(`asetrate=${Math.round(SR * p)}`, `aresample=${SR}`)
  else tempo = rate
  while (tempo < 0.5) { filters.push("atempo=0.5"); tempo /= 0.5 }
  while (tempo > 100) { filters.push("atempo=100"); tempo /= 100 }
  if (Math.abs(tempo - 1) > 1e-4) filters.push(`atempo=${tempo}`)
  const raw = ffmpeg(["-i", path, "-map", "0:a:0", "-af", filters.join(","), "-t", String(seconds), "-ac", "2", "-f", "s16le", "-"], 2.5e8)
  return new Int16Array(raw.buffer, raw.byteOffset, (raw.length - (raw.length % 4)) / 2)
}
let sounds = 0
for (const group of groups.values()) {
  const { media: m, semis, rate } = group[0]
  const seconds = Math.min(600, Math.max(...group.map((e) => e.offset / rate + (e.end - e.start))) + 0.1)
  const src = convert(m.audio, semis, rate, seconds)
  const frames = src.length / 2 // shorter than asked for when the media ends first, so it loops
  if (!frames) continue
  for (const e of group) {
    sounds++
    const from = Math.round(e.start * SR), n = Math.min(total - from, Math.round((e.end - e.start) * SR))
    const off = Math.round((e.offset / e.rate) * SR)
    // 2 ms edges keep cut points from clicking.
    const fi = Math.max(96, e.fadeIn * SR), fo = Math.max(96, e.fadeOut * SR)
    for (let i = 0; i < n; i++) {
      const g = Math.min(1, i / fi, (n - i) / fo) / 32768
      const k = ((off + i) % frames) * 2
      mix[(from + i) * 2] += src[k] * g
      mix[(from + i) * 2 + 1] += src[k + 1] * g
    }
  }
}
for (let i = 0; i < mix.length; i++) mix[i] = mix[i] > 1 ? 1 : mix[i] < -1 ? -1 : mix[i]

// ---------- Video ----------
function cropAt(keys, t, [sw, sh]) {
  if (!keys.length) return { w: sw, h: sh, cx: sw / 2, cy: sh / 2, angle: 0 }
  let i = keys.findIndex((k) => k.t > t)
  if (i === 0) return keys[0]
  if (i < 0) return keys.at(-1)
  const a = keys[i - 1], b = keys[i], f = (t - a.t) / (b.t - a.t)
  const o = {}
  for (const k of ["w", "h", "cx", "cy", "angle"]) o[k] = a[k] + (b[k] - a[k]) * f
  return o
}

// A layer maps each output pixel (x,y) to media pixel (a*x+b*y+c, d*x+e*y+f).
function layerFor(track, e, t) {
  const m = e.media
  if (!m.frames) return null
  const local = t - e.start
  const mot = track.motion
  const mw = mot ? mot.w * H : W, mh = mot ? mot.h * H : H
  const mx = W / 2 + (mot ? (mot.x * H) / 2 : 0), my = H / 2 - (mot ? (mot.y * H) / 2 : 0)
  if (!mw || !mh) return null
  const x0 = Math.max(0, Math.round(mx - Math.abs(mw) / 2)), x1 = Math.min(W, Math.round(mx + Math.abs(mw) / 2))
  const y0 = Math.max(0, Math.round(my - Math.abs(mh) / 2)), y1 = Math.min(H, Math.round(my + Math.abs(mh) / 2))
  if (x0 >= x1 || y0 >= y1) return null
  const size = e.size || commonSize
  const c = cropAt(e.crop, local, size)
  const cos = Math.cos(c.angle), sin = Math.sin(c.angle), kx = m.w / size[0], ky = m.h / size[1]
  // The crop rectangle is fitted into the frame without changing its shape; a negative side flips.
  const s = Math.min(Math.abs(mw / c.w), Math.abs(mh / c.h))
  const ux = (Math.sign(c.w) * Math.sign(mw)) / s, vy = (Math.sign(c.h) * Math.sign(mh)) / s // source pixels per output pixel
  const u0 = (0.5 - mx) * ux, v0 = (0.5 - my) * vy
  let alpha = 1
  if (e.fadeIn > 0) alpha = Math.min(alpha, (local + 0.5 / fps) / e.fadeIn)
  if (e.fadeOut > 0) alpha = Math.min(alpha, (e.end - t) / e.fadeOut)
  let source = e.offset + local * e.rate
  const frame = Math.floor(source * m.rate + 1e-6) % m.count
  const taps = [0]
  if (e.blur?.amount > 0) {
    taps.length = 0
    for (let i = 0; i < 6; i++) taps.push((i / 5 - 0.5) * e.blur.amount)
  }
  return {
    x0, x1, y0, y1, alpha: Math.max(0, alpha) * track.level, add: track.add, channel: track.channel,
    a: cos * ux * kx, b: -sin * vy * kx, c: (c.cx + cos * u0 - sin * v0) * kx,
    d: sin * ux * ky, e: cos * vy * ky, f: (c.cy + sin * u0 + cos * v0) * ky,
    src: m.frames, base: frame * m.w * m.h * 3, sw: m.w, sh: m.h,
    taps: taps.map((k) => ({ x: k * m.w * Math.cos(e.blur?.angle || 0), y: k * m.h * Math.sin(e.blur?.angle || 0) })),
  }
}

// True when the layer alone hides everything under it.
function covers(l) {
  if (l.add || l.alpha < 1 || l.x0 > 0 || l.y0 > 0 || l.x1 < W || l.y1 < H) return false
  return [[0, 0], [W - 1, 0], [0, H - 1], [W - 1, H - 1]].every(([x, y]) => {
    const u = l.a * x + l.b * y + l.c, v = l.d * x + l.e * y + l.f
    return u >= 0 && u < l.sw && v >= 0 && v < l.sh
  })
}

function draw(out, l) {
  const { src, base, sw, sh, taps, alpha, add, channel } = l
  const n = taps.length, opaque = !add && alpha >= 1
  for (let y = l.y0; y < l.y1; y++) {
    let u = l.a * l.x0 + l.b * y + l.c, v = l.d * l.x0 + l.e * y + l.f
    let o = (y * W + l.x0) * 3
    for (let x = l.x0; x < l.x1; x++, u += l.a, v += l.d, o += 3) {
      if (u < 0 || u >= sw || v < 0 || v >= sh) continue
      let r, g, b
      if (n === 1) {
        const p = base + ((v | 0) * sw + (u | 0)) * 3
        r = src[p]; g = src[p + 1]; b = src[p + 2]
      } else {
        r = g = b = 0
        for (let i = 0; i < n; i++) {
          let tu = u + taps[i].x, tv = v + taps[i].y
          tu = tu < 0 ? 0 : tu >= sw ? sw - 1 : tu | 0
          tv = tv < 0 ? 0 : tv >= sh ? sh - 1 : tv | 0
          const p = base + (tv * sw + tu) * 3
          r += src[p]; g += src[p + 1]; b += src[p + 2]
        }
        r /= n; g /= n; b /= n
      }
      if (channel === 0) g = b = 0
      else if (channel === 1) r = b = 0
      else if (channel === 2) r = g = 0
      else if (channel === 3) b = 0
      if (opaque) { out[o] = r; out[o + 1] = g; out[o + 2] = b }
      else if (add) { out[o] += r * alpha; out[o + 1] += g * alpha; out[o + 2] += b * alpha }
      else { out[o] += (r - out[o]) * alpha; out[o + 1] += (g - out[o + 1]) * alpha; out[o + 2] += (b - out[o + 2]) * alpha }
    }
  }
}

const wavPath = outPath + ".pcm"
const withSound = sounds > 0
if (withSound) writeFileSync(wavPath, Buffer.from(mix.buffer))
const hasVideo = media.some((m) => m.frames)
if (!hasVideo && !withSound) fail("the media has nothing this project can play")

const enc = spawn("ffmpeg", [
  "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
  "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", `${W}x${H}`, "-r", String(fps), "-i", "-",
  ...(withSound ? ["-f", "f32le", "-ar", String(SR), "-ac", "2", "-i", wavPath, "-c:a", "aac", "-b:a", "192k"] : []),
  "-c:v", "libx264", "-preset", process.env.MEDIASCRIPT_X264_PRESET || "veryfast", "-pix_fmt", "yuv420p",
  "-t", String(duration), "-movflags", "+faststart", outPath,
], { stdio: ["pipe", "ignore", "inherit"] })
enc.stdin.on("error", () => {})
const closed = once(enc, "close")

// Bottom track first: track 0 is the top of the Vegas timeline.
const cursors = tracks.map(() => 0)
const nframes = Math.ceil(duration * fps - 1e-6)
for (let n = 0; n < nframes && enc.exitCode === null; n++) {
  const t = n / fps + 1e-6
  const layers = []
  for (let i = tracks.length - 1; i >= 0; i--) {
    const ev = tracks[i].events
    while (cursors[i] < ev.length && ev[cursors[i]].end <= t) cursors[i]++
    for (let j = cursors[i]; j < ev.length && ev[j].start <= t; j++) {
      if (ev[j].audio || ev[j].end <= t) continue
      const l = layerFor(tracks[i], ev[j], t)
      if (l) layers.push(l)
    }
  }
  let first = layers.length - 1
  while (first > 0 && !covers(layers[first])) first--
  const out = new Uint8ClampedArray(W * H * 3)
  for (const l of layers.slice(Math.max(0, first)).slice(-32)) draw(out, l)
  if (!enc.stdin.write(Buffer.from(out.buffer))) await Promise.race([once(enc.stdin, "drain"), closed])
}
enc.stdin.end()
const [code] = await closed
if (code !== 0) fail("ffmpeg could not encode the result")
if (skipped.size) console.error("vegrender skipped: " + [...skipped].join(", "))