// Smoke test for a script-free, two-state comparison with explicit radio labels.
// Resolve Playwright in the caller's project, not the installed skill directory.
const assert = require('node:assert/strict')
const { createRequire } = require('node:module')
const { resolve } = require('node:path')
const { pathToFileURL } = require('node:url')

async function check(page, file, left, before, right, after) {
  const url = pathToFileURL(file).href
  const text = value => page.getByText(value, { exact: true })
  const results = async () => [await text(before).isVisible(), await text(after).isVisible()]
  const initial = async () => assert.deepEqual(await results(), [true, false], 'Expected only: ' + before)
  const changed = async () => assert.deepEqual(await results(), [false, true], 'Expected only: ' + after)
  const chooseRight = async () => {
    await text(right).click()
    await changed()
  }

  await page.goto(url)
  await initial()
  await chooseRight()
  await text(left).click()
  await initial()
  await page.keyboard.press('ArrowRight')
  await changed()
  await page.keyboard.press('ArrowLeft')
  await initial()

  // Damage only the label binding. Clicking the radio itself would miss this.
  const firstId = await page.getByRole('radio', { name: left, exact: true }).getAttribute('id')
  assert.ok(firstId, 'Give the first radio an id')
  await text(right).evaluate((node, id) => { node.closest('label').htmlFor = id }, firstId)
  await assert.rejects(chooseRight, { code: 'ERR_ASSERTION', actual: [true, false], expected: [false, true] })
  await initial()

  await page.reload()
  await initial()
  await chooseRight()
  await page.emulateMedia({ media: 'print' })
  assert.deepEqual(await results(), [true, true], 'Print must show both results')
}

async function main(args) {
  if (args.length !== 5 || args.some(arg => !arg.trim())) {
    throw new Error('Usage: node check-switch.cjs FILE LABEL1 RESULT1 LABEL2 RESULT2')
  }
  const { chromium } = createRequire(resolve('package.json'))('playwright')
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
  try {
    for (const width of [320, 1120]) {
      const page = await browser.newPage({ offline: true, javaScriptEnabled: false, viewport: { width, height: 800 } })
      page.setDefaultTimeout(3000)
      await check(page, ...args)
      await page.close()
      console.log(width + 'px: label, keyboard, broken label, reload and print passed')
    }
  } finally {
    await browser.close()
  }
}

main(process.argv.slice(2)).catch(error => {
  console.error(error.message)
  process.exitCode = 1
})
