#!/usr/bin/env bash
# Installs ffmpeg, ImageMagick and sox when any are missing.
# Runs before `pnpm dev` so a workspace restored from sleep gets its media tools back.
# Never fails the dev server: a missing tool is reported, not fatal.
set -u

has_imagemagick() { command -v magick >/dev/null 2>&1 || command -v identify >/dev/null 2>&1; }

missing=()
command -v ffmpeg >/dev/null 2>&1 || missing+=(ffmpeg)
has_imagemagick || missing+=(imagemagick)
command -v sox >/dev/null 2>&1 || missing+=(sox)

if [ ${#missing[@]} -eq 0 ]; then
  echo "[media-tools] ffmpeg, ImageMagick and sox are installed"
  exit 0
fi

echo "[media-tools] missing: ${missing[*]} - installing"

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
  else
    echo "[media-tools] cannot install without root or passwordless sudo" >&2
    exit 0
  fi
fi

install_static_ffmpeg() {
  local arch url tmp
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) echo "[media-tools] no static ffmpeg build for $(uname -m)" >&2; return 1 ;;
  esac
  url="https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-${arch}-static.tar.xz"
  tmp="$(mktemp -d)"
  if curl -fsSL "$url" | tar -xJ -C "$tmp" --strip-components=1; then
    $SUDO install -m 0755 "$tmp/ffmpeg" "$tmp/ffprobe" /usr/local/bin/
  fi
  rm -rf "$tmp"
}

for tool in "${missing[@]}"; do
  if command -v dnf >/dev/null 2>&1; then
    case "$tool" in
      ffmpeg) install_static_ffmpeg ;;
      imagemagick) $SUDO dnf install -y -q ImageMagick ;;
      sox) $SUDO dnf install -y -q sox ;;
    esac
  elif command -v apt-get >/dev/null 2>&1; then
    $SUDO apt-get update -qq && $SUDO apt-get install -y -qq "$tool"
  elif command -v apk >/dev/null 2>&1; then
    $SUDO apk add --no-cache "$tool"
  else
    echo "[media-tools] no supported package manager for $tool" >&2
  fi
done

command -v ffmpeg >/dev/null 2>&1 || echo "[media-tools] ffmpeg is still missing" >&2
has_imagemagick || echo "[media-tools] ImageMagick is still missing" >&2
command -v sox >/dev/null 2>&1 || echo "[media-tools] sox is still missing" >&2
exit 0
