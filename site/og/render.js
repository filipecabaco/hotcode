// Renders og.html to site/assets/og.png at 1200x630, the Open Graph size.
//
//     node site/og/render.js
//
// Needs Playwright with Chromium, and the fonts the page names (Inter, Bitstream Charter).
// The PNG is committed: the site build itself does not need a browser.
const path = require('path');
const { chromium } = require('playwright');

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, deviceScaleFactor: 1 });
  await page.goto('file://' + path.join(__dirname, 'og.html'));
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: path.join(__dirname, '..', 'assets', 'og.png') });
  await browser.close();
})();
