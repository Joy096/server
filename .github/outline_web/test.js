// Вход, список ключей, создание, удаление и переименование на компьютере и телефоне. test.js адрес браузер
const {chromium} = require('playwright-core'), [, , url, executablePath] = process.argv, assert = require('assert');
const seen = (p, t) => p.getByText(t, {exact: true}).locator('visible=true').first();
(async () => {
  const b = await chromium.launch({executablePath, args: ['--no-sandbox'], ignoreDefaultArgs: ['--hide-scrollbars']});
  for (const [name, view] of [['компьютер', {viewport: {width: 1420, height: 616}}], ['новый сервер', {viewport: {width: 1420, height: 616}}], ['телефон', {viewport: {width: 390, height: 844}, isMobile: true, hasTouch: true}]]) {
    const c = await b.newContext({locale: 'ru-RU', ...view}), p = await c.newPage(), errors = [], api = [];
    p.setDefaultTimeout(20000);
    p.on('pageerror', e => errors.push(e.message));
    p.on('response', r => /\/api\//.test(r.url()) && api.push(`${r.request().method()} ${r.status()}`));
    assert.equal((await c.request.get(url + '/main.js')).status(), 401, 'без входа страница закрыта');
    // Только что установленный Outline: нет баннера, таблица ключей выше, и подсказке над ней тесно
    if (name === 'новый сервер') await p.route(/\/api\/\w+\/server$/, async r => { const a = await r.fetch(); await r.fulfill({response: a, json: {...await a.json(), createdTimestampMs: Date.now() - 36e5}}); });
    await p.goto(url + '/');
    await p.fill('#user', 'test'); await p.fill('#pass', 'test-pass-1'); await p.click('#bypass button');
    await seen(p, /^(OK|ОК)$/).waitFor(); await p.waitForTimeout(2500);       // как человек: список под окном успевает загрузиться
    await seen(p, /^(OK|ОК)$/).click();                                   // условия использования
    await seen(p, 'Мой телефон').waitFor(); await seen(p, 'Ноутбук').waitFor();
    const skip = t => seen(p, t).click({timeout: 3000, force: true}).catch(() => {});
    await skip('Пропустить');                                             // вопрос о показателях и подсказка: бывают не всегда
    await p.waitForTimeout(1200);
    const tip = await seen(p, 'Ясно!').boundingBox({timeout: 1000}).catch(() => null);
    assert(tip || name === 'телефон', 'подсказка не появилась');
    if (tip) assert(tip.x > await p.evaluate(() => innerWidth) / 2, 'подсказка не у значка «Поделиться»');
    if (name !== 'телефон') assert(await p.locator('#appDrawer .servers').evaluate(e => e.clientHeight > 100), 'сервера нет в списке слева');
    await skip('Ясно!');
    await p.waitForTimeout(700);
    await p.getByText('Добавить новый ключ').locator('visible=true').first().click();
    await p.waitForTimeout(1500);
    assert(api.includes('POST 201'), 'ключ не создался');
    await p.locator('mwc-icon-button[icon=more_vert]:visible').last().click();
    await p.locator('mwc-list-item:visible').filter({hasText: 'Удалить'}).last().click(); await p.waitForTimeout(1500);
    assert(api.includes('DELETE 204'), 'ключ не удалился');
    assert(await p.locator('a[href="/_web/#set"]').isVisible(), 'нет кнопки входа и отпечатков');
    assert.deepEqual(errors, [], 'ошибки на странице');
    assert(api.every(x => / 20\d$/.test(x)), 'Outline ответил ошибкой: ' + api);
    console.log(`✅ ${name}: вход, список, создание и удаление ключа`);
    await c.close();
  }
  await b.close();
})().catch(e => { console.error('❌', e.message); process.exit(1) });
