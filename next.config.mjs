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
  async rewrites() {
    return {
      beforeFiles: [{ source: "/", destination: "/docs.txt" }],
    }
  },
}

export default nextConfig
