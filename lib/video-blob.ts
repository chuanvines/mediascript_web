import { createHash } from "node:crypto"
import { list, put } from "@vercel/blob"

const RENDER_PREFIX = "renders/"
const STATUS_FILENAME = "status.json"

export type RenderStatus =
  | { status: "pending"; startedAt: number }
  | {
      status: "ready"
      startedAt: number
      finishedAt: number
      log: string
      url?: string
      contentType?: string
      filename?: string
      text?: string
    }
  | { status: "error"; startedAt: number; finishedAt: number; error: string }

export function isBlobConfigured() {
  return Boolean(process.env.BLOB_READ_WRITE_TOKEN)
}

export function isVideoType(contentType: string) {
  return contentType.startsWith("video/")
}

function renderFolder(script: string) {
  return `${RENDER_PREFIX}${createHash("sha256").update(script).digest("hex")}/`
}

export async function findCachedVideo(script: string): Promise<string | null> {
  const { blobs } = await list({ prefix: renderFolder(script), limit: 10 })
  const media = blobs.find((b) => !b.pathname.endsWith(`/${STATUS_FILENAME}`))
  return media?.url ?? null
}

export async function getRenderStatus(script: string): Promise<RenderStatus | null> {
  const statusPath = `${renderFolder(script)}${STATUS_FILENAME}`
  const { blobs } = await list({ prefix: statusPath, limit: 1 })
  const blob = blobs.find((b) => b.pathname === statusPath)
  if (!blob) return null
  const response = await fetch(`${blob.url}?t=${Date.now()}`, { cache: "no-store" })
  if (!response.ok) return null
  return (await response.json()) as RenderStatus
}

export async function storeRenderStatus(script: string, status: RenderStatus) {
  await put(`${renderFolder(script)}${STATUS_FILENAME}`, JSON.stringify(status), {
    access: "public",
    contentType: "application/json",
    addRandomSuffix: false,
    allowOverwrite: true,
    cacheControlMaxAge: 60,
  })
}

export async function storeVideo(script: string, body: Buffer, contentType: string, filename: string) {
  const blob = await put(`${renderFolder(script)}${filename}`, body, {
    access: "public",
    contentType,
    addRandomSuffix: false,
    allowOverwrite: true,
    cacheControlMaxAge: 60 * 60 * 24 * 365,
  })
  return blob.url
}
