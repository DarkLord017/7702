// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title BatchCallAndSponsor
 * @notice Batch execution with signature-based delegation and spending limits for ETH and ERC-20 tokens.
 */
contract BatchCallAndSponsor {
    using ECDSA for bytes32;
    using SafeERC20 for IERC20;

    /// @notice A nonce used for replay protection.
    uint256 public nonce;

    /// @notice Cumulative spent amounts per signer and token (signer => token => amount).
    /// @dev address(0) represents ETH, other addresses represent ERC-20 tokens.
    mapping(address => mapping(address => uint256)) public spentAmount;

    /// @notice Represents a single call within a batch.
    struct Call {
        address to;
        uint256 value;
        bytes data;
    }

    /// @notice Token spending within a delegation.
    struct TokenSpend {
        address token;    // address(0) for ETH, token contract address for ERC-20
        uint256 maxSpend; // maximum amount that can be spent of this token
    }

    /// @notice Delegation data that is embedded in the signed message.
    struct Delegation {
       TokenSpend[] tokenLimits; // array of token spending limits
       uint256 expiry;           // unix timestamp after which the delegation is invalid
    }

    /// @notice Emitted for every individual call executed.
    event CallExecuted(address indexed sender, address indexed to, uint256 value, bytes data);
    /// @notice Emitted when a full batch is executed.
    event BatchExecuted(uint256 indexed nonce, Call[] calls);

    /**
     * @notice Executes a batch of calls using an off–chain signature and a delegation.
     * @param calls The calls to execute.
     * @param signature The ECDSA signature over the message hash.
     * @param delegation The delegation parameters that were signed.
     * @param tokenTransfers Array of token transfers to perform before executing calls.
     *
     * The signature must be produced off-chain by signing the hash of:
     * (nonce, encodedCalls, encodedTokenLimits, delegation.expiry, encodedTokenTransfers)
     */
    function execute(
        Call[] calldata calls, 
        bytes calldata signature, 
        Delegation calldata delegation,
        TokenTransfer[] calldata tokenTransfers
    ) external payable {
        // Pack the calls the same way off-chain must pack them:
        bytes memory encodedCalls;
        uint256 totalEthValue = 0;
        for (uint256 i = 0; i < calls.length; i++) {
            totalEthValue += calls[i].value;
            encodedCalls = abi.encodePacked(encodedCalls, calls[i].to, calls[i].value, calls[i].data);
        }

        // Pack token limits
        bytes memory encodedTokenLimits;
        for (uint256 i = 0; i < delegation.tokenLimits.length; i++) {
            encodedTokenLimits = abi.encodePacked(
                encodedTokenLimits, 
                delegation.tokenLimits[i].token, 
                delegation.tokenLimits[i].maxSpend
            );
        }

        // Pack token transfers
        bytes memory encodedTokenTransfers;
        for (uint256 i = 0; i < tokenTransfers.length; i++) {
            encodedTokenTransfers = abi.encodePacked(
                encodedTokenTransfers,
                tokenTransfers[i].token,
                tokenTransfers[i].amount
            );
        }

        // Build digest that must match what the signer signed
        bytes32 digest = keccak256(abi.encodePacked(
            nonce, 
            encodedCalls, 
            encodedTokenLimits, 
            delegation.expiry,
            encodedTokenTransfers
        ));
        bytes32 ethSignedMessageHash = MessageHashUtils.toEthSignedMessageHash(digest);

        // Recover the signer from the signature
        address recovered = ECDSA.recover(ethSignedMessageHash, signature);
        require(recovered == address(this), "Invalid signature");

        // Check delegation expiry
        require(block.timestamp <= delegation.expiry, "Delegation expired");

        // Check ETH spending limit (address(0) represents ETH)
        _checkAndUpdateSpendingLimit(recovered, address(0), totalEthValue, delegation.tokenLimits);

        // Check token spending limits and perform transfers
        for (uint256 i = 0; i < tokenTransfers.length; i++) {
            require(tokenTransfers[i].token != address(0), "Use ETH value for native transfers");
            _checkAndUpdateSpendingLimit(recovered, tokenTransfers[i].token, tokenTransfers[i].amount, delegation.tokenLimits);
            
            // Transfer tokens to this contract for spending
            IERC20(tokenTransfers[i].token).safeTransferFrom(msg.sender, address(this), tokenTransfers[i].amount);
        }

        _executeBatch(calls);
    }

    /// @notice Token transfer specification
    struct TokenTransfer {
        address token;  // ERC-20 token contract address
        uint256 amount; // amount to transfer
    }

    /**
     * @notice Executes a batch of calls directly (when the account itself calls).
     */
    function execute(Call[] calldata calls) external payable {
        require(msg.sender == address(this), "Invalid authority");
        _executeBatch(calls);
    }

    /**
     * @notice Executes a batch with token transfers (direct call version).
     */
    function executeWithTokens(Call[] calldata calls, TokenTransfer[] calldata tokenTransfers) external payable {
        require(msg.sender == address(this), "Invalid authority");
        
        // Transfer tokens to contract
        for (uint256 i = 0; i < tokenTransfers.length; i++) {
            IERC20(tokenTransfers[i].token).safeTransferFrom(msg.sender, address(this), tokenTransfers[i].amount);
        }
        
        _executeBatch(calls);
    }

    /**
     * @dev Checks spending limits and updates spent amounts.
     */
    function _checkAndUpdateSpendingLimit(
        address signer,
        address token,
        uint256 amount,
        TokenSpend[] calldata tokenLimits
    ) internal {
        if (amount == 0) return;

        // Find the limit for this token
        uint256 maxSpend = 0;
        bool foundLimit = false;
        
        for (uint256 i = 0; i < tokenLimits.length; i++) {
            if (tokenLimits[i].token == token) {
                maxSpend = tokenLimits[i].maxSpend;
                foundLimit = true;
                break;
            }
        }

        require(foundLimit, "No spending limit defined for token");
        require(spentAmount[signer][token] + amount <= maxSpend, "Exceeds delegation maxSpend");

        // Update spent amount
        spentAmount[signer][token] += amount;
    }

    /**
     * @dev Internal function that handles batch execution and nonce incrementation.
     */
    function _executeBatch(Call[] calldata calls) internal {
        uint256 currentNonce = nonce;
        nonce++; // Increment nonce to protect against replay attacks

        for (uint256 i = 0; i < calls.length; i++) {
            _executeCall(calls[i]);
        }

        emit BatchExecuted(currentNonce, calls);
    }

    /**
     * @dev Internal function to execute a single call.
     */
    function _executeCall(Call calldata callItem) internal {
        (bool success,) = callItem.to.call{value: callItem.value}(callItem.data);
        require(success, "Call reverted");
        emit CallExecuted(msg.sender, callItem.to, callItem.value, callItem.data);
    }

    /**
     * @notice Emergency function to withdraw tokens (only callable by the contract itself)
     */
    function withdrawToken(address token, uint256 amount, address to) external {
        require(msg.sender == address(this), "Invalid authority");
        if (token == address(0)) {
            payable(to).transfer(amount);
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    /**
     * @notice Get spent amount for a specific signer and token
     */
    function getSpentAmount(address signer, address token) external view returns (uint256) {
        return spentAmount[signer][token];
    }

    // Allow the contract to receive ETH
    fallback() external payable {}
    receive() external payable {}
}