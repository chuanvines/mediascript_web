/** @type {import('next').NextConfig} */
const nextConfig = {
  output: 'standalone',
  typescript: {
    ignoreBuildErrors: true,
  },
  outputFileTracingIncludes: {
    '/[...code]': [
      './scripts/mediascript.sh',
      './scripts/vegaswave.mjs',
      './scripts/vegrender.mjs',
      './scripts/multipitch',
      './scripts/elastiquething',
    ],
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
