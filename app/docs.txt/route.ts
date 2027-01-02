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

render logs:
append ?log to get the raw render log as text instead of the media:
${origin}/${example}?log

  image/png: 1024x1024, 4 KB, took 0.3 seconds
  image/gif: 512x512, 10 frames, 1.00s long, 10 fps, 32 KB, took 1 second
  video/mp4: 640x360, 90 frames, 3.00s long, 30 fps, with audio, 412 KB, took 4.2 seconds
  audio/mpeg: 2.50s long, 44100 Hz, stereo, 40 KB, took 0.8 seconds

every rendered file also carries the same line in its X-Render-Log
response header and in the server logs.

async renders (for clients with short timeouts):
requires BLOB_READ_WRITE_TOKEN to be configured.
  ?async=1   starts the render in the background and returns 202 JSON immediately
  ?status=1  checks job status (pending / ready / error / missing) as JSON
once ready, fetch the base url (or the returned blob url) to download instantly.
`

  return new Response(body, { headers: { "Content-Type": "text/plain; charset=utf-8" } })
}
