/**
 * Writes the runtime-code hashes of every deployed contract, as compiled in a hardhat build tree, to a baseline file.
 *
 *   npx ts-node scripts/rollout/bytecodeBaseline.ts <build-root> [out-file]
 *
 * `<build-root>` is a checkout of the reference commit (18bc1c4, the deployed code) compiled with `npx hardhat compile`
 * using this repository's compiler settings. Both sides must come from `hardhat compile` (the deployment settings):
 * only the trailing CBOR metadata is stripped, so a contract embedding another's creation code (the factory's
 * BeaconProxy) carries the inner metadata hash, which other settings (forge via-IR) can change without a code
 * change. A contract that does not exist there is left out (new code). The default
 * output is `test/bytecode-baseline/18bc1c4.json`, which `test/scripts/upgradeBatch.test.ts` compares with the current
 * build: every changed deployed contract must be an upgrade target of its chain.
 */
import fs from 'fs';
import path from 'path';
import { DEPLOYED_CONTRACTS, runtimeCodeHash } from './upgradeBatchLib';

export function artifactCodeHashes(root: string): Record<string, string> {
    const out: Record<string, string> = {};
    const fqns = new Set(
        Object.values(DEPLOYED_CONTRACTS).flatMap(
            (c) => [c.full, c.lite].filter(Boolean) as string[],
        ),
    );
    for (const fqn of [...fqns].sort()) {
        const [source, name] = fqn.split(':');
        const file = path.join(root, 'artifacts', source, `${name}.json`);
        if (!fs.existsSync(file)) continue;
        out[fqn] = runtimeCodeHash(
            JSON.parse(fs.readFileSync(file, 'utf8')).deployedBytecode,
        );
    }
    return out;
}

if (require.main === module) {
    const root = process.argv[2];
    if (!root)
        throw new Error('usage: bytecodeBaseline.ts <build-root> [out-file]');
    const out = path.resolve(
        process.argv[3] ??
            path.join(__dirname, '../../test/bytecode-baseline/18bc1c4.json'),
    );
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(
        out,
        JSON.stringify(artifactCodeHashes(path.resolve(root)), null, 2) + '\n',
    );
    console.log(`wrote ${out}`);
}
