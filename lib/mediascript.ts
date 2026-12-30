import { spawn } from "node:child_process"
import { mkdtemp, readFile, rm, stat } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"

const SCRIPT_PATH = path.join(process.cwd(), "scripts", "mediascript.sh")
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

export async function runMediaScript(script: string) {
  if (activeRuns >= MAX_CONCURRENT_RUNS) {
    throw new MediaScriptError("Error: too many scripts running, try again shortly", 429)
  }
  activeRuns++
  const workDir = await mkdtemp(path.join(tmpdir(), "mediascript-run-"))
  try {
    const { stdout } = await runBash(script, workDir)
    const outputDir = path.join(workDir, "output") + path.sep
    const rendered = stdout
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.startsWith(outputDir))
      .at(-1)

    if (!rendered) {
      return { kind: "text" as const, text: stdout.trim() || "Script finished without rendering anything." }
    }
    const fileStat = await stat(rendered)
    if (!fileStat.isFile()) throw new MediaScriptError("Error: rendered output is missing", 500)

    const ext = path.extname(rendered).slice(1).toLowerCase()
    return {
      kind: "file" as const,
      body: await readFile(rendered),
      contentType: MIME_BY_EXT[ext] ?? "application/octet-stream",
      filename: `output.${ext}`,
    }
  } finally {
    activeRuns--
    await rm(workDir, { recursive: true, force: true })
  }
}
