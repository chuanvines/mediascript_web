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

export async function GET(request: Request, { params }: { params: Promise<{ code: string[] }> }) {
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

    const result = await runMediaScript(script)
    if (wantsLog) return textResponse(result.log)
    if (result.kind === "text") return textResponse(result.text)

    if (useBlob && isVideoType(result.contentType)) {
      try {
        return redirectTo(await storeVideo(script, result.body, result.contentType, result.filename))
      } catch (error) {
        console.error("[mediascript] blob upload failed, serving directly", error)
      }
    }

    return new Response(new Uint8Array(result.body), {
      headers: {
        "Content-Type": result.contentType,
        "Content-Disposition": `inline; filename="${result.filename}"`,
        "Cache-Control": "public, max-age=31536000, immutable",
        "X-Render-Log": result.log,
      },
    })
  } catch (error) {
    if (error instanceof MediaScriptError) return textResponse(error.message, error.status)
    console.error("[mediascript] unexpected error", error)
    return textResponse("Error: internal error", 500)
  }
}
