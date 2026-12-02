// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModuleCaps} from "../interfaces/IHookModule.sol";
import {AvaxHookV2} from "../AvaxHookV2.sol";
import {IAvaxHookV2View, IQuotePrices} from "./HookModuleBase.sol";
import {LedgerModuleBase} from "./LedgerModuleBase.sol";

/// @title HolderStreamModule ("Fees to holders")
/// @notice The launch's whole trade fee goes to its holders, weighted by how much each holds AND for how long.
///         The site launches with it in place of the creator fee (creatorFeeBps = 0): `bps` of every trade's
///         quote amount (from what buyers pay, from what sellers receive; curve and pool, every route).
///   - Streaming: a confirmed fee is not handed out at once. It joins a stream that pays out evenly over the
///     next DURATION (24 hours); a new fee merges the stream's unpaid rest with itself and restarts the 24
///     hours. Every second of the stream is split among the holders of that second, pro-rata to their
///     balance. So what a holder earns is (balance x time held) inside the stream: buying right before a big
///     trade and selling right after earns a few seconds' worth, and a balance borrowed for a moment (a
///     PoolManager `take`, an LP removal, a flash loan elsewhere) earns nothing at all.
///   - Accounting: Synthetix-style reward per share (MAG-scaled) with per-holder corrections. Every share
///     change first brings the index up to now at the shares from before the change. Each new fee restarts
///     the 24 hours with the stream's unpaid rest, so frequent trades stretch older fees out (never lose them). While holders own
///     less than one whole token the streamed amount waits in `carry` and is streamed again once they do.
///   - Credits: the share is credited to this module in the hook like a pot and enters the stream once the
///     hook's books confirm it (LedgerModuleBase).
///   - Balances: every transfer re-reads both sides' real balances (onTransfer), so a missed call (sells are
///     isolated) heals on the next move, payout or claim. The PoolManager, the launchpad, the hook, 0x…dEaD,
///     the token and this module never hold shares: the fee goes to people, not to the pool or the curve.
///   - Payout (same as HolderDividendsModule): anyone (the AvaxHook keeper) calls `distribute(token,
///     holders)`, paying up to MAX_BATCH holders to their wallets in one transaction; the caller's gas comes
///     out of the amounts (PAY_GAS per paid holder + a share of BATCH_GAS, at min(gas price, 2x base fee),
///     converted through the QuoteRegistry). Holders owed less than MIN_PAYOUT_FEES fees wait. A failed send
///     is skipped and stays owed. Holders can always `claim` their own, with no fee.
///   - Unreachable payouts: once a `distribute` send to a holder failed and RECYCLE_AFTER (90 days) passed
///     without a later payout or claim, anyone can `recycle` what they are owed back into the stream.
///   - No owner, no admin, nothing upgradeable; `bps` is fixed forever at launch. Not identity-neutral
///     (transfer rule): no one-transaction zap.
///   - Kill switch: if the registry disables the module the hook stops calling it; what was already
///     credited stays payable through `distribute` and `claim` (so `rescue` has nothing to move). The stream
///     keeps running on the last known balances.
contract HolderStreamModule is LedgerModuleBase, ReentrancyGuardTransient {
    struct Config {
        uint16 bps; // of each trade's quote amount: 0.5% .. 10%
    }

    struct Pool {
        address token;
        uint16 bps;
        bool live;
        address quote;
        uint128 unverified; // credits announced to the hook, not yet checked against its books
        uint64 lastUpdate; // the index is current up to here
        uint64 periodEnd; // the stream pays out until here
        uint256 rate; // MAG-scaled quote per second
        uint256 totalShares;
        uint256 perShare; // MAG-scaled cumulative quote per share
        uint256 carry; // streamed while nobody held a whole token; streamed again later
        uint256 received; // confirmed fees that entered the stream
        uint256 streamed; // handed to holders by the index so far
        uint256 paid; // paid out (pushed, claimed)
    }

    struct Stats {
        address quote;
        uint16 bps;
        uint256 totalShares;
        uint256 received;
        uint256 streamed;
        uint256 paid;
        uint256 streaming; // still to stream (the current stream's rest + carry)
        uint256 unverified;
        uint256 ratePerSecond; // quote per second the stream pays right now
        uint64 periodEnd;
    }

    uint16 public constant MIN_BPS = 50;
    uint16 public constant MAX_BPS = 1_000;
    /// @notice How long a fee takes to stream out to holders (restarted by each new fee).
    uint256 public constant DURATION = 24 hours;
    uint256 public constant MAX_BATCH = 1_000;
    /// @notice Gas charged per paid holder (the send, the bookkeeping and the event, with headroom).
    uint256 public constant PAY_GAS = 45_000;
    /// @notice A batch's own gas (the transaction, withdrawing from the hook), shared by the holders it pays.
    uint256 public constant BATCH_GAS = 180_000;
    /// @notice A holder is paid once owed at least this many keeper fees (the fee stays <= 10%).
    uint256 public constant MIN_PAYOUT_FEES = 10;
    /// @notice The batch gas is shared as if at least this many holders were paid, so a one-holder call can't
    ///         charge each holder the whole batch overhead.
    uint256 public constant MIN_FEE_SHARERS = 10;
    /// @notice Gas a holder's wallet gets for receiving AVAX (enough for a Safe; a refusing wallet just waits).
    uint256 public constant SEND_GAS = 30_000;
    /// @dev Gas a capped send must really have (63/64 rule + the value transfer), so a caller can't starve a
    ///      holder's wallet to fake a failed payout (which starts the recycle clock).
    uint256 internal constant SEND_MIN_GAS = (SEND_GAS * 64) / 63 + 15_000;
    uint256 public constant RECYCLE_AFTER = 90 days;
    uint256 internal constant MAG = 2 ** 128;
    /// @dev The index only moves while holders own at least one whole token, so it can't jump by a dust
    ///      denominator (and overflow later, which would block transfers).
    uint256 internal constant MIN_SHARES = 1 ether;

    address internal immutable launchpad;

    mapping(PoolId => Pool) internal _pools;
    mapping(address => PoolId) public poolOf;
    mapping(PoolId => mapping(address => uint256)) internal _shares;
    mapping(PoolId => mapping(address => int256)) internal _corrections;
    mapping(PoolId => mapping(address => uint256)) internal _withdrawn;
    /// @notice When a `distribute` send to the holder first failed since their last successful payout or
    ///         claim (0: none). Recycling counts RECYCLE_AFTER from here.
    mapping(PoolId => mapping(address => uint256)) public failedAt;
    /// @notice Quote this module holds itself (withdrawn from the hook, not yet paid), per quote asset.
    mapping(address => uint256) public cash;

    // Same event names and shapes as HolderDividendsModule, so the keeper and the indexers read both.
    event DividendPaid(address indexed token, address indexed holder, uint256 amount);
    event DividendClaimed(address indexed token, address indexed holder, uint256 amount);
    event PayFailed(address indexed token, address indexed holder, uint256 amount);
    event Distributed(address indexed token, address indexed keeper, uint256 recipients, uint256 paid, uint256 keeperFee);
    event Recycled(address indexed token, address indexed holder, uint256 amount);
    /// @notice A launch picked this module (lets the keeper find its tokens without decoding every pool).
    event Registered(address indexed token, PoolId id, address quote, uint16 bps);
    /// @notice A confirmed amount (a fee, carry or a recycle) joined the stream.
    event Streaming(address indexed token, uint256 added, uint256 ratePerSecond, uint64 periodEnd);

    error UnknownToken();
    error BatchTooLarge();
    error NothingOwed();
    error SendFailed();
    error NeedMoreGas();

    constructor(address _hook) LedgerModuleBase(_hook) {
        launchpad = IAvaxHookV2View(_hook).launchpad();
    }

    receive() external payable {}

    function capabilities() external pure override returns (uint16) {
        return ModuleCaps.BEFORE_SWAP | ModuleCaps.AFTER_SWAP | ModuleCaps.ON_TRANSFER;
    }

    function validateConfig(bytes calldata config) public pure override {
        Config memory c = abi.decode(config, (Config));
        if (c.bps < MIN_BPS || c.bps > MAX_BPS) revert BadConfig();
    }

    function onRegister(PoolId id, address token, address quote, address, bytes calldata config) external override onlyHook {
        Pool storage p = _pools[id];
        if (p.live) revert AlreadyRegistered();
        p.token = token;
        p.bps = abi.decode(config, (Config)).bps;
        p.quote = quote;
        p.live = true;
        p.lastUpdate = uint64(block.timestamp);
        poolOf[token] = id;
        _seed(quote);
        emit Registered(token, id, quote, p.bps);
    }

    // ---------------------------------------------------------------- accrual

    function onBeforeSwap(SwapContext calldata ctx) external override onlyHook returns (uint24, Credit[] memory) {
        if (!ctx.isBuy) return (0, new Credit[](0));
        return (0, _accrue(ctx.poolId, ctx.amountIn));
    }

    function onAfterSwap(SwapContext calldata ctx) external override onlyHook returns (Credit[] memory) {
        if (ctx.isBuy) return new Credit[](0);
        return _accrue(ctx.poolId, ctx.amountOut);
    }

    function _accrue(PoolId id, uint256 amount) internal returns (Credit[] memory) {
        _reconcile();
        Pool storage p = _pools[id];
        uint256 share = (amount * p.bps) / BPS;
        if (share == 0) return new Credit[](0);
        p.unverified += uint128(share);
        _expect(id, p.quote, share);
        return _one(address(this), share);
    }

    // ---------------------------------------------------------------- stream

    /// @dev The index and the stream's position as of now (pure math, shared by `_update` and the views).
    function _current(Pool storage p) internal view returns (uint256 perShare, uint256 streamed, uint256 carry) {
        perShare = p.perShare;
        streamed = p.streamed;
        carry = p.carry;
        uint256 end = Math.min(block.timestamp, p.periodEnd);
        if (end <= p.lastUpdate) return (perShare, streamed, carry);
        uint256 flow = p.rate * (end - p.lastUpdate); // MAG-scaled quote
        if (p.totalShares < MIN_SHARES) {
            carry += flow / MAG;
        } else {
            perShare += flow / p.totalShares;
            streamed += flow / MAG;
        }
    }

    /// @dev Brings the index up to now at the current shares. Call before any share change or payout.
    function _update(Pool storage p) internal {
        if (p.lastUpdate == block.timestamp) return; // already current (a second sync in the same transfer)
        (p.perShare, p.streamed, p.carry) = _current(p);
        p.lastUpdate = uint64(block.timestamp);
    }

    /// @dev Adds `amount` (plus any carry, once there are holders) to the stream and restarts its 24 hours.
    function _stream(Pool storage p, uint256 amount) internal {
        _update(p);
        if (p.totalShares >= MIN_SHARES && p.carry > 0) {
            amount += p.carry;
            p.carry = 0;
        }
        if (amount == 0) return;
        uint256 rest = block.timestamp < p.periodEnd ? p.rate * (p.periodEnd - block.timestamp) : 0;
        p.rate = (amount * MAG + rest) / DURATION;
        p.periodEnd = uint64(block.timestamp + DURATION);
        emit Streaming(p.token, amount, p.rate / MAG, p.periodEnd);
    }

    // ---------------------------------------------------------------- balances

    function onTransfer(PoolId id, address, address, address from, address to, uint256) external override onlyHook {
        // No `_reconcile` here (unlike HolderDividendsModule): a credit streams from when it is verified on, so
        // folding it before a share change protects nothing, and it would push a transfer to a fresh address
        // past the hook's MODULE_GAS. Trades, payouts, claims and `reconcile()` verify credits.
        _sync(id, from);
        if (to != from) _sync(id, to);
    }

    /// @dev Sets `who`'s shares to its real balance (0 for the pool, the curve and other plumbing).
    function _sync(PoolId id, address who) internal {
        Pool storage p = _pools[id];
        uint256 next = _excluded(p.token, who) ? 0 : IERC20(p.token).balanceOf(who);
        uint256 prev = _shares[id][who];
        if (next == prev) return;
        _update(p);
        uint256 ps = p.perShare;
        bool wasEmpty = p.totalShares < MIN_SHARES;
        if (next > prev) {
            uint256 d = next - prev;
            _corrections[id][who] -= int256(ps * d);
            p.totalShares += d;
        } else {
            uint256 d = prev - next;
            _corrections[id][who] += int256(ps * d);
            p.totalShares -= d;
        }
        _shares[id][who] = next;
        // The first whole token held: what streamed to nobody so far starts streaming to holders.
        if (wasEmpty && p.carry > 0 && p.totalShares >= MIN_SHARES) _stream(p, 0);
    }

    function _excluded(address token, address who) internal view returns (bool) {
        return who == address(poolManager) || who == hook || who == ModuleCaps.BURN || who == address(this) || who == token
            || who == address(0) || who == launchpad;
    }

    // ---------------------------------------------------------------- payouts

    /// @notice Pays up to MAX_BATCH holders what they earned so far to their wallets in one transaction.
    ///         Anyone; the caller gets a flat per-holder gas fee out of the amounts (see PAY_GAS). Holders owed
    ///         less than the minimum payout, and sends that fail, are skipped and stay owed.
    function distribute(address token, address[] calldata holders) external nonReentrant returns (uint256 paid, uint256 count) {
        if (holders.length > MAX_BATCH) revert BatchTooLarge();
        PoolId id = _poolIdOf(token);
        Pool storage p = _pools[id];
        _settle(p.quote);
        _update(p);
        uint256 gasPrice = Math.min(tx.gasprice, 2 * block.basefee);
        uint256 perPay = _gasInQuote(p.quote, PAY_GAS * gasPrice);
        // The batch's own gas is shared by the holders it will pay (counted at the per-holder minimum).
        uint256 eligible;
        for (uint256 i; i < holders.length; ++i) {
            _sync(id, holders[i]);
            uint256 o = _owed(id, holders[i], p.perShare);
            if (o > 0 && o >= perPay * MIN_PAYOUT_FEES) ++eligible;
        }
        if (eligible == 0) {
            emit Distributed(token, msg.sender, 0, 0, 0);
            return (0, 0);
        }
        uint256 fee = perPay + _gasInQuote(p.quote, BATCH_GAS * gasPrice) / Math.max(eligible, MIN_FEE_SHARERS);
        uint256 minPayout = fee == 0 ? 1 : fee * MIN_PAYOUT_FEES;
        uint256 ps = p.perShare;
        uint256 fees;
        for (uint256 i; i < holders.length; ++i) {
            address h = holders[i];
            uint256 owed = _owed(id, h, ps); // fresh: a holder listed twice is paid once
            if (owed == 0 || owed < minPayout) continue;
            _withdrawn[id][h] += owed;
            if (gasleft() < SEND_MIN_GAS) revert NeedMoreGas();
            if (!_send(p.quote, h, owed - fee, true)) {
                _withdrawn[id][h] -= owed;
                if (failedAt[id][h] == 0) failedAt[id][h] = block.timestamp;
                emit PayFailed(token, h, owed);
                continue;
            }
            if (failedAt[id][h] != 0) failedAt[id][h] = 0;
            paid += owed - fee;
            fees += fee;
            ++count;
            emit DividendPaid(token, h, owed - fee);
        }
        p.paid += paid + fees;
        cash[p.quote] -= paid + fees;
        if (fees > 0 && !_send(p.quote, msg.sender, fees, false)) revert SendFailed();
        emit Distributed(token, msg.sender, count, paid, fees);
    }

    /// @notice Pays the caller what they earned so far, in full.
    function claim(address token) external nonReentrant returns (uint256 owed) {
        PoolId id = _poolIdOf(token);
        Pool storage p = _pools[id];
        _settle(p.quote);
        _sync(id, msg.sender);
        _update(p);
        owed = _owed(id, msg.sender, p.perShare);
        if (owed == 0) revert NothingOwed();
        _withdrawn[id][msg.sender] += owed;
        if (failedAt[id][msg.sender] != 0) failedAt[id][msg.sender] = 0;
        p.paid += owed;
        cash[p.quote] -= owed;
        if (!_send(p.quote, msg.sender, owed, false)) revert SendFailed();
        emit DividendClaimed(token, msg.sender, owed);
    }

    /// @notice Streams the earnings of holders who can't receive (a `distribute` send to them failed at least
    ///         RECYCLE_AFTER ago, with no successful payout or claim since) to every holder again. Anyone.
    ///         Holders whose payout never failed are skipped.
    function recycle(address token, address[] calldata holders) external nonReentrant {
        PoolId id = _poolIdOf(token);
        Pool storage p = _pools[id];
        _reconcile();
        _update(p);
        uint256 ps = p.perShare;
        uint256 back;
        for (uint256 i; i < holders.length; ++i) {
            address h = holders[i];
            uint256 f = failedAt[id][h];
            if (f == 0 || block.timestamp < f + RECYCLE_AFTER) continue;
            uint256 owed = _owed(id, h, ps);
            if (owed == 0) continue;
            _withdrawn[id][h] += owed;
            failedAt[id][h] = 0;
            back += owed;
            emit Recycled(token, h, owed);
        }
        if (back == 0) return;
        // Recycled money was already counted as streamed; it streams again without counting twice. (`streamed`
        // floors each update, holders' earnings floor once, so it can trail them by a few wei.)
        p.streamed -= Math.min(back, p.streamed);
        _stream(p, back);
    }

    // ---------------------------------------------------------------- views

    function stats(address token) external view returns (Stats memory s) {
        Pool storage p = _pools[_poolIdOf(token)];
        (, uint256 streamed, uint256 carry) = _current(p);
        uint256 rest = block.timestamp < p.periodEnd ? (p.rate * (p.periodEnd - block.timestamp)) / MAG : 0;
        s = Stats({
            quote: p.quote,
            bps: p.bps,
            totalShares: p.totalShares,
            received: p.received,
            streamed: streamed,
            paid: p.paid,
            streaming: rest + carry,
            unverified: p.unverified,
            ratePerSecond: block.timestamp < p.periodEnd ? p.rate / MAG : 0,
            periodEnd: p.periodEnd
        });
    }

    /// @notice What `holder` earned so far and can be paid now (credits of the very last trades join on the
    ///         next one).
    function pending(address token, address holder) external view returns (uint256) {
        PoolId id = _poolIdOf(token);
        (uint256 ps,,) = _current(_pools[id]);
        return _owed(id, holder, ps);
    }

    function sharesOf(address token, address holder) external view returns (uint256) {
        return _shares[_poolIdOf(token)][holder];
    }

    /// @notice The keeper's fee at the base fee, in quote units: `perRecipient` for each paid holder plus
    ///         `perBatch` shared by the holders a batch pays; `minPayout` is the smallest payout when a batch
    ///         pays a single holder (more holders, a lower one).
    function keeperFee(address token) external view returns (uint256 perRecipient, uint256 perBatch, uint256 minPayout) {
        address quote = _pools[_poolIdOf(token)].quote;
        perRecipient = _gasInQuote(quote, PAY_GAS * block.basefee);
        perBatch = _gasInQuote(quote, BATCH_GAS * block.basefee);
        minPayout = perRecipient + perBatch == 0 ? 1 : (perRecipient + perBatch) * MIN_PAYOUT_FEES;
    }

    // ---------------------------------------------------------------- internals

    function _poolIdOf(address token) internal view returns (PoolId id) {
        id = poolOf[token];
        if (!_pools[id].live || _pools[id].token != token) revert UnknownToken();
    }

    function _owed(PoolId id, address h, uint256 perShare) internal view returns (uint256) {
        int256 acc = int256(perShare * _shares[id][h]) + _corrections[id][h];
        uint256 total = acc <= 0 ? 0 : uint256(acc) / MAG;
        uint256 w = _withdrawn[id][h];
        return total > w ? total - w : 0;
    }

    /// @dev Verifies the last credit, then moves this module's whole claim in `quote` out of the hook into cash.
    function _settle(address quote) internal {
        _reconcile();
        uint256 c = AvaxHookV2(payable(hook)).claimable(address(this), Currency.wrap(quote));
        if (c == 0) return;
        uint256 a = accounted(quote);
        _spent(quote, c > a ? a : c);
        cash[quote] += c;
        AvaxHookV2(payable(hook)).claim(Currency.wrap(quote), address(this));
    }

    /// @dev An amount of AVAX (wei) in quote units.
    function _gasInQuote(address quote, uint256 wei_) internal view returns (uint256 fee) {
        if (quote == address(0)) {
            fee = wei_;
        } else {
            // AVAX -> quote at the registry's prices; no price, no fee (holders never pay for a missing feed).
            IQuotePrices r = IQuotePrices(IAvaxHookV2View(hook).quoteRegistry());
            try r.usdPrice(address(0)) returns (uint256 avaxUsd) {
                try r.usdPrice(quote) returns (uint256 quoteUsd) {
                    fee = quoteUsd == 0 ? 0 : Math.mulDiv(wei_ * avaxUsd, 10 ** IERC20Metadata(quote).decimals(), quoteUsd * 1e18);
                } catch {}
            } catch {}
        }
    }

    /// @dev Sends quote from cash. `capped`: a holder's wallet gets SEND_GAS and may fail without reverting.
    function _send(address quote, address to, uint256 amount, bool capped) internal returns (bool ok) {
        if (amount == 0) return true;
        if (quote == address(0)) {
            (ok,) = capped ? to.call{value: amount, gas: SEND_GAS}("") : to.call{value: amount}("");
            return ok;
        }
        bytes memory ret;
        (ok, ret) = quote.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }

    // LedgerModuleBase: the pool's money stays payable through distribute/claim even if the module is
    // disabled, so `rescue` has nothing to move.
    function _takeShare(PoolId id) internal view override returns (address, uint256) {
        return (_pools[id].quote, 0);
    }

    function _unverified(PoolId id) internal view override returns (address, uint256) {
        Pool storage p = _pools[id];
        return (p.quote, p.unverified);
    }

    function _verified(PoolId id, uint256 shortfall) internal override {
        Pool storage p = _pools[id];
        uint256 ok = p.unverified - shortfall;
        p.unverified = 0;
        if (ok == 0) return;
        p.received += ok;
        _stream(p, ok);
    }
}
