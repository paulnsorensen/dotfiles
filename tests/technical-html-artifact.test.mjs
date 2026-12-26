import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'

const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8')
const skill = 'skills/technical-html-artifact/'

test('the skill links to resources that travel with it', () => {
  const links = [...read(skill + 'SKILL.md').matchAll(/\]\(([^)]+)\)/g)].map(match => match[1])
  for (const target of ['references/patterns.md', 'assets/compare.html', 'scripts/check-switch.cjs']) {
    assert.ok(links.includes(target), 'Missing local link to ' + target)
    assert.ok(read(skill + target).length > 0)
  }
})

test('the portable index routes to the same pairs of worked examples as the guide', () => {
  const guide = read('docs/technical-html-artifacts.html')
  const patterns = read(skill + 'references/patterns.md')
  const pairs = [...guide.matchAll(/<details class="pattern"[^>]*>([\s\S]*?)<fieldset>/g)]
    .map(([, intro]) => intro.match(/\b[AB]\d+\b/g))
  assert.ok(pairs.length > 0)
  const routes = patterns.split('\n').filter(line => line.startsWith('- **B'))
  assert.deepEqual(routes.map(line => line.match(/\b[AB]\d+\b/g)).sort(), pairs.sort())
})

test('Git reproduces the listed files for each rule in the worked comparison', t => {
  const html = read(skill + 'assets/compare.html')
  const repo = mkdtempSync(join(tmpdir(), 'ignore-example-'))
  t.after(() => rmSync(repo, { recursive: true, force: true }))
  const git = (...args) => execFileSync('git', ['-c', 'core.excludesFile=/dev/null', ...args],
    { cwd: repo, encoding: 'utf8' }).trim()

  git('init', '-q')
  mkdirSync(join(repo, 'build'))
  const files = ['README.md', 'build/app.js', 'build/manifest.json']
  for (const file of files) writeFileSync(join(repo, file), '')

  const views = [...html.matchAll(/<pre><code>([^<]+)<\/code><\/pre>[\s\S]*?<samp>([^<]+)<\/samp>/g)]
  assert.equal(views.length, 2)
  for (const [, rules, shown] of views) {
    writeFileSync(join(repo, '.gitignore'), rules + '\n')
    assert.equal(git('ls-files', '--others', '--exclude-standard', '--', 'README.md', 'build/'), shown)
  }
  assert.deepEqual(views.map(([, , shown]) => shown.split('\n')), [
    ['README.md'],
    ['README.md', 'build/manifest.json'],
  ])
})
