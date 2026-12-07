import assert from 'node:assert/strict';
import http from 'node:http';
import { AddressInfo } from 'node:net';
import {
    forkImpersonationRefusal,
    isLocalNodeUrl,
} from '../../scripts/_utils/localNode';

// Run: npm run test:scripts
describe('fork-only signing paths (scripts/_utils/localNode.ts)', () => {
    it('refuses fork impersonation off a local node or with DEPLOY_WRITE_ADDRESSES=true', () => {
        const local = 'http://127.0.0.1:8630';
        assert.equal(
            forkImpersonationRefusal('KASU_FORK_IMPERSONATE', local, {}),
            undefined,
        );
        assert.equal(
            forkImpersonationRefusal('KASU_FORK_IMPERSONATE', local, {
                DEPLOY_WRITE_ADDRESSES: 'false',
            }),
            undefined,
        );
        assert.match(
            forkImpersonationRefusal('KASU_FORK_IMPERSONATE', local, {
                DEPLOY_WRITE_ADDRESSES: 'true',
            })!,
            /DEPLOY_WRITE_ADDRESSES=true/,
        );
        assert.match(
            forkImpersonationRefusal(
                'KASU_FORK_IMPERSONATE',
                'https://mainnet.base.org',
                {},
            )!,
            /local fork only/,
        );
    });

    it('accepts only a node on this machine', () => {
        assert.equal(isLocalNodeUrl('http://127.0.0.1:8630'), true);
        assert.equal(isLocalNodeUrl('http://localhost:8545/'), true);
        assert.equal(isLocalNodeUrl('https://mainnet.base.org'), false);
        assert.equal(isLocalNodeUrl('https://rpc.primenumbers.xyz/'), false);
        assert.equal(isLocalNodeUrl('http://127.0.0.1.example.com'), false);
        assert.equal(isLocalNodeUrl('ws://127.0.0.1:8545'), false);
        assert.equal(isLocalNodeUrl('not a url'), false);
        assert.equal(isLocalNodeUrl(undefined), false);
    });
});

describe('ROLLOUT_FORK_ATTACH (scripts/rollout/forkTools.ts)', () => {
    let server: http.Server;
    let chainIdHex = '0x2105';

    before(async () => {
        server = http.createServer((req, res) => {
            let body = '';
            req.on('data', (c) => (body += c));
            req.on('end', () => {
                const msg = JSON.parse(body);
                const one = (m: { id: number; method: string }) => ({
                    jsonrpc: '2.0',
                    id: m.id,
                    result:
                        m.method === 'eth_chainId'
                            ? chainIdHex
                            : m.method === 'eth_blockNumber'
                            ? '0x10'
                            : null,
                });
                res.setHeader('content-type', 'application/json');
                res.end(
                    JSON.stringify(
                        Array.isArray(msg) ? msg.map(one) : one(msg),
                    ),
                );
            });
        });
        await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
        process.env.ROLLOUT_FORK_PORT = String(
            (server.address() as AddressInfo).port,
        );
        process.env.ROLLOUT_FORK_ATTACH = '1';
    });

    after(() => {
        delete process.env.ROLLOUT_FORK_ATTACH;
        delete process.env.ROLLOUT_FORK_PORT;
        server.close();
    });

    it('uses the running node, spawns nothing, and stopFork leaves it alone', async () => {
        // loaded fresh after the port is set: PORT is read when the module loads
        delete require.cache[
            require.resolve('../../scripts/rollout/forkTools')
        ];
        // eslint-disable-next-line @typescript-eslint/no-var-requires
        const ft = require('../../scripts/rollout/forkTools');
        const { anvil, provider } = await ft.startFork('unused', 8453);
        assert.equal(anvil, undefined);
        assert.equal(await provider.getBlockNumber(), 16);
        ft.stopFork(anvil); // no throw, nothing killed
        provider.destroy();
    });

    it('refuses a node on another chain', async () => {
        // eslint-disable-next-line @typescript-eslint/no-var-requires
        const ft = require('../../scripts/rollout/forkTools');
        chainIdHex = '0x32';
        await assert.rejects(
            ft.startFork('unused', 8453),
            /is chain 50, expected 8453/,
        );
        chainIdHex = '0x2105';
    });
});
