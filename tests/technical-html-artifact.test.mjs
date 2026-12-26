import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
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

test('the hybrid grader accepts each saved page and rejects its near miss without a model', t => {
  const { evals } = JSON.parse(read(skill + 'evals/evals.json'))
  const contract = JSON.parse(read(skill + 'evals/autoimprove.json'))
  assert.equal(contract.status, 'approved')
  assert.equal(contract.skill, 'technical-html-artifact')
  assert.equal(contract.kinds.task.grader, 'hybrid')
  assert.ok(contract.kinds.task.rubric.trim())
  assert.equal(contract.kinds.task.gate, 'evals/gates/page.py')
  const gate = fileURLToPath(new URL('../' + skill + contract.kinds.task.gate, import.meta.url))
  const tmp = mkdtempSync(join(tmpdir(), 'html-proofs-'))
  t.after(() => rmSync(tmp, { recursive: true, force: true }))
  const paths = new Set()
  for (const item of evals.filter(item => item.kind === 'task')) {
    const cwd = join(tmp, item.name)
    mkdirSync(join(cwd, 'evals/files'), { recursive: true })
    mkdirSync(join(cwd, 'output'))
    for (const path of item.files) writeFileSync(join(cwd, path), read(skill + path))
    const filename = item.expected_output.split(' ')[0]
    const grade = html => {
      writeFileSync(join(cwd, 'output', filename), html)
      return JSON.parse(execFileSync('python3', ['-I', gate], { cwd, encoding: 'utf8' }))
    }
    for (const [side, score] of [['pass', 1], ['fail', 0]]) {
      const path = item.proof[side]
      assert.equal(path, 'evals/proofs/' + item.name + '/' + side)
      paths.add(path)
      assert.deepEqual(readdirSync(new URL('../' + skill + path + '/output/', import.meta.url)), [filename])
      const html = read(skill + path + '/output/' + filename)
      const result = grade(html)
      assert.equal(result.score, score, path + ': ' + JSON.stringify(result))
      if (!score) assert.match(result.reason, /^evidence:/, path)
      if (side === 'pass' && item.name === 'indirect-store') {
        const missing = html.replaceAll('10:00:02', '10:00:04')
        for (const decoy of ['<!--10:00:02-->', '<script>"10:00:02"</script>', '<p hidden>10:00:02</p>']) {
          assert.equal(grade(missing + decoy).score, 0, decoy)
        }
        assert.equal(grade(html + '<img src="//github.com/paulnsorensen/dotfiles/">').score, 0)
        assert.equal(grade(html.replace('10:00:02', '<strong>10:00:02</strong>')).score, 1)
        const input = item.files[0]
        writeFileSync(join(cwd, input), read(skill + input).replace('10:00:02', '10:00:09'))
        assert.equal(grade(html).score, 0, 'the source changed')
        writeFileSync(join(cwd, input), read(skill + input))
      }
    }
  }
  assert.equal(paths.size, 40)
})
