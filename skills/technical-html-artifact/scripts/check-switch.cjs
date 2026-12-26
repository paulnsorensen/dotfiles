// Offline smoke test for one script-free radio group with explicit labels.
const assert = require('node:assert/strict')
const { createRequire } = require('node:module')
const { resolve } = require('node:path')
const { pathToFileURL } = require('node:url')

async function check(page, file, pairs) {
  const requests = []
  page.on('request', request => {
    if (/^https?:/.test(request.url())) requests.push(request.resourceType())
  })
  await page.goto(pathToFileURL(file).href)
  const text = value => page.getByText(value, { exact: true })
  const states = pairs.map(([name, result]) => ({
    label: page.locator('label').and(text(name)), result: text(result), name,
  }))
  assert.equal(await page.locator('input[type=radio]').count(), states.length, 'Supply every state')
  for (const { label, result, name } of states) {
    assert.equal(await label.count(), 1, 'Expected one label: ' + name)
    assert.equal(await result.count(), 1, 'Use unique result text for ' + name)
  }

  const visible = () => Promise.all(states.map(({ result }) => result.evaluate(node =>
    node.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) && node.getClientRects().length > 0)))
  const only = i => states.map((_, j) => i === j)
  async function expectState(i) {
    assert.deepEqual(await visible(), only(i), 'Expected only: ' + pairs[i][1])
    assert.ok(await states[i].label.evaluate(node => node.control?.checked), 'Wrong radio: ' + states[i].name)
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'Horizontal overflow')
  }
  async function click(i) {
    await states[i].label.click()
    await expectState(i)
  }
  await expectState(0)
  for (let i = 1; i < states.length; i++) await click(i)
  await click(0)
  await page.reload()

  // Tab in from the page, not from a click that already put focus on the radio.
  const focused = i => states[i].label.evaluate(node => node.control === document.activeElement)
  const stops = await page.locator('a[href], button, input, select, textarea, summary, [tabindex]').count()
  for (let n = 0; n <= stops && !await focused(0); n++) await page.keyboard.press('Tab')
  assert.ok(await focused(0), 'Tab must reach the default radio')
  for (let i = 0; i < states.length; i++) {
    if (i) await page.keyboard.press('ArrowRight')
    await expectState(i)
    assert.ok(await focused(i), 'Arrow key must move focus to ' + states[i].name)
    assert.ok(await states[i].label.evaluate(node => {
      const style = getComputedStyle(node)
      return style.outlineStyle !== 'none' && parseFloat(style.outlineWidth) > 0
    }), 'Missing keyboard focus outline on label: ' + states[i].name)
  }
  for (let i = states.length - 2; i >= 0; i--) {
    await page.keyboard.press('ArrowLeft')
    await expectState(i)
  }

  // Only a stale verdict counts. A timeout or a broken locator is a failure.
  const firstId = await states[0].label.getAttribute('for')
  assert.ok(firstId, 'Give the first label a for attribute')
  await states[1].label.evaluate((node, id) => { node.htmlFor = id }, firstId)
  await assert.rejects(() => click(1), { code: 'ERR_ASSERTION', actual: only(0), expected: only(1) })
  await page.reload()
  await expectState(0)
  for (let i = 0; i < states.length; i++) {
    await click(i)
    await page.emulateMedia({ media: 'print' })
    assert.deepEqual(await visible(), states.map(() => true), 'Print must show all results: ' + states[i].name)
    await page.emulateMedia({ media: 'screen' })
  }
  assert.deepEqual(requests, [], 'Unexpected HTTP(S) request')
}

async function main([file, ...args]) {
  if (!file || args.length < 4 || args.length % 2 || args.some(arg => !arg.trim())) {
    throw new Error('Usage: node check-switch.cjs FILE LABEL1 RESULT1 LABEL2 RESULT2 [LABEL RESULT ...]')
  }
  const pairs = []
  for (let i = 0; i < args.length; i += 2) pairs.push(args.slice(i, i + 2))

  const project = createRequire(resolve('package.json'))
  let path
  try {
    path = project.resolve(process.env.PLAYWRIGHT_PATH || 'playwright')
  } catch (error) {
    if (error.code !== 'MODULE_NOT_FOUND') throw error
    throw new Error('Run from a project with Playwright or set PLAYWRIGHT_PATH to its installed package directory.')
  }
  const browser = await project(path).chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
  try {
    for (const width of [320, 1120]) {
      const page = await browser.newPage({ offline: true, javaScriptEnabled: false, viewport: { width, height: 800 } })
      page.setDefaultTimeout(3000)
      await check(page, file, pairs)
      await page.close()
      console.log(width + 'px: ' + pairs.length + ' results, labels, Tab, arrows, label outlines, width, ' +
        'broken label, reload, print results and no HTTP(S) requests passed')
    }
  } finally {
    await browser.close()
  }
}

main(process.argv.slice(2)).catch(error => {
  console.error(error.message)
  process.exitCode = 1
})
