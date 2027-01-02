import { createHash } from "node:crypto"
import { createWriteStream } from "node:fs"
import { copyFile, link, mkdir, readdir, rename, rm, stat } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import { Readable } from "node:stream"
import { pipeline } from "node:stream/promises"

const CACHE_DIR = path.join(tmpdir(), "mediascript-download-cache")
const CACHE_TTL_MS = 60 * 60 * 1000
const MAX_DOWNLOAD_BYTES = 200 * 1024 * 1024
const DOWNLOAD_TIMEOUT_MS = 30_000
const MAX_URLS_PER_SCRIPT = 16

const inflight = new Map<string, Promise<string | null>>()

export function urlKey(url: string) {
  return createHash("sha1").update(url).digest("hex")
}

export function findLoadUrls(script: string) {
  const urls = new Set<string>()
  for (const line of script.split("\n")) {
    const [command, source] = line.trim().split(/\s+/)
    if ((command === "load" || command === "loadveg") && source && /^https?:\/\//i.test(source)) urls.add(source)
  }
  return [...urls].slice(0, MAX_URLS_PER_SCRIPT)
}

async function isFresh(file: string) {
  try {
    const info = await stat(file)
    return info.size > 0 && Date.now() - info.mtimeMs < CACHE_TTL_MS
  } catch {
    return false
  }
}

async function pruneCache() {
  try {
    const now = Date.now()
    for (const name of await readdir(CACHE_DIR)) {
      const file = path.join(CACHE_DIR, name)
      const info = await stat(file).catch(() => null)
      if (info && now - info.mtimeMs > CACHE_TTL_MS) await rm(file, { force: true })
    }
  } catch {
    // cache dir may not exist yet
  }
}

async function download(url: string, dest: string) {
  const response = await fetch(url, {
    headers: { "User-Agent": "mediascript/1.0" },
    redirect: "follow",
    signal: AbortSignal.timeout(DOWNLOAD_TIMEOUT_MS),
  })
  if (!response.ok || !response.body) throw new Error(`HTTP ${response.status}`)
  const declared = Number(response.headers.get("content-length"))
  if (declared > MAX_DOWNLOAD_BYTES) throw new Error("file too large")

  let received = 0
  const body = Readable.fromWeb(response.body as import("node:stream/web").ReadableStream)
  body.on("data", (chunk: Buffer) => {
    received += chunk.length
    if (received > MAX_DOWNLOAD_BYTES) body.destroy(new Error("file too large"))
  })
  const partial = `${dest}.${process.pid}.${Date.now()}.part`
  try {
    await pipeline(body, createWriteStream(partial))
    await rename(partial, dest)
  } catch (error) {
    await rm(partial, { force: true })
    throw error
  }
}

function fetchToCache(url: string): Promise<string | null> {
  const cached = path.join(CACHE_DIR, urlKey(url))
  const pending = inflight.get(url)
  if (pending) return pending

  const task = (async () => {
    if (await isFresh(cached)) return cached
    await mkdir(CACHE_DIR, { recursive: true })
    void pruneCache()
    try {
      await download(url, cached)
      return cached
    } catch (error) {
      // The shell falls back to curl, which reports a readable error if the URL is really broken.
      console.log(`[mediascript] prefetch failed for ${url}: ${error instanceof Error ? error.message : error}`)
      return null
    }
  })().finally(() => inflight.delete(url))

  inflight.set(url, task)
  return task
}

/** Downloads every `load` URL in parallel into `dir`, named by the URL's sha1. */
export async function prefetchSources(script: string, dir: string) {
  const urls = findLoadUrls(script)
  if (urls.length === 0) return { count: 0, hits: 0 }
  await mkdir(dir, { recursive: true })
  let hits = 0
  await Promise.all(
    urls.map(async (url) => {
      const cached = await fetchToCache(url)
      if (!cached) return
      const dest = path.join(dir, urlKey(url))
      await link(cached, dest).catch(() => copyFile(cached, dest))
      hits++
    }),
  )
  return { count: urls.length, hits }
}
