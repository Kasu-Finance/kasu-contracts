/**
 * Chain and build-info reads for the wiring checks (immutables of an implementation, initializer-written storage of a
 * proxy). The comparison lives in deploymentWiring.ts.
 */
import hre from 'hardhat';
import { Provider, getAddress } from 'ethers';
import { FoundImmutable } from './deploymentWiring';

function collectVariables(node: any, ids: Set<number>, out: Map<number, { name: string; typeString: string }>) {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) {
        for (const n of node) collectVariables(n, ids, out);
        return;
    }
    if (node.nodeType === 'VariableDeclaration' && ids.has(node.id)) {
        out.set(node.id, { name: node.name, typeString: node.typeDescriptions?.typeString ?? '' });
    }
    for (const v of Object.values(node)) {
        if (v && typeof v === 'object') collectVariables(v, ids, out);
    }
}

async function loadContract(contractName: string): Promise<{ info: any; out: any; fqn: string } | undefined> {
    const fqns = await hre.artifacts.getAllFullyQualifiedNames();
    const fqn = fqns.find((n) => n.endsWith(`:${contractName}`));
    if (!fqn) return undefined;
    const info = await hre.artifacts.getBuildInfo(fqn);
    if (!info) return undefined;
    const [sourceName] = fqn.split(':');
    const out = info.output?.contracts?.[sourceName]?.[contractName];
    return out ? { info, out, fqn } : undefined;
}

/** Address-sized immutables of the deployed implementation, with their variable names. */
export async function readImmutables(
    provider: Provider,
    implementation: string,
    contractName: string,
): Promise<FoundImmutable[] | undefined> {
    const loaded = await loadContract(contractName);
    if (!loaded) return undefined;
    const refs: Record<string, Array<{ start: number; length: number }>> =
        loaded.out.evm?.deployedBytecode?.immutableReferences ?? {};
    const ids = new Set(Object.keys(refs).map(Number));
    if (ids.size === 0) return [];
    const variables = new Map<number, { name: string; typeString: string }>();
    for (const source of Object.values(loaded.info.output.sources) as any[]) {
        collectVariables(source.ast, ids, variables);
    }
    const code = (await provider.getCode(implementation)).slice(2);
    const found: FoundImmutable[] = [];
    const seen = new Set<string>();
    for (const [id, offsets] of Object.entries(refs)) {
        const variable = variables.get(Number(id));
        if (!variable) continue;
        for (const { start, length } of offsets) {
            const word = code.slice(start * 2, (start + length) * 2);
            if (word.length !== 64) continue;
            const value = /^0{24}/.test(word) ? getAddress('0x' + word.slice(24)) : '0x' + word;
            const key = `${variable.name}:${value}`;
            if (seen.has(key)) continue; // one immutable is embedded at every place it is read
            seen.add(key);
            found.push({ name: variable.name, value, typeString: variable.typeString });
        }
    }
    return found;
}

/** Reads address-typed storage variables of a proxy by label, using the compiler's storage layout. */
export async function readStorageAddresses(
    provider: Provider,
    proxy: string,
    contractName: string,
    labels: string[],
): Promise<Record<string, string | undefined>> {
    const loaded = await loadContract(contractName);
    const layout = loaded?.out.storageLayout;
    const result: Record<string, string | undefined> = {};
    for (const label of labels) {
        const entry = layout?.storage?.find((s: any) => s.label === label);
        if (!entry || layout.types?.[entry.type]?.numberOfBytes !== '20') {
            result[label] = undefined;
            continue;
        }
        const word = (await provider.getStorage(proxy, BigInt(entry.slot))).slice(2).padStart(64, '0');
        const end = 64 - entry.offset * 2;
        result[label] = getAddress('0x' + word.slice(end - 40, end));
    }
    return result;
}
