import assert from 'node:assert/strict';
import {
    CREATEX_ADDRESS,
    EXPECTED_KASU_ADDRESS,
    KASU_SALT,
    KASU_TOKEN_DEPLOYER,
    assertSaltLayout,
    create3Address,
    deriveKasuAddress,
    guardedSalt,
} from '../../scripts/_utils/kasuCreate3';

// Run: npm run test:scripts
describe('KASU CREATE3 identity (scripts/_utils/kasuCreate3.ts)', () => {
    it('pins the mined salt to the expected address', () => {
        assert.equal(
            KASU_SALT,
            '0x2e202f7a4d5f670d76921aa44b94940baa87d8f90003004be37eb60b00000000',
        );
        assert.equal(
            EXPECTED_KASU_ADDRESS,
            '0xCa506b64bD6bba01BA5f166B6d8DB99b8415ca50',
        );
        assert.equal(deriveKasuAddress(), EXPECTED_KASU_ADDRESS);
    });

    it('matches the intermediate values of the CreateX derivation', () => {
        const guarded = guardedSalt(KASU_TOKEN_DEPLOYER, KASU_SALT);
        assert.equal(
            guarded,
            '0xee3c66a5be4282c1dbe59801e875c426abc20b5c908d8f32fa7e499f6b796555',
        );
        assert.equal(
            create3Address(CREATEX_ADDRESS, guarded),
            EXPECTED_KASU_ADDRESS,
        );
    });

    it('rejects a salt bound to another account or to one chain', () => {
        assert.throws(() =>
            assertSaltLayout(
                KASU_SALT,
                '0x0000000000000000000000000000000000000001',
            ),
        );
        const chainBound = KASU_SALT.slice(0, 42) + '01' + KASU_SALT.slice(44);
        assert.throws(() => assertSaltLayout(chainBound, KASU_TOKEN_DEPLOYER));
    });

    it('another deployer gives another address', () => {
        const other = '0x0000000000000000000000000000000000000001';
        assert.notEqual(
            create3Address(CREATEX_ADDRESS, guardedSalt(other, KASU_SALT)),
            EXPECTED_KASU_ADDRESS,
        );
    });
});
