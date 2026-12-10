import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const [codex, state] = process.argv.slice(2);
const home = process.env.HOME;
const profile = process.env.CODEX_HOME;
if (!codex || !state || !home || !profile || !home.startsWith(state + '/') || !profile.startsWith(state + '/')) {
  throw new Error('The Codex fixture requires a separate home and Codex profile inside its disposable state directory.');
}

const outcomes = [
  { action: 'approve', state: 'succeeded' },
  { action: 'deny', state: 'denied' },
];
const submissions = new Map();
const lookups = new Map();
const notices = [];
const problems = [];
const turns = new Map();

function assert(value, message) {
  if (!value) throw new Error(message);
}

function toolCall(input, name, args, callID) {
  const tools = input.tools.flatMap(tool => tool.type === 'namespace'
    ? tool.tools.map(entry => ({ name: entry.name, namespace: tool.name }))
    : [{ name: tool.name }]);
  const tool = tools.find(tool => tool.namespace === 'mcp__stagefright' && tool.name === name)
    ?? tools.find(tool => tool.name === `mcp__stagefright__${name}`);
  assert(tool, `The model was not offered Stagefright's ${name} tool.`);
  return { type: 'function_call', ...tool, call_id: callID, arguments: JSON.stringify(args), status: 'completed' };
}

function chooseReply(request) {
  const inputs = request.input ?? [];
  const text = inputs.filter(item => item.role === 'user')
    .flatMap(item => typeof item.content === 'string' ? [item.content] : (item.content ?? []).map(part => part.text));
  const outcome = outcomes.find(item => text.includes(`stagefright-fixture-${item.action}`));
  assert(outcome, 'The fixture model received an unexpected turn.');
  const marker = `call_stagefright_${outcome.action}`;
  const returned = id => inputs.some(item => item.type === 'function_call_output' && item.call_id === id);
  const notice = text.find(entry => entry?.startsWith('Stagefright request '));
  if (notice) {
    const submission = submissions.get(outcome.action);
    assert(submission, 'The fixture model received a notice before its submission.');
    assert(notice === `Stagefright request ${submission.id.toLowerCase()} finished with state ${outcome.state}.`,
      'A queued notice had the wrong request, state or content.');
    if (!returned(marker + '_result')) {
      notices.push(outcome.action);
      return toolCall(request, 'result', { receipt: submission.receipt }, marker + '_result');
    }
  } else if (!returned(marker)) {
    return toolCall(request, 'submit', {
      binding: 'fixture',
      arguments: [outcome.action, 'two words', '', '--literal'],
      directory: state,
      reason: 'Synthetic Stagefright fixture request.',
    }, marker);
  }
  return {
    type: 'message', id: 'msg_stagefright_fixture', role: 'assistant',
    content: [{ type: 'output_text', text: 'Fixture acknowledged.' }], status: 'completed',
  };
}

const model = http.createServer(async (req, res) => {
  try {
    let body = '';
    for await (const chunk of req) body += chunk;
    const item = chooseReply(JSON.parse(body));
    const response = {
      id: 'resp_stagefright_fixture', object: 'response', model: 'fixture', status: 'completed', output: [item],
      usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 },
    };
    const events = [
      { type: 'response.created', response: { ...response, status: 'in_progress', output: [] } },
      { type: 'response.output_item.added', output_index: 0, item },
      { type: 'response.output_item.done', output_index: 0, item },
      { type: 'response.completed', response },
    ];
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    for (const event of events) res.write('data: ' + JSON.stringify(event) + '\n\n');
    res.end();
  } catch (error) {
    problems.push(error.message);
    res.writeHead(400).end('Unexpected fixture request.');
  }
});

const sleep = duration => new Promise(resolve => setTimeout(resolve, duration));
const listen = server => new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const close = server => new Promise(resolve => server.close(resolve));
async function eventually(test, message) {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    if (problems.length) throw new Error(problems.join('\n'));
    if (test()) return;
    await sleep(50);
  }
  throw new Error(message);
}

await listen(model);
const config = path.join(profile, 'config.toml');
fs.writeFileSync(config, [
  'model = "fixture"',
  'model_provider = "stagefright_fixture"',
  'check_for_update_on_startup = false',
  'web_search = "disabled"',
  '[model_providers.stagefright_fixture]',
  'name = "Stagefright fixture"',
  `base_url = "http://127.0.0.1:${model.address().port}/v1"`,
  'wire_api = "responses"',
  fs.readFileSync(config, 'utf8'),
].join('\n'));

