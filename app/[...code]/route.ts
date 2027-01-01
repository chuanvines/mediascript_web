import { after } from "next/server"
import { decodeScript, MediaScriptError, runMediaScript } from "@/lib/mediascript"
import { findCachedVideo, isBlobConfigured, isVideoType, storeVideo } from "@/lib/video-blob"

export const runtime = "nodejs"
export const dynamic = "force-dynamic"
export const maxDuration = 300

function textResponse(body: string, status = 200) {
  return new Response(body + "\n", {
    status,
    headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" },
  })
}

function redirectTo(url: string) {
  return new Response(null, {
    status: 302,
    headers: { Location: url, "Cache-Control": "public, max-age=3600" },
  })
}

function guessContentType(script: string) {
  const m = script.match(/(?:^|\n)\s*render\s+\S+\s+(\S+)\s*(?:\n|$)/i)
  const fmt = m?.[1]?.toLowerCase()
  if (!fmt) return "application/octet-stream"
  if (fmt.includes("/")) return fmt
  const map: Record<string, string> = {
    mp4: "video/mp4",
    webm: "video/webm",
    gif: "image/gif",
    png: "image/png",
    jpg: "image/jpeg",
    jpeg: "image/jpeg",
    webp: "image/webp",
    mp3: "audio/mpeg",
    wav: "audio/wav",
    ogg: "audio/ogg",
    flac: "audio/flac",
    aac: "audio/aac",
  }
  return map[fmt] ?? "application/octet-stream"
}

async function handle(request: Request, params: Promise<{ code: string[] }>, headOnly: boolean) {
  const { code } = await params
  const searchParams = new URL(request.url).searchParams
  const wantsLog = searchParams.has("log") || searchParams.has("logs")
  try {
    const script = decodeScript(code)
    const useBlob = isBlobConfigured()

    if (useBlob && !wantsLog) {
      const cached = await findCachedVideo(script).catch((error) => {
        console.error("[mediascript] blob cache lookup failed", error)
        return null
      })
      if (cached) {
        console.log(`[mediascript] served cached video ${cached}`)
        return redirectTo(cached)
      }
    }

    // Some downloaders/bots probe with HEAD. Avoid an expensive render when possible.
    if (headOnly && !wantsLog) {
      return new Response(null, {
        status: 200,
        headers: {
          "Content-Type": guessContentType(script),
          "Cache-Control": "public, max-age=3600",
          "Accept-Ranges": "none",
        },
      })
    }

    const result = await runMediaScript(script)
    if (wantsLog) return textResponse(result.log)
    if (result.kind === "text") return textResponse(result.text)

    if (useBlob && isVideoType(result.contentType)) {
      // Serve the first render immediately and cache it for retries in the background.
      after(async () => {
        try {
          await storeVideo(script, result.body, result.contentType, result.filename)
        } catch (error) {
          console.error("[mediascript] blob upload failed", error)
        }
      })
      const body = new Uint8Array(result.body)
      return new Response(headOnly ? null : body, {
        headers: {
          "Content-Type": result.contentType,
          "Content-Length": String(body.byteLength),
          "Content-Disposition": `inline; filename="${result.filename}"`,
          "Cache-Control": "public, max-age=31536000, immutable",
          "X-Render-Log": result.log,
          "Accept-Ranges": "none",
        },
      })
    }

    const body = new Uint8Array(result.body)
    return new Response(headOnly ? null : body, {
      headers: {
        "Content-Type": result.contentType,
        "Content-Length": String(body.byteLength),
        "Content-Disposition": `inline; filename="${result.filename}"`,
        "Cache-Control": "public, max-age=31536000, immutable",
        "X-Render-Log": result.log,
        "Accept-Ranges": "none",
      },
    })
  } catch (error) {
    if (error instanceof MediaScriptError) return textResponse(error.message, error.status)
    console.error("[mediascript] unexpected error", error)
    return textResponse("Error: internal error", 500)
  }
}

export async function GET(request: Request, ctx: { params: Promise<{ code: string[] }> }) {
  return handle(request, ctx.params, false)
}

export async function HEAD(request: Request, ctx: { params: Promise<{ code: string[] }> }) {
  return handle(request, ctx.params, true)
}
