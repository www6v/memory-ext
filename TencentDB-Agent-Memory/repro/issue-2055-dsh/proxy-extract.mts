/**
 * Feed the real dsh 0.2.2-rc.5 captured requests through the real MemoryProxy
 * recorder path (extractLatestUserMessage -> extractUserQueryText ->
 * recordTdaiTurn -> addConversation).
 */
import { readFile } from 'node:fs/promises'

const proxySrc = process.env['PROXY_SRC']
  ?? '/home/wangwei/wei/workspacePy/memory/TencentDB-Agent-Memory-feat-server_team/MemoryProxy/src'
const { extractLatestUserMessage, recordTdaiTurn } = await import(`${proxySrc}/tdai/recorder.ts`)
const { dshAdapter } = await import(`${proxySrc}/agent-adapters/dsh.ts`)

const captured = JSON.parse(await readFile(process.argv[2] ?? '/tmp/repro-2055/capture.json', 'utf8')) as Array<{
  attempt: number
  headers: Record<string, string>
  body: { messages?: unknown[] }
}>

const writes: unknown[] = []

for (const request of captured) {
  const body = request.body
  const kind = dshAdapter.classifyRequest(body as Record<string, unknown>, '/v1/messages', request.headers as Record<string, string>)
  const isTitle = kind === 'auxiliary'
  const userMessage = extractLatestUserMessage(body.messages ?? [])
  console.log(`\n=== request #${request.attempt} (${isTitle ? 'auxiliary:title-gen' : 'main'}) ===`)
  console.log('userMessage =', JSON.stringify(userMessage))
  console.log('userLen (client.ts log field) =', userMessage?.content.length ?? 0)
  if (isTitle || userMessage === null) {
    console.log('L0 write: skipped')
    continue
  }
  const fakeClient = {
    async addConversation(_identity: unknown, messages: unknown[]) {
      writes.push(messages)
      console.log('L0 addConversation payload messages =', JSON.stringify(messages))
    },
  }
  const fakeIdentity = { teamId: 't', agentId: 'a', userId: 'u' }
  await recordTdaiTurn(
    fakeClient as never,
    fakeIdentity as never,
    userMessage,
    `assistant reply for step ${String(request.attempt)}`,
  )
}

console.log(`\ntotal L0 writes for one user turn + one follow-up turn: ${String(writes.length)}`)