const reservation = http.createServer();
await listen(reservation);
const url = `ws://127.0.0.1:${reservation.address().port}`;
await close(reservation);

const app = spawn(codex, [
  '-c', 'mcp_servers.stagefright.defer_loading=false',
  '-c', 'mcp_servers.stagefright.default_tools_approval_mode="approve"',
  'app-server', '--listen', url,
], { cwd: home, env: process.env, stdio: ['ignore', 'ignore', 'pipe'] });
let appErrors = '';
app.stderr.on('data', data => { appErrors = (appErrors + data).slice(-6000); });
app.on('error', error => problems.push(error.message));

let socket;
const threadActions = new Map();
try {
  for (let attempt = 0; attempt < 75 && !socket; attempt++) {
    try {
      socket = await new Promise((resolve, reject) => {
        const candidate = new WebSocket(url);
        candidate.onopen = () => resolve(candidate);
        candidate.onerror = reject;
      });
    } catch {
      await sleep(100);
    }
  }
  assert(socket, 'The isolated Codex app-server never opened.');
  let nextID = 0;
  const replies = new Map();
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (replies.has(message.id)) {
      replies.get(message.id)(message);
      replies.delete(message.id);
    }
    const params = message.params;
    if (message.method === 'turn/completed') {
      const { threadId, turn } = params;
      if (turn.status !== 'completed') problems.push(`Fixture turn did not complete: ${turn.status}`);
      turns.set(threadId, (turns.get(threadId) ?? 0) + 1);
    }
    if (message.method !== 'item/completed' || params?.item?.type !== 'mcpToolCall') return;
    const item = params.item;
    const action = threadActions.get(params.threadId);
    const result = item.result?.structuredContent;
    if (!result || !action || item.status !== 'completed') {
      problems.push(`Fixture MCP tool failed: ${item.tool} (${item.status})`);
      return;
    }
    if (item.tool === 'submit') submissions.set(action, { ...result, action, thread: params.threadId });
    if (item.tool === 'result') lookups.set(action, { ...result, thread: params.threadId });
  };

  async function rpc(method, params) {
    const id = ++nextID;
    const reply = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`Fixture RPC timed out: ${method}`)), 8000);
      replies.set(id, value => {
        clearTimeout(timer);
        resolve(value);
      });
      socket.send(JSON.stringify({ id, method, params }));
    });
    if (reply.error) throw new Error(`${method}: ${reply.error.message}`);
    return reply.result;
  }

  await rpc('initialize', { clientInfo: { name: 'stagefright_fixture', version: '1' }, capabilities: { experimentalApi: true } });
  socket.send(JSON.stringify({ method: 'initialized', params: {} }));
  for (const { action } of outcomes) {
    const { thread } = await rpc('thread/start', {
      cwd: home, approvalPolicy: 'never', sandbox: 'read-only', modelProvider: 'stagefright_fixture', model: 'fixture',
    });
    threadActions.set(thread.id, action);
    await rpc('turn/start', { threadId: thread.id, input: [{ type: 'text', text: `stagefright-fixture-${action}` }] });
    await eventually(() => turns.get(thread.id) === 1, `The ${action} thread never returned to idle.`);
    assert(submissions.get(action)?.state === 'pending', 'The MCP submit did not return a pending receipt while idle.');
  }

  const handoff = path.join(state, 'handoff.json');
  fs.writeFileSync(handoff + '.tmp', JSON.stringify([...submissions.values()]), { mode: 0o600 });
  fs.renameSync(handoff + '.tmp', handoff);
  await eventually(() => [...threadActions.keys()].every(thread => turns.get(thread) === 2),
    'The notices did not resume both idle fixture threads.');
  assert(notices.length === 2 && new Set(notices).size === 2, 'Expected one fixed completion notice per thread.');
  for (const { action, state: expected } of outcomes) {
    const lookup = lookups.get(action);
    const submitted = submissions.get(action);
    assert(lookup?.thread === submitted.thread && lookup.id === submitted.id && lookup.state === expected,
      'The originating thread could not retrieve the result by receipt.');
  }
  assert(lookups.get('approve').completion.execution._0.stdout === 'approve [REDACTED]\n', 'Expected redacted execution output.');
  assert(lookups.get('deny').completion.denied.reason === 'Reviewer said no.', 'Expected the denial reason in receipt lookup only.');
  console.log('Verified two idle Codex threads each received their own fixed Stagefright notice and read their result by receipt.');
} catch (error) {
  if (appErrors) console.error(appErrors);
  throw error;
} finally {
  socket?.close();
  app.kill();
  model.closeAllConnections();
  await close(model);
}
