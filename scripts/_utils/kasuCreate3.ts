import { ethers } from 'ethers';

/**
 * KASU CREATE3 identity (CreateX). The KASU address on every chain depends only on these three values and the
 * CreateX factory address — never on the bytecode or constructor arguments. Changing any of them changes the
 * address: if the owner picks another mined pair, update all three together.
 */

/** CreateX, the same address on every chain it supports. */
export const CREATEX_ADDRESS = '0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed';

/** The only account allowed to deploy KASU (first 20 bytes of the salt). */
export const KASU_TOKEN_DEPLOYER = '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9'; // gitleaks:allow (a public address, not a key)

/**
 * Full salt: deployer (20 bytes) ‖ 0x00 (no cross-chain redeploy protection: same address on every chain) ‖
 * mined entropy (11 bytes). Never change it.
 */
export const KASU_SALT =
    '0x2e202f7a4d5f670d76921aa44b94940baa87d8f90003004be37eb60b00000000';

/** The KASU address this salt yields through CreateX. */
export const EXPECTED_KASU_ADDRESS =
    '0xCa506b64bD6bba01BA5f166B6d8DB99b8415ca50';

/** keccak256 of the CREATE3 proxy init code used by CreateX (0x67363d3d37363d34f03d5260086018f3). */
export const CREATE3_PROXY_INITCODE_HASH =
    '0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f';

/** Checks the salt layout: deployer-bound (bytes 0..19 = deployer) and cross-chain (byte 20 = 0x00). */
export function assertSaltLayout(salt: string, deployer: string): void {
    const bytes = ethers.getBytes(salt);
    if (bytes.length !== 32) {
        throw new Error('KASU salt must be 32 bytes');
    }
    if (
        ethers.getAddress(ethers.hexlify(bytes.slice(0, 20))) !==
        ethers.getAddress(deployer)
    ) {
        throw new Error('KASU salt is not bound to the KASU deployer');
    }
    if (bytes[20] !== 0) {
        throw new Error(
            'KASU salt byte 21 must be 0x00 (same address on every chain)',
        );
    }
}

/** CreateX `_guard` for a msg.sender salt without redeploy protection: keccak256(bytes32(sender) ‖ salt). */
export function guardedSalt(deployer: string, salt: string): string {
    return ethers.keccak256(
        ethers.concat([
            ethers.zeroPadValue(ethers.getAddress(deployer), 32),
            salt,
        ]),
    );
}

/** CreateX CREATE3 address: proxy = CREATE2(factory, guardedSalt, proxyInitCode); token = CREATE(proxy, nonce 1). */
export function create3Address(factory: string, guarded: string): string {
    const proxy = ethers.getCreate2Address(
        factory,
        guarded,
        CREATE3_PROXY_INITCODE_HASH,
    );
    return ethers.getAddress(
        ethers.dataSlice(
            ethers.keccak256(ethers.concat(['0xd694', proxy, '0x01'])),
            12,
        ),
    );
}

/** The KASU address derived from the pinned constants. */
export function deriveKasuAddress(): string {
    assertSaltLayout(KASU_SALT, KASU_TOKEN_DEPLOYER);
    return create3Address(
        CREATEX_ADDRESS,
        guardedSalt(KASU_TOKEN_DEPLOYER, KASU_SALT),
    );
}
