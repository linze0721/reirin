import { createReirinAgent, supportsJspi } from 'libreirin/browser'

const form = document.querySelector('form')
const button = document.querySelector('button')
const reply = document.querySelector('#reply')
const status = document.querySelector('#status')
const fields = ['#base-url', '#model', '#api-key'].map((name) => document.querySelector(name))
let agent
let activeConnection
let busy = false

if (!supportsJspi()) {
  status.textContent = 'This browser does not support WebAssembly JSPI. Try desktop Chrome or Edge.'
  button.disabled = true
}

// The browser calls the provider directly; it must allow CORS from this page.
function providerOptions(baseUrl, model, apiKey) {
  return {
    providers: {
      browser: {
        protocol: 'openai-chat-completions',
        base_url: baseUrl,
        auth: apiKey ? { type: 'bearer', env: 'PROVIDER_API_KEY' } : { type: 'none' },
      },
    },
    model: `browser:${model}`,
    credentials: apiKey ? { PROVIDER_API_KEY: apiKey } : {},
  }
}

form.addEventListener('submit', async (event) => {
  event.preventDefault()
  if (busy) return
  busy = true
  const [baseUrl, model, apiKey] = fields.map((field) => field.value.trim())
  const connection = JSON.stringify([baseUrl, model, apiKey])
  button.setAttribute('aria-disabled', 'true')
  form.setAttribute('aria-busy', 'true')
  reply.setAttribute('aria-busy', 'true')
  for (const field of fields) field.readOnly = true
  reply.value = ''
  status.textContent = 'Replying…'
  try {
    if (connection !== activeConnection) {
      await agent?.close()
      agent = undefined
    }
    agent ??= await createReirinAgent(providerOptions(baseUrl, model, apiKey))
    activeConnection = connection
    const turn = agent.prompt(new FormData(form).get('prompt'))
    for await (const event of turn) {
      if (event.type === 'text_delta') reply.value += event.delta
    }
    const { stopReason } = await turn.result
    status.textContent = stopReason === 'refused' ? 'Request failed. See the reply for details.' : 'Reply complete.'
  } catch (error) {
    status.textContent = error.message === 'HostStreamFailed'
      ? 'Unable to reach the provider. Check the URL, key, CORS policy, and connection.'
      : error.message
  } finally {
    busy = false
    button.removeAttribute('aria-disabled')
    form.removeAttribute('aria-busy')
    reply.removeAttribute('aria-busy')
    for (const field of fields) field.readOnly = false
  }
})

window.addEventListener('pagehide', () => { void agent?.close() })
button.disabled = !supportsJspi()
