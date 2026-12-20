import type { Register } from 'claude-code'

// Tells the Akimbo overview this session's usage limits, so each account's card can show them.
// One small file per session in ~/Library/Application Support/Akimbo/.live, named by the
// session's process id, which is how Akimbo knows the account. Akimbo removes it once the
// session ends. Only the percentages and reset times are written. Nothing leaves the Mac.
export const register: Register = (on) => {
  let file: string | null | undefined
  let configDir: string | null = null

  on('session.measure', async ($, e, next) => {
    if (e.changed.includes('rateLimits') && e.rateLimits.length) {
      if (file === undefined) {
        const env: Record<string, string> = await $.process.hookEnv().catch(() => ({}))
        const home = await $.env.get('HOME')
        const akimbo = `${home}/Library/Application Support/Akimbo`
        // No Akimbo on this Mac, or no session pid: write nothing, ever.
        file = home && env.CLAUDE_PID && (await $.fs.exists(akimbo)) ? `${akimbo}/.live/${env.CLAUDE_PID}.json` : null
        configDir = (await $.env.get('CLAUDE_CONFIG_DIR')) ?? null
      }
      if (file) {
        const body = JSON.stringify({ configDir, rateLimits: e.rateLimits, at: Date.now() / 1000 })
        await $.fs.write(file, body).catch(() => {})
      }
    }
    return next(e)
  })
}
