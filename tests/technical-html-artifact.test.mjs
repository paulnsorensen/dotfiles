import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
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
      if (item.name === 'met-dependency') {
        const staticHtml = html.replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, '')
        assert.match(staticHtml, /<p>[^<]*[Bb]anner requires queue\./)
        if (side === 'fail') {
          const good = read(skill + item.proof.pass + '/output/' + filename)
          assert.equal(html.replace('<!-- OMIT_THIS_MARKER -->\n', ''), good)
        }
      }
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

test('the isolated gate checks candidate bytes and static evidence', async t => {
  const gate = fileURLToPath(new URL('../' + skill + 'evals/gates/page.py', import.meta.url))
  const cwd = mkdtempSync(join(tmpdir(), 'html-gate-'))
  t.after(() => rmSync(cwd, { recursive: true, force: true }))
  mkdirSync(join(cwd, 'evals/files'), { recursive: true })
  mkdirSync(join(cwd, 'output'))
  const input = join(cwd, 'evals/files/request-trace.txt')
  const source = 'Synthetic capture. Times UTC.\n10:00:02 R1 API returned 200\n'
  writeFileSync(input, source)
  const grade = html => {
    writeFileSync(join(cwd, 'output/trace.html'), html)
    return spawnSync('python3', ['-I', gate], { cwd, encoding: 'utf8' })
  }
  const score = (html, expected) => {
    const result = grade(html)
    assert.equal(result.status, 0, result.stderr)
    assert.equal(JSON.parse(result.stdout).score, expected, html)
  }
  const evidence = '10:00:02 R1 200'
  const html = '<p>' + evidence + '</p>'

  await t.test('only invalid fixture bytes cause a setup failure', () => {
    score(Buffer.from([0xff]), 0)
    writeFileSync(input, Buffer.from([0xff]))
    const result = grade(html)
    assert.equal(result.status, 75)
    assert.equal(result.stdout.trim(), 'skillz:grader-setup-failed')
    writeFileSync(input, source)
  })
  await t.test('external resources fail without fetching them', () => {
    for (const extra of [
      '<img srcset="&nbsp;">',
      '<img srcset="data:image/png;base64,AA 1x, &nbsp;">',
      '<img src="&nbsp;">',
      '<img srcset="photo.jpg 1x">',
      '<source srcset="data:image/png;base64,AA 1x, photo.jpg 2x">',
      '<source srcset="data:image/png;base64,AA, photo.jpg 2x">',
      '<svg><image href="other.svg"/><use href="#local"/></svg>',
      '<svg><use xlink:href="other.svg#badge"/></svg>',
      '<video poster="cover.png"></video>',
      '<object data="details.html"></object>',
      '<style>@import /* note */ "site.css";</style>',
      '<style>@import url("site.css");</style>',
      '<style>body {background:url(site.png)}</style>',
      '<i style="background: url(site.png)"></i>',
    ]) score(html + extra, 0)
    score(html + '<a href="source.html">Source</a><svg><use href="#local"/></svg>' +
      '<img srcset=" ,\t\r\n\f, ">' +
      '<img srcset="data:image/png;base64,AA 1x, data:image/png;base64,BB 2x">' +
      '<style>/* @import "ignored.css"; i {background:url(no.png)} */' +
      'i {content:"url(text.png)"; filter:url(#local); background:url("data:image/png;base64,AA")}</style>', 1)
  })
  await t.test('CSS import comments end at the first closing delimiter', () => {
    score(html + '<style>@import /* first */ url("site.css"); i {content: /* second */ "#text"}</style>', 0)
    score(html + '<style>@import /* first */ url("data:text/css,"); i {content: /* second */ "text.css"}</style>', 1)
  })
  await t.test('SVG integration points keep descendants of hidden paragraphs hidden', () => {
    for (const tag of ['foreignObject', 'desc', 'title']) {
      const hidden = '<p hidden><svg><' + tag + '><div>' + evidence + '</div></' + tag + '></svg></p>'
      score(hidden + '<p>Other</p>', 0)
      score(hidden.replace(evidence, 'private') + html, 1)
    }
  })
  await t.test('omitted endings do not hide visible siblings or expose descendants', () => {
    score('<html><head><title>Capture</title><body>' + html, 1)
    score('<html><head><title>Capture</title>' + html, 1)
    score('<dl><dt hidden>private<dd>' + evidence + '</dl>', 1)
    score('<table><tr><td hidden>private<td>' + evidence + '</table>', 1)
    score('<table><tr hidden><td>private<tr><td>' + evidence + '</table>', 1)
    score('<table hidden><tr><td>private<td>' + evidence + '</table><p>Other</p>', 0)
    score('<table><tr><td hidden><table><tr><td>' + evidence + '</table></table><p>Other</p>', 0)
    score('<p hidden>private<p>' + evidence, 1)
    score('<div><p hidden>private</div>' + html, 1)
    score('<ul><li hidden>private<li>' + evidence + '</ul>', 1)
    score('<ul hidden><li>private<li>' + evidence + '</ul><p>Other</p>', 0)
    score('<ul><li hidden><ul><li>' + evidence + '</ul></ul><p>Other</p>', 0)
    score('<ul><li hidden><ul><li>private</ul><li>' + evidence + '</ul>', 1)
  })
  await t.test('inline values join; block, break and cell boundaries separate', () => {
    score('<p>10:00:<strong>02</strong> R1 200</p>', 1)
    score('<p>10:00:</p><p>02 R1 200</p>', 0)
    score('<p>10:00:<br>02 R1 200</p>', 0)
    score('<table><tr><td>10:00:<td>02 R1 200</table>', 0)
    score('<table><tr><td>10:00:02<td>R1<td>200</table>', 1)
  })
  await t.test('only the captured return time matches with a Z suffix', () => {
    score('<p>10:00:02Z R1 200</p>', 1)
    score('<p>10:00:04Z R1 200</p>', 0)
    score('<p>10:00:02Zulu R1 200</p>', 0)
  })
})

test('the browser entry point skips only when the default Playwright package is absent', t => {
  const cwd = mkdtempSync(join(tmpdir(), 'html-playwright-'))
  t.after(() => rmSync(cwd, { recursive: true, force: true }))
  const entry = fileURLToPath(new URL('technical-html-artifact.browser.mjs', import.meta.url))
  const args = process.allowedNodeEnvironmentFlags.has('--no-global-search-paths')
    ? ['--no-global-search-paths', entry] : [entry]
  const env = { ...process.env }
  delete env.NODE_PATH
  delete env.NODE_OPTIONS
  delete env.PLAYWRIGHT_PATH
  const run = () => spawnSync(process.execPath, args, { cwd, env, encoding: 'utf8' })
  const absent = run()
  assert.equal(absent.status, 77, absent.stderr)
  assert.match(absent.stdout, /Playwright not installed/)
  const packagePath = join(cwd, 'node_modules/playwright')
  mkdirSync(packagePath, { recursive: true })
  writeFileSync(join(packagePath, 'package.json'), JSON.stringify({ main: 'missing.js' }))
  const broken = run()
  assert.equal(broken.status, 1, broken.stdout)
  assert.match(broken.stderr, /missing\.js/)
  env.PLAYWRIGHT_PATH = join(cwd, 'absent-package')
  const explicit = run()
  assert.equal(explicit.status, 1, explicit.stdout)
  assert.match(explicit.stderr, /absent-package/)
})
