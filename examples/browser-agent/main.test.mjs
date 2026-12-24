import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { createContext, SourceTextModule, SyntheticModule } from 'node:vm'

const source = await readFile(new URL('./main.js', import.meta.url), 'utf8')

const plain = (value) => JSON.parse(JSON.stringify(value))

async function page({ baseUrl = 'http://localhost:11434/v1', model = 'llama3', key = '', fail = false, stopReason = 'stop', duringPrompt } = {}) {
  const elements = Object.fromEntries(['form', 'button', '#reply', '#status', '#base-url', '#model', '#api-key'].map((name) => {
    const attributes = new Map()
    return [name, {
      value: '', textContent: '', disabled: false, readOnly: false,
      setAttribute(attr, value) { attributes.set(attr, String(value)) },
      removeAttribute(attr) { attributes.delete(attr) },
      getAttribute(attr) { return attributes.has(attr) ? attributes.get(attr) : null },
    }]
  }))
  elements['#base-url'].value = baseUrl
  elements['#model'].value = model
  elements['#api-key'].value = key
  let submit
  elements.form.addEventListener = (name, handler) => { if (name === 'submit') submit = handler }
  const agents = []
  const storage = { setItem() { assert.fail('Keys must not be saved') } }
  const context = createContext({
    document: { querySelector: (name) => elements[name] },
    window: { addEventListener() {} },
    localStorage: storage,
    sessionStorage: storage,
    FormData: class { get() { return 'hello' } },
    fetch: () => assert.fail('the example must not fetch outside the SDK'),
  })
  const sdk = new SyntheticModule(['createReirinAgent', 'supportsJspi'], function () {
    this.setExport('supportsJspi', () => true)
    this.setExport('createReirinAgent', async (options) => {
      const agent = {
        options, closed: false, promptCalls: 0,
        async close() { this.closed = true },
        prompt() {
          this.promptCalls += 1
          return {
            result: Promise.resolve({ stopReason }),
            async *[Symbol.asyncIterator]() {
              await duringPrompt?.(elements, () => submit({ preventDefault() {} }))
              if (fail) throw new Error(typeof fail === 'string' ? fail : 'Invalid key')
              yield { type: 'text_delta', delta: 'hello' }
            },
          }
        },
      }
      agents.push(agent)
      return agent
    })
  }, { context })
  const module = new SourceTextModule(source, { context })
  await module.link(() => sdk)
  await module.evaluate()
  return { elements, agents, submit: () => submit({ preventDefault() {} }) }
}

test('a keyless provider is configured without auth and reuses the conversation', async () => {
  const app = await page()
  await app.submit()
  await app.submit()
  assert.equal(app.agents.length, 1)
  assert.deepEqual(plain(app.agents[0].options), {
    providers: { browser: { protocol: 'openai-chat-completions', base_url: 'http://localhost:11434/v1', auth: { type: 'none' } } },
    model: 'browser:llama3',
    credentials: {},
  })
  assert.equal(app.elements['#reply'].value, 'hello')
})

test('an entered key becomes a bearer credential held by the host', async () => {
  const app = await page({ key: '  test-user-key  ' })
  await app.submit()
  const { providers, credentials } = app.agents[0].options
  assert.deepEqual(plain(providers.browser.auth), { type: 'bearer', env: 'PROVIDER_API_KEY' })
  assert.deepEqual(plain(credentials), { PROVIDER_API_KEY: 'test-user-key' })
})

test('changing any connection field closes the old conversation', async () => {
  const app = await page()
  await app.submit()
  app.elements['#api-key'].value = 'test-user-key'
  await app.submit()
  app.elements['#model'].value = 'other'
  await app.submit()
  assert.equal(app.agents.length, 3)
  assert.equal(app.agents[0].closed, true)
  assert.equal(app.agents[1].closed, true)
  assert.equal(app.agents[2].closed, false)
  assert.equal(app.agents[2].options.model, 'browser:other')
})

test('the fields are locked during the request and restored afterward', async () => {
  const app = await page({ duringPrompt(elements) {
    for (const name of ['#base-url', '#model', '#api-key']) {
      assert.equal(elements[name].readOnly, true)
      assert.equal(elements[name].disabled, false)
    }
    assert.equal(elements.button.disabled, false)
    assert.equal(elements.button.getAttribute('aria-disabled'), 'true')
    assert.equal(elements.form.getAttribute('aria-busy'), 'true')
    assert.equal(elements['#reply'].getAttribute('aria-busy'), 'true')
  } })
  await app.submit()
  for (const name of ['#base-url', '#model', '#api-key']) {
    assert.equal(app.elements[name].readOnly, false)
    assert.equal(app.elements[name].disabled, false)
  }
  assert.equal(app.elements.button.disabled, false)
  assert.equal(app.elements.button.getAttribute('aria-disabled'), null)
  assert.equal(app.elements.form.getAttribute('aria-busy'), null)
  assert.equal(app.elements['#reply'].getAttribute('aria-busy'), null)
  assert.equal(app.elements['#reply'].value, 'hello')
})

test('a duplicate submit while a request is in flight is ignored', async () => {
  const app = await page({ async duringPrompt(_elements, submitAgain) {
    await submitAgain()
  } })
  await app.submit()
  assert.equal(app.agents.length, 1)
  assert.equal(app.agents[0].promptCalls, 1)
  assert.equal(app.elements.button.getAttribute('aria-disabled'), null)
})

test('a failed request reports the error and unlocks the form', async () => {
  const app = await page({ fail: true })
  await app.submit()
  assert.equal(app.elements['#status'].textContent, 'Invalid key')
  assert.equal(app.elements.button.disabled, false)
  assert.equal(app.elements.button.getAttribute('aria-disabled'), null)
  assert.equal(app.elements.form.getAttribute('aria-busy'), null)
  assert.equal(app.elements['#reply'].getAttribute('aria-busy'), null)
  for (const name of ['#base-url', '#model', '#api-key']) assert.equal(app.elements[name].readOnly, false)
})

test('a refused request is not reported as a successful reply', async () => {
  const app = await page({ stopReason: 'refused' })
  await app.submit()
  assert.equal(app.elements['#status'].textContent, 'Request failed. See the reply for details.')
})

test('a browser transport failure explains what the visitor can try', async () => {
  const app = await page({ fail: 'HostStreamFailed' })
  await app.submit()
  assert.equal(app.elements['#status'].textContent, 'Unable to reach the provider. Check the URL, key, CORS policy, and connection.')
})
