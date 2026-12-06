/**
 * Reproduce TencentCloud/TencentDB-Agent-Memory#2055 against real dsh sources.
 *
 * Boots the shipped headless profile with time-context enabled at every step,
 * points the real deepseek-official Messages adapter at a local capture server,
 * runs two user turns (the first performs one bash tool call -> two steps), and
 * writes every captured wire request to capture.json.
 */

import { createServer } from 'node:http'
import type { IncomingHttpHeaders, IncomingMessage, ServerResponse } from 'node:http'
import { once } from 'node:events'
import { mkdir, writeFile } from 'node:fs/promises'
import type { AddressInfo } from 'node:net'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { resolveConfigPath } from '@deepseek-ai/dsh-app-boot'
import { runFixtureTurn } from '@deepseek-ai/dsh-loader-smoke'
import { bootProductionProfile } from '/home/wangwei/wei/workspacePy/harness/deepseek-harness/packages/test-support/loader-smoke/tests/fixtures/production-profile.ts'

const root = '/tmp/repro-2055'
const workspace = join(root, 'workspace')
const output = join(root, 'capture.json')

interface CapturedRequest {
  readonly attempt: number
  readonly method: string
  readonly url: string
  readonly headers: IncomingHttpHeaders
  readonly body: unknown
}

const captured: CapturedRequest[] = []
let attempt = 0

function sse(response: ServerResponse, events: readonly Record<string, unknown>[]): void {
  response.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' })
  for (const event of events) {
    response.write(`event: ${String(event['type'])}\ndata: ${JSON.stringify(event)}\n\n`)
  }
  response.end()
}

function textReply(text: string): Record<string, unknown>[] {
  return [
    { type: 'message_start', message: { id: 'repro-msg', type: 'message', role: 'assistant', model: 'deepseek-flash', content: [], usage: { input_tokens: 1, output_tokens: 0 } } },
    { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
    { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } },
    { type: 'content_block_stop', index: 0 },
    { type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 1 } },
    { type: 'message_stop' },
  ]
}

function toolCallReply(name: string, input: string): Record<string, unknown>[] {
  const midpoint = Math.floor(input.length / 2)
  return [
    { type: 'message_start', message: { id: 'repro-msg', type: 'message', role: 'assistant', model: 'deepseek-flash', content: [], usage: { input_tokens: 1, output_tokens: 0 } } },
    { type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: 'mock-call-1', name, input: {} } },
    { type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: input.slice(0, midpoint) } },
    { type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: input.slice(midpoint) } },
    { type: 'content_block_stop', index: 0 },
    { type: 'message_delta', delta: { stop_reason: 'tool_use', stop_sequence: null }, usage: { output_tokens: 1 } },
    { type: 'message_stop' },
  ]
}

async function readBody(request: IncomingMessage): Promise<unknown> {
  const chunks: Buffer[] = []
  for await (const chunk of request) chunks.push(Buffer.from(chunk))
  return JSON.parse(Buffer.concat(chunks).toString('utf8')) as unknown
}

async function startCaptureServer(): Promise<{ baseURL: string; close(): Promise<void> }> {
  const server = createServer((request, response) => {
    void (async () => {
      attempt += 1
      const body = await readBody(request)
      captured.push({
        attempt,
        method: request.method ?? '',
        url: request.url ?? '',
        headers: request.headers,
        body,
      })
      // Turn 1 step 1: ask for one bash call. Every later request: plain text.
      if (attempt === 1) {
        sse(response, toolCallReply('bash', JSON.stringify({
          description: 'Print a repro marker',
          command: 'echo repro-2055-tool-ran',
        })))
      } else {
        sse(response, textReply('mock answer for step ' + String(attempt)))
      }
    })().catch((error: unknown) => {
      response.statusCode = 500
      response.end(String(error))
    })
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const { port } = server.address() as AddressInfo
  return {
    baseURL: `http://127.0.0.1:${String(port)}`,
    async close() {
      server.closeAllConnections()
      await new Promise<void>((resolve, reject) => server.close(error => error === undefined ? resolve() : reject(error)))
    },
  }
}

await mkdir(workspace, { recursive: true })
process.chdir(workspace)

const server = await startCaptureServer()
process.env['DEEPSEEK_BASE_URL'] = server.baseURL
process.env['DEEPSEEK_API_KEY'] = 'repro-key'
process.env['DSH_HOME'] = join(root, 'dsh-home')
process.env['DSH_AGENTS_HOME'] = join(root, 'agents-home')
process.env['DSH_TELEMETRY_DISABLED'] = '1'
process.env['TZ'] = 'Asia/Shanghai'

const overlay = resolveConfigPath(fileURLToPath(new URL('./repro.patch.yml', import.meta.url)), undefined)
const ctx = await bootProductionProfile({
  binName: 'repro-2055',
  profile: 'headless',
  overlayPaths: [overlay],
})
try {
  await runFixtureTurn(ctx, { task: '请帮我把发布窗口改到周五' })
  await runFixtureTurn(ctx, { task: '再帮我确认一下周报' })
} finally {
  await ctx.fiber.dispose()
  await server.close()
}

await writeFile(output, JSON.stringify(captured, null, 2))
console.log(JSON.stringify({ requests: captured.length, output }))
