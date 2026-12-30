/** @type {import('next').NextConfig} */
const nextConfig = {
  output: 'standalone',
  typescript: {
    ignoreBuildErrors: true,
  },
  outputFileTracingIncludes: {
    '/[...code]': ['./scripts/mediascript.sh'],
  },
  images: {
    unoptimized: true,
  },
}

export default nextConfig
