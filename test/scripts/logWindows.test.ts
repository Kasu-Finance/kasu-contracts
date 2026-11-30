import assert from 'node:assert/strict';
import {
    getLogsInWindows,
    isRangeLimitError,
} from '../../scripts/recovery/k1/logWindows';

// Run: npm run test:scripts
describe('chunked getLogs over nodes with different range limits (scripts/recovery/k1/logWindows.ts)', () => {
    const rangeError = () =>
        Object.assign(new Error('Block range is too large'), {
            code: -32062,
        });

    /** A fake RPC whose logs are one per block; `limit(n)` is the largest range the answering node accepts. */
    function node(limit: (call: number) => number) {
        const calls: [number, number][] = [];
        const fetch = async (from: number, to: number) => {
            calls.push([from, to]);
            if (to - from + 1 > limit(calls.length)) throw rangeError();
            const out: number[] = [];
            for (let b = from; b <= to; ++b) out.push(b);
            return out;
        };
        return { fetch, calls };
    }

    const every = (from: number, to: number) =>
        Array.from({ length: to - from + 1 }, (_, i) => from + i);

    it('reads every block once with a node that accepts the chunk', async () => {
        const n = node(() => 10_000);
        assert.deepEqual(
            await getLogsInWindows(n.fetch, 100, 25_099, 10_000),
            every(100, 25_099),
        );
        assert.equal(n.calls.length, 3);
    });

    it('retries a refused window (another node may serve it), then reads it whole', async () => {
        // the first call lands on a 1,000-block node, the retry on a 10,000-block node
        const n = node((call) => (call === 1 ? 1_000 : 10_000));
        assert.deepEqual(
            await getLogsInWindows(n.fetch, 0, 9_999, 10_000),
            every(0, 9_999),
        );
        assert.deepEqual(n.calls, [
            [0, 9_999],
            [0, 9_999],
        ]);
    });

    it('splits a window every node refuses, and still reads every block exactly once', async () => {
        const n = node(() => 1_000);
        const logs = await getLogsInWindows(n.fetch, 5, 12_345, 10_000);
        assert.deepEqual(logs, every(5, 12_345));
        assert.ok(n.calls.every(([f, t]) => t >= f));
    });

    it('throws any other error unchanged, and a one-block window that is still refused', async () => {
        const boom = new Error('connection reset');
        await assert.rejects(
            getLogsInWindows(
                async () => {
                    throw boom;
                },
                0,
                10,
                5,
            ),
            (e) => e === boom,
        );
        await assert.rejects(
            getLogsInWindows(node(() => 0).fetch, 0, 3, 4),
            /Block range is too large/,
        );
        await assert.rejects(
            getLogsInWindows(node(() => 1).fetch, 0, 3, 0),
            /invalid log chunk/,
        );
    });

    it('recognises only range-limit errors', () => {
        assert.equal(isRangeLimitError(rangeError()), true);
        assert.equal(
            isRangeLimitError({
                error: {
                    code: -32012,
                    message: 'getLogs request exceeded max allowed range',
                },
            }),
            true,
        );
        assert.equal(
            isRangeLimitError(
                new Error('ProviderError: Block range is too large'),
            ),
            true,
        );
        assert.equal(isRangeLimitError(new Error('execution reverted')), false);
        assert.equal(isRangeLimitError({ code: -32000 }), false);
        assert.equal(isRangeLimitError(undefined), false);
    });
});
