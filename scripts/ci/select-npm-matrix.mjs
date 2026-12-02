import { appendFile } from 'node:fs/promises'
import { pathToFileURL } from 'node:url'

export const NPM_PLATFORM_MATRIX = [
  { backend: 'quickjs', zig_backend: 'quickjs', platform: 'linux', arch: 'x64', runner: 'ubuntu-24.04' },
  { backend: 'quickjs', zig_backend: 'quickjs', platform: 'linux', arch: 'arm64', runner: 'ubuntu-24.04-arm' },
  { backend: 'quickjs', zig_backend: 'quickjs', zig_target: 'x86_64-macos.11.0', platform: 'darwin', arch: 'x64', runner: 'macos-26-intel' },
  { backend: 'quickjs', zig_backend: 'quickjs', zig_target: 'aarch64-macos.11.0', platform: 'darwin', arch: 'arm64', runner: 'macos-26' },
  { backend: 'quickjsng', zig_backend: 'quickjs_ng', platform: 'linux', arch: 'x64', runner: 'ubuntu-24.04' },
  { backend: 'quickjsng', zig_backend: 'quickjs_ng', platform: 'linux', arch: 'arm64', runner: 'ubuntu-24.04-arm' },
  { backend: 'quickjsng', zig_backend: 'quickjs_ng', zig_target: 'x86_64-macos.11.0', platform: 'darwin', arch: 'x64', runner: 'macos-26-intel' },
  { backend: 'quickjsng', zig_backend: 'quickjs_ng', zig_target: 'aarch64-macos.11.0', platform: 'darwin', arch: 'arm64', runner: 'macos-26' },
  { backend: 'quickjsng', zig_backend: 'quickjs_ng', zig_target: 'x86_64-windows-msvc', platform: 'win32', arch: 'x64', runner: 'windows-2025' },
  { backend: 'jsc', zig_backend: 'jsc', zig_target: 'x86_64-macos.11.0', platform: 'darwin', arch: 'x64', runner: 'macos-26-intel' },
  { backend: 'jsc', zig_backend: 'jsc', zig_target: 'aarch64-macos.11.0', platform: 'darwin', arch: 'arm64', runner: 'macos-26' },
]

function parseBooleanInput(raw, name) {
  if (raw === undefined || raw === '' || raw === 'false') return false
  if (raw === 'true') return true
  throw new Error(`${name} must be 'true' or 'false', got: ${raw}`)
}

export function selectNpmMatrix({ windowsOnly = false, verifyPublished = false } = {}) {
  if (windowsOnly && verifyPublished) {
    throw new Error('windows_only cannot be combined with verify_published')
  }
  const include = windowsOnly
    ? NPM_PLATFORM_MATRIX.filter((entry) => entry.platform === 'win32')
    : NPM_PLATFORM_MATRIX
  if (include.length === 0) {
    throw new Error('Selected npm platform matrix is empty')
  }
  return { include }
}

async function main() {
  const windowsOnly = parseBooleanInput(process.env.WINDOWS_ONLY, 'WINDOWS_ONLY')
  const verifyPublished = parseBooleanInput(process.env.VERIFY_PUBLISHED, 'VERIFY_PUBLISHED')
  const matrix = JSON.stringify(selectNpmMatrix({ windowsOnly, verifyPublished }))
  if (process.env.GITHUB_OUTPUT) {
    await appendFile(process.env.GITHUB_OUTPUT, `matrix=${matrix}\n`)
  } else {
    process.stdout.write(`${matrix}\n`)
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main()
}
