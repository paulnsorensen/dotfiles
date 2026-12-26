import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const root = fileURLToPath(new URL('../', import.meta.url))
const skill = join(root, 'skills/technical-html-artifact')
const example = join(skill, 'assets/compare.html')
const git = ['Ignore directory', 'Manifest ignored', 'Ignore contents', 'Manifest listed']
const run = (file, pairs) => spawnSync(process.execPath, [join(skill, 'scripts/check-switch.cjs'), file, ...pairs],
  { encoding: 'utf8' })

// Skip only a missing prerequisite, never a checker or launch failure.
const require = createRequire(join(process.cwd(), 'package.json'))
const override = process.env.PLAYWRIGHT_PATH
let path
try {
  path = require.resolve(override ?? 'playwright')
} catch (error) {
  if (override !== undefined || error.code !== 'MODULE_NOT_FOUND') throw error
  if (require.resolve.paths('playwright').some(dir => existsSync(join(dir, 'playwright')))) throw error
  console.log('Playwright not installed in this project; set PLAYWRIGHT_PATH to its package directory')
  process.exit(77)
}

const first = run(example, git)
assert.equal(first.status, 0, first.stderr)
for (const [page, pairs] of [
  ['check-plan', ['Branch point fd67ea26', '3 of 132 Bats files', 'Parent f5cd7828', '2 of 132 Bats files',
    'Same commit 44e6b69a', '0 of 132 Bats files']],
  ['shard-balance', ['One file', 'Same peak.', 'Split only', 'Peak down 11.255 s.',
    'Split + new median', 'Two things changed.']],
]) {
  const result = run(join(root, 'docs', page + '.html'), pairs)
  assert.equal(result.status, 0, page + ': ' + result.stderr)
}

const dir = mkdtempSync(join(tmpdir(), 'broken-switch-'))
try {
  const original = readFileSync(example, 'utf8')
  const file = join(dir, 'copy.html')
  for (const [from, to, reason] of [
    ['for="files"', 'for="dir"', /Expected only: Manifest listed/],
    ['type="radio"', 'type="radio" tabindex="-1"', /Tab/],
    ['input:focus-visible + label', '.missing', /outline/],
    ['</style>', 'body { width:1400px }</style>', /overflow/],
    ['</head>', '<link rel="stylesheet" href="https://github.com/paulnsorensen/dotfiles/"></head>', /request/],
    ['@media print {', '@media print { .contents {display:none}', /Print/],
    ['@media print {', '@media print { #dir:checked ~ .results .contents {display:none}', /Print/],
    ['</body>', '<p>Manifest listed</p></body>', /unique/],
    ['</style>', '.contents { opacity:0 }</style>', /Expected only: Manifest listed/],
  ]) {
    writeFileSync(file, original.replaceAll(from, to))
    const result = run(file, git)
    assert.equal(result.status, 1, to)
    assert.match(result.stderr, reason, to)
  }
} finally {
  rmSync(dir, { recursive: true, force: true })
}

const browser = await require(path).chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
try {
  const page = await browser.newPage({ offline: true, javaScriptEnabled: false })
  for (const side of ['pass', 'fail']) {
    await page.goto(pathToFileURL(join(skill, `evals/proofs/met-dependency/${side}/output/flags.html`)).href)
    const dependency = page.locator('p:visible').filter({ hasText: /[Bb]anner requires queue\./ })
    assert.ok(await dependency.count(), `${side} met-dependency proof must show the dependency in a paragraph`)
  }
  const guide = pathToFileURL(join(root, 'docs/technical-html-artifacts.html'))
  await page.goto(guide.href + '#b29')
  await page.locator(':target').waitFor({ state: 'visible', timeout: 3000 })
  assert.equal(await page.locator('input[name="b29"]').first().isVisible(), true)
  await page.emulateMedia({ media: 'print' })
  const printed = await page.locator('fieldset').evaluateAll(groups => groups.map(group =>
    [...group.querySelectorAll('label, .scene')].filter(node => node.getBoundingClientRect().height)
      .sort((a, b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top)
      .map(node => node.htmlFor || node.classList[1])))
  const expected = await page.locator('fieldset').evaluateAll(groups => groups.map(group =>
    [...group.querySelectorAll('input')].flatMap((node, i) => [node.id, 's' + (i + 1)])))
  assert.deepEqual(printed, expected, 'Every printed scene must immediately follow its label')
  assert.equal(expected.flat().length, 69 * 2)
  await page.emulateMedia({ media: 'screen' })
  await page.locator('details.pattern').evaluateAll(items => items.forEach(item => { item.open = true }))
  for (const group of await page.locator('fieldset').all()) {
    const labels = await group.locator('label').all()
    for (const [index, label] of labels.entries()) {
      await label.click()
      assert.deepEqual(await group.locator('.scene:visible').evaluateAll(nodes => nodes.map(n => n.classList[1])),
        ['s' + (index + 1)], await label.innerText())
    }
  }

  await page.goto(pathToFileURL(join(root, 'docs/check-plan.html')).href)
  await page.emulateMedia({ media: 'print' })
  const caption = await page.locator('.map figcaption').evaluate(node => getComputedStyle(node, '::before').content)
  assert.match(caption, /branch point fd67ea26 only/)

  await page.goto(pathToFileURL(join(root, 'docs/shard-balance.html')).href)
  const bars = page.locator('td[style]')
  // The computed widths describe the painted hatch and load layers, in that order.
  const measure = locator => locator.evaluateAll(nodes => nodes.map(node => {
    const [hatch, load] = getComputedStyle(node, '::before').backgroundSize.split(',').map(parseFloat)
    return { text: node.textContent.trim(), load, hatch, part: Number(node.style.getPropertyValue('--part')) }
  }))
  const percent = seconds => seconds / 110 * 100
  const checkBars = async () => {
    const values = await measure(bars)
    assert.equal(values.length, 51)
    for (const { text, load, hatch, part } of values) {
      assert.ok(Math.abs(percent(Number(text)) - load) < 0.001, 'Bar length disagrees with ' + text)
      assert.ok(hatch >= 0 && hatch <= load + 0.001, 'Hatch exceeds the bar for ' + text)
      assert.ok(Math.abs(percent(part) - hatch) < 0.001, 'Hatch length disagrees with ' + text)
    }
  }
  await checkBars()
  const unhatched = page.locator('td[style]:not([style*="--part"])').first()
  const [before] = await measure(unhatched)
  await unhatched.evaluate(node => node.style.setProperty('--load', '10'))
  const [after] = await measure(unhatched)
  assert.equal(after.text, before.text)
  assert.deepEqual([before.hatch, after.hatch], [0, 0])
  assert.ok(after.load < before.load)
  await assert.rejects(checkBars, /Bar length disagrees with 101.190/)
  await page.reload()
  await checkBars()
  await bars.first().evaluate(node => node.style.setProperty('--part', '110'))
  await assert.rejects(checkBars, /Hatch exceeds the bar for 103.57/)
  await page.reload()
  await checkBars()
} finally {
  await browser.close()
}
