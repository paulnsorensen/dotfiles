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

test('every pattern stays under its reader task and every shortcut resolves', () => {
  const index = read(skill + 'references/patterns.md')
  const tasks = index.split(/^## /m).slice(1).map(section => {
    const [name, ...rows] = section.split('\n')
    return [name, rows.join('\n').match(/\bB\d+\b/g)]
  })
  assert.deepEqual(Object.fromEntries(tasks), {
    'Trace a system': ['B01', 'B02', 'B04', 'B24'],
    'Explain a mechanism': ['B07', 'B11', 'B14', 'B21', 'B22'],
    'Make a decision': ['B05', 'B08', 'B12', 'B19', 'B25'],
    'Diagnose a problem': ['B03', 'B06', 'B09', 'B16', 'B23', 'B27'],
    'Check a claim': ['B13', 'B15', 'B17', 'B20', 'B26', 'B28', 'B29'],
    'Return a choice': ['B18', 'B10'],
  })
  const ids = new Set(index.match(/\bB\d+\b/g))
  for (const id of read(skill + 'SKILL.md').match(/\bB\d+\b/g)) assert.ok(ids.has(id), id)
})

const example = ['Ignore directory', 'Manifest ignored', 'Ignore contents', 'Manifest listed']

function checkExample(html) {
  const radios = [...html.matchAll(/<input type="radio" name="rule" id="(\w+)"[^>]*><label for="(\w+)">([^<]+)<\/label>/g)]
  assert.equal(radios.length, 2)
  for (const [i, [, id, target, label]] of radios.entries()) {
    assert.equal(target, id, label + ' targets the wrong radio')
    assert.equal(label, example[i * 2])
    const hidden = i ? 'stop' : 'contents'
    assert.ok(html.includes('#' + id + ':checked ~ .results .' + hidden), label)
  }
  assert.ok(html.includes('.results .stop { display: none; }'))
  assert.deepEqual([...html.matchAll(/<section class="(\w+)">\s*<h2>([^<]+)<\/h2>/g)]
    .map(([, name, result]) => [name, result]), [['stop', example[1]], ['contents', example[3]]])
}

test('the documented switch binds labels to the radios that reveal the named results', () => {
  const html = read(skill + 'assets/compare.html')
  assert.ok(read(skill + 'SKILL.md').includes(example.map(value => '"' + value + '"').join(' ')))
  checkExample(html)
  assert.throws(() => checkExample(html.replace('for="files"', 'for="dir"')), /wrong radio/)
  assert.throws(() => checkExample(html.replace('Manifest listed', 'Manifest ignored')), assert.AssertionError)
})

test('skillz has distinct routing cases and paired tasks with staged, family-local evidence', () => {
  const { skill_name: name, evals } = JSON.parse(read(skill + 'evals/evals.json'))
  assert.equal(name, 'technical-html-artifact')
  for (const key of ['id', 'name', 'prompt']) {
    assert.equal(new Set(evals.map(item => item[key])).size, evals.length, key)
  }
  const files = new Map()
  const families = new Map()
  for (const item of evals) {
    assert.ok(['trigger', 'near-miss', 'task'].includes(item.kind))
    assert.equal(item.expected_skill, item.kind === 'near-miss' ? null : name)
    if (item.kind !== 'task') {
      assert.equal(item.assertions?.length ?? 0, 0)
      continue
    }
    assert.ok(item.family && item.expected_output.trim() && item.assertions.length > 1, item.name)
    assert.ok(item.files.length, item.name)
    for (const path of item.files) {
      assert.match(path, /^evals\/files\/[\w.-]+$/)
      assert.ok(item.prompt.includes(path), item.name + ' must tell the worker what to read')
      const evidence = read(skill + path).trim()
      assert.ok(evidence, path)
      if (files.has(evidence)) assert.equal(files.get(evidence), item.family, path + ' leaks across families')
      files.set(evidence, item.family)
    }
    const answers = families.get(item.family) ?? new Set()
    answers.add(item.expected_output)
    families.set(item.family, answers)
  }
  for (const kind of ['trigger', 'near-miss']) assert.ok(evals.filter(item => item.kind === kind).length >= 6, kind)
  for (const family of ['request-trace', 'plan-cap', 'ledger-handoff', 'diff-base', 'worker-default',
    'population', 'retry-window', 'flag-editor', 'slot-owners', 'release-checks']) {
    assert.ok(families.has(family), 'Missing skillz pair: ' + family)
  }
  for (const [family, answers] of families) assert.ok(answers.size >= 2, family)
})
