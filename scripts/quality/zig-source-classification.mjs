export const rootZigSources = new Set(['build.zig', 'build_support.zig'])

export function isTestZigSource(path) {
  const parts = path.split('/')
  const basename = parts.at(-1)
  return parts.includes('tests') || /^(?:test.*|.*_test(?:s|_main|_support)?)\.zig$/.test(basename)
}
