import assert from 'node:assert/strict';
import { existsSync, lstatSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { agyRelease, installationOf, uninstallAgent } from '../bridge/dsh-go-bridge/lib/agents/agent-install.js';

test('uninstallAgent removes managed Claude SDK modules, resets the module hook and keeps siblings', async () => {
  const dataRoot = mkdtempSync(join(tmpdir(), 'dsh-uninstall-sdk-'));
  try {
    const sdkDir = join(dataRoot, 'claude-sdk');
    mkdirSync(sdkDir, { recursive: true });
    writeFileSync(join(sdkDir, 'package.json'), '{}');
    const sibling = join(dataRoot, 'keep-me');
    mkdirSync(sibling);
    const calls = [];
    const module = { CLAUDE_SDK_VERSION: '0.0.0', useClaudeSdkModule: (...args) => calls.push(args) };
    const sdk = join(sdkDir, 'node_modules', '@anthropic-ai', 'claude-agent-sdk');
    mkdirSync(sdk, { recursive: true });
    writeFileSync(join(sdk, 'package.json'), '{"version":"0.0.0"}');
    const r = await uninstallAgent('claude', module, dataRoot);
    assert.equal(r.ok, true, JSON.stringify(r.tail));
    assert.equal(existsSync(sdk), false);
    assert.equal(existsSync(join(sdkDir, 'package.json')), true);
    assert.equal(existsSync(sibling), true);
    assert.deepEqual(calls, [[undefined, undefined]]);
  } finally {
    rmSync(dataRoot, { recursive: true, force: true });
  }
});

function recordAgy(dataRoot) {
  const stat = lstatSync(join(agyRelease.dir, 'agy'), { bigint: true });
  writeFileSync(join(dataRoot, 'agy-install'), [stat.dev, stat.ino, stat.mtimeNs, stat.size].join(':'));
}

test('unmanaged or replaced components do not authorize any optional cleanup', async () => {
  const oldDir = agyRelease.dir;
  const root = mkdtempSync(join(tmpdir(), 'dsh-unmanaged-'));
  agyRelease.dir = root;
  try {
    const binary = join(root, 'agy');
    writeFileSync(binary, 'original');
    recordAgy(root);
    writeFileSync(binary, 'replacement');
    const callbacks = [];
    for (const id of ['claude', 'codex', 'acp:pi', 'acp:minimax']) {
      const result = await uninstallAgent(id, {}, root, {
        deleteSessions: true,
        deleteCredentials: true,
        deleteSessionData: () => callbacks.push('sessions'),
        unbindChannel: () => callbacks.push('channel'),
      });
      assert.equal(result.ok, false, id);
    }
    assert.deepEqual(callbacks, []);
    assert.equal(existsSync(binary), true);
  } finally {
    agyRelease.dir = oldDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test('uninstallAgent removes an unreceipted or replaced agy binary without touching optional data', async () => {
  const oldDir = agyRelease.dir;
  const root = mkdtempSync(join(tmpdir(), 'dsh-unreceipted-agy-'));
  const dataRoot = mkdtempSync(join(tmpdir(), 'dsh-unreceipted-data-'));
  agyRelease.dir = root;
  try {
    const binary = join(root, 'agy');
    writeFileSync(binary, 'agy');
    writeFileSync(join(root, 'keep-cli'), 'keep');
    recordAgy(dataRoot);
    writeFileSync(binary, 'replaced');
    const callbacks = [];

    for (let run = 0; run < 2; run++) {
      const result = await uninstallAgent('acp:agy', {}, dataRoot, {
        deleteSessions: true,
        deleteCredentials: true,
        deleteSessionData: () => callbacks.push('sessions'),
        unbindChannel: () => callbacks.push('channel'),
      });
      assert.equal(result.ok, true, JSON.stringify(result.tail));
      assert.equal(existsSync(binary), false);
      assert.equal(existsSync(join(dataRoot, 'agy-install')), true);
      if (run === 0) writeFileSync(binary, 'reinstalled-without-receipt');
    }

    assert.deepEqual(callbacks, []);
    assert.equal(existsSync(join(root, 'keep-cli')), true);
  } finally {
    agyRelease.dir = oldDir;
    rmSync(root, { recursive: true, force: true });
    rmSync(dataRoot, { recursive: true, force: true });
  }
});

test('uninstallAgent deletes only the agy binary and runs session/channel cleanup before binary removal', async () => {
  const oldDir = agyRelease.dir;
  const binDir = mkdtempSync(join(tmpdir(), 'dsh-uninstall-agy-'));
  const dataRoot = mkdtempSync(join(tmpdir(), 'dsh-uninstall-data-'));
  agyRelease.dir = binDir;
  try {
    const agyPath = join(binDir, 'agy');
    writeFileSync(agyPath, 'bin');
    writeFileSync(join(binDir, 'other-cli'), 'keep');
    recordAgy(dataRoot);
    const order = [];
    const r = await uninstallAgent('acp:agy', {}, dataRoot, {
      deleteSessions: true,
      deleteCredentials: true,
      deleteSessionData: async () => { order.push(['sessions', existsSync(agyPath)]); },
      unbindChannel: async () => { order.push(['channel', existsSync(agyPath)]); },
    });
    assert.equal(r.ok, true);
    assert.deepEqual(r.tail, []);
    assert.deepEqual(order, [['sessions', true], ['channel', true]]);
    assert.equal(existsSync(agyPath), false);
    assert.equal(existsSync(join(binDir, 'other-cli')), true);
  } finally {
    agyRelease.dir = oldDir;
    rmSync(binDir, { recursive: true, force: true });
    rmSync(dataRoot, { recursive: true, force: true });
  }
});

test('uninstallAgent keeps program result ok while surfacing optional cleanup warnings, and covers all 8 agents', async () => {
  const oldDir = agyRelease.dir;
  const binDir = mkdtempSync(join(tmpdir(), 'dsh-uninstall-warn-'));
  agyRelease.dir = binDir;
  try {
    writeFileSync(join(binDir, 'agy'), 'bin');
    recordAgy(binDir);
    const r = await uninstallAgent('acp:agy', {}, binDir, {
      deleteSessions: true,
      deleteSessionData: async () => { throw new Error('2 locked'); },
    });
    assert.equal(r.ok, true);
    assert.equal(r.tail.length, 1);
    assert.match(r.tail[0], /Session cleanup incomplete/);
    const mod = { CLAUDE_SDK_VERSION: '0.0.0' };
    for (const id of ['claude', 'codex', 'acp:pi', 'acp:agy', 'acp:gemini', 'acp:qwen', 'acp:opencode', 'acp:minimax']) {
      assert.ok(installationOf(id, mod), `${id} should be uninstallable`);
    }
    const unknown = await uninstallAgent('acp:custom-x', mod, binDir);
    assert.equal(unknown.ok, false);
  } finally {
    agyRelease.dir = oldDir;
    rmSync(binDir, { recursive: true, force: true });
  }
});
