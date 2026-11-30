/**
 * Address-file bookkeeping for a fresh deployment (pure parts testable offline).
 *
 * `.openzeppelin/<network>-addresses.json` is the deployment's address book. A fresh deployment marks it
 * `in-progress` first and `complete` last. A run that fails leaves a half-written book; the next run must never treat
 * it as a live deployment, so the failed run moves it aside under a clear name and a later run refuses a book that is
 * still marked in progress.
 */
import fs from 'node:fs';
import path from 'node:path';

export const DEPLOYMENT_META_KEY = 'deployment';

export interface DeploymentMeta {
    status: 'in-progress' | 'complete';
    deployer: string;
    firstNonce: number;
}

export type AddressBookState = 'empty' | 'partial' | 'live';

const METADATA_KEYS = ['network', 'startBlock', DEPLOYMENT_META_KEY];

/** Classifies a parsed address book. `empty`: no contract recorded; `partial`: a deployment that did not finish. */
export function classifyAddressBook(book: Record<string, unknown>): {
    state: AddressBookState;
    reason: string;
} {
    const meta = book[DEPLOYMENT_META_KEY] as Partial<DeploymentMeta> | undefined;
    const contracts = Object.keys(book).filter((k) => !METADATA_KEYS.includes(k));
    if (meta?.status === 'in-progress') {
        return {
            state: 'partial',
            reason: `a deployment by ${meta.deployer} (first nonce ${meta.firstNonce}) was started and never completed`,
        };
    }
    if (contracts.length === 0) {
        return { state: 'empty', reason: 'no contract recorded' };
    }
    const core = ['KasuController', 'LendingPoolManager'];
    const missing = core.filter((n) => !(book[n] as { address?: string } | undefined)?.address);
    if (meta?.status !== 'complete' && missing.length > 0) {
        return { state: 'partial', reason: `the book lacks ${missing.join(', ')}` };
    }
    return { state: 'live', reason: 'complete deployment' };
}

/** Message for a run that finds a partial book. */
export function partialBookMessage(filePath: string, reason: string): string {
    return (
        `Refusing to run on top of a partial deployment: ${filePath} (${reason}).\n` +
        `A failed fresh deployment leaves contracts on chain that nothing may be built on. Move the file aside ` +
        `(for example rename it to ${path.basename(filePath, '.json')}.aborted.json), restart from a deployer that ` +
        `has no pending transactions, and run deploy_1.ts again. Contracts of the aborted run stay unused.`
    );
}

/** Renames the address book of a failed fresh deployment to `<name>.aborted-<tag>.json` and returns the new path. */
export function moveAsideAborted(filePath: string, tag: string): string {
    const dir = path.dirname(filePath);
    const base = path.basename(filePath, '.json');
    let target = path.join(dir, `${base}.aborted-${tag}.json`);
    for (let i = 1; fs.existsSync(target); i++) {
        target = path.join(dir, `${base}.aborted-${tag}-${i}.json`);
    }
    fs.renameSync(filePath, target);
    return target;
}

/** Updates the deployment marker in a book file on disk. */
export function writeDeploymentMeta(filePath: string, meta: DeploymentMeta): void {
    const book = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    book[DEPLOYMENT_META_KEY] = meta;
    fs.writeFileSync(filePath, JSON.stringify(book, null, 4));
}

/** Reads a book without creating it; undefined if the file does not exist. */
export function readAddressBook(filePath: string): Record<string, any> | undefined {
    if (!fs.existsSync(filePath)) return undefined;
    return JSON.parse(fs.readFileSync(filePath, 'utf8'));
}
