import { spawn } from "node:child_process"
import { mkdtemp, readFile, rm, stat } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import { prefetchSources } from "./prefetch"

const SCRIPT_PATH = path.join(process.cwd(), "scripts", "mediascript.sh")
const VEGASWAVE_HELPER_PATH = path.join(process.cwd(), "scripts", "vegaswave.mjs")
const VEGRENDER_HELPER_PATH = path.join(process.cwd(), "scripts", "vegrender.mjs")
// Kept just under the route's maxDuration (300s) so the error reaches the client before the function is killed.
const TIMEOUT_MS = 285_000
const MAX_OUTPUT_CHARS = 10 * 1024 * 1024
const MAX_SCRIPT_LENGTH = 20_000
const MAX_CONCURRENT_RUNS = 4

const MIME_BY_EXT: Record<string, string> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  webp: "image/webp",
  svg: "image/svg+xml",
  gif: "image/gif",
  mp4: "video/mp4",
  webm: "video/webm",
  mp3: "audio/mpeg",
  aac: "audio/aac",
  wav: "audio/wav",
  ogg: "audio/ogg",
  flac: "audio/flac",
}

let activeRuns = 0

export class MediaScriptError extends Error {
  constructor(
    message: string,
    readonly status: number,
  ) {
    super(message)
  }
}

export function decodeScript(segments: string[]): string {
  const encoded = segments.map(decodeURIComponent).join("/").replace(/-/g, "+").replace(/_/g, "/")
  if (!/^[A-Za-z0-9+/]+=*$/.test(encoded)) {
    throw new MediaScriptError("Error: path is not valid base64", 400)
  }
  const script = Buffer.from(encoded, "base64").toString("utf8")
  if (!script.trim()) throw new MediaScriptError("Error: decoded script is empty", 400)
  if (script.length > MAX_SCRIPT_LENGTH) {
    throw new MediaScriptError(`Error: script is longer than ${MAX_SCRIPT_LENGTH} characters`, 413)
  }
  return script
}

function runBash(script: string, workDir: string): Promise<{ stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    // detached puts bash in its own process group so a timeout also kills ffmpeg/ImageMagick/curl children.
    const child = spawn("bash", [SCRIPT_PATH, script], {
      cwd: workDir,
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
      env: {
        PATH: process.env.PATH ?? "/usr/local/bin:/usr/bin:/bin",
        HOME: workDir,
        TMPDIR: workDir,
        MEDIASCRIPT_IMAGES_PATH: path.join(workDir, "images"),
        MEDIASCRIPT_OUTPUT_PATH: path.join(workDir, "output"),
        MEDIASCRIPT_REMOTE_ONLY: "1",
        MEDIASCRIPT_PREFETCH_DIR: path.join(workDir, "prefetch"),
        MEDIASCRIPT_NODE_BIN: process.execPath,
        MEDIASCRIPT_VEGASWAVE_PATH: VEGASWAVE_HELPER_PATH,
        MEDIASCRIPT_VEGRENDER_PATH: VEGRENDER_HELPER_PATH,
        ...(process.env.MEDIASCRIPT_JOBS ? { MEDIASCRIPT_JOBS: process.env.MEDIASCRIPT_JOBS } : {}),
        ...(process.env.MEDIASCRIPT_X264_PRESET
          ? { MEDIASCRIPT_X264_PRESET: process.env.MEDIASCRIPT_X264_PRESET }
          : {}),
        ...(process.env.MEDIASCRIPT_VP9_CPU_USED
          ? { MEDIASCRIPT_VP9_CPU_USED: process.env.MEDIASCRIPT_VP9_CPU_USED }
          : {}),
        NODE_ENV: process.env.NODE_ENV,
      },
    })

    let stdout = ""
    let stderr = ""
    let timedOut = false
    const append = (current: string, chunk: Buffer) =>
      current.length < MAX_OUTPUT_CHARS ? current + chunk.toString("utf8") : current
    child.stdout.on("data", (chunk: Buffer) => (stdout = append(stdout, chunk)))
    child.stderr.on("data", (chunk: Buffer) => (stderr = append(stderr, chunk)))

    const killGroup = () => {
      try {
        if (child.pid) process.kill(-child.pid, "SIGKILL")
      } catch {
        // group already exited
      }
    }
    const timer = setTimeout(() => {
      timedOut = true
      killGroup()
    }, TIMEOUT_MS)

    child.on("error", (error) => {
      clearTimeout(timer)
      reject(new MediaScriptError(error.message, 500))
    })
    child.on("close", (code) => {
      clearTimeout(timer)
      killGroup()
      if (timedOut) {
        reject(new MediaScriptError(`Error: script timed out after ${TIMEOUT_MS / 1000}s`, 408))
      } else if (code !== 0) {
        reject(new MediaScriptError(stderr.trim() || `Error: script exited with code ${code}`, 422))
      } else {
        resolve({ stdout, stderr })
      }
    })
  })
}

type ProbeStream = {
  codec_type?: string
  width?: number
  height?: number
  nb_read_packets?: string
  sample_rate?: string
  channels?: number
}

type MediaProbe = {
  width?: number
  height?: number
  frames?: number
  duration?: number
  hasVideo: boolean
  hasAudio: boolean
  sampleRate?: number
  channels?: number
}

