import { createHash } from "node:crypto"
import { list, put } from "@vercel/blob"

const RENDER_PREFIX = "renders/"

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
  const { blobs } = await list({ prefix: renderFolder(script), limit: 1 })
  return blobs[0]?.url ?? null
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
