import assert from 'node:assert/strict'
import { test } from 'node:test'
import { errorResponse, providerFromEnv, readJson, readPrompt } from './server.mjs'

test('prompt validation trims text and rejects empty or oversized prompts', async () => {
  const request = (prompt) => new Request('https://demo.test/api/chat', {
    method: 'POST', body: JSON.stringify({ prompt }),
  })
  assert.equal(await readPrompt(request(' hello ')), 'hello')
  for (const prompt of ['', ' ', null, 123, 'x'.repeat(2001)]) {
    await assert.rejects(readPrompt(request(prompt)), { status: 400 })
  }
})

test('body limit counts streamed bytes even without content-length', async () => {
  let cancelled = false
  let chunks = 0
  const body = new ReadableStream({
    pull(controller) {
      if (chunks++ === 3) controller.close()
      else controller.enqueue(new Uint8Array(20000))
    },
    cancel() { cancelled = true },
  })
  const request = new Request('https://demo.test', { method: 'POST', body, duplex: 'half' })
  await assert.rejects(readJson(request), { status: 413 })
  assert.equal(cancelled, true)
})

test('invalid JSON is reported as a client error', async () => {
  await assert.rejects(readJson(new Request('https://demo.test', {
    method: 'POST', body: '{',
  })), { status: 400 })
})

test('provider configuration comes from the example env and keeps the key out of the definition', () => {
  const options = providerFromEnv({
    REIRIN_PROVIDER_BASE_URL: ' https://provider.test/v1 ', REIRIN_PROVIDER_MODEL: 'small', REIRIN_PROVIDER_API_KEY: 'server-key',
  })
  assert.deepEqual(options, {
    providers: {
      demo: {
        protocol: 'openai-chat-completions', base_url: 'https://provider.test/v1',
        auth: { type: 'bearer', env: 'REIRIN_PROVIDER_API_KEY' },
        model_metadata: { small: { max_output_tokens: 512 } },
      },
    },
    model: 'demo:small',
    credentials: { REIRIN_PROVIDER_API_KEY: 'server-key' },
  })
  assert.equal(JSON.stringify(options.providers).includes('server-key'), false)
})

test('Anthropic providers use x-api-key and keyless local providers use no auth', () => {
  const anthropic = providerFromEnv({
    REIRIN_PROVIDER_BASE_URL: 'https://api.anthropic.com', REIRIN_PROVIDER_MODEL: 'claude',
    REIRIN_PROVIDER_PROTOCOL: 'anthropic-messages', REIRIN_PROVIDER_API_KEY: 'k',
  })
  assert.deepEqual(anthropic.providers.demo.auth, { type: 'x-api-key', env: 'REIRIN_PROVIDER_API_KEY' })
  const local = providerFromEnv({ REIRIN_PROVIDER_BASE_URL: 'http://localhost:11434/v1', REIRIN_PROVIDER_MODEL: 'llama3' })
  assert.deepEqual(local.providers.demo.auth, { type: 'none' })
  assert.deepEqual(local.credentials, {})
})

test('a missing or unsupported provider configuration fails closed', () => {
  assert.throws(() => providerFromEnv({}), { status: 503 })
  assert.throws(() => providerFromEnv({ REIRIN_PROVIDER_BASE_URL: 'https://provider.test/v1' }), { status: 503 })
  assert.throws(() => providerFromEnv({
    REIRIN_PROVIDER_BASE_URL: 'https://provider.test/v1', REIRIN_PROVIDER_MODEL: 'm', REIRIN_PROVIDER_PROTOCOL: 'other',
  }), { status: 503 })
  assert.equal(errorResponse(Object.assign(new Error('x'), { status: 503 })).status, 503)
})
