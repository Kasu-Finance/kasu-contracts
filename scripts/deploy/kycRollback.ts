/** Which signer the KYC rollback batch of rotateKycSigner.ts restores. */
export type Rollback = { signer: string; source: string };

const ZERO = '0x0000000000000000000000000000000000000000';

/**
 * `override` (ROLLBACK_SIGNER_ADDRESS) wins; else the signer live right now. When that is not usable (the allow list
 * already has the new signer, or reads zero) the old chains fall back to `legacySigner`. A locked network (base-eurc,
 * base-usdt) never had that signer, so there is nothing to roll back to: undefined, and no rollback file.
 */
export function rollbackTarget(i: {
    locked: boolean;
    current: string;
    target: string;
    override?: string;
    legacySigner: string;
}): Rollback | undefined {
    if (i.override) return { signer: i.override, source: 'ROLLBACK_SIGNER_ADDRESS override' };
    if (i.current !== i.target && i.current !== ZERO)
        return { signer: i.current, source: 'current on-chain signer (pre-rotation state)' };
    if (i.locked) return undefined;
    return {
        signer: i.legacySigner,
        source:
            i.current === i.target
                ? 'Compilot NexeraIDSignerManager (rotation already applied, so the live read is not usable)'
                : 'Compilot NexeraIDSignerManager (allow list reads zero, so the live read is not usable)',
    };
}
