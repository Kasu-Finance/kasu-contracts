import assert from 'node:assert/strict';
import {
    DEFAULT_RPC_TIMEOUT_MS,
    MAX_RPC_TIMEOUT_MS,
    rpcTimeoutMs,
} from '../../scripts/_utils/rpcTimeout';

// Run: npm run test:scripts
describe('RPC HTTP timeout for the live networks (scripts/_utils/rpcTimeout.ts)', () => {
    it('defaults to well above hardhat 20 s default', () => {
        assert.equal(rpcTimeoutMs({}), DEFAULT_RPC_TIMEOUT_MS);
        assert.equal(
            rpcTimeoutMs({ RPC_TIMEOUT_MS: '' }),
            DEFAULT_RPC_TIMEOUT_MS,
        );
        assert.ok(DEFAULT_RPC_TIMEOUT_MS > 20_000);
    });
    it('refuses values above the Node timer limit', () => {
        assert.equal(
            rpcTimeoutMs({ RPC_TIMEOUT_MS: String(MAX_RPC_TIMEOUT_MS) }),
            MAX_RPC_TIMEOUT_MS,
        );
        assert.throws(
            () =>
                rpcTimeoutMs({
                    RPC_TIMEOUT_MS: String(MAX_RPC_TIMEOUT_MS + 1),
                }),
            /RPC_TIMEOUT_MS/,
        );
        assert.throws(
            () => rpcTimeoutMs({ RPC_TIMEOUT_MS: '1e12' }),
            /RPC_TIMEOUT_MS/,
        );
    });
    it('takes RPC_TIMEOUT_MS and refuses nonsense', () => {
        assert.equal(rpcTimeoutMs({ RPC_TIMEOUT_MS: '300000' }), 300_000);
        assert.throws(
            () => rpcTimeoutMs({ RPC_TIMEOUT_MS: 'abc' }),
            /RPC_TIMEOUT_MS/,
        );
        assert.throws(
            () => rpcTimeoutMs({ RPC_TIMEOUT_MS: '10' }),
            /RPC_TIMEOUT_MS/,
        );
    });
    it('is wired into the base, base-eurc, base-usdt, xdc and xdc-usdc networks', () => {
        const cfg = require('fs').readFileSync(
            require('path').join(__dirname, '../../hardhat.config.ts'),
            'utf8',
        );
        for (const net of ['base: {', "'base-eurc': {", "'base-usdt': {", 'xdc: {', "'xdc-usdc': {"]) {
            const block = cfg.slice(
                cfg.indexOf(net),
                cfg.indexOf('}', cfg.indexOf(net)),
            );
            assert.match(
                block,
                /timeout: rpcTimeoutMs\(\)/,
                `${net} has the RPC timeout`,
            );
        }
    });
});
