export const dynamic = "force-dynamic"

export function GET(request: Request) {
  const origin = new URL(request.url).origin
  const example = Buffer.from(
    "create bg 1024 1024 255 255 255\ncreate red 512 512 255 0 0\noverlay bg red (bgw/2)-(redw/2) (bgh/2)-(redh/2)\nrender bg image/png",
  ).toString("base64")

  const body = `mediascript
===========

if you want to execute the script visit:
${origin}/<base64 encoded mediascript>

the script is decoded, run with mediascript.sh, and the rendered
image, gif, video or audio is returned directly.

example:
${origin}/${example}

load works with images, gifs and videos (http/https urls only):
  load https://example.com/cat.gif cat
  invert cat
  render cat image/gif

render formats:
  images  image/png image/jpeg image/webp image/svg+xml
  anim    image/gif video/mp4 video/webm
  audio   mp3 aac wav ogg flac

base64url (- and _) is accepted too.
`

  return new Response(body, { headers: { "Content-Type": "text/plain; charset=utf-8" } })
}
