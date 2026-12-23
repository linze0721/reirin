function fail(status, message) {
  throw Object.assign(new Error(message), { status })
}

const protocols = new Set(['openai-chat-completions', 'openai-responses', 'anthropic-messages'])

// Every server example reads the same provider configuration from its env:
// REIRIN_PROVIDER_BASE_URL and REIRIN_PROVIDER_MODEL are required;
// REIRIN_PROVIDER_PROTOCOL defaults to openai-chat-completions; without
// REIRIN_PROVIDER_API_KEY the provider is called unauthenticated (local servers).
export function providerFromEnv(env = process.env) {
  const baseUrl = env.REIRIN_PROVIDER_BASE_URL?.trim()
  const model = env.REIRIN_PROVIDER_MODEL?.trim()
  if (!baseUrl || !model) fail(503, 'The demo is not configured yet.')
  const protocol = env.REIRIN_PROVIDER_PROTOCOL?.trim() || 'openai-chat-completions'
  if (!protocols.has(protocol)) fail(503, 'The demo provider protocol is not supported.')
  const key = env.REIRIN_PROVIDER_API_KEY
  const auth = key
    ? { type: protocol === 'anthropic-messages' ? 'x-api-key' : 'bearer', env: 'REIRIN_PROVIDER_API_KEY' }
    : { type: 'none' }
  return {
    providers: {
      demo: {
        protocol, base_url: baseUrl, auth,
        // Public demos cap each reply; raise this for your own app.
        model_metadata: { [model]: { max_output_tokens: 512 } },
      },
    },
    model: `demo:${model}`,
    credentials: key ? { REIRIN_PROVIDER_API_KEY: key } : {},
  }
}

export async function readJson(request) {
  const reader = request.body?.getReader()
  if (!reader) fail(400, 'Send a JSON request body.')
  const chunks = []
  let size = 0
  try {
    while (true) {
      const { value, done } = await reader.read()
      if (done) break
      size += value.byteLength
      if (size > 32768) {
        await reader.cancel()
        fail(413, 'This conversation is too long. Start a new one.')
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }
  const bytes = new Uint8Array(size)
  let offset = 0
  for (const chunk of chunks) {
    bytes.set(chunk, offset)
    offset += chunk.byteLength
  }
  try { return JSON.parse(new TextDecoder().decode(bytes)) }
  catch { fail(400, 'Send valid JSON.') }
}

export async function readPrompt(request) {
  const body = await readJson(request)
  const prompt = typeof body?.prompt === 'string' ? body.prompt.trim() : ''
  if (!prompt || prompt.length > 2000) fail(400, 'Enter a prompt of 1–2,000 characters.')
  return prompt
}

export function errorResponse(error) {
  const status = Number.isInteger(error?.status) ? error.status : 502
  return new Response(status < 500 ? error.message : 'The demo could not respond. Try again shortly.', {
    status, headers: { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' },
  })
}
