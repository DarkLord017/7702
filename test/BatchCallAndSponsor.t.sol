// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BatchCallAndSponsor} from "../src/BatchCallAndSponsor.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

contract MockERC20 is ERC20 {
    constructor() ERC20("Mock Token", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockUSDC is ERC20 {
    constructor() ERC20("Mock USDC", "USDC") {
        // USDC has 6 decimals
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract BatchCallAndSponsorTest is Test {
    // Alice's address and private key (EOA with no initial contract code).
    address payable ALICE_ADDRESS = payable(0x70997970C51812dc3A010C7d01b50e0d17dc79C8);
    uint256 constant ALICE_PK = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;

    // Bob's address and private key (Bob will execute transactions on Alice's behalf).
    address constant BOB_ADDRESS = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    uint256 constant BOB_PK = 0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a;

    // The contract that Alice will delegate execution to.
    BatchCallAndSponsor public implementation;

    // Token contracts for testing
    MockERC20 public token;
    MockUSDC public usdc;

    event CallExecuted(address indexed sender, address indexed to, uint256 value, bytes data);
    event BatchExecuted(uint256 indexed nonce, BatchCallAndSponsor.Call[] calls);

    function setUp() public {
        // Deploy the delegation contract
        implementation = new BatchCallAndSponsor();

        // Deploy token contracts
        token = new MockERC20();
        usdc = new MockUSDC();

        // Fund accounts
        vm.deal(ALICE_ADDRESS, 10 ether);
        vm.deal(BOB_ADDRESS, 10 ether);
        
        // Mint tokens
        token.mint(ALICE_ADDRESS, 1000e18);
        token.mint(BOB_ADDRESS, 1000e18);
        usdc.mint(ALICE_ADDRESS, 1000e6); // 1000 USDC (6 decimals)
        usdc.mint(BOB_ADDRESS, 1000e6);
    }

    function testSponsoredExecutionETHWithDelegation() public {
        console2.log("Sponsored execution: Sending 1 ETH from Alice to recipient with delegation");

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        address recipient = makeAddr("recipient");
        calls[0] = BatchCallAndSponsor.Call({to: recipient, value: 1 ether, data: ""});

        // Create delegation with ETH spending limit
        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({
            token: address(0), // ETH
            maxSpend: 2 ether
        });

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        // Empty token transfers for this test
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](0);

        // Alice signs delegation
        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        vm.expectEmit(true, true, true, true);
        emit CallExecuted(BOB_ADDRESS, calls[0].to, calls[0].value, calls[0].data);

        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);
        vm.stopBroadcast();

        assertEq(recipient.balance, 1 ether);
        assertEq(BatchCallAndSponsor(ALICE_ADDRESS).getSpentAmount(ALICE_ADDRESS, address(0)), 1 ether);
    }

    function testSponsoredExecutionWithUSDC() public {
        console2.log("Sponsored execution: Transfer USDC with delegation");

        address recipient = makeAddr("recipient");

        // Approve the contract to spend USDC on behalf of Bob (the sponsor)
        vm.prank(BOB_ADDRESS);
        usdc.approve(ALICE_ADDRESS, 500e6);

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({
            to: address(usdc),
            value: 0,
            data: abi.encodeCall(ERC20.transfer, (recipient, 100e6))
        });

        // Create delegation with USDC spending limit
        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({
            token: address(usdc),
            maxSpend: 500e6
        });

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        // Transfer USDC to contract for spending
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](1);
        tokenTransfers[0] = BatchCallAndSponsor.TokenTransfer({
            token: address(usdc),
            amount: 100e6
        });

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);
        vm.stopBroadcast();

        assertEq(usdc.balanceOf(recipient), 100e6);
        assertEq(BatchCallAndSponsor(ALICE_ADDRESS).getSpentAmount(ALICE_ADDRESS, address(usdc)), 100e6);
    }

    function testMultiTokenDelegation() public {
        console2.log("Multi-token delegation: ETH + USDC + ERC20 in single transaction");

        address recipient = makeAddr("recipient");

        // Approve tokens for spending by Bob
        vm.startPrank(BOB_ADDRESS);
        usdc.approve(address(ALICE_ADDRESS), 200e6);
        token.approve(address(ALICE_ADDRESS), 50e18);
        vm.stopPrank();

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](3);
        // ETH transfer
        calls[0] = BatchCallAndSponsor.Call({to: recipient, value: 0.5 ether, data: ""});
        // USDC transfer
        calls[1] = BatchCallAndSponsor.Call({
            to: address(usdc),
            value: 0,
            data: abi.encodeCall(ERC20.transfer, (recipient, 100e6))
        });
        // ERC20 token transfer
        calls[2] = BatchCallAndSponsor.Call({
            to: address(token),
            value: 0,
            data: abi.encodeCall(ERC20.transfer, (recipient, 25e18))
        });

        // Create delegation with limits for all three tokens
        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](3);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(0), maxSpend: 1 ether});
        tokenLimits[1] = BatchCallAndSponsor.TokenSpend({token: address(usdc), maxSpend: 200e6});
        tokenLimits[2] = BatchCallAndSponsor.TokenSpend({token: address(token), maxSpend: 50e18});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        // Token transfers for USDC and ERC20
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](2);
        tokenTransfers[0] = BatchCallAndSponsor.TokenTransfer({token: address(usdc), amount: 100e6});
        tokenTransfers[1] = BatchCallAndSponsor.TokenTransfer({token: address(token), amount: 25e18});

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);
        vm.stopBroadcast();

        assertEq(recipient.balance, 0.5 ether);
        assertEq(usdc.balanceOf(recipient), 100e6);
        assertEq(token.balanceOf(recipient), 25e18);
    }

    function testExceedsETHLimit() public {
        console2.log("Test exceeding ETH delegation limit");

        address recipient = makeAddr("recipient");

        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(0), maxSpend: 1 ether});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({to: recipient, value: 2 ether, data: ""});

        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](0);

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        vm.expectRevert("Exceeds delegation maxSpend");
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        vm.stopBroadcast();
    }

    function testExceedsUSDCLimit() public {
        console2.log("Test exceeding USDC delegation limit");

        address recipient = makeAddr("recipient");

        vm.prank(BOB_ADDRESS);
        usdc.approve(address(implementation), 200e6);

        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(usdc), maxSpend: 100e6});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({
            to: address(usdc),
            value: 0,
            data: abi.encodeCall(ERC20.transfer, (recipient, 50e6))
        });

        // Try to transfer more than allowed
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](1);
        tokenTransfers[0] = BatchCallAndSponsor.TokenTransfer({token: address(usdc), amount: 150e6});

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        vm.expectRevert("Exceeds delegation maxSpend");
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        vm.stopBroadcast();
    }

    function testNoSpendingLimitDefined() public {
        console2.log("Test no spending limit defined for token");

        address recipient = makeAddr("recipient");

        // Only define ETH limit, no USDC limit
        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(0), maxSpend: 1 ether});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({
            to: address(usdc),
            value: 0,
            data: abi.encodeCall(ERC20.transfer, (recipient, 50e6))
        });

        // Try to transfer USDC without limit defined
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](1);
        tokenTransfers[0] = BatchCallAndSponsor.TokenTransfer({token: address(usdc), amount: 50e6});

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.prank(BOB_ADDRESS);
        usdc.approve(address(implementation), 50e6);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        vm.expectRevert("No spending limit defined for token");
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        vm.stopBroadcast();
    }

    function testExpiredDelegation() public {
        console2.log("Test expired delegation");

        address recipient = makeAddr("recipient");

        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(0), maxSpend: 2 ether});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp - 1 // Already expired
        });

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({to: recipient, value: 1 ether, data: ""});

        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](0);

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        vm.expectRevert("Delegation expired");
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        vm.stopBroadcast();
    }

    function testReplayAttackPrevention() public {
        console2.log("Test replay attack prevention");

        address recipient = makeAddr("recipient");

        BatchCallAndSponsor.TokenSpend[] memory tokenLimits = new BatchCallAndSponsor.TokenSpend[](1);
        tokenLimits[0] = BatchCallAndSponsor.TokenSpend({token: address(0), maxSpend: 3 ether});

        BatchCallAndSponsor.Delegation memory delegation = BatchCallAndSponsor.Delegation({
            tokenLimits: tokenLimits,
            expiry: block.timestamp + 1 hours
        });

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({to: recipient, value: 1 ether, data: ""});

        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers = new BatchCallAndSponsor.TokenTransfer[](0);

        Vm.SignedDelegation memory signedDelegation = vm.signDelegation(address(implementation), ALICE_PK);

        vm.startBroadcast(BOB_PK);
        vm.attachDelegation(signedDelegation);

        bytes memory signature = _buildSignature(calls, delegation, tokenTransfers, ALICE_PK);

        // First execution should succeed
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        // Second execution with same signature should fail (nonce has changed)
        vm.expectRevert("Invalid signature");
        BatchCallAndSponsor(ALICE_ADDRESS).execute(calls, signature, delegation, tokenTransfers);

        vm.stopBroadcast();
    }

    function testWithdrawToken() public {
        console2.log("Test token withdrawal");

        // Send some tokens to the contract
        vm.prank(ALICE_ADDRESS);
        token.transfer(address(implementation), 100e18);

        BatchCallAndSponsor.Call[] memory calls = new BatchCallAndSponsor.Call[](1);
        calls[0] = BatchCallAndSponsor.Call({
            to: address(implementation),
            value: 0,
            data: abi.encodeCall(BatchCallAndSponsor.withdrawToken, (address(token), 50e18, BOB_ADDRESS))
        });

        vm.prank(address(implementation));
        implementation.execute(calls);

        assertEq(token.balanceOf(BOB_ADDRESS), 1050e18); // 1000 + 50
        assertEq(token.balanceOf(address(implementation)), 50e18); // 100 - 50
    }

    // Helper function to build signatures for delegated execution
    function _buildSignature(
        BatchCallAndSponsor.Call[] memory calls,
        BatchCallAndSponsor.Delegation memory delegation,
        BatchCallAndSponsor.TokenTransfer[] memory tokenTransfers,
        uint256 privateKey
    ) internal view returns (bytes memory) {
        // Pack calls
        bytes memory encodedCalls = "";
        for (uint256 i = 0; i < calls.length; i++) {
            encodedCalls = abi.encodePacked(encodedCalls, calls[i].to, calls[i].value, calls[i].data);
        }

        // Pack token limits
        bytes memory encodedTokenLimits = "";
        for (uint256 i = 0; i < delegation.tokenLimits.length; i++) {
            encodedTokenLimits = abi.encodePacked(
                encodedTokenLimits,
                delegation.tokenLimits[i].token,
                delegation.tokenLimits[i].maxSpend
            );
        }

        // Pack token transfers
        bytes memory encodedTokenTransfers = "";
        for (uint256 i = 0; i < tokenTransfers.length; i++) {
            encodedTokenTransfers = abi.encodePacked(
                encodedTokenTransfers,
                tokenTransfers[i].token,
                tokenTransfers[i].amount
            );
        }

        // Build the digest
        bytes32 digest = keccak256(abi.encodePacked(
            BatchCallAndSponsor(ALICE_ADDRESS).nonce(),
            encodedCalls,
            encodedTokenLimits,
            delegation.expiry,
            encodedTokenTransfers
        ));

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }
}