function probeMedia(filePath: string): Promise<MediaProbe | null> {
  return new Promise((resolve) => {
    const child = spawn(
      "ffprobe",
      [
        "-v",
        "error",
        "-count_packets",
        "-show_entries",
        "stream=codec_type,width,height,nb_read_packets,sample_rate,channels:format=duration",
        "-of",
        "json",
        filePath,
      ],
      { stdio: ["ignore", "pipe", "ignore"] },
    )
    let out = ""
    child.stdout.on("data", (chunk: Buffer) => (out += chunk.toString("utf8")))
    const timer = setTimeout(() => child.kill("SIGKILL"), 10_000)
    child.on("error", () => {
      clearTimeout(timer)
      resolve(null)
    })
    child.on("close", (code) => {
      clearTimeout(timer)
      if (code !== 0) return resolve(null)
      try {
        const data = JSON.parse(out) as { streams?: ProbeStream[]; format?: { duration?: string } }
        const streams = data.streams ?? []
        const video = streams.find((s) => s.codec_type === "video")
        const audio = streams.find((s) => s.codec_type === "audio")
        const duration = Number(data.format?.duration)
        resolve({
          width: video?.width,
          height: video?.height,
          frames: video?.nb_read_packets ? Number(video.nb_read_packets) : undefined,
          duration: Number.isFinite(duration) && duration > 0 ? duration : undefined,
          hasVideo: Boolean(video),
          hasAudio: Boolean(audio),
          sampleRate: audio?.sample_rate ? Number(audio.sample_rate) : undefined,
          channels: audio?.channels,
        })
      } catch {
        resolve(null)
      }
    })
  })
}

function formatBytes(bytes: number) {
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

function formatSeconds(seconds: number) {
  const rounded = seconds < 10 ? Math.round(seconds * 10) / 10 : Math.round(seconds)
  return `${rounded} ${rounded === 1 ? "second" : "seconds"}`
}

function describeRender(contentType: string, size: number, elapsedMs: number, probe: MediaProbe | null) {
  const parts: string[] = []
  const isAudioOnly = contentType.startsWith("audio/")
  const isAnimated = contentType === "image/gif" || contentType.startsWith("video/")

  if (probe?.hasVideo && probe.width && probe.height && !isAudioOnly) {
    parts.push(`${probe.width}x${probe.height}`)
  }
  if (isAnimated && probe?.frames) {
    parts.push(`${probe.frames} ${probe.frames === 1 ? "frame" : "frames"}`)
  }
  if ((isAnimated || isAudioOnly) && probe?.duration) {
    parts.push(`${probe.duration.toFixed(2)}s long`)
  }
  if (isAnimated && probe?.frames && probe.duration) {
    parts.push(`${Math.round((probe.frames / probe.duration) * 10) / 10} fps`)
  }
  if (isAudioOnly) {
    if (probe?.sampleRate) parts.push(`${probe.sampleRate} Hz`)
    if (probe?.channels) parts.push(probe.channels === 1 ? "mono" : probe.channels === 2 ? "stereo" : `${probe.channels} channels`)
  } else if (contentType.startsWith("video/")) {
    parts.push(probe?.hasAudio ? "with audio" : "no audio")
  }
  parts.push(formatBytes(size))
  parts.push(`took ${formatSeconds(elapsedMs / 1000)}`)
  return `${contentType}: ${parts.join(", ")}`
}

type RenderResult = Awaited<ReturnType<typeof renderScript>>

// Discord and other embed crawlers often request the same link several times at once;
// share one render between those identical requests instead of rendering it repeatedly.
const pendingRenders = new Map<string, Promise<RenderResult>>()

export function runMediaScript(script: string): Promise<RenderResult> {
  const pending = pendingRenders.get(script)
  if (pending) return pending
  const task = renderScript(script).finally(() => pendingRenders.delete(script))
  pendingRenders.set(script, task)
  return task
}

async function renderScript(script: string) {
  if (activeRuns >= MAX_CONCURRENT_RUNS) {
    throw new MediaScriptError("Error: too many scripts running, try again shortly", 429)
  }
  activeRuns++
  const startedAt = performance.now()
  const workDir = await mkdtemp(path.join(tmpdir(), "mediascript-run-"))
  try {
    const prefetchStart = performance.now()
    const prefetch = await prefetchSources(script, path.join(workDir, "prefetch"))
    if (prefetch.count > 0) {
      console.log(
        `[mediascript] prefetched ${prefetch.hits}/${prefetch.count} sources in ${formatSeconds((performance.now() - prefetchStart) / 1000)}`,
      )
    }
    const { stdout } = await runBash(script, workDir)
    const outputDir = path.join(workDir, "output") + path.sep
    const rendered = stdout
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.startsWith(outputDir))
      .at(-1)

    if (!rendered) {
      const text = stdout.trim() || "Script finished without rendering anything."
      const log = `text/plain: ${formatBytes(Buffer.byteLength(text))}, took ${formatSeconds((performance.now() - startedAt) / 1000)}`
      console.log(`[mediascript] render finished ${log}`)
      return { kind: "text" as const, text, log }
    }
    const fileStat = await stat(rendered)
    if (!fileStat.isFile()) throw new MediaScriptError("Error: rendered output is missing", 500)

    const ext = path.extname(rendered).slice(1).toLowerCase()
    const contentType = MIME_BY_EXT[ext] ?? "application/octet-stream"
    const body = await readFile(rendered)
    const elapsedMs = performance.now() - startedAt
    const probe = contentType === "image/svg+xml" ? null : await probeMedia(rendered)
    const log = describeRender(contentType, fileStat.size, elapsedMs, probe)
    console.log(`[mediascript] render finished ${log}`)
    return {
      kind: "file" as const,
      body,
      contentType,
      filename: `output.${ext}`,
      log,
    }
  } catch (error) {
    const elapsed = formatSeconds((performance.now() - startedAt) / 1000)
    const reason = error instanceof Error ? error.message.split("\n")[0] : String(error)
    console.log(`[mediascript] render failed after ${elapsed}: ${reason}`)
    throw error
  } finally {
    activeRuns--
    await rm(workDir, { recursive: true, force: true })
  }
}
