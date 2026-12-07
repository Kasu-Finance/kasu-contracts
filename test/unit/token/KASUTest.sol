// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "../../../src/token/KASU.sol";
import "../../../src/shared/CommonErrors.sol";
import "../../shared/SigUtilsERC20.sol";
import "../../shared/CreateXCreate3Mock.sol";

/// @dev Stand-in for a bridged KASU on another chain: different bytecode and constructor arguments.
contract BridgedKasuStandIn is ERC20 {
    address public immutable bridge;

    constructor(address bridge_) ERC20("Kasu", "KASU") {
        bridge = bridge_;
    }

    function test_mock() external pure {}
}

contract KASUTest is Test {
    uint256 internal constant SUPPLY = 1_000_000_000 ether;

    address internal recipient = address(0xBEEF);
    address internal alice = address(0xA11CE);
    address internal deployer = address(0xD3);

    /// @dev Pinned identity, as in scripts/_utils/kasuCreate3.ts. Mined; never change one without the others.
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;
    address internal constant KASU_DEPLOYER = 0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9;
    bytes32 internal constant KASU_SALT = 0x2e202f7a4d5f670d76921aa44b94940baa87d8f90003004be37eb60b00000000;
    address internal constant EXPECTED_KASU = 0xCa506b64bD6bba01BA5f166B6d8DB99b8415ca50;

    /// @dev Last 11 bytes of the pinned salt (mined entropy).
    bytes11 internal constant SALT_ENTROPY = 0x03004be37eb60b00000000;

    KASU internal kasu;

    function setUp() public {
        kasu = new KASU(recipient);
    }

    function test_metadata() public {
        assertEq(kasu.name(), "Kasu");
        assertEq(kasu.symbol(), "KASU");
        assertEq(kasu.decimals(), 18);
        assertEq(kasu.TOTAL_SUPPLY(), SUPPLY);
    }

    function test_fixedSupplyMintedToRecipient() public {
        assertEq(kasu.totalSupply(), SUPPLY);
        assertEq(kasu.balanceOf(recipient), SUPPLY);
        assertEq(kasu.balanceOf(address(this)), 0);
    }

    function test_constructor_zeroRecipient_reverts() public {
        vm.expectRevert(ConfigurationAddressZero.selector);
        new KASU(address(0));
    }

    function test_noMintOwnerPauseOrVotes() public {
        // none of these selectors exist on KASU; a call falls through to "no fallback" and reverts
        bytes[6] memory calls = [
            abi.encodeWithSignature("mint(address,uint256)", alice, 1),
            abi.encodeWithSignature("owner()"),
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("paused()"),
            abi.encodeWithSignature("delegate(address)", alice),
            abi.encodeWithSignature("initialize(address)", alice)
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(kasu).call(calls[i]);
            assertFalse(ok);
        }
        assertEq(kasu.totalSupply(), SUPPLY);
    }

    function test_transfer() public {
        vm.prank(recipient);
        kasu.transfer(alice, 10 ether);
        assertEq(kasu.balanceOf(alice), 10 ether);
        assertEq(kasu.balanceOf(recipient), SUPPLY - 10 ether);
    }

    function test_burn_reducesSupply() public {
        vm.prank(recipient);
        kasu.burn(100 ether);
        assertEq(kasu.totalSupply(), SUPPLY - 100 ether);
        assertEq(kasu.balanceOf(recipient), SUPPLY - 100 ether);
    }

    function test_burnFrom_needsAllowance() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, alice, 0, 1 ether));
        kasu.burnFrom(recipient, 1 ether);

        vm.prank(recipient);
        kasu.approve(alice, 1 ether);
        vm.prank(alice);
        kasu.burnFrom(recipient, 1 ether);
        assertEq(kasu.totalSupply(), SUPPLY - 1 ether);
        assertEq(kasu.allowance(recipient, alice), 0);
    }

    function test_permit() public {
        uint256 ownerKey = 0xA11CE;
        address owner = vm.addr(ownerKey);
        vm.prank(recipient);
        kasu.transfer(owner, 5 ether);

        SigUtilsERC20 sigUtils = new SigUtilsERC20(kasu.DOMAIN_SEPARATOR());
        SigUtilsERC20.Permit memory permit = SigUtilsERC20.Permit({
            owner: owner, spender: alice, value: 5 ether, nonce: kasu.nonces(owner), deadline: block.timestamp + 1
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, sigUtils.getTypedDataHash(permit));

        kasu.permit(owner, alice, 5 ether, block.timestamp + 1, v, r, s);
        assertEq(kasu.allowance(owner, alice), 5 ether);
        assertEq(kasu.nonces(owner), 1);

        // replay fails
        vm.expectRevert();
        kasu.permit(owner, alice, 5 ether, block.timestamp + 1, v, r, s);
    }

    /* ========== CREATE3 deployment (CreateX semantics) ========== */

    function _salt(address account, bytes1 flag) internal pure returns (bytes32) {
        return bytes32(abi.encodePacked(account, flag, SALT_ENTROPY));
    }

    /// @dev Same formula as scripts/deploy/deployKasuToken.ts.
    function _expectedAddress(address factory, address account) internal pure returns (address) {
        bytes32 guarded = keccak256(abi.encodePacked(bytes32(uint256(uint160(account))), _salt(account, 0x00)));
        address proxy = address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff),
                            factory,
                            guarded,
                            bytes32(0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f)
                        )
                    )
                )
            )
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", proxy, hex"01")))));
    }

    function test_create3_pinnedSaltLayout() public {
        assertEq(_salt(KASU_DEPLOYER, 0x00), KASU_SALT);
        assertEq(_expectedAddress(CREATEX, KASU_DEPLOYER), EXPECTED_KASU);
    }

    /// @dev Regression for the pinned pair: CreateX double at the real CreateX address, pinned deployer and salt.
    function test_create3_pinnedDeployment_landsAtExpectedAddress() public {
        vm.etch(CREATEX, address(new CreateXCreate3Mock()).code);
        CreateXCreate3Mock createX = CreateXCreate3Mock(CREATEX);
        assertEq(
            createX.computeCreate3Address(
                keccak256(abi.encodePacked(bytes32(uint256(uint160(KASU_DEPLOYER))), KASU_SALT))
            ),
            EXPECTED_KASU
        );

        bytes memory initCode = abi.encodePacked(type(KASU).creationCode, abi.encode(recipient));
        vm.prank(KASU_DEPLOYER);
        address deployed = createX.deployCreate3(KASU_SALT, initCode);

        assertEq(deployed, EXPECTED_KASU);
        assertEq(KASU(deployed).balanceOf(recipient), SUPPLY);
    }

    function test_create3_addressMatchesScriptFormula_andSupplyExact() public {
        CreateXCreate3Mock createX = new CreateXCreate3Mock();
        address expected = _expectedAddress(address(createX), deployer);

        vm.prank(deployer);
        address deployed = createX.deployCreate3(
            _salt(deployer, 0x00), abi.encodePacked(type(KASU).creationCode, abi.encode(recipient))
        );

        assertEq(deployed, expected);
        assertEq(KASU(deployed).totalSupply(), SUPPLY);
        assertEq(KASU(deployed).balanceOf(recipient), SUPPLY);
    }

    function test_create3_addressIndependentOfRecipientBytecodeAndChain() public {
        CreateXCreate3Mock createX = new CreateXCreate3Mock();
        bytes32 salt = _salt(deployer, 0x00);
        uint256 snapshot = vm.snapshot();

        vm.prank(deployer);
        address first = createX.deployCreate3(salt, abi.encodePacked(type(KASU).creationCode, abi.encode(recipient)));

        // other chain, other recipient
        vm.revertTo(snapshot);
        vm.chainId(50);
        vm.prank(deployer);
        address second = createX.deployCreate3(salt, abi.encodePacked(type(KASU).creationCode, abi.encode(alice)));
        assertEq(second, first);
        assertEq(KASU(second).balanceOf(alice), SUPPLY);

        // other chain, a different (bridged) implementation
        vm.revertTo(snapshot);
        vm.chainId(98866);
        vm.prank(deployer);
        address third = createX.deployCreate3(
            salt, abi.encodePacked(type(BridgedKasuStandIn).creationCode, abi.encode(address(0xB41D6E)))
        );
        assertEq(third, first);
    }

    function test_create3_otherAccountCannotTakeTheAddress() public {
        CreateXCreate3Mock createX = new CreateXCreate3Mock();
        address expected = _expectedAddress(address(createX), deployer);

        // someone else submits the deployer's salt: CreateX hashes it, so it lands elsewhere
        vm.prank(alice);
        address taken =
            createX.deployCreate3(_salt(deployer, 0x00), abi.encodePacked(type(KASU).creationCode, abi.encode(alice)));
        assertTrue(taken != expected);
        assertEq(expected.code.length, 0);
    }

    function test_create3_chainBoundFlagWouldChangeTheAddress() public {
        CreateXCreate3Mock createX = new CreateXCreate3Mock();
        bytes32 salt = _salt(deployer, 0x01);
        bytes memory initCode = abi.encodePacked(type(KASU).creationCode, abi.encode(recipient));
        uint256 snapshot = vm.snapshot();

        vm.prank(deployer);
        address onThisChain = createX.deployCreate3(salt, initCode);
        vm.revertTo(snapshot);
        vm.chainId(50);
        vm.prank(deployer);
        address onOtherChain = createX.deployCreate3(salt, initCode);
        assertTrue(onThisChain != onOtherChain, "0x01 binds the address to the chain id: not used");
    }
}
