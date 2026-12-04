// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/**
 * @title AevumGuardVault
 * @notice Policy-enforced agentic stablecoin (tUSD8) payment vault, human-in-the-loop
 *         approval queue, and delivery-gated escrow built for QDay Aevum Testnet (Chain 44005).
 * @dev Designed to protect human treasuries against prompt injection, runaway agent spend,
 *      and compromised session keys using strict on-chain guardrails and instant kill-switches.
 */
contract AevumGuardVault {
    // -------------------------------------------------------------------------
    // Custom Errors
    // -------------------------------------------------------------------------
    error NotOwner();
    error VaultPaused();
    error ReentrancyDetected();
    error ZeroAddress();
    error ZeroAmount();
    error TransferFailed();
    error InsufficientVaultBalance(uint256 available, uint256 required);
    error AgentNotActive(address agent);
    error SessionExpired(address agent, uint64 expiresAt, uint256 currentTime);
    error MerchantNotAllowlisted(address agent, address merchant);
    error ExceedsPerTxLimit(uint256 amount, uint256 maxPerTx);
    error ExceedsDailyLimit(uint256 requestedTotal, uint256 dailyLimit);
    error InvalidPolicyParams();
    error InvalidApprovalRequest(uint256 requestId);
    error ApprovalAlreadyResolved(uint256 requestId);
    error InvalidEscrow(uint256 escrowId);
    error EscrowAlreadySettled(uint256 escrowId);
    error EscrowNotExpired(uint256 escrowId, uint64 deadline);
    error UnauthorizedEscrowActor();

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------
    struct AgentPolicy {
        bool active;
        bool enforceAllowlist;
        uint64 expiresAt;
        uint64 windowStart;
        uint256 maxPerTx;
        uint256 dailyLimit;
        uint256 spentInWindow;
        uint256 humanApprovalThreshold; // Payments strictly above this queue for human approval (0 = disabled)
    }

    enum ApprovalStatus {
        Pending,
        Approved,
        Rejected
    }

    struct PendingApproval {
        uint256 id;
        address agent;
        address merchant;
        uint256 amount;
        bytes32 invoiceRef;
        string memo;
        uint64 createdAt;
        ApprovalStatus status;
    }

    struct PaymentReceipt {
        uint256 id;
        address agent;
        address merchant;
        uint256 amount;
        bytes32 invoiceRef;
        string memo;
        uint64 timestamp;
        bool requiredHumanApproval;
    }

    enum EscrowStatus {
        Active,
        Released,
        Refunded
    }

    struct TaskEscrow {
        uint256 id;
        address agent;
        address merchant;
        uint256 amount;
        bytes32 taskHash;
        uint64 deadline;
        EscrowStatus status;
    }

    // -------------------------------------------------------------------------
    // State Variables
    // -------------------------------------------------------------------------
    address public owner;
    IERC20 public immutable token; // tUSD8 on QDay Aevum Testnet (6 decimals)
    bool public paused;
    uint256 private _locked = 1;

    uint256 public reservedFunds; // tUSD8 locked in pending approvals + active escrows
    mapping(address => AgentPolicy) public agentPolicies;
    mapping(address => mapping(address => bool)) public merchantAllowlist;

    PendingApproval[] public approvalQueue;
    PaymentReceipt[] public receipts;
    TaskEscrow[] public escrows;

    // -------------------------------------------------------------------------
    // Events (Full On-Chain Audit Trail)
    // -------------------------------------------------------------------------
    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event PausedStateChanged(bool paused);
    event AgentConfigured(
        address indexed agent,
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint256 humanApprovalThreshold,
        uint64 expiresAt,
        bool enforceAllowlist
    );
    event AgentRevoked(address indexed agent);
    event MerchantAllowlistUpdated(address indexed agent, address indexed merchant, bool allowed);
    event AgentPaymentExecuted(
        uint256 indexed receiptId,
        address indexed agent,
        address indexed merchant,
        uint256 amount,
        bytes32 invoiceRef,
        string memo,
        bool requiredHumanApproval
    );
    event ApprovalRequested(
        uint256 indexed requestId,
        address indexed agent,
        address indexed merchant,
        uint256 amount,
        bytes32 invoiceRef,
        string memo
    );
    event ApprovalResolved(uint256 indexed requestId, ApprovalStatus status);
    event EscrowCreated(
        uint256 indexed escrowId,
        address indexed agent,
        address indexed merchant,
        uint256 amount,
        uint64 deadline,
        bytes32 taskHash
    );
    event EscrowReleased(uint256 indexed escrowId, address indexed merchant, uint256 amount);
    event EscrowRefunded(uint256 indexed escrowId, uint256 amount);

    // -------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------
    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert VaultPaused();
        _;
    }

    modifier nonReentrant() {
        if (_locked != 1) revert ReentrancyDetected();
        _locked = 2;
        _;
        _locked = 1;
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------
    constructor(address tokenAddress) {
        if (tokenAddress == address(0)) revert ZeroAddress();
        owner = msg.sender;
        token = IERC20(tokenAddress);
    }

    // -------------------------------------------------------------------------
    // Treasury Management (Owner)
    // -------------------------------------------------------------------------
    function deposit(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(msg.sender, amount);
    }

    function withdraw(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 avail = availableBalance();
        if (amount > avail) revert InsufficientVaultBalance(avail, amount);
        _safeTransfer(to, amount);
        emit Withdrawn(to, amount);
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit PausedStateChanged(_paused);
    }

    // -------------------------------------------------------------------------
    // Agent Session Policy Management (Owner)
    // -------------------------------------------------------------------------
    function configureAgent(
        address agent,
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint256 humanApprovalThreshold,
        uint64 expiresAt,
        bool enforceAllowlist
    ) external onlyOwner {
        if (agent == address(0)) revert ZeroAddress();
        if (maxPerTx == 0 || dailyLimit == 0 || maxPerTx > dailyLimit) revert InvalidPolicyParams();
        if (expiresAt <= block.timestamp) revert InvalidPolicyParams();

        AgentPolicy storage p = agentPolicies[agent];
        p.active = true;
        p.enforceAllowlist = enforceAllowlist;
        p.expiresAt = expiresAt;
        p.maxPerTx = maxPerTx;
        p.dailyLimit = dailyLimit;
        p.humanApprovalThreshold = humanApprovalThreshold;
        if (p.windowStart == 0) {
            p.windowStart = uint64(block.timestamp);
        }

        emit AgentConfigured(agent, maxPerTx, dailyLimit, humanApprovalThreshold, expiresAt, enforceAllowlist);
    }

    function setMerchantAllowed(address agent, address merchant, bool allowed) external onlyOwner {
        if (agent == address(0) || merchant == address(0)) revert ZeroAddress();
        merchantAllowlist[agent][merchant] = allowed;
        emit MerchantAllowlistUpdated(agent, merchant, allowed);
    }

    /// @notice Instant kill-switch to revoke a compromised or misbehaving agent session key
    function revokeAgent(address agent) external onlyOwner {
        agentPolicies[agent].active = false;
        emit AgentRevoked(agent);
    }

    // -------------------------------------------------------------------------
    // Agentic Payment Execution (x402 / API / Service Invoices)
    // -------------------------------------------------------------------------
    function agentPay(
        address merchant,
        uint256 amount,
        bytes32 invoiceRef,
        string calldata memo
    ) external whenNotPaused nonReentrant returns (bool executedImmediately, uint256 id) {
        if (merchant == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        AgentPolicy storage p = _validateAndConsumeQuota(msg.sender, merchant, amount);

        uint256 avail = availableBalance();
        if (amount > avail) revert InsufficientVaultBalance(avail, amount);

        // Route high-value payments into human-in-the-loop approval queue
        if (p.humanApprovalThreshold > 0 && amount > p.humanApprovalThreshold) {
            reservedFunds += amount;
            uint256 reqId = approvalQueue.length;
            approvalQueue.push(
                PendingApproval({
                    id: reqId,
                    agent: msg.sender,
                    merchant: merchant,
                    amount: amount,
                    invoiceRef: invoiceRef,
                    memo: memo,
                    createdAt: uint64(block.timestamp),
                    status: ApprovalStatus.Pending
                })
            );
            emit ApprovalRequested(reqId, msg.sender, merchant, amount, invoiceRef, memo);
            return (false, reqId);
        }

        uint256 receiptId = _settlePayment(msg.sender, merchant, amount, invoiceRef, memo, false);
        return (true, receiptId);
    }

    function approvePayment(uint256 requestId) external onlyOwner whenNotPaused nonReentrant returns (uint256 receiptId) {
        if (requestId >= approvalQueue.length) revert InvalidApprovalRequest(requestId);
        PendingApproval storage req = approvalQueue[requestId];
        if (req.status != ApprovalStatus.Pending) revert ApprovalAlreadyResolved(requestId);

        req.status = ApprovalStatus.Approved;
        reservedFunds -= req.amount;
        emit ApprovalResolved(requestId, ApprovalStatus.Approved);

        receiptId = _settlePayment(req.agent, req.merchant, req.amount, req.invoiceRef, req.memo, true);
    }

    function rejectPayment(uint256 requestId) external onlyOwner nonReentrant {
        if (requestId >= approvalQueue.length) revert InvalidApprovalRequest(requestId);
        PendingApproval storage req = approvalQueue[requestId];
        if (req.status != ApprovalStatus.Pending) revert ApprovalAlreadyResolved(requestId);

        req.status = ApprovalStatus.Rejected;
        reservedFunds -= req.amount;
        emit ApprovalResolved(requestId, ApprovalStatus.Rejected);
    }

    // -------------------------------------------------------------------------
    // Delivery-Gated Agent Escrow (Agent-to-Agent / Bounties / Invoices)
    // -------------------------------------------------------------------------
    function createEscrow(
        address merchant,
        uint256 amount,
        uint64 deadline,
        bytes32 taskHash
    ) external whenNotPaused nonReentrant returns (uint256 escrowId) {
        if (merchant == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (deadline <= block.timestamp) revert InvalidPolicyParams();

        _validateAndConsumeQuota(msg.sender, merchant, amount);
        uint256 avail = availableBalance();
        if (amount > avail) revert InsufficientVaultBalance(avail, amount);

        reservedFunds += amount;
        escrowId = escrows.length;
        escrows.push(
            TaskEscrow({
                id: escrowId,
                agent: msg.sender,
                merchant: merchant,
                amount: amount,
                taskHash: taskHash,
                deadline: deadline,
                status: EscrowStatus.Active
            })
        );

        emit EscrowCreated(escrowId, msg.sender, merchant, amount, deadline, taskHash);
    }

    function releaseEscrow(uint256 escrowId) external whenNotPaused nonReentrant {
        if (escrowId >= escrows.length) revert InvalidEscrow(escrowId);
        TaskEscrow storage e = escrows[escrowId];
        if (e.status != EscrowStatus.Active) revert EscrowAlreadySettled(escrowId);
        if (msg.sender != owner && msg.sender != e.agent) revert UnauthorizedEscrowActor();

        e.status = EscrowStatus.Released;
        reservedFunds -= e.amount;
        _safeTransfer(e.merchant, e.amount);

        emit EscrowReleased(escrowId, e.merchant, e.amount);
    }

    function refundExpiredEscrow(uint256 escrowId) external nonReentrant {
        if (escrowId >= escrows.length) revert InvalidEscrow(escrowId);
        TaskEscrow storage e = escrows[escrowId];
        if (e.status != EscrowStatus.Active) revert EscrowAlreadySettled(escrowId);
        if (msg.sender != owner && block.timestamp < e.deadline) {
            revert EscrowNotExpired(escrowId, e.deadline);
        }

        e.status = EscrowStatus.Refunded;
        reservedFunds -= e.amount;
        emit EscrowRefunded(escrowId, e.amount);
    }

    // -------------------------------------------------------------------------
    // Read-Only Views
    // -------------------------------------------------------------------------
    function vaultBalance() public view returns (uint256) {
        return token.balanceOf(address(this));
    }

    function availableBalance() public view returns (uint256) {
        uint256 bal = token.balanceOf(address(this));
        return bal > reservedFunds ? bal - reservedFunds : 0;
    }

    function getRemainingDailyQuota(address agent) external view returns (uint256) {
        AgentPolicy storage p = agentPolicies[agent];
        if (!p.active || block.timestamp >= p.expiresAt) return 0;
        if (block.timestamp >= uint256(p.windowStart) + 1 days) {
            return p.dailyLimit;
        }
        return p.dailyLimit > p.spentInWindow ? p.dailyLimit - p.spentInWindow : 0;
    }

    function getReceiptCount() external view returns (uint256) {
        return receipts.length;
    }

    function getApprovalQueueCount() external view returns (uint256) {
        return approvalQueue.length;
    }

    function getEscrowCount() external view returns (uint256) {
        return escrows.length;
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------
    function _validateAndConsumeQuota(
        address agent,
        address merchant,
        uint256 amount
    ) internal returns (AgentPolicy storage p) {
        p = agentPolicies[agent];
        if (!p.active) revert AgentNotActive(agent);
        if (block.timestamp >= p.expiresAt) revert SessionExpired(agent, p.expiresAt, block.timestamp);
        if (p.enforceAllowlist && !merchantAllowlist[agent][merchant]) {
            revert MerchantNotAllowlisted(agent, merchant);
        }
        if (amount > p.maxPerTx) revert ExceedsPerTxLimit(amount, p.maxPerTx);

        if (block.timestamp >= uint256(p.windowStart) + 1 days) {
            p.windowStart = uint64(block.timestamp);
            p.spentInWindow = 0;
        }
        if (p.spentInWindow + amount > p.dailyLimit) {
            revert ExceedsDailyLimit(p.spentInWindow + amount, p.dailyLimit);
        }
        p.spentInWindow += amount;
    }

    function _settlePayment(
        address agent,
        address merchant,
        uint256 amount,
        bytes32 invoiceRef,
        string memory memo,
        bool requiredHumanApproval
    ) internal returns (uint256 receiptId) {
        receiptId = receipts.length;
        receipts.push(
            PaymentReceipt({
                id: receiptId,
                agent: agent,
                merchant: merchant,
                amount: amount,
                invoiceRef: invoiceRef,
                memo: memo,
                timestamp: uint64(block.timestamp),
                requiredHumanApproval: requiredHumanApproval
            })
        );
        _safeTransfer(merchant, amount);
        emit AgentPaymentExecuted(receiptId, agent, merchant, amount, invoiceRef, memo, requiredHumanApproval);
    }

    function _safeTransfer(address to, uint256 amount) internal {
        (bool ok, bytes memory data) = address(token).call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
