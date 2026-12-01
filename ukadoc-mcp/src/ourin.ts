#!/usr/bin/env node

import { execFile } from 'node:child_process';
import { lstat } from 'node:fs/promises';
import { extname, isAbsolute, join } from 'node:path';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';

const server = new Server({ name: 'ourin-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });
const readOnly = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false };

const tools = [
  {
    name: 'ourin_preview_script',
    description: 'Preview visible text using Ourin’s Sakura Script parser. Commands are not executed and variables are not expanded.',
    inputSchema: {
      type: 'object',
      properties: { script: { type: 'string', description: 'Sakura Script (up to 16 KiB UTF-8).' } },
      required: ['script'],
      additionalProperties: false,
    },
    annotations: readOnly,
  },
  {
    name: 'ourin_inspect_nar',
    description: 'Read install.txt from an archive in the configured NAR directory. Inspection uses temporary extraction.',
    inputSchema: {
      type: 'object',
      properties: { filename: { type: 'string', description: 'Basename of a .nar or .zip file.' } },
      required: ['filename'],
      additionalProperties: false,
    },
    annotations: readOnly,
  },
  {
    name: 'ourin_status',
    description: 'Get the version and running ghost names over the existing local SSTP listener.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    annotations: readOnly,
  },
] as const;

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: [...tools] }));

function runOurin(args: string[], input = ''): Promise<unknown> {
  const executable = process.env.OURIN_MCP_APP;
  if (!executable || !isAbsolute(executable)) {
    throw new Error('Set OURIN_MCP_APP to the full path of the Ourin executable inside Ourin.app.');
  }
  return new Promise((resolve, reject) => {
    const task = execFile(executable, args, { timeout: 30_000, maxBuffer: 512 * 1024 }, (error, stdout) => {
      if (error) {
        reject(new Error('Ourin could not complete the requested operation.'));
        return;
      }
      try {
        resolve(JSON.parse(stdout));
      } catch {
        reject(new Error('Ourin returned an invalid preview or manifest response.'));
      }
    });
    task.stdin?.on('error', () => { /* execFile reports process failures in its callback. */ });
    task.stdin?.end(input);
  });
}

async function inspectNar(filename: unknown): Promise<unknown> {
  const root = process.env.OURIN_MCP_NAR_DIRECTORY;
  if (!root || !isAbsolute(root)) throw new Error('Set OURIN_MCP_NAR_DIRECTORY to an approved local folder.');
  if (typeof filename !== 'string' || /[\/\\\0]/.test(filename) ||
      !['.nar', '.zip'].includes(extname(filename).toLowerCase())) {
    throw new Error('Provide a .nar or .zip filename from the configured folder.');
  }
  const path = join(root, filename);
  const file = await lstat(path).catch(() => undefined);
  if (!file?.isFile() || file.size > 256 * 1024 * 1024) {
    throw new Error('Provide a regular archive file up to 256 MiB from the configured folder.');
  }
  return runOurin(['--inspect-nar', path]);
}

async function readSstp(command: 'GetVersion' | 'GetFMO'): Promise<string> {
  const port = Number(process.env.OURIN_MCP_SSTP_PORT ?? '9801');
  if (!Number.isInteger(port) || port < 1 || port > 65_535) throw new Error('Invalid local SSTP port.');
  const origin = 'http://127.0.0.1:' + port;
  const response = await fetch(origin + '/api/sstp/v1', {
    method: 'POST',
    headers: { 'Content-Type': 'text/plain; charset=UTF-8', Origin: origin },
    body: ['EXECUTE SSTP/1.4', 'Sender: Ourin MCP', 'Charset: UTF-8', 'Command: ' + command, '', ''].join('\r\n'),
    signal: AbortSignal.timeout(3000),
    redirect: 'error',
  }).catch(() => { throw new Error('The local Ourin SSTP listener is unavailable.'); });
  if (!response.ok) throw new Error('The local SSTP listener returned HTTP ' + response.status + '.');
  const [status, ...headers] = (await response.text()).split('\r\n');
  if (!/^SSTP\/1\.\d+ 200(?: |$)/.test(status)) throw new Error('Ourin did not accept the SSTP status request.');
  const first = headers.findIndex(line => line.toLowerCase().startsWith('data:'));
  if (first === -1) return '';
  const continuation = headers.slice(first + 1);
  const last = continuation.findIndex(line => line === '' || !line.includes('\x01'));
  return [headers[first].slice(5).trimStart(), ...continuation.slice(0, last === -1 ? undefined : last)].join('\r\n');
}

function ghostNames(snapshot: string): string[] {
  const names = new Map<string, { fullname?: string; ghostname?: string; name?: string }>();
  for (const line of snapshot.split('\r\n')) {
    const match = /^([^.\r\n]+)\.(fullname|ghostname|name)\x01(.*)$/.exec(line);
    if (!match) continue;
    const [, id, field, value] = match;
    const ghost = names.get(id) ?? {};
    if (field === 'fullname' || field === 'ghostname' || field === 'name') ghost[field] = value;
    names.set(id, ghost);
  }
  return [...names.values()].map(ghost => ghost.fullname || ghost.ghostname || ghost.name || '').filter(Boolean);
}

server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
  const args = params.arguments ?? {};
  try {
    const tool = tools.find(candidate => candidate.name === params.name);
    if (!tool) throw new Error('Unknown tool.');
    if (Object.keys(args).some(key => !Object.hasOwn(tool.inputSchema.properties, key))) {
      throw new Error('Unexpected tool arguments.');
    }
    let result: unknown;
    switch (tool.name) {
      case 'ourin_preview_script': {
        const { script } = args;
        if (typeof script !== 'string' || Buffer.byteLength(script, 'utf8') > 16 * 1024) {
          throw new Error('Provide a script up to 16 KiB in UTF-8.');
        }
        result = await runOurin(['--preview-sakura'], script);
        break;
      }
      case 'ourin_inspect_nar':
        result = await inspectNar(args.filename);
        break;
      case 'ourin_status': {
        const [version, snapshot] = await Promise.all([readSstp('GetVersion'), readSstp('GetFMO')]);
        if (!version) throw new Error('Ourin returned an empty version.');
        result = { version, ghostNames: ghostNames(snapshot) };
        break;
      }
    }
    return { content: [{ type: 'text', text: JSON.stringify(result) }] };
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Ourin tool failed.';
    return { content: [{ type: 'text', text: message }], isError: true };
  }
});

server.connect(new StdioServerTransport()).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
