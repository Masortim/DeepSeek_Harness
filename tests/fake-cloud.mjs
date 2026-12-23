// Поддельные аккаунт и облако Ollama для сквозного теста.
//   :11600  облако: на него настоящая Ollama отправляет запросы *:cloud
//           (OLLAMA_CLOUD_BASE_URL), принятые тела пишутся в файл.
//   :11434  вход: сначала "не выполнен", затем "выполнен"; остальное
//           передаётся настоящей Ollama на :11500.
import http from 'node:http'
import fs from 'node:fs'

const log = process.argv[2]
const denied = process.argv[3] // модель, на которую "не хватает кредитов"

const read = async req => { const parts = []; for await (const p of req) parts.push(p); return Buffer.concat(parts) }
const json = (res, status, body) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)) }

http.createServer(async (req, res) => {
  const text = (await read(req)).toString()
  if (req.url.startsWith('/api/balance')) return json(res, 200, { included: { balance_usd: 0 }, purchased: { balance_usd: 12.5 } })
  if (!req.url.startsWith('/v1/chat/completions')) {
    // Описания моделей открыты всем - берём настоящие.
    const real = await fetch('https://ollama.com' + req.url, { method: req.method, headers: { 'content-type': 'application/json' }, body: text || undefined })
    return json(res, real.status, await real.json().catch(() => ({ error: 'bad reply' })))
  }
  const body = JSON.parse(text)
  fs.appendFileSync(log, JSON.stringify({ model: body.model, effort: body.reasoning_effort ?? null, max: body.max_completion_tokens ?? body.max_tokens, tools: body.tools?.length ?? 0 }) + '\n')
  if (body.model === denied) return json(res, 402, { error: { message: 'insufficient credits' } })
  const base = { id: 'x', object: 'chat.completion', created: 1, model: body.model }
  if (!body.stream) return json(res, 200, { ...base, choices: [{ index: 0, message: { role: 'assistant', content: 'ок' }, finish_reason: 'stop' }] })
  res.writeHead(200, { 'content-type': 'text/event-stream' })
  const send = (delta, finish) => res.write(`data: ${JSON.stringify({ ...base, object: 'chat.completion.chunk', choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`)
  send({ role: 'assistant', content: 'hello from cloud' }, null)
  send({}, 'stop')
  res.end('data: [DONE]\n\n')
}).listen(11600, '127.0.0.1')

let asked = 0
http.createServer(async (req, res) => {
  if (req.url === '/api/me') {
    await read(req)
    if (++asked < 3) return json(res, 401, { error: 'unauthorized', signin_url: 'https://ollama.com/connect?name=test&key=test' })
    return json(res, 200, { name: 'tester', email: 't@example.com', plan: 'free' })
  }
  const up = http.request({ host: '127.0.0.1', port: 11500, path: req.url, method: req.method, headers: { ...req.headers, host: '127.0.0.1:11500' } },
    r => { res.writeHead(r.statusCode, r.headers); r.pipe(res) })
  up.on('error', e => json(res, 502, { error: String(e) }))
  req.pipe(up)
}).listen(11434, '127.0.0.1', () => console.log('ready'))
